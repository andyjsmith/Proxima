/* Running a node: its services, network interfaces, package updates and
 * repositories, system journal, DNS, time zone, hosts file and
 * certificates, and powering it (or all its guests) up and down. */

namespace Proxima {

/* A scrolled list with columns of text, the shape most pages here take. */
public class SimpleList : Busy {
    public Gtk.ListStore store;
    public Gtk.TreeView view;

    public SimpleList (string[] titles, int expand = -1, int extra = 0) {
        Type[] types = {};
        for (int i = 0; i < titles.length + extra; i++) {
            types += typeof (string);
        }
        store = new Gtk.ListStore.newv (types);
        view = new Gtk.TreeView.with_model (store);
        for (int i = 0; i < titles.length; i++) {
            var renderer = new Gtk.CellRendererText ();
            renderer.ellipsize = i == expand ? Pango.EllipsizeMode.END : Pango.EllipsizeMode.NONE;
            var column = new Gtk.TreeViewColumn.with_attributes (titles[i], renderer, "text", i);
            column.resizable = true;
            column.sort_column_id = i;
            column.expand = i == expand;
            view.append_column (column);
        }
        var scroll = new Gtk.ScrolledWindow (null, null);
        scroll.shadow_type = Gtk.ShadowType.IN;
        scroll.add (view);
        add (scroll);
    }

    public void append (string[] values) {
        Gtk.TreeIter iter;
        store.append (out iter);
        for (int i = 0; i < values.length; i++) {
            store.set_value (iter, i, values[i]);
        }
    }

    public string? selected (int column = 0) {
        Gtk.TreeModel model;
        Gtk.TreeIter iter;
        if (!view.get_selection ().get_selected (out model, out iter)) {
            return null;
        }
        string value;
        model.get (iter, column, out value);
        return value;
    }
}

public class NodeWindow : Gtk.Window {
    private MainWindow main;
    private ProxmoxApi api;
    private string node;
    private string node_key;
    private Gtk.Label status;

    private SimpleList services;
    private SimpleList interfaces;
    private Gtk.InfoBar network_pending;
    private SimpleList updates;
    private SimpleList repositories;
    private JsonValue repo_info = JsonValue.new_object ();
    private Gtk.TextView journal_view;
    private Gtk.Entry search_entry;
    private Gtk.Entry[] dns_entries = {};
    private Gtk.ComboBoxText timezone;
    private Gtk.Label clock;
    private Gtk.TextView hosts_view;
    private string hosts_digest = "";
    private SimpleList certificates;

    public NodeWindow (MainWindow main, ProxmoxApi api, string node_key) {
        var name = node_key.split ("/", 2)[1];
        Object (title: "Manage Node - %s".printf (name), transient_for: main, type: Gtk.WindowType.TOPLEVEL);
        this.main = main;
        this.api = api;
        this.node = name;
        this.node_key = node_key;
        set_default_size (960, 620);
        destroy_with_parent = true;

        var notebook = new Gtk.Notebook ();
        notebook.append_page (services_page (), new Gtk.Label ("Services"));
        notebook.append_page (network_page (), new Gtk.Label ("Network"));
        notebook.append_page (updates_page (), new Gtk.Label ("Updates"));
        notebook.append_page (journal_page (), new Gtk.Label ("Journal"));
        notebook.append_page (system_page (), new Gtk.Label ("System"));
        notebook.switch_page.connect ((page, number) => {
            if (number == 3 && journal_view.buffer.text == "") {
                load_journal ();
            }
        });

        var power = new Gtk.MenuButton ();
        power.label = "Power";
        var menu = new Gtk.Menu ();
        string[,] items = {
            { "startall", "Start Guests Marked Start-at-Boot" }, { "stopall", "Shut Down All Guests" },
            { "", "" }, { "reboot", "Reboot Node..." }, { "shutdown", "Shut Down Node..." },
        };
        for (int i = 0; i < items.length[0]; i++) {
            if (items[i, 0] == "") {
                menu.append (new Gtk.SeparatorMenuItem ());
                continue;
            }
            var action = items[i, 0];
            var item = new Gtk.MenuItem.with_label (items[i, 1]);
            item.activate.connect (() => power_action (action));
            menu.append (item);
        }
        menu.show_all ();
        power.popup = menu;
        power.margin = 4;
        notebook.set_action_widget (power, Gtk.PackType.END);
        power.show ();

        status = new Gtk.Label (null);
        status.xalign = 0;
        status.ellipsize = Pango.EllipsizeMode.END;
        status.margin = 6;
        var box = new Gtk.Box (Gtk.Orientation.VERTICAL, 0);
        box.pack_start (notebook, true, true, 0);
        box.pack_start (status, false, false, 0);
        add (box);
        Theme.decorate (this);
        show_all ();
        load_services ();
        load_network ();
        load_updates ();
        load_system ();
    }

    private void say (string text, bool problem = false) {
        Forms.say (status, text, problem);
    }

    private static Gtk.Box page (Gtk.Widget list, Gtk.Widget[] left, Gtk.Widget[] right = {}) {
        var actions = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6);
        foreach (var widget in left) {
            actions.pack_start (widget, false, false, 0);
        }
        foreach (var widget in right) {
            actions.pack_end (widget, false, false, 0);
        }
        var box = new Gtk.Box (Gtk.Orientation.VERTICAL, 6);
        box.border_width = 8;
        box.pack_start (list, true, true, 0);
        box.pack_start (actions, false, false, 0);
        return box;
    }

    private static Gtk.Button button (string label, owned MenuCallback callback, bool destructive = false) {
        var b = new Gtk.Button.with_label (label);
        b.clicked.connect (() => callback ());
        if (destructive) {
            b.get_style_context ().add_class ("destructive-action");
        }
        return b;
    }

    private static Gtk.Button refresh_button (owned MenuCallback callback) {
        var b = new Gtk.Button.from_icon_name ("view-refresh-symbolic", Gtk.IconSize.BUTTON);
        b.tooltip_text = "Refresh";
        b.clicked.connect (() => callback ());
        return b;
    }

    // -- services --------------------------------------------------------

    private Gtk.Widget services_page () {
        services = new SimpleList ({ "Service", "State", "Unit state", "Description" }, 3);
        string[] actions = { "start", "stop", "restart", "reload" };
        Gtk.Widget[] buttons = {};
        foreach (var action in actions) {
            var name = action;
            buttons += button ("%c%s".printf (action[0].toupper (), action.substring (1)), () => service_action (name));
        }
        return page (services, buttons, { refresh_button (load_services) });
    }

    private void load_services () {
        JsonValue[] rows = {};
        services.fetch ("services", () => { rows = api.node_services (node); }, (problem) => {
            services.store.clear ();
            if (problem != null) {
                say (problem, true);
                return;
            }
            foreach (var row in rows) {
                services.append ({ row.get_str ("name", row.get_str ("service")), row.get_str ("state"),
                                   row.get_str ("unit-state", row.get_str ("active-state")), row.get_str ("desc") });
            }
        });
    }

    private void service_action (string action) {
        var service = services.selected ();
        if (service == null) {
            return;
        }
        if ((action == "stop" || action == "restart")
            && (service == "pveproxy" || service == "pvedaemon" || service == "corosync" || service == "pve-cluster")) {
            if (!Dialogs.confirm (this, "Service", "%s %s?\n\nThis client talks to the node through these services; "
                                  .printf (action == "stop" ? "Stop" : "Restart", service)
                                  + "it may lose its connection for a while.")) {
                return;
            }
        }
        JsonValue? reply = null;
        Background.run ("service", () => { reply = api.service_action (node, service, action); }, (problem) => {
            if (problem != null) {
                say ("%s %s failed: %s".printf (action, service, problem), true);
                return;
            }
            main.watch_node_task (api, node, "%s %s".printf (action, service), reply, (failure) => load_services ());
        });
    }

    // -- network ---------------------------------------------------------

    private Gtk.Widget network_page () {
        interfaces = new SimpleList ({ "Name", "Type", "Active", "Autostart", "Ports/Slaves", "CIDR", "Gateway",
                                       "Comment" }, 7, 1);
        interfaces.view.row_activated.connect (() => edit_interface ());
        network_pending = new Gtk.InfoBar ();
        network_pending.message_type = Gtk.MessageType.INFO;
        network_pending.get_content_area ().add (new Gtk.Label ("Changes made here are staged. Apply them to make "
                                                                + "them live, or revert them."));
        network_pending.add_button ("Revert", 2);
        network_pending.add_button ("Apply Configuration", 1);
        network_pending.response.connect ((id) => {
            if (id == 1) {
                if (!Dialogs.confirm (this, "Apply", "Apply the staged network configuration to %s?\n\n".printf (node)
                                      + "A mistake here can cut the node off the network.")) {
                    return;
                }
                JsonValue? reply = null;
                Background.run ("net-apply", () => { reply = api.apply_network (node); }, (problem) => {
                    if (problem != null) {
                        say ("Apply failed: %s".printf (problem), true);
                        return;
                    }
                    main.watch_node_task (api, node, "Apply network", reply, (failure) => load_network ());
                });
            } else {
                Background.run ("net-revert", () => { api.revert_network (node); }, (problem) => {
                    if (problem != null) {
                        say (problem, true);
                    }
                    load_network ();
                });
            }
        });
        var add = new Gtk.MenuButton ();
        add.label = "Create";
        var menu = new Gtk.Menu ();
        string[,] kinds = {
            { "bridge", "Linux Bridge" }, { "bond", "Linux Bond" }, { "vlan", "Linux VLAN" },
            { "OVSBridge", "OVS Bridge" },
        };
        for (int i = 0; i < kinds.length[0]; i++) {
            var kind = kinds[i, 0];
            var item = new Gtk.MenuItem.with_label (kinds[i, 1]);
            item.activate.connect (() => create_interface (kind));
            menu.append (item);
        }
        menu.show_all ();
        add.popup = menu;
        var box = page (interfaces, { add, button ("Edit...", edit_interface) },
                        { refresh_button (load_network), button ("Remove", remove_interface, true) });
        box.pack_start (network_pending, false, false, 0);
        box.reorder_child (network_pending, 0);
        return box;
    }

    private void load_network () {
        JsonValue[] rows = {};
        interfaces.fetch ("network", () => { rows = api.node_network (node); }, (problem) => {
            interfaces.store.clear ();
            if (problem != null) {
                say (problem, true);
                return;
            }
            foreach (var row in rows) {
                var ports = row.get_str ("bridge_ports", row.get_str ("slaves", row.get_str ("vlan-raw-device")));
                interfaces.append ({ row.get_str ("iface"), row.get_str ("type"),
                                     row.get ("active") != null && row.get ("active").truthy () ? "yes" : "no",
                                     row.get ("autostart") != null && row.get ("autostart").truthy () ? "yes" : "no",
                                     ports, row.get_str ("cidr", row.get_str ("address")), row.get_str ("gateway"),
                                     row.get_str ("comments").strip (), row.write () });
            }
            interfaces.store.set_sort_column_id (0, Gtk.SortType.ASCENDING);
        });
    }

    private void create_interface (string kind) {
        var dialog = new InterfaceDialog (this, kind, null);
        if (dialog.run () == Gtk.ResponseType.OK) {
            var data = dialog.form ();
            Background.run ("net-create", () => { api.create_interface (node, data); }, (problem) => {
                if (problem != null) {
                    Dialogs.error (this, "Could not create the interface", problem);
                }
                load_network ();
            });
        }
        dialog.destroy ();
    }

    private void edit_interface () {
        var raw = interfaces.selected (8);
        if (raw == null) {
            return;
        }
        JsonValue row;
        try {
            row = JsonValue.parse (raw);
        } catch (Error e) {
            return;
        }
        var iface = row.get_str ("iface");
        var dialog = new InterfaceDialog (this, row.get_str ("type"), row);
        if (dialog.run () == Gtk.ResponseType.OK) {
            var data = dialog.form ();
            Background.run ("net-edit", () => { api.update_interface (node, iface, data); }, (problem) => {
                if (problem != null) {
                    Dialogs.error (this, "Could not change %s".printf (iface), problem);
                }
                load_network ();
            });
        }
        dialog.destroy ();
    }

    private void remove_interface () {
        var iface = interfaces.selected ();
        if (iface == null) {
            return;
        }
        if (!Dialogs.confirm (this, "Remove", "Stage the removal of %s?\n\nIt takes effect when the configuration "
                              .printf (iface) + "is applied.")) {
            return;
        }
        Background.run ("net-del", () => { api.delete_interface (node, iface); }, (problem) => {
            if (problem != null) {
                Dialogs.error (this, "Could not remove %s".printf (iface), problem);
            }
            load_network ();
        });
    }

    // -- updates and repositories ----------------------------------------

    private Gtk.Widget updates_page () {
        updates = new SimpleList ({ "Package", "Installed", "Available", "Origin", "Description" }, 4);
        var refresh = button ("Refresh Package Lists", () => {
            JsonValue? reply = null;
            Background.run ("apt-update", () => { reply = api.apt_refresh (node); }, (problem) => {
                if (problem != null) {
                    say (problem, true);
                    return;
                }
                main.watch_node_task (api, node, "Refresh package lists on %s".printf (node), reply,
                                      (failure) => load_updates ());
            });
        });
        var upgrade = button ("Upgrade in Shell...", () => {
            main.open_node_shell (node_key);
            say ("Run 'apt full-upgrade' in the node's shell. Proxmox upgrades interactively, so it is not done "
                 + "behind your back.");
        });
        upgrade.tooltip_text = "Proxmox runs upgrades in a terminal, where its prompts can be answered";

        repositories = new SimpleList ({ "Enabled", "Types", "URIs", "Suites", "Components", "File" }, 2, 2);
        repositories.view.row_activated.connect (toggle_repository);
        var toggle = button ("Enable/Disable", toggle_repository);
        var standard = new Gtk.MenuButton ();
        standard.label = "Add Standard";
        repositories_menu = new Gtk.Menu ();
        standard.popup = repositories_menu;

        var paned = new Gtk.Paned (Gtk.Orientation.VERTICAL);
        paned.pack1 (page (updates, { refresh, upgrade }, { refresh_button (load_updates) }), true, false);
        var repo_box = page (repositories, { toggle, standard });
        var heading = new Gtk.Label ("<b>Repositories</b>");
        heading.use_markup = true;
        heading.xalign = 0;
        repo_box.pack_start (heading, false, false, 0);
        repo_box.reorder_child (heading, 0);
        paned.pack2 (repo_box, true, false);
        paned.position = 300;
        return paned;
    }

    private Gtk.Menu repositories_menu;

    private void load_updates () {
        JsonValue[] rows = {};
        JsonValue? repos = null;
        updates.fetch ("apt", () => {
            rows = api.apt_updates (node);
            try {
                repos = api.apt_repositories (node);
            } catch (ApiError e) {
                repos = null;
            }
        }, (problem) => {
            updates.store.clear ();
            if (problem != null) {
                say (problem, true);
                return;
            }
            foreach (var row in rows) {
                updates.append ({ row.get_str ("Package"), row.get_str ("OldVersion"), row.get_str ("Version"),
                                  row.get_str ("Origin"), row.get_str ("Title", row.get_str ("Description")) });
            }
            say (rows.length == 0 ? "%s is up to date (as of the last package list refresh).".printf (node)
                                  : "%d package%s can be upgraded.".printf (rows.length, rows.length == 1 ? "" : "s"));
            if (repos != null) {
                fill_repositories (repos);
            }
        });
    }

    private void fill_repositories (JsonValue repos) {
        repo_info = repos;
        repositories.store.clear ();
        foreach (var file in repos.get_array ("files").items ()) {
            var path = file.get_str ("path");
            var index = 0;
            foreach (var repo in file.get_array ("repositories").items ()) {
                repositories.append ({ repo.get ("Enabled") != null && repo.get ("Enabled").truthy () ? "yes" : "no",
                                       string.joinv (" ", repo.get_array ("Types").string_items ()),
                                       string.joinv (" ", repo.get_array ("URIs").string_items ()),
                                       string.joinv (" ", repo.get_array ("Suites").string_items ()),
                                       string.joinv (" ", repo.get_array ("Components").string_items ()),
                                       path, path, index.to_string () });
                index++;
            }
        }
        foreach (var child in repositories_menu.get_children ()) {
            child.destroy ();
        }
        foreach (var standard in repos.get_array ("standard-repos").items ()) {
            var handle = standard.get_str ("handle");
            var configured = standard.has ("status");
            var item = new Gtk.MenuItem.with_label ("%s%s".printf (standard.get_str ("name", handle),
                                                                   configured ? " (configured)" : ""));
            item.sensitive = !configured;
            item.tooltip_text = standard.get_str ("description");
            item.activate.connect (() => {
                Background.run ("repo-add", () => { api.add_standard_repository (node, handle); }, (problem) => {
                    if (problem != null) {
                        Dialogs.error (this, "Could not add the repository", problem);
                    }
                    load_updates ();
                });
            });
            repositories_menu.append (item);
        }
        repositories_menu.show_all ();
    }

    private void toggle_repository () {
        var path = repositories.selected (6);
        var index = repositories.selected (7);
        var enabled = repositories.selected (0);
        if (path == null || index == null) {
            return;
        }
        var digest = repo_info.get_str ("digest");
        var turn_on = enabled != "yes";
        Background.run ("repo-toggle", () => {
            api.set_repository (node, path, int64.parse (index), turn_on, digest);
        }, (problem) => {
            if (problem != null) {
                Dialogs.error (this, "Could not change the repository", problem);
            }
            load_updates ();
        });
    }

    // -- journal ---------------------------------------------------------

    private Gtk.Widget journal_page () {
        journal_view = new Gtk.TextView ();
        journal_view.editable = false;
        journal_view.monospace = true;
        journal_view.wrap_mode = Gtk.WrapMode.NONE;
        var scroll = new Gtk.ScrolledWindow (null, null);
        scroll.shadow_type = Gtk.ShadowType.IN;
        scroll.add (journal_view);
        var lines = Forms.spin (50, 10000, 50, 500);
        var reload = button ("Reload", () => load_journal ((int) lines.value));
        return page (scroll, { new Gtk.Label ("Last"), lines, new Gtk.Label ("lines"), reload });
    }

    private void load_journal (int lines = 500) {
        string[] text = {};
        journal_view.buffer.text = "Loading the journal...";
        Background.run ("journal", () => { text = api.journal (node, lines); }, (problem) => {
            if (problem != null) {
                journal_view.buffer.text = "Could not read the journal: %s".printf (problem);
                return;
            }
            journal_view.buffer.text = string.joinv ("\n", text);
            Gtk.TextIter end;
            journal_view.buffer.get_end_iter (out end);
            var mark = journal_view.buffer.create_mark (null, end, false);
            journal_view.scroll_to_mark (mark, 0, false, 0, 0);
        });
    }

    // -- system ----------------------------------------------------------

    private Gtk.Widget system_page () {
        var grid = new FormGrid ();
        grid.add_heading ("DNS");
        search_entry = new Gtk.Entry ();
        grid.add_row ("Search domain", search_entry);
        for (int i = 0; i < 3; i++) {
            var entry = new Gtk.Entry ();
            dns_entries += entry;
            grid.add_row ("DNS server %d".printf (i + 1), entry);
        }
        var save_dns = button ("Apply DNS", () => {
            var search = search_entry.text.strip ();
            string[] servers = {};
            foreach (var entry in dns_entries) {
                servers += entry.text.strip ();
            }
            Background.run ("dns", () => { api.set_node_dns (node, search, servers); }, (problem) => {
                say (problem == null ? "DNS saved" : "DNS: %s".printf (problem), problem != null);
            });
        });
        save_dns.halign = Gtk.Align.START;
        grid.add_wide (save_dns);

        grid.add_heading ("Time");
        clock = new Gtk.Label (null);
        clock.xalign = 0;
        grid.add_row ("Node time", clock);
        timezone = new Gtk.ComboBoxText.with_entry ();
        foreach (var zone in time_zones ()) {
            timezone.append (zone, zone);
        }
        grid.add_row ("Time zone", timezone);
        var save_tz = button ("Apply Time Zone", () => {
            var zone = ((Gtk.Entry) timezone.get_child ()).text.strip ();
            Background.run ("tz", () => { api.set_node_timezone (node, zone); }, (problem) => {
                say (problem == null ? "Time zone set to %s".printf (zone) : "Time zone: %s".printf (problem),
                     problem != null);
            });
        });
        save_tz.halign = Gtk.Align.START;
        grid.add_wide (save_tz);

        grid.add_heading ("Hosts file");
        hosts_view = new Gtk.TextView ();
        hosts_view.monospace = true;
        var hosts_scroll = new Gtk.ScrolledWindow (null, null);
        hosts_scroll.shadow_type = Gtk.ShadowType.IN;
        hosts_scroll.height_request = 140;
        hosts_scroll.add (hosts_view);
        grid.add_wide (hosts_scroll);
        var save_hosts = button ("Save /etc/hosts", () => {
            var text = hosts_view.buffer.text;
            var digest = hosts_digest;
            Background.run ("hosts", () => { api.set_node_hosts (node, text, digest); }, (problem) => {
                say (problem == null ? "/etc/hosts saved" : "/etc/hosts: %s".printf (problem), problem != null);
                load_system ();
            });
        });
        save_hosts.halign = Gtk.Align.START;
        grid.add_wide (save_hosts);

        grid.add_heading ("Certificates");
        certificates = new SimpleList ({ "File", "Subject", "Issuer", "Expires" }, 1);
        certificates.height_request = 120;
        grid.add_wide (certificates);

        var scroll = new Gtk.ScrolledWindow (null, null);
        scroll.hscrollbar_policy = Gtk.PolicyType.NEVER;
        scroll.add (grid);
        return scroll;
    }

    private static string[] time_zones () {
        string[] zones = { "UTC" };
        // GLib cannot list zones; these cover most of the world. Any other
        // IANA name can be typed.
        foreach (var zone in new string[] {
            "Europe/London", "Europe/Dublin", "Europe/Lisbon", "Europe/Paris", "Europe/Berlin", "Europe/Amsterdam",
            "Europe/Brussels", "Europe/Vienna", "Europe/Zurich", "Europe/Rome", "Europe/Madrid", "Europe/Stockholm",
            "Europe/Oslo", "Europe/Copenhagen", "Europe/Helsinki", "Europe/Warsaw", "Europe/Prague",
            "Europe/Budapest", "Europe/Athens", "Europe/Istanbul", "Europe/Kyiv", "Europe/Moscow",
            "America/New_York", "America/Chicago", "America/Denver", "America/Phoenix", "America/Los_Angeles",
            "America/Anchorage", "America/Toronto", "America/Vancouver", "America/Mexico_City",
            "America/Sao_Paulo", "America/Buenos_Aires", "America/Bogota", "America/Santiago", "Pacific/Honolulu",
            "Asia/Tokyo", "Asia/Seoul", "Asia/Shanghai", "Asia/Hong_Kong", "Asia/Singapore", "Asia/Taipei",
            "Asia/Kolkata", "Asia/Dubai", "Asia/Jerusalem", "Asia/Bangkok", "Asia/Jakarta", "Asia/Manila",
            "Australia/Sydney", "Australia/Melbourne", "Australia/Brisbane", "Australia/Perth",
            "Pacific/Auckland", "Africa/Johannesburg", "Africa/Cairo", "Africa/Lagos", "Africa/Nairobi",
        }) {
            zones += zone;
        }
        return zones;
    }

    private void load_system () {
        JsonValue? dns = null, time = null, hosts = null;
        JsonValue[] certs = {};
        Background.run ("node-system", () => {
            dns = api.node_dns (node);
            time = api.node_time (node);
            hosts = api.node_hosts (node);
            try {
                certs = api.node_certificates (node);
            } catch (ApiError e) {
            }
        }, (problem) => {
            if (problem != null) {
                say (problem, true);
                return;
            }
            search_entry.text = dns.get_str ("search");
            for (int i = 0; i < 3; i++) {
                dns_entries[i].text = dns.get_str ("dns%d".printf (i + 1));
            }
            ((Gtk.Entry) timezone.get_child ()).text = time.get_str ("timezone");
            var local = time.get_int ("localtime");
            clock.label = local > 0 ? new DateTime.from_unix_utc (local).format ("%Y-%m-%d %H:%M:%S") : "";
            hosts_view.buffer.text = hosts.get_str ("data");
            hosts_digest = hosts.get_str ("digest");
            certificates.store.clear ();
            foreach (var cert in certs) {
                var expires = cert.get_int ("notafter");
                certificates.append ({ cert.get_str ("filename"), cert.get_str ("subject"), cert.get_str ("issuer"),
                                       expires > 0 ? Dialogs.timestamp (expires) : "" });
            }
        });
    }

    // -- power -----------------------------------------------------------

    private void power_action (string action) {
        string question;
        switch (action) {
        case "reboot":
            question = "Reboot %s?\n\nIts guests are shut down first, unless HA moves them.".printf (node);
            break;
        case "shutdown":
            question = "Shut down %s?\n\nIt stays off until someone powers it on.".printf (node);
            break;
        case "stopall":
            question = "Shut down every guest on %s, in reverse start-up order?".printf (node);
            break;
        default:
            question = "Start the guests on %s that are marked to start at boot?".printf (node);
            break;
        }
        if (!Dialogs.confirm (this, "Power", question)) {
            return;
        }
        JsonValue? reply = null;
        Background.run ("node-power", () => {
            reply = action == "reboot" || action == "shutdown" ? api.node_power (node, action)
                                                               : api.node_bulk (node, action);
        }, (problem) => {
            if (problem != null) {
                Dialogs.error (this, "%s failed".printf (action), problem);
                return;
            }
            say ("%s requested".printf (action));
            if (action == "startall" || action == "stopall") {
                main.watch_node_task (api, node, "%s on %s".printf (action == "startall" ? "Start all" : "Stop all",
                                                                   node), reply);
            }
        });
    }
}

/* A Linux bridge, bond or VLAN, or an OVS bridge. */
public class InterfaceDialog : Gtk.Dialog {
    private string kind;
    private JsonValue? existing;
    private Gtk.Entry name_entry;
    private Gtk.Entry cidr_entry;
    private Gtk.Entry gateway_entry;
    private Gtk.Entry cidr6_entry;
    private Gtk.Entry gateway6_entry;
    private Gtk.Entry ports_entry;
    private Gtk.CheckButton autostart;
    private Gtk.CheckButton vlan_aware;
    private Gtk.ComboBoxText bond_mode;
    private Gtk.Entry mtu_entry;
    private Gtk.Entry comment_entry;

    public InterfaceDialog (Gtk.Window parent, string kind, JsonValue? existing) {
        Object (title: existing == null ? "Create %s".printf (kind) : "Edit %s".printf (existing.get_str ("iface")),
                transient_for: parent, modal: true, use_header_bar: 0);
        this.kind = kind;
        this.existing = existing;
        set_default_size (460, -1);
        add_button ("Cancel", Gtk.ResponseType.CANCEL);
        var ok = add_button (existing == null ? "Create" : "Save", Gtk.ResponseType.OK);
        ok.get_style_context ().add_class ("suggested-action");
        var grid = new FormGrid ();
        name_entry = entry (grid, "Name", "iface", kind == "bond" ? "bond0" : (kind == "vlan" ? "vmbr0.10" : "vmbr1"));
        name_entry.sensitive = existing == null;
        cidr_entry = entry (grid, "IPv4/CIDR", "cidr", "");
        gateway_entry = entry (grid, "Gateway (IPv4)", "gateway", "");
        cidr6_entry = entry (grid, "IPv6/CIDR", "cidr6", "");
        gateway6_entry = entry (grid, "Gateway (IPv6)", "gateway6", "");
        if (kind == "bridge" || kind == "OVSBridge") {
            ports_entry = entry (grid, "Bridge ports", kind == "bridge" ? "bridge_ports" : "ovs_ports", "eno1");
            vlan_aware = new Gtk.CheckButton.with_label ("VLAN aware");
            vlan_aware.active = existing != null && existing.get ("bridge_vlan_aware") != null
                                && existing.get ("bridge_vlan_aware").truthy ();
            if (kind == "bridge") {
                grid.add_wide (vlan_aware, "Let guests pick a VLAN tag on this bridge");
            }
        } else if (kind == "bond") {
            ports_entry = entry (grid, "Slaves", "slaves", "eno1 eno2");
            bond_mode = Forms.choices ({
                { "balance-rr", "balance-rr" }, { "active-backup", "active-backup" }, { "balance-xor", "balance-xor" },
                { "broadcast", "broadcast" }, { "802.3ad", "LACP (802.3ad)" }, { "balance-tlb", "balance-tlb" },
                { "balance-alb", "balance-alb" },
            }, existing != null ? existing.get_str ("bond_mode", "active-backup") : "active-backup");
            grid.add_row ("Mode", bond_mode);
        } else if (kind == "vlan") {
            ports_entry = entry (grid, "VLAN raw device", "vlan-raw-device", "optional when the name says it");
        }
        mtu_entry = entry (grid, "MTU", "mtu", "1500");
        autostart = new Gtk.CheckButton.with_label ("Autostart");
        autostart.active = existing == null || (existing.get ("autostart") != null && existing.get ("autostart").truthy ());
        grid.add_wide (autostart);
        comment_entry = entry (grid, "Comment", "comments", "");
        comment_entry.text = comment_entry.text.strip ();
        grid.add_note ("Changes are staged. Apply them from the Network page.");
        get_content_area ().pack_start (grid, true, true, 0);
        Theme.decorate (this);
        show_all ();
    }

    private Gtk.Entry entry (FormGrid grid, string label, string key, string placeholder) {
        var e = new Gtk.Entry ();
        e.placeholder_text = placeholder;
        if (existing != null && existing.has (key)) {
            e.text = existing.get (key).as_string ();
        }
        grid.add_row (label, e);
        return e;
    }

    private static void maybe (FormData data, string key, Gtk.Entry? entry) {
        if (entry != null && entry.text.strip () != "") {
            data.add (key, entry.text.strip ());
        }
    }

    public FormData form () {
        var data = new FormData ().add ("type", kind);
        if (existing == null) {
            data.add ("iface", name_entry.text.strip ());
        }
        maybe (data, "cidr", cidr_entry);
        maybe (data, "gateway", gateway_entry);
        maybe (data, "cidr6", cidr6_entry);
        maybe (data, "gateway6", gateway6_entry);
        maybe (data, "mtu", mtu_entry);
        maybe (data, "comments", comment_entry);
        data.add_int ("autostart", autostart.active ? 1 : 0);
        switch (kind) {
        case "bridge":
            maybe (data, "bridge_ports", ports_entry);
            data.add_int ("bridge_vlan_aware", vlan_aware.active ? 1 : 0);
            break;
        case "OVSBridge":
            maybe (data, "ovs_ports", ports_entry);
            break;
        case "bond":
            maybe (data, "slaves", ports_entry);
            data.add ("bond_mode", bond_mode.active_id ?? "active-backup");
            break;
        case "vlan":
            maybe (data, "vlan-raw-device", ports_entry);
            break;
        }
        // Fields left empty when editing are cleared.
        if (existing != null) {
            string[] cleared = {};
            foreach (var key in new string[] { "cidr", "gateway", "cidr6", "gateway6", "mtu", "comments" }) {
                if (existing.has (key) && !data_has (key)) {
                    cleared += key;
                }
            }
            if (cleared.length > 0) {
                data.add ("delete", string.joinv (",", cleared));
            }
        }
        return data;
    }

    private bool data_has (string key) {
        Gtk.Entry? entry = null;
        switch (key) {
        case "cidr": entry = cidr_entry; break;
        case "gateway": entry = gateway_entry; break;
        case "cidr6": entry = cidr6_entry; break;
        case "gateway6": entry = gateway6_entry; break;
        case "mtu": entry = mtu_entry; break;
        case "comments": entry = comment_entry; break;
        }
        return entry != null && entry.text.strip () != "";
    }
}

}
