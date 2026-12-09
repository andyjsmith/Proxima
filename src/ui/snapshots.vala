/* Snapshot dialogs. */

namespace Proxima {

namespace Dialogs {
    /* A yes/no question whose yes button carries the action's own name. */
    public bool confirm (Gtk.Window? parent, string title, string message) {
        var dialog = new Gtk.MessageDialog (parent, Gtk.DialogFlags.MODAL, Gtk.MessageType.QUESTION,
                                            Gtk.ButtonsType.NONE, "%s", title);
        dialog.format_secondary_text ("%s", message);
        dialog.add_button ("Cancel", Gtk.ResponseType.CANCEL);
        var ok = dialog.add_button (title, Gtk.ResponseType.OK);
        ok.get_style_context ().add_class ("destructive-action");
        dialog.set_default_response (Gtk.ResponseType.CANCEL);
        Theme.decorate (dialog);
        var response = dialog.run ();
        dialog.destroy ();
        return response == Gtk.ResponseType.OK;
    }

    public void error (Gtk.Window? parent, string title, string message) {
        var dialog = new Gtk.MessageDialog (parent, Gtk.DialogFlags.MODAL, Gtk.MessageType.ERROR,
                                            Gtk.ButtonsType.CLOSE, "%s", title);
        dialog.format_secondary_text ("%s", message);
        Theme.decorate (dialog);
        dialog.run ();
        dialog.destroy ();
    }

    public Gtk.Label key_label (string text) {
        var label = new Gtk.Label (text);
        label.xalign = 1;
        label.get_style_context ().add_class ("dim");
        return label;
    }

    public string timestamp (int64 value) {
        if (value == 0) {
            return "-";
        }
        var stamp = new DateTime.from_unix_local (value);
        return stamp != null ? stamp.format ("%Y-%m-%d %H:%M:%S") : "-";
    }
}

/* Name, description, and whether to include guest RAM. */
public class TakeSnapshotDialog : Gtk.Dialog {
    private Gtk.Entry name_entry;
    private Gtk.Entry description;
    private Gtk.CheckButton vmstate;

    public TakeSnapshotDialog (Gtk.Window? parent, Guest guest) {
        Object (title: "Take Snapshot", transient_for: parent, modal: true, use_header_bar: 0);
        add_button ("Cancel", Gtk.ResponseType.CANCEL);
        var take = add_button ("Take Snapshot", Gtk.ResponseType.OK);
        take.get_style_context ().add_class ("suggested-action");
        set_default_response (Gtk.ResponseType.OK);
        set_default_size (420, -1);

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
        name_entry.text = new DateTime.now_local ().format ("snap%Y%m%d-%H%M%S");
        // Proxmox only accepts [A-Za-z0-9_-] starting with a letter.
        name_entry.tooltip_text = "Letters, digits, hyphen and underscore; must start with a letter";
        grid.attach (name_entry, 1, 0, 1, 1);

        grid.attach (Dialogs.key_label ("Description"), 0, 1, 1, 1);
        description = new Gtk.Entry ();
        description.activates_default = true;
        grid.attach (description, 1, 1, 1, 1);

        vmstate = new Gtk.CheckButton.with_label ("Include guest RAM");
        vmstate.tooltip_text = "Saves memory so the snapshot restores to a running guest. "
                               + "Slower, and needs free space equal to the guest's RAM.";
        // Only meaningful for a running QEMU guest.
        vmstate.sensitive = guest.running && !guest.is_container;
        content.pack_start (vmstate, false, false, 0);

        Theme.decorate (this);
        show_all ();
        name_entry.grab_focus ();
        name_entry.select_region (0, -1);
    }

    public string snapshot_name { owned get { return name_entry.text.strip (); } }
    public string snapshot_description { owned get { return description.text.strip (); } }
    public bool include_ram { get { return vmstate.active; } }
}

/* One snapshot and those taken from it. */
public class SnapshotNode {
    public JsonValue row;
    public GenericArray<SnapshotNode> children = new GenericArray<SnapshotNode> ();
    public SnapshotNode (JsonValue row) {
        this.row = row;
    }
}

/* Arrange snapshots into the parent/child tree Proxmox keeps: rolling back
 * then snapshotting again forks the history. Oldest first at every level;
 * an orphan becomes a root, and a parent cycle is never followed. */
public GenericArray<SnapshotNode> build_snapshot_tree (JsonValue[] rows) {
    var names = new GenericSet<string> (str_hash, str_equal);
    foreach (var row in rows) {
        names.add (row.get_str ("name"));
    }
    var children = new HashTable<string, GenericArray<JsonValue>> (str_hash, str_equal);
    var roots = new GenericArray<JsonValue> ();
    foreach (var row in rows) {
        var parent = row.get_str ("parent");
        if (parent != "" && names.contains (parent) && parent != row.get_str ("name")) {
            var list = children.lookup (parent);
            if (list == null) {
                list = new GenericArray<JsonValue> ();
                children.insert (parent, list);
            }
            list.add (row);
        } else {
            roots.add (row);
        }
    }
    var seen = new GenericSet<string> (str_hash, str_equal);
    return build_level (roots, children, seen);
}

private int snapshot_order (JsonValue a, JsonValue b) {
    var x = a.get_int ("snaptime");
    var y = b.get_int ("snaptime");
    if (x != y) {
        return x < y ? -1 : 1;
    }
    return strcmp (a.get_str ("name"), b.get_str ("name"));
}

private GenericArray<SnapshotNode> build_level (GenericArray<JsonValue> items,
                                                HashTable<string, GenericArray<JsonValue>> children,
                                                GenericSet<string> seen) {
    items.sort (snapshot_order);
    var result = new GenericArray<SnapshotNode> ();
    foreach (var row in items.data) {
        var name = row.get_str ("name");
        if (seen.contains (name)) {
            continue;
        }
        seen.add (name);
        var node = new SnapshotNode (row);
        var below = children.lookup (name);
        if (below != null) {
            node.children = build_level (below, children, seen);
        }
        result.add (node);
    }
    return result;
}

/* Show the snapshot tree and act on the selected snapshot. */
public class SnapshotManager : Gtk.Dialog {
    private enum Col { NAME, TIME, DESC, REAL }
    private delegate JsonValue? ApiCall () throws ApiError;

    public signal void changed ();

    private ProxmoxApi api;
    private Guest guest;
    private bool busy;
    private Gtk.TreeStore store;
    private Gtk.TreeView view;
    private Gtk.Button take_button;
    private Gtk.Button rollback_button;
    private Gtk.Button delete_button;
    private Gtk.Label message;

    public SnapshotManager (Gtk.Window? parent, ProxmoxApi api, Guest guest) {
        Object (title: "Snapshots - %s".printf (guest.name), transient_for: parent, modal: true,
                use_header_bar: 0);
        this.api = api;
        this.guest = guest;
        add_button ("Close", Gtk.ResponseType.CLOSE);
        set_default_size (560, 340);

        var content = get_content_area ();
        content.spacing = 6;
        content.border_width = 10;

        // REAL marks rows that are snapshots, as opposed to the synthetic
        // "NOW" leaf showing where the live state hangs off the history.
        store = new Gtk.TreeStore (4, typeof (string), typeof (string), typeof (string), typeof (bool));
        view = new Gtk.TreeView.with_model (store);
        view.enable_tree_lines = true;
        string[] titles = { "Name", "Taken", "Description" };
        for (int i = 0; i < titles.length; i++) {
            var renderer = new Gtk.CellRendererText ();
            renderer.ypad = 1;
            var column = new Gtk.TreeViewColumn.with_attributes (titles[i], renderer, "text", i);
            column.resizable = true;
            view.append_column (column);
        }
        view.get_selection ().changed.connect (update_buttons);

        var scroll = new Gtk.ScrolledWindow (null, null);
        scroll.set_policy (Gtk.PolicyType.AUTOMATIC, Gtk.PolicyType.AUTOMATIC);
        scroll.add (view);
        content.pack_start (scroll, true, true, 0);

        var buttons = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6);
        take_button = new Gtk.Button.with_label ("Take");
        take_button.clicked.connect (take);
        buttons.pack_start (take_button, false, false, 0);
        rollback_button = new Gtk.Button.with_label ("Roll Back");
        rollback_button.clicked.connect (rollback);
        buttons.pack_start (rollback_button, false, false, 0);
        delete_button = new Gtk.Button.with_label ("Delete");
        delete_button.get_style_context ().add_class ("destructive-action");
        delete_button.clicked.connect (delete_selected);
        buttons.pack_start (delete_button, false, false, 0);
        content.pack_start (buttons, false, false, 0);

        message = new Gtk.Label (null);
        message.xalign = 0;
        message.wrap = true;
        message.get_style_context ().add_class ("dim");
        content.pack_start (message, false, false, 0);

        Theme.decorate (this);
        show_all ();
        reload ();
    }

    // -- data ------------------------------------------------------------

    public void reload () {
        set_busy (true, "Loading...");
        var node = guest.node;
        var vmid = guest.vmid;
        var kind = guest.kind;
        new Thread<bool> ("snapshot-list", () => {
            try {
                var rows = api.snapshots (node, vmid, kind, true);
                Idle.add (() => { populate (rows); return false; });
            } catch (Error e) {
                var text = e.message;
                Idle.add (() => { failed (text); return false; });
            }
            return true;
        });
    }

    private void add_nodes (Gtk.TreeIter? parent, GenericArray<SnapshotNode> nodes) {
        foreach (var item in nodes.data) {
            var name = item.row.get_str ("name", "?");
            var current = name == "current";
            Gtk.TreeIter iter;
            store.append (out iter, parent);
            store.set (iter,
                       Col.NAME, current ? "NOW" : name,
                       Col.TIME, current ? "" : Dialogs.timestamp (item.row.get_int ("snaptime")),
                       Col.DESC, current ? "You are here" : item.row.get_str ("description"),
                       Col.REAL, !current, -1);
            add_nodes (iter, item.children);
        }
    }

    private void populate (JsonValue[] rows) {
        store.clear ();
        add_nodes (null, build_snapshot_tree (rows));
        view.expand_all ();
        int real = 0;
        foreach (var row in rows) {
            if (row.get_str ("name") != "current") {
                real++;
            }
        }
        set_busy (false, real > 0 ? "%d snapshot(s)".printf (real) : "No snapshots");
        changed ();
    }

    private void failed (string text) {
        set_busy (false, text);
    }

    /* The selected snapshot's name, or null on NOW or nothing. */
    public string? selected () {
        Gtk.TreeModel model;
        Gtk.TreeIter iter;
        if (!view.get_selection ().get_selected (out model, out iter)) {
            return null;
        }
        bool real;
        string name;
        model.get (iter, Col.REAL, out real, Col.NAME, out name);
        return real ? name : null;
    }

    private void set_busy (bool value, string text = "") {
        busy = value;
        message.label = text;
        update_buttons ();
    }

    private void update_buttons () {
        var has_selection = selected () != null;
        take_button.sensitive = !busy;
        rollback_button.sensitive = !busy && has_selection;
        delete_button.sensitive = !busy && has_selection;
    }

    // -- actions ---------------------------------------------------------

    private void take () {
        var dialog = new TakeSnapshotDialog (this, guest);
        var response = dialog.run ();
        var name = dialog.snapshot_name;
        var text = dialog.snapshot_description;
        var ram = dialog.include_ram;
        dialog.destroy ();
        if (response != Gtk.ResponseType.OK || name == "") {
            return;
        }
        run_task ("Creating snapshot",
                  () => api.create_snapshot (guest.node, guest.vmid, name, text, ram, guest.kind));
    }

    private void rollback () {
        var name = selected ();
        if (name == null) {
            return;
        }
        if (!Dialogs.confirm (this, "Roll Back", "Roll %s back to '%s'?\nChanges made since the snapshot will be lost."
                                                 .printf (guest.label, name))) {
            return;
        }
        run_task ("Rolling back to %s".printf (name),
                  () => api.rollback_snapshot (guest.node, guest.vmid, name, guest.kind));
    }

    private void delete_selected () {
        var name = selected ();
        if (name == null) {
            return;
        }
        if (!Dialogs.confirm (this, "Delete", "Delete snapshot '%s'? This cannot be undone.".printf (name))) {
            return;
        }
        run_task ("Deleting %s".printf (name), () => api.delete_snapshot (guest.node, guest.vmid, name, guest.kind));
    }

    private void run_task (string label, owned ApiCall call) {
        set_busy (true, "%s...".printf (label));
        var node = guest.node;
        new Thread<bool> ("snapshot-action", () => {
            JsonValue? reply;
            try {
                reply = call ();
            } catch (Error e) {
                var text = "%s failed: %s".printf (label, e.message);
                Idle.add (() => { failed (text); return false; });
                return true;
            }
            // Accepted is not done: a rollback onto a full storage is
            // accepted and then fails on the node, so the task is followed.
            var upid = task_upid (reply);
            if (upid != null) {
                try {
                    var outcome = api.wait_for_task (node, upid);
                    if (!outcome.ok) {
                        var text = "%s failed: %s".printf (label, outcome.message ());
                        Idle.add (() => { failed (text); return false; });
                        return true;
                    }
                } catch (Error e) {
                    info ("could not follow snapshot task %s: %s", upid, e.message);
                }
            }
            Idle.add (() => { reload (); return false; });
            return true;
        });
    }
}

}
