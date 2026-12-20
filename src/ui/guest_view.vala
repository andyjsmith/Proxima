/* A guest's screen as a GTK 4 widget: draws a framebuffer somebody else
 * owns, and turns what the user does over it into guest input. It knows no
 * protocol; SpiceDisplay feeds it, and VNC can too.
 *
 * The keyboard is taken from the system only while the pointer is over the
 * console, the console has the focus and its window is the active one.
 * Ctrl+Alt gives it back until the next click. */

namespace Proxima {

public class GuestView : Gtk.Widget {
    /* Pixel layouts, numbered as SPICE numbers them. */
    public const int FORMAT_555 = 16;
    public const int FORMAT_565 = 80;
    public const int FORMAT_XRGB = 32;
    public const int FORMAT_ARGB = 96;

    private const uint RESIZE_SETTLE_MS = 150;

    public enum Button {
        LEFT = 1,
        MIDDLE = 2,
        RIGHT = 3,
        SIDE = 6,
        EXTRA = 7
    }

    // What the user did, in guest pixels and set 1 scancodes.
    public signal void pointer_moved (int x, int y);
    public signal void pointer_pushed (int dx, int dy);
    public signal void button (Button which, bool pressed);
    public signal void wheel (bool down);
    public signal void key (uint scancode, bool pressed);
    /* The console took the focus: the guest's lock keys may be out of step. */
    public signal void locks_wanted (int locks);
    /* The size, in guest pixels, that would fill the widget. */
    public signal void size_wanted (int width, int height);
    public signal void grab_changed ();
    /* Ctrl+Alt and another key: true if the window has a use for it, and the
     * guest then never sees that key. */
    public signal bool shortcut (uint scancode);

    private bool _fit = true;
    public bool fit { get { return _fit; } set { _fit = value; relayout (); } }
    private int _zoom = 100;
    public int zoom { get { return _zoom; } set { _zoom = value.clamp (25, 400); relayout (); } }
    private bool _view_only = false;
    public bool view_only {
        get { return _view_only; }
        set { _view_only = value; release_input (); }
    }
    private bool _grab_keyboard = true;
    /* Whether the system's own shortcuts may be taken at all. */
    public bool grab_keyboard {
        get { return _grab_keyboard; }
        set { _grab_keyboard = value; update_grab (); }
    }
    private bool _relative = false;
    /* The guest draws the pointer and wants movements, not positions. */
    public bool relative {
        get { return _relative; }
        set {
            if (_relative != value) {
                _relative = value;
                release_pointer ();
                update_cursor ();
            }
        }
    }
    private bool _stale_picture = false;
    /* Draw what is there in grey: the session behind it has ended. */
    public bool stale_picture {
        get { return _stale_picture; }
        set { _stale_picture = value; queue_draw (); }
    }
    public bool keyboard_grabbed { get; private set; }
    public bool pointer_grabbed { get; private set; }

    private uint8* source = null;
    private int format;
    private int stride;
    private int area_x;
    private int area_y;
    private int area_width;
    private int area_height;
    private Gdk.Texture? texture;
    private bool stale;

    private Viewport viewport = new Viewport ();
    private double scale = 1;
    private int wanted_width;
    private int wanted_height;
    private uint resize_source;

    private Gdk.Cursor blank = new Gdk.Cursor.from_name ("none", null);
    private Gdk.Cursor? guest_cursor;
    private Gdk.Texture? cursor_image;
    private int cursor_hot_x;
    private int cursor_hot_y;
    private int cursor_x;
    private int cursor_y;
    private bool cursor_hidden;

    private Gtk.Window? window;
    private ulong window_handler;
    private ulong scale_handler;
    private Gdk.Surface? surface;
    private bool inside;
    private bool focused;
    private bool let_go;
    private bool inhibited;
    private double last_x = -1;
    private double last_y = -1;
    private double scrolled;
    private GenericSet<uint> keys_down = new GenericSet<uint> (direct_hash, direct_equal);
    private GenericSet<int> buttons_down = new GenericSet<int> (direct_hash, direct_equal);
    private Scancodes.ReleaseChord chord = new Scancodes.ReleaseChord ();

    static construct {
        set_css_name ("guestview");
    }

    construct {
        focusable = true;
        hexpand = true;
        vexpand = true;
        overflow = Gtk.Overflow.HIDDEN;

        var motion = new Gtk.EventControllerMotion ();
        motion.enter.connect ((x, y) => {
            inside = true;
            last_x = x;
            last_y = y;
            on_motion (x, y);
            // Pointing at a console is enough to type into it, though not
            // from a window somebody is using for something else.
            if (window != null && window.is_active) {
                grab_focus ();
            }
            update_grab ();
        });
        motion.leave.connect (() => {
            // A captured pointer is warped about; it has not left.
            if (!pointer_grabbed) {
                inside = false;
                let_go = false;
                update_grab ();
            }
        });
        motion.motion.connect (on_motion);
        add_controller (motion);

        // One controller sees every button, however many are down at once.
        var raw = new Gtk.EventControllerLegacy ();
        raw.event.connect (on_button_event);
        add_controller (raw);

        var scroll = new Gtk.EventControllerScroll (Gtk.EventControllerScrollFlags.VERTICAL);
        scroll.scroll.connect ((dx, dy) => on_scroll (dy));
        add_controller (scroll);

        // Capture, so Tab and the arrows reach the guest and not the focus.
        var typed = new Gtk.EventControllerKey ();
        typed.propagation_phase = Gtk.PropagationPhase.CAPTURE;
        typed.key_pressed.connect ((keyval, keycode, state) => on_key (keycode, true));
        typed.key_released.connect ((keyval, keycode, state) => { on_key (keycode, false); });
        add_controller (typed);

        var focus = new Gtk.EventControllerFocus ();
        focus.enter.connect (() => {
            focused = true;
            var locks = InputPlatform.keyboard_locks ();
            if (locks >= 0 && !view_only) {
                locks_wanted (locks);
            }
            update_grab ();
        });
        focus.leave.connect (() => {
            focused = false;
            release_input ();
        });
        add_controller (focus);
    }

    // -- the picture ---------------------------------------------------------

    /* Show part of a framebuffer. The memory stays the caller's, who calls
     * damaged() when it changes and clear_source() before it goes. */
    public void set_source (uint8* data, int format, int stride, int x, int y, int width, int height) {
        source = data;
        this.format = format;
        this.stride = stride;
        var resized = width != area_width || height != area_height;
        area_x = x;
        area_y = y;
        area_width = width;
        area_height = height;
        stale = true;
        if (resized) {
            relayout ();
        }
        queue_draw ();
    }

    /* The last picture stays up: a guest changing mode should not flash. */
    public void clear_source () {
        source = null;
        stale = false;
    }

    /* In the framebuffer's coordinates, which may cover other monitors. */
    public void damaged (int x, int y, int width, int height) {
        if (x < area_x + area_width && x + width > area_x && y < area_y + area_height && y + height > area_y) {
            stale = true;
            queue_draw ();
        }
    }

    /* A texture never changes once made, so each frame that differs is a
     * new one. Damage between two frames is one copy, however much came. */
    private void refresh_texture () {
        if (!stale || source == null || area_width <= 0 || area_height <= 0) {
            return;
        }
        stale = false;
        var row = (size_t) area_width * 4;
        var pixels = new uint8[row * area_height];
        for (int line = 0; line < area_height; line++) {
            uint8* from = source + (ssize_t) (area_y + line) * stride;
            uint8* to = (uint8*) pixels + line * row;
            if (format == FORMAT_555 || format == FORMAT_565) {
                expand_row ((uint16*) from + area_x, (uint32*) to);
            } else {
                Memory.copy (to, from + (size_t) area_x * 4, row);
            }
        }
        texture = new Gdk.MemoryTexture (area_width, area_height, Gdk.MemoryFormat.B8G8R8X8,
                                         new Bytes.take ((owned) pixels), row);
    }

    private void expand_row (uint16* from, uint32* to) {
        for (int i = 0; i < area_width; i++) {
            uint32 pixel = from[i];
            uint32 red, green;
            uint32 blue = pixel & 0x1f;
            if (format == FORMAT_565) {
                red = (pixel >> 11) & 0x1f;
                green = (pixel >> 5) & 0x3f;
                green = (green << 2) | (green >> 4);
            } else {
                red = (pixel >> 10) & 0x1f;
                green = (pixel >> 5) & 0x1f;
                green = (green << 3) | (green >> 2);
            }
            to[i] = (((red << 3) | (red >> 2)) << 16) | (green << 8) | (blue << 3) | (blue >> 2);
        }
    }

    public override void snapshot (Gtk.Snapshot snapshot) {
        refresh_texture ();
        Gdk.RGBA black = { 0, 0, 0, 1 };
        snapshot.append_color (black, rect (0, 0, get_width (), get_height ()));
        if (texture == null || viewport.width <= 0) {
            return;
        }
        Gsk.ScalingFilter filter = Gsk.ScalingFilter.LINEAR;
        if (viewport.exact) {
            filter = Gsk.ScalingFilter.NEAREST;
        } else if (viewport.width * scale < area_width) {
            filter = Gsk.ScalingFilter.TRILINEAR;
        }
        if (stale_picture) {
            push_grey (snapshot);
        }
        snapshot.append_scaled_texture (texture, filter, rect (viewport.x, viewport.y, viewport.width,
                                                               viewport.height));
        if (relative && !cursor_hidden && cursor_image != null) {
            var factor_x = viewport.width / area_width;
            var factor_y = viewport.height / area_height;
            snapshot.append_texture (cursor_image, rect (viewport.x + (cursor_x - cursor_hot_x) * factor_x,
                                                         viewport.y + (cursor_y - cursor_hot_y) * factor_y,
                                                         cursor_image.get_width () * factor_x,
                                                         cursor_image.get_height () * factor_y));
        }
        if (stale_picture) {
            snapshot.pop ();
        }
    }

    /* Everything until the matching pop in dimmed greyscale, weighted as the
     * eye weighs the colours. */
    public static void push_grey (Gtk.Snapshot snapshot) {
        const float DIM = 0.45f;
        float[] weights = { 0.299f * DIM, 0.587f * DIM, 0.114f * DIM };
        var matrix = Graphene.Matrix ();
        matrix.init_from_float ({ weights[0], weights[0], weights[0], 0, weights[1], weights[1], weights[1], 0,
                                  weights[2], weights[2], weights[2], 0, 0, 0, 0, 1 });
        var offset = Graphene.Vec4 ();
        offset.init (0, 0, 0, 0);
        snapshot.push_color_matrix (matrix, offset);
    }

    /* The picture as the guest sent it, at the guest's own size. */
    public Gdk.Texture? picture () {
        refresh_texture ();
        return texture;
    }

    private static Graphene.Rect rect (double x, double y, double width, double height) {
        var result = Graphene.Rect ();
        result.init ((float) x, (float) y, (float) width, (float) height);
        return result;
    }

    public override void size_allocate (int width, int height, int baseline) {
        relayout ();
    }

    public override void measure (Gtk.Orientation orientation, int for_size, out int minimum, out int natural,
                                  out int minimum_baseline, out int natural_baseline) {
        // Whoever holds the console decides its size; the guest follows.
        minimum = 64;
        natural = orientation == Gtk.Orientation.HORIZONTAL ? 640 : 480;
        minimum_baseline = natural_baseline = -1;
    }

    private void relayout () {
        viewport.update (area_width, area_height, get_width (), get_height (), scale, fit, zoom);
        queue_draw ();
        int width, height;
        Viewport.wanted_size (get_width (), get_height (), scale, zoom, out width, out height);
        if (width < 64 || height < 64 || (width == wanted_width && height == wanted_height)) {
            return;
        }
        // The rectangle a captured pointer is held in has moved.
        release_pointer ();
        wanted_width = width;
        wanted_height = height;
        // Dragging a window edge is dozens of sizes; the guest gets the last.
        if (resize_source != 0) {
            Source.remove (resize_source);
        }
        resize_source = Timeout.add (RESIZE_SETTLE_MS, () => {
            resize_source = 0;
            size_wanted (wanted_width, wanted_height);
            return false;
        });
    }

    /* Ask again, for whoever was not listening the first time. */
    public void announce_size () {
        if (wanted_width > 0 && resize_source == 0) {
            size_wanted (wanted_width, wanted_height);
        }
    }

    // -- the guest's pointer ---------------------------------------------------

    /* Red, green, blue, alpha; null for no pointer at all. */
    public void set_guest_cursor (Bytes? rgba, int width, int height, int hot_x, int hot_y) {
        cursor_hidden = false;
        if (rgba == null || width <= 0 || height <= 0) {
            cursor_image = null;
            guest_cursor = null;
        } else {
            cursor_image = new Gdk.MemoryTexture (width, height, Gdk.MemoryFormat.R8G8B8A8, rgba, width * 4);
            cursor_hot_x = hot_x;
            cursor_hot_y = hot_y;
            guest_cursor = new Gdk.Cursor.from_texture (cursor_image, hot_x, hot_y, null);
        }
        update_cursor ();
    }

    public void hide_guest_cursor () {
        cursor_hidden = true;
        update_cursor ();
    }

    public void move_guest_cursor (int x, int y) {
        cursor_hidden = false;
        cursor_x = x;
        cursor_y = y;
        queue_draw ();
    }

    private void update_cursor () {
        if (view_only || (relative && !pointer_grabbed)) {
            set_cursor (null);
        } else if (relative || cursor_hidden) {
            set_cursor (blank);
        } else {
            set_cursor (guest_cursor);
        }
        queue_draw ();
    }

    // -- the pointer -----------------------------------------------------------

    private void on_motion (double x, double y) {
        if (view_only) {
            return;
        }
        if (relative) {
            int dx, dy;
            if (pointer_grabbed) {
                if (InputPlatform.pointer_delta (out dx, out dy)) {
                    pointer_pushed (dx, dy);
                }
            } else {
#if !WINDOWS
                // No capture here yet: follow the pointer until it reaches
                // the console's edge.
                dx = (int) (x - last_x);
                dy = (int) (y - last_y);
                if (dx != 0 || dy != 0) {
                    pointer_pushed (dx, dy);
                }
#endif
            }
        } else {
            int guest_x, guest_y;
            if (viewport.to_guest (x, y, out guest_x, out guest_y) || buttons_down.length > 0) {
                pointer_moved (guest_x, guest_y);
            }
        }
        last_x = x;
        last_y = y;
    }

    private bool on_button_event (Gdk.Event event) {
        var type = event.get_event_type ();
        if (type != Gdk.EventType.BUTTON_PRESS && type != Gdk.EventType.BUTTON_RELEASE) {
            return false;
        }
        var pressed = type == Gdk.EventType.BUTTON_PRESS;
        if (pressed) {
            let_go = false;
            grab_focus ();
            update_grab ();
        }
        if (view_only) {
            return true;
        }
        if (pressed && relative && !pointer_grabbed && capture_pointer ()) {
            return true;  // this click only took the pointer
        }
        Button which;
        switch (((Gdk.ButtonEvent) event).get_button ()) {
        case 1: which = Button.LEFT; break;
        case 2: which = Button.MIDDLE; break;
        case 3: which = Button.RIGHT; break;
        case 4: case 8: which = Button.SIDE; break;   // Windows says 4 and 5
        case 5: case 9: which = Button.EXTRA; break;
        default: return false;
        }
        if (pressed) {
            buttons_down.add (which);
        } else if (!buttons_down.remove (which)) {
            return true;  // its press was not the guest's
        }
        button (which, pressed);
        return true;
    }

    private bool on_scroll (double dy) {
        if (view_only) {
            return false;
        }
        // Touchpads send fractions of a notch.
        scrolled += dy;
        while (Math.fabs (scrolled) >= 1) {
            wheel (scrolled > 0);
            scrolled -= scrolled > 0 ? 1 : -1;
        }
        return true;
    }

    private bool capture_pointer () {
        Graphene.Rect bounds;
        var native = get_native ();
        if (native == null || surface == null) {
            return false;
        }
        if (!compute_bounds (native, out bounds)) {
            return false;
        }
        double offset_x, offset_y;
        native.get_surface_transform (out offset_x, out offset_y);
        pointer_grabbed = InputPlatform.pointer_capture (surface, (int) ((bounds.get_x () + offset_x) * scale),
                                                         (int) ((bounds.get_y () + offset_y) * scale),
                                                         (int) (bounds.get_width () * scale),
                                                         (int) (bounds.get_height () * scale));
        if (pointer_grabbed) {
            update_cursor ();
            grab_changed ();
        }
        return pointer_grabbed;
    }

    private void release_pointer () {
        if (pointer_grabbed) {
            InputPlatform.pointer_release ();
            pointer_grabbed = false;
            update_cursor ();
            grab_changed ();
        }
    }

    // -- the keyboard ------------------------------------------------------------

    private bool on_key (uint keycode, bool pressed) {
        if (view_only) {
            return false;
        }
#if WINDOWS
        var scancode = InputPlatform.keycode_to_scancode (keycode);
#elif DARWIN
        var scancode = Scancodes.from_macos (keycode);
#else
        var scancode = Scancodes.from_x11 (keycode);
#endif
        if (scancode == 0) {
            return false;
        }
        feed_key (scancode, pressed);
        return true;
    }

    private void feed_key (uint scancode, bool pressed) {
        if (pressed) {
            if (Scancodes.CONTROL_L in keys_down && Scancodes.ALT_L in keys_down && !(scancode in keys_down)
                && shortcut (scancode)) {
                return;
            }
            keys_down.add (scancode);
        } else if (!keys_down.remove (scancode)) {
            return;
        }
        key (scancode, pressed);
        if (chord.feed (scancode, pressed)) {
            let_go = true;
            release_pointer ();
            update_grab ();
        }
    }

    /* Press in order, let go in reverse, whatever the real keyboard does. */
    public void send_keysyms (uint32[] keysyms) {
        uint[] codes = {};
        foreach (var keysym in keysyms) {
            var scancode = Scancodes.from_keysym (keysym);
            if (scancode != 0) {
                codes += scancode;
            }
        }
        foreach (var code in codes) {
            key (code, true);
        }
        for (int i = codes.length - 1; i >= 0; i--) {
            key (codes[i], false);
        }
    }

    private void update_grab () {
        var wanted = grab_keyboard && !view_only && !let_go && inside && focused && window != null
            && window.is_active;
        if (wanted == keyboard_grabbed) {
            return;
        }
        keyboard_grabbed = wanted;
        if (wanted) {
            if (!InputPlatform.keyboard_grab (feed_key)) {
                // Everywhere else the compositor is asked, and may ask the user.
                var top = surface as Gdk.Toplevel;
                if (top != null) {
                    top.inhibit_system_shortcuts (null);
                    inhibited = true;
                }
            }
        } else {
            InputPlatform.keyboard_release (this);
            if (inhibited) {
                var top = surface as Gdk.Toplevel;
                if (top != null) {
                    top.restore_system_shortcuts ();
                }
                inhibited = false;
            }
            release_keys ();
        }
        grab_changed ();
    }

    /* A key the guest thinks is down after we stop listening repeats for
     * ever. */
    private void release_keys () {
        uint[] held = {};
        keys_down.foreach ((scancode) => { held += scancode; });
        keys_down.remove_all ();
        chord.reset ();
        foreach (var scancode in held) {
            key (scancode, false);
        }
    }

    public void release_input () {
        release_pointer ();
        int[] held = {};
        buttons_down.foreach ((which) => { held += which; });
        buttons_down.remove_all ();
        foreach (var which in held) {
            button ((Button) which, false);
        }
        release_keys ();
        update_grab ();
        update_cursor ();
    }

    // -- the window ----------------------------------------------------------------

    public override void realize () {
        base.realize ();
        surface = get_native ().get_surface ();
        scale = surface.scale;
        scale_handler = surface.notify["scale"].connect (() => {
            scale = surface.scale;
            relayout ();
        });
        window = get_root () as Gtk.Window;
        if (window != null) {
            window_handler = window.notify["is-active"].connect (() => {
                if (!window.is_active) {
                    release_input ();
                }
                update_grab ();
            });
        }
        relayout ();
    }

    public override void unrealize () {
        inside = false;
        focused = false;
        release_input ();
        if (window != null) {
            SignalHandler.disconnect (window, window_handler);
            window = null;
        }
        if (surface != null) {
            SignalHandler.disconnect (surface, scale_handler);
            surface = null;
        }
        if (resize_source != 0) {
            Source.remove (resize_source);
            resize_source = 0;
        }
        base.unrealize ();
    }
}

}
