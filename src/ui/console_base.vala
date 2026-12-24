/* What the window needs from any console: SPICE, VNC, a serial terminal, or
 * the placeholder that holds a tab open,
 * the guest-state panels, and the interface the window drives. */

namespace Proxima {

/* What the View menu offers for the bandwidth of a Slipstream console. */
namespace BandwidthLimit {
    /* Megabits per second. 0 follows the network, -1 takes all the node allows. */
    public const int[] MBPS = { 0, -1, 100, 50, 20, 10, 5 };
    public const string[] LABELS = {
        "Automatic", "No limit", "100 Mbps", "50 Mbps", "20 Mbps", "10 Mbps", "5 Mbps"
    };

    public int index_of (int64 mbps) {
        for (int i = 0; i < MBPS.length; i++) {
            if (MBPS[i] == mbps) {
                return i;
            }
        }
        return 0;
    }
}

// -- the offline look --------------------------------------------------------

/* Grey out and dim whatever has already been drawn. HSL_SATURATION takes the
 * saturation of the source and the hue and luminosity of the destination, so
 * painting flat grey through it leaves a properly weighted greyscale; the dim
 * pass afterwards is what makes the panel on top readable. */
public void draw_offline_effect (Cairo.Context context, double width, double height, double dim = 0.55) {
    context.save ();
    context.rectangle (0, 0, width, height);
    context.clip ();
    context.set_operator (Cairo.Operator.HSL_SATURATION);
    context.set_source_rgb (0.5, 0.5, 0.5);
    context.paint ();
    context.set_operator (Cairo.Operator.OVER);
    context.set_source_rgba (0, 0, 0, dim);
    context.paint ();
    context.restore ();
}

// A tab shows this while it fetches a ticket, and the console that replaces
// it shows the same until its display arrives: one string, so the handover
// cannot be seen.
public const string CONNECTING_TITLE = "Connecting...";
public const string CONNECTING_ICON = "content-loading-symbolic";

/* A button the status panel shows beside Reconnect. */
public delegate void PanelCallback ();

public class PanelAction {
    public string label;
    public PanelCallback callback;

    public PanelAction (string label, owned PanelCallback callback) {
        this.label = label;
        this.callback = (owned) callback;
    }
}

/* Centred message over a console, with a Reconnect button. A display that
 * loses its connection keeps its last frame, which looks exactly like a guest
 * that stopped redrawing; this says what happened and offers the way back. */
public class ConsoleStatusPanel : Gtk.Box {
    public signal void reconnect ();

    private Gtk.Image icon;
    private Gtk.Label title;
    private Gtk.Label detail;
    private Gtk.Box buttons;
    private Gtk.Button reconnect_button;
    private GenericArray<Gtk.Button> extra = new GenericArray<Gtk.Button> ();
    private GenericArray<PanelAction> actions = new GenericArray<PanelAction> ();

    public ConsoleStatusPanel () {
        Object (orientation: Gtk.Orientation.VERTICAL, spacing: 10);
        halign = Gtk.Align.CENTER;
        valign = Gtk.Align.CENTER;
        add_css_class ("console-status");
        visible = false;

        icon = new Gtk.Image.from_icon_name ("network-offline-symbolic");
        icon.pixel_size = 48;
        Ui.pack (this, icon);
        title = new Gtk.Label (null);
        title.add_css_class ("console-status-title");
        Ui.pack (this, title);
        detail = new Gtk.Label (null);
        detail.wrap = true;
        detail.max_width_chars = 52;
        detail.justify = Gtk.Justification.CENTER;
        Ui.pack (this, detail);

        // Reconnect sits with any extra choices, so "take it over or use VNC"
        // reads as one row of options.
        buttons = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 8);
        buttons.halign = Gtk.Align.CENTER;
        Ui.pack (this, buttons);
        reconnect_button = new Gtk.Button.with_label ("Reconnect");
        reconnect_button.clicked.connect (() => reconnect ());
        Ui.pack (buttons, reconnect_button);
    }

    /* The panel owns `choices`: each call clears the previous set, so a panel
     * reused for another situation cannot keep a button from two
     * disconnections ago. */
    public void show_message (string heading, string explanation = "", string icon_name = "network-offline-symbolic",
                              bool can_reconnect = true, PanelAction[]? choices = null, bool busy = false) {
        foreach (var button in extra.data) {
            buttons.remove (button);
        }
        extra = new GenericArray<Gtk.Button> ();
        actions = new GenericArray<PanelAction> ();

        title.set_markup ("<b>%s</b>".printf (Markup.escape_text (heading)));
        detail.label = explanation;
        detail.visible = explanation != "";
        icon.set_from_icon_name (busy ? CONNECTING_ICON : icon_name);
        reconnect_button.visible = can_reconnect;

        if (choices != null) {
            foreach (var choice in choices) {
                var action = choice;
                actions.add (action);
                var button = new Gtk.Button.with_label (action.label);
                button.clicked.connect (() => action.callback ());
                Ui.pack (buttons, button);
                extra.add (button);
            }
        }
        buttons.visible = can_reconnect || extra.length > 0;
        visible = true;
    }

    public void hide_message () {
        visible = false;
    }
}

// -- what to say about a guest with nothing to show -------------------------

namespace GuestState {
    public const string STOPPED_ICON = "media-playback-stop-symbolic";
    public const string HELD_ICON = "media-playback-pause-symbolic";
    public const string WARNING_ICON = "dialog-warning-symbolic";
    public const string GUEST = "Guest";
    public const string CONTAINER = "Container";

    public struct Description {
        public string title;
        public string detail;
        public string icon;
        public bool can_reconnect;
    }

    /* Title, detail, icon and whether Reconnect is worth offering. An
     * unrecognised status still gets a panel: Proxmox may invent a state we
     * have never heard of, and naming it beats a blank. Only the serial
     * console passes CONTAINER: it never serves a VM. */
    public Description describe (string status, string noun = GUEST, bool reconnecting = true) {
        var it = noun == CONTAINER ? "it" : "the guest";
        var verb = reconnecting ? "reconnect" : "connect";
        switch (status) {
        case "stopped":
            return { "%s is stopped".printf (noun), "The console will %s when %s starts.".printf (verb, it),
                     STOPPED_ICON, false };
        case "suspended":
            return { "%s is suspended".printf (noun), "Resume %s to %s.".printf (it, verb), HELD_ICON, false };
        case "paused":
            return { "%s is paused".printf (noun), "Resume %s to %s.".printf (it, verb), HELD_ICON, false };
        // Up with every device initialised but never yet allowed to run.
        // QEMU is serving, so there is something to connect to.
        case "prelaunch":
            return { "%s has not been started yet".printf (noun),
                     "It is up and waiting to run its first instruction. Resume %s to let it boot.".printf (it),
                     HELD_ICON, true };
        case "io-error":
            return { "%s stopped on an I/O error".printf (noun),
                     "Proxmox stopped it because its storage stopped answering. Fix the storage, then reset or "
                     + "stop %s.".printf (it), WARNING_ICON, true };
        case "connecting":
            return { CONNECTING_TITLE, "Fetching a console ticket from Proxmox.", CONNECTING_ICON, false };
        default:
            return { "%s is %s".printf (noun, status), "", STOPPED_ICON, true };
        }
    }
}

// -- the console interface ---------------------------------------------------

/* Throughput and picture details for the status bar; rate and fps are < 0
 * when unknown. */
public struct Telemetry {
    public double rate;
    public double fps;
    public string codec;
    public string size;
}

/* SPICE's picture choices, here so the View menu can list them in a build
 * without spice-gtk. */
namespace SpiceChoices {
    // (label, wire value), 0 meaning "leave it to the server".
    public const string[] CODEC_LABELS = { "server default", "MJPEG", "VP8", "H.264", "VP9" };
    public const int[] CODEC_VALUES = { 0, 1, 2, 3, 4 };
    public const string[] COMPRESSION_LABELS = { "server default", "off (lossless)", "auto GLZ", "QUIC", "LZ4" };
    public const int[] COMPRESSION_VALUES = { 0, 1, 2, 4, 7 };

    // Guest effects the agent can be asked to drop for the sake of the link.
    // "color-depth" is not offered: spice-gtk ignores it since 0.37.
    public const string[] EFFECT_LABELS = { "Wallpaper", "Font Smoothing", "Animation" };
    public const string[] EFFECT_NAMES = { "wallpaper", "font-smooth", "animation" };
}

/* A window that keeps a few Ctrl+Alt combinations for itself, whatever has
 * the keyboard. Consoles ask it before sending one to the guest. */
public interface ShortcutHost : Gtk.Widget {
    public abstract bool guest_shortcut (uint scancode);
}

public abstract class ConsoleView : Gtk.Box {
    /* "slipstream", "spice", "vnc", "serial", or "offline" for a placeholder. */
    public string protocol { get; construct; default = "offline"; }
    public string guest_key { get; construct; default = ""; }
    public string title { get; construct set; default = "console"; }
    public string last_status { get; protected set; default = ""; }
    /* The guest's state is being changed and the picture is stale. */
    public bool pending { get; protected set; }
    /* Input is not sent to the guest. A field behind a getter, because a
     * setter would collide with set_view_only() in the generated C. */
    public bool view_only { get { return no_input; } }
    protected bool no_input;

    /* Something worth reporting about the session changed. */
    public signal void status_changed (string text);
    /* The connection ended; reason is fit to show a person. Only for a
     * console that had connected: a failed first attempt is shown in the
     * console, not reported as a loss. */
    public signal void disconnected (string reason);
    /* The status panel's Reconnect was pressed. */
    public signal void reconnect_requested ();
    /* Whether the guest-side agent (spice-vdagent) answers changed. */
    public signal void agent_changed (bool connected);
    /* The number of displays the guest offers changed (SPICE heads). */
    public signal void monitors_changed (int count);
    /* Something an indicator reads from changed: channels, USB, audio. */
    public signal void capabilities_changed ();

    public virtual bool is_placeholder { get { return false; } }
    public virtual bool connected { get { return false; } }
    public virtual bool agent_connected { get { return false; } }

    /* What the view menu and status bar may offer for this console:
     * auto_resize, scaling, codec, compression, refresh, ctrl_alt_del,
     * send_keys, clipboard, audio, microphone, smartcard, view_only, usb,
     * multi_monitor, file_transfer, console_scale. */
    public virtual bool supports (string feature) {
        return false;
    }

    public virtual void grab_focus_display () {
    }

    /* Let go of a keyboard or pointer grab. */
    public virtual void release_input () {
        var window = Ui.window_of (this);
        if (window != null && window.focus_widget != null && window.focus_widget.is_ancestor (this)) {
            window.set_focus (null);
        }
    }

    public virtual bool send_keys (uint32[] keysyms) {
        return false;
    }

    public virtual bool send_ctrl_alt_del () {
        return false;
    }

    public virtual bool set_view_only (bool enabled) {
        return false;
    }

    public virtual bool set_scaling (bool enabled) {
        return false;
    }

    public virtual bool set_auto_resize (bool enabled) {
        return false;
    }

    public virtual void set_console_scale (int percent) {
    }

    public virtual string[] codec_names () {
        return {};
    }

    public virtual int codec_index () {
        return -1;
    }

    public virtual bool set_codec_index (int index) {
        return false;
    }

    public virtual string[] compression_names () {
        return {};
    }

    public virtual int compression_index () {
        return -1;
    }

    public virtual bool set_compression_index (int index) {
        return false;
    }

    /* A position in BandwidthLimit.MBPS. */
    public virtual int bandwidth_index () {
        return -1;
    }

    public virtual bool set_bandwidth_index (int index) {
        return false;
    }

    public virtual void refresh_framebuffer () {
    }

    public virtual bool telemetry (out Telemetry sample) {
        sample = { -1, -1, "", "" };
        return false;
    }

    /* The guest's screen at its own size, or null where there is none. */
    public virtual Gdk.Texture? picture () {
        return null;
    }

    public virtual bool screenshot (string path) {
        var texture = picture ();
        return texture != null && texture.save_to_png (path);
    }

    public virtual void show_guest_state (string status) {
    }

    public virtual void show_pending_state (string heading, string detail = "") {
        pending = true;
    }

    public virtual void clear_pending_state () {
        pending = false;
    }

    /* Close the session and let go of everything it holds. */
    public virtual void shutdown () {
    }

    // -- what the View menu reads back ------------------------------------

    public virtual bool is_scaled () {
        return false;
    }

    public virtual bool is_auto_resizing () {
        return false;
    }

    public virtual int scale_percent () {
        return 100;
    }

    public virtual string[] disabled_effects () {
        return {};
    }

    /* Applied when the console is next built: false means "rebuild me". */
    public virtual bool set_disable_effects (string[] effects) {
        return false;
    }

    // -- the status bar's switches (SPICE) ---------------------------------

    /* Flip clipboard, audio, microphone, smartcard or file_transfer. True if
     * it took effect now; false if it needs a rebuild or has nothing to act
     * on -- switch_needs_rebuild() tells the two apart. */
    public virtual bool set_switch (string name, bool enabled) {
        return false;
    }

    public virtual bool switch_needs_rebuild (string name) {
        return false;
    }

    public virtual bool file_transfer_available () {
        return false;
    }

    public virtual bool microphone_available () {
        return false;
    }

    public virtual bool smartcard_available () {
        return false;
    }

    public virtual string[] smartcard_readers () {
        return {};
    }

    // -- USB (SPICE) ---------------------------------------------------------

    /* A device was plugged, pulled or changed hands. */
    public signal void usb_changed ();
    /* A redirectable device just appeared on this computer. */
    public signal void usb_plugged (string device_key, string label);

    public virtual UsbHost? usb_host () {
        return null;
    }

    // -- guest displays (SPICE) ---------------------------------------------

    public virtual int available_heads () {
        return 0;
    }

    public virtual int primary_head_index () {
        return 0;
    }

    public virtual Gtk.Widget? create_head_display (int index) {
        return null;
    }

    public virtual void release_head_display (int index) {
    }

    public virtual void set_head_size (int index, int width, int height) {
    }

    public virtual bool retry_missing_heads () {
        return false;
    }

    /* Call back once the guest has answered the resize in flight. */
    public virtual void after_primary_settles (owned PanelCallback callback) {
        Timeout.add (1500, () => { callback (); return false; });
    }

    protected static bool window_shortcut (Gtk.Widget from, uint scancode) {
        var host = from.get_root () as ShortcutHost;
        return host != null && host.guest_shortcut (scancode);
    }

    protected void report (string text) {
        last_status = text;
        status_changed (text);
    }
}

/* Holds a tab open for a guest with nothing to display yet: stopped, or the
 * console still being fetched. Swapped for a real console as soon as there
 * is one. */
public class PlaceholderConsole : ConsoleView {
    private ConsoleStatusPanel panel;

    public PlaceholderConsole (string guest_key, string title = "console", string status = "stopped") {
        Object (orientation: Gtk.Orientation.VERTICAL, guest_key: guest_key, title: title);
        panel = new ConsoleStatusPanel ();
        panel.reconnect.connect (() => reconnect_requested ());
        Ui.pack (this, panel, true);
        show_guest_state (status);
    }

    public override bool is_placeholder { get { return true; } }

    public override void show_pending_state (string heading, string detail = "") {
        pending = true;
        panel.show_message (heading, detail, "network-offline-symbolic", false, null, true);
    }

    public override void show_guest_state (string status) {
        last_status = status;
        // This tab has never had a console, so it connects rather than
        // reconnecting -- the one wording difference from live consoles.
        var state = GuestState.describe (status, GuestState.GUEST, false);
        // "Connecting..." is a wait; "stopped" is a result.
        panel.show_message (state.title, state.detail, state.icon, state.can_reconnect, null,
                            status == "connecting");
    }

    /* Something needs a decision before this tab can become a console, such
     * as another client holding the SPICE session. The tab carries the ways
     * out rather than a dialog appearing over whatever the user is doing. */
    public void show_choice_state (string heading, string detail, PanelAction[] choices,
                                   string icon = "dialog-warning-symbolic") {
        last_status = "choice";
        panel.show_message (heading, detail, icon, false, choices);
    }

    /* Opening failed. Say so in the tab and offer another go. */
    public void show_error_state (string message) {
        last_status = "error";
        panel.show_message ("Could not open the console", message, "dialog-error-symbolic", true);
    }
}

}
