/* A VNC console over Proxmox's websocket proxy.
 *
 * The RFB client (console/rfb.vala) decodes into a 32bpp framebuffer on its
 * own thread; this copies what changed of it into textures for each frame
 * drawn, under the client's framebuffer lock, so the picture and the pointer
 * mapping always read one geometry. */

namespace Proxima {

namespace ConsoleScale {
    // The offered percentages; see settings_dialog's CONSOLE_SCALES.
    public const int DEFAULT = 100;

    /* A usable percentage whatever was stored: anything outside 100-200 is
     * 100, which is how every console behaved before the setting existed. */
    public int clamp (int64 percent) {
        if (percent < CONSOLE_SCALES[0] || percent > CONSOLE_SCALES[CONSOLE_SCALES.length - 1]) {
            return DEFAULT;
        }
        return (int) percent;
    }

    /* Where a percentage sits in CONSOLE_SCALES, nearest offered one for a
     * valid value that is not on the list. */
    public int index_of (int64 percent) {
        var value = clamp (percent);
        int best = 0;
        for (int i = 1; i < CONSOLE_SCALES.length; i++) {
            if ((CONSOLE_SCALES[i] - value).abs () < (CONSOLE_SCALES[best] - value).abs ()) {
                best = i;
            }
        }
        return best;
    }
}

/* Where the picture goes: the console paints it, this only asks. */
private class VncArea : Gtk.Widget {
    public delegate void Painter (Gtk.Snapshot snapshot);
    private Painter painter;

    public VncArea (owned Painter painter) {
        this.painter = (owned) painter;
        focusable = true;
        hexpand = true;
        vexpand = true;
    }

    public override void snapshot (Gtk.Snapshot snapshot) {
        painter (snapshot);
    }
}

public class VncConsole : ConsoleView {
    /* The longest an update may take to come in before what there is of it is
     * drawn: over a slow link, a screen filling in beats a still one. */
    private const int64 LONGEST_UPDATE_US = 100000;

    private RfbClient? client;
    // Guarded by the client's framebuffer lock.
    private GuestPicture screen = new GuestPicture ();
    // The RFB thread's alone: when the update coming in began.
    private int64 update_since;
    private string url;
    private string[] headers;
    private string password;
    private HttpsClient? transport;
    private bool closed;
    private bool is_connected;
    private bool scaling;
    private int console_scale;
    private uint8 button_mask;
    private int last_x;
    private int last_y;
    private int pending_redraw;
    private int64 last_sample = -1;
    private uint64 last_bytes;
    private uint64 last_frames;
    private HashTable<string, uint> last_encodings = new HashTable<string, uint> (str_hash, str_equal);
    private string encoding = "";
    private int request_w = -2;
    private int request_h = -2;

    private VncArea area;
    private double pointer_x;
    private double pointer_y;
    private Gtk.ScrolledWindow scroller;
    private ConsoleStatusPanel panel;

    public VncConsole (string guest_key, string url, string[] headers, string password, HttpsClient? transport,
                       string title, bool scale_to_fit = true, int console_scale = 100, bool view_only = false) {
        Object (orientation: Gtk.Orientation.VERTICAL, protocol: "vnc", guest_key: guest_key, title: title);
        this.url = url;
        this.headers = headers;
        this.password = password;
        this.transport = transport;
        this.scaling = scale_to_fit;
        this.console_scale = ConsoleScale.clamp (console_scale);
        no_input = view_only;

        area = new VncArea (on_draw);
        var motion = new Gtk.EventControllerMotion ();
        motion.enter.connect ((x, y) => {
            on_motion (x, y);
            var window = Ui.window_of (this);
            if (window != null && window.is_active) {
                area.grab_focus ();
            }
        });
        motion.motion.connect (on_motion);
        area.add_controller (motion);
        // One controller sees every button, however many are down at once.
        var buttons = new Gtk.EventControllerLegacy ();
        buttons.event.connect (on_button);
        area.add_controller (buttons);
        var wheel = new Gtk.EventControllerScroll (Gtk.EventControllerScrollFlags.BOTH_AXES);
        wheel.scroll.connect (on_scroll);
        area.add_controller (wheel);
        // Swallowed, so GTK does not also move the focus on Tab or fire
        // mnemonics while the guest has the keyboard.
        var keys = new Gtk.EventControllerKey ();
        keys.key_pressed.connect ((keyval) => on_key (keyval, true));
        keys.key_released.connect ((keyval) => { on_key (keyval, false); });
        area.add_controller (keys);

        // In a scroller so a picture magnified past the tab stays reachable.
        // Overlay scrolling, because a scrollbar that takes space shrinks the
        // viewport, changes the fit, and can decide whether it was needed: a
        // loop with nothing to settle it.
        scroller = new Gtk.ScrolledWindow ();
        scroller.set_policy (Gtk.PolicyType.AUTOMATIC, Gtk.PolicyType.AUTOMATIC);
        scroller.overlay_scrolling = true;
        scroller.child = area;
        // The room available changes with the window. Answered after the
        // layout that changed it, not in the middle of it.
        foreach (var adjustment in new Gtk.Adjustment[] { scroller.hadjustment, scroller.vadjustment }) {
            adjustment.notify["page-size"].connect (() => {
                Idle.add (() => {
                    if (!closed) {
                        update_canvas ();
                    }
                    return false;
                });
            });
        }

        var overlay = new Gtk.Overlay ();
        overlay.child = scroller;
        panel = new ConsoleStatusPanel ();
        panel.reconnect.connect (() => reconnect_requested ());
        overlay.add_overlay (panel);
        Ui.pack (this, overlay, true);
        panel.show_message (CONNECTING_TITLE, "Opening the console session.", CONNECTING_ICON, false, null, true);

        report ("connecting...");
        connect_session ();
    }

    public override bool connected { get { return is_connected; } }

    public override bool supports (string feature) {
        switch (feature) {
        // RFB carries no audio, Proxmox's VNC proxy no clipboard, and USB is
        // a SPICE extension. One framebuffer per connection: a guest with
        // two heads shows them side by side in it, so nothing to spread.
        case "scaling":
        case "console_scale":
        case "refresh":
        case "ctrl_alt_del":
        case "send_keys":
        case "view_only":
            return true;
        default:
            return false;
        }
    }

    public override bool is_scaled () {
        return scaling;
    }

    public override int scale_percent () {
        return console_scale;
    }

    // -- setup ---------------------------------------------------------------

    private void connect_session () {
        new Thread<bool> ("vnc-connect-" + title, () => {
            WebSocketStream stream;
            try {
                stream = new WebSocketStream (url, headers, transport);
            } catch (Error e) {
                var reason = Rfb.friendly_reason (e);
                Idle.add (() => { on_closed (reason); return false; });
                return false;
            }
            var made = new RfbClient (stream, password, true, title);
            made.resized.connect ((w, h) => Idle.add (() => { on_resize (); return false; }));
            made.damaged.connect ((x, y, w, h) => {
                made.lock_framebuffer ();
                screen.damaged (x, y, w, h);
                made.unlock_framebuffer ();
                var now = get_monotonic_time ();
                if (update_since == 0) {
                    update_since = now;
                } else if (now - update_since > LONGEST_UPDATE_US) {
                    update_since = now;
                    queue_redraw ();
                }
            });
            made.updated.connect (() => {
                update_since = 0;
                queue_redraw ();
            });
            made.status.connect ((text) => Idle.add (() => { report (text); return false; }));
            made.failed.connect ((text) => Idle.add (() => { report ("error: " + text); return false; }));
            made.bell.connect (() => Idle.add (() => {
                get_display ().beep ();
                return false;
            }));
            made.closed.connect ((reason) => Idle.add (() => { on_closed (reason); return false; }));
            Idle.add (() => {
                if (closed) {
                    made.stop ();
                    return false;
                }
                client = made;
                made.start ();
                return false;
            });
            return true;
        });
    }

    // -- rendering -----------------------------------------------------------

    private void on_resize () {
        if (closed || client == null) {
            return;
        }
        // The guest picked a new resolution, so the canvas is a different
        // size even though the zoom did not change. Sizing the area is
        // update_canvas's job alone.
        update_canvas ();
        is_connected = true;
        panel.hide_message ();
        area.queue_draw ();
    }

    /* The RFB thread: coalesce into one redraw per frame. */
    private void queue_redraw () {
        if (closed || !AtomicInt.compare_and_exchange (ref pending_redraw, 0, 1)) {
            return;
        }
        Idle.add (() => {
            AtomicInt.set (ref pending_redraw, 0);
            if (!closed) {
                area.queue_draw ();
            }
            return false;
        });
    }

    private void guest_size (out int width, out int height) {
        width = 0;
        height = 0;
        if (client == null) {
            return;
        }
        client.lock_framebuffer ();
        width = client.width;
        height = client.height;
        client.unlock_framebuffer ();
    }

    /* What the picture is scaled by before the zoom. Measured against the
     * scroller: the area is the canvas, made as large as the picture, so
     * measuring against it would be measuring against the answer. */
    private double fit_scale (int guest_w, int guest_h) {
        var view_w = scroller.get_width ();
        var view_h = scroller.get_height ();
        if (guest_w == 0 || guest_h == 0 || view_w <= 1 || view_h <= 1) {
            return 1.0;
        }
        var fit = double.min ((double) view_w / guest_w, (double) view_h / guest_h);
        // Never enlarge without scaling on, but do shrink rather than let
        // the guest screen run off the edge of the tab.
        return scaling ? fit : double.min (1.0, fit);
    }

    /* Guest pixels to widget pixels. The one place the geometry is worked
     * out; drawing and the pointer both go through it, so they cannot drift
     * apart at any zoom. */
    private void scale_factors (int guest_w, int guest_h, out double scale, out double offset_x,
                                out double offset_y) {
        scale = 1.0;
        offset_x = 0;
        offset_y = 0;
        if (guest_w == 0 || guest_h == 0) {
            return;
        }
        scale = fit_scale (guest_w, guest_h) * console_scale / 100.0;
        // Whole pixels, or a picture at its own size falls between them.
        offset_x = Math.floor (double.max (0, (area.get_width () - guest_w * scale) / 2));
        offset_y = Math.floor (double.max (0, (area.get_height () - guest_h * scale) / 2));
    }

    /* Ask for as much room as the picture needs, and no more. A request the
     * viewport can already satisfy is not made at all (-1); only a zoom past
     * the viewport makes the area the bigger thing. Only set on change. */
    private void update_canvas () {
        int guest_w, guest_h;
        guest_size (out guest_w, out guest_h);
        if (guest_w == 0 || guest_h == 0) {
            return;
        }
        var scale = fit_scale (guest_w, guest_h) * console_scale / 100.0;
        var want_w = (int) Math.ceil (guest_w * scale);
        var want_h = (int) Math.ceil (guest_h * scale);
        var w = want_w > scroller.get_width () ? want_w : -1;
        var h = want_h > scroller.get_height () ? want_h : -1;
        if (w != request_w || h != request_h) {
            request_w = w;
            request_h = h;
            area.set_size_request (w, h);
        }
    }

    private void on_draw (Gtk.Snapshot snapshot) {
        if (closed || client == null) {
            return;
        }
        double scale = 1, offset_x = 0, offset_y = 0;
        client.lock_framebuffer ();
        var width = client.width;
        var height = client.height;
        var usable = width > 0 && height > 0 && client.framebuffer.length >= width * height * 4;
        if (usable) {
            uint8* pixels = client.framebuffer;
            if (!screen.shows (pixels, width, height)) {
                screen.set_source (pixels, GuestPicture.FORMAT_XRGB, width * 4, 0, 0, width, height);
            }
            scale_factors (width, height, out scale, out offset_x, out offset_y);
            // A display scaled by a fraction scales the picture too.
            var density = area.get_native ().get_surface ().scale;
            screen.refresh (scale == 1.0 && density == Math.floor (density));
        }
        client.unlock_framebuffer ();
        if (!usable) {
            return;
        }
        var offline = !is_connected || pending;
        if (offline) {
            // Stale or about to be: grey it so it does not read as live.
            GuestView.push_grey (snapshot);
        }
        screen.draw (snapshot, offset_x, offset_y, width * scale, height * scale);
        if (offline) {
            snapshot.pop ();
        }
    }

    // -- the view menu -------------------------------------------------------

    /* RFB input is client-driven, so not sending is the whole of it. */
    public override bool set_view_only (bool enabled) {
        no_input = enabled;
        return true;
    }

    public override bool set_scaling (bool enabled) {
        scaling = enabled;
        update_canvas ();
        area.queue_draw ();
        return true;
    }

    /* Magnification only: RFB gives no way to ask the guest for another
     * resolution, so the server sends as much as before. The pointer needs
     * nothing extra; it divides by the same scale drawing multiplies by. */
    public override void set_console_scale (int percent) {
        console_scale = ConsoleScale.clamp (percent);
        update_canvas ();
        area.queue_draw ();
    }

    public override void refresh_framebuffer () {
        if (client != null) {
            client.request_update (false);
        }
    }

    /* Throughput, frame rate and resolution. No round trip: the server holds
     * an incremental update until something changes, so timing one measures
     * guest idleness rather than the network. */
    public override bool telemetry (out Telemetry sample) {
        sample = { -1, -1, "", "" };
        if (client == null || client.width == 0) {
            return false;
        }
        var now = get_monotonic_time ();
        var total = client.bytes_in;
        var frames = client.frames;
        var counts = client.encodings ();
        if (last_sample >= 0 && now > last_sample) {
            var elapsed = (now - last_sample) / 1000000.0;
            sample.rate = (total - last_bytes) / elapsed;
            sample.fps = (frames - last_frames) / elapsed;
        }
        last_sample = now;
        last_bytes = total;
        last_frames = frames;
        // Which encoding the server chose since the last sample, which need
        // not be one we asked for.
        string? busiest = null;
        uint most = 0;
        counts.foreach ((name, count) => {
            var recent = count - last_encodings.lookup (name);
            if (recent > most) {
                most = recent;
                busiest = name;
            }
        });
        last_encodings = counts;
        if (busiest != null) {
            encoding = busiest;
        }
        sample.codec = encoding;
        sample.size = "%dx%d".printf (client.width, client.height);
        return true;
    }

    // -- input ---------------------------------------------------------------

    private void widget_to_guest (double x, double y, out int guest_x, out int guest_y) {
        int guest_w, guest_h;
        guest_size (out guest_w, out guest_h);
        double scale, offset_x, offset_y;
        scale_factors (guest_w, guest_h, out scale, out offset_x, out offset_y);
        if (scale <= 0 || guest_w == 0) {
            guest_x = last_x;
            guest_y = last_y;
            return;
        }
        // Clamped to the image, not the widget: a letterboxed console's
        // margins are not guest screen.
        guest_x = ((int) ((x - offset_x) / scale)).clamp (0, guest_w - 1);
        guest_y = ((int) ((y - offset_y) / scale)).clamp (0, guest_h - 1);
        last_x = guest_x;
        last_y = guest_y;
    }

    private bool on_button (Gdk.Event event) {
        var type = event.get_event_type ();
        if (type != Gdk.EventType.BUTTON_PRESS && type != Gdk.EventType.BUTTON_RELEASE) {
            return false;
        }
        if (client == null || view_only) {
            return false;
        }
        area.grab_focus ();
        var number = ((Gdk.ButtonEvent) event).get_button ();
        if (number > 7) {
            return false;
        }
        var bit = (uint8) (1 << (number - 1));
        if (type == Gdk.EventType.BUTTON_PRESS) {
            button_mask |= bit;
        } else {
            button_mask &= ~bit;
        }
        int gx, gy;
        widget_to_guest (pointer_x, pointer_y, out gx, out gy);
        client.send_pointer (gx, gy, button_mask);
        return true;
    }

    private void on_motion (double x, double y) {
        pointer_x = x;
        pointer_y = y;
        if (client == null || view_only) {
            return;
        }
        int gx, gy;
        widget_to_guest (x, y, out gx, out gy);
        client.send_pointer (gx, gy, button_mask);
    }

    /* RFB models the wheel as buttons 4-7, pressed and released. */
    private bool on_scroll (double dx, double dy) {
        if (client == null || view_only) {
            return false;
        }
        int button;
        if (dy < 0) {
            button = 4;
        } else if (dy > 0) {
            button = 5;
        } else if (dx < 0) {
            button = 6;
        } else if (dx > 0) {
            button = 7;
        } else {
            return true;
        }
        int gx, gy;
        widget_to_guest (pointer_x, pointer_y, out gx, out gy);
        client.send_pointer (gx, gy, button_mask | (uint8) (1 << (button - 1)));
        client.send_pointer (gx, gy, button_mask);
        return true;
    }

    private bool on_key (uint keyval, bool pressed) {
        if (client == null || view_only) {
            return false;
        }
        client.send_key (keyval, pressed);
        return true;
    }

    /* RFB carries keysyms directly, so the whole Send Key menu works here. */
    public override bool send_keys (uint32[] keysyms) {
        if (view_only) {
            report ("view only: keys are not sent");
            return false;
        }
        if (client == null) {
            report ("not connected");
            return false;
        }
        client.send_key_click (keysyms);
        return true;
    }

    public override bool send_ctrl_alt_del () {
        return send_keys (Keys.CTRL_ALT_DEL);
    }

    public override void grab_focus_display () {
        area.grab_focus ();
    }

    /* No pointer grab to drop: dropping keyboard focus is the release. Any
     * buttons the guest thinks are held are let go where the pointer is. */
    public override void release_input () {
        if (client != null && button_mask != 0) {
            button_mask = 0;
            client.send_pointer (last_x, last_y, 0);
        }
        base.release_input ();
    }

    // -- lifecycle -----------------------------------------------------------

    public override Gdk.Texture? picture () {
        if (client == null) {
            return null;
        }
        Gdk.Texture? texture = null;
        client.lock_framebuffer ();
        var width = client.width;
        var height = client.height;
        if (width > 0 && height > 0 && client.framebuffer.length >= width * height * 4) {
            texture = new Gdk.MemoryTexture (width, height, Gdk.MemoryFormat.B8G8R8X8,
                                             new Bytes (client.framebuffer[0:width * height * 4]), width * 4);
        }
        client.unlock_framebuffer ();
        return texture;
    }

    public override void show_pending_state (string heading, string detail = "") {
        if (closed) {
            return;
        }
        pending = true;
        panel.show_message (heading, detail, "network-offline-symbolic", false, null, true);
        area.queue_draw ();
    }

    public override void clear_pending_state () {
        if (!pending) {
            return;
        }
        pending = false;
        if (is_connected) {
            panel.hide_message ();
        }
        area.queue_draw ();
    }

    /* The inventory poll drives this rather than waiting for the protocol
     * to notice the guest has gone. */
    public override void show_guest_state (string status) {
        if (closed) {
            return;
        }
        is_connected = false;
        release_input ();
        var state = GuestState.describe (status);
        panel.show_message (state.title, state.detail, state.icon, false);
        area.queue_draw ();
    }

    /* Show the panel rather than leaving the last frame frozen. */
    private void on_closed (string reason) {
        if (closed) {
            return;
        }
        var was_connected = is_connected;
        is_connected = false;
        panel.show_message ("Connection closed", reason);
        area.queue_draw ();
        report (reason);
        if (was_connected) {
            disconnected (reason);
        }
    }

    public override void shutdown () {
        closed = true;
        if (client != null) {
            client.stop ();
            client = null;
        }
    }
}

}
