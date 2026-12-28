/* A console over Slipstream: H.264 straight from the node the VM runs on,
 * without a proxy, and nothing to install in the guest.
 *
 * The node needs the slip-proxmox package, and each VM has to be switched
 * on there once ("slip-proxmox on ID"). It checks who may see a VM with
 * Proxmox itself, for which the login ticket this client holds is enough,
 * and shows the node's own certificate, whose fingerprint the API tells.
 *
 * The library's callbacks come from its own threads. What they bring is
 * copied under a lock and looked at on the main one. */

namespace Proxima {

public class SlipConsoleOptions {
    public string address = "";
    /* The node's certificate, or "" to ask about it. */
    public string fingerprint = "";
    public ProxmoxApi? api;
    public bool scale_to_fit = true;
    public int console_scale = 100;
    public bool auto_resize = true;
    public bool share_clipboard = true;
    public bool play_audio = true;
    public bool share_microphone = false;
    public bool allow_file_transfer = true;
    public bool view_only = false;
    /* A position in BandwidthLimit.MBPS. */
    public int bandwidth = 0;
}

public class SlipConsole : ConsoleView {
    /* It ended before there was a picture; `reason` says why. */
    public signal void never_opened (string reason);

    public SlipConsoleOptions options;

    private Slip.Client? client;
    private bool closed;
    private bool is_connected;
    private bool was_connected;
    private bool over;
    private bool takes_microphone;
    private Slip.Takes takes;
    private string tried_ticket = "";

    // Written by the library's thread, under the lock.
    private Mutex incoming_lock;
    private uint8[] incoming = {};
    private int incoming_width;
    private int incoming_height;
    private Slip.Rect[] changed = {};
    private bool scheduled;

    // What the widget reads. The main thread's alone.
    private uint8[] shown = {};
    private int shown_width;
    private int shown_height;

    private GuestView view;
    private ConsoleStatusPanel panel;
    private TransferPanel transfers;
    private Gdk.Clipboard clipboard;
    private ulong clipboard_handler;
    private Gdk.ContentProvider? from_guest;

    public SlipConsole (string guest_key, string title, SlipConsoleOptions options) {
        Object (orientation: Gtk.Orientation.VERTICAL, protocol: "slipstream", guest_key: guest_key, title: title);
        this.options = options;
        options.console_scale = ConsoleScale.clamp (options.console_scale);
        no_input = options.view_only;

        view = new GuestView ();
        view.whole_frames = true;
        view.view_only = no_input;
        apply_scale ();
        view.pointer_moved.connect ((x, y) => {
            if (client != null) {
                client.mouse_move (0, x, y);
            }
        });
        view.pointer_pushed.connect ((dx, dy) => {
            if (client != null) {
                client.mouse_motion (dx, dy);
            }
        });
        view.button.connect (on_button);
        view.wheel.connect ((down) => {
            if (client != null) {
                client.wheel (0, down ? 120 : -120);
            }
        });
        view.key.connect ((scancode, pressed) => {
            if (client != null) {
                client.key_scancode (scancode, pressed);
            }
        });
        view.shortcut.connect ((scancode) => window_shortcut (view, scancode));
        view.size_wanted.connect (on_size_wanted);

        var overlay = new Gtk.Overlay ();
        overlay.child = view;
        panel = new ConsoleStatusPanel ();
        panel.reconnect.connect (() => reconnect_requested ());
        overlay.add_overlay (panel);
        transfers = new TransferPanel ();
        transfers.canceled.connect ((id) => {
            if (client != null) {
                client.cancel_transfer (id);
            }
        });
        overlay.add_overlay (transfers);
        accept_files ();
        Ui.pack (this, overlay, true);
        panel.show_message (CONNECTING_TITLE, "Opening the console session.", CONNECTING_ICON, false, null, true);

        clipboard = get_clipboard ();
        clipboard_handler = clipboard.changed.connect (() => offer_clipboard.begin ());

        report ("connecting...");
        connect_session ();
    }

    public override bool connected { get { return is_connected; } }
    /* Whether the guest's agent runs is not told; the switch is what counts. */
    public override bool agent_connected { get { return is_connected; } }

    public override bool supports (string feature) {
        switch (feature) {
        case "scaling":
        case "console_scale":
        case "auto_resize":
        case "ctrl_alt_del":
        case "send_keys":
        case "view_only":
        case "clipboard":
        case "audio":
        case "microphone":
        case "file_transfer":
        case "bandwidth_limit":
            return true;
        default:
            return false;
        }
    }

    // -- the session -----------------------------------------------------------

    private Slip.Settings settings () {
        var wanted = Slip.default_settings ();
        // As fast as the node allows; the screen here is the limit.
        wanted.fps = 0;
        wanted.sound = options.play_audio;
        var limit = BandwidthLimit.MBPS[options.bandwidth];
        wanted.bitrate_mbps = limit < 0 ? Slip.NO_LIMIT : (uint32) limit;
        return wanted;
    }

    private void connect_session () {
        tried_ticket = options.api != null ? options.api.ticket ?? "" : "";
        var user = options.api != null ? options.api.username ?? "" : "";
        Slip.Options o = {};
        o.abi = Slip.ABI;
        o.address = options.address;
        o.user = user;
        o.password = tried_ticket;
        o.fingerprint = options.fingerprint != "" ? options.fingerprint : null;
        o.clipboard = true;
        o.settings = settings ();
        o.user_data = this;
        o.on_event = on_event;
        o.on_picture = on_picture;
        unowned string reason;
        client = Slip.Client.connect (&o, out reason);
        if (client == null) {
            var why = reason;
            Idle.add (() => { ended (why); return false; });
            return;
        }
        client.microphone (options.share_microphone);
    }

    // On the library's threads. It is closed before this object goes.

    private static void on_picture (void* data, Slip.Picture* picture) {
        ((SlipConsole) data).take_picture (picture);
    }

    private void take_picture (Slip.Picture* picture) {
        if (picture->screen != 0) {
            return;
        }
        var width = (int) picture->width;
        var height = (int) picture->height;
        incoming_lock.lock ();
        if (width != incoming_width || height != incoming_height) {
            incoming = new uint8[width * height * 4];
            incoming_width = width;
            incoming_height = height;
            changed = {};
        }
        for (size_t i = 0; i < picture->changed_count; i++) {
            copy_rect (picture->pixels, picture->stride, incoming, width, picture->changed[i]);
            changed += picture->changed[i];
        }
        var wake = !scheduled;
        scheduled = true;
        incoming_lock.unlock ();
        if (wake) {
            Idle.add (() => { show_picture (); return false; }, Priority.HIGH_IDLE);
        }
    }

    private static void copy_rect (uint8* from, size_t stride, uint8* to, int width, Slip.Rect area) {
        for (uint y = area.y; y < area.y + area.height; y++) {
            Memory.copy (to + ((size_t) y * width + area.x) * 4, from + y * stride + (size_t) area.x * 4,
                         (size_t) area.width * 4);
        }
    }

    private static void on_event (void* data, Slip.Event* event) {
        var self = (SlipConsole) data;
        if (event->kind == Slip.Kind.CURSOR) {
            self.take_cursor (event->cursor);
            return;
        }
        if (event->kind == Slip.Kind.COPIED_IMAGE) {
            var copy = new uint8[event->size];
            Memory.copy (copy, event->data, event->size);
            var png = new Bytes.take ((owned) copy);
            Idle.add (() => { self.take_image (png); return false; });
            return;
        }
        if (event->kind == Slip.Kind.TRANSFER || event->kind == Slip.Kind.TRANSFER_ENDED) {
            Slip.Transfer now = *event->transfer;
            var name = now.name;
            var ends = event->kind == Slip.Kind.TRANSFER_ENDED;
            var why = event->text;
            Idle.add (() => { self.follow_transfer (now, name, ends, why); return false; });
            return;
        }
        var kind = event->kind;
        var flag = event->flag;
        var number = event->number;
        var text = event->text ?? "";
        Idle.add (() => {
            if (!self.closed) {
                self.handle (kind, flag, number, text);
            }
            return false;
        });
    }

    private void take_cursor (Slip.Cursor* cursor) {
        if (cursor == null) {
            Idle.add (() => { view.hide_guest_cursor (); return false; });
            return;
        }
        // GTK wants red first, and colors that alpha has not dimmed yet.
        var count = (int) (cursor->width * cursor->height);
        var pixels = new uint8[count * 4];
        for (int i = 0; i < count; i++) {
            uint8* from = cursor->pixels + i * 4;
            uint alpha = from[3];
            for (int c = 0; c < 3; c++) {
                pixels[i * 4 + c] = alpha == 0 ? 0 : (uint8) uint.min (255, (from[2 - c] * 255 + alpha / 2) / alpha);
            }
            pixels[i * 4 + 3] = (uint8) alpha;
        }
        var bytes = new Bytes.take ((owned) pixels);
        var width = (int) cursor->width;
        var height = (int) cursor->height;
        var hot_x = (int) cursor->hot_x;
        var hot_y = (int) cursor->hot_y;
        Idle.add (() => { view.set_guest_cursor (bytes, width, height, hot_x, hot_y); return false; });
    }

    // Back on the main thread.

    private void show_picture () {
        if (closed) {
            return;
        }
        incoming_lock.lock ();
        scheduled = false;
        var areas = (owned) changed;
        changed = {};
        var resized = incoming_width != shown_width || incoming_height != shown_height;
        if (resized) {
            view.clear_source ();
            shown = incoming;
            shown_width = incoming_width;
            shown_height = incoming_height;
        } else {
            foreach (var area in areas) {
                copy_rect (incoming, (size_t) shown_width * 4, shown, shown_width, area);
            }
        }
        incoming_lock.unlock ();
        if (resized) {
            view.set_source (shown, GuestPicture.FORMAT_XRGB, shown_width * 4, 0, 0, shown_width, shown_height);
        } else {
            foreach (var area in areas) {
                view.damaged ((int) area.x, (int) area.y, (int) area.width, (int) area.height);
            }
        }
    }

    private void handle (Slip.Kind kind, bool flag, uint32 number, string text) {
        switch (kind) {
        case Slip.Kind.STATUS:
            panel.show_message (CONNECTING_TITLE, text, CONNECTING_ICON, false, null, true);
            break;
        case Slip.Kind.CONNECTED:
            is_connected = true;
            was_connected = true;
            view.stale_picture = pending;
            view.lock_when_hidden = client != null && client.takes_motion ();
            if (!pending) {
                panel.hide_message ();
            }
            report ("connected");
            view.announce_size ();
            offer_clipboard.begin ();
            agent_changed (true);
            capabilities_changed ();
            break;
        case Slip.Kind.ACCEPTS:
            takes_microphone = flag;
            takes = (Slip.Takes) number;
            capabilities_changed ();
            offer_clipboard.begin ();
            break;
        case Slip.Kind.NOTICE:
            report (text);
            break;
        case Slip.Kind.RECORDING:
            if (is_connected && options.share_microphone) {
                report (flag ? "the guest is recording from your microphone" : "connected");
            }
            break;
        case Slip.Kind.LOST:
            is_connected = false;
            view.stale_picture = true;
            panel.show_message ("Connection lost", "Trying to reach the node again.", CONNECTING_ICON, false, null, true);
            report ("connection lost, trying again");
            break;
        case Slip.Kind.LOGIN:
            // Tickets last two hours, and the one held now may be newer.
            var ticket = options.api != null ? options.api.ticket ?? "" : "";
            if (ticket != "" && ticket != tried_ticket) {
                tried_ticket = ticket;
                client.login (options.api.username ?? "", ticket);
            } else {
                ended (text != "" ? text : "The node wants a login.");
            }
            break;
        case Slip.Kind.TRUST:
            ask_trust (flag, text);
            break;
        case Slip.Kind.ASK:
            is_connected = false;
            view.stale_picture = true;
            panel.show_message (flag ? "Console in use elsewhere" : "Console closed", text,
                                "dialog-warning-symbolic", false,
                                { new PanelAction (flag ? "Take It Back" : "Reconnect", () => {
                                    if (client != null) {
                                        client.again ();
                                    }
                                }) });
            report (text);
            break;
        case Slip.Kind.ENDED:
            ended (text);
            break;
        case Slip.Kind.CLIPBOARD:
            if (options.share_clipboard && text != "") {
                var value = Value (typeof (string));
                value.set_string (text);
                from_guest = new Gdk.ContentProvider.for_value (value);
                clipboard.set_content (from_guest);
            }
            break;
        default:
            break;
        }
    }

    private void take_image (Bytes png) {
        if (closed || !options.share_clipboard) {
            return;
        }
        try {
            var value = Value (typeof (Gdk.Texture));
            value.set_object (Gdk.Texture.from_bytes (png));
            from_guest = new Gdk.ContentProvider.for_value (value);
            clipboard.set_content (from_guest);
        } catch (Error e) {
            debug ("the guest's image could not be read: %s", e.message);
        }
    }

    private void ask_trust (bool changed_identity, string identity) {
        var lines = new StringBuilder ();
        for (int i = 0; i < identity.length; i += 4) {
            lines.append (identity.substring (i, int.min (4, identity.length - i)));
            lines.append (i == 28 ? "\n" : " ");
        }
        panel.show_message (changed_identity ? "This is not the node it was" : "Unknown node",
                            "Proxmox did not say how to recognize this node's Slipstream service. Its identity is\n\n"
                            + lines.str.strip (), "dialog-warning-symbolic", false,
                            { new PanelAction ("Trust It", () => {
                                if (client != null) {
                                    client.trust ();
                                }
                            }) });
        report ("waiting for a decision");
    }

    private void ended (string reason) {
        if (closed || over) {
            return;
        }
        over = true;
        is_connected = false;
        view.stale_picture = true;
        view.release_input ();
        close_client ();
        transfers.clear ();
        panel.show_message (was_connected ? "Connection closed" : "Could not open the console", reason);
        report (reason);
        agent_changed (false);
        if (was_connected) {
            disconnected (reason);
        } else {
            never_opened (reason);
        }
    }

    /* Saying goodbye takes a moment, which the window should not wait for. */
    private void close_client () {
        if (client == null) {
            return;
        }
        var self = this;  // the callbacks need it until this is done
        var old = new Closing ((owned) client);
        client = null;
        new Thread<bool> ("slip-close", () => {
            old.client = null;
            // Let go of on the main thread, where widgets belong.
            Idle.add (() => { self = null; return false; });
            return true;
        });
    }

    private class Closing {
        public Slip.Client? client;
        public Closing (owned Slip.Client? client) {
            this.client = (owned) client;
        }
    }

    // -- input -------------------------------------------------------------------

    private void on_button (GuestView.Button which, bool pressed) {
        if (client == null) {
            return;
        }
        switch (which) {
        case GuestView.Button.LEFT: client.mouse_button (Slip.Button.LEFT, pressed); break;
        case GuestView.Button.RIGHT: client.mouse_button (Slip.Button.RIGHT, pressed); break;
        case GuestView.Button.MIDDLE: client.mouse_button (Slip.Button.MIDDLE, pressed); break;
        case GuestView.Button.SIDE: client.mouse_button (Slip.Button.BACK, pressed); break;
        case GuestView.Button.EXTRA: client.mouse_button (Slip.Button.FORWARD, pressed); break;
        }
    }

    private void on_size_wanted (int width, int height) {
        if (client == null || !options.auto_resize) {
            return;
        }
        Slip.Screen wanted = {};
        // What every guest driver takes.
        wanted.width = width & ~7;
        wanted.height = height & ~1;
        client.change_screens (&wanted, 1);
    }

    private async void offer_clipboard () {
        if (client == null || !is_connected || !options.share_clipboard || clipboard.content == from_guest && from_guest != null) {
            return;
        }
        var formats = clipboard.formats;
        if (!formats.contain_gtype (typeof (string)) && !formats.contain_mime_type ("text/plain;charset=utf-8")
            && !formats.contain_mime_type ("text/plain")) {
            if (Slip.Takes.IMAGES in takes
                && (formats.contain_gtype (typeof (Gdk.Texture)) || formats.contain_mime_type ("image/png"))) {
                yield offer_image ();
            }
            return;
        }
        try {
            var text = yield clipboard.read_text_async (null);
            if (text != null && text != "" && client != null && options.share_clipboard) {
                client.clipboard (text.replace ("\r\n", "\n"));
            }
        } catch (Error e) {
            debug ("clipboard text not read: %s", e.message);
        }
    }

    private async void offer_image () {
        try {
            var picture = yield clipboard.read_texture_async (null);
            if (picture == null) {
                return;
            }
            // Packing a large one takes a moment, which the window should not wait for.
            Bytes? png = null;
            var thread = new Thread<bool> ("slip-image", () => {
                png = picture.save_to_png_bytes ();
                Idle.add (offer_image.callback);
                return true;
            });
            yield;
            thread.join ();
            if (client != null && options.share_clipboard) {
                client.copy_image (png.get_data (), png.get_size ());
            }
        } catch (Error e) {
            debug ("clipboard image not read: %s", e.message);
        }
    }

    // -- dropped files -------------------------------------------------------------

    private void accept_files () {
        var drop = new Gtk.DropTarget (typeof (Gdk.FileList), Gdk.DragAction.COPY);
        drop.accept.connect ((offer) => options.allow_file_transfer && !view_only && file_transfer_available ()
                                        && offer.formats.contain_gtype (typeof (Gdk.FileList)));
        drop.drop.connect ((value, x, y) => {
            string[] paths = {};
            foreach (var file in ((Gdk.FileList) value.get_boxed ()).get_files ()) {
                var path = file.get_path ();
                if (path != null) {
                    paths += path;
                }
            }
            if (paths.length == 0 || client == null || !options.allow_file_transfer) {
                return false;
            }
            client.send_files ((char**) paths, paths.length);
            return true;
        });
        view.add_controller (drop);
    }

    private void follow_transfer (Slip.Transfer now, string name, bool ends, string? why) {
        if (closed || over) {
            return;
        }
        if (!ends) {
            transfers.show_transfer (now.id, name, now.done, now.total);
            return;
        }
        transfers.remove_transfer (now.id);
        if (why != null) {
            report ("could not send %s: %s".printf (name, why));
        } else if (now.done < now.total) {
            report ("canceled sending %s".printf (name));
        } else if (now.dropped) {
            report ("sent %s".printf (name));
        }
    }

    public override bool file_transfer_available () {
        return is_connected && Slip.Takes.DROPS in takes;
    }

    public override bool send_keys (uint32[] keysyms) {
        if (view_only) {
            report ("view only: keys are not sent");
            return false;
        }
        if (client == null || !is_connected) {
            report ("not connected");
            return false;
        }
        view.send_keysyms (keysyms);
        return true;
    }

    public override bool send_ctrl_alt_del () {
        return send_keys (Keys.CTRL_ALT_DEL);
    }

    public override void grab_focus_display () {
        view.grab_focus ();
    }

    public override void release_input () {
        view.release_input ();
        base.release_input ();
    }

    // -- the view menu and the switches ------------------------------------------

    private void apply_scale () {
        view.fit = options.scale_to_fit || options.console_scale != 100;
        view.zoom = options.console_scale;
    }

    public override bool is_scaled () {
        return options.scale_to_fit;
    }

    public override bool is_auto_resizing () {
        return options.auto_resize;
    }

    public override int scale_percent () {
        return options.console_scale;
    }

    public override bool set_view_only (bool enabled) {
        no_input = enabled;
        view.view_only = enabled;
        return true;
    }

    public override bool set_scaling (bool enabled) {
        options.scale_to_fit = enabled;
        apply_scale ();
        return true;
    }

    public override bool set_auto_resize (bool enabled) {
        options.auto_resize = enabled;
        if (enabled) {
            view.announce_size ();
        }
        return true;
    }

    /* Asks the guest for fewer pixels, and draws those larger. */
    public override void set_console_scale (int percent) {
        options.console_scale = ConsoleScale.clamp (percent);
        apply_scale ();
    }

    /* The virtual machine has a sound card of Slipstream's. */
    public override bool microphone_available () {
        return takes_microphone;
    }

    public override bool set_switch (string name, bool enabled) {
        switch (name) {
        case "clipboard":
            options.share_clipboard = enabled;
            offer_clipboard.begin ();
            return true;
        case "audio":
            options.play_audio = enabled;
            settings_changed ();
            return true;
        case "file_transfer":
            options.allow_file_transfer = enabled;
            return true;
        case "microphone":
            options.share_microphone = enabled;
            if (client != null) {
                client.microphone (enabled);
            }
            return true;
        default:
            return false;
        }
    }

    private void settings_changed () {
        if (client != null) {
            var wanted = settings ();
            client.change_settings (&wanted);
        }
    }

    public override int bandwidth_index () {
        return options.bandwidth;
    }

    public override bool set_bandwidth_index (int index) {
        if (index != options.bandwidth) {
            options.bandwidth = index;
            settings_changed ();
        }
        return true;
    }

    public override bool telemetry (out Telemetry sample) {
        sample = { -1, -1, "", "" };
        Slip.Stats stats = {};
        if (client == null || !client.get_stats (out stats)) {
            return false;
        }
        sample.rate = stats.mbps * 1000000 / 8;
        sample.fps = stats.fps;
        sample.codec = "H.264 (%s)".printf (stats.decoder);
        sample.size = "%ux%u".printf (stats.width, stats.height);
        return true;
    }

    // -- lifecycle ---------------------------------------------------------------

    public override Gdk.Texture? picture () {
        return shown_width > 0 ? view.picture () : null;
    }

    public override void show_pending_state (string heading, string detail = "") {
        if (closed) {
            return;
        }
        pending = true;
        view.stale_picture = true;
        panel.show_message (heading, detail, "network-offline-symbolic", false, null, true);
    }

    public override void clear_pending_state () {
        if (!pending) {
            return;
        }
        pending = false;
        view.stale_picture = !is_connected;
        if (is_connected) {
            panel.hide_message ();
        }
    }

    public override void show_guest_state (string status) {
        if (closed) {
            return;
        }
        is_connected = false;
        view.stale_picture = true;
        view.release_input ();
        var state = GuestState.describe (status);
        panel.show_message (state.title, state.detail, state.icon, false);
    }

    public override void shutdown () {
        if (closed) {
            return;
        }
        closed = true;
        clipboard.disconnect (clipboard_handler);
        view.clear_source ();
        close_client ();
    }
}

/* How far files are on their way, at the bottom of the console, each with a
 * way to stop it. The library tells of them only once they take a while. */
private class TransferPanel : Gtk.Box {
    public signal void canceled (uint64 id);

    private class Row {
        public uint64 id;
        public Gtk.Box box;
        public Gtk.Label label;
        public Gtk.ProgressBar bar;
    }

    private GenericArray<Row> rows = new GenericArray<Row> ();

    public TransferPanel () {
        Object (orientation: Gtk.Orientation.VERTICAL, spacing: 8);
        halign = Gtk.Align.CENTER;
        valign = Gtk.Align.END;
        margin_bottom = 24;
        add_css_class ("console-status");
        visible = false;
    }

    public void show_transfer (uint64 id, string name, uint64 done, uint64 total) {
        var row = find (id);
        if (row == null) {
            row = add_row (id);
        }
        row.label.label = "Sending %s: %s of %s".printf (name, format_size (done), format_size (total));
        row.bar.fraction = total > 0 ? ((double) done / total).clamp (0, 1) : 0;
    }

    public void remove_transfer (uint64 id) {
        var row = find (id);
        if (row != null) {
            remove (row.box);
            rows.remove (row);
        }
        visible = rows.length > 0;
    }

    public void clear () {
        while (rows.length > 0) {
            remove_transfer (rows[0].id);
        }
    }

    private Row? find (uint64 id) {
        foreach (var row in rows.data) {
            if (row.id == id) {
                return row;
            }
        }
        return null;
    }

    private Row add_row (uint64 id) {
        var row = new Row ();
        row.id = id;
        row.box = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 12);
        var text = new Gtk.Box (Gtk.Orientation.VERTICAL, 6);
        row.label = new Gtk.Label (null);
        row.label.ellipsize = Pango.EllipsizeMode.MIDDLE;
        row.label.width_chars = 40;
        row.label.max_width_chars = 40;
        row.label.xalign = 0;
        row.bar = new Gtk.ProgressBar ();
        Ui.pack (text, row.label);
        Ui.pack (text, row.bar);
        Ui.pack (row.box, text, true);
        var stop = new Gtk.Button.with_label ("Cancel");
        stop.valign = Gtk.Align.CENTER;
        stop.clicked.connect (() => canceled (id));
        Ui.pack (row.box, stop);
        Ui.pack (this, row.box);
        rows.add (row);
        visible = true;
        return row;
    }
}

}
