/* A guest's firewall: whether it is on, its default policies and filters,
 * and its rules in order. The datacenter firewall must also be enabled for
 * any of it to apply, and each NIC carries its own firewall switch. */

namespace Proxima {

public class FirewallDialog : Gtk.Dialog {
    private Busy busy;
    private ProxmoxApi api;
    private Guest guest;
    private Gtk.ListStore rules;    // pos, on, type, action, macro, iface, source, dest, proto, dport, sport, comment, raw-json
    private Gtk.TreeView view;
    private Gtk.Label status;
    private string[] groups = {};

    private Gtk.Switch enable_switch;
    private Gtk.ComboBoxText policy_in;
    private Gtk.ComboBoxText policy_out;
    private Gtk.CheckButton dhcp;
    private Gtk.CheckButton ndp;
    private Gtk.CheckButton radv;
    private Gtk.CheckButton macfilter;
    private Gtk.CheckButton ipfilter;
    private Gtk.ComboBoxText log_in;
    private Gtk.ComboBoxText log_out;
    private JsonValue options = JsonValue.new_object ();
    private bool loading;

    private const string[,] LOG_LEVELS = {
        { "nolog", "No logging" }, { "emerg", "emerg" }, { "alert", "alert" }, { "crit", "crit" },
        { "err", "err" }, { "warning", "warning" }, { "notice", "notice" }, { "info", "info" }, { "debug", "debug" },
    };

    public FirewallDialog (Gtk.Window parent, ProxmoxApi api, Guest guest) {
        Object (title: "Firewall - %s".printf (guest.label), transient_for: parent, modal: true, use_header_bar: 0);
        this.api = api;
        this.guest = guest;
        set_default_size (920, 520);
        add_button ("Close", Gtk.ResponseType.CLOSE);

        var notebook = new Gtk.Notebook ();
        notebook.append_page (rules_page (), new Gtk.Label ("Rules"));
        notebook.append_page (options_page (), new Gtk.Label ("Options"));
        status = new Gtk.Label (null);
        status.xalign = 0;
        status.wrap = true;
        status.margin = 6;
        var box = get_content_area ();
        box.pack_start (notebook, true, true, 0);
        box.pack_start (status, false, false, 0);
        Theme.decorate (this);
        show_all ();
        load ();
        Background.run ("fw-groups", () => { groups = api.firewall_groups (); }, (problem) => {});
    }

    private Gtk.Widget rules_page () {
        rules = new Gtk.ListStore (13, typeof (int64), typeof (bool), typeof (string), typeof (string), typeof (string),
                                   typeof (string), typeof (string), typeof (string), typeof (string), typeof (string),
                                   typeof (string), typeof (string), typeof (string));
        view = new Gtk.TreeView.with_model (rules);
        var toggle = new Gtk.CellRendererToggle ();
        toggle.toggled.connect (toggle_rule);
        view.append_column (new Gtk.TreeViewColumn.with_attributes ("On", toggle, "active", 1));
        string[] titles = { "", "", "Direction", "Action", "Macro", "Interface", "Source", "Destination", "Protocol",
                            "Dest. port", "Source port", "Comment" };
        for (int i = 2; i < titles.length; i++) {
            var renderer = new Gtk.CellRendererText ();
            renderer.ellipsize = Pango.EllipsizeMode.END;
            var column = new Gtk.TreeViewColumn.with_attributes (titles[i], renderer, "text", i);
            column.resizable = true;
            column.expand = i == 11;
            view.append_column (column);
        }
        view.row_activated.connect (() => edit_rule ());

        var add = new Gtk.Button.with_label ("Add...");
        add.clicked.connect (() => {
            var dialog = new FirewallRuleDialog (this, null, groups);
            if (dialog.run () == Gtk.ResponseType.OK) {
                var rule = dialog.form ();
                Background.run ("fw-add", () => { api.add_firewall_rule (guest.node, guest.vmid, rule, guest.kind); },
                                after ("Add rule"));
            }
            dialog.destroy ();
        });
        var edit = new Gtk.Button.with_label ("Edit...");
        edit.clicked.connect (edit_rule);
        var up = new Gtk.Button.from_icon_name ("go-up-symbolic", Gtk.IconSize.BUTTON);
        up.tooltip_text = "Move up: rules are checked from the top";
        up.clicked.connect (() => move_rule (-1));
        var down = new Gtk.Button.from_icon_name ("go-down-symbolic", Gtk.IconSize.BUTTON);
        down.clicked.connect (() => move_rule (1));
        var remove = new Gtk.Button.with_label ("Remove");
        remove.get_style_context ().add_class ("destructive-action");
        remove.clicked.connect (() => {
            int64 pos;
            JsonValue? rule;
            if (!selected (out pos, out rule)) {
                return;
            }
            if (!Dialogs.confirm (this, "Remove", "Remove rule %lld?".printf (pos))) {
                return;
            }
            Background.run ("fw-del", () => { api.delete_firewall_rule (guest.node, guest.vmid, pos, guest.kind); },
                            after ("Remove rule"));
        });
        var actions = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6);
        foreach (var button in new Gtk.Widget[] { add, edit, up, down }) {
            actions.pack_start (button, false, false, 0);
        }
        actions.pack_end (remove, false, false, 0);
        var scroll = new Gtk.ScrolledWindow (null, null);
        scroll.shadow_type = Gtk.ShadowType.IN;
        scroll.add (view);
        var box = new Gtk.Box (Gtk.Orientation.VERTICAL, 6);
        box.border_width = 8;
        busy = new Busy (scroll);
        box.pack_start (busy, true, true, 0);
        box.pack_start (actions, false, false, 0);
        return box;
    }

    private Gtk.Widget options_page () {
        var grid = new FormGrid ();
        enable_switch = new Gtk.Switch ();
        enable_switch.halign = Gtk.Align.START;
        grid.add_row ("Firewall", enable_switch, "Also needs the datacenter firewall on, and Firewall ticked on the NIC");
        policy_in = Forms.choices ({ { "DROP", "DROP" }, { "REJECT", "REJECT" }, { "ACCEPT", "ACCEPT" } }, "DROP");
        grid.add_row ("Input policy", policy_in, "What happens to incoming traffic no rule matches");
        policy_out = Forms.choices ({ { "ACCEPT", "ACCEPT" }, { "DROP", "DROP" }, { "REJECT", "REJECT" } }, "ACCEPT");
        grid.add_row ("Output policy", policy_out);
        grid.add_heading ("Filters");
        dhcp = new Gtk.CheckButton.with_label ("Allow DHCP");
        grid.add_wide (dhcp);
        ndp = new Gtk.CheckButton.with_label ("Allow NDP (IPv6 neighbour discovery)");
        grid.add_wide (ndp);
        radv = new Gtk.CheckButton.with_label ("Allow router advertisements from the guest");
        grid.add_wide (radv);
        macfilter = new Gtk.CheckButton.with_label ("MAC filter");
        grid.add_wide (macfilter, "Drop traffic from MAC addresses other than the NIC's");
        ipfilter = new Gtk.CheckButton.with_label ("IP filter");
        grid.add_wide (ipfilter, "Drop traffic from addresses not in the guest's ipfilter IP set");
        grid.add_heading ("Logging");
        log_in = Forms.choices (LOG_LEVELS, "nolog");
        grid.add_row ("Incoming", log_in);
        log_out = Forms.choices (LOG_LEVELS, "nolog");
        grid.add_row ("Outgoing", log_out);
        var save = new Gtk.Button.with_label ("Apply Options");
        save.halign = Gtk.Align.START;
        save.get_style_context ().add_class ("suggested-action");
        save.clicked.connect (save_options);
        grid.add_wide (save);
        var scroll = new Gtk.ScrolledWindow (null, null);
        scroll.hscrollbar_policy = Gtk.PolicyType.NEVER;
        scroll.add (grid);
        return scroll;
    }

    private Background.Done after (string what) {
        return (problem) => {
            if (problem != null) {
                Forms.say (status, "%s failed: %s".printf (what, problem));
            } else {
                Forms.say (status, "%s: done".printf (what), false);
            }
            load ();
        };
    }

    private static bool flag (JsonValue options, string key, bool fallback) {
        var value = options.get (key);
        return value == null ? fallback : value.truthy ();
    }

    private void load () {
        JsonValue[] fresh = {};
        JsonValue? opts = null;
        busy.fetch ("firewall", () => {
            fresh = api.firewall_rules (guest.node, guest.vmid, guest.kind);
            opts = api.firewall_options (guest.node, guest.vmid, guest.kind);
        }, (problem) => {
            if (problem != null) {
                Forms.say (status, problem);
                return;
            }
            rules.clear ();
            foreach (var rule in fresh) {
                Gtk.TreeIter iter;
                rules.append (out iter);
                var type = rule.get_str ("type");
                rules.set (iter, 0, rule.get_int ("pos"), 1, rule.get ("enable") != null && rule.get ("enable").truthy (),
                           2, type == "in" ? "in" : (type == "out" ? "out" : "group"),
                           3, rule.get_str ("action"), 4, rule.get_str ("macro"), 5, rule.get_str ("iface"),
                           6, rule.get_str ("source"), 7, rule.get_str ("dest"), 8, rule.get_str ("proto"),
                           9, rule.get_str ("dport"), 10, rule.get_str ("sport"), 11, rule.get_str ("comment"),
                           12, rule.write ());
            }
            options = opts;
            loading = true;
            enable_switch.active = flag (opts, "enable", false);
            policy_in.active_id = opts.get_str ("policy_in", "DROP");
            policy_out.active_id = opts.get_str ("policy_out", "ACCEPT");
            dhcp.active = flag (opts, "dhcp", true);
            ndp.active = flag (opts, "ndp", true);
            radv.active = flag (opts, "radv", false);
            macfilter.active = flag (opts, "macfilter", true);
            ipfilter.active = flag (opts, "ipfilter", false);
            log_in.active_id = opts.get_str ("log_level_in", "nolog");
            log_out.active_id = opts.get_str ("log_level_out", "nolog");
            loading = false;
            if (!enable_switch.active && fresh.length > 0) {
                Forms.say (status, "The firewall is off for this guest, so these rules do nothing yet.", false);
            }
        });
    }

    private void save_options () {
        var data = new FormData ()
            .add_int ("enable", enable_switch.active ? 1 : 0)
            .add ("policy_in", policy_in.active_id ?? "DROP")
            .add ("policy_out", policy_out.active_id ?? "ACCEPT")
            .add_int ("dhcp", dhcp.active ? 1 : 0)
            .add_int ("ndp", ndp.active ? 1 : 0)
            .add_int ("radv", radv.active ? 1 : 0)
            .add_int ("macfilter", macfilter.active ? 1 : 0)
            .add_int ("ipfilter", ipfilter.active ? 1 : 0)
            .add ("log_level_in", log_in.active_id ?? "nolog")
            .add ("log_level_out", log_out.active_id ?? "nolog");
        var digest = options.get_str ("digest");
        if (digest != "") {
            data.add ("digest", digest);
        }
        Background.run ("fw-options", () => { api.set_firewall_options (guest.node, guest.vmid, data, guest.kind); },
                        after ("Firewall options"));
    }

    private bool selected (out int64 pos, out JsonValue? rule) {
        pos = -1;
        rule = null;
        Gtk.TreeModel model;
        Gtk.TreeIter iter;
        if (!view.get_selection ().get_selected (out model, out iter)) {
            return false;
        }
        string raw;
        model.get (iter, 0, out pos, 12, out raw);
        try {
            rule = JsonValue.parse (raw);
        } catch (Error e) {
            rule = JsonValue.new_object ();
        }
        return true;
    }

    private void edit_rule () {
        int64 pos;
        JsonValue? rule;
        if (!selected (out pos, out rule)) {
            return;
        }
        var dialog = new FirewallRuleDialog (this, rule, groups);
        if (dialog.run () == Gtk.ResponseType.OK) {
            var data = dialog.form ();
            Background.run ("fw-edit", () => { api.update_firewall_rule (guest.node, guest.vmid, pos, data, guest.kind); },
                            after ("Edit rule"));
        }
        dialog.destroy ();
    }

    private void toggle_rule (string path) {
        Gtk.TreeIter iter;
        if (loading) {
            return;
        }
        if (!rules.get_iter_from_string (out iter, path)) {
            return;
        }
        int64 pos;
        bool on;
        rules.get (iter, 0, out pos, 1, out on);
        var data = new FormData ().add_int ("enable", on ? 0 : 1);
        rules.set (iter, 1, !on);
        Background.run ("fw-toggle", () => { api.update_firewall_rule (guest.node, guest.vmid, pos, data, guest.kind); },
                        after (on ? "Disable rule" : "Enable rule"));
    }

    private void move_rule (int direction) {
        int64 pos;
        JsonValue? rule;
        if (!selected (out pos, out rule)) {
            return;
        }
        var count = rules.iter_n_children (null);
        var target = pos + direction;
        if (target < 0 || target >= count) {
            return;
        }
        // Proxmox's moveto puts the rule before the one at that position.
        var moveto = direction > 0 ? target + 1 : target;
        var data = new FormData ().add_int ("moveto", moveto);
        Background.run ("fw-move", () => { api.update_firewall_rule (guest.node, guest.vmid, pos, data, guest.kind); },
                        after ("Move rule"));
    }
}

/* One rule: a direction, an action and what it matches, or a security
 * group to include. */
public class FirewallRuleDialog : Gtk.Dialog {
    private JsonValue? existing;
    private Gtk.ComboBoxText type_combo;
    private Gtk.ComboBoxText action_combo;
    private Gtk.ComboBoxText group_combo;
    private Gtk.Entry macro_entry;
    private Gtk.Entry iface_entry;
    private Gtk.Entry source_entry;
    private Gtk.Entry dest_entry;
    private Gtk.ComboBoxText proto_combo;
    private Gtk.Entry dport_entry;
    private Gtk.Entry sport_entry;
    private Gtk.Entry comment_entry;
    private Gtk.CheckButton enable_check;
    private Gtk.ComboBoxText log_combo;
    private Gtk.Widget[] rule_only = {};

    private const string[] MACROS = {
        "", "SSH", "HTTP", "HTTPS", "Web", "DNS", "Ping", "SMB", "NFS", "RDP", "VNC", "SPICEproxy", "MySQL",
        "PostgreSQL", "SMTP", "IMAP", "IMAPS", "POP3", "NTP", "SNMP", "Syslog", "Telnet", "FTP", "BitTorrent",
        "DHCPfwd", "Ceph", "Git", "Jabber", "LDAP", "OpenVPN", "Rsync", "Squid", "Trcrt",
    };

    public FirewallRuleDialog (Gtk.Window parent, JsonValue? existing, string[] groups) {
        Object (title: existing == null ? "Add Firewall Rule" : "Edit Firewall Rule", transient_for: parent,
                modal: true, use_header_bar: 0);
        this.existing = existing;
        set_default_size (520, -1);
        add_button ("Cancel", Gtk.ResponseType.CANCEL);
        var ok = add_button (existing == null ? "Add" : "Save", Gtk.ResponseType.OK);
        ok.get_style_context ().add_class ("suggested-action");
        var grid = new FormGrid ();
        type_combo = Forms.choices ({ { "in", "In" }, { "out", "Out" }, { "group", "Security group" } },
                                    value_of ("type", "in"));
        type_combo.sensitive = existing == null;
        type_combo.changed.connect (sync);
        grid.add_row ("Direction", type_combo);
        group_combo = new Gtk.ComboBoxText ();
        foreach (var group in groups) {
            group_combo.append (group, group);
        }
        group_combo.active_id = value_of ("action", "");
        grid.add_row ("Group", group_combo);
        action_combo = Forms.choices ({ { "ACCEPT", "ACCEPT" }, { "DROP", "DROP" }, { "REJECT", "REJECT" } },
                                      value_of ("action", "ACCEPT"));
        rule_only += grid.add_row ("Action", action_combo);
        macro_entry = combo_entry (grid, "Macro", MACROS, value_of ("macro", ""),
                                   "A named service: fills in protocol and ports");
        iface_entry = text (grid, "Interface", "iface", "net0", false);
        source_entry = text (grid, "Source", "source", "any (address, CIDR, range or +ipset)", true);
        dest_entry = text (grid, "Destination", "dest", "any", true);
        proto_combo = new Gtk.ComboBoxText.with_entry ();
        foreach (var proto in new string[] { "", "tcp", "udp", "icmp", "ipv6-icmp", "esp", "gre" }) {
            proto_combo.append (proto, proto == "" ? "any" : proto);
        }
        ((Gtk.Entry) proto_combo.get_child ()).text = value_of ("proto", "");
        rule_only += grid.add_row ("Protocol", proto_combo);
        dport_entry = text (grid, "Destination port", "dport", "22 or 8000:8100", true);
        sport_entry = text (grid, "Source port", "sport", "any", true);
        log_combo = Forms.choices ({ { "", "Default" }, { "nolog", "No logging" }, { "info", "info" },
                                     { "notice", "notice" }, { "warning", "warning" }, { "err", "err" },
                                     { "debug", "debug" } }, value_of ("log", ""));
        rule_only += grid.add_row ("Log level", log_combo);
        comment_entry = text (grid, "Comment", "comment", "", false);
        enable_check = new Gtk.CheckButton.with_label ("Enabled");
        enable_check.active = existing == null || (existing.get ("enable") != null && existing.get ("enable").truthy ());
        grid.add_wide (enable_check);
        get_content_area ().pack_start (grid, true, true, 0);
        Theme.decorate (this);
        show_all ();
        sync ();
    }

    private string value_of (string key, string fallback) {
        if (existing == null || !existing.has (key)) {
            return fallback;
        }
        return existing.get (key).as_string ();
    }

    private Gtk.Entry text (FormGrid grid, string label, string key, string placeholder, bool rule_field) {
        var entry = new Gtk.Entry ();
        entry.text = value_of (key, "");
        entry.placeholder_text = placeholder;
        var row = grid.add_row (label, entry);
        if (rule_field) {
            rule_only += row;
        }
        return entry;
    }

    private Gtk.Entry combo_entry (FormGrid grid, string label, string[] items, string current, string tooltip) {
        var combo = new Gtk.ComboBoxText.with_entry ();
        foreach (var item in items) {
            combo.append (item, item == "" ? "none" : item);
        }
        var entry = (Gtk.Entry) combo.get_child ();
        entry.text = current;
        rule_only += grid.add_row (label, combo, tooltip);
        return entry;
    }

    private void sync () {
        var group = type_combo.active_id == "group";
        group_combo.sensitive = group;
        foreach (var widget in rule_only) {
            widget.sensitive = !group;
        }
    }

    private GenericArray<string> cleared = new GenericArray<string> ();

    private void put (FormData data, string key, string value) {
        if (value != "") {
            data.add (key, value);
        } else if (existing != null && existing.has (key)) {
            cleared.add (key);
        }
    }

    public FormData form () {
        var data = new FormData ();
        cleared = new GenericArray<string> ();
        var type = type_combo.active_id ?? "in";
        if (existing == null) {
            data.add ("type", type);
        }
        data.add_int ("enable", enable_check.active ? 1 : 0);
        put (data, "iface", iface_entry.text.strip ());
        put (data, "comment", comment_entry.text.strip ());
        if (type == "group") {
            data.add ("action", group_combo.active_id ?? "");
        } else {
            data.add ("action", action_combo.active_id ?? "ACCEPT");
            var macro = macro_entry.text.strip ();
            put (data, "macro", macro == "none" ? "" : macro);
            put (data, "source", source_entry.text.strip ());
            put (data, "dest", dest_entry.text.strip ());
            var proto = ((Gtk.Entry) proto_combo.get_child ()).text.strip ();
            put (data, "proto", proto == "any" ? "" : proto);
            put (data, "dport", dport_entry.text.strip ());
            put (data, "sport", sport_entry.text.strip ());
            put (data, "log", log_combo.active_id ?? "");
        }
        if (cleared.length > 0 && existing != null) {
            data.add ("delete", string.joinv (",", Forms.strings (cleared)));
        }
        return data;
    }
}

}
