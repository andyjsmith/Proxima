/* An embedded SPICE console driven from the Proxmox API, on
 * spice-client-glib: SpiceDisplay draws it and takes the input,
 * SpiceClipboard shares the clipboard, and the rest is here.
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

    // The clipboard, and on Linux the selection middle click pastes.
    private SpiceClipboard[] clipboards = {};
    private Spice.Audio? audio;
    private JsonValue spice_params;
    private bool closed;
    private bool is_connected;
    private bool is_agent_connected;
    private GenericArray<Spice.Channel> channels = new GenericArray<Spice.Channel> ();
    private int64 last_sample = -1;
    private uint64 last_bytes;
    private int current_codec;
    private int current_compression;

    private SpiceDisplay? display;
    private Spice.DisplayChannel? display_channel;
    private Spice.MainChannel? main_channel;
    private Spice.RecordChannel? record_channel;
    private Spice.SmartcardChannel? smartcard_channel;

    // Every display channel the guest offers and the heads they add up to.
    // The tab's head keeps `display`; the rest get a widget only while
    // something shows them.
    private HashTable<int, Spice.DisplayChannel> display_channels = new HashTable<int, Spice.DisplayChannel> (null, null);
    private int[] head_channels = {};
    private int[] head_monitors = {};
    private HashTable<int, SpiceDisplay> head_displays = new HashTable<int, SpiceDisplay> (null, null);
    private HashTable<int, ConsoleStatusPanel> head_panels = new HashTable<int, ConsoleStatusPanel> (null, null);
    private HashTable<int, uint> head_watchdogs = new HashTable<int, uint> (null, null);
    private HashTable<int, int64?> head_sizes = new HashTable<int, int64?> (null, null);
    private HashTable<int, int> reasserts = new HashTable<int, int> (null, null);
    private GenericArray<SettleWaiter> primary_waiters = new GenericArray<SettleWaiter> ();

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

        stack_area = new Gtk.Box (Gtk.Orientation.VERTICAL, 0);
        // Blank, only holding the space until the display arrives; the panel
        // says the waiting in the words the tab was already using.
        placeholder_label = new Gtk.Label ("");
        Ui.pack (stack_area, placeholder_label, true);

        var overlay = new Gtk.Overlay ();
        overlay.child = stack_area;
        panel = new ConsoleStatusPanel ();
        panel.reconnect.connect (() => reconnect_requested ());
        overlay.add_overlay (panel);
        Ui.pack (this, overlay, true);
        panel.show_message (CONNECTING_TITLE, "Opening the console session.", CONNECTING_ICON, false, null, true);

        session = build_session ();
        if (options.enable_audio && options.play_audio) {
            // Plays and records whatever the session's channels carry.
            audio = Spice.Audio.@get (session, null);
        }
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
        return feature != "refresh" && feature != "bandwidth_limit";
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
        try {
            display_channel.display_channel_change_preferred_video_codec_types ({ value });
        } catch (Error e) {
            warning ("could not ask for codec %s: %s", SpiceChoices.CODEC_LABELS[index], e.message);
            return false;
        }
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
        foreach (var clipboard in clipboards) {
            clipboard.enabled = options.share_clipboard;
        }
        return clipboards.length > 0;
    }

    private void drop_clipboards () {
        foreach (var clipboard in clipboards) {
            clipboard.detach ();
        }
        clipboards = {};
    }

    /* Immediate: the session only carries it. */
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

    // A file dropped on the picture is copied into the guest by its agent, so
    // it needs spice-vdagent running.

    private SpiceDisplay[] all_displays () {
        SpiceDisplay[] result = {};
        if (display != null) {
            result += display;
        }
        head_displays.foreach ((index, widget) => result += widget);
        return result;
    }

    private void accept_files (SpiceDisplay widget) {
        var drop = new Gtk.DropTarget (typeof (Gdk.FileList), Gdk.DragAction.COPY);
        drop.accept.connect ((offer) => options.allow_file_transfer && !view_only && main_channel != null
                                        && offer.formats.contain_gtype (typeof (Gdk.FileList)));
        drop.drop.connect ((value, x, y) => {
            File[] files = {};
            foreach (var file in ((Gdk.FileList) value.get_boxed ()).get_files ()) {
                files += file;
            }
            if (files.length == 0 || !options.allow_file_transfer) {
                return false;
            }
            if (!is_agent_connected) {
                report ("files can only be sent while spice-vdagent runs in the guest");
                return false;
            }
            send_files.begin (files);
            return true;
        });
        widget.add_controller (drop);
    }

    private async void send_files (File[] files) {
        var what = files.length == 1 ? files[0].get_basename () : "%d files".printf (files.length);
        // The array goes over terminated, as spice-glib wants it.
        var list = new File?[files.length + 1];
        for (int i = 0; i < files.length; i++) {
            list[i] = files[i];
        }
        report ("sending %s to the guest".printf (what));
        try {
            yield main_channel.file_copy_async (list, FileCopyFlags.NONE, null, null);
            report ("sent %s".printf (what));
        } catch (Error e) {
            report ("could not send %s: %s".printf (what, e.message));
        }
    }

    public bool set_file_transfer_enabled (bool enabled) {
        options.allow_file_transfer = enabled;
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
            drop_clipboards ();
            clipboards += new SpiceClipboard (main_channel, get_clipboard ());
#if !WINDOWS && !DARWIN
            clipboards += new SpiceClipboard (main_channel, get_primary_clipboard (), SpiceClipboard.PRIMARY);
#endif
            apply_clipboard ();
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
        foreach (var monitor in SpiceDisplay.monitors_of (channel)) {
            // A head the guest switched off is listed at zero size.
            if (monitor.width > 0 && monitor.height > 0) {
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
                                          ok && sent ? "" : " (refused)"));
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
            if (parent != null && parent.get_parent () != null && parent.get_root () != null) {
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
        var widget = new SpiceDisplay (session, channel_id, monitor_id);
        configure_head_display (widget);
        var box = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 0);
        box.append (widget);

        // A head the guest never makes is a grey rectangle that says nothing
        // about why; the panel does, once the guest has clearly not answered.
        var overlay = new Gtk.Overlay ();
        overlay.child = box;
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
     * drives the head from the widget's own size, and the window is exactly
     * one monitor. */
    private void configure_head_display (SpiceDisplay widget) {
        widget.resize_guest = true;
        apply_scaling (widget);
        // A file dropped on the second monitor goes to the same guest.
        accept_files (widget);
        widget.shortcut.connect ((scancode) => window_shortcut (widget, scancode));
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
        var box = widget.get_parent () as Gtk.Box;
        if (box == null) {
            return false;
        }
        var replacement = new SpiceDisplay (session, channel_id, monitor_id);
        box.remove (widget);
        widget.detach ();
        configure_head_display (replacement);
        box.append (replacement);
        head_displays.insert (index, replacement);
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
        widget.detach ();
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
        var widget = new SpiceDisplay (session, channel_id);
        widget.resize_guest = options.auto_resize;
        apply_scaling (widget);
        accept_files (widget);
        widget.shortcut.connect ((scancode) => window_shortcut (widget, scancode));
        if (placeholder_label != null) {
            stack_area.remove (placeholder_label);
            placeholder_label = null;
        }
        Ui.pack (stack_area, widget, true);

        display = widget;
        is_connected = true;
        show_staleness ();
        var window = Ui.window_of (this);
        if (window != null && window.is_active && widget.get_mapped ()) {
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

    /* Grey while what is drawn is old news. */
    private void show_staleness () {
        foreach (var widget in all_displays ()) {
            widget.stale_picture = !is_connected || pending;
        }
    }

    // -- the view menu -------------------------------------------------------------

    /* The tab's head only; extra heads keep it on. */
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

    /* With resizing on this asks the guest for fewer pixels, so 200% asks
     * for a quarter and draws them larger -- the answer to a console lagging
     * on a HiDPI screen. */
    public override void set_console_scale (int percent) {
        options.console_scale = ConsoleScale.clamp (percent);
        foreach (var widget in all_displays ()) {
            apply_scaling (widget);
        }
    }

    /* Per widget and immediate, letting go of any grab on the way in. */
    public override bool set_view_only (bool enabled) {
        no_input = enabled;
        foreach (var widget in all_displays ()) {
            widget.view_only = enabled;
        }
        if (enabled) {
            release_input ();
        }
        return true;
    }

    /* A zoomed console implies scaling without touching the stored
     * scale-to-fit preference. Every display passes through here, so
     * view-only reaches heads opened later too. */
    private void apply_scaling (SpiceDisplay widget) {
        widget.view_only = view_only;
        widget.fit = options.scale_to_fit || options.console_scale != 100;
        widget.zoom = options.console_scale;
    }

    public override bool send_keys (uint32[] keysyms) {
        if (display == null) {
            report ("no display yet");
            return false;
        }
        display.send_keysyms (keysyms);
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
            widget.release_input ();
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

    /* The guest's own pixels, at the guest's resolution. */
    public override Gdk.Texture? picture () {
        return display != null ? display.picture () : null;
    }

    // -- lifecycle -------------------------------------------------------------------

    public override void show_pending_state (string heading, string detail = "") {
        if (closed) {
            return;
        }
        pending = true;
        panel.show_message (heading, detail, "network-offline-symbolic", false, null, true);
        show_staleness ();
    }

    public override void clear_pending_state () {
        if (!pending) {
            return;
        }
        pending = false;
        if (is_connected) {
            panel.hide_message ();
        }
        show_staleness ();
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
        show_staleness ();
    }

    private void on_closed (string reason) {
        if (closed) {
            return;
        }
        var was_connected = is_connected;
        is_connected = false;
        notify_monitors ();
        panel.show_message ("Connection closed", reason);
        show_staleness ();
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
        drop_clipboards ();
        if (display != null) {
            display.detach ();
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
