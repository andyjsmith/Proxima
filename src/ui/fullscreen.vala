/* Fullscreen console handling, shared by the main window and pop-outs --
 *
 * The window goes fullscreen and its chrome is hidden, rather than the
 * console being reparented into a new toplevel: moving a SpiceDisplay
 * between toplevels rebuilds its GdkWindow under a live connection.
 *
 * A floating bar sits at the top edge. Unpinned it hides itself and returns
 * when the pointer reaches the top. Reveal is polled rather than driven by
 * motion events, because the console owns the pointer while focused.
 *
 * A guest with more than one head can take more than one monitor. The extra
 * heads get bare fullscreen windows built here and thrown away on the way
 * out; the console makes their display widgets. */

namespace Proxima {

public delegate ConsoleView? ConsoleGetter ();
public delegate Gtk.Widget[] ChromeGetter ();
public delegate bool PreferenceGetter ();
public delegate void VoidHandler ();

namespace Monitors {
    public struct Placement {
        public int number;
        public int x;
    }

    /* Every monitor left to right, so a second head lands on the monitor
     * next to the first rather than wherever enumeration put it. */
    public int[] layout () {
        int[] result = {};
        var display = Gdk.Display.get_default ();
        if (display == null) {
            return result;
        }
        Placement[] order = {};
        for (int i = 0; i < display.get_n_monitors (); i++) {
            var monitor = display.get_monitor (i);
            if (monitor != null) {
                order += Placement () { number = i, x = monitor.geometry.x };
            }
        }
        for (int i = 1; i < order.length; i++) {
            var held = order[i];
            int j = i - 1;
            while (j >= 0 && order[j].x > held.x) {
                order[j + 1] = order[j];
                j--;
            }
            order[j + 1] = held;
        }
        foreach (var entry in order) {
            result += entry.number;
        }
        return result;
    }

    public bool geometry (int number, out Gdk.Rectangle rect) {
        rect = Gdk.Rectangle ();
        var display = Gdk.Display.get_default ();
        if (display == null || number < 0 || number >= display.get_n_monitors ()) {
            return false;
        }
        var monitor = display.get_monitor (number);
        if (monitor == null) {
            return false;
        }
        rect = monitor.geometry;
        return true;
    }

    public void place_on (Gtk.Window window, int number) {
        Gdk.Rectangle rect;
        if (geometry (number, out rect)) {
            window.move (rect.x, rect.y);
            window.resize (rect.width, rect.height);
        }
    }

    /* Placed by hand before being asked, because asking is not enough:
     * fullscreen_on_monitor() can come out as a plain fullscreen on the
     * monitor the window is already on, which is the one to avoid. */
    public void fullscreen_on (Gtk.Window window, int number) {
        Gdk.Rectangle rect;
        var known = geometry (number, out rect);
        place_on (window, number);
        var screen = window.get_screen ();
        if (known && screen != null) {
            window.fullscreen_on_monitor (screen, number);
            return;
        }
        window.fullscreen ();
    }
}

public class FullscreenController : Object {
    public const int HOT_ZONE = 2;
    public const uint POLL_MS = 120;

    public signal void entered ();
    public signal void left ();

    public bool active { get; private set; }
    public bool spanning { get; private set; }

    private unowned Gtk.Window window;
    private ConsoleGetter get_console;
    private ChromeGetter chrome;
    private PreferenceGetter all_monitors;
    private Toolbar.KeysHandler send_keys;

    private Gtk.Revealer revealer;
    private Gtk.Label title_label;
    private Gtk.ToggleButton pin;
    private uint poll_source;
    private int64 hide_at = -1;
    private Gtk.Widget[] hidden = {};
    private bool ungrab_armed;
    private int[] extra_heads = {};
    private Gtk.Window[] extra_windows = {};
    // Whose heads those windows show: the tab in front can change while
    // they are open, and the heads must go back to where they came from.
    private ConsoleView? spanning_console;

    public FullscreenController (Gtk.Window window, Gtk.Overlay overlay, owned ConsoleGetter get_console,
                                 owned ChromeGetter chrome, owned PreferenceGetter all_monitors,
                                 owned Toolbar.KeysHandler send_keys,
                                 Toolbar.Controls? power_items = null, owned Toolbar.NameHandler? on_power = null,
                                 Toolbar.Controls? snapshot_items = null,
                                 owned Toolbar.NameHandler? on_snapshot = null) {
        this.window = window;
        this.get_console = (owned) get_console;
        this.chrome = (owned) chrome;
        this.all_monitors = (owned) all_monitors;
        this.send_keys = (owned) send_keys;
        overlay.add_overlay (build_bar (power_items, (owned) on_power, snapshot_items, (owned) on_snapshot));
    }

    // -- the bar -------------------------------------------------------------

    private Gtk.Widget build_bar (Toolbar.Controls? power_items, owned Toolbar.NameHandler? on_power,
                                  Toolbar.Controls? snapshot_items, owned Toolbar.NameHandler? on_snapshot) {
        revealer = new Gtk.Revealer ();
        revealer.transition_type = Gtk.RevealerTransitionType.SLIDE_DOWN;
        revealer.transition_duration = 150;
        revealer.halign = Gtk.Align.CENTER;
        revealer.valign = Gtk.Align.START;
        revealer.reveal_child = false;
        revealer.no_show_all = true;

        var bar = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 4);
        bar.get_style_context ().add_class ("fullscreen-bar");
        title_label = new Gtk.Label (null);
        title_label.ellipsize = Pango.EllipsizeMode.END;
        title_label.max_width_chars = 30;
        bar.pack_start (title_label, false, false, 4);
        bar.pack_start (new Gtk.Separator (Gtk.Orientation.VERTICAL), false, false, 2);

        // The guest's own controls, in the toolbar's order, so going full
        // screen stops meaning "leave the buttons behind".
        if (on_power != null && power_items != null) {
            Toolbar.add_bar_power_buttons (bar, power_items, (owned) on_power);
            bar.pack_start (new Gtk.Separator (Gtk.Orientation.VERTICAL), false, false, 2);
        }
        if (on_snapshot != null && snapshot_items != null) {
            Toolbar.add_bar_snapshot_buttons (bar, snapshot_items, (owned) on_snapshot);
            bar.pack_start (new Gtk.Separator (Gtk.Orientation.VERTICAL), false, false, 2);
        }
        Toolbar.BarButton keys;
        Gtk.MenuButton arrow;
        Toolbar.add_bar_send_key_button (bar, (k) => send_keys (k), out keys, out arrow);
        bar.pack_start (new Gtk.Separator (Gtk.Orientation.VERTICAL), false, false, 2);

        pin = new Gtk.ToggleButton ();
        pin.relief = Gtk.ReliefStyle.NONE;
        pin.add (new Gtk.Image.from_icon_name ("view-pin-symbolic", Gtk.IconSize.MENU));
        pin.tooltip_text = "Keep this bar visible";
        pin.toggled.connect (() => {
            if (pin.active) {
                set_revealed (true);
            } else {
                hide_at = get_monotonic_time () + 1000000;
            }
        });
        bar.pack_start (pin, false, false, 0);

        var leave_button = new Gtk.Button ();
        leave_button.relief = Gtk.ReliefStyle.NONE;
        leave_button.add (new Gtk.Image.from_icon_name ("view-restore-symbolic", Gtk.IconSize.MENU));
        leave_button.tooltip_text = "Exit full screen (Ctrl+Alt+Enter)";
        leave_button.clicked.connect (() => leave ());
        bar.pack_start (leave_button, false, false, 0);

        revealer.add (bar);
        bar.show_all ();
        return revealer;
    }

    public void set_title (string title) {
        title_label.label = title;
    }

    // -- enter / leave ---------------------------------------------------------

    /* How many monitors are free once this window has taken one. */
    public static int spare_monitors () {
        return int.max (0, Monitors.layout ().length - 1);
    }

    /* Heads the console could show, not heads the guest is showing: a SPICE
     * guest makes a head when asked for one. */
    public bool can_span_monitors (ConsoleView? console = null) {
        var target = console ?? get_console ();
        if (target == null || !target.supports ("multi_monitor")) {
            return false;
        }
        return target.available_heads () > 1 && spare_monitors () > 0;
    }

    public void toggle () {
        if (active) {
            leave ();
        } else {
            enter ();
        }
    }

    public void enter (int all = -1) {
        var console = get_console ();
        if (active || console == null) {
            return;
        }
        var wanted = all < 0 ? all_monitors () : all > 0;
        spanning = wanted && can_span_monitors (console);
        active = true;
        set_title (console.title);

        hidden = {};
        foreach (var widget in chrome ()) {
            if (widget.visible) {
                hidden += widget;
                widget.hide ();
            }
        }
        entered ();
        revealer.show ();
        // Start revealed: the way out has to be discoverable.
        set_revealed (true);
        if (spanning) {
            span_monitors (console);
        } else {
            window.fullscreen ();
        }
        poll_source = Timeout.add (POLL_MS, poll);
        hide_at = get_monotonic_time () + 2000000;
        Idle.add (() => { console.grab_focus_display (); return false; });
    }

    public void leave () {
        if (!active) {
            return;
        }
        active = false;
        spanning = false;
        stop ();
        set_revealed (false);
        revealer.hide ();
        window.unfullscreen ();
        foreach (var widget in hidden) {
            widget.show ();
        }
        hidden = {};
        left ();
        var console = get_console ();
        if (console != null) {
            Idle.add (() => { console.grab_focus_display (); return false; });
        }
    }

    /* Also the shutdown path, where an extra window would otherwise be left
     * on screen with nothing behind it. */
    public void stop () {
        if (poll_source != 0) {
            Source.remove (poll_source);
            poll_source = 0;
        }
        close_extra_windows ();
    }

    // -- extra monitors ------------------------------------------------------------

    /* This window on the monitor it is on, a head on each other one. Every
     * window opens at once, including those for heads the guest has not
     * made yet; then the heads are asked for again once the first head's
     * resize has landed, which some guests need. */
    private void span_monitors (ConsoleView console) {
        int[] order = {};
        var home = current_monitor ();
        foreach (var number in Monitors.layout ()) {
            if (number != home) {
                order += number;
            }
        }
        Monitors.fullscreen_on (window, home);
        spanning_console = console;
        place_heads (console, order);
        console.after_primary_settles (() => {
            if (active && console == spanning_console) {
                console.retry_missing_heads ();
            }
        });
    }

    private void place_heads (ConsoleView console, int[] order) {
        if (!active || console != spanning_console) {
            return;
        }
        var heads = console.available_heads ();
        var shown = console.primary_head_index ();
        int[] spare = {};
        for (int i = 0; i < heads; i++) {
            if (i != shown) {
                spare += i;
            }
        }
        info ("spanning: %d monitors spare, %d heads, showing %d", order.length, heads, shown);
        var count = int.min (spare.length, order.length);
        for (int i = 0; i < count; i++) {
            var head = spare[i];
            var monitor = order[i];
            var holder = console.create_head_display (head);
            if (holder == null) {
                info ("spanning stopped: head %d could not be built", head);
                break;
            }
            var extra = build_head_window ("%s - monitor %d".printf (console.title, i + 2), holder);
            // Placed before it is mapped as well as after: a window first
            // shown on the wrong monitor can be fullscreened there.
            Monitors.place_on (extra, monitor);
            extra.show_all ();
            Monitors.fullscreen_on (extra, monitor);
            extra_heads += head;
            extra_windows += extra;
            Gdk.Rectangle rect;
            if (Monitors.geometry (monitor, out rect)) {
                console.set_head_size (head, rect.width, rect.height);
            }
        }
    }

    private int current_monitor () {
        var display = Gdk.Display.get_default ();
        var gdk_window = window.get_window ();
        if (display == null || gdk_window == null) {
            return 0;
        }
        var here = display.get_monitor_at_window (gdk_window);
        if (here == null) {
            return 0;
        }
        for (int i = 0; i < display.get_n_monitors (); i++) {
            if (display.get_monitor (i) == here) {
                return i;
            }
        }
        return 0;
    }

    /* Nothing but one head of the guest: the bar on the first monitor speaks
     * for the whole session. Closing it leaves full screen everywhere. */
    private Gtk.Window build_head_window (string title, Gtk.Widget holder) {
        var extra = new Gtk.Window ();
        extra.title = title;
        extra.decorated = false;
        extra.key_press_event.connect ((event) => handle_key_press (event));
        extra.key_release_event.connect ((event) => handle_key_release (event));
        extra.delete_event.connect (() => { leave (); return true; });
        extra.add (holder);
        return extra;
    }

    private void close_extra_windows () {
        var console = spanning_console;
        spanning_console = null;
        var heads = extra_heads;
        var windows = extra_windows;
        extra_heads = {};
        extra_windows = {};
        for (int i = 0; i < windows.length; i++) {
            windows[i].destroy ();
            // What lets the console forget the widget and the guest drop the head.
            if (console != null) {
                console.release_head_display (heads[i]);
            }
        }
    }

    // -- reveal ------------------------------------------------------------------

    private void set_revealed (bool revealed) {
        if (revealer.reveal_child != revealed) {
            revealer.reveal_child = revealed;
        }
    }

    private bool poll () {
        if (!active) {
            poll_source = 0;
            return false;
        }
        if (pin.active) {
            set_revealed (true);
            return true;
        }
        var gdk_window = window.get_window ();
        var display = Gdk.Display.get_default ();
        var seat = display != null ? display.get_default_seat () : null;
        var pointer = seat != null ? seat.get_pointer () : null;
        if (gdk_window == null || pointer == null) {
            return true;
        }
        int x, y;
        Gdk.ModifierType mask;
        gdk_window.get_device_position (pointer, out x, out y, out mask);
        // Spanning, the next monitor's top edge reports the same y as ours.
        if (spanning && (x < 0 || x > gdk_window.get_width ())) {
            return true;
        }
        var now = get_monotonic_time ();
        if (y <= HOT_ZONE) {
            hide_at = -1;
            set_revealed (true);
            return true;
        }
        if (revealer.reveal_child) {
            var height = revealer.get_allocated_height ();
            if (y >= 0 && y <= height + 4) {
                hide_at = -1;
                return true;
            }
            if (hide_at < 0) {
                hide_at = now + 400000;
            } else if (now >= hide_at) {
                hide_at = -1;
                set_revealed (false);
            }
        }
        return true;
    }

    // -- keyboard ------------------------------------------------------------------

    private static bool is_ctrl (uint keyval) {
        return keyval == Gdk.Key.Control_L || keyval == Gdk.Key.Control_R;
    }

    private static bool is_alt (uint keyval) {
        return keyval == Gdk.Key.Alt_L || keyval == Gdk.Key.Alt_R || keyval == Gdk.Key.Meta_L
               || keyval == Gdk.Key.Meta_R;
    }

    /* Ctrl+Alt+Enter toggles; anything else disarms the release check. */
    public bool handle_key_press (Gdk.EventKey event) {
        var keyval = event.keyval;
        var modifiers = event.state & Gtk.accelerator_get_default_mod_mask ();
        var wanted = Gdk.ModifierType.CONTROL_MASK | Gdk.ModifierType.MOD1_MASK;
        if (is_ctrl (keyval) || is_alt (keyval)) {
            // event.state is the moment before this press.
            var ctrl = (modifiers & Gdk.ModifierType.CONTROL_MASK) != 0 || is_ctrl (keyval);
            var alt = (modifiers & Gdk.ModifierType.MOD1_MASK) != 0 || is_alt (keyval);
            if (ctrl && alt) {
                ungrab_armed = true;
            }
        } else {
            ungrab_armed = false;
        }
        if (modifiers == wanted && (keyval == Gdk.Key.Return || keyval == Gdk.Key.KP_Enter)) {
            toggle ();
            return true;
        }
        return false;
    }

    /* Ctrl+Alt pressed and released alone hands input back. */
    public bool handle_key_release (Gdk.EventKey event) {
        if (!ungrab_armed || !(is_ctrl (event.keyval) || is_alt (event.keyval))) {
            return false;
        }
        ungrab_armed = false;
        var console = get_console ();
        if (console != null) {
            console.release_input ();
        }
        return false;
    }
}

}
