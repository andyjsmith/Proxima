/* The rows of the inventory tree, and how one is drawn. */

namespace Proxima {

/* One row. It lives for as long as what it stands for stays in its place in
 * the tree, across every poll, so nothing is lost when its details change. */
public class SidebarRow : Object {
    public string key;       // guest or node key, or "" for structural rows
    public string kind;      // connection | node | folder | tag | guest | loading
    public string id;        // connection id, folder path, tag
    public string label;
    public string tooltip;
    public Icons.Look look;
    public bool spinning = false;
    /* A name being typed over the label, from this one. */
    public string? renaming = null;
    /* Put in the tree since it was last looked over. */
    public bool fresh = true;

    public weak SidebarRow? parent = null;
    public GLib.ListStore inner = new GLib.ListStore (typeof (SidebarRow));

    /* What is drawn is no longer right. */
    public signal void changed ();
    /* The typing is over: the new name, or null if it was called off. */
    public signal void renamed (string? name);

    public SidebarRow (string key, string label, string tooltip, Icons.Look look, string kind, string id) {
        this.key = key;
        this.label = label;
        this.tooltip = tooltip;
        this.look = look;
        this.kind = kind;
        this.id = id;
    }

    /* What a saved session calls it. */
    public string identity { owned get { return "%s:%s".printf (kind, id); } }

    public bool holds_rows { get { return kind != "guest" && kind != "loading"; } }

    public bool same_thing (SidebarRow other) {
        return kind == other.kind && key == other.key && id == other.id;
    }

    /* Say what `other` says. */
    private void take (SidebarRow other) {
        if (label == other.label && tooltip == other.tooltip && look.name == other.look.name
            && look.role == other.look.role && spinning == other.spinning) {
            return;
        }
        label = other.label;
        tooltip = other.tooltip;
        look = other.look;
        spinning = other.spinning;
        changed ();
    }

    /* Tell a new row what it is in, and everything in it the same. */
    private void settle (SidebarRow? parent) {
        this.parent = parent;
        for (uint i = 0; i < inner.n_items; i++) {
            ((SidebarRow) inner.get_item (i)).settle (this);
        }
    }

    /* Make `old` the same as `next`, touching only what is different. */
    public static void merge (GLib.ListStore old, GLib.ListStore next, SidebarRow? parent = null) {
        // What is gone goes first, or everything after it looks moved.
        for (int i = (int) old.n_items - 1; i >= 0; i--) {
            if (find (next, (SidebarRow) old.get_item (i), 0) < 0) {
                old.remove (i);
            }
        }
        for (uint i = 0; i < next.n_items; i++) {
            var wanted = (SidebarRow) next.get_item (i);
            var at = find (old, wanted, i);
            if (at < 0) {
                wanted.settle (parent);
                old.insert (i, wanted);
                continue;
            }
            var kept = (SidebarRow) old.get_item (at);
            if (at != i) {
                // Moving it folds it up, as far as GTK is concerned.
                old.remove (at);
                kept.fresh = true;
                old.insert (i, kept);
            }
            kept.take (wanted);
            merge (kept.inner, wanted.inner, kept);
        }
        if (old.n_items > next.n_items) {
            old.splice (next.n_items, old.n_items - next.n_items, {});
        }
    }

    private static int find (GLib.ListStore rows, SidebarRow like, uint from) {
        for (uint i = from; i < rows.n_items; i++) {
            if (((SidebarRow) rows.get_item (i)).same_thing (like)) {
                return (int) i;
            }
        }
        return -1;
    }
}

/* A row as drawn: an icon, or a spinner while a change is under way, and the
 * name, or an entry while it is being changed. */
public class SidebarCell : Gtk.Box {
    public Gtk.TreeExpander expander { get; private set; }
    public SidebarRow? row { get; private set; default = null; }

    private Gtk.Image icon = new Gtk.Image ();
    private Gtk.Spinner spinner = new Gtk.Spinner ();
    private Gtk.Label label = new Gtk.Label (null);
    private Gtk.Entry? entry = null;
    private bool reinserting = false;
    private ulong row_watch = 0;
    private ulong inner_watch = 0;

    public SidebarCell () {
        Object (orientation: Gtk.Orientation.HORIZONTAL, spacing: 4);
        icon.pixel_size = Icons.ICON_SIZE;
        spinner.set_size_request (Icons.ICON_SIZE, Icons.ICON_SIZE);
        label.xalign = 0;
        label.hexpand = true;
        label.ellipsize = Pango.EllipsizeMode.END;
        append (icon);
        append (spinner);
        append (label);
        expander = new Gtk.TreeExpander ();
        expander.child = this;
    }

    public void bind (Gtk.TreeListRow place) {
        row = (SidebarRow) place.item;
        expander.list_row = place;
        row_watch = row.changed.connect (render);
        inner_watch = row.inner.items_changed.connect (() => sync_expander ());
        sync_expander ();
        render ();
    }

    public void unbind () {
        row.disconnect (row_watch);
        row.inner.disconnect (inner_watch);
        if (entry != null) {
            finish (null);
        }
        row = null;
        expander.list_row = null;
    }

    private void sync_expander () {
        expander.hide_expander = row.inner.n_items == 0;
    }

    private void render () {
        Icons.show (icon, row.look);
        icon.visible = !row.spinning;
        spinner.visible = row.spinning;
        spinner.spinning = row.spinning;
        label.label = row.label;
        expander.tooltip_text = row.tooltip;
        if (row.renaming != null && entry == null) {
            start_typing (row.renaming);
        }
    }

    // -- renaming --------------------------------------------------------------

    private void start_typing (string name) {
        entry = new Gtk.Entry ();
        entry.add_css_class ("rename");
        entry.text = name;
        entry.hexpand = true;
        label.visible = false;
        append (entry);
        entry.get_delegate ().insert_text.connect (on_insert);
        entry.activate.connect (() => finish (entry.text.strip ()));
        var keys = new Gtk.EventControllerKey ();
        keys.propagation_phase = Gtk.PropagationPhase.CAPTURE;
        keys.key_pressed.connect ((keyval) => {
            if (keyval == Gdk.Key.Escape) {
                finish (null);
                return true;
            }
            return false;
        });
        entry.add_controller (keys);
        var typing = entry;
        // Once it is on screen: it cannot have the keyboard before.
        Idle.add (() => {
            if (entry != typing) {
                return Source.REMOVE;
            }
            typing.grab_focus ();
            typing.select_region (0, -1);
            var focus = new Gtk.EventControllerFocus ();
            focus.leave.connect (() => {
                // A menu or another window takes the keyboard only for now.
                var window = typing.get_root () as Gtk.Window;
                if (window != null && window.is_active) {
                    finish (null);
                }
            });
            typing.add_controller (focus);
            return Source.REMOVE;
        });
    }

    private void finish (string? name) {
        if (entry == null) {
            return;
        }
        var done = entry;
        var about = row;
        entry = null;
        about.renaming = null;
        label.visible = true;
        // Not from under the entry's own signal.
        Idle.add (() => {
            remove (done);
            about.renamed (name);
            return Source.REMOVE;
        });
    }

    /* Only what Proxmox will accept can be typed; the rest is dropped
     * silently, since a typed space is a slip, not a question. */
    private void on_insert (Gtk.Editable editable, string text, int length, ref int position) {
        if (reinserting) {
            return;
        }
        var filtered = new StringBuilder ();
        int index = 0;
        unichar c;
        while (text.get_next_char (ref index, out c)) {
            if (guest_name_char (c)) {
                filtered.append_unichar (c);
            }
        }
        if (filtered.str == text) {
            return;
        }
        Signal.stop_emission_by_name (editable, "insert-text");
        if (filtered.len == 0) {
            return;
        }
        reinserting = true;
        var at = editable.get_position ();
        editable.insert_text (filtered.str, (int) filtered.len, ref at);
        editable.set_position (at);
        reinserting = false;
    }
}

}
