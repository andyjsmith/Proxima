/* Dialogs for the things done to a whole guest: back it up, restore a
 * backup, move it to another node. */

namespace Proxima {

/* Back a guest up now, as the web UI's "Backup now". */
public class BackupDialog : Gtk.Dialog {
    private StoragePicker storage;
    private Gtk.ComboBoxText mode_combo;
    private Gtk.ComboBoxText compress_combo;
    private Gtk.Entry notes_entry;
    private Gtk.CheckButton protect_check;
    private Gtk.CheckButton prune_check;

    public BackupDialog (Gtk.Window parent, ProxmoxApi api, Guest guest) {
        Object (title: "Back Up %s".printf (guest.label), transient_for: parent, modal: true, use_header_bar: 0);
        set_default_size (460, -1);
        add_button ("Cancel", Gtk.ResponseType.CANCEL);
        var ok = add_button ("Back Up", Gtk.ResponseType.OK);
        ok.get_style_context ().add_class ("suggested-action");
        var grid = new FormGrid ();
        storage = new StoragePicker (api, "backup");
        storage.load (guest.node);
        grid.add_row ("Storage", storage);
        mode_combo = Forms.choices ({
            { "snapshot", "Snapshot" }, { "suspend", "Suspend" }, { "stop", "Stop" },
        }, "snapshot");
        grid.add_row ("Mode", mode_combo, "Snapshot backs up a running guest without stopping it. Stop gives "
                                          + "the most consistent backup, at the cost of downtime.");
        compress_combo = Forms.choices ({
            { "zstd", "ZSTD (fast and good)" }, { "lzo", "LZO (fastest)" }, { "gzip", "GZIP (good)" },
            { "0", "None" },
        }, "zstd");
        grid.add_row ("Compression", compress_combo, "Ignored on a Proxmox Backup Server, which compresses itself");
        notes_entry = new Gtk.Entry ();
        notes_entry.text = "{{guestname}}";
        grid.add_row ("Notes", notes_entry, "{{guestname}}, {{node}}, {{vmid}} and {{cluster}} are filled in");
        protect_check = new Gtk.CheckButton.with_label ("Protected");
        grid.add_wide (protect_check, "Never pruned, and cannot be deleted until this is cleared");
        prune_check = new Gtk.CheckButton.with_label ("Prune older backups by the storage's retention");
        grid.add_wide (prune_check);
        get_content_area ().pack_start (grid, true, true, 0);
        Theme.decorate (this);
        show_all ();
    }

    public string storage_id { owned get { return storage.storage; } }
    public string mode { owned get { return mode_combo.active_id ?? "snapshot"; } }
    public string compress { owned get { return compress_combo.active_id ?? "zstd"; } }
    public string notes { owned get { return notes_entry.text; } }
    public bool protect { get { return protect_check.active; } }
    public bool prune { get { return prune_check.active; } }
}

/* Restore a backup: over the guest it came from, or as a new one. */
public class RestoreDialog : Gtk.Dialog {
    private string kind;
    private Gtk.Entry vmid_entry;
    private StoragePicker storage;
    private Gtk.CheckButton unique_check;
    private Gtk.CheckButton start_check;
    private Gtk.Label message;
    private Gtk.Widget ok;
    private int64 original;
    private HashTable<string, Guest> existing;

    public RestoreDialog (Gtk.Window parent, ProxmoxApi api, string node, string volid, int64 original,
                          HashTable<string, Guest> existing) {
        Object (title: "Restore %s".printf (GuestConfig.volume_name (volid)), transient_for: parent, modal: true,
                use_header_bar: 0);
        this.kind = GuestConfig.backup_kind (volid);
        this.original = original;
        this.existing = existing;
        set_default_size (480, -1);
        add_button ("Cancel", Gtk.ResponseType.CANCEL);
        ok = add_button ("Restore", Gtk.ResponseType.OK);
        ok.get_style_context ().add_class ("suggested-action");
        var grid = new FormGrid ();
        grid.add_row ("Backup", new Gtk.Label (GuestConfig.volume_name (volid)) { xalign = 0, selectable = true,
                                                                                ellipsize = Pango.EllipsizeMode.MIDDLE });
        grid.add_row ("Type", new Gtk.Label (kind == "lxc" ? "Container" : "Virtual machine") { xalign = 0 });
        vmid_entry = new Gtk.Entry ();
        vmid_entry.text = original > 0 ? original.to_string () : "";
        vmid_entry.changed.connect (validate);
        grid.add_row (kind == "lxc" ? "CT ID" : "VM ID", vmid_entry, "The original's ID overwrites it; a free ID "
                                                                       + "makes a new guest");
        storage = new StoragePicker (api, kind == "lxc" ? "rootdir" : "images", true, "Where the backup says");
        storage.load (node);
        grid.add_row ("Storage", storage, "Where the restored disks go");
        unique_check = new Gtk.CheckButton.with_label ("Unique: new MAC addresses");
        unique_check.toggled.connect (validate);
        grid.add_wide (unique_check, "So the restored copy can run beside the original");
        start_check = new Gtk.CheckButton.with_label ("Start after restoring");
        grid.add_wide (start_check);
        message = grid.add_note ("");
        get_content_area ().pack_start (grid, true, true, 0);
        Theme.decorate (this);
        show_all ();
        validate ();
        if (original <= 0) {
            int64 next = -1;
            Background.run ("nextid", () => { next = api.next_vmid (); }, (problem) => {
                if (next > 0 && vmid_entry.text == "") {
                    vmid_entry.text = next.to_string ();
                }
            });
        }
    }

    private Guest? target () {
        foreach (var guest in existing.get_values ()) {
            if (guest.vmid == vmid) {
                return guest;
            }
        }
        return null;
    }

    private void validate () {
        var text = vmid_entry.text.strip ();
        var problem = "";
        var hint = "";
        if (!Forms.digits (text)) {
            problem = text == "" ? "" : "The ID must be a number.";
        } else if (vmid < 100) {
            problem = "Proxmox reserves IDs below 100.";
        } else {
            var guest = target ();
            if (guest != null) {
                if (guest.kind != kind) {
                    problem = "%lld is a %s; a %s backup cannot be restored over it.".printf (
                        vmid, guest.is_container ? "container" : "VM", kind == "lxc" ? "container" : "VM");
                } else if (guest.running) {
                    problem = "%s is running. Stop it before restoring over it.".printf (guest.label);
                } else {
                    hint = "This overwrites %s and every disk it has.".printf (guest.label);
                }
            }
        }
        if (problem != "") {
            Forms.say (message, problem);
        } else {
            Forms.say (message, hint, hint != "");
        }
        ok.sensitive = problem == "" && Forms.digits (text);
    }

    public int64 vmid { get { return int64.parse (vmid_entry.text.strip ()); } }
    public bool overwrite { get { return target () != null; } }
    public string? storage_id { owned get { return storage.storage != "" ? storage.storage : null; } }
    public bool unique { get { return unique_check.active; } }
    public bool start { get { return start_check.active; } }
    public string backup_kind { owned get { return kind; } }
}

/* One guest's backups, across every backup storage its node sees. */
public class GuestBackupsDialog : Gtk.Dialog {
    private Busy busy;
    private MainWindow main;
    private ProxmoxApi api;
    private Guest guest;
    private Gtk.ListStore store;   // volid, storage, date, size, notes, ctime
    private Gtk.TreeView view;
    private Gtk.Label status;

    public GuestBackupsDialog (MainWindow main, ProxmoxApi api, Guest guest) {
        Object (title: "Backups - %s".printf (guest.label), transient_for: main, modal: true, use_header_bar: 0);
        this.main = main;
        this.api = api;
        this.guest = guest;
        set_default_size (780, 420);
        add_button ("Close", Gtk.ResponseType.CLOSE);

        store = new Gtk.ListStore (6, typeof (string), typeof (string), typeof (string), typeof (string),
                                   typeof (string), typeof (int64));
        view = new Gtk.TreeView.with_model (store);
        string[] titles = { "", "Storage", "Date", "Size", "Notes" };
        for (int i = 1; i < titles.length; i++) {
            var renderer = new Gtk.CellRendererText ();
            renderer.ellipsize = Pango.EllipsizeMode.END;
            var column = new Gtk.TreeViewColumn.with_attributes (titles[i], renderer, "text", i);
            column.resizable = true;
            column.expand = i == 4;
            column.sort_column_id = i == 2 ? 5 : i;
            view.append_column (column);
        }
        view.tooltip_column = 0;
        view.row_activated.connect (() => restore ());

        var backup = new Gtk.Button.with_label ("Back Up Now...");
        backup.clicked.connect (() => {
            main.backup_guest (guest.key, () => load ());
        });
        var restore_button = new Gtk.Button.with_label ("Restore...");
        restore_button.clicked.connect (restore);
        var remove = new Gtk.Button.with_label ("Delete");
        remove.get_style_context ().add_class ("destructive-action");
        remove.clicked.connect (delete_selected);
        var actions = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6);
        actions.pack_start (backup, false, false, 0);
        actions.pack_start (restore_button, false, false, 0);
        actions.pack_end (remove, false, false, 0);

        status = new Gtk.Label (null);
        status.xalign = 0;
        var scroll = new Gtk.ScrolledWindow (null, null);
        scroll.shadow_type = Gtk.ShadowType.IN;
        scroll.add (view);
        var box = get_content_area ();
        box.spacing = 6;
        box.border_width = 8;
        busy = new Busy (scroll);
        box.pack_start (busy, true, true, 0);
        box.pack_start (actions, false, false, 0);
        box.pack_start (status, false, false, 0);
        Theme.decorate (this);
        show_all ();
        load ();
    }

    private void load () {
        status.label = "Looking through the backup storages...";
        JsonValue[] found = {};
        string[] origins = {};
        busy.fetch ("guest-backups", () => {
            foreach (var row in api.node_storages (guest.node, "backup")) {
                var id = row.get_str ("storage");
                try {
                    foreach (var item in api.storage_content (guest.node, id, "backup", guest.vmid)) {
                        found += item;
                        origins += id;
                    }
                } catch (ApiError e) {
                    // One storage that will not answer hides only its own.
                }
            }
        }, (problem) => {
            store.clear ();
            if (problem != null) {
                Forms.say (status, problem);
                return;
            }
            for (int i = 0; i < found.length; i++) {
                var row = found[i];
                if (row.get_int ("vmid") != guest.vmid) {
                    continue;
                }
                Gtk.TreeIter iter;
                store.append (out iter);
                var notes = row.get_str ("notes").split ("\n")[0];
                if (row.get ("protected") != null && row.get ("protected").truthy ()) {
                    notes = "[protected] " + notes;
                }
                store.set (iter, 0, row.get_str ("volid"), 1, origins[i], 2, Dialogs.timestamp (row.get_int ("ctime")),
                           3, GuestConfig.human_size (row.get_int ("size")), 4, notes, 5, row.get_int ("ctime"));
            }
            store.set_sort_column_id (5, Gtk.SortType.DESCENDING);
            var count = store.iter_n_children (null);
            status.label = count == 0 ? "No backups of %s.".printf (guest.label)
                                      : "%d backup%s".printf (count, count == 1 ? "" : "s");
        });
    }

    private bool selected (out string volid, out string storage) {
        volid = "";
        storage = "";
        Gtk.TreeModel model;
        Gtk.TreeIter iter;
        if (!view.get_selection ().get_selected (out model, out iter)) {
            return false;
        }
        model.get (iter, 0, out volid, 1, out storage);
        return true;
    }

    private void restore () {
        string volid, storage;
        if (selected (out volid, out storage)) {
            main.restore_backup (api, guest.node, volid, guest.vmid, () => load ());
        }
    }

    private void delete_selected () {
        string volid, storage;
        if (!selected (out volid, out storage)) {
            return;
        }
        if (!Dialogs.confirm (this, "Delete", "Permanently delete the backup %s?".printf (GuestConfig.volume_name (volid)))) {
            return;
        }
        JsonValue? reply = null;
        Background.run ("delete-backup", () => { reply = api.delete_volume (guest.node, storage, volid); },
                        (problem) => {
            if (problem != null) {
                Dialogs.error (this, "Could not delete", problem);
                return;
            }
            main.watch_node_task (api, guest.node, "Delete backup", reply, (failure) => load ());
        });
    }
}

/* Move a guest to another node in the cluster. */
public class MigrateDialog : Gtk.Dialog {
    private Guest guest;
    private Gtk.ComboBoxText target_combo;
    private Gtk.CheckButton live_check;
    private StoragePicker storage;
    private Gtk.Label message;
    private Gtk.Widget ok;
    private JsonValue? check_result;
    private ProxmoxApi api;

    public MigrateDialog (Gtk.Window parent, ProxmoxApi api, Guest guest) {
        Object (title: "Migrate %s".printf (guest.label), transient_for: parent, modal: true, use_header_bar: 0);
        this.api = api;
        this.guest = guest;
        set_default_size (480, -1);
        add_button ("Cancel", Gtk.ResponseType.CANCEL);
        ok = add_button ("Migrate", Gtk.ResponseType.OK);
        ok.get_style_context ().add_class ("suggested-action");
        ok.sensitive = false;
        var grid = new FormGrid ();
        grid.add_row ("From", new Gtk.Label (guest.node) { xalign = 0 });
        target_combo = new Gtk.ComboBoxText ();
        target_combo.changed.connect (on_target);
        grid.add_row ("To node", target_combo);
        live_check = new Gtk.CheckButton.with_label (guest.is_container ? "Restart mode (stop, move, start)"
                                                                         : "Online (live migration)");
        live_check.active = guest.running;
        live_check.sensitive = guest.running;
        if (guest.is_container) {
            live_check.toggled.connect (on_target);
        }
        grid.add_wide (live_check, guest.is_container
                       ? "A running container cannot move live: it is shut down, moved and started again."
                       : "The VM keeps running while its memory is copied across.");
        storage = new StoragePicker (api, guest.is_container ? "rootdir" : "images", true, "Same as now");
        grid.add_row ("Target storage", storage, "Only for disks on local storage, which have to be copied");
        message = grid.add_note ("");
        get_content_area ().pack_start (grid, true, true, 0);
        Theme.decorate (this);
        show_all ();

        Node[] nodes = {};
        Background.run ("migrate-nodes", () => { nodes = api.nodes (); }, (problem) => {
            foreach (var node in nodes) {
                if (node.name != guest.node && node.online) {
                    target_combo.append (node.name, node.name);
                }
            }
            if (target_combo.active_id == null) {
                target_combo.active = 0;
            }
            if (nodes.length > 0 && target_combo.active_id == null) {
                Forms.say (message, "There is no other online node to migrate to.");
            }
        });
    }

    private void on_target () {
        var target = target_combo.active_id;
        if (target == null) {
            return;
        }
        storage.load (target);
        ok.sensitive = false;
        if (guest.is_container) {
            Forms.say (message, guest.running && !live_check.active ? "Turn on restart mode to move a running container." : "", true);
            ok.sensitive = !guest.running || live_check.active;
            return;
        }
        Forms.say (message, "Checking...", false);
        JsonValue? result = null;
        Background.run ("migrate-check", () => { result = api.migrate_check (guest.node, guest.vmid, target); },
                        (problem) => {
            if (target != target_combo.active_id) {
                return;
            }
            check_result = result;
            if (problem != null) {
                Forms.say (message, problem);
                return;
            }
            string[] notes = {};
            var blocked = false;
            var refused = result.get_object ("not_allowed_nodes").get (target);
            if (refused != null && refused.is_object) {
                var storages = refused.get_array ("unavailable_storages").string_items ();
                if (storages.length > 0) {
                    notes += "Storage not on %s: %s. Choose a target storage.".printf (target, string.joinv (", ", storages));
                }
                var mapped = refused.get_array ("unavailable-resources").string_items ();
                if (mapped.length > 0) {
                    notes += "Mapped devices missing on %s: %s.".printf (target, string.joinv (", ", mapped));
                    blocked = true;
                }
            }
            var local_resources = result.get_array ("local_resources").string_items ();
            if (local_resources.length > 0) {
                notes += "Passed-through devices pin it here: %s.".printf (string.joinv (", ", local_resources));
                blocked = guest.running;
            }
            var local_disks = result.get_array ("local_disks").items ();
            if (local_disks.length > 0) {
                notes += "%d disk%s on local storage will be copied, which takes a while.".printf (
                    local_disks.length, local_disks.length == 1 ? "" : "s");
            }
            Forms.say (message, string.joinv ("\n", notes), blocked);
            ok.sensitive = !blocked;
        });
    }

    public string target { owned get { return target_combo.active_id ?? ""; } }
    public bool live { get { return live_check.active && live_check.sensitive; } }
    public string? target_storage { owned get { return storage.storage != "" ? storage.storage : null; } }
    public bool with_local_disks {
        get { return check_result != null && check_result.get_array ("local_disks").length > 0; }
    }
}

}
