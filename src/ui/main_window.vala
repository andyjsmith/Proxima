/* The main window.
 *
 * Menu bar, toolbar, inventory sidebar, and up to four panes of tabs. Every
 * call that touches the network runs on a worker thread and comes back
 * through Idle.add; nothing else may block the main loop, which also draws
 * the consoles.
 *
 * A guest's tab holds its summary and its console: SPICE where the guest
 * has a SPICE display, VNC otherwise, and a serial terminal for containers
 * and node shells. A console can be popped out into a window of its own or
 * taken full screen, across every monitor where the guest has heads. */

namespace Proxima {

/* One change asked for, and what would show that it happened. Resolved by
 * the field reaching the target, by it changing to anything else (somebody
 * else got there first), or by the deadline -- a row must never spin for
 * ever. */
private class PendingChange {
    public string field;   // "name" or "status"
    public string was;
    public string? target;
    public string label;
    public int64 deadline;
    public string? name;

    public PendingChange (string field, string was, string? target, string label, int64 deadline,
                          string? name) {
        this.field = field;
        this.was = was;
        this.target = target;
        this.label = label;
        this.deadline = deadline;
        this.name = name;
    }

    public bool resolved_by (Guest? guest, int64 now) {
        if (guest == null || now >= deadline) {
            return true;
        }
        var current = field == "name" ? guest.name : guest.status;
        if (target != null && current == target) {
            return true;
        }
        return current != was;
    }
}

private class PendingAction {
    public string was;
    public int64 deadline;
    public PendingAction (string was, int64 deadline) {
        this.was = was;
        this.deadline = deadline;
    }
}

public delegate void MenuCallback ();

public class MainWindow : Gtk.Window, ShortcutHost {
    public const string APP_NAME = "Proxima";
    public const int PENDING_TIMEOUT = 45;
    public const int RENAME_TIMEOUT = 30;
    public const int REBOOT_ACK = 8;
    public const int RESTORE_TIMEOUT = 90;

    private delegate JsonValue? ApiCall () throws ApiError;
    private delegate string Render (JsonValue? result);

    public Config config;
    public ConnectionManager connections = new ConnectionManager ();

    private HashTable<string, ConsoleView> consoles = new HashTable<string, ConsoleView> (str_hash, str_equal);
    private HashTable<string, GuestTab> tabs = new HashTable<string, GuestTab> (str_hash, str_equal);
    private HashTable<string, NodeTab> node_tabs = new HashTable<string, NodeTab> (str_hash, str_equal);
    private HashTable<string, PendingChange> busy = new HashTable<string, PendingChange> (str_hash, str_equal);
    private HashTable<string, PendingAction> pending_actions =
        new HashTable<string, PendingAction> (str_hash, str_equal);
    private HashTable<string, string> console_offline = new HashTable<string, string> (str_hash, str_equal);

    // Choices made for one tab, forgotten when it closes: the protocol it
    // was switched to, view-only, and the status bar's switches.
    // Guests whose Slipstream console did not open; they get another until the
    // tab closes or somebody asks for it again.
    private HashTable<string, string> slip_failed = new HashTable<string, string> (str_hash, str_equal);
    private GenericSet<string> force_slip = new GenericSet<string> (str_hash, str_equal);
    private GenericSet<string> force_vnc = new GenericSet<string> (str_hash, str_equal);
    private GenericSet<string> force_spice = new GenericSet<string> (str_hash, str_equal);
    private GenericSet<string> force_serial = new GenericSet<string> (str_hash, str_equal);
    private GenericSet<string> view_only_keys = new GenericSet<string> (str_hash, str_equal);
    private HashTable<string, bool?> session_switches = new HashTable<string, bool?> (str_hash, str_equal);
    // When we last dropped our own SPICE session on a guest, so QEMU still
    // counting it is not mistaken for a stranger.
    private HashTable<string, int64?> recent_spice = new HashTable<string, int64?> (str_hash, str_equal);
    // Rebuilds in flight, against the poll asking for another every tick.
    private HashTable<string, int64?> reconnecting = new HashTable<string, int64?> (str_hash, str_equal);
    private HashTable<string, ConsoleWindow> popouts = new HashTable<string, ConsoleWindow> (str_hash, str_equal);
    private HashTable<string, int> popout_pages = new HashTable<string, int> (str_hash, str_equal);
    private UsbDeviceDialog? usb_dialog;
    private UsbPlugPrompt? usb_prompt;
    private bool updating_usb_menu;
    private string telemetry_text = "";
    private string protocol_note = "";
    private uint telemetry_source;
    private Gtk.Overlay console_overlay;
    public FullscreenController fullscreen_control;

    private uint poll_source;
    private bool poll_busy;
    private uint poll_every;
    private int64 active_until;
    private bool closing;
    private bool folder_scan;
    private bool update_pending;
    private bool syncing_toggles;
    private bool updating_view_menu;
    private bool ready;
    private bool agent_ok;
    private Gtk.Widget? switching_to;
    private string[] restore_keys = {};
    private string[] restore_nodes = {};
    private int64 restore_until;

    private int normal_width;
    private int normal_height;
    private bool was_maximized;

    private Gtk.ShortcutController shortcuts = new Gtk.ShortcutController ();
    private Toolbar.Controls action_items = new Toolbar.Controls ();
    private Toolbar.Controls snapshot_items = new Toolbar.Controls ();

    private Ui.MenuBar menubar;
    private Ui.ToolBar toolbar;
    private Gtk.HeaderBar? header_bar;
    private Gtk.Label? subtitle;
    private Gtk.Paned paned;
    public Sidebar sidebar;
    public SplitView panes;
    private TaskFeed task_feed;
    private Gtk.Box statusbar_box;
    private Gtk.Label status_label_main;
    private Gtk.Label protocol_label;
    private Gtk.Label connection_label;
    private StatusIndicator vdagent_icon;
    private StatusIndicator qga_icon;
    private StatusIndicator audio_icon;
    private StatusIndicator mic_icon;
    private bool protocol_menu_open;
    private StatusIndicator smartcard_icon;
    private StatusIndicator usb_icon;
    private StatusIndicator transfer_icon;

    private Ui.Menu disconnect_menu;
    private Ui.MenuItem disconnect_item;
    private Ui.MenuItem switch_protocol_item;
    private Ui.MenuItem ctrl_alt_del_item;
    private Ui.MenuItem send_key_item;
    private Ui.MenuItem screenshot_item;
    private Ui.MenuItem usb_menu_item;
    private Ui.Menu usb_menu;
    private Ui.MenuItem fullscreen_item;
    private Ui.CheckMenuItem all_monitors_item;
    private Ui.CheckMenuItem view_only_item;
    private Ui.CheckMenuItem auto_resize_item;
    private Ui.CheckMenuItem scaling_item;
    private Ui.MenuItem console_scale_item;
    private Ui.RadioMenuItem[] console_scale_items = {};
    private Ui.MenuItem codec_item;
    private Ui.RadioMenuItem[] codec_items = {};
    private Ui.MenuItem compression_item;
    private Ui.RadioMenuItem[] compression_items = {};
    private Ui.MenuItem bandwidth_item;
    private Ui.RadioMenuItem[] bandwidth_items = {};
    private Ui.MenuItem effects_item;
    private HashTable<string, Ui.CheckMenuItem> effects_items =
        new HashTable<string, Ui.CheckMenuItem> (str_hash, str_equal);
    private Ui.MenuItem refresh_frame_item;
    private Ui.ToolButton popout_tb;
    private Ui.ToolButton fullscreen_tb;
    private Ui.MenuToolButton send_key_tb;
    private Ui.MenuItem agent_menu_item;
    private HashTable<string, Ui.MenuItem> agent_items = new HashTable<string, Ui.MenuItem> (str_hash, str_equal);
    private Ui.CheckMenuItem summary_view_item;
    private Ui.MenuItem split_item;
    private Ui.MenuItem close_console_item;

    private Ui.ToggleToolButton console_tool_item;
    private Ui.ToolButton split_item_tb;
    private Ui.ToggleToolButton tree_tool_item;
    private Ui.ToggleToolButton tasks_tool_item;

    private Theme.DarkModeWatcher dark_watcher;

    public MainWindow (Config config) {
        Object (title: APP_NAME);
        this.config = config;

        // The size it has when not maximised, then whether it was: setting
        // the size first means unmaximising lands on last session's size.
        normal_width = (int) config.get_int ("window_width");
        normal_height = (int) config.get_int ("window_height");
        was_maximized = config.get_bool ("window_maximized");
        set_default_size (normal_width, normal_height);
        if (was_maximized) {
            Platform.maximize (this);
        }
        // Fullscreen is a console mode, never what the app reopens as, so
        // the flag keeps its last value meanwhile.
        notify["maximized"].connect (() => {
            if (!fullscreened) {
                was_maximized = maximized;
            }
        });
        close_request.connect (() => {
            shutdown ();
            Ui.quit ();
            return false;
        });
        ((Gtk.Widget) this).realize.connect (() => apply_appearance ());
        // After whatever has the focus, so a console gets its keys first.
        shortcuts.scope = Gtk.ShortcutScope.MANAGED;
        ((Gtk.Widget) this).add_controller (shortcuts);
        // Clicking into another window must not grey the whole app out.
        Theme.keep_active (this);

        var root = new Gtk.Box (Gtk.Orientation.VERTICAL, 0);
        child = root;

        // The menu bar first either way: with a header bar it goes inside
        // it, and GTK settles the titlebar when the window is created.
        menubar = build_menubar ();
        toolbar = build_toolbar ();
        if (config.get_bool ("use_header_bar")) {
            header_bar = build_header_bar ();
            set_titlebar (header_bar);
        } else {
            embed_menubar_in_toolbar ();
        }
        Ui.pack (root, toolbar);

        paned = new Gtk.Paned (Gtk.Orientation.HORIZONTAL);
        paned.position = (int) config.get_int ("sidebar_width");

        var name_format = config.get_string ("tree_name_format");
        sidebar = new Sidebar (name_format != "" ? name_format : "name",
                               config.get ("templates_last") == null || config.get_bool ("templates_last"));
        sidebar.guest_selected.connect (on_guest_selected);
        sidebar.guest_activated.connect ((key) => open_console (key));
        sidebar.guest_action.connect (on_guest_action);
        sidebar.node_selected.connect (on_node_selected);
        sidebar.node_activated.connect ((key) => open_node (key));
        sidebar.node_action.connect ((key, action) => {
            if (action == "shell") {
                open_node_shell (key);
            } else if (action == "refresh") {
                refresh ();
            } else if (action == "create_vm") {
                create_guest (key, "qemu");
            } else if (action == "create_ct") {
                create_guest (key, "lxc");
            } else if (action == "storage") {
                open_storage (key);
            } else if (action == "manage") {
                open_node_manager (key);
            }
        });
        sidebar.datacenter_requested.connect (open_datacenter);
        sidebar.filter_changed.connect (() => refresh ());
        sidebar.bulk_action.connect (on_bulk_action);
        sidebar.view_changed.connect (on_view_changed);
        sidebar.connect_requested.connect (open_connect_dialog);
        sidebar.disconnect_requested.connect (disconnect_connection);
        sidebar.reconnect_requested.connect (reconnect_connection);
        sidebar.guest_moved.connect (move_guest_to_folder);
        sidebar.new_subfolder.connect (prompt_new_subfolder);
        sidebar.guest_renamed.connect (rename_guest);
        sidebar.clone_requested.connect (clone_guest);
        sidebar.delete_requested.connect (delete_guest);
        sidebar.settings_requested.connect (open_guest_settings);
        paned.start_child = sidebar;
        paned.resize_start_child = false;
        paned.shrink_start_child = false;

        panes = new SplitView ();
        panes.page_switched.connect (on_page_switched);
        panes.panes_changed.connect (() => sync_view_menu ());
        panes.pane_activated.connect (on_pane_activated);
        sidebar.change_view_mode (SidebarViews.resolve (config.get_string ("tree_view")));
        sidebar.update_view_button ();
        // Under an overlay, so the full screen bar floats over the console
        // without taking layout space from it.
        console_overlay = new Gtk.Overlay ();
        console_overlay.child = panes;
        paned.end_child = console_overlay;
        paned.resize_end_child = true;
        paned.shrink_end_child = false;
        Ui.pack (root, paned, true);

        fullscreen_control = new FullscreenController (
            this, console_overlay, () => current_console (),
            () => { return new Gtk.Widget[] { menubar, toolbar, statusbar_box, sidebar, task_feed }; },
            () => all_monitors_enabled (), (keys) => send_key (keys),
            action_items, (name) => run_action_on_selection (name),
            snapshot_items, (which) => snapshot_action (which));
        fullscreen_control.entered.connect (() => panes.set_show_tabs (false));
        fullscreen_control.left.connect (() => panes.set_show_tabs (true));
        fullscreen_control.watch_keys (this);

        task_feed = new TaskFeed (connections, (uint) int64.max (1, config.get_int ("task_refresh_seconds")));
        task_feed.closed.connect (() => set_toggle (tasks_tool_item, false));
        Ui.pack (root, task_feed);

        statusbar_box = build_statusbar ();
        Ui.pack (root, statusbar_box);

        // Alt-tabbing away must not leave a guest holding the keyboard.
        notify["is-active"].connect (() => {
            if (!is_active) {
                consoles.foreach ((key, console) => console.release_input ());
            }
        });

        dark_watcher = new Theme.DarkModeWatcher ();
        dark_watcher.changed.connect ((dark) => {
            var mode = config.get_string ("color_mode");
            if (mode == "" || mode == "system") {
                apply_appearance ();
            }
        });

        // The figures behind the protocol label's tooltip, once a second.
        telemetry_source = Timeout.add_seconds (1, sample_telemetry);

        begin_session_restore ();
        set_status ("No connections. Use File > Connect.");
        refresh (true);
        schedule_poll ();
        ready = true;
        sync_view_menu ();
        context_changed ();
    }

    public bool guest_shortcut (uint scancode) {
        if (scancode == 0x1F) {  // S
            Idle.add (() => { summary_view_item.active = !summary_view_item.active; return false; });
            return true;
        }
        return fullscreen_control.handle_scancode (scancode);
    }

    // -- chrome ----------------------------------------------------------

    /* The menus share the toolbar's row rather than taking one of their own.
     * Moved, not copied: two menu bars would disagree about what is enabled. */
    private void embed_menubar_in_toolbar () {
        toolbar.prepend (new Gtk.Separator (Gtk.Orientation.VERTICAL));
        toolbar.prepend (menubar);
    }

    private Gtk.HeaderBar build_header_bar () {
        var bar = new Gtk.HeaderBar ();
        bar.show_title_buttons = true;
        // Stated rather than inherited: unset on Windows means no close button.
        bar.decoration_layout = ":minimize,maximize,close";
        var heading = new Gtk.Box (Gtk.Orientation.VERTICAL, 0);
        heading.valign = Gtk.Align.CENTER;
        var name = new Gtk.Label (APP_NAME);
        name.add_css_class ("title");
        subtitle = new Gtk.Label (null);
        subtitle.add_css_class ("subtitle");
        heading.append (name);
        heading.append (subtitle);
        bar.title_widget = heading;
        bar.pack_start (menubar);
        return bar;
    }

    private Ui.MenuItem menu_item (Ui.Menu menu, string label, owned MenuCallback callback, string? accel = null) {
        var item = new Ui.MenuItem.with_label (label);
        MenuCallback handler = (owned) callback;
        item.chosen.connect (() => handler ());
        menu.append (item);
        if (accel != null) {
            add_accel (item, accel);
        }
        return item;
    }

    private void add_accel (Ui.MenuItem item, string accel) {
        uint key;
        Gdk.ModifierType modifiers;
        Gtk.accelerator_parse (accel, out key, out modifiers);
        item.show_shortcut (key, modifiers);
        shortcuts.add_shortcut (new Gtk.Shortcut (new Gtk.KeyvalTrigger (key, modifiers),
                                                  new Gtk.CallbackAction (() => {
            if (!item.sensitive) {
                return false;
            }
            item.clicked ();
            return true;
        })));
    }

    private Ui.MenuBar build_menubar () {
        var bar = new Ui.MenuBar ();

        var file_menu = new Ui.Menu ();

        menu_item (file_menu, "Connect...", open_connect_dialog, "<Control>n");
        menu_item (file_menu, "New Virtual Machine...", () => create_guest (null, "qemu"), "<Control><Shift>n");
        menu_item (file_menu, "New Container...", () => create_guest (null, "lxc"));
        menu_item (file_menu, "Datacenter...", open_datacenter_selected);
        file_menu.separate ();
        menu_item (file_menu, "Refresh Inventory", () => refresh (), "F5");
        menu_item (file_menu, "Preferences...", open_settings);
        file_menu.separate ();
        disconnect_menu = new Ui.Menu ();
        disconnect_item = new Ui.MenuItem.with_label ("Disconnect");
        disconnect_item.submenu = disconnect_menu;
        disconnect_item.sensitive = false;
        file_menu.append (disconnect_item);
        menu_item (file_menu, "Quit", quit);
        bar.add_menu ("_File", file_menu);

        var vm_menu = new Ui.Menu ();

        menu_item (vm_menu, "Open Console", open_console_selected);
        switch_protocol_item = menu_item (vm_menu, "Reopen Console with VNC", switch_console_protocol);
        ctrl_alt_del_item = menu_item (vm_menu, "Send Ctrl+Alt+Del", () => send_key (Keys.CTRL_ALT_DEL));
        send_key_item = new Ui.MenuItem.with_label ("Send Key");
        send_key_item.submenu = Toolbar.send_key_menu ((keys) => send_key (keys));
        vm_menu.append (send_key_item);
        screenshot_item = menu_item (vm_menu, "Save Console Screenshot...", save_screenshot);
        vm_menu.separate ();
        foreach (unowned Actions.Action action in Actions.power_actions ()) {
            if (action.name == "resume") {
                continue;  // shown on the Start entry when it applies
            }
            var name = action.name;
            var item = menu_item (vm_menu, action.label, () => run_action_on_selection (name));
            item.sensitive = false;
            action_items.add (name, item);
        }
        vm_menu.separate ();
        snapshot_items.add ("take", menu_item (vm_menu, "Take Snapshot...", () => snapshot_action ("take")));
        snapshot_items.add ("revert", menu_item (vm_menu, "Revert to Latest Snapshot",
                                                 () => snapshot_action ("revert")));
        snapshot_items.add ("manage", menu_item (vm_menu, "Manage Snapshots...", () => snapshot_action ("manage")));
        vm_menu.separate ();
        menu_item (vm_menu, "Hardware...", () => on_context_guest ("hardware"));
        menu_item (vm_menu, "Options...", () => on_context_guest ("options"));
        menu_item (vm_menu, "Firewall...", () => on_context_guest ("firewall"));
        menu_item (vm_menu, "Back Up Now...", () => on_context_guest ("backup"));
        menu_item (vm_menu, "Backups...", () => on_context_guest ("backups"));
        menu_item (vm_menu, "Migrate...", () => on_context_guest ("migrate"));
        menu_item (vm_menu, "Clone...", () => on_context_guest ("clone"));
        menu_item (vm_menu, "Convert to Template...", () => on_context_guest ("template"));
        vm_menu.separate ();
        usb_menu_item = new Ui.MenuItem.with_label ("USB Devices");
        usb_menu = new Ui.Menu ();
        usb_menu_item.submenu = usb_menu;
        // Filled as it opens, from the console in front at that moment.
        usb_menu.opening.connect (rebuild_usb_menu);
        vm_menu.append (usb_menu_item);
        vm_menu.separate ();
        agent_menu_item = new Ui.MenuItem.with_label ("Guest Agent");
        var agent_menu = new Ui.Menu ();
        agent_menu_item.submenu = agent_menu;
        agent_items.insert ("info", menu_item (agent_menu, "OS Information", agent_os_info));
        agent_items.insert ("network", menu_item (agent_menu, "Network Interfaces", agent_network));
        agent_items.insert ("exec", menu_item (agent_menu, "Run Command...", agent_run_command));
        agent_menu.separate ();
        agent_items.insert ("ssh", menu_item (agent_menu, "Open SSH", () => open_remote ("ssh")));
        agent_items.insert ("rdp", menu_item (agent_menu, "Open RDP", () => open_remote ("rdp")));
        vm_menu.append (agent_menu_item);
        bar.add_menu ("_VM", vm_menu);
        foreach (var widget in new Gtk.Widget[] { switch_protocol_item, ctrl_alt_del_item, send_key_item,
                                                   screenshot_item, usb_menu_item }) {
            widget.sensitive = false;
        }

        bar.add_menu ("Vie_w", build_view_menu ());

        var help_menu = new Ui.Menu ();

        menu_item (help_menu, "Check for Updates...", check_updates_now);
        menu_item (help_menu, "Open Log Folder", open_log_folder);
        help_menu.separate ();
        menu_item (help_menu, "About", about);
        bar.add_menu ("_Help", help_menu);
        return bar;
    }

    /* Console view controls, acting on the console tab in front. Entries
     * disable themselves for a protocol that does not support them. */
    private Ui.Menu build_view_menu () {
        var menu = new Ui.Menu ();
        summary_view_item = new Ui.CheckMenuItem.with_label ("Summary");
        summary_view_item.tooltip_text = "Show this guest's summary instead of its console";
        summary_view_item.sensitive = false;
        summary_view_item.toggled.connect (on_summary_toggled);
        add_accel (summary_view_item, "<Control><Alt>s");
        menu.append (summary_view_item);

        fullscreen_item = menu_item (menu, "Full Screen", () => fullscreen_control.toggle (),
                                     "<Control><Alt>Return");
        // "Monitors" because the ones it means are yours, not the guest's.
        all_monitors_item = new Ui.CheckMenuItem.with_label ("Use All Monitors");
        all_monitors_item.active = all_monitors_enabled ();
        all_monitors_item.toggled.connect (() => {
            if (updating_view_menu) {
                return;
            }
            config.set_bool ("fullscreen_all_monitors", all_monitors_item.active);
            config.save ();
        });
        menu.append (all_monitors_item);
        menu.separate ();

        // Above the picture settings: it changes what the console does, and
        // it is the one entry somebody might want before handing over.
        view_only_item = new Ui.CheckMenuItem.with_label ("View Only");
        view_only_item.tooltip_text = "Watch without sending keyboard or mouse to the guest";
        view_only_item.toggled.connect (on_view_only_toggled);
        menu.append (view_only_item);
        menu.separate ();

        auto_resize_item = new Ui.CheckMenuItem.with_label ("Auto-resize Guest");
        auto_resize_item.tooltip_text = "Requires spice-vdagent";
        auto_resize_item.toggled.connect (() => {
            var console = current_console ();
            if (!updating_view_menu && console != null) {
                console.set_auto_resize (auto_resize_item.active);
                save_guest_pref ("auto_resize", JsonValue.from_bool (auto_resize_item.active));
            }
        });
        menu.append (auto_resize_item);

        scaling_item = new Ui.CheckMenuItem.with_label ("Scale to Fit");
        scaling_item.toggled.connect (() => {
            var console = current_console ();
            if (!updating_view_menu && console != null) {
                console.set_scaling (scaling_item.active);
                save_guest_pref ("scale_to_fit", JsonValue.from_bool (scaling_item.active));
            }
        });
        menu.append (scaling_item);

        string[] scale_labels = {};
        foreach (var percent in CONSOLE_SCALES) {
            scale_labels += "%d%%".printf (percent);
        }
        console_scale_item = radio_submenu (menu, "Display Scaling", scale_labels, out console_scale_items,
                                            (index) => {
            var console = current_console ();
            if (console != null) {
                console.set_console_scale (CONSOLE_SCALES[index]);
                save_guest_pref ("console_scale", JsonValue.from_int (CONSOLE_SCALES[index]));
            }
        });
        console_scale_item.tooltip_text = "Draw the guest larger. On SPICE this asks the guest for fewer pixels, "
                                          + "which is also less to send";
        menu.separate ();

        codec_item = radio_submenu (menu, "Video Codec", SpiceChoices.CODEC_LABELS, out codec_items, (index) => {
            var console = current_console ();
            if (console != null) {
                console.set_codec_index (index);
                save_guest_pref ("codec_index", JsonValue.from_int (index));
            }
        });
        compression_item = radio_submenu (menu, "Image Compression", SpiceChoices.COMPRESSION_LABELS, out compression_items,
                                          (index) => {
            var console = current_console ();
            if (console != null) {
                console.set_compression_index (index);
                save_guest_pref ("compression_index", JsonValue.from_int (index));
            }
        });

        bandwidth_item = radio_submenu (menu, "Slipstream Bandwidth", BandwidthLimit.LABELS, out bandwidth_items,
                                        (index) => {
            var console = current_console ();
            if (console != null) {
                console.set_bandwidth_index (index);
                save_guest_pref ("bandwidth_mbps", JsonValue.from_int (BandwidthLimit.MBPS[index]));
            }
        });
        bandwidth_item.tooltip_text = "Automatic measures the network and stays below what it can carry. Less "
                                      + "bandwidth means a softer picture while it moves";

        // Independent, so not radio buttons; read when a display channel is
        // made, so changing one rebuilds the console -- hence a submenu.
        effects_item = new Ui.MenuItem.with_label ("Bandwidth");
        var effects_menu = new Ui.Menu ();
        for (int i = 0; i < SpiceChoices.EFFECT_NAMES.length; i++) {
            var entry = new Ui.CheckMenuItem.with_label ("Disable %s".printf (SpiceChoices.EFFECT_LABELS[i]));
            entry.tooltip_text = "Asks the guest to drop this. Needs spice-vdagent in the guest, and reconnects "
                                 + "the console";
            var name = SpiceChoices.EFFECT_NAMES[i];
            entry.toggled.connect (() => on_effect_toggled (entry, name));
            effects_menu.append (entry);
            effects_items.insert (name, entry);
        }
        effects_item.submenu = effects_menu;
        menu.append (effects_item);
        menu.separate ();

        // One entry: none, side by side, stacked, and round again.
        split_item = menu_item (menu, "Split Side by Side", cycle_split);
        menu.separate ();
        refresh_frame_item = menu_item (menu, "Refresh Framebuffer", () => {
            var console = current_console ();
            if (console != null) {
                console.refresh_framebuffer ();
            }
        });
        close_console_item = menu_item (menu, "Close Console", close_current_console, "<Control>w");
        foreach (var widget in new Gtk.Widget[] { fullscreen_item, effects_item, all_monitors_item, view_only_item,
                                                   auto_resize_item, scaling_item, console_scale_item, codec_item,
                                                   compression_item, bandwidth_item, split_item, refresh_frame_item,
                                                   close_console_item }) {
            widget.sensitive = false;
        }
        return menu;
    }

    private delegate void IndexHandler (int index);

    /* Mutually exclusive options in a submenu. */
    private Ui.MenuItem radio_submenu (Ui.Menu parent, string label, string[] options,
                                        out Ui.RadioMenuItem[] widgets, owned IndexHandler handler) {
        var item = new Ui.MenuItem.with_label (label);
        var submenu = new Ui.Menu ();
        Ui.RadioMenuItem[] made = {};
        IndexHandler chosen = (owned) handler;
        var group = new GenericArray<Ui.RadioMenuItem> ();
        for (int i = 0; i < options.length; i++) {
            var radio = new Ui.RadioMenuItem (group, options[i]);
            var index = i;
            radio.toggled.connect (() => {
                if (!updating_view_menu && radio.active) {
                    chosen (index);
                }
            });
            submenu.append (radio);
            made += radio;
        }
        item.submenu = submenu;
        parent.append (item);
        widgets = made;
        return item;
    }

    private Ui.ToolBar build_toolbar () {
        var bar = new Ui.ToolBar ();
        // One toggle for console and summary: down is the console. With
        // nothing open it is also the way in.
        console_tool_item = new Ui.ToggleToolButton ();
        console_tool_item.label = "Console";
        console_tool_item.icon_name = "video-display-symbolic";
        console_tool_item.is_important = true;
        console_tool_item.tooltip_text = "Switch between console and summary view";
        console_tool_item.sensitive = false;
        console_tool_item.toggled.connect (on_console_toggled);
        bar.append (console_tool_item);
        bar.separate ();

        Toolbar.add_power_buttons (bar, action_items, (name) => run_action_on_selection (name));
        bar.separate ();
        Toolbar.add_snapshot_buttons (bar, snapshot_items, (name) => snapshot_action (name));
        bar.separate ();

        popout_tb = Toolbar.tool_button ("Pop Out", "window-new-symbolic", "Open this console in its own window");
        popout_tb.clicked.connect (popout_console);
        bar.append (popout_tb);
        split_item_tb = Toolbar.tool_button ("Split", "view-dual-symbolic", "Split Side by Side");
        split_item_tb.clicked.connect (cycle_split);
        bar.append (split_item_tb);
        fullscreen_tb = Toolbar.tool_button ("Full Screen", "view-fullscreen-symbolic",
                                             "Full screen (Ctrl+Alt+Enter)");
        fullscreen_tb.clicked.connect (() => fullscreen_control.toggle ());
        bar.append (fullscreen_tb);
        send_key_tb = Toolbar.send_key_button ((keys) => send_key (keys));
        send_key_tb.sensitive = false;
        bar.append (send_key_tb);
        foreach (var widget in new Gtk.Widget[] { popout_tb, fullscreen_tb }) {
            widget.sensitive = false;
        }
        bar.separate ();

        // Both panes are toggles that stay pressed while open.
        tree_tool_item = new Ui.ToggleToolButton ();
        tree_tool_item.label = "Tree";
        tree_tool_item.icon_name = "sidebar-show-symbolic";
        tree_tool_item.tooltip_text = "Show or hide the inventory tree";
        tree_tool_item.active = config.get ("sidebar_visible") == null || config.get_bool ("sidebar_visible");
        tree_tool_item.toggled.connect (() => {
            if (syncing_toggles) {
                return;
            }
            sidebar.visible = tree_tool_item.active;
            config.set_bool ("sidebar_visible", tree_tool_item.active);
            config.save ();
        });
        bar.append (tree_tool_item);

        tasks_tool_item = new Ui.ToggleToolButton ();
        tasks_tool_item.label = "Tasks";
        tasks_tool_item.icon_name = "view-list-symbolic";
        tasks_tool_item.tooltip_text = "Show or hide the cluster task list";
        tasks_tool_item.toggled.connect (() => {
            if (syncing_toggles) {
                return;
            }
            if (tasks_tool_item.active) {
                task_feed.open ();
            } else {
                task_feed.close ();
            }
        });
        bar.append (tasks_tool_item);
        return bar;
    }

    private void set_toggle (Ui.ToggleToolButton item, bool active) {
        if (item.active == active) {
            return;
        }
        syncing_toggles = true;
        item.active = active;
        syncing_toggles = false;
    }

    private Gtk.Box build_statusbar () {
        var box = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6);
        box.add_css_class ("statusbar-box");
        status_label_main = new Gtk.Label (null);
        status_label_main.xalign = 0;
        status_label_main.ellipsize = Pango.EllipsizeMode.END;
        Ui.pack (box, status_label_main, true);

        // A box of their own, so the spacing between icons is one knob.
        var strip = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 4);
        Ui.pack (box, strip);
        vdagent_icon = new StatusIndicator ("edit-paste-symbolic", "SPICE agent", true);
        qga_icon = new StatusIndicator ("application-x-executable-symbolic", "Guest agent");
        audio_icon = new StatusIndicator ("audio-volume-high-symbolic", "Audio", true);
        mic_icon = new StatusIndicator ("audio-input-microphone-symbolic", "Microphone", true);
        smartcard_icon = new StatusIndicator ("auth-smartcard-symbolic", "Smartcard", true);
        usb_icon = new StatusIndicator ("media-removable-symbolic", "USB redirection", true);
        transfer_icon = new StatusIndicator ("document-send-symbolic", "File drag and drop", true);
        foreach (var indicator in new StatusIndicator[] { vdagent_icon, qga_icon, audio_icon, mic_icon,
                                                          smartcard_icon, usb_icon, transfer_icon }) {
            Ui.pack (strip, indicator);
            set_indicator (indicator, Support.UNSUPPORTED, indicator.label_text);
        }
        vdagent_icon.toggled.connect (() => toggle_switch ("clipboard", "clipboard sharing"));
        audio_icon.toggled.connect (() => toggle_switch ("audio", "audio"));
        mic_icon.toggled.connect (() => toggle_switch ("microphone", "microphone"));
        smartcard_icon.toggled.connect (() => toggle_switch ("smartcard", "smartcard redirection"));
        transfer_icon.toggled.connect (() => toggle_switch ("file_transfer", "file drag and drop"));
        usb_icon.toggled.connect (() => open_usb_dialog ());

        protocol_label = new Gtk.Label (null);
        protocol_label.xalign = 1;
        // Either button: a word in the status bar does not say which.
        var protocol_click = new Gtk.GestureClick ();
        protocol_click.button = 0;
        protocol_click.pressed.connect ((presses, x, y) => {
            var button = protocol_click.get_current_button ();
            if (button == Gdk.BUTTON_PRIMARY || button == Gdk.BUTTON_SECONDARY) {
                protocol_click.set_state (Gtk.EventSequenceState.CLAIMED);
                open_protocol_menu (x, y);
            }
        });
        protocol_label.add_controller (protocol_click);
        Ui.pack (box, protocol_label, false, true, 6);
        connection_label = new Gtk.Label (null);
        connection_label.xalign = 1;
        connection_label.add_css_class ("dim");
        Ui.pack (box, connection_label, false, true, 8);
        return box;
    }

    /* UNSUPPORTED is "not applicable"; the user's own switch is the strike. */
    private static void set_indicator (StatusIndicator icon, Support state, string label, bool enabled = true,
                                       string? detail = null, int can_toggle = -1) {
        string tooltip;
        if (detail != null) {
            tooltip = "%s: %s".printf (label, detail);
        } else if (!enabled) {
            tooltip = "%s: turned off".printf (label);
        } else if (state == Support.UNSUPPORTED) {
            tooltip = "%s: n/a".printf (label);
        } else if (state == Support.ON) {
            tooltip = "%s: connected".printf (label);
        } else {
            tooltip = "%s: not running".printf (label);
        }
        icon.set_state (state, tooltip, enabled, can_toggle);
    }

    public void set_status (string? text) {
        if (status_label_main == null) {
            return;
        }
        status_label_main.label = text ?? "";
    }

    private void status_later (string text) {
        Idle.add (() => { set_status (text); return false; });
    }

    // -- appearance ------------------------------------------------------

    public void apply_appearance () {
        Theme.apply (config);
        update_connection_label ();
    }

    private void update_connection_label () {
        var count = connections.connected ().length;
        var total = connections.length;
        string text;
        if (total == 0) {
            text = "not connected";
        } else if (count == 1 && total == 1) {
            text = connections.all ()[0].label;
        } else {
            text = "%d/%u servers".printf (count, total);
        }
        connection_label.label = text;
        if (header_bar != null) {
            subtitle.label = text;
        }
    }

    /* What is only read at startup, in one string to compare. */
    private string restart_settings () {
        return string.join ("|", config.get_string ("font_backend"), config.get_bool ("sw_decoders").to_string (),
                            config.get_bool ("hardware_acceleration").to_string ());
    }

    private void open_settings () {
        var before = restart_settings ();
        var dialog = new SettingsDialog (this, config);
        dialog.setting_changed.connect (() => {
            apply_appearance ();
            sidebar.change_view_mode (SidebarViews.resolve (config.get_string ("tree_view")));
        });
        Ui.run (dialog);
        task_feed.interval = (uint) int64.max (1, config.get_int ("task_refresh_seconds"));
        task_feed.restart ();
        var after = restart_settings ();
        if (before != after) {
            set_status ("Restart required for this change to take effect");
        } else if (config.get_bool ("use_header_bar") != (header_bar != null)) {
            // GTK picks a window's decorations when it is created.
            set_status ("Restart required to change the titlebar");
        }
        apply_name_formats ();
        restart_poll ();
    }

    // -- connections -----------------------------------------------------

    /* The client owning a guest or node, or null. Never another server's:
     * acting on the wrong cluster is the one destructive mistake here. */
    public ProxmoxApi? api_for_key (string key) {
        return connections.api_for_key (key);
    }

    /* Dial every saved connection in the background. */
    public void connect_saved () {
        var entries = config.get_array ("connections");
        foreach (var entry in entries.items ()) {
            if (!entry.is_object) {
                continue;
            }
            var host = entry.get_str ("host");
            var port = entry.get_int ("port", 8006);
            var connection = Connection.from_config (entry, Secrets.decode, Certs.pinned (config, host, (uint) port));
            if (connection.host != "") {
                connections.add (connection);
            }
        }
        if (connections.length == 0) {
            return;
        }
        sidebar.update (connections.all ());
        foreach (var connection in connections.all ()) {
            connect_async (connection);
        }
    }

    private void connect_async (Connection connection) {
        connection.state = ConnectionState.CONNECTING;
        sidebar.update (connections.all ());
        set_status ("Connecting to %s...".printf (connection.label));
        new Thread<bool> ("connect-" + connection.host, () => {
            try {
                connection.connect ();
            } catch (ApiError e) {
                var detail = ApiErrorDetail.last ();
                if (e is ApiError.CERT_MISMATCH || e is ApiError.CERT_UNTRUSTED) {
                    var cert = detail.cert;
                    var expected = detail.expected;
                    var mismatch = e is ApiError.CERT_MISMATCH;
                    Idle.add (() => { connection_untrusted (connection, cert, mismatch, expected); return false; });
                } else {
                    var text = e.message;
                    Idle.add (() => { connection_failed (connection, text); return false; });
                }
                return true;
            }
            Idle.add (() => { connection_ready (connection); return false; });
            return true;
        });
    }

    private void connection_ready (Connection connection) {
        set_status ("Connected to %s as %s".printf (connection.label, connection.username));
        sidebar.update (connections.all ());
        update_connection_label ();
        burst_poll (6);
    }

    /* Asked rather than failed. Nothing was sent: the refusal happens
     * during the handshake, before the credentials go anywhere. */
    private void connection_untrusted (Connection connection, CertInfo? cert, bool mismatch, string expected) {
        if (closing) {
            return;
        }
        if (cert == null || cert.sha256 == "") {
            connection_failed (connection, "could not read the certificate for %s".printf (connection.host));
            return;
        }
        if (!TrustCertificateDialog.ask (this, connection.host, connection.port, cert, mismatch, expected)) {
            connection_failed (connection, "the certificate was not trusted");
            return;
        }
        Certs.trust (config, connection.host, connection.port, cert);
        config.save ();
        connection.api.trust (cert.sha256);
        connect_async (connection);
    }

    private void connection_failed (Connection connection, string message) {
        // Left in the tree, marked failed, with the reason visible.
        connection.state = ConnectionState.FAILED;
        connection.error = message;
        set_status ("%s: %s".printf (connection.label, message));
        sidebar.update (connections.all ());
        update_connection_label ();
    }

    public void open_connect_dialog () {
        var connection = LoginDialog.run_login (this, config);
        if (connection == null) {
            return;
        }
        connections.add (connection);
        if (connection.save) {
            save_connections ();
        }
        sidebar.update (connections.all ());
        connection_ready (connection);
    }

    public void disconnect_connection (string connection_id) {
        var connection = connections.get (connection_id);
        if (connection == null) {
            return;
        }
        var prefix = connection_id + "/";
        foreach (var key in tabs.get_keys ()) {
            if (key.has_prefix (prefix)) {
                close_console (key);
            }
        }
        foreach (var key in node_tabs.get_keys ()) {
            if (key.has_prefix (prefix)) {
                close_node (key);
            }
        }
        connections.remove (connection_id);
        // A manual disconnect is a decision: stop reconnecting it at startup.
        save_connections ();
        sidebar.update (connections.all ());
        update_connection_label ();
        context_changed ();
        set_status ("Disconnected from %s".printf (connection_id));
    }

    public void reconnect_connection (string connection_id) {
        var connection = connections.get (connection_id);
        if (connection != null) {
            connect_async (connection);
        }
    }

    private void save_connections () {
        var list = JsonValue.new_array ();
        foreach (var connection in connections.all ()) {
            if (connection.save) {
                list.append (connection.to_config (Secrets.encode));
            }
        }
        config.set ("connections", list);
        config.save ();
    }

    // -- session ---------------------------------------------------------

    private bool restoring_session () {
        return config.get ("restore_session") == null || config.get_bool ("restore_session");
    }

    private void begin_session_restore () {
        if (!restoring_session ()) {
            return;
        }
        sidebar.restore_expansion (string_list ("session_expanded"));
        restore_keys = string_list ("session_consoles");
        // Node pages come back, never their shells.
        restore_nodes = string_list ("session_nodes");
        if (restore_keys.length > 0 || restore_nodes.length > 0) {
            restore_until = get_monotonic_time () + (int64) RESTORE_TIMEOUT * 1000000;
        }
    }

    private string[] string_list (string key) {
        string[] result = {};
        foreach (var item in config.get_array (key).items ()) {
            if (item.is_string) {
                result += item.as_string ();
            }
        }
        return result;
    }

    /* Reopen whichever saved tabs have turned up, server by server. */
    private void resume_session () {
        if (restore_keys.length == 0 && restore_nodes.length == 0) {
            return;
        }
        if (get_monotonic_time () >= restore_until) {
            restore_keys = {};
            restore_nodes = {};
            return;
        }
        string[] waiting_nodes = {};
        foreach (var key in restore_nodes) {
            if (node_for (key) == null) {
                waiting_nodes += key;
            } else {
                open_node (key, false);
            }
        }
        restore_nodes = waiting_nodes;

        string[] waiting = {};
        foreach (var key in restore_keys) {
            var guest = sidebar.guests.lookup (key);
            if (guest == null) {
                waiting += key;
                continue;
            }
            if (!guest.template) {
                // Not a click: each one explains itself on its own tab.
                open_console (key, false, false, true);
            }
        }
        restore_keys = waiting;
        if (restore_keys.length == 0 && panes.total_pages () > 1) {
            set_status ("Reopened %d tab(s)".printf (panes.total_pages ()));
        }
    }

    private void save_session () {
        if (!restoring_session ()) {
            return;
        }
        // Pane by pane, then tab order; which pane is not part of a session.
        string[] keys = {};
        string[] nodes = {};
        foreach (var page in panes.all_pages ()) {
            var tab = page as ViewTab;
            if (tab == null) {
                continue;
            }
            if (tab.guest_key != null) {
                keys += tab.guest_key;
            }
            if (tab.node_key != null) {
                nodes += tab.node_key;
            }
        }
        // A popped-out console is open too; it comes back as a tab.
        foreach (var key in popouts.get_keys ()) {
            if (!(key in keys)) {
                keys += key;
            }
        }
        config.set ("session_consoles", JsonValue.from_strings (keys));
        config.set ("session_nodes", JsonValue.from_strings (nodes));
        config.set ("session_expanded", JsonValue.from_strings (sidebar.expanded_ids ()));
    }

    // -- folders ---------------------------------------------------------

    public void move_guest_to_folder (string key, string path) {
        var guest = sidebar.guests.lookup (key);
        if (guest == null) {
            return;
        }
        string[] parts = {};
        foreach (var part in path.split ("/")) {
            if (part != "") {
                parts += part;
            }
        }
        if (string.joinv ("/", parts) == string.joinv ("/", guest.folder)) {
            return;
        }
        var api = api_for_key (key);
        if (api == null) {
            set_status ("that server is no longer connected");
            return;
        }
        new Thread<bool> ("folder-%lld".printf (guest.vmid), () => {
            try {
                var current = api.guest_notes (guest.node, guest.vmid, guest.kind);
                api.set_guest_notes (guest.node, guest.vmid, Notes.with_folder (current, parts), guest.kind);
            } catch (Error e) {
                status_later ("%s: could not move - %s".printf (guest.label, e.message));
                return true;
            }
            Idle.add (() => {
                guest.folder = parts;
                guest.notes_loaded = true;
                sidebar.rebuild ();
                set_status ("%s moved to %s".printf (guest.label, parts.length > 0 ? string.joinv ("/", parts)
                                                                                   : "the root"));
                return false;
            });
            return true;
        });
    }

    public void prompt_new_subfolder (string key) {
        var guest = sidebar.guests.lookup (key);
        if (guest == null) {
            return;
        }
        var parent = string.joinv ("/", guest.folder);
        var name = prompt ("New Subfolder", "Subfolder of %s:".printf (parent != "" ? parent : "the root"),
                           "Customer A");
        if (name == null) {
            return;
        }
        // "/" separates levels, so it cannot appear inside one.
        name = name.strip ().replace ("/", "-");
        move_guest_to_folder (key, parent != "" ? parent + "/" + name : name);
    }

    private class NotesResult {
        public string key;
        public string[] folder;
        public HashTable<string, string> settings;
    }

    /* Every unread guest's notes in one pass, applied at once, so the tree
     * goes straight from "Loading" to its final shape. Six threads, since
     * it is one round trip per guest. */
    private void load_folders () {
        if (!sidebar.folder_view || folder_scan) {
            return;
        }
        var pending = new GenericArray<Guest> ();
        sidebar.guests.foreach ((key, guest) => {
            if (!guest.notes_loaded) {
                pending.add (guest);
            }
        });
        if (pending.length == 0) {
            return;
        }
        folder_scan = true;
        var apis = new GenericArray<ProxmoxApi?> ();
        foreach (var guest in pending.data) {
            apis.add (api_for_key (guest.key));
        }
        new Thread<bool> ("folder-scan", () => {
            var results = new NotesResult[pending.length];
            var next = 0;
            var gate = Mutex ();
            Thread<bool>[] workers = {};
            for (int w = 0; w < int.min (6, (int) pending.length); w++) {
                workers += new Thread<bool> ("folder-read", () => {
                    while (true) {
                        gate.lock ();
                        var index = next++;
                        gate.unlock ();
                        if (index >= pending.length) {
                            return true;
                        }
                        var guest = pending[index];
                        var text = "";
                        var api = apis[index];
                        if (api != null) {
                            try {
                                text = api.guest_notes (guest.node, guest.vmid, guest.kind);
                            } catch (Error e) {
                                text = "";
                            }
                        }
                        var result = new NotesResult ();
                        result.key = guest.key;
                        result.folder = Notes.folder_of (text);
                        result.settings = Notes.settings_of (text);
                        results[index] = result;
                    }
                });
            }
            foreach (var worker in workers) {
                worker.join ();
            }
            Idle.add (() => { apply_folders (results); return false; });
            return true;
        });
    }

    private void apply_folders (NotesResult[] results) {
        folder_scan = false;
        foreach (var result in results) {
            if (result == null) {
                continue;
            }
            var guest = sidebar.guests.lookup (result.key);
            if (guest == null) {
                continue;
            }
            guest.notes_loaded = true;
            guest.folder = result.folder;
            guest.settings = result.settings;
            guest.settings_loaded = true;
        }
        if (sidebar.folder_view) {
            sidebar.rebuild ();
        }
        // Guests that arrived meanwhile still need reading.
        Idle.add (() => { load_folders (); return false; });
    }

    // -- renaming, settings, cloning, deleting ---------------------------

    public void rename_guest (string key, string name) {
        var guest = sidebar.guests.lookup (key);
        if (guest == null || name == guest.name) {
            return;
        }
        if (!valid_guest_name (name)) {
            error_dialog ("Invalid name", "Proxmox will not accept '%s'.\n\n".printf (name)
                          + "A name is made of letters, digits, hyphens and dots, and no part of it may "
                          + "start or end with a hyphen.");
            return;
        }
        var api = api_for_key (key);
        if (api == null) {
            return;
        }
        set_status ("%s: renaming to %s...".printf (guest.label, name));
        // The row shows the new name with a spinner from this moment.
        mark_busy (key, "name", guest.name, name, "Renaming to %s...".printf (name), RENAME_TIMEOUT, name);
        new Thread<bool> ("rename-%lld".printf (guest.vmid), () => {
            try {
                api.rename_guest (guest.node, guest.vmid, name, guest.kind);
            } catch (Error e) {
                var text = e.message;
                Idle.add (() => {
                    clear_busy (key);
                    set_status ("%s: rename failed - %s".printf (guest.label, text));
                    error_dialog ("Rename failed", text);
                    sidebar.rebuild ();
                    return false;
                });
                return true;
            }
            Idle.add (() => {
                // Not written onto the guest: the poll still reports the old
                // name for a moment. The row shows it from the busy entry.
                set_status ("Renamed to %s (%lld)".printf (name, guest.vmid));
                burst_poll (5);
                return false;
            });
            return true;
        });
    }

    /* Always re-read: the dialog edits hardware and carries the digest. */
    public void open_guest_settings (string key) {
        var guest = sidebar.guests.lookup (key);
        if (guest == null) {
            return;
        }
        var api = api_for_key (key);
        if (api == null) {
            set_status ("that server is no longer connected");
            return;
        }
        set_status ("%s: reading configuration...".printf (guest.label));
        new Thread<bool> ("settings-%lld".printf (guest.vmid), () => {
            try {
                var fresh = api.guest_config (guest.node, guest.vmid, guest.kind);
                Idle.add (() => {
                    absorb_config (guest, fresh);
                    show_guest_settings (guest, api);
                    return false;
                });
            } catch (Error e) {
                status_later ("%s: %s".printf (guest.label, e.message));
            }
            return true;
        });
    }

    private JsonValue guest_pref_entry (string key) {
        var prefs = config.get_object ("guest_prefs");
        var entry = prefs.get (key);
        return entry != null && entry.is_object ? entry : JsonValue.new_object ();
    }

    private void store_guest_pref (string key, string name, JsonValue value) {
        var prefs = config.get_object ("guest_prefs");
        var entry = prefs.get (key);
        if (entry == null || !entry.is_object) {
            entry = JsonValue.new_object ();
            prefs.set (key, entry);
        }
        entry.set (name, value);
        config.save ();
    }

    private void show_guest_settings (Guest guest, ProxmoxApi api) {
        set_status ("");
        var key = guest.key;
        var dialog = new VMSettingsDialog (this, api, guest, guest_pref_entry (key));
        dialog.saved_settings.connect ((settings) => {
            guest_settings_saved (key);
            reload_guest_details (key);
        });
        dialog.saved_local.connect ((values) => {
            foreach (var name in values.keys ()) {
                store_guest_pref (key, name, values.get (name));
            }
            guest_settings_saved (key);
        });
    }

    private void reload_guest_details (string key) {
        var guest = sidebar.guests.lookup (key);
        if (guest == null) {
            return;
        }
        ensure_config_loaded (guest, true);
        var tab = tabs.lookup (key);
        var api = api_for_key (key);
        if (tab != null && api != null) {
            tab.guest_summary.reload_guest (guest, api);
        }
    }

    /* Clipboard and microphone apply to the open session at once; audio
     * and the protocol decide which session is built, so for those the
     * status line says a reopen is needed rather than reconnecting
     * unasked. A session override from the status bar still wins. */
    private void guest_settings_saved (string key) {
        var guest = sidebar.guests.lookup (key);
        if (guest == null) {
            return;
        }
        var console = consoles.lookup (key);
        string[] pending = {};
        if (console != null && !console.is_placeholder) {
            foreach (var name in new string[] { "clipboard", "microphone" }) {
                if (!session_switches.contains (key + "|" + name) && console.supports (name)) {
                    console.set_switch (name, guest_switch (guest, name));
                }
            }
            if (!force_vnc.contains (key) && !force_spice.contains (key) && !force_serial.contains (key)
                && !force_slip.contains (key)) {
                var setting = guest.settings.lookup ("protocol") ?? "default";
                bool mismatch;
                if (guest.is_container) {
                    mismatch = console.protocol != (setting == "vnc" ? "vnc" : "serial");
                } else if (setting == "vnc") {
                    mismatch = console.protocol != "vnc";
                } else if (setting != "spice" && can_use_slip (guest) && !slip_failed.contains (key)
                           && !config.get_bool ("prefer_vnc")) {
                    mismatch = console.protocol != "slipstream";
                } else {
                    mismatch = console.protocol != "spice" && can_use_spice (guest) && !config.get_bool ("prefer_vnc");
                }
                if (mismatch) {
                    pending += "protocol";
                }
            }
        }
        context_changed ();
        if (pending.length > 0) {
            set_status ("%s: settings saved - reopen the console for the new %s setting to take effect".printf (
                guest.label, string.joinv (" and ", pending)));
        } else {
            set_status ("%s: settings saved".printf (guest.label));
        }
    }

    public void clone_guest (string key) {
        var guest = sidebar.guests.lookup (key);
        if (guest == null) {
            return;
        }
        var api = api_for_key (key);
        if (api == null) {
            set_status ("that server is no longer connected");
            return;
        }
        var dialog = new CloneDialog (this, api, guest);
        var response = Ui.run (dialog);
        var name = dialog.clone_name;
        var vmid = dialog.clone_vmid;
        var target = dialog.target_node;
        var full = dialog.full_clone;
        var storage = dialog.target_storage;
        dialog.destroy ();
        if (response != Ui.Answer.OK || vmid <= 0) {
            return;
        }
        set_status ("%s: cloning to %lld %s...".printf (guest.label, vmid, name));
        new Thread<bool> ("clone-%lld".printf (guest.vmid), () => {
            JsonValue? reply;
            try {
                reply = api.clone_guest (guest.node, guest.vmid, vmid, name, target, full, storage, guest.kind);
            } catch (Error e) {
                var text = e.message;
                Idle.add (() => {
                    set_status ("%s: clone failed - %s".printf (guest.label, text));
                    error_dialog ("Clone failed", text);
                    return false;
                });
                return true;
            }
            Idle.add (() => {
                var kind = full ? "Full" : "Linked";
                set_status ("%s clone %lld (%s) requested".printf (kind, vmid, name));
                task_feed.refresh ();
                burst_poll (20);
                // Minutes in is when a full clone runs out of space.
                watch_task (guest, "%s clone to %lld".printf (kind, vmid), reply);
                return false;
            });
            return true;
        });
    }

    // -- creating guests ---------------------------------------------------

    /* The node a "new guest" action means: the one named, the selected
     * node, the selected guest's node, or the first online node there is. */
    private string? node_for_new (string? node_key) {
        if (node_key != null) {
            return node_key;
        }
        var selected = sidebar.selected_node_key ();
        if (selected != null) {
            return selected;
        }
        var guest = sidebar.selected_guest ();
        if (guest != null) {
            return "%s/%s".printf (guest.connection, guest.node);
        }
        foreach (var node in sidebar.nodes.get_values ()) {
            if (node.online) {
                return node.key;
            }
        }
        return null;
    }

    public void create_guest (string? node_key, string kind) {
        var key = node_for_new (node_key);
        if (key == null) {
            set_status ("connect to a server first");
            return;
        }
        var api = api_for_key (key);
        if (api == null) {
            set_status ("that server is no longer connected");
            return;
        }
        var node_name = key.split ("/", 2)[1];
        FormData form;
        string node;
        string label;
        if (kind == "qemu") {
            var dialog = new CreateVmDialog (this, api, node_name);
            var response = Ui.run (dialog);
            var spec = dialog.spec ();
            node = dialog.node;
            dialog.destroy ();
            if (response != Ui.Answer.OK) {
                return;
            }
            form = spec.to_form ();
            label = "Create VM %lld".printf (spec.vmid);
        } else {
            var dialog = new CreateCtDialog (this, api, node_name);
            var response = Ui.run (dialog);
            var spec = dialog.spec ();
            node = dialog.node;
            dialog.destroy ();
            if (response != Ui.Answer.OK) {
                return;
            }
            form = spec.to_form ();
            label = "Create CT %lld".printf (spec.vmid);
        }
        set_status ("%s on %s...".printf (label, node));
        JsonValue? reply = null;
        Background.run ("create", () => { reply = api.create_guest (node, kind, form); }, (problem) => {
            if (problem != null) {
                set_status ("%s failed - %s".printf (label, problem));
                error_dialog ("%s failed".printf (label), problem);
                return;
            }
            set_status ("%s requested".printf (label));
            task_feed.refresh ();
            burst_poll (20);
            watch_node_task (api, node, label, reply);
        });
    }

    /* Follow a task that belongs to no guest yet (or no longer), report it
     * if it fails, and refresh once it is done either way. */
    public void watch_node_task (ProxmoxApi api, string node, string label, JsonValue? reply,
                                 owned Background.Done? done = null) {
        var upid = task_upid (reply);
        if (upid == null) {
            refresh ();
            if (done != null) {
                done (null);
            }
            return;
        }
        TaskOutcome? outcome = null;
        Background.run ("task", () => { outcome = api.wait_for_task (node, upid, 3600); }, (problem) => {
            if (closing) {
                return;
            }
            refresh ();
            task_feed.refresh ();
            string? failure = problem;
            if (failure == null && outcome != null && !outcome.ok) {
                failure = outcome.message ();
            }
            if (failure != null) {
                set_status ("%s failed - %s".printf (label, failure));
                error_dialog ("%s failed".printf (label), failure);
            } else {
                set_status ("%s done".printf (label));
            }
            if (done != null) {
                done (failure);
            }
        });
    }

    // -- storage, hardware, backups, migration ---------------------------------

    private HashTable<string, StorageWindow> storage_windows = new HashTable<string, StorageWindow> (str_hash, str_equal);

    private HashTable<string, Gtk.Window> management_windows = new HashTable<string, Gtk.Window> (str_hash, str_equal);

    /* One window per node (or per datacenter), brought forward if open. */
    private bool present_existing (string id) {
        var existing = management_windows.lookup (id);
        if (existing != null) {
            existing.present ();
            return true;
        }
        return false;
    }

    private void track_window (string id, Gtk.Window window) {
        management_windows.insert (id, window);
        Ui.on_closed (window, () => management_windows.remove (id));
        window.present ();
    }

    public void open_node_manager (string node_key) {
        var id = "node:" + node_key;
        if (present_existing (id)) {
            return;
        }
        var api = api_for_key (node_key);
        if (api == null) {
            set_status ("that server is no longer connected");
            return;
        }
        track_window (id, new NodeWindow (this, api, node_key));
    }

    public void open_datacenter (string connection_id) {
        var id = "dc:" + connection_id;
        if (present_existing (id)) {
            return;
        }
        var api = api_for_key (connection_id);
        if (api == null) {
            set_status ("that server is no longer connected");
            return;
        }
        track_window (id, new DatacenterWindow (this, api, connection_id));
    }

    /* The datacenter of whatever is selected, or the only connection. */
    private void open_datacenter_selected () {
        string? key = sidebar.selected_node_key ();
        if (key == null) {
            var guest = sidebar.selected_guest ();
            if (guest != null) {
                key = guest.connection;
            }
        }
        if (key == null) {
            foreach (var node in sidebar.nodes.get_values ()) {
                key = node.connection;
                break;
            }
        }
        if (key == null) {
            set_status ("connect to a server first");
            return;
        }
        open_datacenter (key.split ("/", 2)[0]);
    }

    public void open_storage (string node_key) {
        var existing = storage_windows.lookup (node_key);
        if (existing != null) {
            existing.present ();
            return;
        }
        var api = api_for_key (node_key);
        if (api == null) {
            set_status ("that server is no longer connected");
            return;
        }
        var window = new StorageWindow (this, api, node_key.split ("/", 2)[1]);
        storage_windows.insert (node_key, window);
        Ui.on_closed (window, () => storage_windows.remove (node_key));
        window.present ();
    }

    private Guest? guest_and_api (string key, out ProxmoxApi? api) {
        api = null;
        var guest = sidebar.guests.lookup (key);
        if (guest == null) {
            return null;
        }
        api = api_for_key (key);
        if (api == null) {
            set_status ("that server is no longer connected");
            return null;
        }
        return guest;
    }

    /* Options are read fresh: the save carries the config's digest. */
    public void open_options (string key) {
        ProxmoxApi? api;
        var guest = guest_and_api (key, out api);
        if (guest == null) {
            return;
        }
        JsonValue? fresh = null;
        Background.run ("options", () => { fresh = api.guest_config (guest.node, guest.vmid, guest.kind); },
                        (problem) => {
            if (problem != null) {
                set_status ("%s: %s".printf (guest.label, problem));
                return;
            }
            var dialog = new GuestOptionsDialog (this, api, guest, fresh);
            FormData? changes = null;
            string[] deleted = {};
            while (Ui.run (dialog) == Ui.Answer.OK) {
                var trouble = dialog.problem ();
                if (trouble != null) {
                    error_dialog ("Cannot save", trouble);
                    continue;
                }
                changes = dialog.changes (out deleted);
                break;
            }
            dialog.destroy ();
            if (changes == null || (changes.is_empty () && deleted.length == 0)) {
                return;
            }
            var digest = fresh.get_str ("digest");
            var form = changes;
            var gone = deleted;
            Background.run ("options-save", () => {
                api.set_guest_config (guest.node, guest.vmid, form, gone, guest.kind, digest);
            }, (failure) => {
                if (failure != null) {
                    error_dialog ("Could not save %s".printf (guest.label), failure);
                    return;
                }
                set_status ("%s: options saved".printf (guest.label));
                refresh ();
            });
        });
    }

    public void open_firewall (string key) {
        ProxmoxApi? api;
        var guest = guest_and_api (key, out api);
        if (guest == null) {
            return;
        }
        var dialog = new FirewallDialog (this, api, guest);
        Ui.run (dialog);
        dialog.destroy ();
    }

    public void open_hardware (string key) {
        ProxmoxApi? api;
        var guest = guest_and_api (key, out api);
        if (guest == null) {
            return;
        }
        var dialog = new HardwareDialog (this, api, guest);
        Ui.run (dialog);
        dialog.destroy ();
        refresh ();
    }

    public void backup_guest (string key, owned MenuCallback? done = null) {
        ProxmoxApi? api;
        var guest = guest_and_api (key, out api);
        if (guest == null) {
            return;
        }
        var dialog = new BackupDialog (this, api, guest);
        var response = Ui.run (dialog);
        var storage = dialog.storage_id;
        var mode = dialog.mode;
        var compress = dialog.compress;
        var notes = dialog.notes;
        var protect = dialog.protect;
        var prune = dialog.prune;
        dialog.destroy ();
        if (response != Ui.Answer.OK || storage == "") {
            return;
        }
        var label = "Back up %s".printf (guest.label);
        set_status ("%s to %s...".printf (label, storage));
        JsonValue? reply = null;
        Background.run ("vzdump", () => {
            reply = api.backup_guest (guest.node, guest.vmid, storage, mode, compress, notes, protect, prune);
        }, (problem) => {
            if (problem != null) {
                set_status ("%s failed - %s".printf (label, problem));
                error_dialog ("%s failed".printf (label), problem);
                return;
            }
            task_feed.refresh ();
            watch_node_task (api, guest.node, label, reply, (failure) => {
                if (done != null) {
                    done ();
                }
            });
        });
    }

    public void show_backups (string key) {
        ProxmoxApi? api;
        var guest = guest_and_api (key, out api);
        if (guest == null) {
            return;
        }
        var dialog = new GuestBackupsDialog (this, api, guest);
        Ui.run (dialog);
        dialog.destroy ();
    }

    /* Restore 'volid' (seen on 'node'), as 'original' or a new guest. */
    public void restore_backup (ProxmoxApi api, string node, string volid, int64 original,
                                owned MenuCallback? done = null) {
        // Only guests on the same server can be overwritten.
        var same = new HashTable<string, Guest> (str_hash, str_equal);
        sidebar.guests.foreach ((key, guest) => {
            if (api_for_key (key) == api) {
                same.insert (key, guest);
            }
        });
        var dialog = new RestoreDialog (this, api, node, volid, original, same);
        var response = Ui.run (dialog);
        var vmid = dialog.vmid;
        var overwrite = dialog.overwrite;
        var storage = dialog.storage_id;
        var unique = dialog.unique;
        var start = dialog.start;
        var kind = dialog.backup_kind;
        dialog.destroy ();
        if (response != Ui.Answer.OK) {
            return;
        }
        if (overwrite && !Dialogs.confirm (this, "Restore", "Overwrite %lld with the backup?\n\n".printf (vmid)
                                           + "Its current disks and configuration are destroyed.")) {
            return;
        }
        var label = "Restore %lld".printf (vmid);
        set_status ("%s...".printf (label));
        JsonValue? reply = null;
        Background.run ("restore", () => {
            reply = api.restore_backup (node, kind, vmid, volid, storage, overwrite, unique, start);
        }, (problem) => {
            if (problem != null) {
                set_status ("%s failed - %s".printf (label, problem));
                error_dialog ("%s failed".printf (label), problem);
                return;
            }
            task_feed.refresh ();
            burst_poll (20);
            watch_node_task (api, node, label, reply, (failure) => {
                if (done != null) {
                    done ();
                }
            });
        });
    }

    public void migrate (string key) {
        ProxmoxApi? api;
        var guest = guest_and_api (key, out api);
        if (guest == null) {
            return;
        }
        var dialog = new MigrateDialog (this, api, guest);
        var response = Ui.run (dialog);
        var target = dialog.target;
        var live = dialog.live;
        var storage = dialog.target_storage;
        var local_disks = dialog.with_local_disks;
        dialog.destroy ();
        if (response != Ui.Answer.OK || target == "") {
            return;
        }
        var label = "Migrate %s to %s".printf (guest.label, target);
        set_status ("%s...".printf (label));
        JsonValue? reply = null;
        Background.run ("migrate", () => {
            reply = api.migrate_guest (guest.node, guest.vmid, target, guest.kind, live, local_disks, storage);
        }, (problem) => {
            if (problem != null) {
                set_status ("%s failed - %s".printf (label, problem));
                error_dialog ("%s failed".printf (label), problem);
                return;
            }
            task_feed.refresh ();
            burst_poll (30);
            watch_node_task (api, guest.node, label, reply);
        });
    }

    public void convert_to_template (string key) {
        ProxmoxApi? api;
        var guest = guest_and_api (key, out api);
        if (guest == null) {
            return;
        }
        if (guest.running) {
            error_dialog ("Convert to template", "%s is running. Shut it down first.".printf (guest.label));
            return;
        }
        if (!Dialogs.confirm (this, "Convert to Template",
                              "Turn %s into a template?\n\nA template cannot be started or changed back; it ".printf (guest.label)
                              + "is only cloned. Linked clones share its disks.")) {
            return;
        }
        var label = "Convert %s to template".printf (guest.label);
        JsonValue? reply = null;
        Background.run ("template", () => { reply = api.convert_to_template (guest.node, guest.vmid, guest.kind); },
                        (problem) => {
            if (problem != null) {
                error_dialog ("%s failed".printf (label), problem);
                return;
            }
            watch_node_task (api, guest.node, label, reply);
        });
    }

    /* The protection flag is confirmed against the server, not a cache. */
    public void delete_guest (string key) {
        var guest = sidebar.guests.lookup (key);
        if (guest == null) {
            return;
        }
        var blocked = Sidebar.delete_blocked_reason (guest);
        if (blocked != null) {
            set_status ("%s: cannot delete - %s".printf (guest.label, blocked));
            return;
        }
        var api = api_for_key (key);
        if (api == null) {
            return;
        }
        set_status ("%s: checking...".printf (guest.label));
        new Thread<bool> ("delete-check-%lld".printf (guest.vmid), () => {
            try {
                var fresh = api.guest_config (guest.node, guest.vmid, guest.kind);
                Idle.add (() => { confirm_delete (key, fresh, api); return false; });
            } catch (Error e) {
                status_later ("%s: %s".printf (guest.label, e.message));
            }
            return true;
        });
    }

    private void confirm_delete (string key, JsonValue fresh, ProxmoxApi api) {
        var guest = sidebar.guests.lookup (key);
        if (guest == null) {
            return;
        }
        absorb_config (guest, fresh);
        if (guest.@protected == Tristate.YES) {
            set_status ("%s: protected in Proxmox".printf (guest.label));
            error_dialog ("Guest is protected", "%s has Proxmox's protection flag set.\n\n".printf (guest.label)
                          + "Clear it in the guest's options before deleting.");
            sidebar.rebuild ();
            return;
        }
        var kind = guest.template ? "template" : (guest.is_container ? "container" : "VM");
        bool purge;
        if (!confirm_destroy ("Delete %s".printf (kind),
                              "Permanently delete %s and every disk it owns?\n\nThis cannot be undone."
                              .printf (guest.label),
                              guest.vmid.to_string (), out purge)) {
            set_status ("");
            return;
        }
        set_status ("%s: deleting...".printf (guest.label));
        close_console (key);
        new Thread<bool> ("delete-%lld".printf (guest.vmid), () => {
            JsonValue? reply;
            try {
                reply = api.delete_guest (guest.node, guest.vmid, guest.kind, purge);
            } catch (Error e) {
                var text = e.message;
                Idle.add (() => {
                    set_status ("%s: delete failed - %s".printf (guest.label, text));
                    error_dialog ("Delete failed", text);
                    return false;
                });
                return true;
            }
            Idle.add (() => {
                set_status ("%s: delete requested".printf (guest.label));
                task_feed.refresh ();
                burst_poll (20);
                watch_task (guest, "Delete", reply);
                return false;
            });
            return true;
        });
    }

    // -- inventory -------------------------------------------------------

    /* Watch closely for a while, and look now. */
    public void burst_poll (int seconds = -1) {
        if (seconds < 0) {
            seconds = (int) config.get_int ("poll_active_for");
        }
        if (seconds > 0) {
            active_until = int64.max (active_until, get_monotonic_time () + (int64) seconds * 1000000);
            schedule_poll ();
        }
        refresh ();
    }

    /* (while waiting, at rest); rest is never faster than waiting. */
    private void poll_intervals (out uint active, out uint idle) {
        active = (uint) int64.max (1, config.get_int ("poll_active_seconds"));
        idle = (uint) int64.max (active, config.get_int ("poll_idle_seconds"));
    }

    /* Whether something this window asked for is still unanswered. A lock
     * alone does not count: a backup can hold one for an hour. */
    private bool waiting_for_something () {
        if (get_monotonic_time () < active_until) {
            return true;
        }
        if (busy.size () > 0 || pending_actions.size () > 0) {
            return true;
        }
        if (restore_keys.length > 0 || restore_nodes.length > 0) {
            return true;
        }
        foreach (var connection in connections.all ()) {
            if (connection.state == ConnectionState.CONNECTING) {
                return true;
            }
        }
        return false;
    }

    private void schedule_poll () {
        uint active, idle;
        poll_intervals (out active, out idle);
        var interval = waiting_for_something () ? active : idle;
        if (poll_source != 0) {
            if (interval == poll_every) {
                return;
            }
            Source.remove (poll_source);
        }
        poll_every = interval;
        poll_source = Timeout.add_seconds (interval, () => {
            if (closing) {
                poll_source = 0;
                return Source.REMOVE;
            }
            refresh ();
            return Source.CONTINUE;
        });
    }

    private void restart_poll () {
        if (poll_source != 0) {
            Source.remove (poll_source);
            poll_source = 0;
        }
        poll_every = 0;
        schedule_poll ();
    }

    public void refresh (bool initial = false) {
        if (poll_busy || closing) {
            return;
        }
        poll_busy = true;
        var targets = connections.connected ();
        new Thread<bool> ("proxmox-poll", () => {
            string[] failures = {};
            foreach (var connection in targets) {
                try {
                    connection.poll ();
                } catch (ApiError e) {
                    if (e is ApiError.AUTH) {
                        connection.state = ConnectionState.FAILED;
                        connection.error = e.message;
                    }
                    // A momentary failure keeps the last known guests.
                    failures += "%s: %s".printf (connection.label, e.message);
                }
            }
            Idle.add (() => { on_polled (failures, initial); return false; });
            return true;
        });
    }

    private void on_polled (string[] failures, bool initial) {
        poll_busy = false;
        if (closing) {
            return;
        }
        // Before the rebuild, so the tree draws once with the right spinners.
        resolve_busy ();
        sidebar.update (connections.all ());
        update_connection_label ();
        rebuild_disconnect_menu ();
        load_folders ();
        resume_session ();
        sync_console_states ();
        if (failures.length > 0) {
            set_status (string.joinv ("; ", failures.length > 2 ? failures[0:2] : failures));
        } else if (initial && connections.length > 0) {
            int running = 0;
            sidebar.guests.foreach ((key, guest) => {
                if (guest.running) {
                    running++;
                }
            });
            set_status ("%u guests, %d running".printf (sidebar.guests.size (), running));
        }
        update_action_sensitivity ();
        refresh_open_summaries ();
        refresh_open_node_summaries ();
        schedule_poll ();
    }

    /* Only the summaries actually on screen. */
    private void refresh_open_summaries () {
        tabs.foreach ((key, tab) => {
            var guest = sidebar.guests.lookup (key);
            if (guest == null || tab.view != TabView.SUMMARY || tab != panes.current_page ()) {
                return;
            }
            tab.guest_summary.show_guest (guest, api_for_key (key));
        });
    }

    // -- changes the cluster has not caught up with ----------------------

    private void mark_busy (string key, string field, string was, string? target, string label, int timeout,
                            string? name = null) {
        var guest = sidebar.guests.lookup (key);
        if (guest == null) {
            return;
        }
        var current = field == "name" ? guest.name : guest.status;
        if (target != null && current == target) {
            return;
        }
        busy.insert (key, new PendingChange (field, was, target, label,
                                             get_monotonic_time () + (int64) timeout * 1000000, name));
        push_busy ();
    }

    private void clear_busy (string key) {
        if (busy.remove (key)) {
            push_busy ();
        }
    }

    private void push_busy () {
        var rows = new HashTable<string, BusyRow> (str_hash, str_equal);
        busy.foreach ((key, change) => rows.insert (key, new BusyRow (change.label, change.name)));
        sidebar.set_busy (rows);
        // What is waited on decides how hard the inventory is polled.
        schedule_poll ();
    }

    /* Drop every wait the fresh inventory answered -- against the
     * connections, before the tree is rebuilt. */
    private void resolve_busy () {
        if (busy.size () == 0) {
            return;
        }
        var now = get_monotonic_time ();
        string[] done = {};
        var renamed = false;
        busy.foreach ((key, change) => {
            if (change.resolved_by (connections.guest (key), now)) {
                done += key;
                if (change.field == "name") {
                    renamed = true;
                }
            }
        });
        foreach (var key in done) {
            busy.remove (key);
        }
        push_busy ();
        if (renamed) {
            Idle.add (() => { apply_name_formats (); return false; });
        }
    }

    private void clear_pending (string key) {
        pending_actions.remove (key);
        var console = consoles.lookup (key);
        if (console != null) {
            console.clear_pending_state ();
        }
    }

    /* The inventory is the authority on what a guest is doing. */
    private void sync_console_states () {
        foreach (var key in consoles.get_keys ()) {
            var console = consoles.lookup (key);
            var guest = sidebar.guests.lookup (key);
            if (guest == null || console == null) {
                continue;
            }
            var pending = pending_actions.lookup (key);
            if (pending != null) {
                // The row's spinner and this panel are one wait, so they end
                // together.
                if (!busy.contains (key) || guest.status != pending.was || get_monotonic_time () >= pending.deadline) {
                    clear_pending (key);
                } else {
                    continue;
                }
            }
            if (!guest.has_console) {
                // A stopped guest has no SPICE session, ours or anyone's.
                recent_spice.remove (key);
                if (console_offline.lookup (key) != guest.status) {
                    console_offline.insert (key, guest.status);
                    console.show_guest_state (guest.status);
                    set_status ("%s is %s".printf (guest.label, guest.status));
                }
                follow_guest_state (guest);
                continue;
            }
            // Running again after being stopped: the old session will never
            // show the new boot, so rebuild it -- with any choice about
            // somebody else on the console going on the tab, not a modal.
            if (console_offline.contains (key)) {
                console_offline.remove (key);
                set_status ("%s: reconnecting".printf (guest.label));
                Idle.add (() => { reconnect_console (key, true); return false; });
            }
            follow_guest_state (guest);
        }
    }

    /* A guest's power state picks its tab's view, unless the user chose. */
    private void follow_guest_state (Guest guest) {
        var tab = tabs.lookup (guest.key);
        if (tab == null) {
            return;
        }
        var before = tab.view;
        tab.follow_guest_state (guest);
        if (tab.view != before && tab == panes.current_page ()) {
            if (tab.view == TabView.SUMMARY) {
                tab.guest_summary.show_guest (guest, api_for_key (guest.key));
            }
            sync_tab_view (tab);
        }
    }

    private void on_view_changed () {
        // Emitted once while the window is built, applying the stored view.
        if (!ready) {
            return;
        }
        // Folder view needs each guest's notes, which node view never reads.
        if (sidebar.folder_view) {
            set_status ("Folder view: reading guest notes...");
            load_folders ();
        }
        config.set_string ("tree_view", sidebar.view_mode);
        config.save ();
    }

    private void rebuild_disconnect_menu () {
        disconnect_menu.clear ();
        var all = connections.all ();
        foreach (var connection in all) {
            var id = connection.id;
            menu_item (disconnect_menu, connection.label, () => disconnect_connection (id));
        }
        disconnect_item.sensitive = all.length > 0;
    }

    // -- selection and actions -------------------------------------------

    private void on_guest_selected (string key) {
        var guest = key != "" ? sidebar.guests.lookup (key) : null;
        update_action_sensitivity ();
        if (guest == null) {
            set_indicator (qga_icon, Support.UNSUPPORTED, "Guest agent");
            agent_ok = false;
            update_agent_menu ();
            return;
        }
        var tab = tabs.lookup (key);
        if (tab != null && tab.view == TabView.SUMMARY) {
            tab.guest_summary.show_guest (guest, api_for_key (key));
        }
        context_changed ();
    }

    private void on_context_guest (string action_name) {
        var guest = context_guest ();
        if (guest == null) {
            set_status ("select a guest first");
            return;
        }
        if (action_name == "clone") {
            clone_guest (guest.key);
        } else {
            on_guest_action (guest.key, action_name);
        }
    }

    private void on_guest_action (string key, string action_name) {
        switch (action_name) {
        case "console":
            open_console (key);
            break;
        case "refresh":
            refresh ();
            break;
        case "snapshot-take":
            snapshot_action ("take", key);
            break;
        case "snapshot-manage":
            snapshot_action ("manage", key);
            break;
        case "hardware":
            open_hardware (key);
            break;
        case "options":
            open_options (key);
            break;
        case "firewall":
            open_firewall (key);
            break;
        case "backup":
            backup_guest (key);
            break;
        case "backups":
            show_backups (key);
            break;
        case "migrate":
            migrate (key);
            break;
        case "template":
            convert_to_template (key);
            break;
        default:
            run_action (key, action_name);
            break;
        }
    }

    private void on_bulk_action (string action_name) {
        var guests = sidebar.selected_guests ();
        if (action_name == "snapshot-take") {
            bulk_snapshot (guests);
            return;
        }
        if (Actions.by_name (action_name) == null) {
            return;
        }
        Guest[] targets = {};
        foreach (var guest in guests) {
            if (Actions.enabled_for (Actions.resolve (action_name, guest), guest)) {
                targets += guest;
            }
        }
        if (targets.length == 0) {
            return;
        }
        var action = Actions.resolve (action_name, targets[0]);
        string[] names = {};
        for (int i = 0; i < int.min (6, targets.length); i++) {
            names += targets[i].label;
        }
        var listed = string.joinv (", ", names);
        if (targets.length > 6) {
            listed += ", and %d more".printf (targets.length - 6);
        }
        if (!Dialogs.confirm (this, action.label, "%s %d guests?\n%s".printf (action.label, targets.length, listed))) {
            return;
        }
        foreach (var guest in targets) {
            run_action (guest.key, action_name, false);
        }
        set_status ("%s requested for %d guests".printf (action.label, targets.length));
    }

    private void bulk_snapshot (Guest[] guests) {
        Guest[] targets = {};
        foreach (var guest in guests) {
            if (!guest.template) {
                targets += guest;
            }
        }
        if (targets.length == 0) {
            return;
        }
        var name = prompt ("Take Snapshot", "Snapshot name for %d guests:".printf (targets.length),
                           "before-maintenance");
        if (name == null) {
            return;
        }
        foreach (var guest in targets) {
            var api = api_for_key (guest.key);
            if (api == null) {
                continue;
            }
            var target = guest;
            run_snapshot (guest, "Snapshot %s".printf (name),
                          () => api.create_snapshot (target.node, target.vmid, name, "", false, target.kind));
        }
    }

    /* A tab in front owns the context; otherwise the tree selection does. */
    public Guest? context_guest () {
        var tab = current_tab ();
        if (tab != null) {
            return tab.guest_key != null ? sidebar.guests.lookup (tab.guest_key) : null;
        }
        return sidebar.selected_guest ();
    }

    private void context_changed () {
        var guest = context_guest ();
        update_action_sensitivity ();
        refresh_guest_agent_indicator (guest);
        refresh_snapshot_state (guest);
        refresh_console_indicators (current_console ());
        ensure_config_loaded (guest);
    }

    /* Containers too: the config holds the delete-protection flag. */
    private void ensure_config_loaded (Guest? guest, bool force = false) {
        if (guest == null || (guest.config_loaded && !force)) {
            return;
        }
        var api = api_for_key (guest.key);
        if (api == null) {
            return;
        }
        var key = guest.key;
        new Thread<bool> ("config-%lld".printf (guest.vmid), () => {
            try {
                var fresh = api.guest_config (guest.node, guest.vmid, guest.kind);
                Idle.add (() => {
                    var current = sidebar.guests.lookup (key);
                    if (current != null) {
                        absorb_config (current, fresh);
                    }
                    return false;
                });
            } catch (Error e) {
            }
            return true;
        });
    }

    /* Everything read out of a guest config, in one place. The description
     * holds the guest's settings, so they cost no extra round trip. */
    public static void absorb_config (Guest? guest, JsonValue? fresh) {
        if (guest == null || fresh == null || !fresh.is_object || fresh.keys ().length == 0) {
            return;
        }
        guest.config = fresh;
        guest.@protected = fresh.get_int ("protection") != 0 ? Tristate.YES : Tristate.NO;
        if (!guest.is_container) {
            guest.display = fresh.get_str ("vga");
            guest.spice_capable = vga_is_spice (guest.display);
            guest.slip_capable = args_have_slipstream (fresh.get_str ("args"));
        }
        guest.settings = Notes.settings_of (fresh.get_str ("description"));
        guest.settings_loaded = true;
        guest.config_loaded = true;
    }

    private void update_action_sensitivity () {
        var guest = context_guest ();
        Toolbar.apply_power_state (action_items, guest);
        console_tool_item.sensitive = current_tab () != null
                                      || (guest != null && guest.has_console && !guest.template);
        Toolbar.apply_snapshot_state (snapshot_items, guest);
        update_popouts ();
    }

    private void run_action_on_selection (string action_name) {
        var guest = context_guest ();
        if (guest != null) {
            run_action (guest.key, action_name);
        }
    }

    private void run_action (string key, string requested, bool ask = true) {
        var guest = sidebar.guests.lookup (key);
        var action = Actions.resolve (requested, guest);
        if (guest == null || action == null) {
            return;
        }
        var text = ask ? Actions.confirmation_text (action, guest, config) : null;
        if (text != null && !Dialogs.confirm (this, action.label, text)) {
            return;
        }
        var api = api_for_key (key);
        if (api == null) {
            set_status ("that server is no longer connected");
            return;
        }
        set_status ("%s: %s...".printf (action.label, guest.label));
        var name = action.name;
        new Thread<bool> ("power-%lld".printf (guest.vmid), () => {
            JsonValue? reply;
            try {
                reply = api.power (guest.node, guest.vmid, name, guest.kind);
            } catch (Error e) {
                var message = e.message;
                Idle.add (() => { action_failed (action, guest, message); return false; });
                return true;
            }
            Idle.add (() => { action_done (action, guest, reply); return false; });
            return true;
        });
    }

    private void action_done (Actions.Action action, Guest guest, JsonValue? reply) {
        set_status ("%s: %s requested".printf (guest.label, action.label));
        task_feed.refresh ();
        // Accepted is not done: a start the node refuses fails seconds later.
        watch_task (guest, action.label, reply, action);
        var verb = Actions.in_progress (action.name);
        var expected = Actions.expected_status (action.name);
        // A reset ends where it started, so nothing will confirm it.
        var timeout = expected != null ? PENDING_TIMEOUT : REBOOT_ACK;
        // Proxmox takes a few seconds to report the new status, so say what
        // was asked for rather than leave the console looking untouched.
        var console = consoles.lookup (guest.key);
        if (verb != null && console != null && !Actions.is_instant (action.name)) {
            pending_actions.insert (guest.key, new PendingAction (guest.status,
                                                                  get_monotonic_time () + (int64) timeout * 1000000));
            console.show_pending_state ("%s...".printf (verb));
        }
        // Starting goes straight to the console: watching it boot is the
        // point of having pressed the button.
        var tab = tabs.lookup (guest.key);
        if (expected == "running" && tab != null && tab.console != null) {
            tab.show_view (TabView.CONSOLE, true);
            if (tab == panes.current_page ()) {
                sync_tab_view (tab);
            }
        }
        mark_busy (guest.key, "status", guest.status, expected, "%s...".printf (verb ?? action.label), timeout);
        burst_poll ();
    }

    private void action_failed (Actions.Action action, Guest guest, string message) {
        clear_busy (guest.key);
        clear_pending (guest.key);
        set_status ("%s: %s failed - %s".printf (guest.label, action.label, message));
        error_dialog ("%s failed".printf (action.label), message);
    }

    /* Follow a task and report it only if it fails. */
    private void watch_task (Guest guest, string label, JsonValue? reply, Actions.Action? action = null) {
        var upid = task_upid (reply);
        if (upid == null) {
            return;
        }
        var api = api_for_key (guest.key);
        if (api == null) {
            return;
        }
        var node = guest.node;
        new Thread<bool> ("task-%lld".printf (guest.vmid), () => {
            TaskOutcome outcome;
            try {
                outcome = api.wait_for_task (node, upid);
            } catch (Error e) {
                // Losing sight of a task is not the task failing.
                info ("could not follow task %s: %s", upid, e.message);
                return true;
            }
            if (outcome.ok) {
                return true;
            }
            var message = outcome.message ();
            Idle.add (() => {
                if (closing) {
                    return false;
                }
                if (action != null) {
                    action_failed (action, guest, message);
                } else {
                    clear_busy (guest.key);
                    set_status ("%s: %s failed - %s".printf (guest.label, label, message));
                    error_dialog ("%s failed".printf (label), message);
                }
                return false;
            });
            return true;
        });
    }

    // -- agent and snapshots state ---------------------------------------

    private void refresh_guest_agent_indicator (Guest? guest) {
        if (guest == null || guest.is_container || !guest.running) {
            set_indicator (qga_icon, Support.UNSUPPORTED, "Guest agent");
            agent_ok = false;
            update_agent_menu ();
            return;
        }
        var api = api_for_key (guest.key);
        if (api == null) {
            return;
        }
        var key = guest.key;
        new Thread<bool> ("agent-ping-%lld".printf (guest.vmid), () => {
            // No agent is the normal case, not an error.
            var ok = api.agent_ping (guest.node, guest.vmid);
            Idle.add (() => {
                if (closing) {
                    return false;
                }
                var current = context_guest ();
                if (current == null || current.key != key) {
                    return false;
                }
                set_indicator (qga_icon, ok ? Support.ON : Support.OFF, "Guest agent");
                agent_ok = ok;
                update_agent_menu ();
                return false;
            });
            return true;
        });
    }

    /* Learn the newest snapshot so Revert can name it or grey out. */
    private void refresh_snapshot_state (Guest? guest) {
        if (guest == null || guest.template) {
            update_action_sensitivity_snapshots ();
            return;
        }
        var api = api_for_key (guest.key);
        if (api == null) {
            return;
        }
        var key = guest.key;
        new Thread<bool> ("snap-state-%lld".printf (guest.vmid), () => {
            JsonValue[] rows = {};
            try {
                rows = api.snapshots (guest.node, guest.vmid, guest.kind);
            } catch (Error e) {
            }
            Idle.add (() => {
                if (closing) {
                    return false;
                }
                var target = sidebar.guests.lookup (key);
                if (target == null) {
                    return false;
                }
                target.latest_snapshot = rows.length > 0 ? rows[0] : null;
                target.snapshots_loaded = true;
                update_action_sensitivity_snapshots ();
                return false;
            });
            return true;
        });
    }

    private void update_action_sensitivity_snapshots () {
        Toolbar.apply_snapshot_state (snapshot_items, context_guest ());
    }

    private void update_agent_menu () {
        var guest = context_guest ();
        var usable = guest != null && guest.running && !guest.is_container && agent_ok;
        agent_items.foreach ((name, item) => item.sensitive = usable);
        agent_menu_item.sensitive = guest != null && !guest.is_container;
    }

    // -- snapshots -------------------------------------------------------

    private void snapshot_action (string which, string? key = null) {
        var guest = key != null ? sidebar.guests.lookup (key) : context_guest ();
        if (guest == null || guest.template) {
            return;
        }
        var api = api_for_key (guest.key);
        if (api == null) {
            return;
        }
        if (which == "manage") {
            var dialog = new SnapshotManager (this, api, guest);
            Ui.run (dialog);
            dialog.destroy ();
            refresh_snapshot_state (guest);
            return;
        }
        if (which == "take") {
            var dialog = new TakeSnapshotDialog (this, guest);
            var response = Ui.run (dialog);
            var name = dialog.snapshot_name;
            var description = dialog.snapshot_description;
            var ram = dialog.include_ram;
            dialog.destroy ();
            if (response != Ui.Answer.OK || name == "") {
                return;
            }
            run_snapshot (guest, "Snapshot %s".printf (name),
                          () => api.create_snapshot (guest.node, guest.vmid, name, description, ram, guest.kind));
            return;
        }
        // Revert: find the newest first, then confirm it by name.
        set_status ("%s: finding the latest snapshot...".printf (guest.label));
        new Thread<bool> ("snap-latest-%lld".printf (guest.vmid), () => {
            try {
                var rows = api.snapshots (guest.node, guest.vmid, guest.kind);
                Idle.add (() => { confirm_revert (guest, api, rows); return false; });
            } catch (Error e) {
                status_later ("%s: %s".printf (guest.label, e.message));
            }
            return true;
        });
    }

    private void confirm_revert (Guest guest, ProxmoxApi api, JsonValue[] rows) {
        if (rows.length == 0) {
            set_status ("%s has no snapshots".printf (guest.label));
            return;
        }
        var name = rows[0].get_str ("name");
        if (!Dialogs.confirm (this, "Roll Back", "Roll %s back to '%s'?\nChanges made since the snapshot will be lost."
                                                 .printf (guest.label, name))) {
            set_status ("");
            return;
        }
        run_snapshot (guest, "Rollback to %s".printf (name),
                      () => api.rollback_snapshot (guest.node, guest.vmid, name, guest.kind));
    }

    private void run_snapshot (Guest guest, string label, owned ApiCall call) {
        set_status ("%s: %s...".printf (guest.label, label));
        ApiCall work = (owned) call;
        new Thread<bool> ("snap-%lld".printf (guest.vmid), () => {
            JsonValue? reply;
            try {
                reply = work ();
            } catch (Error e) {
                status_later ("%s: %s failed - %s".printf (guest.label, label, e.message));
                return true;
            }
            Idle.add (() => {
                set_status ("%s: %s requested".printf (guest.label, label));
                task_feed.refresh ();
                watch_task (guest, label, reply);
                Timeout.add_seconds (2, () => {
                    refresh ();
                    refresh_snapshot_state (sidebar.guests.lookup (guest.key));
                    return false;
                });
                return false;
            });
            return true;
        });
    }

    // -- guest agent -----------------------------------------------------

    private delegate JsonValue? AgentCall (ProxmoxApi api, Guest guest) throws ApiError;

    private void agent_call (string title, owned AgentCall call, owned Render render) {
        var guest = context_guest ();
        if (guest == null) {
            return;
        }
        var api = api_for_key (guest.key);
        if (api == null) {
            return;
        }
        set_status ("%s: %s...".printf (guest.label, title));
        AgentCall work = (owned) call;
        Render show = (owned) render;
        new Thread<bool> ("agent-%lld".printf (guest.vmid), () => {
            JsonValue? result;
            try {
                result = work (api, guest);
            } catch (Error e) {
                status_later ("%s: %s failed - %s".printf (guest.label, title, e.message));
                return true;
            }
            var body = show (result);
            Idle.add (() => { show_text ("%s - %s".printf (title, guest.name), body); return false; });
            return true;
        });
    }

    private void agent_os_info () {
        agent_call ("OS information", (api, guest) => api.guest_agent_info (guest.node, guest.vmid), (result) => {
            var data = result != null && result.has ("result") ? result.get ("result") : result;
            if (data == null || !data.is_object) {
                return data != null ? data.as_string () : "";
            }
            var keys = data.keys ();
            qsort_strings (keys);
            var lines = new StringBuilder ();
            foreach (var key in keys) {
                var value = data.get (key);
                lines.append ("%-16s %s\n".printf (key, value.is_string || value.is_number ? value.as_string ()
                                                                                         : value.write (true)));
            }
            return lines.str.chomp ();
        });
    }

    private static void qsort_strings (string[] items) {
        for (int i = 1; i < items.length; i++) {
            var current = items[i];
            int j = i - 1;
            while (j >= 0 && strcmp (items[j], current) > 0) {
                items[j + 1] = items[j];
                j--;
            }
            items[j + 1] = current;
        }
    }

    private void agent_network () {
        agent_call ("Network interfaces", (api, guest) => {
            var list = JsonValue.new_array ();
            foreach (var item in api.guest_interfaces (guest.node, guest.vmid)) {
                list.append (item);
            }
            return list;
        }, (result) => {
            var lines = new StringBuilder ();
            foreach (var iface in result.items ()) {
                lines.append ("%s  %s\n".printf (iface.get_str ("name", "?"), iface.get_str ("hardware-address")));
                foreach (var address in iface.get_array ("ip-addresses").items ()) {
                    lines.append ("    %s %s/%s\n".printf (address.get_str ("ip-address-type"),
                                                          address.get_str ("ip-address"),
                                                          address.get_str ("prefix")));
                }
            }
            var text = lines.str.chomp ();
            return text != "" ? text : "(no interfaces reported)";
        });
    }

    private void agent_run_command () {
        var command = prompt ("Run Command", "Command to run via the guest agent:", "/bin/systemctl status sshd");
        if (command == null) {
            return;
        }
        agent_call ("Run command", (api, guest) => api.agent_exec_wait (guest.node, guest.vmid, command), (status) => {
            string[] parts = {};
            var code = status.get ("exitcode");
            if (code != null && !code.is_null) {
                parts += "exit code %s".printf (code.as_string ());
            }
            if (status.get_str ("out-data") != "") {
                parts += "--- stdout ---\n%s".printf (status.get_str ("out-data"));
            }
            if (status.get_str ("err-data") != "") {
                parts += "--- stderr ---\n%s".printf (status.get_str ("err-data"));
            }
            var text = string.joinv ("\n", parts);
            return text != "" ? text : "(no output)";
        });
    }

    /* The local SSH or RDP client, against the agent's address. */
    private void open_remote (string kind) {
        var guest = context_guest ();
        if (guest == null) {
            return;
        }
        var api = api_for_key (guest.key);
        if (api == null) {
            return;
        }
        set_status ("%s: looking up the address...".printf (guest.label));
        new Thread<bool> ("agent-addr-%lld".printf (guest.vmid), () => {
            var address = GuestSummary.first_address (api.guest_interfaces (guest.node, guest.vmid));
            Idle.add (() => { launch_remote (guest, kind, address); return false; });
            return true;
        });
    }

    private void launch_remote (Guest guest, string kind, string address) {
        if (address == "") {
            set_status ("%s: the guest agent reported no IPv4 address".printf (guest.label));
            return;
        }
        string[] command;
#if WINDOWS
        command = kind == "rdp" ? new string[] { "mstsc", "/v:" + address }
                                : new string[] { "cmd", "/c", "start", "", "ssh", address };
#else
        command = kind == "rdp" ? new string[] { "xfreerdp", "/v:" + address }
                                : new string[] { "x-terminal-emulator", "-e", "ssh " + address };
#endif
        try {
            Process.spawn_async (null, command, null, SpawnFlags.SEARCH_PATH, null, null);
        } catch (SpawnError e) {
            set_status ("could not launch %s: %s".printf (command[0], e.message));
            return;
        }
        set_status ("%s: %s to %s".printf (guest.label, kind.up (), address));
    }

    // -- consoles --------------------------------------------------------

#if HAVE_SLIPSTREAM
    private const bool SLIP_AVAILABLE = true;
#else
    private const bool SLIP_AVAILABLE = false;
#endif
#if HAVE_SPICE
    private const bool SPICE_AVAILABLE = true;
#else
    private const bool SPICE_AVAILABLE = false;
#endif
    // Longer than the API's own timeout, so an ordinary slow server has
    // already reported itself before this has anything to say.
    public const int CONSOLE_WATCHDOG = 45;
    // How long a session we just closed may still be counted by QEMU.
    public const int SPICE_LINGER = 15;
    // How long an unfinished rebuild holds off the poll's own rebuilds.
    public const int RECONNECT_GUARD = 8;

    /* What a worker thread decided, for the main thread to build. */
    private class ConsolePlan {
        public string protocol = "vnc";
        public JsonValue? spice_params;
        public string url = "";
        public string[] headers = {};
        public string password = "";
        public string reason = "";
        public string address = "";
        public string fingerprint = "";
        public TermProxy.Session? session;
        public int clients;
        public string[] addresses = {};
    }

    public void open_console_selected () {
        var guest = sidebar.selected_guest ();
        if (guest != null) {
            open_console (guest.key);
        }
    }

    /* The console in the tab in front, if it has one. */
    public ConsoleView? current_console () {
        return console_of (front_page ());
    }

    /* Open, or rebuild, a guest's console. `takeover` means the user was
     * told somebody else is on the SPICE session and said go ahead.
     * `automatic` means nothing was clicked -- a restore, or the poll seeing
     * a guest come back -- and must never raise a dialog. */
    public void open_console (string key, bool replace = false, bool takeover = false, bool automatic = false) {
        var guest = sidebar.guests.lookup (key);
        if (guest == null) {
            return;
        }
        var window = popouts.lookup (key);
        if (window != null && !replace) {
            // Already open in its own window; page_num() cannot see it.
            window.present ();
            return;
        }
        var existing = tabs.lookup (key);
        if (existing != null && !replace) {
            // Bring it forward. A stopped guest's summary is the useful half,
            // so that is what comes forward for one.
            panes.focus_page (existing);
            var wanted = guest.has_console && !guest.template ? TabView.CONSOLE : TabView.SUMMARY;
            existing.show_view (wanted, true);
            sync_tab_view (existing);
            if (existing.console != null || consoles.contains (key)) {
                return;
            }
        }
        if (guest.template) {
            set_status ("Templates have no console");
            // Templates still get a tab: their summary is worth reading.
            guest_tab (guest, true);
            return;
        }
        if (!guest.has_console) {
            // Held open anyway; it becomes a console as soon as the guest
            // starts.
            var stopped = new PlaceholderConsole (guest.key, guest.name, guest.status);
            install_console (guest, stopped);
            console_offline.insert (key, guest.status);
            set_status ("%s is %s".printf (guest.label, guest.status));
            return;
        }

        // The tab opens at once and reports its own progress: the config and
        // a ticket are two round trips, which can take several seconds.
        var waiting = new PlaceholderConsole (guest.key, guest.name, "connecting");
        install_console (guest, waiting);
        set_status ("%s: connecting...".printf (guest.label));
        info ("opening a console for %s (replace=%s automatic=%s takeover=%s)", guest.label, replace.to_string (),
              automatic.to_string (), takeover.to_string ());
        Timeout.add_seconds (CONSOLE_WATCHDOG, () => {
            console_still_waiting (key, waiting);
            return false;
        });

        var api = api_for_key (key);
        if (api == null) {
            console_failed (guest, "that server is no longer connected");
            return;
        }
        // Read here, on the main thread, and handed to the worker.
        var choices = new PlanChoices ();
        choices.forced_vnc = force_vnc.contains (key);
        choices.forced_spice = force_spice.contains (key);
        choices.forced_serial = force_serial.contains (key);
        choices.forced_slip = force_slip.contains (key);
        choices.slip_failure = slip_failed.lookup (key) ?? "";
        choices.slip_port = config.get_int ("slip_port");
        choices.protocol_setting = guest.settings.lookup ("protocol") ?? "default";
        choices.prefer_vnc = config.get_bool ("prefer_vnc");
        choices.check_occupancy = !takeover && (config.get ("spice_session_check") == null
                                                || config.get_bool ("spice_session_check"));
        choices.ours = holds_spice_session (key) || recently_dropped (key);
        new Thread<bool> ("console-%lld".printf (guest.vmid), () => {
            var started = get_monotonic_time ();
            ConsolePlan plan;
            try {
                plan = plan_console (api, guest, choices);
            } catch (Error e) {
                var message = e.message;
                warning ("%s: planning the console failed: %s", guest.label, message);
                Idle.add (() => { console_failed (guest, message); return false; });
                return true;
            }
            info ("%s: plan is %s after %.2fs", guest.label, plan.protocol,
                  (get_monotonic_time () - started) / 1000000.0);
            Idle.add (() => { build_console (guest, plan, automatic); return false; });
            return true;
        });
    }

    /* Everything the plan needs from the main thread, read before it starts. */
    private class PlanChoices {
        public bool forced_vnc;
        public bool forced_spice;
        public bool forced_serial;
        public bool forced_slip;
        public string slip_failure = "";
        public int64 slip_port;
        public string protocol_setting = "default";
        public bool prefer_vnc;
        public bool check_occupancy;
        public bool ours;
    }

    /* A console that never became one. Every request on the way carries a
     * timeout and every failure reports into the tab, so reaching this means
     * something got lost; say so instead of spinning. */
    private void console_still_waiting (string key, PlaceholderConsole placeholder) {
        if (closing || consoles.lookup (key) != placeholder || placeholder.last_status != "connecting") {
            return;
        }
        warning ("%s: still waiting for a console after %ds", key, CONSOLE_WATCHDOG);
        placeholder.show_error_state (("Proxmox did not answer within %d seconds, and nothing reported why.\n\n"
                                       + "The log has the detail: %s (Help > Open Log Folder).").printf (
            CONSOLE_WATCHDOG, Logs.current_log_file () ?? Logs.log_dir ()));
        set_status ("%s: the console never opened -- see the log".printf (key));
    }

    /* Whether this client already holds a live SPICE session on a guest:
     * QEMU counts our own connection like anyone else's. */
    private bool holds_spice_session (string key) {
        var console = consoles.lookup (key);
        return console != null && console.protocol == "spice" && console.connected;
    }

    private bool recently_dropped (string key) {
        var dropped = recent_spice.lookup (key);
        return dropped != null && get_monotonic_time () - dropped < (int64) SPICE_LINGER * 1000000;
    }

    /* Whether SPICE is worth offering for a guest at all. The settings that
     * say "VNC" are not here: Reopen with SPICE exists to overrule them. */
    private bool can_use_spice (Guest? guest) {
        return SPICE_AVAILABLE && guest != null && !guest.is_container && guest.spice_capable != Tristate.NO;
    }

    /* Whether the node shares this VM over Slipstream. */
    private static bool can_use_slip (Guest? guest) {
        return SLIP_AVAILABLE && guest != null && !guest.is_container && guest.slip_capable;
    }

    /* How many *other* clients hold a guest's SPICE session; -1 for "could
     * not tell", which must never be read as nobody. Worker thread. */
    private static int spice_occupancy (ProxmoxApi api, Guest guest, bool ours, out string[] addresses) {
        addresses = {};
        if (guest.is_container || !api.monitor_available) {
            return -1;
        }
        int count;
        try {
            count = api.spice_clients (guest.node, guest.vmid, out addresses);
        } catch (Error e) {
            info ("%s: could not check for other SPICE clients (%s)", guest.label, e.message);
            return -1;
        }
        return int.max (0, count - (ours ? 1 : 0));
    }

    /* A container's pair is a serial terminal and VNC. The terminal is the
     * better default -- selectable text, the whole tab, a fraction of the
     * traffic -- with VNC one menu entry away. Null means fall through. */
    private static ConsolePlan? plan_container_console (ProxmoxApi api, Guest guest, PlanChoices choices,
                                                        out string reason) {
        reason = "";
        if (choices.forced_vnc) {
            reason = "VNC chosen for this console";
            return null;
        }
        if (!choices.forced_serial) {
            if (choices.protocol_setting == "vnc") {
                reason = "VNC only in this container's settings";
                return null;
            }
            if (choices.protocol_setting != "serial" && choices.prefer_vnc) {
                reason = "VNC forced in preferences";
                return null;
            }
        }
        try {
            var plan = new ConsolePlan ();
            plan.protocol = "serial";
            plan.session = TermProxy.open_session (api, guest.node, guest.vmid, guest.kind);
            return plan;
        } catch (Error e) {
            // A console you can use beats a correct error message.
            reason = "termproxy refused: %s".printf (e.message);
            info ("%s: %s", guest.label, reason);
            return null;
        }
    }

    /* SPICE, VNC or serial, and what that needs. Worker thread. Four things
     * have a say, in order: this tab's explicit choice, the guest's own
     * protocol setting, the global preference, and what the display can do. */
    private static ConsolePlan plan_console (ProxmoxApi api, Guest guest, PlanChoices choices) throws Error {
        // The config says whether a SPICE display exists at all.
        if (!guest.config_loaded || guest.config == null) {
            try {
                absorb_config (guest, api.guest_config (guest.node, guest.vmid, guest.kind));
            } catch (Error e) {
                warning ("could not read the config for %s: %s", guest.label, e.message);
            }
        }
        var settings_vnc = choices.protocol_setting == "vnc" && !choices.forced_spice;
        var reason = "";
        if (guest.is_container) {
            var serial = plan_container_console (api, guest, choices, out reason);
            if (serial != null) {
                guest.console_note = "";
                return serial;
            }
        }
        var prefer_vnc = choices.prefer_vnc && !choices.forced_spice;
        // The VM was switched on for it by hand, on its node: that is a
        // choice too, and comes before the defaults for a display.
        if (can_use_slip (guest) && !choices.forced_vnc && !choices.forced_spice) {
            if (choices.forced_slip || (choices.protocol_setting != "vnc" && choices.protocol_setting != "spice"
                                        && !choices.prefer_vnc && choices.slip_failure == "")) {
                var plan = new ConsolePlan ();
                plan.protocol = "slipstream";
                plan.address = slip_address (api.node_address (guest.node), choices.slip_port, guest.vmid);
                plan.fingerprint = api.node_fingerprint (guest.node);
                guest.console_note = "";
                return plan;
            }
            if (choices.slip_failure != "") {
                reason = "Slipstream did not work: %s".printf (choices.slip_failure);
            }
        }
        var spice_possible = SPICE_AVAILABLE && !guest.is_container && !choices.forced_vnc && !settings_vnc
                             && !prefer_vnc;
        if (choices.forced_vnc && !guest.is_container) {
            reason = "VNC chosen for this console";
        }
        if (spice_possible) {
            // Only a definite no skips SPICE; an unknown display is worth a go.
            if (guest.spice_capable != Tristate.NO) {
                // Asked immediately before the ticket, so the window in which
                // somebody else could connect is as small as it can be.
                if (choices.check_occupancy) {
                    string[] addresses;
                    var others = spice_occupancy (api, guest, choices.ours, out addresses);
                    if (others > 0) {
                        var occupied = new ConsolePlan ();
                        occupied.protocol = "occupied";
                        occupied.clients = others;
                        occupied.addresses = addresses;
                        return occupied;
                    }
                }
                try {
                    var plan = new ConsolePlan ();
                    plan.protocol = "spice";
                    plan.spice_params = api.spice_config (guest.node, guest.vmid, guest.kind);
                    guest.console_note = "";
                    return plan;
                } catch (Error e) {
                    guest.spice_capable = Tristate.NO;
                    reason = "spiceproxy refused: %s".printf (e.message);
                    info ("%s: %s", guest.label, reason);
                }
            } else {
                reason = "display %s has no SPICE".printf (guest.display != "" ? guest.display : "std");
            }
        } else if (!guest.is_container && !choices.forced_vnc) {
            if (settings_vnc) {
                reason = "VNC only in this VM's settings";
            } else if (prefer_vnc) {
                reason = "VNC forced in preferences";
            } else if (!SPICE_AVAILABLE) {
                reason = "this build has no SPICE support";
                guest.spice_capable = Tristate.NO;
            }
        }
        guest.console_note = reason;
        var ticket = api.vnc_ticket (guest.node, guest.vmid, guest.kind);
        var plan = new ConsolePlan ();
        plan.protocol = "vnc";
        plan.url = api.vnc_websocket_url (guest.node, guest.vmid, ticket.get_str ("port"), ticket.get_str ("ticket"),
                                          guest.kind);
        plan.headers = api.basic_ws_headers ();
        plan.password = ticket.get_str ("ticket");
        plan.reason = reason;
        return plan;
    }

    // -- per-guest console preferences, kept on this machine -------------

    private JsonValue? stored_pref (string key, string name) {
        var entry = config.get_object ("guest_prefs").get (key);
        if (entry == null || !entry.is_object) {
            return null;
        }
        var value = entry.get (name);
        return value == null || value.is_null ? null : value;
    }

    private bool pref_bool (string key, string name, string global_name) {
        var value = stored_pref (key, name);
        if (value != null) {
            return value.truthy ();
        }
        var global = config.get (global_name);
        return global != null ? global.truthy () : Config.defaults ().get_bool (global_name);
    }

    private int pref_int (string key, string name, int fallback) {
        var value = stored_pref (key, name);
        return value != null ? (int) value.as_int (fallback) : fallback;
    }

    private string pref_string (string key, string name) {
        var value = stored_pref (key, name);
        if (value != null) {
            return value.as_string ("");
        }
        return Config.local_value_defaults ().get_str (name);
    }

    private string[] pref_effects (string key) {
        var value = stored_pref (key, "disable_effects");
        return value != null && value.is_array ? value.string_items () : new string[] {};
    }

    private int pref_font_size (string key) {
        var global = config.get ("font_size");
        var fallback = global != null ? (int) global.as_int (SerialConsole.DEFAULT_FONT_SIZE)
                                      : SerialConsole.DEFAULT_FONT_SIZE;
        return pref_int (key, "font_size", fallback);
    }

    /* Remember a setting against the guest (or node) it was made on. */
    private void save_guest_pref (string name, JsonValue value, string? for_key = null) {
        var key = for_key;
        if (key == null) {
            var console = current_console ();
            key = console != null && console.guest_key != "" ? console.guest_key : null;
        }
        if (key != null) {
            store_guest_pref (key, name, value);
        }
    }

    /* A local per-guest switch as stored, or null if never set here. */
    private string? guest_local_switch (string key, string name) {
        var value = stored_pref (key, name);
        return value != null ? value.as_string ("").strip ().down () : null;
    }

    /* Whether one of the status bar switches is on for a guest now: the
     * button's session override, then wherever the switch is kept (the
     * guest's notes, or this machine for hardware in front of you), then its
     * own default -- the microphone defaults off. */
    public bool guest_switch (Guest? guest, string name) {
        var local_defaults = Config.local_switch_defaults ();
        var local = local_defaults.has (name);
        var default_text = local ? local_defaults.get_str (name) : Notes.setting_default (name);
        var fallback = default_text != "disabled";
        if (guest == null) {
            return fallback;
        }
        var held = session_switches.lookup (guest.key + "|" + name);
        if (held != null) {
            return held;
        }
        string? stored = null;
        if (local) {
            stored = guest_local_switch (guest.key, name);
        }
        if (stored == null) {
            // A value left in the notes from before it moved is still a choice.
            stored = guest.settings.lookup (name);
        }
        return stored == null ? fallback : stored != "disabled";
    }

    // -- building -----------------------------------------------------------

    private void build_console (Guest guest, ConsolePlan plan, bool automatic) {
        if (closing) {
            return;
        }
        // Whatever this turns into, the rebuild in flight is over.
        reconnecting.remove (guest.key);
        if (plan.protocol == "occupied") {
            console_occupied (guest, plan, automatic);
            return;
        }
        info ("%s: building a %s console", guest.label, plan.protocol);
        var key = guest.key;
        var api = api_for_key (key);
        var transport = api != null ? api.transport () : null;
        var view_only = view_only_keys.contains (key);
        var console_scale = pref_int (key, "console_scale", (int) config.get_int ("console_scale"));
        var scaling = pref_bool (key, "scale_to_fit", "scale_to_fit");
        ConsoleView console;
        if (plan.protocol == "spice") {
#if HAVE_SPICE
            var options = new SpiceConsoleOptions ();
            options.enable_audio = config.get ("enable_audio") == null || config.get_bool ("enable_audio");
            options.auto_resize = pref_bool (key, "auto_resize", "auto_resize");
            options.scale_to_fit = scaling;
            options.console_scale = console_scale;
            options.share_clipboard = guest_switch (guest, "clipboard");
            options.play_audio = guest_switch (guest, "audio");
            options.capture_audio = guest_switch (guest, "microphone");
            options.share_smartcard = guest_switch (guest, "smartcard");
            // Both halves have to agree: the guest allows sharing, and this
            // machine has said which folder.
            options.shared_folder = guest_switch (guest, "folder_sharing") ? pref_string (key, "shared_folder") : "";
            var read_only = stored_pref (key, "shared_folder_ro");
            options.shared_folder_ro = read_only == null || read_only.truthy ();
            options.allow_file_transfer = guest_switch (guest, "file_transfer");
            options.view_only = view_only;
            options.disable_effects = pref_effects (key);
            // How many heads the adapter can be asked for, and the one
            // allocation QXL holds them all in.
            options.head_limit = vga_head_limit (guest.display);
            options.video_memory = vga_memory_mib (guest.display);
            var spice = new SpiceConsole (key, plan.spice_params, guest.name, options);
            var codec = pref_int (key, "codec_index", 0);
            var compression = pref_int (key, "compression_index", 0);
            if (codec != 0 || compression != 0) {
                // Only meaningful once the display channel exists; the
                // console also re-applies them when it attaches.
                spice.set_codec_index (codec);
                spice.set_compression_index (compression);
            }
            console = spice;
#else
            console_failed (guest, "this build has no SPICE support");
            return;
#endif
        } else if (plan.protocol == "slipstream") {
#if HAVE_SLIPSTREAM
            var options = new SlipConsoleOptions ();
            options.api = api;
            options.address = plan.address;
            options.fingerprint = plan.fingerprint;
            options.scale_to_fit = scaling;
            options.console_scale = console_scale;
            options.auto_resize = pref_bool (key, "auto_resize", "auto_resize");
            options.share_clipboard = guest_switch (guest, "clipboard");
            options.play_audio = (config.get ("enable_audio") == null || config.get_bool ("enable_audio"))
                                 && guest_switch (guest, "audio");
            options.share_microphone = options.play_audio && guest_switch (guest, "microphone");
            options.allow_file_transfer = guest_switch (guest, "file_transfer");
            options.view_only = view_only;
            options.bandwidth = BandwidthLimit.index_of (pref_int (key, "bandwidth_mbps", 0));
            var slip = new SlipConsole (key, guest.name, options);
            slip.never_opened.connect ((reason) => slip_never_opened (key, slip, reason));
            console = slip;
#else
            console_failed (guest, "this build has no Slipstream support");
            return;
#endif
        } else if (plan.protocol == "serial") {
            var serial = new SerialConsole (key, plan.session, transport, guest.name, pref_font_size (key),
                                            Vt.DEFAULT_SCROLLBACK, view_only);
            serial.font_size_changed.connect ((size) => save_guest_pref ("font_size", JsonValue.from_int (size),
                                                                         key));
            console = serial;
        } else {
            console = new VncConsole (key, plan.url, plan.headers, plan.password, transport, guest.name, scaling,
                                      console_scale, view_only);
        }
        wire_console (console, guest);
        install_console (guest, console);

        if (plan.protocol == "vnc" && !guest.is_container) {
            set_status ("%s: VNC - %s".printf (guest.label, plan.reason != "" ? plan.reason
                                                                               : "no SPICE display configured"));
        } else if (plan.protocol == "vnc" && plan.reason != "") {
            set_status ("%s: VNC - %s".printf (guest.label, plan.reason));
        } else if (plan.protocol == "spice" && (config.get ("enable_audio") == null || config.get_bool ("enable_audio"))
                   && guest.config != null && !audio_is_spice (guest.config.get_str ("audio0"))) {
            // Nothing client-side can make sound for a VM with no audio
            // device, and that is the Proxmox default.
            set_status ("%s: no SPICE audio device (add audio0: device=ich9-intel-hda,driver=spice in Proxmox)"
                        .printf (guest.label));
        }
    }

    /* Its port may be closed on the way, or the service not running. Another
     * protocol is better than an error, unless this one was asked for. */
    private void slip_never_opened (string key, ConsoleView console, string reason) {
        var guest = sidebar.guests.lookup (key);
        if (guest == null || consoles.lookup (key) != console || guest.status != "running" || force_slip.contains (key)) {
            return;
        }
        info ("%s: Slipstream did not open: %s", guest.label, reason);
        slip_failed.insert (key, reason);
        open_console (key, true);
    }

    /* Every signal a console raises, pointed at its guest. */
    private void wire_console (ConsoleView console, Guest guest) {
        var key = guest.key;
        var label = guest.label;
        console.status_changed.connect ((text) => {
            set_status ("%s: %s".printf (label, text));
            // Connecting finishes after the tab exists.
            if (console == current_console ()) {
                sync_view_menu ();
            }
        });
        console.disconnected.connect ((reason) => on_console_disconnected (key, reason));
        console.reconnect_requested.connect (() => reconnect_console (key));
        console.agent_changed.connect (() => {
            if (console == current_console ()) {
                update_clipboard_indicator (console);
                // File drag and drop rides on the same agent.
                update_file_transfer_indicator (console);
            }
        });
        console.monitors_changed.connect (() => {
            if (console == current_console ()) {
                sync_all_monitors_item (console);
            }
        });
        console.capabilities_changed.connect (() => {
            if (console == current_console ()) {
                refresh_console_indicators (console);
            }
        });
        console.usb_changed.connect (() => on_console_usb (key));
        console.usb_plugged.connect ((device_key, device_label) => on_console_usb_plugged (key, device_key,
                                                                                            device_label));
    }

    // -- somebody else is already on it --------------------------------------

    /* The addresses are what QEMU sees, usually the node's own spiceproxy,
     * so they are shown only when not obviously local. */
    public static string occupancy_text (int count, string[] addresses) {
        var subject = count == 1 ? "Another client is" : "%d other clients are".printf (count);
        var text = "%s already connected to this VM's SPICE console.".printf (subject);
        var hosts = new GenericArray<string> ();
        foreach (var address in addresses) {
            if (address == "") {
                continue;
            }
            var colon = address.last_index_of (":");
            var host = (colon > 0 ? address.substring (0, colon) : address).replace ("[", "").replace ("]", "");
            if (host == "127.0.0.1" || host == "::1" || host == "localhost" || host == "") {
                continue;
            }
            var seen = false;
            foreach (var known in hosts.data) {
                seen = seen || known == host;
            }
            if (!seen) {
                hosts.add (host);
            }
        }
        hosts.sort (strcmp);
        if (hosts.length > 0) {
            string[] shown = {};
            for (int i = 0; i < int.min (3, hosts.length); i++) {
                shown += hosts[i];
            }
            text += "  Arriving from %s.".printf (string.joinv (", ", shown));
        }
        return text;
    }

    /* QEMU serves one SPICE client at a time, so connecting anyway throws
     * the other person off. That has to be a decision, never a side effect. */
    private void console_occupied (Guest guest, ConsolePlan plan, bool automatic) {
        var key = guest.key;
        var summary = occupancy_text (plan.clients, plan.addresses);
        set_status ("%s: %s".printf (guest.label, summary));
        if (!automatic) {
            var choice = ask_takeover (guest, summary);
            if (choice == 1) {
                take_over (key);
                return;
            }
            if (choice == 2) {
                use_vnc (key);
                return;
            }
        }
        // Automatic, or cancelled: the tab still says "Connecting...", which
        // would be a lie, so the choice goes on it.
        var placeholder = consoles.lookup (key) as PlaceholderConsole;
        if (placeholder != null) {
            placeholder.show_choice_state ("Console already in use",
                summary + "\n\nQEMU serves one SPICE client at a time, so taking over will disconnect them. VNC can "
                + "be shared.",
                { new PanelAction ("Take Over", () => take_over (key)),
                  new PanelAction ("Open with VNC", () => use_vnc (key)) });
        }
    }

    private void take_over (string key) {
        var guest = sidebar.guests.lookup (key);
        set_status ("%s: taking over the console...".printf (guest != null ? guest.label : key));
        open_console (key, true, true);
    }

    /* VNC is genuinely multi-client: the answer that leaves them be. */
    private void use_vnc (string key) {
        force_vnc.add (key);
        force_spice.remove (key);
        force_slip.remove (key);
        var guest = sidebar.guests.lookup (key);
        set_status ("%s: opening on VNC...".printf (guest != null ? guest.label : key));
        open_console (key, true);
    }

    /* 1 take over, 2 VNC, 0 cancelled. */
    private int ask_takeover (Guest guest, string summary) {
        var dialog = new Ui.MessageDialog (
            this, "%s: console already in use".printf (guest.label),
            "%s\n\nQEMU serves one SPICE client at a time, so taking over will disconnect them. VNC can be shared, at "
            .printf (summary) + "the cost of the clipboard, audio and guest resize.");
        dialog.add_button ("Cancel", Ui.Answer.CANCEL);
        dialog.add_button ("Open with VNC", 2).add_css_class ("suggested-action");
        dialog.add_button ("Take Over", 1).add_css_class ("destructive-action");
        dialog.set_default_response (Ui.Answer.CANCEL);
        Theme.decorate (dialog);
        var response = Ui.run (dialog);
        dialog.destroy ();
        return response == 1 || response == 2 ? response : 0;
    }

    // -- installing, failing, losing -----------------------------------------

    /* Put a console into the guest's tab (or its pop-out), replacing any
     * existing one. The tab itself never moves, so a reconnect looks like
     * the picture coming back. */
    private void install_console (Guest guest, ConsoleView console) {
        var old = consoles.lookup (guest.key);
        if (console.is_placeholder) {
            console.reconnect_requested.connect (() => reconnect_console (guest.key));
        }
        var window = popouts.lookup (guest.key);
        if (window != null) {
            window.replace_console (console);
            consoles.insert (guest.key, console);
            if (old != null && old != console) {
                shutdown_console (old);
            }
            sync_view_menu ();
            return;
        }
        var tab = guest_tab (guest);
        var replaced = tab.set_console (console);
        consoles.insert (guest.key, console);
        var notebook = panes.notebook_of (tab);
        if (notebook != null) {
            var label = notebook.get_tab_label (tab) as ConsoleTabLabel;
            if (label != null) {
                label.set_protocol (console.is_placeholder ? null : console.protocol);
            }
            notebook.page = notebook.page_num (tab);
        }
        // A console arriving for a running guest is what the tab is for.
        tab.follow_guest_state (guest);
        foreach (var stale in new ConsoleView?[] { old, replaced }) {
            if (stale != null && stale != console) {
                shutdown_console (stale);
            }
        }
        sync_view_menu ();
        if (console == current_console ()) {
            refresh_console_indicators (console);
        }
    }

    private void shutdown_console (ConsoleView console) {
        if (usb_dialog != null && usb_dialog.console == console) {
            // Its device list belongs to a session about to end.
            usb_dialog.destroy ();
        }
        if (console.guest_key != "" && console.protocol == "spice" && console.connected) {
            // The session QEMU is about to notice losing was ours.
            recent_spice.insert (console.guest_key, get_monotonic_time ());
        }
        console.shutdown ();
    }

    private void console_failed (Guest guest, string message) {
        reconnecting.remove (guest.key);
        set_status ("%s: console failed - %s".printf (guest.label, message));
        var placeholder = consoles.lookup (guest.key) as PlaceholderConsole;
        if (placeholder != null) {
            // Keeps the tab, explains itself, and offers Reconnect.
            placeholder.show_error_state (message);
        } else {
            error_dialog ("Console failed: %s".printf (guest.label), message);
        }
    }

    /* A console's connection ended by itself. The guest's own state usually
     * explains it, so poll hard and let the panel follow. */
    private void on_console_disconnected (string key, string reason) {
        var guest = sidebar.guests.lookup (key);
        set_status ("%s: %s".printf (guest != null ? guest.label : key, reason));
        burst_poll ();
        if (guest != null && consoles.contains (key)) {
            Timeout.add_seconds (2, () => { explain_disconnect (key); return false; });
        }
    }

    private void explain_disconnect (string key) {
        var console = consoles.lookup (key);
        var guest = sidebar.guests.lookup (key);
        if (console == null || guest == null || console.connected || console.is_placeholder) {
            return;
        }
        if (guest.status == "running") {
            // Being displaced by another client looks exactly like a network
            // blip from here, and only QEMU knows the difference.
            if (console.protocol == "spice") {
                check_displaced (key);
            }
            return;
        }
        console.show_guest_state (guest.status);
    }

    /* Off-thread, and only to improve the wording. */
    private void check_displaced (string key) {
        var guest = sidebar.guests.lookup (key);
        var api = api_for_key (key);
        if (guest == null || api == null) {
            return;
        }
        // Our own session is gone; anything QEMU still counts is somebody else.
        recent_spice.remove (key);
        new Thread<bool> ("displaced-%lld".printf (guest.vmid), () => {
            string[] addresses;
            var others = spice_occupancy (api, guest, false, out addresses);
            if (others > 0) {
                Idle.add (() => { say_displaced (key, others, addresses); return false; });
            }
            return true;
        });
    }

    private void say_displaced (string key, int count, string[] addresses) {
        var console = consoles.lookup (key);
        var guest = sidebar.guests.lookup (key);
        if (console == null || guest == null || console.connected) {
            return;
        }
        // The panel already says what taking it back would do, so Reconnect
        // is off: asking twice would only teach people to click through.
        var placeholder = new PlaceholderConsole (key, guest.name, "choice");
        install_console (guest, placeholder);
        placeholder.show_choice_state ("Someone else took over this console",
            occupancy_text (count, addresses) + "\n\nTaking it back will disconnect them in turn. VNC can be shared.",
            { new PanelAction ("Take It Back", () => open_console (key, true, true)),
              new PanelAction ("Open with VNC", () => use_vnc (key)) });
        set_status ("%s: another client took over the console".printf (guest.label));
    }

    /* Rebuild a guest's console in place; the tab is left alone. Only the
     * poll's own rebuilds are held off while one is in flight: what
     * somebody asks for by hand always happens. */
    public void reconnect_console (string key, bool automatic = false) {
        if (!sidebar.guests.contains (key)) {
            return;
        }
        console_offline.remove (key);
        var now = get_monotonic_time ();
        var until = reconnecting.lookup (key);
        if (automatic && until != null && until > now) {
            debug ("%s: a console rebuild is already in flight", key);
            return;
        }
        reconnecting.insert (key, now + (int64) RECONNECT_GUARD * 1000000);
        open_console (key, true, false, automatic);
    }

    /* Reopen the console in front on the other protocol. */
    private void switch_console_protocol () {
        var console = current_console ();
        if (console == null || console.guest_key == "") {
            return;
        }
        var guest = sidebar.guests.lookup (console.guest_key);
        if (guest != null && guest.is_container) {
            use_protocol (console.guest_key, console.protocol == "serial" ? "vnc" : "serial");
        } else {
            use_protocol (console.guest_key, next_protocol (console, guest).down ());
        }
    }

    /* Reopen a guest's console on "slipstream", "spice", "vnc" or "serial".
     * The choice lives on the tab and is forgotten when it closes; anything
     * longer-lived is what the guest's Protocol setting is for. It overrules
     * the VM's own setting and the preference. */
    private void use_protocol (string key, string protocol) {
        force_vnc.remove (key);
        force_spice.remove (key);
        force_slip.remove (key);
        force_serial.remove (key);
        switch (protocol) {
        case "slipstream":
            force_slip.add (key);
            slip_failed.remove (key);
            set_status ("Reopening on Slipstream...");
            break;
        case "spice":
            force_spice.add (key);
            set_status ("Reopening on SPICE...");
            break;
        case "serial":
            force_serial.add (key);
            set_status ("Reopening on the serial console...");
            break;
        default:
            force_vnc.add (key);
            set_status ("Reopening on VNC...");
            break;
        }
        reconnect_console (key);
    }

    /* The status bar's protocol: every one this guest could have, with the
     * one in use marked. */
    private void open_protocol_menu (double x, double y) {
        var console = current_console ();
        var guest = console != null && console.guest_key != "" ? sidebar.guests.lookup (console.guest_key) : null;
        if (console == null || guest == null || console.is_placeholder) {
            return;
        }
        var menu = new Ui.Menu ();
        var group = new GenericArray<Ui.RadioMenuItem> ();
        if (guest.is_container) {
            add_protocol (menu, group, console, "serial", "Serial", true, "");
        } else {
            add_protocol (menu, group, console, "slipstream", "Slipstream", can_use_slip (guest),
                          SLIP_AVAILABLE ? "The node does not share this VM. Switch it on there with: slip-proxmox on %d"
                                           .printf ((int) guest.vmid) : "This build has no Slipstream support");
            add_protocol (menu, group, console, "spice", "SPICE", can_use_spice (guest),
                          guest.console_note != "" ? guest.console_note : "SPICE is not available here");
        }
        add_protocol (menu, group, console, "vnc", "VNC", true, "");
        // Its tooltip would cover the menu.
        protocol_menu_open = true;
        refresh_protocol_tooltip ();
        menu.unmap.connect (() => {
            protocol_menu_open = false;
            refresh_protocol_tooltip ();
        });
        menu.popup_at (protocol_label, x, y);
    }

    private void add_protocol (Ui.Menu menu, GenericArray<Ui.RadioMenuItem> group, ConsoleView console,
                               string protocol, string label, bool usable, string why_not) {
        var item = new Ui.RadioMenuItem (group, label);
        item.active = console.protocol == protocol;
        // The one in use stays selectable, whatever is known by now.
        item.sensitive = usable || item.active;
        item.tooltip_text = item.sensitive ? "" : why_not;
        var key = console.guest_key;
        item.toggled.connect (() => {
            if (item.active) {
                use_protocol (key, protocol);
            }
        });
        menu.append (item);
    }

    /* What the reopen entry offers: the protocols this guest has, in turn. */
    private string next_protocol (ConsoleView console, Guest? guest) {
        switch (console.protocol) {
        case "slipstream":
            return can_use_spice (guest) ? "SPICE" : "VNC";
        case "spice":
            return "VNC";
        default:
            return can_use_slip (guest) ? "Slipstream" : "SPICE";
        }
    }

    /* Forget the temporary choices made for one guest's tab. */
    private void clear_session_choices (string key) {
        force_vnc.remove (key);
        force_spice.remove (key);
        force_serial.remove (key);
        force_slip.remove (key);
        slip_failed.remove (key);
        view_only_keys.remove (key);
        reconnecting.remove (key);
        foreach (var name in session_switches.get_keys ()) {
            if (name.has_prefix (key + "|")) {
                session_switches.remove (name);
            }
        }
    }

    // -- pop out -------------------------------------------------------------

    /* Move the console in front into a window of its own. The tab goes
     * with it: a summary with nothing behind it is not worth a tab. */
    private void popout_console () {
        var console = current_console ();
        if (console == null || console.guest_key == "") {
            return;
        }
        var key = console.guest_key;
        var guest = sidebar.guests.lookup (key);
        var tab = tabs.lookup (key);
        if (guest == null || tab == null) {
            return;
        }
        fullscreen_control.leave ();
        var notebook = panes.notebook_of (tab);
        var page = notebook != null ? notebook.page_num (tab) : -1;
        if (page < 0) {
            return;
        }
        popout_pages.insert (key, page);
        tab.take_console ();
        tabs.remove (key);
        panes.remove_page (tab);
        var window = new ConsoleWindow (this, console, guest);
        popouts.insert (key, window);
        window.present ();
        after_tab_closed ();
        set_status ("%s: console popped out".printf (guest.label));
    }

    /* Take a console back from a pop-out into a tab where it was. */
    public void reclaim_console (string key, ConsoleView console) {
        popouts.remove (key);
        if (closing) {
            return;
        }
        var guest = sidebar.guests.lookup (key);
        if (guest == null) {
            shutdown_console (console);
            return;
        }
        int position = popout_pages.contains (key) ? popout_pages.lookup (key) : -1;
        popout_pages.remove (key);
        var tab = guest_tab (guest, false, position);
        tab.set_console (console);
        consoles.insert (key, console);
        var notebook = panes.notebook_of (tab);
        var label = notebook != null ? notebook.get_tab_label (tab) as ConsoleTabLabel : null;
        if (label != null) {
            label.set_protocol (console.is_placeholder ? null : console.protocol);
        }
        tab.show_view (TabView.CONSOLE, true);
        panes.focus_page (tab);
        after_tab_closed ();
    }

    public void run_action_for (string key, string action_name) {
        run_action (key, action_name);
    }

    public void snapshot_action_for (string key, string which) {
        snapshot_action (which, key);
    }

    private void update_popouts () {
        popouts.foreach ((key, window) => window.update_sensitivity ());
    }

    public bool all_monitors_enabled () {
        return config.get_bool ("fullscreen_all_monitors");
    }

    // -- sending keys, screenshots --------------------------------------------

    /* The guest gets the keyboard back afterwards: the pointer is over the
     * menu, not the console. */
    private void send_key (uint32[] keysyms) {
        var console = current_console ();
        if (console == null) {
            return;
        }
        console.send_keys (keysyms);
        console.grab_focus_display ();
    }

    private void save_screenshot () {
        var console = current_console ();
        if (console == null) {
            return;
        }
        var png = new Gtk.FileFilter ();
        png.set_filter_name ("PNG image");
        png.add_pattern ("*.png");
        var path = Ui.Files.save (this, "Save Console Screenshot", "%s.png".printf (console.title), null, { png });
        if (path == null) {
            return;
        }
        // The native dialog does not append the filter's extension.
        if (!Path.get_basename (path).contains (".")) {
            path += ".png";
        }
        set_status (console.screenshot (path) ? "Screenshot saved to %s".printf (path) : "Nothing to capture yet");
    }

    // -- the View menu, pointed at the console in front -----------------------

    private void on_view_only_toggled () {
        if (updating_view_menu) {
            return;
        }
        var console = current_console ();
        if (console == null) {
            return;
        }
        var wanted = view_only_item.active;
        console.set_view_only (wanted);
        // Held for the session: it survives a reconnect, but a new session
        // starts able to type.
        if (console.guest_key != "") {
            if (wanted) {
                view_only_keys.add (console.guest_key);
            } else {
                view_only_keys.remove (console.guest_key);
            }
        }
        set_status ("%s: %s".printf (console.title, wanted ? "view only, input is not sent" : "input is sent again"));
        sync_view_menu ();
    }

    /* Saved per guest and applied by rebuilding: spice-gtk reads them when
     * a display channel is created. */
    private void on_effect_toggled (Ui.CheckMenuItem entry, string name) {
        if (updating_view_menu) {
            return;
        }
        var console = current_console ();
        var guest = context_guest ();
        if (guest == null) {
            return;
        }
        var current = pref_effects (guest.key);
        string[] ordered = {};
        foreach (var known in SpiceChoices.EFFECT_NAMES) {
            var on = known == name ? entry.active : (known in current);
            if (on) {
                ordered += known;
            }
        }
        save_guest_pref ("disable_effects", JsonValue.from_strings (ordered), guest.key);
        if (console == null || console.guest_key != guest.key) {
            return;
        }
        console.set_disable_effects (ordered);
        set_status ("%s: display effects changed, reconnecting...".printf (guest.label));
        reconnect_console (guest.key);
    }

    private void sync_view_menu () {
        sync_view_menu_for (current_console ());
    }

    /* Set with the guard up: assigning to a check item emits toggled
     * exactly as a click does. */
    private void sync_view_menu_for (ConsoleView? console) {
        updating_view_menu = true;
        var live = console != null && !console.is_placeholder;

        effects_item.sensitive = live && console.supports ("effects");
        if (live && console.supports ("effects")) {
            var active = console.disabled_effects ();
            effects_items.foreach ((name, entry) => entry.active = name in active);
        }
        view_only_item.sensitive = live && console.supports ("view_only");
        view_only_item.active = console != null && console.view_only;
        auto_resize_item.sensitive = live && console.supports ("auto_resize");
        auto_resize_item.active = live && console.is_auto_resizing ();
        scaling_item.sensitive = live && console.supports ("scaling");
        scaling_item.active = live && console.is_scaled ();
        console_scale_item.sensitive = live && console.supports ("console_scale");
        if (live && console.supports ("console_scale")) {
            console_scale_items[ConsoleScale.index_of (console.scale_percent ())].active = true;
        }
        codec_item.sensitive = live && console.supports ("codec");
        if (live && console.supports ("codec")) {
            var index = console.codec_index ();
            if (index >= 0 && index < codec_items.length) {
                codec_items[index].active = true;
            }
        }
        compression_item.sensitive = live && console.supports ("compression");
        if (live && console.supports ("compression")) {
            var index = console.compression_index ();
            if (index >= 0 && index < compression_items.length) {
                compression_items[index].active = true;
            }
        }
        bandwidth_item.sensitive = live && console.supports ("bandwidth_limit");
        if (live && console.supports ("bandwidth_limit")) {
            var index = console.bandwidth_index ();
            if (index >= 0 && index < bandwidth_items.length) {
                bandwidth_items[index].active = true;
            }
        }
        refresh_frame_item.sensitive = live && console.supports ("refresh");

        sync_split_controls ();
        fullscreen_item.sensitive = console != null;
        fullscreen_tb.sensitive = console != null;
        sync_all_monitors_item (console);
        // A pop-out is built around a guest; a node's shell stays put.
        popout_tb.sensitive = console != null && console.guest_key != "";
        // A serial console takes typing but has no Ctrl+Alt+Del to send.
        var can_type = live && (console.supports ("send_keys") || console.supports ("ctrl_alt_del"));
        ctrl_alt_del_item.sensitive = live && console.supports ("ctrl_alt_del");
        send_key_item.sensitive = can_type;
        send_key_tb.sensitive = can_type;
        screenshot_item.sensitive = live && console.connected;
        close_console_item.sensitive = panes.total_pages () > 0;
        sync_protocol_switch (console);

        if (console == null || console.is_placeholder) {
            protocol_label.set_text ("");
            protocol_note = "";
        } else if (console.protocol == "serial") {
            protocol_label.set_text ("Serial");
            protocol_note = "";
        } else if (console.protocol == "vnc") {
            // Orange, and a word singled out like that owes an explanation.
            protocol_label.set_markup ("<span foreground='#e5a50a'>VNC</span>");
            protocol_note = "No guest resize, clipboard or audio";
        } else if (console.protocol == "slipstream") {
            protocol_label.set_text ("Slipstream");
            protocol_note = "";
        } else {
            protocol_label.set_text ("SPICE");
            protocol_note = "";
        }
        // A console that ignores the keyboard says so where it will be seen.
        if (console != null && console.view_only) {
            protocol_label.set_markup ("%s <span foreground='#e5a50a'>view only</span>".printf (
                Markup.escape_text (protocol_label.get_text ())));
            protocol_note = "Input is not being sent to the guest";
        }
        refresh_protocol_tooltip ();
        updating_view_menu = false;
    }

    /* Point the reopen entry at whichever protocol is not in use. */
    private void sync_protocol_switch (ConsoleView? console) {
        var item = switch_protocol_item;
        var guest = console != null && console.guest_key != "" ? sidebar.guests.lookup (console.guest_key) : null;
        if (console == null || guest == null || console.is_placeholder) {
            item.label = "Reopen Console with VNC";
            item.sensitive = false;
            item.tooltip_text = "";
            return;
        }
        if (guest.is_container) {
            item.label = console.protocol == "serial" ? "Reopen Console with VNC" : "Reopen Console with Serial";
            item.sensitive = true;
            item.tooltip_text = console.protocol == "serial"
                                ? "Reconnect this console over VNC. It stays on VNC until the tab is closed." : "";
            return;
        }
        var next = next_protocol (console, guest);
        if (next == "Slipstream") {
            item.label = "Reopen Console with Slipstream";
            item.sensitive = true;
            item.tooltip_text = guest.console_note;
        } else if (next == "VNC") {
            item.label = "Reopen Console with VNC";
            item.sensitive = true;
            item.tooltip_text = "Reconnect this console over VNC. It stays on VNC until the tab is closed.";
        } else {
            item.label = "Reopen Console with SPICE";
            var usable = can_use_spice (guest);
            item.sensitive = usable;
            item.tooltip_text = usable ? "" : (guest.console_note != "" ? guest.console_note
                                                                         : "SPICE is not available here");
        }
    }

    /* Offer "Use All Monitors" only where it would do something. */
    private void sync_all_monitors_item (ConsoleView? console) {
        var guarded = updating_view_menu;
        updating_view_menu = true;
        all_monitors_item.active = all_monitors_enabled ();
        updating_view_menu = guarded;
        var can = console != null && fullscreen_control.can_span_monitors (console);
        all_monitors_item.sensitive = can;
        if (can) {
            all_monitors_item.tooltip_text = "Full screen gives the guest a display on each of your monitors";
        } else if (console == null) {
            all_monitors_item.tooltip_text = "";
        } else if (!console.supports ("multi_monitor")) {
            all_monitors_item.tooltip_text = "Only a SPICE console can put a guest's displays on separate monitors";
        } else if (FullscreenController.spare_monitors () < 1) {
            all_monitors_item.tooltip_text = "There is only one monitor to show it on";
        } else if (!console.connected) {
            all_monitors_item.tooltip_text = "The console is not connected";
        } else {
            all_monitors_item.tooltip_text = "This guest's display adapter has one display. SPICE (qxl), under "
                                             + "Hardware -> Display, offers up to four.";
        }
    }

    // -- telemetry -------------------------------------------------------------

    private static string format_rate (double rate) {
        if (rate < 0) {
            return "";
        }
        if (rate >= 1024 * 1024) {
            return "%.1f MB/s".printf (rate / (1024 * 1024));
        }
        if (rate >= 1024) {
            return "%.0f kB/s".printf (rate / 1024);
        }
        return "%.0f B/s".printf (rate);
    }

    /* The caveat and the figures share one tooltip, each leaving its half. */
    private void refresh_protocol_tooltip () {
        string[] parts = {};
        foreach (var part in new string[] { protocol_note, telemetry_text }) {
            if (part != "") {
                parts += part;
            }
        }
        protocol_label.tooltip_text = protocol_menu_open ? "" : string.joinv ("\n\n", parts);
    }

    private void set_telemetry (string text) {
        if (text == telemetry_text) {
            return;
        }
        telemetry_text = text;
        refresh_protocol_tooltip ();
    }

    private bool sample_telemetry () {
        if (closing) {
            telemetry_source = 0;
            return false;
        }
        var console = current_console ();
        if (console == null || console.is_placeholder) {
            set_telemetry ("");
            screenshot_item.sensitive = false;
            return true;
        }
        // A console connects a moment after its tab appears.
        screenshot_item.sensitive = console.connected;
        Telemetry data;
        if (!console.telemetry (out data)) {
            set_telemetry ("");
            return true;
        }
        string[] parts = {};
        foreach (var part in new string[] { format_rate (data.rate), data.size ?? "",
                                            data.fps >= 0 ? "%.0f fps".printf (data.fps) : "", data.codec ?? "" }) {
            if (part != "") {
                parts += part;
            }
        }
        set_telemetry (string.joinv ("\n", parts));
        update_clipboard_indicator (console);
        // The guest's USB ports appear when its channels connect, and
        // nothing signals that, so this is what notices.
        update_usb_indicator (console);
        return true;
    }

    // -- the status bar's switches ------------------------------------------------

    /* Flip a per-guest switch for this session and apply it live. */
    private void toggle_switch (string name, string label) {
        var guest = context_guest ();
        if (guest == null) {
            return;
        }
        var enabled = !guest_switch (guest, name);
        session_switches.insert (guest.key + "|" + name, enabled);
        var console = consoles.lookup (guest.key);
        var supported = console != null && console.supports (name);
        var applied = supported && console.set_switch (name, enabled);
        var state = enabled ? "on" : "off";
        if (applied) {
            set_status ("%s: %s %s for this console".printf (guest.label, label, state));
        } else if (supported && console.switch_needs_rebuild (name)) {
            // Fixed when the session is built: rebuild in place.
            set_status ("%s: %s %s, reconnecting...".printf (guest.label, label, state));
            reconnect_console (guest.key);
        } else if (supported) {
            set_status ("%s: %s %s, but this guest has nothing to apply it to".printf (guest.label, label, state));
        } else {
            set_status ("%s: %s %s (applies when a SPICE console is open)".printf (guest.label, label, state));
        }
        context_changed ();
    }

    private Guest? console_guest (ConsoleView? console) {
        if (console != null && console.guest_key != "") {
            return sidebar.guests.lookup (console.guest_key);
        }
        return context_guest ();
    }

    private bool audio_enabled_globally () {
        return config.get ("enable_audio") == null || config.get_bool ("enable_audio");
    }

    private static string not_here (ConsoleView? console, string what) {
        return "n/a - " + (console != null ? "this console is %s, which %s".printf (console.protocol == "slipstream" ? "Slipstream" : "VNC", what)
                                            : "needs an open SPICE console");
    }

    /* Re-read every switch for a console just installed or changed. */
    private void refresh_console_indicators (ConsoleView? console) {
        update_audio_indicator (console);
        update_microphone_indicator (console);
        update_smartcard_indicator (console);
        update_file_transfer_indicator (console);
        update_clipboard_indicator (console);
        update_usb_indicator (console);
    }

    private static bool usable_for (ConsoleView? console, string feature) {
        return console != null && !console.is_placeholder && console.supports (feature);
    }

    private void update_file_transfer_indicator (ConsoleView? console) {
        var guest = console_guest (console);
        var enabled = guest_switch (guest, "file_transfer");
        var label = "File drag and drop";
        if (!usable_for (console, "file_transfer")) {
            set_indicator (transfer_icon, Support.UNSUPPORTED, label, enabled,
                           not_here (console, "has no channel to carry a file"), 0);
        } else if (!enabled) {
            set_indicator (transfer_icon, Support.OFF, label, false,
                           "turned off - click to accept files dropped on the console", 1);
        } else if (!console.file_transfer_available ()) {
            set_indicator (transfer_icon, Support.OFF, label, true,
                           "spice-vdagent is not running in the guest, so a dropped file has nothing to receive it", 1);
        } else {
            set_indicator (transfer_icon, Support.ON, label, true,
                           "drop files on the console to send them - click to turn off", 1);
        }
    }

    private void update_clipboard_indicator (ConsoleView? console) {
        var guest = console_guest (console);
        var enabled = guest_switch (guest, "clipboard");
        var label = "Clipboard (SPICE agent)";
        if (!usable_for (console, "clipboard")) {
            set_indicator (vdagent_icon, Support.UNSUPPORTED, label, enabled,
                           not_here (console, "has no clipboard channel"), 0);
            return;
        }
        var connected = console.agent_connected;
        string detail;
        if (!enabled) {
            detail = "turned off - click to share the clipboard again";
        } else if (connected) {
            detail = "sharing - click to turn off";
        } else {
            detail = "spice-vdagent is not running in the guest";
        }
        set_indicator (vdagent_icon, connected ? Support.ON : Support.OFF, label, enabled, detail, 1);
    }

    private void update_audio_indicator (ConsoleView? console) {
        var guest = console_guest (console);
        var enabled = guest_switch (guest, "audio");
        var label = "Audio";
        var audio = guest != null && guest.config != null ? guest.config.get_str ("audio0") : "";
        var has_device = audio_is_spice (audio);
        if (console != null && console.protocol == "slipstream") {
            // It comes with a sound device of its own, unless left out there.
            has_device = guest != null && guest.config != null && guest.config.get_str ("args").contains ("slipaudio");
            audio = has_device ? "Slipstream" : "";
        }
        // The icon says whether sound can come out; the strike whether it
        // was switched off.
        audio_icon.set_icon_name (has_device ? "audio-volume-high-symbolic" : "audio-volume-muted-symbolic");
        if (guest == null || guest.is_container) {
            set_indicator (audio_icon, Support.UNSUPPORTED, label, true, null, 0);
        } else if (!audio_enabled_globally ()) {
            set_indicator (audio_icon, Support.UNSUPPORTED, label, true, "off for every console in Preferences", 0);
        } else if (!usable_for (console, "audio")) {
            set_indicator (audio_icon, Support.UNSUPPORTED, label, enabled, not_here (console, "carries no audio"), 0);
        } else if (!guest.config_loaded) {
            return;
        } else if (has_device) {
            set_indicator (audio_icon, Support.ON, label, enabled,
                           "%s - click to turn %s".printf (audio, enabled ? "off" : "on"), 1);
        } else if (audio != "") {
            set_indicator (audio_icon, Support.OFF, label, enabled, "%s (not routed over SPICE)".printf (audio), 0);
        } else {
            set_indicator (audio_icon, Support.OFF, label, enabled,
                           console != null && console.protocol == "slipstream"
                           ? "no device. Switch the VM off, and on again for Slipstream with: slip-proxmox on ID"
                           : "no device. Add audio0: device=ich9-intel-hda,driver=spice in Proxmox.", 0);
        }
    }

    /* The microphone rides the same audio backend as playback: spice-gtk
     * builds both from one property, or neither. */
    private void update_microphone_indicator (ConsoleView? console) {
        var guest = console_guest (console);
        var enabled = guest_switch (guest, "microphone");
        var label = "Microphone";
        var audio = guest != null && guest.config != null ? guest.config.get_str ("audio0") : "";
        var slip = console != null && console.protocol == "slipstream";
        var has_device = slip ? console.microphone_available () : audio_is_spice (audio);
        mic_icon.set_icon_name (has_device ? "audio-input-microphone-symbolic"
                                           : "microphone-sensitivity-muted-symbolic");
        if (guest == null || guest.is_container) {
            set_indicator (mic_icon, Support.UNSUPPORTED, label, true, null, 0);
        } else if (!audio_enabled_globally ()) {
            set_indicator (mic_icon, Support.UNSUPPORTED, label, true,
                           "audio is off for every console in Preferences", 0);
        } else if (!usable_for (console, "microphone")) {
            set_indicator (mic_icon, Support.UNSUPPORTED, label, enabled, not_here (console, "carries no audio"), 0);
        } else if (!guest_switch (guest, "audio")) {
            set_indicator (mic_icon, Support.UNSUPPORTED, label, enabled,
                           "n/a - needs Audio on: SPICE carries both or neither", 0);
        } else if (slip) {
            if (has_device) {
                set_indicator (mic_icon, Support.ON, label, enabled,
                               enabled ? "shared - click to turn off" : "click to share it with the guest", 1);
            } else {
                set_indicator (mic_icon, Support.OFF, label, enabled,
                               "no device. Switch the VM off, and on again for Slipstream with: slip-proxmox on ID", 0);
            }
        } else if (!guest.config_loaded) {
            return;
        } else if (!has_device) {
            set_indicator (mic_icon, Support.OFF, label, enabled,
                           audio != "" ? "%s (not routed over SPICE)".printf (audio)
                                       : "no device. Add audio0: device=ich9-intel-hda,driver=spice in Proxmox.", 0);
        } else if (!console.microphone_available ()) {
            set_indicator (mic_icon, Support.OFF, label, enabled,
                           "%s - this guest offered no audio input".printf (audio), 0);
        } else {
            set_indicator (mic_icon, Support.ON, label, enabled,
                           "%s - click to turn %s".printf (audio, enabled ? "off" : "on"), 1);
        }
    }

    /* A reader here, a CCID device on the VM, and the switch. Proxmox adds
     * no CCID device by default, so the usual answer is that the guest has
     * nowhere to put it -- worth saying plainly. */
    private void update_smartcard_indicator (ConsoleView? console) {
        var guest = console_guest (console);
        var enabled = guest_switch (guest, "smartcard");
        var label = "Smartcard";
        if (guest == null || guest.is_container) {
            set_indicator (smartcard_icon, Support.UNSUPPORTED, label, true, null, 0);
            return;
        }
        if (!usable_for (console, "smartcard")) {
            set_indicator (smartcard_icon, Support.UNSUPPORTED, label, enabled,
                           not_here (console, "has no smartcard channel"), 0);
            return;
        }
        var readers = console.smartcard_readers ();
        if (readers.length == 0) {
            set_indicator (smartcard_icon, Support.OFF, label, enabled, "no smartcard reader on this machine", 0);
            return;
        }
        var named = string.joinv (", ", readers);
        if (enabled && !console.smartcard_available ()) {
            set_indicator (smartcard_icon, Support.OFF, label, enabled,
                           "%s - this guest offered no smartcard channel. Proxmox adds no CCID device by default."
                           .printf (named), 1);
            return;
        }
        set_indicator (smartcard_icon, Support.ON, label, enabled,
                       "%s - click to turn %s".printf (named, enabled ? "off" : "on"), 1);
    }

    // -- USB redirection --------------------------------------------------------------

    /* Four different "no" answers wanting different fixes: VNC, no USB in
     * spice-gtk here, no port on the VM, or nothing redirected yet. */
    private void update_usb_indicator (ConsoleView? console) {
        var guest = console_guest (console);
        var label = "USB redirection";
        var usb = console != null ? console.usb_host () : null;
        if (usb == null) {
            set_indicator (usb_icon, Support.UNSUPPORTED, label, true,
                           console != null && !console.is_placeholder
                           ? "n/a - this console is VNC, which has no USB channel"
                           : "n/a - needs an open SPICE console", 0);
            return;
        }
        var note = usb.usb_note ();
        if (note != "") {
            set_indicator (usb_icon, Support.UNSUPPORTED, label, true, note, 0);
            return;
        }
        if (usb.channels () == 0) {
            string detail;
            if (guest != null && guest.config_loaded) {
                detail = spice_usb_ports (guest.config).length == 0 ? "no SPICE USB port on this VM."
                                                                      : "the guest's USB port has not connected yet";
            } else {
                detail = "no redirection port available yet";
            }
            set_indicator (usb_icon, Support.OFF, label, true, detail, 1);
            return;
        }
        UsbDeviceInfo[] redirected = {};
        foreach (var device in usb.devices ()) {
            if (device.connected) {
                redirected += device;
            }
        }
        if (redirected.length == 0) {
            var advice = usb.usb_advice ();
            set_indicator (usb_icon, Support.OFF, label, true,
                           advice != "" ? advice : "nothing redirected - click to choose a device", 1);
            return;
        }
        var summary = redirected.length == 1 ? redirected[0].label
                                             : "%d devices redirected".printf (redirected.length);
        set_indicator (usb_icon, Support.ON, label, true, "%s - click to change".printf (summary), 1);
    }

    /* Fill the VM menu's USB submenu from the console in front. */
    private void rebuild_usb_menu () {
        usb_menu.clear ();
        var console = current_console ();
        var usb = console != null ? console.usb_host () : null;
        if (usb == null) {
            usb_menu_note ("USB redirection needs a SPICE console");
            return;
        }
        var note = usb.usb_note ();
        var devices = usb.devices ();
        if (note != "" || usb.channels () == 0) {
            usb_menu_note (note != "" ? note : "This VM has no SPICE USB port (add 'usb0: spice' in Proxmox)");
        } else {
            if (devices.length == 0) {
                usb_menu_note ("No USB devices are attached to this computer");
            }
            foreach (var device in devices) {
                var item = new Ui.CheckMenuItem.with_label (device.label);
                updating_usb_menu = true;
                item.active = device.connected;
                updating_usb_menu = false;
                item.sensitive = device.redirectable && !usb.is_busy (device.key);
                if (!device.redirectable && device.reason != "") {
                    item.tooltip_text = device.reason;
                }
                var device_key = device.key;
                item.toggled.connect (() => {
                    if (updating_usb_menu) {
                        return;
                    }
                    item.sensitive = false;
                    usb.toggle (device_key, (ok, message) => usb_result (usb, device_key, ok, message));
                });
                usb_menu.append (item);
            }
            if (usb.usb_advice () != "") {
                usb_menu_note (usb.usb_advice ());
            }
        }
        usb_menu.separate ();
        menu_item (usb_menu, "USB Devices...", () => open_usb_dialog ());
    }

    private void usb_menu_note (string text) {
        var item = new Ui.MenuItem.with_label (text);
        item.sensitive = false;
        usb_menu.append (item);
    }

    private void usb_result (UsbHost usb, string key, bool ok, string message) {
        var connected = false;
        foreach (var device in usb.devices ()) {
            connected = connected || (device.key == key && device.connected);
        }
        if (!ok) {
            set_status ("USB: %s".printf (message));
        } else if (connected) {
            set_status ("USB: %s connected to the guest".printf (key));
        } else {
            set_status ("USB: %s returned to this computer".printf (key));
        }
        update_usb_indicator (current_console ());
    }

    /* The full device list, as a window that stays open while you plug. A
     * pop-out passes its own console: it is not the tab in front. */
    public void open_usb_dialog (ConsoleView? for_console = null) {
        var console = for_console ?? current_console ();
        var usb = console != null ? console.usb_host () : null;
        if (usb == null) {
            set_status ("USB redirection needs an open SPICE console");
            return;
        }
        if (usb_dialog != null) {
            usb_dialog.present ();
            return;
        }
        var guest = console_guest (console);
        var toplevel = Ui.window_of (console);
        usb_dialog = new UsbDeviceDialog (toplevel ?? this, console, usb, guest != null ? guest.label : console.title);
        usb_dialog.status.connect ((text) => set_status (text));
        Ui.on_closed (usb_dialog, () => usb_dialog = null);
    }

    private void on_console_usb (string key) {
        if (closing) {
            return;
        }
        var console = consoles.lookup (key);
        if (console != null && console == current_console ()) {
            update_usb_indicator (console);
        }
    }

    /* Offer a newly plugged device to the guest being looked at. Every
     * open SPICE session sees the same plug, so only one asks. */
    private void on_console_usb_plugged (string key, string device_key, string device_label) {
        if (closing || usb_prompt != null) {
            return;
        }
        var asked = config.get ("usb_autoprompt");
        if (asked != null && !asked.truthy ()) {
            return;
        }
        var console = consoles.lookup (key);
        var usb = console != null ? console.usb_host () : null;
        if (console == null || !console.connected || usb == null || usb.channels () == 0) {
            return;
        }
        var window = popouts.lookup (key);
        if (window != null) {
            if (!window.is_active) {
                return;
            }
        } else if (console != current_console () || !is_active) {
            return;
        }
        var guest = sidebar.guests.lookup (key);
        usb_prompt = new UsbPlugPrompt (window != null ? (Gtk.Window) window : (Gtk.Window) this, guest != null ? guest.label : "this VM", device_label);
        usb_prompt.answered.connect ((connect, stop_asking) => {
            usb_prompt = null;
            if (stop_asking) {
                config.set_bool ("usb_autoprompt", false);
                config.save ();
                set_status ("USB devices will not be offered again (Preferences -> Console)");
            }
            if (connect) {
                usb.connect_device (device_key, (ok, message) => usb_result (usb, device_key, ok, message));
            }
        });
    }

    public string tab_title (Guest guest) {
        switch (config.get_string ("tab_title_format")) {
        case "id": return guest.vmid.to_string ();
        case "both": return "%s (%lld)".printf (guest.name, guest.vmid);
        default: return guest.name;
        }
    }

    private void apply_name_formats () {
        var style = config.get_string ("tree_name_format");
        sidebar.change_name_format (style != "" ? style : "name",
                                    config.get ("templates_last") == null || config.get_bool ("templates_last"));
        foreach (var page in panes.all_pages ()) {
            var tab = page as GuestTab;
            if (tab == null) {
                continue;
            }
            var guest = sidebar.guests.lookup (tab.guest_key);
            var notebook = panes.notebook_of (page);
            var label = notebook != null ? notebook.get_tab_label (page) as ConsoleTabLabel : null;
            if (guest != null && label != null) {
                label.set_title (tab_title (guest));
            }
        }
    }

    /* The guest's tab, opening one if it has none. */
    public GuestTab guest_tab (Guest guest, bool present = false, int position = -1) {
        var tab = tabs.lookup (guest.key);
        if (tab == null) {
            var key = guest.key;
            var summary = new GuestSummary ();
            summary.open_console.connect (() => open_console (key));
            summary.show_console.connect (() => show_tab_view (key, TabView.CONSOLE, true));
            summary.save_notes_requested.connect ((text) => save_guest_notes (key, text));
            summary.power_action.connect ((name) => run_action (key, name));
            summary.edit_settings.connect (() => open_guest_settings (key));
            tab = new GuestTab (key, summary,
                                guest.has_console && !guest.template ? TabView.CONSOLE : TabView.SUMMARY);
            tabs.insert (key, tab);
            var label = new ConsoleTabLabel (tab_title (guest), "");
            label.close_requested.connect (() => close_console (key));
            if (position >= 0) {
                panes.insert (tab, label, panes.primary, position);
            } else {
                panes.add_page (tab, label);
            }
            summary.show_guest (guest, api_for_key (key));
            load_guest_notes (guest);
            tab.follow_guest_state (guest);
        }
        if (present) {
            panes.focus_page (tab);
        }
        return tab;
    }

    // -- notes -----------------------------------------------------------

    private void load_guest_notes (Guest guest) {
        var api = api_for_key (guest.key);
        if (api == null) {
            return;
        }
        var key = guest.key;
        new Thread<bool> ("notes-%lld".printf (guest.vmid), () => {
            try {
                var raw = api.guest_notes (guest.node, guest.vmid, guest.kind);
                Idle.add (() => {
                    var tab = tabs.lookup (key);
                    if (tab != null) {
                        tab.guest_summary.set_notes (key, raw);
                    }
                    return false;
                });
            } catch (Error e) {
                var text = e.message;
                Idle.add (() => { notes_failed (key, "could not read notes: " + text); return false; });
            }
            return true;
        });
    }

    private void notes_failed (string key, string message) {
        var tab = tabs.lookup (key);
        if (tab != null) {
            tab.guest_summary.notes_saved (false, message);
        }
    }

    /* The block is re-read right before writing: a folder move or a
     * settings save since the load belongs in the notes too. */
    public void save_guest_notes (string key, string text) {
        var guest = sidebar.guests.lookup (key);
        var api = api_for_key (key);
        if (guest == null || api == null) {
            return;
        }
        new Thread<bool> ("notes-save-%lld".printf (guest.vmid), () => {
            try {
                var current = api.guest_notes (guest.node, guest.vmid, guest.kind);
                string user_text;
                var metadata = Notes.parse (current, out user_text);
                api.set_guest_notes (guest.node, guest.vmid, Notes.update (text, metadata), guest.kind);
            } catch (Error e) {
                var message = e.message;
                Idle.add (() => { notes_failed (key, message); return false; });
                return true;
            }
            Idle.add (() => {
                var tab = tabs.lookup (key);
                if (tab != null) {
                    tab.guest_summary.notes_saved (true);
                }
                return false;
            });
            return true;
        });
    }

    // -- nodes -----------------------------------------------------------

    public Node? node_for (string? key) {
        return key != null ? connections.node (key) : null;
    }

    public Guest[] guests_on (Node? node) {
        Guest[] result = {};
        if (node == null) {
            return result;
        }
        sidebar.guests.foreach ((key, guest) => {
            if (guest.node == node.name && guest.connection == node.connection) {
                result += guest;
            }
        });
        return result;
    }

    private void on_node_selected (string key) {
        var node = node_for (key);
        var tab = node_tabs.lookup (key);
        if (node == null || tab == null || tab.view != TabView.SUMMARY) {
            return;
        }
        ((NodeSummary) tab.summary).show_node (node, api_for_key (key), guests_on (node));
    }

    public NodeTab? open_node (string key, bool present = true) {
        var node = node_for (key);
        if (node == null) {
            set_status ("%s is not a node on any connected server".printf (key));
            return null;
        }
        var tab = node_tabs.lookup (node.key);
        if (tab == null) {
            var node_key = node.key;
            var summary = new NodeSummary ();
            summary.open_shell.connect (() => open_node_shell (node_key));
            tab = new NodeTab (node_key, summary);
            node_tabs.insert (node_key, tab);
            var label = new ConsoleTabLabel (node.name, "");
            label.close_requested.connect (() => close_node (node_key));
            panes.add_page (tab, label);
            sync_node_tab_icon (tab, node);
            summary.show_node (node, api_for_key (node_key), guests_on (node));
        }
        if (present) {
            panes.focus_page (tab);
        }
        return tab;
    }

    /* The tab wears the node's own icon, as the tree draws it. */
    private void sync_node_tab_icon (NodeTab tab, Node node) {
        var notebook = panes.notebook_of (tab);
        var label = notebook != null ? notebook.get_tab_label (tab) as ConsoleTabLabel : null;
        if (label == null) {
            return;
        }
        label.set_tab_icon (Icons.node_look (node), "%s\n%s".printf (node.name, node.status));
    }

    /* A terminal on the node itself: the termproxy console a container gets,
     * on the endpoint Proxmox hangs off the node, which is what the web
     * interface's Shell button opens. */
    public void open_node_shell (string key, bool replace = false) {
        var node = node_for (key);
        if (node == null) {
            return;
        }
        if (!node.online) {
            set_status ("%s is %s".printf (node.name, node.status));
            return;
        }
        var tab = open_node (node.key, true);
        if (tab == null) {
            return;
        }
        if (tab.console != null && !tab.console.is_placeholder && !replace) {
            tab.show_view (TabView.CONSOLE, true);
            sync_tab_view (tab);
            return;
        }
        var node_key = node.key;
        var waiting = new PlaceholderConsole ("", node.name, "connecting");
        waiting.reconnect_requested.connect (() => open_node_shell (node_key, true));
        install_node_console (tab, waiting);
        set_status ("%s: opening a shell...".printf (node.name));
        var api = api_for_key (node_key);
        if (api == null) {
            node_shell_failed (node_key, "that server is no longer connected");
            return;
        }
        var name = node.name;
        new Thread<bool> ("node-shell-%s".printf (name), () => {
            try {
                var session = TermProxy.open_session (api, name);
                Idle.add (() => { build_node_shell (node_key, session); return false; });
            } catch (Error e) {
                var message = e.message;
                Idle.add (() => { node_shell_failed (node_key, message); return false; });
            }
            return true;
        });
    }

    private void build_node_shell (string key, TermProxy.Session session) {
        var node = node_for (key);
        var tab = node_tabs.lookup (key);
        if (closing || node == null || tab == null) {
            return;
        }
        var api = api_for_key (key);
        var shell = new SerialConsole ("", session, api != null ? api.transport () : null, node.name,
                                       pref_font_size (key));
        var name = node.name;
        shell.status_changed.connect ((text) => {
            set_status ("%s: %s".printf (name, text));
            if (shell == current_console ()) {
                sync_view_menu ();
            }
        });
        shell.disconnected.connect ((reason) => set_status ("%s: %s".printf (name, reason)));
        shell.reconnect_requested.connect (() => open_node_shell (key, true));
        shell.font_size_changed.connect ((size) => save_guest_pref ("font_size", JsonValue.from_int (size), key));
        install_node_console (tab, shell);
    }

    /* The tab label is left alone: it wears the node's icon. */
    private void install_node_console (NodeTab tab, ConsoleView console) {
        var replaced = tab.set_console (console);
        var notebook = panes.notebook_of (tab);
        if (notebook != null) {
            notebook.page = notebook.page_num (tab);
        }
        // Asking for a shell is asking to look at it.
        tab.show_view (TabView.CONSOLE);
        sync_tab_view (tab);
        if (replaced != null && replaced != console) {
            shutdown_console (replaced);
        }
        sync_view_menu ();
    }

    private void node_shell_failed (string key, string message) {
        var node = node_for (key);
        var name = node != null ? node.name : key;
        set_status ("%s: shell failed - %s".printf (name, message));
        var tab = node_tabs.lookup (key);
        var placeholder = tab != null ? tab.console as PlaceholderConsole : null;
        if (placeholder != null) {
            placeholder.show_error_state (message);
        } else {
            error_dialog ("Shell failed: %s".printf (name), message);
        }
    }

    public void close_node (string key) {
        NodeTab tab;
        string stolen;
        if (!node_tabs.steal_extended (key, out stolen, out tab)) {
            return;
        }
        var console = tab.take_console ();
        if (fullscreen_control.active && console != null && console == current_console ()) {
            fullscreen_control.leave ();
        }
        panes.remove_page (tab);
        if (console != null) {
            shutdown_console (console);
        }
        after_tab_closed ();
    }

    private void refresh_open_node_summaries () {
        node_tabs.foreach ((key, tab) => {
            var node = node_for (key);
            if (node == null) {
                return;
            }
            sync_node_tab_icon (tab, node);
            tab.follow_node_state (node);
            if (tab.view != TabView.SUMMARY || tab != panes.current_page ()) {
                return;
            }
            ((NodeSummary) tab.summary).show_node (node, api_for_key (key), guests_on (node));
        });
    }

    // -- tabs ------------------------------------------------------------

    /* During a page switch the page being switched to: GTK emits
     * switch-page before the notebook updates its current page. */
    private Gtk.Widget? front_page () {
        return switching_to ?? panes.current_page ();
    }

    public ViewTab? current_tab () {
        return tab_of (front_page ());
    }

    public void show_tab_view (string key, string view, bool by_user = false) {
        var tab = tabs.lookup (key);
        if (tab != null) {
            tab.show_view (view, by_user);
            if (tab == current_tab ()) {
                sync_tab_view (tab);
            }
        }
    }

    private void sync_tab_view (ViewTab? tab = null) {
        var shown = tab ?? current_tab ();
        var showing_summary = shown != null && shown.view == TabView.SUMMARY;
        updating_view_menu = true;
        summary_view_item.sensitive = shown != null;
        summary_view_item.active = showing_summary;
        console_tool_item.active = shown != null && !showing_summary;
        updating_view_menu = false;
    }

    private void on_console_toggled () {
        if (updating_view_menu) {
            return;
        }
        var tab = current_tab ();
        if (tab == null) {
            // Nothing to flip: this is a request to open one.
            if (console_tool_item.active) {
                open_console_selected ();
            }
            return;
        }
        if (tab.node_key != null && tab.console == null) {
            if (console_tool_item.active) {
                open_node_shell (tab.node_key);
            }
            sync_tab_view (tab);
            return;
        }
        tab.show_view (console_tool_item.active ? TabView.CONSOLE : TabView.SUMMARY, true);
        sync_tab_view (tab);
    }

    private void on_summary_toggled () {
        if (updating_view_menu) {
            return;
        }
        var tab = current_tab ();
        if (tab == null) {
            return;
        }
        tab.show_view (summary_view_item.active ? TabView.SUMMARY : TabView.CONSOLE, true);
        sync_tab_view (tab);
    }

    /* Close the guest's tab: its console and its summary together. */
    public void close_console (string key) {
        clear_session_choices (key);
        ConsoleWindow window;
        string stolen_window;
        if (popouts.steal_extended (key, out stolen_window, out window)) {
            window.shutdown ();
            window.destroy ();
        }
        GuestTab tab;
        ConsoleView console;
        string stolen_tab, stolen_console;
        var had_tab = tabs.steal_extended (key, out stolen_tab, out tab);
        var had_console = consoles.steal_extended (key, out stolen_console, out console);
        console_offline.remove (key);
        pending_actions.remove (key);
        if (!had_tab && !had_console) {
            return;
        }
        // Closing what fills the screen would leave an empty full screen.
        if (fullscreen_control.active && had_console && console == current_console ()) {
            fullscreen_control.leave ();
        }
        if (had_tab) {
            tab.take_console ();
            panes.remove_page (tab);
        }
        if (had_console) {
            shutdown_console (console);
        }
        after_tab_closed ();
    }

    private void close_widget (Gtk.Widget page) {
        var tab = page as ViewTab;
        if (tab != null && tab.node_key != null) {
            close_node (tab.node_key);
        } else if (tab != null && tab.guest_key != null) {
            close_console (tab.guest_key);
        } else {
            panes.remove_page (page);
            after_tab_closed ();
        }
    }

    private void close_current_console () {
        var page = panes.current_page ();
        if (page != null) {
            close_widget (page);
        }
    }

    /* Closing the last tab emits no page switch, so say it here. */
    private void after_tab_closed () {
        sync_view_menu ();
        sync_tab_view ();
        context_changed ();
    }

    private void on_page_switched (Gtk.Notebook notebook, Gtk.Widget page, uint index) {
        if (!ready) {
            return;
        }
        // Held for the whole switch: the tree selection at the end sets off
        // its own refresh, which must agree about which tab is in front.
        switching_to = page;
        var tab = tab_of (page);
        sync_view_menu_for (console_of (page));
        context_changed ();
        sync_tab_view (tab);
        if (tab != null && tab.view == TabView.SUMMARY) {
            if (tab.guest_key != null) {
                var guest = sidebar.guests.lookup (tab.guest_key);
                if (guest != null) {
                    var guest_page = tab as GuestTab;
                    if (guest_page != null) {
                        guest_page.guest_summary.show_guest (guest, api_for_key (tab.guest_key));
                    }
                }
            }
            var node = node_for (tab.node_key);
            if (node != null) {
                ((NodeSummary) tab.summary).show_node (node, api_for_key (node.key), guests_on (node));
            }
        }
        if (tab != null) {
            var key = tab.guest_key ?? tab.node_key;
            if (key != null) {
                sidebar.select_key (key);
            }
        }
        switching_to = null;
        if (tab != null && tab.view == TabView.CONSOLE) {
            Idle.add (() => { tab.focus_console (); return false; });
        }
    }

    private void on_pane_activated () {
        if (!ready) {
            return;
        }
        sync_view_menu ();
        context_changed ();
        var tab = tab_of (panes.current_page ());
        if (tab != null) {
            var key = tab.guest_key ?? tab.node_key;
            if (key != null) {
                sidebar.select_key (key);
            }
        }
    }

    private static string split_label (string mode) {
        switch (mode) {
        case SplitMode.SIDE_BY_SIDE: return "Split Side by Side";
        case SplitMode.STACKED: return "Split Top and Bottom";
        default: return "Close Split View";
        }
    }

    /* Live whenever there is more than one tab, wherever they are. */
    private void sync_split_controls () {
        var mode = panes.next_split_mode ();
        var live = panes.total_pages () > 1;
        split_item.label = split_label (mode);
        split_item.sensitive = live;
        split_item_tb.tooltip_text = split_label (mode);
        split_item_tb.sensitive = live;
    }

    private void cycle_split () {
        var mode = panes.next_split_mode ();
        if (!panes.set_split_mode (mode)) {
            return;
        }
        switch (mode) {
        case SplitMode.SIDE_BY_SIDE:
            set_status ("Side by side - drag tabs between the panes");
            break;
        case SplitMode.STACKED:
            set_status ("One above the other - drag tabs between the panes");
            break;
        default:
            set_status ("Back to one pane");
            break;
        }
        sync_view_menu ();
    }

    // -- dialogs ---------------------------------------------------------

    /* Something irreversible, confirmed by typing the VMID: a dialog
     * dismissed by reflex is how the wrong guest would be destroyed. */
    private bool confirm_destroy (string title, string message, string expected, out bool purge) {
        var dialog = new Ui.Dialog.with_buttons (title, this);
        dialog.add_button ("Cancel", Ui.Answer.CANCEL);
        var confirm = dialog.add_button (title, Ui.Answer.OK);
        confirm.add_css_class ("destructive-action");
        confirm.sensitive = false;
        dialog.set_default_response (Ui.Answer.CANCEL);
        dialog.set_default_size (460, -1);
        var content = dialog.get_content_area ();
        content.spacing = 8;
        Ui.border (content, 12);
        var heading = new Gtk.Label (message);
        heading.xalign = 0;
        Ui.wrap (heading);
        Ui.pack (content, heading);
        var ask = new Gtk.Label ("Type %s to confirm:".printf (expected));
        ask.xalign = 0;
        ask.add_css_class ("dim");
        Ui.pack (content, ask);
        var entry = new Gtk.Entry ();
        entry.activates_default = true;
        entry.changed.connect (() => confirm.sensitive = entry.text.strip () == expected);
        Ui.pack (content, entry);
        var purge_check = new Gtk.CheckButton.with_label ("Also remove from backup jobs and HA");
        purge_check.active = true;
        purge_check.tooltip_text = "Without this, a nightly backup job keeps trying to back up a guest that no "
                                   + "longer exists";
        Ui.pack (content, purge_check);
        Theme.decorate (dialog);
        dialog.present ();
        entry.grab_focus ();
        var response = Ui.run (dialog);
        purge = purge_check.active;
        var matched = entry.text.strip () == expected;
        dialog.destroy ();
        return response == Ui.Answer.OK && matched;
    }

    /* One line of text, or null if cancelled. */
    private string? prompt (string title, string message, string placeholder = "") {
        var dialog = new Ui.Dialog.with_buttons (title, this);
        dialog.add_button ("Cancel", Ui.Answer.CANCEL);
        var ok = dialog.add_button (title, Ui.Answer.OK);
        ok.add_css_class ("suggested-action");
        dialog.set_default_response (Ui.Answer.OK);
        dialog.set_default_size (460, -1);
        var content = dialog.get_content_area ();
        content.spacing = 6;
        Ui.border (content, 12);
        var label = new Gtk.Label (message);
        label.xalign = 0;
        Ui.pack (content, label);
        var entry = new Gtk.Entry ();
        entry.activates_default = true;
        if (placeholder != "") {
            entry.placeholder_text = placeholder;
        }
        Ui.pack (content, entry);
        Theme.decorate (dialog);
        dialog.present ();
        var response = Ui.run (dialog);
        var text = entry.text.strip ();
        dialog.destroy ();
        return response == Ui.Answer.OK && text != "" ? text : null;
    }

    /* Scrollable monospace output, for agent results. */
    private void show_text (string title, string body) {
        var dialog = new Ui.Dialog.with_buttons (title, this);
        dialog.add_button ("Close", Ui.Answer.CLOSE);
        dialog.set_default_size (640, 400);
        var buffer = new Gtk.TextBuffer (null);
        buffer.text = body != "" ? body : "(no output)";
        var view = new Gtk.TextView.with_buffer (buffer);
        view.editable = false;
        view.monospace = true;
        view.wrap_mode = Gtk.WrapMode.WORD_CHAR;
        var scroll = new Gtk.ScrolledWindow ();
        scroll.child = view;
        Ui.pack (dialog.get_content_area (), scroll, true);
        Theme.decorate (dialog);
        dialog.present ();
        set_status ("");
        Ui.run (dialog);
        dialog.destroy ();
    }

    private void error_dialog (string title, string message) {
        Dialogs.error (this, title, message);
    }

    private void about () {
        var dialog = new Gtk.AboutDialog ();
        dialog.transient_for = this;
        dialog.modal = true;
        dialog.program_name = APP_NAME;
        dialog.version = BuildConfig.VERSION;
        dialog.comments = "A desktop client for Proxmox VE.";
        dialog.logo_icon_name = Icons.APP_ICON;
        Theme.decorate (dialog);
        Ui.run_window (dialog);
        dialog.destroy ();
    }

    // -- updates ---------------------------------------------------------

    /* Automatic checks are silent unless there is news; a manual one
     * answers either way. */
    public bool check_for_updates (bool automatic = true) {
        if (update_pending) {
            return false;
        }
        var started = Update.check (config, (release, reached) => {
            update_pending = false;
            if (closing) {
                return;
            }
            if (release != null) {
                var dialog = new UpdateDialog (this, release, BuildConfig.VERSION);
                dialog.setting_chosen.connect ((enabled) => {
                    var stored = config.get ("check_updates");
                    if ((stored == null || stored.truthy ()) != enabled) {
                        config.set_bool ("check_updates", enabled);
                        config.save ();
                    }
                });
            } else if (!automatic) {
                set_status (reached ? "Proxima %s is up to date".printf (BuildConfig.VERSION)
                                    : "Could not reach GitHub to check for updates");
            }
        }, automatic);
        update_pending = started;
        return started;
    }

    private void check_updates_now () {
        set_status ("Checking for updates...");
        if (!check_for_updates (false)) {
            set_status ("An update check is already running");
        }
    }

    private void open_log_folder () {
        var directory = Logs.log_dir ();
        if (!Desktop.open_folder (directory, this)) {
            error_dialog ("Could not open the log folder", "The logs are in:\n\n%s".printf (directory));
            return;
        }
        set_status ("Logs: %s".printf (Logs.current_log_file () ?? directory));
    }

    // -- lifecycle -------------------------------------------------------

    private void save_layout () {
        // GTK keeps these at the unmaximised size as the window is resized.
        get_default_size (out normal_width, out normal_height);
        config.set_int ("window_width", normal_width);
        config.set_int ("window_height", normal_height);
        config.set_bool ("window_maximized", was_maximized);
        config.set_int ("sidebar_width", paned.position);
        config.save ();
    }

    public void shutdown () {
        if (closing) {
            return;
        }
        closing = true;
        // Before anything closes, while there is a session to record.
        save_session ();
        if (poll_source != 0) {
            Source.remove (poll_source);
            poll_source = 0;
        }
        fullscreen_control.stop ();
        if (telemetry_source != 0) {
            Source.remove (telemetry_source);
            telemetry_source = 0;
        }
        foreach (var key in popouts.get_keys ()) {
            var window = popouts.lookup (key);
            var held = window.console;
            window.shutdown ();
            window.destroy ();
            if (held != null) {
                held.shutdown ();
            }
        }
        popouts.remove_all ();
        task_feed.stop ();
        dark_watcher.stop ();
        foreach (var key in tabs.get_keys ()) {
            close_console (key);
        }
        foreach (var key in node_tabs.get_keys ()) {
            close_node (key);
        }
        save_layout ();
    }

    private void quit () {
        shutdown ();
        destroy ();
        Ui.quit ();
    }
}

}
