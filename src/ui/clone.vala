/* The clone dialog.
 *
 * Name, where it lands, and how the disks are copied. The node and storage
 * lists load in the background, so the dialog opens with defaults at once. */

namespace Proxima {

public class CloneDialog : Gtk.Dialog {
    /* The storage combo's "wherever the source lives" entry. Parentheses
     * cannot appear in a storage ID, so it never collides with a real one. */
    public const string SAME_STORAGE = "(source storage)";

    private ProxmoxApi api;
    private Guest guest;
    private bool closed;
    private Gtk.Widget ok_button;
    private Gtk.Entry name_entry;
    private Gtk.Entry vmid_entry;
    private Gtk.ComboBoxText node_combo;
    private Gtk.ComboBoxText mode_combo;
    private Gtk.Label storage_label;
    private Gtk.ComboBoxText storage_combo;
    private Gtk.Label message;

    public CloneDialog (Gtk.Window? parent, ProxmoxApi api, Guest guest) {
        Object (title: "Clone %s".printf (guest.name), transient_for: parent, modal: true, use_header_bar: 0);
        this.api = api;
        this.guest = guest;
        add_button ("Cancel", Gtk.ResponseType.CANCEL);
        ok_button = add_button ("Clone", Gtk.ResponseType.OK);
        ok_button.get_style_context ().add_class ("suggested-action");
        set_default_response (Gtk.ResponseType.OK);
        set_default_size (440, -1);

        var content = get_content_area ();
        content.spacing = 6;
        content.border_width = 12;
        var grid = new Gtk.Grid ();
        grid.row_spacing = 6;
        grid.column_spacing = 10;
        content.pack_start (grid, false, false, 0);

        grid.attach (Dialogs.key_label ("Name"), 0, 0, 1, 1);
        name_entry = new Gtk.Entry ();
        name_entry.hexpand = true;
        name_entry.activates_default = true;
        var base_name = guest.name != "" ? guest.name : "clone";
        if (base_name.has_suffix ("-template")) {
            base_name = base_name.substring (0, base_name.length - "-template".length);
        }
        name_entry.text = base_name + "-clone";
        name_entry.tooltip_text = "Letters, digits, hyphens and dots; no leading or trailing hyphen";
        name_entry.changed.connect (() => validate ());
        grid.attach (name_entry, 1, 0, 1, 1);

        grid.attach (Dialogs.key_label ("VMID"), 0, 1, 1, 1);
        vmid_entry = new Gtk.Entry ();
        vmid_entry.activates_default = true;
        vmid_entry.placeholder_text = "next free ID";
        vmid_entry.changed.connect (() => validate ());
        grid.attach (vmid_entry, 1, 1, 1, 1);

        grid.attach (Dialogs.key_label ("Target node"), 0, 2, 1, 1);
        node_combo = new Gtk.ComboBoxText ();
        node_combo.append (guest.node, guest.node);
        node_combo.active_id = guest.node;
        node_combo.changed.connect (load_storages);
        grid.attach (node_combo, 1, 2, 1, 1);

        grid.attach (Dialogs.key_label ("Mode"), 0, 3, 1, 1);
        mode_combo = new Gtk.ComboBoxText ();
        mode_combo.append ("linked", "Linked clone");
        mode_combo.append ("full", "Full clone");
        // Linked is what a template is for: instant, and free until written.
        mode_combo.active_id = "linked";
        mode_combo.tooltip_text = "A linked clone shares the template's disks and cannot outlive it. "
                                  + "A full clone is an independent copy.";
        mode_combo.changed.connect (sync_mode);
        grid.attach (mode_combo, 1, 3, 1, 1);

        storage_label = Dialogs.key_label ("Target storage");
        grid.attach (storage_label, 0, 4, 1, 1);
        storage_combo = new Gtk.ComboBoxText ();
        storage_combo.append (SAME_STORAGE, "Same as source");
        storage_combo.active_id = SAME_STORAGE;
        storage_combo.tooltip_text = "Full clones only. Leave as the source to copy in place.";
        grid.attach (storage_combo, 1, 4, 1, 1);

        message = new Gtk.Label (null);
        message.xalign = 0;
        message.wrap = true;
        message.get_style_context ().add_class ("dim");
        content.pack_start (message, false, false, 0);

        Theme.decorate (this);
        show_all ();
        sync_mode ();
        validate ();
        name_entry.grab_focus ();
        name_entry.select_region (0, -1);

        load_nextid ();
        load_nodes ();
        load_storages ();
    }

    public override void destroy () {
        closed = true;
        base.destroy ();
    }

    // -- background loads ------------------------------------------------
    // A list that will not load costs a typed value at worst; it is not
    // worth an error dialog over a dialog, so failures are dropped.

    private void load_nextid () {
        new Thread<bool> ("clone-nextid", () => {
            try {
                var vmid = api.next_vmid ();
                Idle.add (() => {
                    if (!closed) {
                        if (vmid > 0 && vmid_entry.text.strip () == "") {
                            vmid_entry.text = vmid.to_string ();
                        }
                        validate ();
                    }
                    return false;
                });
            } catch (Error e) {
            }
            return true;
        });
    }

    private void load_nodes () {
        new Thread<bool> ("clone-nodes", () => {
            try {
                var nodes = api.nodes ();
                string[] names = {};
                foreach (var node in nodes) {
                    if (node.status == "online") {
                        names += node.name;
                    }
                }
                sort_strings (names);
                Idle.add (() => {
                    if (closed || names.length == 0) {
                        return false;
                    }
                    var current = node_combo.active_id;
                    node_combo.remove_all ();
                    foreach (var name in names) {
                        node_combo.append (name, name);
                    }
                    node_combo.active_id = current != null && current in names ? current : guest.node;
                    return false;
                });
            } catch (Error e) {
            }
            return true;
        });
    }

    private void load_storages () {
        var node = node_combo.active_id ?? guest.node;
        var content = guest.kind == "lxc" ? "rootdir" : "images";
        new Thread<bool> ("clone-storages", () => {
            try {
                var rows = api.node_storages (node, content);
                string[] names = {};
                foreach (var row in rows) {
                    var name = row.get_str ("storage");
                    if (name != "") {
                        names += name;
                    }
                }
                sort_strings (names);
                Idle.add (() => {
                    if (closed) {
                        return false;
                    }
                    var current = storage_combo.active_id;
                    storage_combo.remove_all ();
                    storage_combo.append (SAME_STORAGE, "Same as source");
                    foreach (var name in names) {
                        storage_combo.append (name, name);
                    }
                    storage_combo.active_id = current != null && current in names ? current : SAME_STORAGE;
                    return false;
                });
            } catch (Error e) {
            }
            return true;
        });
    }

    private static void sort_strings (string[] items) {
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

    // -- state -----------------------------------------------------------

    /* Storage is a full-clone question only: Proxmox rejects it on a linked
     * clone rather than ignoring it. */
    private void sync_mode () {
        var full = mode_combo.active_id == "full";
        storage_combo.sensitive = full;
        storage_label.sensitive = full;
        if (!full) {
            storage_combo.active_id = SAME_STORAGE;
        }
    }

    private static bool all_digits (string text) {
        if (text == "") {
            return false;
        }
        for (int i = 0; i < text.length; i++) {
            if (!text[i].isdigit ()) {
                return false;
            }
        }
        return true;
    }

    private bool validate () {
        var name = name_entry.text.strip ();
        var vmid = vmid_entry.text.strip ();
        var problem = "";
        if (!valid_guest_name (name)) {
            problem = "Names may hold letters, digits, hyphens and dots, and cannot start or end with a hyphen.";
        } else if (vmid != "" && !all_digits (vmid)) {
            problem = "The VMID must be a number.";
        } else if (vmid != "" && int64.parse (vmid, 10) < 100) {
            problem = "Proxmox reserves VMIDs below 100.";
        }
        message.label = problem;
        ok_button.sensitive = problem == "" && vmid != "";
        return problem == "";
    }

    public string clone_name { owned get { return name_entry.text.strip (); } }

    /* -1 when nothing usable was typed. */
    public int64 clone_vmid {
        get {
            var vmid = vmid_entry.text.strip ();
            return all_digits (vmid) ? int64.parse (vmid, 10) : -1;
        }
    }

    public string target_node { owned get { return node_combo.active_id ?? guest.node; } }
    public bool full_clone { get { return mode_combo.active_id == "full"; } }

    public string? target_storage {
        owned get {
            var storage = storage_combo.active_id;
            return storage != null && storage != "" && storage != SAME_STORAGE ? storage : null;
        }
    }
}

}
