/* An embedded SPICE console driven from the Proxmox API -- proxima/console/
 * spice-gtk, linked directly.
 *
 * The parameters come from POST .../spiceproxy, the payload Proxmox would
 * otherwise hand over as a .vv file. None of its quirks are guessable:
 *
 *   * 'host' is not a hostname but an opaque proxy ticket; the network
 *     target is 'proxy'. spice-glib passes host through to the proxy.
 *   * 'host-subject' means the certificate subject is checked, not the
 *     hostname, which is that ticket and will never match.
 *   * The ticket in 'password' is short lived, so connect promptly. */

namespace Proxima {

/* A container that does not pass on its child's natural size. SpiceDisplay
 * reports the guest resolution as its natural size; packed straight into a
 * box that is a feedback loop -- the guest grows, the widget asks for more,
 * the layout grows, the guest is asked to grow -- until the guest runs out
 * of video memory and collapses to a minimum. virt-viewer uses the same
 * trick. */
public class DisplayHolder : Gtk.Bin {
    public const int MIN_WIDTH = 320;
    public const int MIN_HEIGHT = 240;

    public override void get_preferred_width (out int minimum, out int natural) {
        minimum = natural = MIN_WIDTH;
    }

    public override void get_preferred_height (out int minimum, out int natural) {
        minimum = natural = MIN_HEIGHT;
    }

    public override void get_preferred_width_for_height (int height, out int minimum, out int natural) {
        minimum = natural = MIN_WIDTH;
    }

    public override void get_preferred_height_for_width (int width, out int minimum, out int natural) {
        minimum = natural = MIN_HEIGHT;
    }

    public override void size_allocate (Gtk.Allocation allocation) {
        set_allocation (allocation);
        var child = get_child ();
        if (child != null && child.visible) {
            child.size_allocate (allocation);
        }
    }
}

public class SpiceConsoleOptions {
    public bool enable_audio = true;
    public bool auto_resize = true;
    public bool scale_to_fit = false;
    public int console_scale = 100;
    public bool share_clipboard = true;
    public bool play_audio = true;
    public bool capture_audio = false;
    public bool share_smartcard = false;
    public string shared_folder = "";
    public bool shared_folder_ro = true;
    public bool allow_file_transfer = true;
    public bool view_only = false;
    public string[] disable_effects = {};
    public int head_limit = 1;
    public int video_memory = 16;
}

public class SpiceConsole : ConsoleView {
    // How long to wait for the guest to answer a resize before going on.
    public const uint PRIMARY_SETTLE_MS = 1500;
    public const uint HEAD_WAIT_SECONDS = 5;
    public const int MAX_RETRIES = 3;

    public SpiceConsoleOptions options;
    public UsbRedirection? usb;
    public Spice.Session? session;

    private Spice.GtkSession? gtk_session;
    private JsonValue spice_params;
    private bool closed;
    private bool is_connected;
    private bool is_agent_connected;
    private GenericArray<Spice.Channel> channels = new GenericArray<Spice.Channel> ();
    private int64 last_sample = -1;
    private uint64 last_bytes;
    private int current_codec;
    private int current_compression;

    private Spice.Display? display;
    private DisplayHolder? holder;
    private Spice.DisplayChannel? display_channel;
    private Spice.MainChannel? main_channel;
    private Spice.RecordChannel? record_channel;
    private Spice.SmartcardChannel? smartcard_channel;
    private Gtk.TargetList? drop_targets;

    // Every display channel the guest offers and the heads they add up to.
    // The tab's head keeps `display`; the rest get a widget only while
    // something shows them.
    private HashTable<int, Spice.DisplayChannel> display_channels = new HashTable<int, Spice.DisplayChannel> (null, null);
    private int[] head_channels = {};
    private int[] head_monitors = {};
    private HashTable<int, Spice.Display> head_displays = new HashTable<int, Spice.Display> (null, null);
    private HashTable<int, ConsoleStatusPanel> head_panels = new HashTable<int, ConsoleStatusPanel> (null, null);
    private HashTable<int, uint> head_watchdogs = new HashTable<int, uint> (null, null);
    private HashTable<int, int64?> head_sizes = new HashTable<int, int64?> (null, null);
    private HashTable<int, int> reasserts = new HashTable<int, int> (null, null);
    private GenericArray<SettleWaiter> primary_waiters = new GenericArray<SettleWaiter> ();
    private HashTable<Gtk.Window, ulong> head_windows = new HashTable<Gtk.Window, ulong> (direct_hash, direct_equal);

    // The window this console is in and whether the pointer is on it:
    // together they decide who may have the keyboard.
    private Gtk.Window? toplevel_window;
    private ulong toplevel_handler;
    private bool pointer_inside;

    private Gtk.Box stack_area;
    private Gtk.Widget? placeholder_label;
    private ConsoleStatusPanel panel;

    private class SettleWaiter {
        public bool done;
        public PanelCallback callback;

        public SettleWaiter (owned PanelCallback callback) {
            this.callback = (owned) callback;
        }
    }

    public SpiceConsole (string guest_key, JsonValue spice_params, string title, SpiceConsoleOptions options) {
        Object (orientation: Gtk.Orientation.VERTICAL, protocol: "spice", guest_key: guest_key, title: title);
        this.spice_params = spice_params;
        this.options = options;
        options.console_scale = ConsoleScale.clamp (options.console_scale);
        no_input = options.view_only;
        hierarchy_changed.connect (on_hierarchy_changed);

        stack_area = new Gtk.Box (Gtk.Orientation.VERTICAL, 0);
        // Blank, only holding the space until the display arrives; the panel
        // says the waiting in the words the tab was already using.
        placeholder_label = new Gtk.Label ("");
        stack_area.pack_start (placeholder_label, true, true, 0);

        var overlay = new Gtk.Overlay ();
        overlay.add (stack_area);
        panel = new ConsoleStatusPanel ();
        panel.reconnect.connect (() => reconnect_requested ());
        overlay.add_overlay (panel);
        pack_start (overlay, true, true, 0);
        panel.show_message (CONNECTING_TITLE, "Opening the console session.", CONNECTING_ICON, false, null, true);

        session = build_session ();
        gtk_session = Spice.GtkSession.get (session);
        apply_clipboard ();
        usb = new UsbRedirection (session);
        usb.changed.connect (() => {
            if (!closed) {
                usb_changed ();
                capabilities_changed ();
            }
        });
        usb.plugged.connect ((key, label) => {
            if (!closed) {
                usb_plugged (key, label);
            }
        });
        usb.error.connect ((message) => report ("USB: " + message));
        foreach (var line in new string[] { usb.note, usb.advice }) {
            if (line != "") {
                info ("%s", line);
            }
        }
        session.channel_new.connect (on_channel_new);
        session.disconnected.connect (() => {
            set_agent (false);
            on_closed ("The SPICE session ended.");
        });

        var proxy = spice_params.get_str ("proxy");
        report ("connecting to %s".printf (proxy != "" ? proxy : "host"));
        if (!session.connect ()) {
            report ("spice_session_connect returned false");
        }
    }

    public override bool connected { get { return is_connected; } }
    public override bool agent_connected { get { return is_agent_connected; } }

    public override bool supports (string feature) {
        return feature != "refresh";
    }


    // -- the shared hooks ----------------------------------------------------

    public override UsbHost? usb_host () {
        return usb != null && usb.supported ? usb : null;
    }

    public override string[] smartcard_readers () {
        return host_smartcard_readers ();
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

    public override string[] disabled_effects () {
        return options.disable_effects;
    }

    /* Audio and the smartcard are fixed when the session is built, and so
     * is the shared folder; the rest apply to the live session. */
    public override bool switch_needs_rebuild (string name) {
        return name == "audio" || name == "smartcard";
    }

    public override bool set_switch (string name, bool enabled) {
        switch (name) {
        case "clipboard": return set_clipboard_enabled (enabled);
        case "audio": return set_audio_enabled (enabled);
        case "microphone": return set_microphone_enabled (enabled);
        case "smartcard": return set_smartcard_enabled (enabled);
        case "file_transfer": return set_file_transfer_enabled (enabled);
        default: return false;
        }
    }

    // -- the setup --------------------------------------------------------------

    private string param (string name) {
        var value = spice_params.get (name);
        if (value == null || value.is_null) {
            return "";
        }
        return value.as_string ("");
    }

    private Spice.Session build_session () {
        var made = new Spice.Session ();
        if (!(options.enable_audio && options.play_audio)) {
            // A broken audio pipeline (no autoaudiosink) can make spice-gtk
            // retry against dead objects and stall the main loop; off keeps
            // that away from the picture.
            made.enable_audio = false;
            info ("audio disabled");
        }
        if (options.shared_folder != "") {
            // spice-gtk serves the folder over WebDAV on the guest's webdav
            // port, and spice-webdavd in the guest mounts it. Construct-time,
            // hence the reconnect when it changes.
            made.shared_dir = options.shared_folder;
            made.share_dir_ro = options.shared_folder_ro;
            info ("sharing %s (%s)", options.shared_folder, options.shared_folder_ro ? "read only" : "writable");
        }
        if (options.share_smartcard) {
            // Read when the session is built; the channel only appears if the
            // server offers one too.
            made.enable_smartcard = true;
        }
        if (options.disable_effects.length > 0) {
            made.disable_effects = options.disable_effects;
        }
        // host is the Proxmox proxy ticket, passed through verbatim; port and
        // tls-port are strings in spice-glib, not ints.
        var host = param ("host");
        if (host != "") {
            made.host = host;
        }
        var port = param ("port");
        if (port != "") {
            made.port = port;
        }
        var tls_port = param ("tls-port");
        if (tls_port != "") {
            made.tls_port = tls_port;
        }
        var password = param ("password");
        if (password != "") {
            made.password = password;
        }
        var proxy = param ("proxy");
        if (proxy != "") {
            made.proxy = proxy;
        }
        var ca = param ("ca");
        if (ca != "") {
            var bytes = new ByteArray ();
            bytes.append (ca.data);
            made.ca = bytes;
        }
        var subject = param ("host-subject");
        if (subject != "") {
            made.cert_subject = subject;
            // The subject, not the hostname: that is a ticket string.
            made.verify = Spice.SessionVerify.SUBJECT;
        }
        return made;
    }

    // -- codec and compression ------------------------------------------------

    public override string[] codec_names () {
        return SpiceChoices.CODEC_LABELS;
    }

    public override int codec_index () {
        return current_codec;
    }

    public override bool set_codec_index (int index) {
        if (index < 0 || index >= SpiceChoices.CODEC_VALUES.length) {
            return false;
        }
        current_codec = index;
        var value = SpiceChoices.CODEC_VALUES[index];
        if (value == 0 || display_channel == null) {
            return false;
        }
        display_channel.display_channel_change_preferred_video_codec_type (value);
        report ("codec %s".printf (SpiceChoices.CODEC_LABELS[index]));
        return true;
    }

    public override string[] compression_names () {
        return SpiceChoices.COMPRESSION_LABELS;
    }

    public override int compression_index () {
        return current_compression;
    }

    public override bool set_compression_index (int index) {
        if (index < 0 || index >= SpiceChoices.COMPRESSION_VALUES.length) {
            return false;
        }
        current_compression = index;
        var value = SpiceChoices.COMPRESSION_VALUES[index];
        if (value == 0 || display_channel == null) {
            return false;
        }
        display_channel.display_channel_change_preferred_compression (value);
        report ("compression %s".printf (SpiceChoices.COMPRESSION_LABELS[index]));
        return true;
    }

    // -- clipboard, audio, files, folder, smartcard ---------------------------

    private bool apply_clipboard () {
        if (gtk_session == null) {
            return false;
        }
        gtk_session.auto_clipboard = options.share_clipboard;
        return true;
    }

    /* A live property of the GTK session: immediate. */
    public bool set_clipboard_enabled (bool enabled) {
        options.share_clipboard = enabled;
        return apply_clipboard ();
    }

    /* "enable-audio" decides whether the playback channel exists at all,
     * and muting the channel only asks the backend nicely. False: the caller
     * rebuilds, which is honest where a switch that keeps playing is not. */
    public bool set_audio_enabled (bool enabled) {
        options.play_audio = enabled;
        return false;
    }

    /* Applied to display channels as they are created: needs a rebuild. */
    public override bool set_disable_effects (string[] effects) {
        options.disable_effects = effects;
        return false;
    }

    /* A construct property negotiated on connect: needs a rebuild. */
    public bool set_shared_folder (string path, bool read_only) {
        options.shared_folder = path;
        options.shared_folder_ro = read_only;
        return false;
    }

    /* Read when the session is built: needs a rebuild. */
    public bool set_smartcard_enabled (bool enabled) {
        options.share_smartcard = enabled;
        return false;
    }

    public override bool smartcard_available () {
        return smartcard_channel != null;
    }

    /* Reader names on this machine. The vapi gives the readers no name and
     * frees them with a function that does not exist, so they are taken
     * raw: a SpiceSmartcardReader is libcacard's VReader. */
    public static string[] host_smartcard_readers () {
        string[] names = {};
        var manager = Spice.SmartcardManager.get ();
        if (manager == null) {
            return names;
        }
        var readers = SmartcardRaw.get_readers (manager);
        foreach (var reader in readers) {
#if HAVE_CACARD
            var name = SmartcardRaw.reader_name (reader);
#else
            string? name = null;
#endif
            names += name != null && name != "" ? name : "card reader";
            SmartcardRaw.boxed_free (SmartcardRaw.reader_type (), reader);
        }
        return names;
    }

    // spice-gtk puts a drop target on its display and answers a drop with
    // spice_main_file_copy_async, so dropping a file already sends it. The
    // target list is the switch: taken off to refuse, put back to accept. The
    // guest's agent writes the file, so it needs spice-vdagent running.

    private Spice.Display[] all_displays () {
        Spice.Display[] result = {};
        if (display != null) {
            result += display;
        }
        head_displays.foreach ((index, widget) => result += widget);
        return result;
    }

    private void apply_file_transfer (Spice.Display? only = null) {
        Spice.Display[] targets = only != null ? new Spice.Display[] { only } : all_displays ();
        foreach (var widget in targets) {
            if (drop_targets == null) {
                // What spice-gtk set up, so switching back on restores its
                // choice rather than a guess.
                drop_targets = Gtk.drag_dest_get_target_list (widget);
            }
            if (options.allow_file_transfer) {
                Gtk.drag_dest_set (widget, Gtk.DestDefaults.ALL, null, Gdk.DragAction.COPY);
                if (drop_targets != null) {
                    Gtk.drag_dest_set_target_list (widget, drop_targets);
                } else {
                    Gtk.drag_dest_add_uri_targets (widget);
                }
            } else {
                Gtk.drag_dest_unset (widget);
            }
        }
    }

    public bool set_file_transfer_enabled (bool enabled) {
        options.allow_file_transfer = enabled;
        apply_file_transfer ();
        return true;
    }

    public override bool file_transfer_available () {
        return is_agent_connected;
    }

    // SPICE carries this machine's microphone on the record channel, which
    // QEMU feeds to the VM's audio input. spice-gtk has no switch for the
    // direction alone, but a channel that is not connected carries nothing.

    public override bool microphone_available () {
        return record_channel != null;
    }

    private bool apply_microphone () {
        if (record_channel == null || closed) {
            return false;
        }
        var wanted = options.capture_audio;
        // Mute too, for a guest that reads the volume; the socket is what
        // the switch really is.
        record_channel.mute = !wanted;
        if (wanted) {
            record_channel.connect ();
        } else {
            // NONE, so no event is emitted: this is a switch, not a failure.
            record_channel.disconnect (Spice.ChannelEvent.NONE);
        }
        report ("microphone %s".printf (wanted ? "on" : "off"));
        return true;
    }

    /* Live, unlike playback. False means there is no record channel, which
     * a reconnect would not conjure up either. */
    public bool set_microphone_enabled (bool enabled) {
        options.capture_audio = enabled;
        return record_channel != null && apply_microphone ();
    }

    // -- channels --------------------------------------------------------------

    private void on_channel_new (Spice.Channel channel) {
        channel.channel_event.connect (on_channel_event);
        // Every channel counts bytes, so all are kept for the throughput.
        channels.add (channel);

        if (channel is Spice.DisplayChannel) {
            var dc = (Spice.DisplayChannel) channel;
            var channel_id = dc.channel_id;
            display_channels.insert (channel_id, dc);
            // The first stays the console's own: a second head arriving must
            // not move the codec controls off the picture the tab shows.
            if (display_channel == null) {
                display_channel = dc;
            }
            report ("display channel %d appeared".printf (channel_id));
            dc.display_primary_create.connect ((format, width, height) => on_primary_create (width, height));
            dc.notify["monitors"].connect (() => refresh_heads ());
            refresh_heads ();
            Idle.add (() => { attach_display (channel_id); return false; });
        } else if (channel is Spice.SmartcardChannel) {
            smartcard_channel = (Spice.SmartcardChannel) channel;
            report ("smartcard channel offered");
            capabilities_changed ();
        } else if (channel is Spice.RecordChannel) {
            // Not acted on in here: spice-gtk's own handler runs after this
            // and connects the channel, undoing a disconnect made now.
            record_channel = (Spice.RecordChannel) channel;
            report ("microphone channel offered");
            Idle.add (() => { apply_microphone (); capabilities_changed (); return false; });
        } else if (channel is Spice.MainChannel) {
            main_channel = (Spice.MainChannel) channel;
            report ("main channel connected");
            // spice-vdagent, which clipboard sharing and guest resize need.
            main_channel.notify["agent-connected"].connect (() => set_agent (main_channel.agent_connected));
            set_agent (main_channel.agent_connected);
        }
    }

    private void on_channel_event (Spice.Channel channel, Spice.ChannelEvent event) {
        // The microphone coming back on its own -- a migration, or spice-gtk
        // reconnecting it. A switch that says off has to stay true.
        if (channel == record_channel && !options.capture_audio && event == Spice.ChannelEvent.OPENED) {
            Idle.add (() => { apply_microphone (); return false; });
            return;
        }
        string? name = null;
        switch (event) {
        case Spice.ChannelEvent.CLOSED: name = "closed"; break;
        case Spice.ChannelEvent.ERROR_CONNECT: name = "error: connect"; break;
        case Spice.ChannelEvent.ERROR_TLS: name = "error: TLS"; break;
        case Spice.ChannelEvent.ERROR_LINK: name = "error: link"; break;
        case Spice.ChannelEvent.ERROR_AUTH: name = "error: authentication"; break;
        case Spice.ChannelEvent.ERROR_IO: name = "error: I/O"; break;
        default: break;
        }
        if (name == null) {
            return;
        }
        if (channel is Spice.DisplayChannel) {
            // A head the guest took away is not one to offer a monitor to.
            display_channels.remove (channel.channel_id);
            refresh_heads ();
        }
        report (name);
        // Any failure, or the main channel closing, ends the session.
        if (channel is Spice.MainChannel || event != Spice.ChannelEvent.CLOSED) {
            on_closed ("The connection %s.".printf (name));
        }
    }

    private void set_agent (bool now) {
        if (now == is_agent_connected) {
            return;
        }
        is_agent_connected = now;
        agent_changed (now);
        capabilities_changed ();
        report (now ? "spice-vdagent connected" : "spice-vdagent not running");
    }

    /* The guest's real framebuffer size after it honours a resize. If it
     * stops following the window past some area, the guest is out of video
     * memory (Hardware -> Display, memory=64 in Proxmox). */
    private void on_primary_create (int width, int height) {
        var megabytes = (width * (double) height * 4) / (1024 * 1024);
        report ("guest framebuffer %dx%d (%.1f MiB)".printf (width, height, megabytes));
        // The resize anyone waiting to add a head was waiting for.
        foreach (var waiter in primary_waiters.data) {
            var w = waiter;
            Idle.add (() => { settle (w); return false; });
        }
    }

    // -- monitors ----------------------------------------------------------------
    //
    // A head is asked for, not waited for: the guest makes no second head
    // until a client says it wants one, so counting what has arrived answers 1
    // for a guest that would give four. Heads are numbered flat, 0-3, the way
    // spice_main_channel_update_display_enabled() numbers them, whether they
    // come as monitors of one channel (plain qxl) or as a channel each (qxl2+).

    private static int[] monitor_ids (Spice.DisplayChannel channel) {
        int[] ids = {};
        var monitors = channel.monitors;
        if (monitors != null) {
            for (uint i = 0; i < monitors.length; i++) {
                var monitor = monitors.index (i);
                // A head the guest switched off is listed at zero size.
                if (monitor == null || monitor.width == 0 || monitor.height == 0) {
                    continue;
                }
                ids += (int) monitor.id;
            }
        }
        // No monitors-config yet is not "no picture": the channel is a head.
        if (ids.length == 0) {
            ids += 0;
        }
        return ids;
    }

    /* Channel order always, never the tab's preference: a head's place in
     * this list is the display id spice-gtk and the agent use. */
    private void refresh_heads () {
        var ids = new GenericArray<int> ();
        display_channels.foreach ((id, channel) => ids.add (id));
        ids.sort ((a, b) => a - b);
        int[] new_channels = {};
        int[] new_monitors = {};
        foreach (var id in ids.data) {
            foreach (var monitor in monitor_ids (display_channels.lookup (id))) {
                new_channels += id;
                new_monitors += monitor;
            }
        }
        var changed = new_channels.length != head_channels.length;
        for (int i = 0; !changed && i < new_channels.length; i++) {
            changed = new_channels[i] != head_channels[i] || new_monitors[i] != head_monitors[i];
        }
        head_channels = new_channels;
        head_monitors = new_monitors;
        if (changed && new_channels.length > 1) {
            report ("guest is showing %d monitors".printf (new_channels.length));
        }
        // Every time: a guest set up for two heads has both channels from
        // the start, so opening a window on the second changes nothing here.
        confirm_heads ();
        if (changed) {
            notify_monitors ();
        }
    }

    private void notify_monitors () {
        if (!closed) {
            monitors_changed (available_heads ());
        }
    }

    public int monitor_count () {
        return head_channels.length;
    }

    /* The adapter's ceiling while connected, 0 otherwise: a client asks for
     * heads and the guest makes them. */
    public override int available_heads () {
        if (!is_connected || closed) {
            return 0;
        }
        return int.max (options.head_limit, head_channels.length);
    }

    public void set_head_limit (int limit) {
        limit = int.max (1, limit);
        if (limit != options.head_limit) {
            options.head_limit = limit;
            notify_monitors ();
        }
    }

    /* Which head the tab shows. Not necessarily 0: the tab takes the first
     * channel to arrive, which on a two-device guest can be channel 1. The
     * one head never to switch off is the one on screen. */
    public override int primary_head_index () {
        if (display == null) {
            return 0;
        }
        for (int i = 0; i < head_channels.length; i++) {
            if (head_channels[i] == display.channel_id && head_monitors[i] == display.monitor_id) {
                return i;
            }
        }
        return 0;
    }

    /* (channel, monitor) for a head, guessed for one not yet asked for: one
     * channel means one device splitting itself, several a device each. */
    private void head_address (int index, out int channel_id, out int monitor_id) {
        if (index < head_channels.length) {
            channel_id = head_channels[index];
            monitor_id = head_monitors[index];
            return;
        }
        if (display_channels.size () > 1) {
            channel_id = index;
            monitor_id = 0;
            return;
        }
        int base_id = int.MAX;
        display_channels.foreach ((id, channel) => base_id = int.min (base_id, id));
        channel_id = base_id == int.MAX ? 0 : base_id;
        monitor_id = index;
    }

    // The whole arrangement is stated at once: which heads exist. Positions
    // are the guest's business -- a client that sends them is a second
    // opinion arriving continuously, and on a two-device guest it lands on
    // the wrong monitor. Widgets report their own sizes through resize-guest.

    private bool enable_head (int index, bool enabled) {
        if (main_channel == null) {
            return false;
        }
        main_channel.update_display_enabled (index, enabled, false);
        return true;
    }

    private bool send_monitor_config () {
        return main_channel != null && main_channel.send_monitor_config ();
    }

    /* Add or remove one head; never the tab's own. */
    public bool set_head_enabled (int index, bool enabled) {
        if (main_channel == null || index < 0) {
            return false;
        }
        if (index == primary_head_index ()) {
            info ("refusing to switch off head %d: the tab is showing it", index);
            return false;
        }
        if (!enabled) {
            head_sizes.remove (index);
            cancel_head_watch (index);
            reasserts.remove (index);
        }
        var ok = enable_head (index, enabled);
        var sent = send_monitor_config ();
        report ("display %d %s%s".printf (index, enabled ? "enabled" : "disabled",
                                          ok && sent ? "" : " (spice-gtk refused)"));
        return ok && sent;
    }

    /* Call back once the guest has answered the resize in flight -- or on a
     * timer if it never does. spice-gtk describes the displays it knows
     * whenever the first head changes size, and a head asked for but not yet
     * made is not one of them, so a head asked for mid-resize is dropped. */
    public override void after_primary_settles (owned PanelCallback callback) {
        if (closed) {
            callback ();
            return;
        }
        var waiter = new SettleWaiter ((owned) callback);
        primary_waiters.add (waiter);
        Timeout.add (PRIMARY_SETTLE_MS, () => { settle (waiter); return false; });
    }

    private void settle (SettleWaiter waiter) {
        if (waiter.done) {
            return;
        }
        waiter.done = true;
        primary_waiters.remove (waiter);
        if (!closed) {
            waiter.callback ();
        }
    }

    /* Recorded, not sent: only to describe a head that never appears. */
    public override void set_head_size (int index, int width, int height) {
        if (width > 0 && height > 0) {
            head_sizes.insert (index, ((int64) width << 32) | height);
        }
    }

    /* Ask again, properly, for any head that has not arrived: off, on and a
     * new widget, which is what people did by hand by leaving full screen
     * and going back in. The new widget matters: a head's size comes from
     * its widget's allocation, and a re-enabled head with no size can be
     * ignored. */
    public override bool retry_missing_heads () {
        if (closed || main_channel == null) {
            return false;
        }
        int[] wanted = {};
        head_displays.foreach ((index, widget) => {
            if (index >= head_channels.length && reasserts.lookup (index) < MAX_RETRIES) {
                wanted += index;
            }
        });
        foreach (var index in wanted) {
            reasserts.insert (index, reasserts.lookup (index) + 1);
            report ("asking again for display %d".printf (index));
            enable_head (index, false);
            send_monitor_config ();
            enable_head (index, true);
            send_monitor_config ();
            int channel_id, monitor_id;
            head_address (index, out channel_id, out monitor_id);
            swap_head_display (index, channel_id, monitor_id);
            watch_head (index);
        }
        return wanted.length > 0;
    }

    private Spice.Display? new_display (int channel_id, int monitor_id) {
        var widget = new Spice.Display.with_monitor (session, channel_id, monitor_id);
        if (widget == null || widget.monitor_id != monitor_id) {
            // A widget on the wrong monitor is a duplicate of the tab.
            info ("head %d.%d: could not build a display for that monitor", channel_id, monitor_id);
            return null;
        }
        return widget;
    }

    /* A widget for head `index`, packed and ready. Nothing is reparented:
     * the tab's head keeps its widget, and every other head gets its own for
     * as long as the window holding it lives. */
    public override Gtk.Widget? create_head_display (int index) {
        if (closed || index < 0 || index >= available_heads () || index == primary_head_index ()) {
            return null;
        }
        var existing = head_displays.lookup (index);
        if (existing != null) {
            var parent = existing.get_parent ();
            if (parent != null && parent.get_parent () != null) {
                return parent.get_parent ();
            }
            // Its window went without us being told. Start again.
            release_head_display (index);
        }
        // Ask first: the widget binds when the channel turns up, and nothing
        // turns up unless the guest is told to make it.
        set_head_enabled (index, true);
        int channel_id, monitor_id;
        head_address (index, out channel_id, out monitor_id);
        var widget = new_display (channel_id, monitor_id);
        if (widget == null) {
            report ("display %d (channel %d.%d) could not be built -- see the log".printf (index, channel_id,
                                                                                        monitor_id));
            return null;
        }
        configure_head_display (widget);
        var box = new DisplayHolder ();
        box.add (widget);
        box.hexpand = true;
        box.vexpand = true;

        // A head the guest never makes is a grey rectangle that says nothing
        // about why; the panel does, once the guest has clearly not answered.
        var overlay = new Gtk.Overlay ();
        overlay.add (box);
        var head_panel = new ConsoleStatusPanel ();
        overlay.add_overlay (head_panel);
        head_panel.show_message ("Adding this display...", "Waiting for the guest to create it.", CONNECTING_ICON,
                                 false, null, true);
        head_displays.insert (index, widget);
        head_panels.insert (index, head_panel);
        report ("display %d on channel %d.%d".printf (index, channel_id, monitor_id));
        confirm_heads ();
        return overlay;
    }

    /* resize-guest is on for an extra head whatever the tab's setting: it
     * makes spice-gtk drive the head from the widget's allocation, the path
     * every other client uses, and the window is exactly one monitor. */
    private void configure_head_display (Spice.Display widget) {
        widget.resize_guest = true;
        apply_scaling (widget);
        widget.set_grab_keys (new Spice.GrabSequence.from_string ("Control_L+Alt_L"));
        widget.set_size_request (-1, -1);
        widget.draw.connect_after (on_display_drawn);
        widget.add_events (Gdk.EventMask.ENTER_NOTIFY_MASK | Gdk.EventMask.LEAVE_NOTIFY_MASK);
        widget.enter_notify_event.connect (on_display_enter);
        widget.leave_notify_event.connect (on_display_leave);
        widget.hierarchy_changed.connect (() => on_head_hierarchy_changed (widget));
        // A file dropped on the second monitor goes to the same guest.
        apply_file_transfer (widget);
    }

    private void watch_head (int index) {
        cancel_head_watch (index);
        head_watchdogs.insert (index, Timeout.add_seconds (HEAD_WAIT_SECONDS, () => {
            head_watchdogs.remove (index);
            var head_panel = head_panels.lookup (index);
            if (head_panel != null && !closed) {
                string heading, detail;
                head_refusal (out heading, out detail);
                info ("display %d never appeared: %s", index, detail);
                head_panel.show_message (heading, detail, "dialog-warning-symbolic", false);
            }
            return false;
        }));
    }

    private void cancel_head_watch (int index) {
        var source = head_watchdogs.lookup (index);
        if (source != 0) {
            Source.remove (source);
            head_watchdogs.remove (index);
        }
    }

    /* Only what can be shown true: video memory when the arithmetic says so
     * (QXL holds every head in one allocation at four bytes a pixel), the
     * agent when it is known to be absent. */
    private void head_refusal (out string heading, out string detail) {
        var needed = video_memory_needed ();
        if (needed > 0 && needed > options.video_memory) {
            heading = "Not enough video memory";
            detail = ("These displays need about %d MiB and this guest has %d MiB. In Proxmox, set Hardware -> "
                      + "Display to qxl with memory %d, then stop and start the VM.").printf (
                needed, options.video_memory, suggested_memory (needed));
            return;
        }
        if (!is_agent_connected) {
            heading = "The guest agent is not running";
            detail = "SPICE displays are added by the guest's own agent. Install or start spice-vdagent (Linux) "
                     + "or the SPICE guest tools (Windows).";
            return;
        }
        heading = "The guest did not add this display";
        detail = "It was asked for and did not appear. The guest's display driver decides this: check whether "
                 + "the guest itself can see a second monitor in its own display settings.";
    }

    private int video_memory_needed () {
        double area = 0;
        if (display_channel != null) {
            area += (double) display_channel.width * display_channel.height;
        }
        head_sizes.foreach ((index, packed) => {
            area += (double) (packed >> 32) * (packed & 0xFFFFFFFF);
        });
        return (int) Math.round (area * 4 / (1024 * 1024));
    }

    public static int suggested_memory (int needed) {
        foreach (var size in new int[] { 32, 64, 128, 256, 512 }) {
            if (size >= needed) {
                return size;
            }
        }
        return 512;
    }

    /* Both ways round: a head that is there stops being waited for, one that
     * is not starts being waited for. */
    private void confirm_heads () {
        int[] indices = {};
        head_displays.foreach ((index, widget) => indices += index);
        foreach (var index in indices) {
            if (index >= head_channels.length) {
                if (!head_watchdogs.contains (index)) {
                    watch_head (index);
                }
                continue;
            }
            cancel_head_watch (index);
            rebind_head (index);
            var head_panel = head_panels.lookup (index);
            if (head_panel != null) {
                head_panel.hide_message ();
            }
        }
    }

    /* Once a head is really there its address is known; a wrong guess costs
     * a redraw rather than the arrangement. */
    private void rebind_head (int index) {
        var widget = head_displays.lookup (index);
        if (widget == null) {
            return;
        }
        if (widget.channel_id == head_channels[index] && widget.monitor_id == head_monitors[index]) {
            return;
        }
        info ("display %d: rebinding to %d.%d", index, head_channels[index], head_monitors[index]);
        swap_head_display (index, head_channels[index], head_monitors[index]);
    }

    private bool swap_head_display (int index, int channel_id, int monitor_id) {
        var widget = head_displays.lookup (index);
        if (widget == null) {
            return false;
        }
        var box = widget.get_parent () as Gtk.Container;
        if (box == null) {
            return false;
        }
        var replacement = new_display (channel_id, monitor_id);
        if (replacement == null) {
            return false;
        }
        box.remove (widget);
        widget.destroy ();
        configure_head_display (replacement);
        box.add (replacement);
        box.show_all ();
        head_displays.insert (index, replacement);
        apply_keyboard_grab ();
        return true;
    }

    /* The widget goes, and so does the head: a guest left with a head nobody
     * watches keeps it in its layout, and windows go and live on it. */
    public override void release_head_display (int index) {
        cancel_head_watch (index);
        head_panels.remove (index);
        head_sizes.remove (index);
        reasserts.remove (index);
        var widget = head_displays.lookup (index);
        if (widget == null) {
            return;
        }
        head_displays.remove (index);
        widget.destroy ();
        forget_head_windows ();
        if (!closed) {
            set_head_enabled (index, false);
        }
    }

    public void release_head_displays () {
        int[] indices = {};
        head_displays.foreach ((index, widget) => indices += index);
        foreach (var index in indices) {
            release_head_display (index);
        }
    }

    /* Every extra head back to the guest, widgets or not. */
    public void give_back_heads () {
        release_head_displays ();
        int[] indices = {};
        head_sizes.foreach ((index, size) => indices += index);
        foreach (var index in indices) {
            set_head_enabled (index, false);
        }
    }

    // -- the display -------------------------------------------------------------

    private void attach_display (int channel_id) {
        if (display != null || closed) {
            return;
        }
        var widget = new Spice.Display (session, channel_id);
        widget.resize_guest = options.auto_resize;
        apply_scaling (widget);
        // spice-gtk's own release sequence, stated so it cannot drift from
        // what the window advertises.
        widget.set_grab_keys (new Spice.GrabSequence.from_string ("Control_L+Alt_L"));
        // The holder decides the size and the guest follows it.
        widget.set_size_request (-1, -1);
        widget.draw.connect_after (on_display_drawn);
        // spice-gtk grabs the keyboard while the display has focus, and on
        // Windows that is a low-level hook that keeps taking keys after
        // another window is focused. Tie it to the pointer being over it.
        widget.add_events (Gdk.EventMask.ENTER_NOTIFY_MASK | Gdk.EventMask.LEAVE_NOTIFY_MASK);
        widget.enter_notify_event.connect (on_display_enter);
        widget.leave_notify_event.connect (on_display_leave);
        apply_file_transfer (widget);

        holder = new DisplayHolder ();
        holder.add (widget);
        holder.hexpand = true;
        holder.vexpand = true;
        if (placeholder_label != null) {
            stack_area.remove (placeholder_label);
            placeholder_label = null;
        }
        stack_area.pack_start (holder, true, true, 0);
        holder.show_all ();

        display = widget;
        is_connected = true;
        apply_keyboard_grab ();
        if (window_active ()) {
            widget.grab_focus ();
        }
        panel.hide_message ();
        report ("connected");
        if (current_codec != 0) {
            set_codec_index (current_codec);
        }
        if (current_compression != 0) {
            set_compression_index (current_compression);
        }
        // Only now can a head be asked for.
        notify_monitors ();
        capabilities_changed ();
    }

    // -- the keyboard grab -------------------------------------------------------
    //
    // The pointer has to be over the console AND the window has to be the
    // active one. Without the second, hovering an unused window's console
    // takes the keyboard from the window being used -- on Windows literally,
    // since spice-gtk's grab is a low-level hook.

    private bool window_active () {
        if (toplevel_window != null && toplevel_window.is_active) {
            return true;
        }
        var active = false;
        head_windows.foreach ((window, handler) => {
            if (window.is_active) {
                active = true;
            }
        });
        return active;
    }

    private void on_hierarchy_changed () {
        var window = get_toplevel () as Gtk.Window;
        if (window == toplevel_window) {
            return;
        }
        if (toplevel_window != null && toplevel_handler != 0) {
            SignalHandler.disconnect (toplevel_window, toplevel_handler);
        }
        toplevel_window = window;
        toplevel_handler = 0;
        if (window != null) {
            toplevel_handler = window.notify["is-active"].connect (on_window_active_changed);
        }
        apply_keyboard_grab ();
    }

    private void on_head_hierarchy_changed (Spice.Display widget) {
        var window = widget.get_toplevel () as Gtk.Window;
        if (window == null || head_windows.contains (window)) {
            return;
        }
        head_windows.insert (window, window.notify["is-active"].connect (on_window_active_changed));
        apply_keyboard_grab ();
    }

    private void forget_head_windows () {
        var live = new GenericSet<Gtk.Window> (direct_hash, direct_equal);
        head_displays.foreach ((index, widget) => {
            var window = widget.get_toplevel () as Gtk.Window;
            if (window != null) {
                live.add (window);
            }
        });
        Gtk.Window[] gone = {};
        head_windows.foreach ((window, handler) => {
            if (!live.contains (window)) {
                gone += window;
            }
        });
        foreach (var window in gone) {
            SignalHandler.disconnect (window, head_windows.lookup (window));
            head_windows.remove (window);
        }
    }

    private void on_window_active_changed () {
        apply_keyboard_grab ();
        // Back to a window with the pointer already on the console: spice-gtk
        // only reconsiders the grab on a crossing or focus event.
        if (window_active () && pointer_inside && !closed && display != null) {
            display.grab_focus ();
        }
    }

    /* This switches spice-gtk's own grab logic off outright, so nothing it
     * does on a crossing event can reach around us. */
    private void apply_keyboard_grab () {
        if (display == null) {
            return;
        }
        var active = window_active ();
        foreach (var widget in all_displays ()) {
            widget.grab_keyboard = active;
        }
        if (!active) {
            ungrab_keyboard ();
        }
    }

    private bool on_display_enter (Gtk.Widget widget, Gdk.EventCrossing event) {
        pointer_inside = true;
        if (is_connected && !closed && window_active ()) {
            widget.grab_focus ();
        }
        return false;
    }

    /* Ignored while the guest holds the pointer: in server-mouse mode
     * spice-gtk warps the cursor, and the crossings it makes do not mean the
     * user moved away. */
    private bool on_display_leave (Gtk.Widget widget, Gdk.EventCrossing event) {
        if (event.mode != Gdk.CrossingMode.NORMAL) {
            return false;
        }
        if (display != null && display.grab_mouse && mouse_grabbed ()) {
            return false;
        }
        pointer_inside = false;
        ungrab_keyboard ();
        return false;
    }

    /* SPICE_MOUSE_MODE_SERVER: the guest draws its own cursor and the
     * client keeps the pointer captive. */
    private bool mouse_grabbed () {
        return main_channel != null && main_channel.mouse_mode == 1;
    }

    private void ungrab_keyboard () {
        foreach (var widget in all_displays ()) {
            widget.keyboard_ungrab ();
        }
    }

    private bool on_display_drawn (Gtk.Widget widget, Cairo.Context context) {
        if (!is_connected || pending) {
            draw_offline_effect (context, widget.get_allocated_width (), widget.get_allocated_height ());
        }
        return false;
    }

    // -- the view menu -------------------------------------------------------------

    /* spice-gtk's resize-guest, the tab's head only; extra heads keep it on. */
    public override bool set_auto_resize (bool enabled) {
        options.auto_resize = enabled;
        if (display != null) {
            display.resize_guest = enabled;
        }
        return true;
    }

    public override bool set_scaling (bool enabled) {
        options.scale_to_fit = enabled;
        foreach (var widget in all_displays ()) {
            apply_scaling (widget);
        }
        return true;
    }

    /* spice-gtk's zoom-level: with resize-guest on it asks the guest for
     * `window * scale_factor / zoom` pixels, so 200% asks for a quarter and
     * draws them larger -- the answer to a console lagging on a HiDPI
     * screen. The pointer follows the same geometry inside spice-gtk. */
    public override void set_console_scale (int percent) {
        options.console_scale = ConsoleScale.clamp (percent);
        foreach (var widget in all_displays ()) {
            apply_scaling (widget);
        }
    }

    /* disable-inputs, per widget and immediate. The grab goes on the way in:
     * holding a grab for a console that ignores the pointer is the worst of
     * both. */
    public override bool set_view_only (bool enabled) {
        no_input = enabled;
        foreach (var widget in all_displays ()) {
            widget.disable_inputs = enabled;
        }
        if (enabled) {
            release_input ();
        }
        return true;
    }

    /* scaling and zoom-level together: zoom is only read while scaling is
     * allowed, so a zoomed console implies scaling without touching the
     * stored scale-to-fit preference. Every display passes through here, so
     * view-only reaches heads opened later too. */
    private void apply_scaling (Spice.Display widget) {
        widget.disable_inputs = view_only;
        widget.scaling = options.scale_to_fit || options.console_scale != 100;
        widget.zoom_level = options.console_scale;
    }

    public override bool send_keys (uint32[] keysyms) {
        if (display == null) {
            report ("no display yet");
            return false;
        }
        var keys = new uint[keysyms.length];
        for (int i = 0; i < keysyms.length; i++) {
            keys[i] = keysyms[i];
        }
        display.send_keys (keys, Spice.DisplayKeyEvent.CLICK);
        return true;
    }

    public override bool send_ctrl_alt_del () {
        return send_keys (Keys.CTRL_ALT_DEL);
    }

    public override void grab_focus_display () {
        if (display != null) {
            display.grab_focus ();
        }
    }

    public override void release_input () {
        foreach (var widget in all_displays ()) {
            widget.mouse_ungrab ();
            widget.keyboard_ungrab ();
        }
    }

    /* Wire volume from each channel's own counter, and the guest size. */
    public override bool telemetry (out Telemetry sample) {
        sample = { -1, -1, "", "" };
        if (channels.length == 0) {
            return false;
        }
        uint64 total = 0;
        foreach (var channel in channels.data) {
            total += channel.total_read_bytes;
        }
        var now = get_monotonic_time ();
        if (last_sample >= 0 && now > last_sample) {
            sample.rate = (total - last_bytes) / ((now - last_sample) / 1000000.0);
        }
        last_bytes = total;
        last_sample = now;
        if (display_channel != null) {
            sample.size = "%ux%u".printf (display_channel.width, display_channel.height);
        }
        return true;
    }

    /* spice-gtk keeps a pixbuf of the guest framebuffer, at guest
     * resolution. */
    public override bool screenshot (string path) {
        if (display == null) {
            return false;
        }
        var pixbuf = display.get_pixbuf ();
        if (pixbuf == null) {
            return false;
        }
        try {
            return pixbuf.save (path, "png");
        } catch (Error e) {
            report ("could not save the screenshot: %s".printf (e.message));
            return false;
        }
    }

    // -- lifecycle -------------------------------------------------------------------

    public override void show_pending_state (string heading, string detail = "") {
        if (closed) {
            return;
        }
        pending = true;
        panel.show_message (heading, detail, "network-offline-symbolic", false, null, true);
        if (display != null) {
            display.queue_draw ();
        }
    }

    public override void clear_pending_state () {
        if (!pending) {
            return;
        }
        pending = false;
        if (is_connected) {
            panel.hide_message ();
        }
        if (display != null) {
            display.queue_draw ();
        }
    }

    /* SPICE does not always tear down promptly when a guest stops -- the
     * display goes black with the pointer still grabbed -- so the inventory
     * poll drives this. No Reconnect: the poll rebuilds the session itself
     * the moment the guest comes back. */
    public override void show_guest_state (string status) {
        if (closed) {
            return;
        }
        is_connected = false;
        notify_monitors ();
        release_input ();
        var state = GuestState.describe (status);
        panel.show_message (state.title, state.detail, state.icon, false);
        if (display != null) {
            display.queue_draw ();
        }
    }

    private void on_closed (string reason) {
        if (closed) {
            return;
        }
        var was_connected = is_connected;
        is_connected = false;
        notify_monitors ();
        panel.show_message ("Connection closed", reason);
        if (display != null) {
            display.queue_draw ();
        }
        report (reason);
        if (was_connected) {
            disconnected (reason);
        }
    }

    /* Heads first, while there is still a channel to give them back on: a
     * guest left holding one keeps a monitor nothing is attached to, and can
     * come back to that layout on its next boot. USB before the session for
     * the same reason. */
    public override void shutdown () {
        if (closed) {
            return;
        }
        give_back_heads ();
        closed = true;
        if (toplevel_window != null && toplevel_handler != 0) {
            SignalHandler.disconnect (toplevel_window, toplevel_handler);
            toplevel_handler = 0;
        }
        if (usb != null) {
            usb.shutdown ();
            usb = null;
        }
        if (session != null) {
            session.disconnect ();
        }
    }
}

}

namespace SmartcardRaw {
    [CCode (cname = "spice_smartcard_manager_get_readers", cheader_filename = "spice-client.h")]
    public extern GLib.List<void*> get_readers (Spice.SmartcardManager manager);
#if HAVE_CACARD
    [CCode (cname = "vreader_get_name", cheader_filename = "vreader.h")]
    public extern unowned string? reader_name (void* reader);
#endif
    [CCode (cname = "spice_smartcard_reader_get_type", cheader_filename = "spice-client.h")]
    public extern GLib.Type reader_type ();
    [CCode (cname = "g_boxed_free")]
    public extern void boxed_free (GLib.Type type, void* boxed);
}
