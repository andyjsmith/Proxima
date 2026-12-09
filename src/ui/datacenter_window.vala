/* The datacenter as a whole: scheduled backup jobs, resource pools, high
 * availability, cluster-wide options and the cluster log. Storage
 * definitions are in StorageConfigDialog, reachable from here too. */

namespace Proxima {

public class DatacenterWindow : Gtk.Window {
    private MainWindow main;
    private ProxmoxApi api;
    private string label;
    private Gtk.Label status;

    private SimpleList jobs;
    private Gtk.Label uncovered;
    private SimpleList pools;
    private SimpleList members;
    private SimpleList ha;
    private SimpleList log;
    private JsonValue options = JsonValue.new_object ();
    private Gtk.Entry keyboard;
    private Gtk.ComboBoxText console_viewer;
    private Gtk.Entry email_from;
    private Gtk.Entry mac_prefix;
    private Gtk.ComboBoxText migration_type;
    private Gtk.Entry migration_network;
    private Gtk.ComboBoxText ha_policy;
    private Gtk.SpinButton next_lower;
    private Gtk.SpinButton next_upper;
    private Gtk.Entry tag_style;

    public DatacenterWindow (MainWindow main, ProxmoxApi api, string label) {
        Object (title: "Datacenter - %s".printf (label), transient_for: main, type: Gtk.WindowType.TOPLEVEL);
        this.main = main;
        this.api = api;
        this.label = label;
        set_default_size (960, 600);
        destroy_with_parent = true;

        var notebook = new Gtk.Notebook ();
        notebook.append_page (backups_page (), new Gtk.Label ("Backup Jobs"));
        notebook.append_page (pools_page (), new Gtk.Label ("Pools"));
        notebook.append_page (ha_page (), new Gtk.Label ("High Availability"));
        notebook.append_page (options_page (), new Gtk.Label ("Options"));
        notebook.append_page (log_page (), new Gtk.Label ("Cluster Log"));

        var storage = new Gtk.Button.with_label ("Storage...");
        storage.margin = 4;
        storage.clicked.connect (() => {
            string? node = null;
            Node[] nodes = {};
            Background.run ("dc-nodes", () => { nodes = api.nodes (); }, (problem) => {
                foreach (var n in nodes) {
                    if (n.online) {
                        node = n.name;
                        break;
                    }
                }
                if (node == null) {
                    say ("No node is online to scan storage from.", true);
                    return;
                }
                var dialog = new StorageConfigDialog (this, api, node);
                dialog.run ();
                dialog.destroy ();
            });
        });
        notebook.set_action_widget (storage, Gtk.PackType.END);
        storage.show ();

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
        load_jobs ();
        load_pools ();
        load_ha ();
        load_options ();
        load_log ();
    }

    private void say (string text, bool problem = false) {
        Forms.say (status, text, problem);
    }

    private static Gtk.Button button (string label, owned MenuCallback callback, bool destructive = false) {
        var b = new Gtk.Button.with_label (label);
        b.clicked.connect (() => callback ());
        if (destructive) {
            b.get_style_context ().add_class ("destructive-action");
        }
        return b;
    }

    private static Gtk.Box row (Gtk.Widget[] left, Gtk.Widget[] right = {}) {
        var actions = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6);
        foreach (var widget in left) {
            actions.pack_start (widget, false, false, 0);
        }
        foreach (var widget in right) {
            actions.pack_end (widget, false, false, 0);
        }
        return actions;
    }

    private static Gtk.Box column (Gtk.Widget[] children, int fill_index) {
        var box = new Gtk.Box (Gtk.Orientation.VERTICAL, 6);
        box.border_width = 8;
        for (int i = 0; i < children.length; i++) {
            box.pack_start (children[i], i == fill_index, i == fill_index, 0);
        }
        return box;
    }

    private Background.Done reload_after (string what, owned MenuCallback reload) {
        return (problem) => {
            if (problem != null) {
                Dialogs.error (this, "%s failed".printf (what), problem);
            } else {
                say ("%s: done".printf (what));
            }
            reload ();
        };
    }

    // -- backup jobs -----------------------------------------------------

    private Gtk.Widget backups_page () {
        jobs = new SimpleList ({ "Enabled", "Schedule", "Node", "Storage", "Selection", "Mode", "Next run", "Comment" },
                               7, 2);
        jobs.view.row_activated.connect (() => edit_job ());
        uncovered = new Gtk.Label (null);
        uncovered.xalign = 0;
        uncovered.wrap = true;
        var actions = row ({ button ("Add...", () => edit_job (true)), button ("Edit...", () => edit_job ()) },
                           { button ("Remove", remove_job, true) });
        return column ({ jobs, actions, uncovered }, 0);
    }

    private void load_jobs () {
        JsonValue[] rows = {};
        JsonValue[] missing = {};
        Background.run ("backup-jobs", () => {
            rows = api.backup_jobs ();
            try {
                missing = api.not_backed_up ();
            } catch (ApiError e) {
            }
        }, (problem) => {
            jobs.store.clear ();
            if (problem != null) {
                say (problem, true);
                return;
            }
            foreach (var job in rows) {
                string selection;
                if (job.get ("all") != null && job.get ("all").truthy ()) {
                    selection = job.has ("exclude") ? "all except %s".printf (job.get_str ("exclude")) : "all guests";
                } else if (job.has ("pool")) {
                    selection = "pool %s".printf (job.get_str ("pool"));
                } else {
                    selection = job.get_str ("vmid");
                }
                var next = job.get_int ("next-run");
                jobs.append ({ job.get ("enabled") == null || job.get ("enabled").truthy () ? "yes" : "no",
                               job.get_str ("schedule", job.get_str ("starttime")), job.get_str ("node", "all"),
                               job.get_str ("storage"), selection, job.get_str ("mode", "snapshot"),
                               next > 0 ? Dialogs.timestamp (next) : "", job.get_str ("comment"),
                               job.get_str ("id"), job.write () });
            }
            if (missing.length == 0) {
                uncovered.label = "Every guest is covered by a backup job.";
            } else {
                string[] names = {};
                foreach (var guest in missing) {
                    names += "%lld %s".printf (guest.get_int ("vmid"), guest.get_str ("name"));
                }
                uncovered.label = "Not covered by any job: %s".printf (string.joinv (", ", names));
            }
        });
    }

    private void edit_job (bool create = false) {
        JsonValue? existing = null;
        if (!create) {
            var raw = jobs.selected (9);
            if (raw == null) {
                return;
            }
            try {
                existing = JsonValue.parse (raw);
            } catch (Error e) {
                return;
            }
        }
        var dialog = new BackupJobDialog (this, api, existing);
        if (dialog.run () == Gtk.ResponseType.OK) {
            var data = dialog.form ();
            var id = existing != null ? existing.get_str ("id") : "";
            Background.run ("backup-job", () => {
                if (id == "") {
                    api.create_backup_job (data);
                } else {
                    api.update_backup_job (id, data);
                }
            }, reload_after (id == "" ? "Add backup job" : "Save backup job", load_jobs));
        }
        dialog.destroy ();
    }

    private void remove_job () {
        var id = jobs.selected (8);
        if (id == null) {
            return;
        }
        if (!Dialogs.confirm (this, "Remove", "Remove this backup job?\n\nBackups it already made are kept.")) {
            return;
        }
        Background.run ("backup-job-del", () => { api.delete_backup_job (id); },
                        reload_after ("Remove backup job", load_jobs));
    }

    // -- pools -----------------------------------------------------------

    private Gtk.Widget pools_page () {
        pools = new SimpleList ({ "Pool", "Comment" }, 1);
        pools.view.get_selection ().changed.connect (load_members);
        members = new SimpleList ({ "Member", "Type", "Node" }, 0, 1);
        var add_pool = button ("Create...", () => {
            var dialog = new Gtk.Dialog.with_buttons ("Create Pool", this, Gtk.DialogFlags.MODAL, "Cancel",
                                                      Gtk.ResponseType.CANCEL, "Create", Gtk.ResponseType.OK);
            var grid = new FormGrid ();
            var name = new Gtk.Entry ();
            grid.add_row ("Name", name);
            var comment = new Gtk.Entry ();
            grid.add_row ("Comment", comment);
            dialog.get_content_area ().pack_start (grid, true, true, 0);
            Theme.decorate (dialog);
            dialog.show_all ();
            if (dialog.run () == Gtk.ResponseType.OK && name.text.strip () != "") {
                var id = name.text.strip ();
                var text = comment.text.strip ();
                Background.run ("pool-add", () => { api.create_pool (id, text); }, reload_after ("Create pool", load_pools));
            }
            dialog.destroy ();
        });
        var remove_pool = button ("Remove", () => {
            var pool = pools.selected ();
            if (pool == null || !Dialogs.confirm (this, "Remove", "Remove the pool %s?\n\n".printf (pool)
                                                  + "Only an empty pool can be removed; its guests are not touched.")) {
                return;
            }
            Background.run ("pool-del", () => { api.delete_pool (pool); }, reload_after ("Remove pool", load_pools));
        }, true);
        var add_member = button ("Add Guests...", add_members);
        var remove_member = button ("Remove from Pool", () => {
            var pool = pools.selected ();
            var member = members.selected (3);
            var type = members.selected (1);
            if (pool == null || member == null) {
                return;
            }
            string[] vms = type == "storage" ? new string[0] : new string[] { member };
            string[] stores = type == "storage" ? new string[] { member } : new string[0];
            Background.run ("pool-rm", () => { api.update_pool (pool, null, vms, stores, true); },
                            reload_after ("Remove from pool", load_members));
        });
        var paned = new Gtk.Paned (Gtk.Orientation.HORIZONTAL);
        paned.pack1 (column ({ pools, row ({ add_pool }, { remove_pool }) }, 0), false, false);
        paned.pack2 (column ({ members, row ({ add_member }, { remove_member }) }, 0), true, false);
        paned.position = 340;
        return paned;
    }

    private void load_pools () {
        JsonValue[] rows = {};
        Background.run ("pools", () => { rows = api.pool_list (); }, (problem) => {
            pools.store.clear ();
            members.store.clear ();
            if (problem != null) {
                say (problem, true);
                return;
            }
            foreach (var pool in rows) {
                pools.append ({ pool.get_str ("poolid"), pool.get_str ("comment") });
            }
        });
    }

    private void load_members () {
        var pool = pools.selected ();
        members.store.clear ();
        if (pool == null) {
            return;
        }
        JsonValue? info = null;
        Background.run ("pool-members", () => { info = api.pool_members (pool); }, (problem) => {
            if (problem != null || pool != pools.selected ()) {
                return;
            }
            members.store.clear ();
            foreach (var member in info.get_array ("members").items ()) {
                var type = member.get_str ("type");
                var id = type == "storage" ? member.get_str ("storage") : member.get_int ("vmid").to_string ();
                var name = type == "storage" ? id : "%s %s".printf (id, member.get_str ("name"));
                members.append ({ name, type, member.get_str ("node"), id });
            }
        });
    }

    private void add_members () {
        var pool = pools.selected ();
        if (pool == null) {
            return;
        }
        var dialog = new Gtk.Dialog.with_buttons ("Add to %s".printf (pool), this, Gtk.DialogFlags.MODAL, "Cancel",
                                                  Gtk.ResponseType.CANCEL, "Add", Gtk.ResponseType.OK);
        var grid = new FormGrid ();
        var vms = new Gtk.Entry ();
        vms.placeholder_text = "100, 101, 205";
        grid.add_row ("Guest IDs", vms);
        var stores = new Gtk.Entry ();
        stores.placeholder_text = "local-lvm";
        grid.add_row ("Storages", stores);
        grid.add_note ("A guest can be in only one pool.");
        dialog.get_content_area ().pack_start (grid, true, true, 0);
        Theme.decorate (dialog);
        dialog.show_all ();
        if (dialog.run () == Gtk.ResponseType.OK) {
            string[] ids = {};
            foreach (var part in vms.text.replace (" ", ",").split (",")) {
                if (part.strip () != "") {
                    ids += part.strip ();
                }
            }
            string[] storage_ids = {};
            foreach (var part in stores.text.replace (" ", ",").split (",")) {
                if (part.strip () != "") {
                    storage_ids += part.strip ();
                }
            }
            if (ids.length > 0 || storage_ids.length > 0) {
                Background.run ("pool-add-members", () => { api.update_pool (pool, null, ids, storage_ids); },
                                reload_after ("Add to pool", load_members));
            }
        }
        dialog.destroy ();
    }

    // -- high availability -------------------------------------------------

    private Gtk.Widget ha_page () {
        ha = new SimpleList ({ "Resource", "Requested state", "Current", "Node", "Max restart", "Max relocate",
                               "Comment" }, 6);
        var add = button ("Add...", () => edit_ha (null));
        var edit = button ("Edit...", () => edit_ha (ha.selected ()));
        ha.view.row_activated.connect (() => edit_ha (ha.selected ()));
        var remove = button ("Remove", () => {
            var sid = ha.selected ();
            if (sid == null || !Dialogs.confirm (this, "Remove", "Take %s out of HA management?".printf (sid))) {
                return;
            }
            Background.run ("ha-del", () => { api.delete_ha_resource (sid); }, reload_after ("Remove HA resource", load_ha));
        }, true);
        var note = new Gtk.Label ("HA restarts a guest elsewhere when its node fails. It needs a cluster of at least "
                                  + "three votes and storage every node can reach.");
        note.xalign = 0;
        note.wrap = true;
        note.get_style_context ().add_class ("dim-label");
        return column ({ ha, row ({ add, edit }, { remove }), note }, 0);
    }

    private void load_ha () {
        JsonValue[] rows = {};
        JsonValue[] states = {};
        Background.run ("ha", () => {
            rows = api.ha_resources ();
            try {
                states = api.ha_status ();
            } catch (ApiError e) {
            }
        }, (problem) => {
            ha.store.clear ();
            if (problem != null) {
                say ("HA: %s".printf (problem), true);
                return;
            }
            foreach (var res in rows) {
                var sid = res.get_str ("sid");
                string current = "", node = "";
                foreach (var state in states) {
                    if (state.get_str ("sid") == sid) {
                        current = state.get_str ("state");
                        node = state.get_str ("node");
                    }
                }
                ha.append ({ sid, res.get_str ("state", "started"), current, node,
                             res.get_str ("max_restart", "1"), res.get_str ("max_relocate", "1"),
                             res.get_str ("comment") });
            }
        });
    }

    private void edit_ha (string? sid) {
        string state = "started", restart = "1", relocate = "1", comment = "";
        if (sid != null) {
            Gtk.TreeModel model;
            Gtk.TreeIter iter;
            if (ha.view.get_selection ().get_selected (out model, out iter)) {
                model.get (iter, 1, out state, 4, out restart, 5, out relocate, 6, out comment);
            }
        }
        var dialog = new Gtk.Dialog.with_buttons (sid == null ? "Add HA Resource" : "Edit %s".printf (sid), this,
                                                  Gtk.DialogFlags.MODAL, "Cancel", Gtk.ResponseType.CANCEL,
                                                  sid == null ? "Add" : "Save", Gtk.ResponseType.OK);
        var grid = new FormGrid ();
        var id_entry = new Gtk.Entry ();
        id_entry.placeholder_text = "100";
        id_entry.text = sid != null ? sid : "";
        id_entry.sensitive = sid == null;
        grid.add_row ("Guest ID", id_entry, "A VM or container ID; vm: or ct: is worked out from it");
        var state_combo = Forms.choices ({
            { "started", "started" }, { "stopped", "stopped" }, { "ignored", "ignored" }, { "disabled", "disabled" },
        }, state);
        grid.add_row ("Requested state", state_combo);
        var restart_spin = Forms.spin (0, 10, 1, double.parse (restart));
        grid.add_row ("Max restart", restart_spin, "Restarts on the same node before relocating");
        var relocate_spin = Forms.spin (0, 10, 1, double.parse (relocate));
        grid.add_row ("Max relocate", relocate_spin);
        var comment_entry = new Gtk.Entry ();
        comment_entry.text = comment;
        grid.add_row ("Comment", comment_entry);
        dialog.get_content_area ().pack_start (grid, true, true, 0);
        Theme.decorate (dialog);
        dialog.show_all ();
        if (dialog.run () == Gtk.ResponseType.OK) {
            var new_state = state_combo.active_id ?? "started";
            var max_restart = (int) restart_spin.value;
            var max_relocate = (int) relocate_spin.value;
            var text = comment_entry.text.strip ();
            if (sid == null) {
                var id = id_entry.text.strip ();
                var resource = id;
                if (Forms.digits (id)) {
                    resource = "vm:%s".printf (id);
                    main.sidebar.guests.foreach ((key, guest) => {
                        if (guest.vmid.to_string () == id && guest.is_container) {
                            resource = "ct:%s".printf (id);
                        }
                    });
                }
                Background.run ("ha-add", () => {
                    api.add_ha_resource (resource, new_state, max_restart, max_relocate, text);
                }, reload_after ("Add HA resource", load_ha));
            } else {
                var data = new FormData ().add ("state", new_state).add_int ("max_restart", max_restart)
                    .add_int ("max_relocate", max_relocate);
                if (text != "") {
                    data.add ("comment", text);
                } else {
                    data.add ("delete", "comment");
                }
                Background.run ("ha-edit", () => { api.update_ha_resource (sid, data); },
                                reload_after ("Save HA resource", load_ha));
            }
        }
        dialog.destroy ();
    }

    // -- options -----------------------------------------------------------

    private Gtk.Widget options_page () {
        var grid = new FormGrid ();
        keyboard = new Gtk.Entry ();
        keyboard.placeholder_text = "en-us";
        grid.add_row ("Keyboard layout", keyboard, "For VNC consoles in the web interface");
        console_viewer = Forms.choices ({
            { "", "Default (xterm.js for containers, noVNC for VMs)" }, { "html5", "noVNC" },
            { "xtermjs", "xterm.js" }, { "vv", "SPICE (remote-viewer)" }, { "applet", "Java applet" },
        }, "");
        grid.add_row ("Web console", console_viewer);
        email_from = new Gtk.Entry ();
        email_from.placeholder_text = "root@$hostname";
        grid.add_row ("Email from", email_from);
        mac_prefix = new Gtk.Entry ();
        mac_prefix.placeholder_text = "BC:24:11";
        grid.add_row ("MAC prefix", mac_prefix, "Prefix for generated MAC addresses");
        grid.add_heading ("Migration");
        migration_type = Forms.choices ({ { "", "secure (default)" }, { "secure", "secure" }, { "insecure", "insecure" } }, "");
        grid.add_row ("Type", migration_type, "insecure skips SSH encryption; only on a trusted network");
        migration_network = new Gtk.Entry ();
        migration_network.placeholder_text = "10.10.10.0/24";
        grid.add_row ("Network", migration_network, "A dedicated network for migration traffic");
        grid.add_heading ("High availability");
        ha_policy = Forms.choices ({
            { "", "conditional (default)" }, { "conditional", "conditional" }, { "freeze", "freeze" },
            { "failover", "failover" }, { "migrate", "migrate" },
        }, "");
        grid.add_row ("Shutdown policy", ha_policy, "What HA does with guests when their node is shut down");
        grid.add_heading ("New guest IDs");
        next_lower = Forms.spin (100, 999999999, 1, 100);
        grid.add_row ("Lowest", next_lower);
        next_upper = Forms.spin (100, 999999999, 1, 1000000);
        grid.add_row ("Highest", next_upper);
        grid.add_heading ("Tags");
        tag_style = new Gtk.Entry ();
        tag_style.placeholder_text = "shape=circle,ordering=config";
        grid.add_row ("Tag style", tag_style, "As the web interface's tag-style property");
        var save = button ("Apply Options", save_options);
        save.get_style_context ().add_class ("suggested-action");
        save.halign = Gtk.Align.START;
        grid.add_wide (save);
        var scroll = new Gtk.ScrolledWindow (null, null);
        scroll.hscrollbar_policy = Gtk.PolicyType.NEVER;
        scroll.add (grid);
        return scroll;
    }

    private void load_options () {
        JsonValue? fresh = null;
        Background.run ("dc-options", () => { fresh = api.cluster_options (); }, (problem) => {
            if (problem != null) {
                say (problem, true);
                return;
            }
            options = fresh;
            keyboard.text = fresh.get_str ("keyboard");
            console_viewer.active_id = fresh.get_str ("console");
            email_from.text = fresh.get_str ("email_from");
            mac_prefix.text = fresh.get_str ("mac_prefix");
            var migration = Devices.parse_pairs (fresh.get_str ("migration"));
            migration_type.active_id = Devices.get_pair (migration, "type", "");
            migration_network.text = Devices.get_pair (migration, "network", "");
            var hapairs = Devices.parse_pairs (fresh.get_str ("ha"));
            ha_policy.active_id = Devices.get_pair (hapairs, "shutdown_policy", "");
            var next = Devices.parse_pairs (fresh.get_str ("next-id"));
            next_lower.value = double.parse (Devices.get_pair (next, "lower", "100"));
            next_upper.value = double.parse (Devices.get_pair (next, "upper", "1000000"));
            tag_style.text = fresh.get_str ("tag-style");
        });
    }

    private void save_options () {
        var data = new FormData ();
        string[] cleared = {};
        string[,] plain = { { "keyboard", keyboard.text.strip () }, { "console", console_viewer.active_id ?? "" },
                            { "email_from", email_from.text.strip () }, { "mac_prefix", mac_prefix.text.strip () },
                            { "tag-style", tag_style.text.strip () } };
        for (int i = 0; i < plain.length[0]; i++) {
            if (plain[i, 1] != "") {
                if (plain[i, 1] != options.get_str (plain[i, 0])) {
                    data.add (plain[i, 0], plain[i, 1]);
                }
            } else if (options.has (plain[i, 0])) {
                cleared += plain[i, 0];
            }
        }
        var migration = Devices.parse_pairs (options.get_str ("migration"));
        var type = migration_type.active_id ?? "";
        migration = Devices.set_pair (migration, "type", type != "" ? type : (migration_network.text.strip () != "" ? "secure" : null));
        var network = migration_network.text.strip ();
        migration = Devices.set_pair (migration, "network", network != "" ? network : null);
        var migration_text = Devices.render_pairs (migration);
        if (migration_text != options.get_str ("migration")) {
            if (migration_text != "") {
                data.add ("migration", migration_text);
            } else {
                cleared += "migration";
            }
        }
        var hapairs = Devices.set_pair (Devices.parse_pairs (options.get_str ("ha")), "shutdown_policy",
                                        (ha_policy.active_id ?? "") != "" ? ha_policy.active_id : null);
        var ha_text = Devices.render_pairs (hapairs);
        if (ha_text != options.get_str ("ha")) {
            if (ha_text != "") {
                data.add ("ha", ha_text);
            } else {
                cleared += "ha";
            }
        }
        var lower = (int64) next_lower.value;
        var upper = (int64) next_upper.value;
        var next_text = lower == 100 && upper == 1000000 ? "" : "lower=%lld,upper=%lld".printf (lower, upper);
        if (next_text != options.get_str ("next-id")) {
            if (next_text != "") {
                data.add ("next-id", next_text);
            } else {
                cleared += "next-id";
            }
        }
        if (cleared.length > 0) {
            data.add ("delete", string.joinv (",", cleared));
        }
        if (data.is_empty ()) {
            say ("Nothing changed.");
            return;
        }
        var digest = options.get_str ("digest");
        if (digest != "") {
            data.add ("digest", digest);
        }
        Background.run ("dc-options-save", () => { api.set_cluster_options (data); },
                        reload_after ("Datacenter options", load_options));
    }

    // -- log ---------------------------------------------------------------

    private Gtk.Widget log_page () {
        log = new SimpleList ({ "Time", "Node", "Service", "User", "Message" }, 4);
        return column ({ log, row ({}, { button ("Refresh", load_log) }) }, 0);
    }

    private void load_log () {
        JsonValue[] rows = {};
        Background.run ("cluster-log", () => { rows = api.cluster_log (300); }, (problem) => {
            log.store.clear ();
            if (problem != null) {
                return;
            }
            for (int i = rows.length - 1; i >= 0; i--) {
                var entry = rows[i];
                log.append ({ Dialogs.timestamp (entry.get_int ("time")), entry.get_str ("node"), entry.get_str ("tag"),
                              entry.get_str ("user"), entry.get_str ("msg") });
            }
        });
    }
}

/* A scheduled backup job. */
public class BackupJobDialog : Gtk.Dialog {
    private JsonValue? existing;
    private Gtk.CheckButton enabled;
    private Gtk.Entry schedule;
    private Gtk.Entry node_entry;
    private Gtk.ComboBoxText storage;
    private Gtk.ComboBoxText selection;
    private Gtk.Entry vmids;
    private Gtk.Entry pool;
    private Gtk.ComboBoxText mode;
    private Gtk.ComboBoxText compress;
    private Gtk.Entry notes;
    private Gtk.Entry comment;
    private Gtk.CheckButton own_retention;
    private Gtk.SpinButton[] keep = {};
    private Gtk.Widget ok;

    public BackupJobDialog (Gtk.Window parent, ProxmoxApi api, JsonValue? existing) {
        Object (title: existing == null ? "Add Backup Job" : "Edit Backup Job", transient_for: parent, modal: true,
                use_header_bar: 0);
        this.existing = existing;
        set_default_size (540, -1);
        add_button ("Cancel", Gtk.ResponseType.CANCEL);
        ok = add_button (existing == null ? "Add" : "Save", Gtk.ResponseType.OK);
        ok.get_style_context ().add_class ("suggested-action");
        var grid = new FormGrid ();
        enabled = new Gtk.CheckButton.with_label ("Enabled");
        enabled.active = existing == null || existing.get ("enabled") == null || existing.get ("enabled").truthy ();
        grid.add_wide (enabled);
        schedule = text (grid, "Schedule", "schedule", "21:00", "Calendar events: 21:00, sat 02:30, mon..fri 23:00, */6:00");
        schedule.changed.connect (validate);
        if (schedule.text == "" && existing == null) {
            schedule.text = "21:00";
        }
        node_entry = text (grid, "Node", "node", "all nodes", "Only guests on this node");
        storage = new Gtk.ComboBoxText.with_entry ();
        ((Gtk.Entry) storage.get_child ()).text = value_of ("storage");
        ((Gtk.Entry) storage.get_child ()).changed.connect (validate);
        grid.add_row ("Storage", storage);
        selection = Forms.choices ({
            { "all", "All guests" }, { "include", "These guests" }, { "exclude", "All except these" },
            { "pool", "A pool" },
        }, existing == null ? "all" : (existing.has ("pool") ? "pool"
                                       : (existing.get ("all") != null && existing.get ("all").truthy ()
                                          ? (existing.has ("exclude") ? "exclude" : "all") : "include")));
        selection.changed.connect (validate);
        grid.add_row ("Guests", selection);
        vmids = new Gtk.Entry ();
        vmids.text = existing != null ? existing.get_str ("exclude", existing.get_str ("vmid")) : "";
        vmids.placeholder_text = "100,101,205";
        vmids.changed.connect (validate);
        grid.add_row ("Guest IDs", vmids);
        pool = text (grid, "Pool", "pool", "", null);
        pool.changed.connect (validate);
        mode = Forms.choices ({ { "snapshot", "Snapshot" }, { "suspend", "Suspend" }, { "stop", "Stop" } },
                              value_of ("mode", "snapshot"));
        grid.add_row ("Mode", mode);
        compress = Forms.choices ({ { "zstd", "ZSTD" }, { "lzo", "LZO" }, { "gzip", "GZIP" }, { "0", "None" } },
                                  value_of ("compress", "zstd"));
        grid.add_row ("Compression", compress);
        notes = text (grid, "Notes", "notes-template", "{{guestname}}", "{{guestname}}, {{node}}, {{vmid}}, {{cluster}}");
        if (existing == null) {
            notes.text = "{{guestname}}";
        }
        comment = text (grid, "Comment", "comment", "", null);
        grid.add_heading ("Retention");
        own_retention = new Gtk.CheckButton.with_label ("Override the storage's retention");
        own_retention.active = existing != null && existing.has ("prune-backups");
        own_retention.toggled.connect (validate);
        grid.add_wide (own_retention);
        var prune = Devices.parse_pairs (value_of ("prune-backups"));
        string[] names = { "keep-last", "keep-hourly", "keep-daily", "keep-weekly", "keep-monthly", "keep-yearly" };
        string[] labels = { "Keep last", "Keep hourly", "Keep daily", "Keep weekly", "Keep monthly", "Keep yearly" };
        for (int i = 0; i < names.length; i++) {
            var spin = Forms.spin (0, 100000, 1, double.parse (Devices.get_pair (prune, names[i], "0")));
            keep += spin;
            grid.add_row (labels[i], spin);
        }
        var scroll = new Gtk.ScrolledWindow (null, null);
        scroll.hscrollbar_policy = Gtk.PolicyType.NEVER;
        scroll.propagate_natural_height = true;
        scroll.max_content_height = 600;
        scroll.add (grid);
        get_content_area ().pack_start (scroll, true, true, 0);
        Theme.decorate (this);
        show_all ();
        validate ();

        JsonValue[] stores = {};
        Background.run ("backup-storages", () => { stores = api.storage_definitions (); }, (problem) => {
            foreach (var store in stores) {
                if ("backup" in store.get_str ("content").split (",")) {
                    storage.append (store.get_str ("storage"), store.get_str ("storage"));
                }
            }
        });
    }

    private string value_of (string key, string fallback = "") {
        return existing != null && existing.has (key) ? existing.get (key).as_string () : fallback;
    }

    private Gtk.Entry text (FormGrid grid, string label, string key, string placeholder, string? tooltip) {
        var entry = new Gtk.Entry ();
        entry.text = value_of (key);
        entry.placeholder_text = placeholder;
        grid.add_row (label, entry, tooltip);
        return entry;
    }

    private void validate () {
        var which = selection.active_id;
        vmids.sensitive = which == "include" || which == "exclude";
        pool.sensitive = which == "pool";
        foreach (var spin in keep) {
            spin.sensitive = own_retention.active;
        }
        var good = schedule.text.strip () != "" && ((Gtk.Entry) storage.get_child ()).text.strip () != "";
        if (vmids.sensitive && vmids.text.strip () == "") {
            good = false;
        }
        if (pool.sensitive && pool.text.strip () == "") {
            good = false;
        }
        ok.sensitive = good;
    }

    public FormData form () {
        var data = new FormData ();
        string[] cleared = {};
        data.add_int ("enabled", enabled.active ? 1 : 0);
        data.add ("schedule", schedule.text.strip ());
        data.add ("storage", ((Gtk.Entry) storage.get_child ()).text.strip ());
        var node = node_entry.text.strip ();
        if (node != "") {
            data.add ("node", node);
        } else if (existing != null && existing.has ("node")) {
            cleared += "node";
        }
        var ids = vmids.text.replace (" ", "").strip ();
        switch (selection.active_id) {
        case "include":
            data.add ("vmid", ids);
            data.add_int ("all", 0);
            cleared += "exclude";
            cleared += "pool";
            break;
        case "exclude":
            data.add_int ("all", 1);
            data.add ("exclude", ids);
            cleared += "vmid";
            cleared += "pool";
            break;
        case "pool":
            data.add ("pool", pool.text.strip ());
            data.add_int ("all", 0);
            cleared += "vmid";
            cleared += "exclude";
            break;
        default:
            data.add_int ("all", 1);
            cleared += "vmid";
            cleared += "exclude";
            cleared += "pool";
            break;
        }
        data.add ("mode", mode.active_id ?? "snapshot");
        data.add ("compress", compress.active_id ?? "zstd");
        if (notes.text.strip () != "") {
            data.add ("notes-template", notes.text.strip ());
        }
        if (comment.text.strip () != "") {
            data.add ("comment", comment.text.strip ());
        } else if (existing != null && existing.has ("comment")) {
            cleared += "comment";
        }
        if (own_retention.active) {
            int64[] values = {};
            foreach (var spin in keep) {
                values += (int64) spin.value;
            }
            var prune = StorageTypes.prune_value (values);
            data.add ("prune-backups", prune != "" ? prune : "keep-all=1");
        } else if (existing != null && existing.has ("prune-backups")) {
            cleared += "prune-backups";
        }
        if (existing != null) {
            string[] present = {};
            foreach (var key in cleared) {
                if (existing.has (key)) {
                    present += key;
                }
            }
            if (present.length > 0) {
                data.add ("delete", string.joinv (",", present));
            }
        }
        return data;
    }
}

}
