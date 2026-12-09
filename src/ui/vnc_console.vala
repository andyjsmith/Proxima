/* A VNC console over Proxmox's websocket proxy.
 *
 * The RFB client (console/rfb.vala) decodes into a 32bpp framebuffer on its
 * own thread; this wraps that memory in a cairo surface for each frame,
 * under the client's framebuffer lock, so the picture and the pointer mapping
 * always read one geometry. A guest that changes resolution swaps the buffer
 * on the RFB thread; wrapping at draw time rather than keeping a surface
 * means there is no window in which the two disagree. */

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

public class VncConsole : ConsoleView {
    private RfbClient? client;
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
    private int pending_damage;
    private int64 last_sample = -1;
    private uint64 last_bytes;
    private uint64 last_frames;
    private HashTable<string, uint> last_encodings = new HashTable<string, uint> (str_hash, str_equal);
    private string encoding = "";
    private int request_w = -2;
    private int request_h = -2;

    private Gtk.DrawingArea area;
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

        area = new Gtk.DrawingArea ();
        area.can_focus = true;
        area.hexpand = true;
        area.vexpand = true;
        area.add_events (Gdk.EventMask.BUTTON_PRESS_MASK | Gdk.EventMask.BUTTON_RELEASE_MASK
                         | Gdk.EventMask.POINTER_MOTION_MASK | Gdk.EventMask.SCROLL_MASK
                         | Gdk.EventMask.SMOOTH_SCROLL_MASK | Gdk.EventMask.KEY_PRESS_MASK
                         | Gdk.EventMask.KEY_RELEASE_MASK | Gdk.EventMask.ENTER_NOTIFY_MASK
                         | Gdk.EventMask.FOCUS_CHANGE_MASK);
        area.draw.connect (on_draw);
        area.button_press_event.connect (on_button);
        area.button_release_event.connect (on_button);
        area.motion_notify_event.connect (on_motion);
        area.scroll_event.connect (on_scroll);
        area.key_press_event.connect (on_key);
        area.key_release_event.connect (on_key);
        area.enter_notify_event.connect (() => { area.grab_focus (); return false; });

        // In a scroller so a picture magnified past the tab stays reachable.
        // Overlay scrolling, because a scrollbar that takes space shrinks the
        // viewport, changes the fit, and can decide whether it was needed: a
        // loop with nothing to settle it.
        scroller = new Gtk.ScrolledWindow (null, null);
        scroller.set_policy (Gtk.PolicyType.AUTOMATIC, Gtk.PolicyType.AUTOMATIC);
        scroller.overlay_scrolling = true;
        scroller.add (area);
        scroller.size_allocate.connect (() => update_canvas ());

        var overlay = new Gtk.Overlay ();
        overlay.add (scroller);
        panel = new ConsoleStatusPanel ();
        panel.reconnect.connect (() => reconnect_requested ());
        overlay.add_overlay (panel);
        pack_start (overlay, true, true, 0);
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
            made.damaged.connect (queue_damage);
            made.status.connect ((text) => Idle.add (() => { report (text); return false; }));
            made.failed.connect ((text) => Idle.add (() => { report ("error: " + text); return false; }));
            made.bell.connect (() => Idle.add (() => {
                var window = get_toplevel ().get_window ();
                if (window != null) {
                    window.beep ();
                }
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
    private void queue_damage (int x, int y, int width, int height) {
        if (closed || !AtomicInt.compare_and_exchange (ref pending_damage, 0, 1)) {
            return;
        }
        Idle.add (() => {
            AtomicInt.set (ref pending_damage, 0);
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
        var view_w = scroller.get_allocated_width ();
        var view_h = scroller.get_allocated_height ();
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
        offset_x = double.max (0, (area.get_allocated_width () - guest_w * scale) / 2);
        offset_y = double.max (0, (area.get_allocated_height () - guest_h * scale) / 2);
    }

    /* Ask for as much room as the picture needs, and no more. A request the
     * viewport can already satisfy is not made at all (-1); only a zoom past
     * the viewport makes the area the bigger thing. Only set on change: this
     * runs from the scroller's own size-allocate. */
    private void update_canvas () {
        int guest_w, guest_h;
        guest_size (out guest_w, out guest_h);
        if (guest_w == 0 || guest_h == 0) {
            return;
        }
        var scale = fit_scale (guest_w, guest_h) * console_scale / 100.0;
        var want_w = (int) Math.ceil (guest_w * scale);
        var want_h = (int) Math.ceil (guest_h * scale);
        var w = want_w > scroller.get_allocated_width () ? want_w : -1;
        var h = want_h > scroller.get_allocated_height () ? want_h : -1;
        if (w != request_w || h != request_h) {
            request_w = w;
            request_h = h;
            area.set_size_request (w, h);
        }
    }

    private bool on_draw (Cairo.Context context) {
        if (closed || client == null) {
            return false;
        }
        client.lock_framebuffer ();
        var width = client.width;
        var height = client.height;
        if (width > 0 && height > 0 && client.framebuffer.length >= width * height * 4) {
            var surface = new Cairo.ImageSurface.for_data (client.framebuffer, Cairo.Format.RGB24, width, height,
                                                           width * 4);
            double scale, offset_x, offset_y;
            scale_factors (width, height, out scale, out offset_x, out offset_y);
            context.save ();
            context.translate (offset_x, offset_y);
            context.scale (scale, scale);
            context.set_source_surface (surface, 0, 0);
            // GOOD is bilinear; at non-integer scales NEAREST turns small
            // text in the guest into noise.
            ((Cairo.Pattern) context.get_source ()).set_filter (scale != 1.0 ? Cairo.Filter.GOOD
                                                                              : Cairo.Filter.NEAREST);
            context.paint ();
            context.restore ();
            surface.finish ();
        }
        client.unlock_framebuffer ();
        if (!is_connected || pending) {
            // Stale or about to be: grey it so it does not read as live.
            draw_offline_effect (context, area.get_allocated_width (), area.get_allocated_height ());
        }
        return false;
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

    private bool on_button (Gdk.EventButton event) {
        if (client == null || view_only) {
            return false;
        }
        area.grab_focus ();
        if (event.button > 7) {
            return false;
        }
        var bit = (uint8) (1 << (event.button - 1));
        if (event.type == Gdk.EventType.BUTTON_PRESS) {
            button_mask |= bit;
        } else if (event.type == Gdk.EventType.BUTTON_RELEASE) {
            button_mask &= ~bit;
        } else {
            return false;  // the synthetic double and triple clicks
        }
        int gx, gy;
        widget_to_guest (event.x, event.y, out gx, out gy);
        client.send_pointer (gx, gy, button_mask);
        return true;
    }

    private bool on_motion (Gdk.EventMotion event) {
        if (client == null || view_only) {
            return false;
        }
        int gx, gy;
        widget_to_guest (event.x, event.y, out gx, out gy);
        client.send_pointer (gx, gy, button_mask);
        return true;
    }

    /* RFB models the wheel as buttons 4-7, pressed and released. */
    private bool on_scroll (Gdk.EventScroll event) {
        if (client == null || view_only) {
            return false;
        }
        int button;
        if (event.direction == Gdk.ScrollDirection.SMOOTH) {
            double dx, dy;
            event.get_scroll_deltas (out dx, out dy);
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
        } else {
            switch (event.direction) {
            case Gdk.ScrollDirection.UP: button = 4; break;
            case Gdk.ScrollDirection.DOWN: button = 5; break;
            case Gdk.ScrollDirection.LEFT: button = 6; break;
            case Gdk.ScrollDirection.RIGHT: button = 7; break;
            default: return false;
            }
        }
        int gx, gy;
        widget_to_guest (event.x, event.y, out gx, out gy);
        client.send_pointer (gx, gy, button_mask | (uint8) (1 << (button - 1)));
        client.send_pointer (gx, gy, button_mask);
        return true;
    }

    private bool on_key (Gdk.EventKey event) {
        if (client == null || view_only) {
            return false;
        }
        client.send_key (event.keyval, event.type == Gdk.EventType.KEY_PRESS);
        // Swallowed, so GTK does not also move the focus on Tab or fire
        // mnemonics while the guest has the keyboard.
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

    public override bool screenshot (string path) {
        if (client == null) {
            return false;
        }
        client.lock_framebuffer ();
        var ok = false;
        if (client.width > 0 && client.framebuffer.length >= client.width * client.height * 4) {
            var surface = new Cairo.ImageSurface.for_data (client.framebuffer, Cairo.Format.RGB24, client.width,
                                                           client.height, client.width * 4);
            ok = surface.write_to_png (path) == Cairo.Status.SUCCESS;
            surface.finish ();
        }
        client.unlock_framebuffer ();
        return ok;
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
