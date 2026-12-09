/* The datacenter's storage definitions: what each storage ID means -- a
 * local directory, an NFS export, an SMB share, a Proxmox Backup Server
 * datastore, a volume group, a ZFS pool -- what may be kept on it, which
 * nodes see it, and how many backups it holds on to. */

namespace Proxima {

namespace StorageTypes {
    public const string[,] KINDS = {
        { "dir", "Directory" },
        { "nfs", "NFS" },
        { "cifs", "SMB/CIFS" },
        { "pbs", "Proxmox Backup Server" },
        { "lvm", "LVM" },
        { "lvmthin", "LVM-Thin" },
        { "zfspool", "ZFS" },
        { "btrfs", "BTRFS" },
        { "iscsi", "iSCSI" },
    };

    public const string[,] CONTENT = {
        { "images", "Disk image" },
        { "rootdir", "Container" },
        { "iso", "ISO image" },
        { "vztmpl", "Container template" },
        { "backup", "VZDump backup file" },
        { "snippets", "Snippets" },
        { "import", "Import" },
    };

    public string label (string kind) {
        for (int i = 0; i < KINDS.length[0]; i++) {
            if (KINDS[i, 0] == kind) {
                return KINDS[i, 1];
            }
        }
        return kind;
    }

    /* What a type can hold. */
    public string[] content_for (string kind) {
        switch (kind) {
        case "dir":
        case "nfs":
        case "cifs":
        case "btrfs":
            return { "images", "rootdir", "iso", "vztmpl", "backup", "snippets", "import" };
        case "pbs":
            return { "backup" };
        case "iscsi":
            return { "images" };
        default:
            return { "images", "rootdir" };
        }
    }

    /* "keep-last=3,keep-daily=7" from the spins' values; "" keeps all. */
    public string prune_value (int64[] values) {
        string[] names = { "keep-last", "keep-hourly", "keep-daily", "keep-weekly", "keep-monthly", "keep-yearly" };
        string[] parts = {};
        for (int i = 0; i < names.length && i < values.length; i++) {
            if (values[i] > 0) {
                parts += "%s=%lld".printf (names[i], values[i]);
            }
        }
        return string.joinv (",", parts);
    }
}

public class StorageConfigDialog : Gtk.Dialog {
    private ProxmoxApi api;
    private string node;
    private Gtk.ListStore store;     // id, type label, content, where, shared, enabled, type, nodes
    private Gtk.TreeView view;
    private Gtk.Label status;

    public StorageConfigDialog (Gtk.Window parent, ProxmoxApi api, string node) {
        Object (title: "Datacenter Storage", transient_for: parent, modal: true, use_header_bar: 0);
        this.api = api;
        this.node = node;
        set_default_size (900, 480);
        add_button ("Close", Gtk.ResponseType.CLOSE);

        store = new Gtk.ListStore (8, typeof (string), typeof (string), typeof (string), typeof (string),
                                   typeof (string), typeof (string), typeof (string), typeof (string));
        view = new Gtk.TreeView.with_model (store);
        string[] titles = { "ID", "Type", "Content", "Location", "Shared", "Enabled", "", "Nodes" };
        foreach (var i in new int[] { 0, 1, 2, 3, 7, 4, 5 }) {
            var renderer = new Gtk.CellRendererText ();
            renderer.ellipsize = Pango.EllipsizeMode.END;
            var column = new Gtk.TreeViewColumn.with_attributes (titles[i], renderer, "text", i);
            column.resizable = true;
            column.expand = i == 2 || i == 3;
            view.append_column (column);
        }
        view.row_activated.connect (() => edit_selected ());

        var add_button = new Gtk.MenuButton ();
        add_button.label = "Add";
        var add_menu = new Gtk.Menu ();
        for (int i = 0; i < StorageTypes.KINDS.length[0]; i++) {
            var kind = StorageTypes.KINDS[i, 0];
            var item = new Gtk.MenuItem.with_label (StorageTypes.KINDS[i, 1]);
            item.activate.connect (() => add_storage (kind));
            add_menu.append (item);
        }
        add_menu.show_all ();
        add_button.popup = add_menu;
        var edit = new Gtk.Button.with_label ("Edit...");
        edit.clicked.connect (edit_selected);
        var toggle = new Gtk.Button.with_label ("Enable/Disable");
        toggle.clicked.connect (toggle_selected);
        var remove = new Gtk.Button.with_label ("Remove");
        remove.get_style_context ().add_class ("destructive-action");
        remove.tooltip_text = "Remove the definition. Nothing stored on it is deleted.";
        remove.clicked.connect (remove_selected);
        var actions = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6);
        actions.pack_start (add_button, false, false, 0);
        actions.pack_start (edit, false, false, 0);
        actions.pack_start (toggle, false, false, 0);
        actions.pack_end (remove, false, false, 0);

        status = new Gtk.Label (null);
        status.xalign = 0;
        status.wrap = true;
        var scroll = new Gtk.ScrolledWindow (null, null);
        scroll.shadow_type = Gtk.ShadowType.IN;
        scroll.add (view);
        var box = get_content_area ();
        box.spacing = 6;
        box.border_width = 8;
        box.pack_start (scroll, true, true, 0);
        box.pack_start (actions, false, false, 0);
        box.pack_start (status, false, false, 0);
        Theme.decorate (this);
        show_all ();
        load ();
    }

    private void load () {
        JsonValue[] rows = {};
        Background.run ("storage-config", () => { rows = api.storage_definitions (); }, (problem) => {
            store.clear ();
            if (problem != null) {
                Forms.say (status, problem);
                return;
            }
            foreach (var row in rows) {
                var type = row.get_str ("type");
                string where;
                switch (type) {
                case "nfs": where = "%s:%s".printf (row.get_str ("server"), row.get_str ("export")); break;
                case "cifs": where = "//%s/%s".printf (row.get_str ("server"), row.get_str ("share")); break;
                case "pbs": where = "%s, datastore %s".printf (row.get_str ("server"), row.get_str ("datastore")); break;
                case "lvm": where = "volume group %s".printf (row.get_str ("vgname")); break;
                case "lvmthin": where = "%s/%s".printf (row.get_str ("vgname"), row.get_str ("thinpool")); break;
                case "zfspool": where = "pool %s".printf (row.get_str ("pool")); break;
                case "iscsi": where = "%s %s".printf (row.get_str ("portal"), row.get_str ("target")); break;
                default: where = row.get_str ("path"); break;
                }
                var disabled = row.get ("disable") != null && row.get ("disable").truthy ();
                var shared = row.get ("shared") != null && row.get ("shared").truthy ();
                Gtk.TreeIter iter;
                store.append (out iter);
                store.set (iter, 0, row.get_str ("storage"), 1, StorageTypes.label (type), 2, row.get_str ("content"),
                           3, where, 4, shared ? "yes" : "", 5, disabled ? "no" : "yes", 6, type,
                           7, row.get_str ("nodes", "all"));
            }
            store.set_sort_column_id (0, Gtk.SortType.ASCENDING);
        });
    }

    private bool selected (out string id, out string type, out bool enabled) {
        id = "";
        type = "";
        enabled = true;
        Gtk.TreeModel model;
        Gtk.TreeIter iter;
        if (!view.get_selection ().get_selected (out model, out iter)) {
            return false;
        }
        string state;
        model.get (iter, 0, out id, 6, out type, 5, out state);
        enabled = state == "yes";
        return true;
    }

    private void add_storage (string kind) {
        var dialog = new StorageEditDialog (this, api, node, kind, null);
        if (dialog.run () == Gtk.ResponseType.OK) {
            var form = dialog.form ();
            Background.run ("create-storage", () => { api.create_storage (form); }, (problem) => {
                if (problem != null) {
                    Dialogs.error (this, "Could not add the storage", problem);
                }
                load ();
            });
        }
        dialog.destroy ();
    }

    private void edit_selected () {
        string id, type;
        bool enabled;
        if (!selected (out id, out type, out enabled)) {
            return;
        }
        JsonValue? existing = null;
        Background.run ("storage-def", () => { existing = api.storage_definition (id); }, (problem) => {
            if (problem != null) {
                Dialogs.error (this, "Could not read %s".printf (id), problem);
                return;
            }
            var dialog = new StorageEditDialog (this, api, node, type, existing);
            if (dialog.run () == Gtk.ResponseType.OK) {
                var form = dialog.form ();
                Background.run ("update-storage", () => { api.update_storage (id, form); }, (failure) => {
                    if (failure != null) {
                        Dialogs.error (this, "Could not save %s".printf (id), failure);
                    }
                    load ();
                });
            }
            dialog.destroy ();
        });
    }

    private void toggle_selected () {
        string id, type;
        bool enabled;
        if (!selected (out id, out type, out enabled)) {
            return;
        }
        var form = new FormData ();
        if (enabled) {
            form.add_int ("disable", 1);
        } else {
            form.add ("delete", "disable");
        }
        Background.run ("toggle-storage", () => { api.update_storage (id, form); }, (problem) => {
            if (problem != null) {
                Dialogs.error (this, "Could not change %s".printf (id), problem);
            }
            load ();
        });
    }

    private void remove_selected () {
        string id, type;
        bool enabled;
        if (!selected (out id, out type, out enabled)) {
            return;
        }
        if (!Dialogs.confirm (this, "Remove", "Remove the storage definition %s?\n\n".printf (id)
                              + "The data on it is not deleted, but guests whose disks are on it will not start "
                              + "until it is defined again.")) {
            return;
        }
        Background.run ("remove-storage", () => { api.delete_storage (id); }, (problem) => {
            if (problem != null) {
                Dialogs.error (this, "Could not remove %s".printf (id), problem);
            }
            load ();
        });
    }
}

/* Add or edit one storage definition. */
public class StorageEditDialog : Gtk.Dialog {
    private ProxmoxApi api;
    private string node;
    private string kind;
    private JsonValue? existing;
    private Gtk.Widget ok;
    private Gtk.Label message;

    private Gtk.Entry id_entry;
    private Gtk.Entry nodes_entry;
    private Gtk.CheckButton enabled_check;
    private Gtk.CheckButton? shared_check;
    private HashTable<string, Gtk.CheckButton> content_checks = new HashTable<string, Gtk.CheckButton> (str_hash,
                                                                                                         str_equal);
    private HashTable<string, Gtk.Entry> fields = new HashTable<string, Gtk.Entry> (str_hash, str_equal);
    private HashTable<string, Gtk.ComboBoxText> scanned = new HashTable<string, Gtk.ComboBoxText> (str_hash,
                                                                                                     str_equal);
    private Gtk.CheckButton? sparse_check;
    private Gtk.SpinButton[] prune_spins = {};

    public StorageEditDialog (Gtk.Window parent, ProxmoxApi api, string node, string kind, JsonValue? existing) {
        Object (title: (existing == null ? "Add %s Storage" : "Edit %s Storage").printf (StorageTypes.label (kind)),
                transient_for: parent, modal: true, use_header_bar: 0);
        this.api = api;
        this.node = node;
        this.kind = kind;
        this.existing = existing;
        set_default_size (560, -1);
        add_button ("Cancel", Gtk.ResponseType.CANCEL);
        ok = add_button (existing == null ? "Add" : "Save", Gtk.ResponseType.OK);
        ok.get_style_context ().add_class ("suggested-action");

        var grid = new FormGrid ();
        id_entry = new Gtk.Entry ();
        id_entry.text = value_of ("storage");
        id_entry.sensitive = existing == null;
        id_entry.changed.connect (validate);
        grid.add_row ("ID", id_entry, "How guests and backups refer to this storage");

        switch (kind) {
        case "dir":
        case "btrfs":
            text_field (grid, "path", "Directory", "/mnt/data", true);
            break;
        case "nfs":
            text_field (grid, "server", "Server", "nas.example.com", true);
            scan_field (grid, "export", "Export", "nfs");
            text_field (grid, "options", "Mount options", "vers=4.2", false);
            break;
        case "cifs":
            text_field (grid, "server", "Server", "nas.example.com", true);
            text_field (grid, "username", "Username", "", false);
            password_field (grid, "password", "Password");
            text_field (grid, "domain", "Domain", "", false);
            scan_field (grid, "share", "Share", "cifs");
            text_field (grid, "subdir", "Subdirectory", "", false);
            break;
        case "pbs":
            text_field (grid, "server", "Server", "pbs.example.com", true);
            text_field (grid, "username", "Username", "backup@pbs", false);
            password_field (grid, "password", "Password or token secret");
            text_field (grid, "fingerprint", "Fingerprint", "if the certificate is self-signed", false);
            scan_field (grid, "datastore", "Datastore", "pbs");
            text_field (grid, "namespace", "Namespace", "the root", false);
            break;
        case "lvm":
            scan_field (grid, "vgname", "Volume group", "lvm");
            break;
        case "lvmthin":
            scan_field (grid, "vgname", "Volume group", "lvm");
            scan_field (grid, "thinpool", "Thin pool", "lvmthin");
            break;
        case "zfspool":
            scan_field (grid, "pool", "ZFS pool", "zfs");
            text_field (grid, "blocksize", "Block size", "16k", false);
            sparse_check = new Gtk.CheckButton.with_label ("Thin provisioning");
            sparse_check.active = value_of ("sparse") == "1";
            grid.add_wide (sparse_check, "Create volumes sparse, so they take space only as it is written");
            break;
        case "iscsi":
            text_field (grid, "portal", "Portal", "10.0.0.10", true);
            scan_field (grid, "target", "Target", "iscsi");
            break;
        }

        var content_set = value_of ("content").split (",");
        var allowed = StorageTypes.content_for (kind);
        if (allowed.length > 1) {
            grid.add_heading ("Content");
            var flow = new Gtk.FlowBox ();
            flow.selection_mode = Gtk.SelectionMode.NONE;
            flow.max_children_per_line = 3;
            for (int i = 0; i < StorageTypes.CONTENT.length[0]; i++) {
                var id = StorageTypes.CONTENT[i, 0];
                if (!(id in allowed)) {
                    continue;
                }
                var check = new Gtk.CheckButton.with_label (StorageTypes.CONTENT[i, 1]);
                check.active = existing != null ? id in content_set : (id == "images" || id == "rootdir");
                check.toggled.connect (validate);
                content_checks.insert (id, check);
                flow.add (check);
            }
            grid.add_wide (flow);
        }

        grid.add_heading ("Availability");
        nodes_entry = new Gtk.Entry ();
        nodes_entry.text = value_of ("nodes");
        nodes_entry.placeholder_text = "all nodes";
        grid.add_row ("Nodes", nodes_entry, "Restrict to these nodes, separated by commas");
        enabled_check = new Gtk.CheckButton.with_label ("Enabled");
        enabled_check.active = value_of ("disable") != "1";
        grid.add_wide (enabled_check);
        if (kind == "dir" || kind == "lvm" || kind == "btrfs") {
            shared_check = new Gtk.CheckButton.with_label ("Shared");
            shared_check.active = value_of ("shared") == "1";
            grid.add_wide (shared_check, "Every node sees the same data here, for example a cluster filesystem. "
                                         + "Proxmox does not make it shared; it only trusts that it is.");
        }

        if ("backup" in allowed) {
            grid.add_heading ("Backup retention");
            var prune = Devices.parse_pairs (value_of ("prune-backups"));
            string[] names = { "keep-last", "keep-hourly", "keep-daily", "keep-weekly", "keep-monthly", "keep-yearly" };
            string[] labels = { "Keep last", "Keep hourly", "Keep daily", "Keep weekly", "Keep monthly", "Keep yearly" };
            for (int i = 0; i < names.length; i++) {
                var current = Devices.get_pair (prune, names[i]);
                var spin = Forms.spin (0, 100000, 1, current != null ? int64.parse (current) : 0);
                prune_spins += spin;
                grid.add_row (labels[i], spin, i == 0 ? "0 for no limit. With every field 0 all backups are kept."
                                                      : null);
            }
        }

        message = grid.add_note ("");
        var scroll = new Gtk.ScrolledWindow (null, null);
        scroll.hscrollbar_policy = Gtk.PolicyType.NEVER;
        scroll.propagate_natural_height = true;
        scroll.max_content_height = 620;
        scroll.add (grid);
        get_content_area ().pack_start (scroll, true, true, 0);
        Theme.decorate (this);
        show_all ();
        validate ();
    }

    private string value_of (string key) {
        if (existing == null || !existing.has (key)) {
            return "";
        }
        return existing.get (key).as_string ();
    }

    /* Keys fixed when the storage is made: editing them would point the ID
     * at different data. */
    private static bool immutable (string key) {
        return key in new string[] { "path", "server", "export", "share", "datastore", "vgname", "thinpool",
                                     "pool", "portal", "target", "subdir" };
    }

    private Gtk.Entry text_field (FormGrid grid, string key, string label, string placeholder, bool required) {
        var entry = new Gtk.Entry ();
        entry.text = value_of (key);
        entry.placeholder_text = placeholder;
        entry.sensitive = existing == null || !immutable (key);
        if (required) {
            entry.changed.connect (validate);
            entry.set_data<bool> ("required", true);
        }
        fields.insert (key, entry);
        grid.add_row (label, entry);
        return entry;
    }

    private void password_field (FormGrid grid, string key, string label) {
        var entry = new Gtk.Entry ();
        entry.visibility = false;
        entry.input_purpose = Gtk.InputPurpose.PASSWORD;
        entry.placeholder_text = existing != null ? "unchanged" : "";
        fields.insert (key, entry);
        grid.add_row (label, entry);
    }

    /* A field the server can list for us: exports, shares, datastores. */
    private void scan_field (FormGrid grid, string key, string label, string scan) {
        var combo = new Gtk.ComboBoxText.with_entry ();
        var entry = (Gtk.Entry) combo.get_child ();
        entry.text = value_of (key);
        entry.changed.connect (validate);
        entry.set_data<bool> ("required", true);
        fields.insert (key, entry);
        scanned.insert (key, combo);
        var button = new Gtk.Button.with_label ("Scan");
        button.tooltip_text = "Ask the node what is there";
        button.clicked.connect (() => run_scan (key, scan));
        var row = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6);
        row.pack_start (combo, true, true, 0);
        row.pack_start (button, false, false, 0);
        row.sensitive = existing == null;
        grid.add_row (label, row);
    }

    private string field (string key) {
        var entry = fields.lookup (key);
        return entry != null ? entry.text.strip () : "";
    }

    private void run_scan (string key, string scan) {
        var params = new FormData ();
        string value_key;
        switch (scan) {
        case "nfs":
            params.add ("server", field ("server"));
            value_key = "path";
            break;
        case "cifs":
            params.add ("server", field ("server"));
            if (field ("username") != "") {
                params.add ("username", field ("username"));
                params.add ("password", field ("password"));
            }
            if (field ("domain") != "") {
                params.add ("domain", field ("domain"));
            }
            value_key = "share";
            break;
        case "pbs":
            params.add ("server", field ("server"));
            params.add ("username", field ("username"));
            params.add ("password", field ("password"));
            if (field ("fingerprint") != "") {
                params.add ("fingerprint", field ("fingerprint"));
            }
            value_key = "store";
            break;
        case "lvmthin":
            params.add ("vg", field ("vgname"));
            value_key = "lv";
            break;
        case "iscsi":
            params.add ("portal", field ("portal"));
            value_key = "target";
            break;
        case "lvm":
            value_key = "vg";
            break;
        default:
            value_key = "pool";
            break;
        }
        Forms.say (message, "Scanning...", false);
        JsonValue[] rows = {};
        Background.run ("scan", () => { rows = api.storage_scan (node, scan, params); }, (problem) => {
            if (problem != null) {
                Forms.say (message, problem);
                return;
            }
            var combo = scanned.lookup (key);
            combo.remove_all ();
            foreach (var row in rows) {
                var value = row.get_str (value_key);
                if (value != "") {
                    combo.append (value, value);
                }
            }
            Forms.say (message, rows.length == 0 ? "Nothing found." : "%d found.".printf (rows.length), rows.length == 0);
            if (rows.length > 0 && field (key) == "") {
                combo.active = 0;
            }
        });
    }

    private string[] content () {
        string[] chosen = {};
        foreach (var id in StorageTypes.content_for (kind)) {
            var check = content_checks.lookup (id);
            if (check == null || check.active) {
                chosen += id;
            }
        }
        return chosen;
    }

    private void validate () {
        var problem = "";
        var id = id_entry.text.strip ();
        if (id != "" && !Regex.match_simple ("^[a-zA-Z][a-zA-Z0-9_.-]*$", id)) {
            problem = "IDs start with a letter and hold letters, digits, - _ and .";
        } else if (content_checks.size () > 0 && content ().length == 0) {
            problem = "Choose at least one kind of content.";
        } else if ((kind == "dir" || kind == "btrfs") && field ("path") != "" && !field ("path").has_prefix ("/")) {
            problem = "The directory must be an absolute path.";
        }
        var missing = false;
        fields.foreach ((key, entry) => {
            if (entry.get_data<bool> ("required") && entry.text.strip () == "") {
                missing = true;
            }
        });
        Forms.say (message, problem);
        ok.sensitive = problem == "" && id != "" && !missing;
    }

    public FormData form () {
        var data = new FormData ();
        string[] cleared = {};
        if (existing == null) {
            data.add ("storage", id_entry.text.strip ());
            data.add ("type", kind);
        }
        fields.foreach ((key, entry) => {
            if (existing != null && immutable (key)) {
                return;
            }
            var value = entry.text.strip ();
            if (key == "password") {
                if (value != "") {
                    data.add (key, value);
                }
                return;
            }
            if (value != "") {
                data.add (key, value);
            } else if (existing != null && existing.has (key)) {
                cleared += key;
            }
        });
        data.add ("content", string.joinv (",", content ()));
        var nodes = nodes_entry.text.replace (" ", "").strip ();
        if (nodes != "") {
            data.add ("nodes", nodes);
        } else if (existing != null && existing.has ("nodes")) {
            cleared += "nodes";
        }
        if (!enabled_check.active) {
            data.add_int ("disable", 1);
        } else if (existing != null && existing.has ("disable")) {
            cleared += "disable";
        }
        if (shared_check != null) {
            data.add_int ("shared", shared_check.active ? 1 : 0);
        }
        if (sparse_check != null) {
            data.add_int ("sparse", sparse_check.active ? 1 : 0);
        }
        if (prune_spins.length > 0) {
            int64[] values = {};
            foreach (var spin in prune_spins) {
                values += (int64) spin.value;
            }
            var prune = StorageTypes.prune_value (values);
            data.add ("prune-backups", prune != "" ? prune : "keep-all=1");
        }
        if (cleared.length > 0) {
            data.add ("delete", string.joinv (",", cleared));
        }
        return data;
    }

}

}
