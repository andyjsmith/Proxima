/* Per-VM settings.
 *
 * Hardware / Options / Proxmox Manager. The last holds the settings this
 * client owns, in two groups: what lives in the guest's notes on the server
 * (every machine sees it) and what belongs to this machine only. The status
 * bar's helpers never write here: an experiment is not a decision. Nothing
 * is written until Apply or Save. */

namespace Proxima {

public class VMSettingsDialog : Gtk.Dialog {
    public const int RESPONSE_APPLY = 1;
    public const int VGA_MEMORY_MIN = 4;
    public const int VGA_MEMORY_MAX = 512;

    // Display adapters, and what Proxmox calls them. An absent 'vga' is std.
    private const Theme.Choice[] VGA_CHOICES = {
        { "default", "Default  -  Standard VGA" },
        { "qxl", "SPICE (QXL)" },
        // Extra QXL devices, which is how a Windows guest gets more than one
        // monitor; plain qxl already carries four heads for Linux.
        { "qxl2", "SPICE (QXL)  -  2 displays" },
        { "qxl3", "SPICE (QXL)  -  3 displays" },
        { "qxl4", "SPICE (QXL)  -  4 displays" },
        { "virtio", "VirtIO-GPU" },
        { "virtio-gl", "VirGL (VirtIO-GPU, 3D)" },
        { "std", "Standard VGA" },
        { "vmware", "VMware compatible" },
        { "cirrus", "Cirrus  -  legacy guests only" },
        { "serial0", "Serial terminal 0" },
        { "none", "None" },
    };
    private const Theme.Choice[] NIC_MODEL_CHOICES = {
        { "virtio", "VirtIO (paravirtualised)" },
        { "e1000", "Intel E1000" },
        { "e1000e", "Intel E1000E" },
        { "rtl8139", "Realtek RTL8139" },
        { "vmxnet3", "VMware vmxnet3" },
    };
    // Keys Proxmox cannot change under a running guest without parking them
    // as "pending". Refused here instead.
    private const string[] NEEDS_STOPPED = { "cores", "sockets", "memory", "balloon", "vga", "agent", "cpu" };
    // spice-gtk's clipboard switch covers both directions at once.
    private const Theme.Choice[] CLIPBOARD_CHOICES = {
        { "enabled", "Enabled  -  shared both ways" },
        { "disabled", "Disabled" },
    };
    private const Theme.Choice[] ENABLED_FIRST = {
        { "enabled", "Enabled" },
        { "disabled", "Disabled" },
    };
    // Off unless asked for; the default reads first.
    private const Theme.Choice[] DISABLED_FIRST = {
        { "disabled", "Disabled" },
        { "enabled", "Enabled" },
    };
    private const Theme.Choice[] PROTOCOL_CHOICES = {
        { "default", "Default  -  SPICE when the display supports it" },
        { "vnc", "VNC only" },
    };
    // "Default" is already serial for a container; "serial" pins it there
    // against the global always-use-VNC preference.
    private const Theme.Choice[] CONTAINER_PROTOCOL_CHOICES = {
        { "default", "Default  -  the serial console" },
        { "serial", "Serial only" },
        { "vnc", "VNC only" },
    };

    private class NetEntry {
        public string slot;
        public Devices.Pair[] pairs;
        public bool is_new;
        public Gtk.ComboBoxText? bridge_widget;
        public Gtk.Entry? mtu_widget;

        public NetEntry (string slot, Devices.Pair[] pairs, bool is_new) {
            this.slot = slot;
            this.pairs = pairs;
            this.is_new = is_new;
        }
    }

    /* The server half, after a successful save. */
    public signal void saved_settings (HashTable<string, string> settings);
    /* The local half, when it changed: hand it to this machine's settings. */
    public signal void saved_local (JsonValue values);

    private ProxmoxApi api;
    private Guest guest;
    private bool loading = true;
    private bool saving;
    private bool alive = true;
    private Gtk.Widget apply_button;
    private Gtk.Widget save_button;
    private Gtk.Label message;

    // The server's settings, so Apply knows if there is anything to send.
    private HashTable<string, string> saved;
    private HashTable<string, string> values;
    private JsonValue local_saved;
    private JsonValue local_values;

    // The config as read, the keys edited since, and the digest that lets
    // Proxmox refuse the write if somebody else got there first.
    private JsonValue config;
    private string? digest;
    private HashTable<string, string> edits = new HashTable<string, string> (str_hash, str_equal);
    private bool running;
    private GenericArray<NetEntry> nets;
    private string[] bridges = {};
    // The server's Proxmox VE version once /version answers. Until then it
    // reads as 0.0.0, which keeps options needing a newer server switched
    // off rather than written blind.
    private Devices.PveVersion version = Devices.PveVersion.parse (null);
    private Gtk.CheckButton? nested;
    private Gtk.CheckButton? freeze;

    private Devices.Pair[] vga_pairs;
    private Gtk.ComboBoxText vga_combo;
    private Gtk.Entry vga_memory;
    private Gtk.Box net_box;
    private Gtk.FileChooserButton folder_button;
    private Gtk.CheckButton folder_ro;

    public VMSettingsDialog (Gtk.Window? parent, ProxmoxApi api, Guest guest, JsonValue? local = null) {
        Object (title: "Settings - %s".printf (guest.label), transient_for: parent, modal: true, use_header_bar: 0);
        this.api = api;
        this.guest = guest;
        set_default_size (620, 520);
        add_button ("Cancel", Gtk.ResponseType.CANCEL);
        apply_button = add_button ("Apply", RESPONSE_APPLY);
        save_button = add_button ("Save", Gtk.ResponseType.OK);
        save_button.get_style_context ().add_class ("suggested-action");
        set_default_response (Gtk.ResponseType.OK);

        saved = copy_table (guest.settings);
        if (!guest.settings_loaded || saved.size () == 0) {
            saved = Notes.normalise_settings (null);
            guest.settings.foreach ((key, value) => saved.insert (key, value));
        }
        values = copy_table (saved);

        // A switch never set on this machine falls back to what the notes
        // said before it moved off the server.
        var stored_local = local != null && local.is_object ? local : JsonValue.new_object ();
        local_saved = JsonValue.new_object ();
        var switches = Config.local_switch_defaults ();
        foreach (var name in switches.keys ()) {
            var chosen = stored_local.get_str (name);
            if (chosen == "") {
                chosen = saved.lookup (name) ?? "";
            }
            if (chosen == "") {
                chosen = switches.get_str (name);
            }
            local_saved.set (name, JsonValue.from_string (chosen));
        }
        // Values rather than switches: these never lived on the server.
        var value_defaults = Config.local_value_defaults ();
        foreach (var name in value_defaults.keys ()) {
            var value = stored_local.get (name);
            local_saved.set (name, (value == null || value.is_null ? value_defaults.get (name) : value).deep_copy ());
        }
        local_values = local_saved.deep_copy ();

        config = guest.config != null && guest.config.is_object ? guest.config.deep_copy () : JsonValue.new_object ();
        digest = config.get_str ("digest");
        running = guest.running;
        nets = load_nets ();

        var notebook = new Gtk.Notebook ();
        notebook.border_width = 8;
        notebook.append_page (hardware_page (), new Gtk.Label ("Hardware"));
        notebook.append_page (options_page (), new Gtk.Label ("Options"));
        notebook.append_page (manager_page (), new Gtk.Label ("Proxmox Manager"));
        var content = get_content_area ();
        content.pack_start (notebook, true, true, 0);

        message = new Gtk.Label (null);
        message.xalign = 0;
        message.get_style_context ().add_class ("dim");
        message.wrap = true;
        message.margin_start = 12;
        message.margin_end = 12;
        message.margin_bottom = 6;
        content.pack_start (message, false, false, 0);

        loading = false;
        sync_buttons ();
        Theme.decorate (this);
        show_all ();
        response.connect (on_response);
        // The bridge lookup can land after the dialog is gone.
        destroy.connect (() => alive = false);
    }

    private static HashTable<string, string> copy_table (HashTable<string, string> source) {
        var copy = new HashTable<string, string> (str_hash, str_equal);
        source.foreach ((key, value) => copy.insert (key, value));
        return copy;
    }

    private static bool same_table (HashTable<string, string> a, HashTable<string, string> b) {
        if (a.size () != b.size ()) {
            return false;
        }
        var same = true;
        a.foreach ((key, value) => {
            if (b.lookup (key) != value) {
                same = false;
            }
        });
        return same;
    }

    private string cfg (string key, string fallback = "") {
        var value = config.get (key);
        return value == null || value.is_null ? fallback : value.as_string (fallback);
    }

    // -- pages -----------------------------------------------------------

    private static Gtk.Grid page () {
        var grid = new Gtk.Grid ();
        grid.row_spacing = 8;
        grid.column_spacing = 12;
        grid.border_width = 12;
        return grid;
    }

    private static Gtk.Label heading (string text, int top = 8) {
        var label = new Gtk.Label (null);
        label.xalign = 0;
        label.set_markup ("<b>%s</b>".printf (Markup.escape_text (text)));
        label.margin_top = top;
        return label;
    }

    private static Gtk.Label dim_note (string text) {
        var label = new Gtk.Label (text);
        label.xalign = 0;
        label.wrap = true;
        label.get_style_context ().add_class ("dim");
        return label;
    }

    private static Gtk.Widget scrolled (Gtk.Widget child) {
        var scroll = new Gtk.ScrolledWindow (null, null);
        scroll.set_policy (Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC);
        scroll.add (child);
        return scroll;
    }

    // -- hardware --------------------------------------------------------

    private int64 config_int (string key, int64 fallback) {
        int64 parsed;
        if (int64.try_parse (cfg (key, fallback.to_string ()).strip (), out parsed, null, 10)) {
            return parsed;
        }
        return fallback;
    }

    /* Disable a field the guest is not currently able to accept. */
    private void gate (Gtk.Widget widget, string key, bool live) {
        if (live || !running || !(key in NEEDS_STOPPED)) {
            return;
        }
        widget.sensitive = false;
        widget.tooltip_text = "Stop the VM to change this. Proxmox would otherwise hold it as a pending change "
                              + "until the next boot.";
    }

    private Gtk.SpinButton spin (Gtk.Grid grid, int row, string label, string key, double lower, double upper,
                                 int64 fallback, string? tooltip = null) {
        grid.attach (Dialogs.key_label (label), 0, row, 1, 1);
        var original = config_int (key, fallback);
        var adjustment = new Gtk.Adjustment ((double) original, lower, upper, 1, 8, 0);
        var widget = new Gtk.SpinButton (adjustment, 1, 0);
        widget.hexpand = true;
        widget.numeric = true;
        if (tooltip != null) {
            widget.tooltip_text = tooltip;
        }
        gate (widget, key, false);
        widget.value_changed.connect (() => {
            edit (key, ((int64) widget.value).to_string (), original.to_string ());
        });
        grid.attach (widget, 1, row, 1, 1);
        return widget;
    }

    private Gtk.Widget hardware_page () {
        var grid = page ();
        int row = 0;
        if (running) {
            var warning = new Gtk.Label (null);
            warning.xalign = 0;
            warning.wrap = true;
            warning.set_markup ("<span foreground='#e0913a'>The VM is running. Processors, memory and display "
                                + "can only be changed while it is stopped.</span>");
            grid.attach (warning, 0, row++, 2, 1);
        }

        grid.attach (heading ("Processors"), 0, row++, 2, 1);
        spin (grid, row++, "Sockets", "sockets", 1, 4, 1);
        spin (grid, row++, "Cores per socket", "cores", 1, 128, 1);
        nested = new Gtk.CheckButton.with_label ("Nested virtualization");
        nested.active = Devices.cpu_flag (cfg ("cpu"), Devices.NESTED_VIRT_FLAG) == 1;
        nested.toggled.connect (() => {
            if (loading) {
                return;
            }
            edit ("cpu", Devices.set_cpu_flag (cpu_line (), Devices.NESTED_VIRT_FLAG, nested.active ? 1 : -1),
                  cfg ("cpu"));
        });
        grid.attach (nested, 1, row++, 1, 1);
        sync_nested ();

        grid.attach (heading ("Memory"), 0, row++, 2, 1);
        Forms.memory (spin (grid, row++, "Memory (MiB)", "memory", 16, 4194304, 512));
        Forms.memory (spin (grid, row++, "Minimum (MiB)", "balloon", 0, 4194304, 0,
                            "Ballooning floor. 0 turns the balloon driver off, so the guest keeps all of its "
                            + "memory. Sizes such as 2G are converted to MiB."));

        grid.attach (heading ("Display"), 0, row++, 2, 1);
        grid.attach (Dialogs.key_label ("Graphics card"), 0, row, 1, 1);
        vga_pairs = Devices.parse_pairs (cfg ("vga"));
        Devices.Pair[] rest;
        var current = vga_type (vga_pairs, out rest);
        vga_combo = new Gtk.ComboBoxText ();
        foreach (var choice in VGA_CHOICES) {
            vga_combo.append (choice.key, choice.label);
        }
        vga_combo.active_id = current != "" ? current : "default";
        if (vga_combo.active_id == null) {
            vga_combo.append (current, "%s  (kept as configured)".printf (current));
            vga_combo.active_id = current;
        }
        vga_combo.hexpand = true;
        vga_combo.tooltip_text = "SPICE needs QXL or VirtIO-GPU. Anything else opens on VNC.\n\n"
            + "Plain QXL is already a four-monitor adapter for a guest whose driver splits it, which "
            + "spice-vdagent does on Linux. The qxl2 to qxl4 entries add QXL devices instead, which is how a "
            + "Windows guest gets more than one monitor. Give them the video memory to match.";
        gate (vga_combo, "vga", false);
        vga_combo.changed.connect (() => {
            if (loading) {
                return;
            }
            sync_vga_memory ();
            write_vga ();
        });
        grid.attach (vga_combo, 1, row++, 1, 1);

        grid.attach (Dialogs.key_label ("Memory (MiB)"), 0, row, 1, 1);
        vga_memory = new Gtk.Entry ();
        vga_memory.width_chars = 7;
        vga_memory.halign = Gtk.Align.START;
        // An entry, not a spin button: empty means "let Proxmox decide".
        vga_memory.placeholder_text = DEFAULT_VGA_MEMORY_MIB.to_string ();
        vga_memory.text = Devices.get_pair (vga_pairs, "memory", "") ?? "";
        vga_memory.tooltip_text = ("Video memory for the display, 4 to 512 MiB. Empty leaves it unset, which "
            + "Proxmox reads as %d MiB -- not enough for two 1080p displays on QXL.").printf (DEFAULT_VGA_MEMORY_MIB);
        gate (vga_memory, "vga", false);
        vga_memory.changed.connect (on_vga_memory_changed);
        grid.attach (vga_memory, 1, row++, 1, 1);
        sync_vga_memory ();

        grid.attach (heading ("Network devices"), 0, row++, 2, 1);
        net_box = new Gtk.Box (Gtk.Orientation.VERTICAL, 4);
        grid.attach (net_box, 0, row++, 2, 1);
        var add = new Gtk.Button.with_label ("Add network device");
        add.halign = Gtk.Align.START;
        add.clicked.connect (add_net);
        grid.attach (add, 0, row++, 2, 1);

        var net_note = dim_note ("");
        if (running && !Devices.network_hotplug (config)) {
            net_note.set_markup ("<span foreground='#e0913a'>This VM does not hot-plug network changes (see its "
                                 + "'hotplug' setting), so they will wait for the next boot.</span>");
        } else {
            net_note.label = "Bridge, VLAN and firewall changes apply to a running VM.";
        }
        grid.attach (net_note, 0, row, 2, 1);

        rebuild_nets ();
        load_bridges ();
        load_version ();
        return scrolled (grid);
    }

    /* The adapter type on a vga line, and the line without it. */
    private static string vga_type (Devices.Pair[] pairs, out Devices.Pair[] rest) {
        Devices.Pair[] kept = {};
        string? found = null;
        foreach (var pair in pairs) {
            if (found == null && (pair.key == null || pair.key == "type")) {
                found = pair.value;
                continue;
            }
            kept += pair;
        }
        rest = kept;
        return found ?? "";
    }

    private static string digits_of (string text) {
        var result = new StringBuilder ();
        for (int i = 0; i < text.length; i++) {
            if (text[i].isdigit ()) {
                result.append_c (text[i]);
            }
        }
        return result.str;
    }

    /* Digits only, and out of range says so on the field rather than being
     * refused by Proxmox. Empty removes memory= from the line. */
    private void on_vga_memory_changed () {
        if (loading) {
            return;
        }
        var text = vga_memory.text.strip ();
        var cleaned = digits_of (text);
        if (cleaned != text) {
            // Re-enters with the cleaned text, which does the write.
            vga_memory.text = cleaned;
            return;
        }
        if (text != "") {
            var size = int64.parse (text, 10);
            if (size < VGA_MEMORY_MIN || size > VGA_MEMORY_MAX) {
                vga_memory.set_icon_from_icon_name (Gtk.EntryIconPosition.SECONDARY, "dialog-warning-symbolic");
                vga_memory.set_icon_tooltip_text (Gtk.EntryIconPosition.SECONDARY,
                    "Proxmox accepts %d to %d MiB.".printf (VGA_MEMORY_MIN, VGA_MEMORY_MAX));
                return;
            }
        }
        vga_memory.set_icon_from_icon_name (Gtk.EntryIconPosition.SECONDARY, null);
        write_vga ();
    }

    /* Grey the memory field out for adapters that have none -- but never
     * re-enable one gated because the VM is running. */
    private void sync_vga_memory () {
        if (running) {
            return;
        }
        var kind = vga_combo.active_id ?? "";
        vga_memory.sensitive = kind != "none" && kind != "serial0";
    }

    /* Compose the vga line from the two fields, keeping everything else. */
    private void write_vga () {
        var chosen = vga_combo.active_id ?? "";
        if (chosen == "default") {
            chosen = "";
        }
        Devices.Pair[] rest;
        vga_type (vga_pairs, out rest);
        var memory = vga_memory.text.strip ();
        if (!vga_memory.sensitive) {
            memory = "";
        }
        rest = Devices.set_pair (rest, "memory", memory != "" ? memory : null);
        Devices.Pair[] pairs = {};
        if (chosen != "") {
            pairs += new Devices.Pair (null, chosen);
        }
        foreach (var pair in rest) {
            pairs += pair;
        }
        edit ("vga", Devices.render_pairs (pairs), cfg ("vga"));
    }

    // -- network devices -------------------------------------------------

    private GenericArray<NetEntry> load_nets () {
        var rows = new GenericArray<NetEntry> ();
        foreach (var slot in Devices.nic_slots (config)) {
            rows.add (new NetEntry (slot, Devices.parse_pairs (cfg (slot)), false));
        }
        return rows;
    }

    private void rebuild_nets () {
        foreach (var child in net_box.get_children ()) {
            net_box.remove (child);
        }
        foreach (var entry in nets.data) {
            net_box.pack_start (net_row (entry), false, false, 0);
        }
        if (nets.length == 0) {
            net_box.pack_start (dim_note ("No network devices."), false, false, 0);
        }
        net_box.show_all ();
    }

    private Gtk.Widget net_row (NetEntry entry) {
        var box = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6);
        string model, mac;
        Devices.nic_model (entry.pairs, out model, out mac);

        var name = new Gtk.Label (null);
        name.xalign = 0;
        name.set_markup ("<b>%s</b>".printf (Markup.escape_text (entry.slot != "" ? entry.slot : "new")));
        name.width_chars = 5;
        box.pack_start (name, false, false, 0);

        var model_combo = new Gtk.ComboBoxText ();
        var known = false;
        foreach (var choice in NIC_MODEL_CHOICES) {
            model_combo.append (choice.key, choice.key);
            if (choice.key == model) {
                known = true;
            }
        }
        model_combo.tooltip_text = "VirtIO is paravirtualised; the rest emulate real cards for guests without its driver";
        if (model != null && model != "" && !known) {
            model_combo.append (model, model);
        }
        model_combo.active_id = model != null && model != "" ? model : "virtio";
        model_combo.changed.connect (() => {
            if (loading || model_combo.active_id == null) {
                return;
            }
            var chosen = model_combo.active_id;
            string old_model, old_mac;
            Devices.nic_model (entry.pairs, out old_model, out old_mac);
            if (chosen == old_model) {
                return;
            }
            // Replace the model token in place, keeping the MAC with it.
            Devices.Pair[] pairs = {};
            foreach (var pair in entry.pairs) {
                if (pair.key == old_model || (pair.key == null && pair.value == old_model)) {
                    pairs += new Devices.Pair (chosen, old_mac ?? "");
                } else {
                    pairs += pair;
                }
            }
            entry.pairs = pairs;
            sync_net_mtu (entry);
            sync_buttons ();
        });
        box.pack_start (model_combo, false, false, 0);

        // Editable: a bridge the node did not list must still be usable.
        var bridge = new Gtk.ComboBoxText.with_entry ();
        var bridge_entry = (Gtk.Entry) bridge.get_child ();
        bridge_entry.width_chars = 9;
        // Filled here too, so a row built after the lookup is not born with
        // an empty (and so insensitive-looking) dropdown.
        fill_bridges (bridge, Devices.get_pair (entry.pairs, "bridge", "") ?? "");
        bridge_entry.changed.connect (() => {
            if (loading) {
                return;
            }
            var value = bridge_entry.text.strip ();
            entry.pairs = Devices.set_pair (entry.pairs, "bridge", value != "" ? value : null);
            sync_buttons ();
        });
        entry.bridge_widget = bridge;
        box.pack_start (bridge, false, false, 0);

        var vlan = new Gtk.Entry ();
        vlan.width_chars = 5;
        vlan.placeholder_text = "VLAN";
        vlan.text = Devices.get_pair (entry.pairs, "tag", "") ?? "";
        vlan.tooltip_text = "VLAN tag, or empty for untagged";
        vlan.changed.connect (() => {
            if (loading) {
                return;
            }
            var text = vlan.text.strip ();
            var cleaned = digits_of (text);
            if (cleaned != text) {
                vlan.text = cleaned;
                return;
            }
            entry.pairs = Devices.set_pair (entry.pairs, "tag", text != "" ? text : null);
            sync_buttons ();
        });
        box.pack_start (vlan, false, false, 0);

        var firewall = new Gtk.CheckButton.with_label ("Firewall");
        firewall.active = (Devices.get_pair (entry.pairs, "firewall", "0") ?? "0") == "1";
        firewall.toggled.connect (() => {
            if (loading) {
                return;
            }
            entry.pairs = Devices.set_pair (entry.pairs, "firewall", firewall.active ? "1" : "0");
            sync_buttons ();
        });
        box.pack_start (firewall, false, false, 0);

        var connected = new Gtk.CheckButton.with_label ("Connected");
        connected.active = Devices.nic_connected (entry.pairs);
        connected.tooltip_text = "Untick to unplug the virtual cable. The device stays in the guest; it just "
                                 + "sees no link.";
        connected.toggled.connect (() => {
            if (loading) {
                return;
            }
            entry.pairs = Devices.set_nic_connected (entry.pairs, connected.active);
            sync_buttons ();
        });
        box.pack_start (connected, false, false, 0);

        var mtu = new Gtk.Entry ();
        mtu.width_chars = 5;
        mtu.max_length = 5;
        mtu.placeholder_text = "MTU";
        mtu.text = Devices.get_pair (entry.pairs, "mtu", "") ?? "";
        mtu.tooltip_text = "VirtIO only. Empty takes the bridge's MTU on Proxmox VE 9 and later (1500 before "
                           + "that); 1 always means the bridge's MTU.";
        mtu.changed.connect (() => {
            if (loading) {
                return;
            }
            var text = mtu.text.strip ();
            var digits = new StringBuilder ();
            for (int i = 0; i < text.length; i++) {
                if (text[i].isdigit ()) {
                    digits.append_c (text[i]);
                }
            }
            if (digits.str != text) {
                mtu.text = digits.str;
                return;
            }
            if (!Devices.valid_nic_mtu (text)) {
                mtu.set_icon_from_icon_name (Gtk.EntryIconPosition.SECONDARY, "dialog-warning-symbolic");
                mtu.set_icon_tooltip_text (Gtk.EntryIconPosition.SECONDARY,
                                           "Proxmox accepts 1 (the bridge's MTU) or %d to %d.".printf (
                                               Devices.NIC_MTU_MIN, Devices.NIC_MTU_MAX));
                return;
            }
            mtu.set_icon_from_icon_name (Gtk.EntryIconPosition.SECONDARY, null);
            entry.pairs = Devices.set_pair (entry.pairs, "mtu", text != "" ? text : null);
            sync_buttons ();
        });
        entry.mtu_widget = mtu;
        sync_net_mtu (entry);
        box.pack_start (mtu, false, false, 0);

        var address = new Gtk.Entry ();
        address.width_chars = 17;
        address.max_length = 17;
        address.placeholder_text = "MAC";
        address.text = mac ?? "";
        address.tooltip_text = "MAC address, as AA:BB:CC:DD:EE:FF. Changing it changes what the guest OS sees, "
                               + "which can move its network configuration to a new interface.";
        // Taken only once it is a whole address, so a half-typed one never
        // makes the dialog dirty.
        address.changed.connect (() => {
            if (loading) {
                return;
            }
            var text = address.text.strip ();
            if (Devices.valid_mac (text)) {
                address.set_icon_from_icon_name (Gtk.EntryIconPosition.SECONDARY, null);
                entry.pairs = Devices.set_nic_mac (entry.pairs, text.up ());
                sync_buttons ();
                return;
            }
            address.set_icon_from_icon_name (Gtk.EntryIconPosition.SECONDARY, "dialog-warning-symbolic");
            address.set_icon_tooltip_text (Gtk.EntryIconPosition.SECONDARY,
                                           "Not a complete MAC address (AA:BB:CC:DD:EE:FF)");
        });
        box.pack_start (address, false, false, 0);

        var remove = new Gtk.Button ();
        remove.relief = Gtk.ReliefStyle.NONE;
        remove.add (new Gtk.Image.from_icon_name ("list-remove-symbolic", Gtk.IconSize.MENU));
        remove.tooltip_text = "Remove this network device";
        remove.clicked.connect (() => {
            nets.remove (entry);
            rebuild_nets ();
            sync_buttons ();
        });
        box.pack_end (remove, false, false, 0);
        return box;
    }

    private void add_net () {
        string[] taken = {};
        foreach (var entry in nets.data) {
            if (entry.slot != "") {
                taken += entry.slot;
            }
        }
        var slot = Devices.free_nic_slot (config, taken);
        if (slot == null) {
            message.label = "All 32 network slots are in use.";
            return;
        }
        var bridge = bridges.length > 0 ? bridges[0] : "vmbr0";
        nets.add (new NetEntry (slot, Devices.parse_pairs (Devices.new_nic (bridge)), true));
        rebuild_nets ();
        sync_buttons ();
    }

    /* Only VirtIO has an MTU to set; other models grey the field. */
    private static void sync_net_mtu (NetEntry entry) {
        if (entry.mtu_widget == null) {
            return;
        }
        string model, mac;
        Devices.nic_model (entry.pairs, out model, out mac);
        entry.mtu_widget.sensitive = model == "" || model == "virtio";
    }

    /* Which Proxmox VE the server runs, without blocking. */
    private void load_version () {
        new Thread<bool> ("pve-version", () => {
            var found = Devices.PveVersion.parse (null);
            try {
                found = Devices.PveVersion.from_json (api.version ());
            } catch (Error e) {
            }
            Idle.add (() => {
                if (alive) {
                    version = found;
                    sync_nested ();
                    sync_freeze ();
                }
                return false;
            });
            return true;
        });
    }

    private string cpu_line () {
        return edits.lookup ("cpu") ?? cfg ("cpu");
    }

    /* nested-virt arrived in Proxmox VE 9.1 and is vendor specific, so a
     * generic model such as the default x86-64-v2-AES cannot take it. A flag
     * already set stays editable, so it can always be removed. */
    private void sync_nested () {
        if (nested == null) {
            return;
        }
        var line = cfg ("cpu");
        var model = Devices.cpu_model (line);
        var already = Devices.cpu_flag (line, Devices.NESTED_VIRT_FLAG) >= 0;
        if (running) {
            gate (nested, "cpu", false);
            return;
        }
        if (!already && !version.at_least (9, 1)) {
            nested.sensitive = false;
            nested.tooltip_text = "Needs Proxmox VE 9.1 or later.";
            return;
        }
        if (!already && !Devices.nested_virt_applies (model)) {
            nested.sensitive = false;
            nested.tooltip_text = "Not available on the generic %s CPU type. Choose a vendor model such as "
                                  .printf (model) + "'host' in the Proxmox web UI first.";
            return;
        }
        nested.sensitive = true;
        nested.tooltip_text = "Lets the guest run its own virtual machines, for nested hypervisors and Windows "
                              + "virtualization-based security.";
    }

    private void load_bridges () {
        var node = guest.node;
        new Thread<bool> ("bridges-" + node, () => {
            string[] names = {};
            try {
                names = api.node_bridges (node);
            } catch (Error e) {
            }
            Idle.add (() => { apply_bridges (names); return false; });
            return true;
        });
    }

    /* remove_all() clears the entry too, so the current value goes back. */
    private void fill_bridges (Gtk.ComboBoxText widget, string current) {
        var was_loading = loading;
        loading = true;
        widget.remove_all ();
        foreach (var name in bridges) {
            widget.append_text (name);
        }
        ((Gtk.Entry) widget.get_child ()).text = current;
        loading = was_loading;
    }

    private void apply_bridges (string[] names) {
        if (!alive) {
            return;
        }
        bridges = names;
        foreach (var entry in nets.data) {
            if (entry.bridge_widget != null) {
                fill_bridges (entry.bridge_widget, ((Gtk.Entry) entry.bridge_widget.get_child ()).text);
            }
        }
    }

    // -- options ---------------------------------------------------------

    private delegate bool Truth (string raw);
    private delegate string Encoder (bool active);

    private void flag (Gtk.Grid grid, int row, string label, string key, string tooltip,
                       Truth? truth = null, Encoder? encode = null, bool live = true) {
        var check = new Gtk.CheckButton.with_label (label);
        var raw = cfg (key, "0").strip ();
        check.active = truth != null ? truth (raw) : !(raw in new string[] { "0", "", "none" });
        check.tooltip_text = tooltip;
        gate (check, key, live);
        check.toggled.connect (() => {
            var written = encode != null ? encode (check.active) : (check.active ? "1" : "0");
            edit (key, written, raw);
        });
        grid.attach (check, 0, row, 2, 1);
    }

    /* The agent line with only its enabled flag changed: it can also carry
     * fstrim_cloned_disks and the agent type. */
    private string encode_agent (bool active) {
        var pairs = Devices.parse_pairs (agent_line ());
        var bare = pairs.length <= 1;
        foreach (var pair in pairs) {
            if (pair.key != null) {
                bare = false;
            }
        }
        sync_freeze (active ? 1 : 0);
        if (bare) {
            return active ? "1" : "0";
        }
        // "1,freeze-fs=0" carries enabled positionally; setting the key as
        // well would give the line two enabled values.
        if (pairs[0].key == null) {
            pairs[0] = new Devices.Pair ("enabled", pairs[0].value);
        }
        return Devices.render_pairs (Devices.set_pair (pairs, "enabled", active ? "1" : "0"));
    }

    /* The agent line as it stands, edits included. */
    private string agent_line () {
        return edits.lookup ("agent") ?? cfg ("agent");
    }

    /* agent_on: 1 or 0 from the agent box being toggled, -1 to read it. */
    private void sync_freeze (int agent_on = -1) {
        if (freeze == null) {
            return;
        }
        var on = agent_on >= 0 ? agent_on == 1 : Devices.agent_enabled (agent_line ());
        var line = cfg ("agent");
        var known = false;
        foreach (var key in Devices.AGENT_FREEZE_KEYS) {
            if (key in line) {
                known = true;
            }
        }
        if (running) {
            gate (freeze, "agent", false);
            return;
        }
        if (!known && !version.at_least (8, 1)) {
            freeze.sensitive = false;
            freeze.tooltip_text = "Needs Proxmox VE 8.1 or later.";
            return;
        }
        freeze.sensitive = on;
        freeze.tooltip_text = "Have the guest agent freeze and thaw the guest's filesystems around backups, "
                              + "snapshots, clones and replication, so the copy is consistent. Turn off for "
                              + "guests whose agent hangs on freeze.";
    }

    private Gtk.Widget options_page () {
        var grid = page ();
        flag (grid, 0, "Start at boot", "onboot", "Start this VM when the node boots.");
        flag (grid, 1, "QEMU Guest Agent", "agent",
              "Lets Proxmox read the guest's IP addresses, run commands in it and shut it down cleanly. The "
              + "agent must also be installed inside the guest.",
              (raw) => Devices.agent_enabled (raw), encode_agent, false);
        freeze = new Gtk.CheckButton.with_label ("Freeze filesystems for backups and snapshots");
        freeze.margin_start = 24;
        freeze.active = Devices.agent_freeze (cfg ("agent"));
        freeze.toggled.connect (() => {
            if (loading) {
                return;
            }
            edit ("agent", Devices.set_agent_freeze (agent_line (), freeze.active, version), cfg ("agent"));
        });
        grid.attach (freeze, 0, 2, 2, 1);
        sync_freeze ();
        flag (grid, 3, "Protection", "protection", "Refuse to delete this VM or its disks.");
        var note = dim_note ("Start at boot and protection apply straight away. The guest agent setting is "
                             + "part of the VM's hardware, so it needs the VM stopped.");
        note.margin_top = 8;
        grid.attach (note, 0, 4, 2, 1);
        return grid;
    }

    // -- edits -----------------------------------------------------------

    /* Record a config change, or drop it when it matches the server. */
    private void edit (string key, string value, string original) {
        if (loading) {
            return;
        }
        if (value == original) {
            edits.remove (key);
        } else {
            edits.insert (key, value);
        }
        sync_buttons ();
    }

    /* (changes, deletes) for the guest config, networks included. */
    private HashTable<string, string> config_edits (out string[] deletes) {
        var changes = copy_table (edits);
        string[] removed = {};
        var listed = new GenericSet<string> (str_hash, str_equal);
        foreach (var entry in nets.data) {
            if (entry.slot != "") {
                listed.add (entry.slot);
            }
        }
        foreach (var slot in Devices.nic_slots (config)) {
            if (!listed.contains (slot)) {
                removed += slot;
            }
        }
        deletes = removed;
        foreach (var entry in nets.data) {
            var rendered = Devices.render_pairs (entry.pairs);
            if (entry.is_new || rendered != cfg (entry.slot)) {
                changes.insert (entry.slot, rendered);
            }
        }
        return changes;
    }

    // -- Proxmox Manager -------------------------------------------------

    /* Two groups, because these are kept in two places: the guest's notes,
     * and this machine, where it cannot mute somebody else's speakers. */
    private Gtk.Widget manager_page () {
        var grid = page ();
        var container = guest.is_container;
        int row = 0;

        row = group (grid, row, "On the server", "Stored in this guest's notes, so every machine sees them.");
        combo (grid, row++, "Clipboard", CLIPBOARD_CHOICES, "clipboard",
               "Share the clipboard between the host and the guest. Needs a SPICE console and spice-vdagent "
               + "running in the guest.", !container);
        combo (grid, row++, "File drag and drop", ENABLED_FIRST, "file_transfer",
               "Accept files dragged onto the console and send them to the guest. Needs a SPICE console and "
               + "spice-vdagent running in the guest, which is what writes the file.", !container);
        combo (grid, row++, "Folder sharing", DISABLED_FIRST, "folder_sharing",
               "Whether this guest may be given a folder from the machine connecting to it. Needs a webdav "
               + "spiceport on the VM and spice-webdavd running in the guest. Which folder is chosen below, per "
               + "machine.", !container);
        combo (grid, row++, "Protocol", container ? CONTAINER_PROTOCOL_CHOICES : PROTOCOL_CHOICES, "protocol",
               container
                   ? "Which console to open. Serial is a real text terminal; VNC is a picture of one, and worth "
                     + "setting for a container whose serial console misbehaves."
                   : "Which console protocol to open. VNC only is worth setting for a guest whose SPICE display "
                     + "misbehaves.");

        row = group (grid, row, "This computer only",
                     "Kept in this machine's settings. Each of these is about hardware you are sitting in front "
                     + "of, so another machine opening the same guest is unaffected.");
        combo (grid, row++, "Audio", ENABLED_FIRST, "audio",
               "Play the guest's sound on this machine. Needs a SPICE console and a SPICE audio device on the VM.",
               !container, true);
        combo (grid, row++, "Microphone", DISABLED_FIRST, "microphone",
               "Let the guest hear this machine's microphone, over SPICE's record channel. Needs a SPICE console "
               + "and an audio device on the VM whose codec has an input, which device=ich9-intel-hda,driver=spice "
               + "has.", !container, true);
        combo (grid, row++, "Smartcard", DISABLED_FIRST, "smartcard",
               "Offer this machine's smartcard reader to the guest. Needs a SPICE console, a reader here, and a "
               + "CCID device on the VM -- which Proxmox does not add by default.", !container, true);
        row = folder_row (grid, row, !container);

        var text = "The clipboard, file drag and drop, audio, microphone and smartcard buttons in the status bar, "
                   + "and Reopen Console with VNC, only change the console in front of you for as long as it is "
                   + "open. They never change what is set here.";
        if (container) {
            text = "Containers have no SPICE console, so clipboard, audio and the microphone do not apply to "
                   + "them.\n\n" + text;
        }
        var note = dim_note (text);
        note.margin_top = 8;
        grid.attach (note, 0, row, 2, 1);
        return grid;
    }

    /* A path, not a switch, which is why it is local: the same string on
     * another machine is a different directory, or nothing. */
    private int folder_row (Gtk.Grid grid, int row, bool sensitive) {
        grid.attach (Dialogs.key_label ("Shared folder"), 0, row, 1, 1);
        var box = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6);
        folder_button = new Gtk.FileChooserButton ("Folder to share with this guest",
                                                   Gtk.FileChooserAction.SELECT_FOLDER);
        folder_button.hexpand = true;
        var current = local_values.get_str ("shared_folder");
        if (current != "") {
            folder_button.set_filename (current);
        }
        folder_button.file_set.connect (() => {
            if (loading) {
                return;
            }
            local_values.set ("shared_folder", JsonValue.from_string (folder_button.get_filename () ?? ""));
            sync_buttons ();
        });
        box.pack_start (folder_button, true, true, 0);

        var clear = new Gtk.Button.with_label ("Clear");
        clear.tooltip_text = "Share no folder with this guest";
        clear.clicked.connect (() => {
            folder_button.unselect_all ();
            local_values.set ("shared_folder", JsonValue.from_string (""));
            sync_buttons ();
        });
        box.pack_start (clear, false, false, 0);

        folder_ro = new Gtk.CheckButton.with_label ("Read only");
        folder_ro.active = local_values.get_bool ("shared_folder_ro", true);
        folder_ro.tooltip_text = "Leave this on unless the guest needs to write into the folder";
        folder_ro.toggled.connect (() => {
            if (loading) {
                return;
            }
            local_values.set ("shared_folder_ro", JsonValue.from_bool (folder_ro.active));
            sync_buttons ();
        });
        box.pack_start (folder_ro, false, false, 0);

        folder_button.sensitive = sensitive;
        clear.sensitive = sensitive;
        folder_ro.sensitive = sensitive;
        grid.attach (box, 1, row, 1, 1);
        return row + 1;
    }

    /* A heading and its one-line reason. Returns the next free row. */
    private int group (Gtk.Grid grid, int row, string title, string explanation) {
        grid.attach (heading (title, row == 0 ? 0 : 14), 0, row, 2, 1);
        var note = dim_note (explanation);
        note.margin_bottom = 4;
        grid.attach (note, 0, row + 1, 2, 1);
        return row + 2;
    }

    private void combo (Gtk.Grid grid, int row, string label, Theme.Choice[] choices, string name,
                        string? tooltip = null, bool sensitive = true, bool local = false) {
        grid.attach (Dialogs.key_label (label), 0, row, 1, 1);
        var current = local ? local_values.get_str (name) : (values.lookup (name) ?? "");
        var widget = new Gtk.ComboBoxText ();
        foreach (var choice in choices) {
            widget.append (choice.key, choice.label);
        }
        widget.active_id = current;
        if (widget.active_id == null) {
            // A value this build does not know: shown, not rewritten.
            widget.append (current, "%s  (not supported here)".printf (current));
            widget.active_id = current;
        }
        widget.hexpand = true;
        widget.sensitive = sensitive;
        if (tooltip != null) {
            widget.tooltip_text = tooltip;
        }
        widget.changed.connect (() => {
            if (loading || widget.active_id == null) {
                return;
            }
            if (local) {
                local_values.set (name, JsonValue.from_string (widget.active_id));
            } else {
                values.insert (name, widget.active_id);
            }
            sync_buttons ();
        });
        grid.attach (widget, 1, row, 1, 1);
    }

    // -- state -----------------------------------------------------------

    private bool local_dirty () {
        return local_values.write (true) != local_saved.write (true);
    }

    public bool dirty {
        get {
            if (!same_table (values, saved) || local_dirty ()) {
                return true;
            }
            string[] deletes;
            var changes = config_edits (out deletes);
            return changes.size () > 0 || deletes.length > 0;
        }
    }

    private void sync_buttons () {
        if (loading) {
            return;
        }
        apply_button.sensitive = dirty && !saving;
        save_button.sensitive = !saving;
    }

    // -- saving ----------------------------------------------------------

    private void on_response (int response_id) {
        if (response_id == RESPONSE_APPLY) {
            if (dirty && !saving) {
                save (false);
            }
            return;
        }
        if (response_id == Gtk.ResponseType.OK) {
            if (saving) {
                return;
            }
            if (dirty) {
                save (true);
            } else {
                destroy ();
            }
            return;
        }
        // Cancel, Escape or the window's close button.
        if (!saving) {
            destroy ();
        }
    }

    /* Config first: if it fails there is nothing to undo. Notes are
     * read-modify-written, never replaced: they are the user's own text. */
    private void save (bool close) {
        saving = true;
        sync_buttons ();
        message.label = "Saving...";
        var node = guest.node;
        var vmid = guest.vmid;
        var kind = guest.kind;
        var wanted = copy_table (values);
        JsonValue? local = local_dirty () ? local_values.deep_copy () : null;
        string[] deletes;
        var changes = config_edits (out deletes);
        var notes_changed = !same_table (wanted, saved);
        var config_changed = changes.size () > 0 || deletes.length > 0;
        var sent_digest = digest;

        var form = new FormData ();
        var keys = changes.get_keys ();
        keys.sort (strcmp);
        foreach (var key in keys) {
            form.add (key, changes.lookup (key));
        }

        new Thread<bool> ("vm-settings-%lld".printf (vmid), () => {
            if (config_changed) {
                try {
                    api.set_guest_config (node, vmid, form, deletes, kind, sent_digest);
                } catch (Error e) {
                    var text = e.message;
                    Idle.add (() => { save_failed (text, false); return false; });
                    return true;
                }
            }
            string? updated = null;
            if (notes_changed) {
                try {
                    var current = api.guest_notes (node, vmid, kind);
                    updated = Notes.with_settings (current, wanted);
                    api.set_guest_notes (node, vmid, updated, kind);
                } catch (Error e) {
                    var text = e.message;
                    Idle.add (() => { save_failed (text, config_changed); return false; });
                    return true;
                }
            }
            // Re-read, so the dialog's digest matches the server.
            JsonValue? fresh = null;
            try {
                fresh = api.guest_config (node, vmid, kind);
            } catch (Error e) {
                fresh = null;
            }
            Idle.add (() => { save_done (wanted, updated, fresh, close, local); return false; });
            return true;
        });
    }

    private void save_done (HashTable<string, string> wanted, string? updated, JsonValue? fresh, bool close,
                            JsonValue? local) {
        if (!alive) {
            return;
        }
        saving = false;
        saved = copy_table (wanted);
        if (local != null) {
            local_saved = local.deep_copy ();
            saved_local (local.deep_copy ());
        }
        guest.settings = copy_table (wanted);
        guest.settings_loaded = true;
        if (fresh != null && fresh.is_object && fresh.keys ().length > 0) {
            config = fresh.deep_copy ();
            digest = config.get_str ("digest");
            guest.config = fresh;
        } else if (updated != null && guest.config != null && guest.config.is_object) {
            // Keep the cached description in step with what was written.
            guest.config.set ("description", JsonValue.from_string (updated));
        }
        edits.remove_all ();
        loading = true;
        nets = load_nets ();
        rebuild_nets ();
        loading = false;
        saved_settings (copy_table (wanted));
        if (close) {
            destroy ();
            return;
        }
        message.label = "Saved.";
        sync_buttons ();
    }

    private void save_failed (string error, bool config_written) {
        saving = false;
        // Say which half landed, so nobody looks for a problem that is not there.
        var prefix = config_written
            ? "The hardware changes were saved, but the Proxmox Manager settings could not be"
            : "Could not save";
        message.set_markup ("<span foreground='#e01b24'>%s: %s</span>".printf (prefix, Markup.escape_text (error)));
        sync_buttons ();
    }
}

}
