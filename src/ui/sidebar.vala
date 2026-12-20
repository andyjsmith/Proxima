/* The inventory tree.
 *
 * Three shapes, cycled by the button beside the search box:
 *
 *   node view    server -> node -> guest, as Proxmox organises things.
 *   folder view  server -> nodes, then folders -> guest. Folders are a
 *                client-side idea stored in each guest's notes.
 *   tag view     server -> tag -> guest, from Proxmox's own tags. Guests
 *                repeat: a guest tagged 'prod' and 'web' is under both.
 *                Untagged guests collect under "Untagged", last.
 *
 * Each poll works out the whole tree afresh and then merges it into the one
 * on screen, row by row, so whatever has not changed is not touched: what is
 * open, selected and scrolled to stays so. */

namespace Proxima {

namespace SidebarViews {
    public const string NODE = "node";
    public const string FOLDER = "folder";
    public const string TAG = "tag";
    public const string[] ALL = { NODE, FOLDER, TAG };

    public const string UNTAGGED = "Untagged";

    /* What each view is called where a person reads it. */
    public string label (string view) {
        switch (view) {
        case FOLDER: return "Folder  -  your own folders, stored in each guest's notes";
        case TAG: return "Tag  -  Proxmox tags; a guest appears under each of its tags";
        default: return "Node  -  server, node, guest";
        }
    }

    /* The button wears the view it is in, not the one it leads to. */
    public string icon (string view) {
        switch (view) {
        case FOLDER: return "folder-symbolic";
        case TAG: return "user-bookmarks-symbolic";
        default: return "computer-symbolic";
        }
    }

    public string resolve (string? name) {
        return name != null && name in ALL ? name : NODE;
    }
}

/* A change a guest is waiting on: what to say, and a name to show meanwhile. */
public class BusyRow {
    public string tooltip;
    public string? name;

    public BusyRow (string tooltip, string? name = null) {
        this.tooltip = tooltip;
        this.name = name;
    }
}

/* Guests on their way to another folder. */
private class DraggedGuests : Object {
    public string[] keys;

    public DraggedGuests (string[] keys) {
        this.keys = keys;
    }
}

public class Sidebar : Gtk.Box {
    public signal void guest_selected (string key);
    public signal void guest_activated (string key);
    public signal void node_selected (string key);
    public signal void node_activated (string key);
    public signal void node_action (string key, string action);
    public signal void guest_action (string key, string action);
    public signal void bulk_action (string action);
    public signal void filter_changed ();
    public signal void view_changed ();
    public signal void connect_requested ();
    public signal void disconnect_requested (string connection_id);
    public signal void reconnect_requested (string connection_id);
    public signal void datacenter_requested (string connection_id);
    public signal void guest_moved (string key, string path);
    public signal void new_subfolder (string key);
    public signal void guest_renamed (string key, string name);
    public signal void clone_requested (string key);
    public signal void delete_requested (string key);
    public signal void settings_requested (string key);

    public HashTable<string, Guest> guests = new HashTable<string, Guest> (str_hash, str_equal);
    // Empty on a server whose login cannot read /nodes, which is why node
    // rows are also drawn from the guests' own node names.
    public HashTable<string, Node> nodes = new HashTable<string, Node> (str_hash, str_equal);
    public string filter_text { get; private set; default = ""; }
    public string view_mode { get; private set; default = SidebarViews.NODE; }
    public string name_format { get; private set; default = "name"; }
    public bool templates_last { get; private set; default = true; }

    private Connection[] connections = {};
    private Ui.Menu? menu = null;
    private bool suppress_selection = false;
    // What is open, by identity, of everything there has been to open.
    private GenericSet<string> open_rows = new GenericSet<string> (str_hash, str_equal);
    private GenericSet<string> seen_rows = new GenericSet<string> (str_hash, str_equal);
    private bool open_unseen = true;
    // An inline rename holds off rebuilds, which could take its row away.
    private string? editing_key = null;
    private HashTable<string, BusyRow> busy = new HashTable<string, BusyRow> (str_hash, str_equal);

    private GLib.ListStore rows = new GLib.ListStore (typeof (SidebarRow));
    private Gtk.TreeListModel tree;
    private Gtk.MultiSelection selection;
    private Gtk.ListView view;
    private Gtk.SearchEntry search_entry;
    private Gtk.Button view_button;
    private Gtk.Image view_image;
    private Gtk.ScrolledWindow scroll;
    private Gtk.Box empty_state;

    public Sidebar (string name_format = "name", bool templates_last = true) {
        Object (orientation: Gtk.Orientation.VERTICAL);
        this.name_format = name_format;
        this.templates_last = templates_last;

        tree = new Gtk.TreeListModel (rows, false, false, (each) => {
            var row = (SidebarRow) each;
            return row.holds_rows ? row.inner : null;
        });
        selection = new Gtk.MultiSelection (tree);
        view = new Gtk.ListView (selection, build_factory ());
        view.add_css_class ("sidebar-tree");
        setup_dnd ();

        selection.selection_changed.connect (() => {
            if (!suppress_selection) {
                announce_selection ();
            }
        });
        // Folding a row away takes what is selected in it along, and GTK says
        // only that the rows changed.
        selection.items_changed.connect (() => {
            if (!suppress_selection) {
                Idle.add (() => {
                    select_folded ();
                    if (selection_signature () != announced) {
                        announce_selection ();
                    }
                    return Source.REMOVE;
                }, Priority.HIGH_IDLE);
            }
        });
        view.activate.connect (on_row_activated);
        // Before the list sees it, which would reduce a selection to one row.
        var click = new Gtk.GestureClick ();
        click.button = Gdk.BUTTON_SECONDARY;
        click.propagation_phase = Gtk.PropagationPhase.CAPTURE;
        click.pressed.connect ((presses, x, y) => {
            click.set_state (Gtk.EventSequenceState.CLAIMED);
            on_context_click (x, y);
        });
        view.add_controller (click);
        var keys = new Gtk.EventControllerKey ();
        keys.propagation_phase = Gtk.PropagationPhase.CAPTURE;
        keys.key_pressed.connect (on_key);
        view.add_controller (keys);

        var search = build_search ();
        Ui.pack (this, search);

        scroll = new Gtk.ScrolledWindow ();
        scroll.set_policy (Gtk.PolicyType.AUTOMATIC, Gtk.PolicyType.AUTOMATIC);
        scroll.child = view;
        Ui.pack (this, scroll, true);

        empty_state = build_empty_state ();
        Ui.pack (this, empty_state, true);

    }

    // -- construction ------------------------------------------------------

    private Gtk.ListItemFactory build_factory () {
        var factory = new Gtk.SignalListItemFactory ();
        factory.setup.connect ((each) => ((Gtk.ListItem) each).child = new SidebarCell ().expander);
        factory.bind.connect ((each) => {
            var item = (Gtk.ListItem) each;
            var place = (Gtk.TreeListRow) item.item;
            ((SidebarCell) ((Gtk.TreeExpander) item.child).child).bind (place);
            item.accessible_label = ((SidebarRow) place.item).label;
        });
        factory.unbind.connect ((each) => {
            ((SidebarCell) ((Gtk.TreeExpander) ((Gtk.ListItem) each).child).child).unbind ();
        });
        return factory;
    }

    /* The row at a point, or null below the last one. */
    private SidebarCell? cell_at (double x, double y, out Gtk.Widget? line = null) {
        line = view.pick (x, y, Gtk.PickFlags.DEFAULT);
        while (line != null && line.get_parent () != view) {
            line = line.get_parent ();
        }
        var expander = line != null ? line.get_first_child () as Gtk.TreeExpander : null;
        return expander != null ? expander.child as SidebarCell : null;
    }

    /* Left and Right fold and unfold, and walk up to what a row is in. */
    private bool on_key (uint keyval, uint keycode, Gdk.ModifierType state) {
        if (editing_key != null) {
            return false;
        }
        if (keyval == Gdk.Key.Menu || (keyval == Gdk.Key.F10 && (state & Gdk.ModifierType.SHIFT_MASK) != 0)) {
            return on_popup_menu_key ();
        }
        var chosen = selected_places ();
        if (chosen.length != 1 || (state & Gtk.accelerator_get_default_mod_mask ()) != 0) {
            return false;
        }
        var place = chosen[0];
        var row = (SidebarRow) place.item;
        var full = row.inner.n_items > 0;
        switch (keyval) {
        case Gdk.Key.Right:
        case Gdk.Key.KP_Right:
            if (full && !place.expanded) {
                place.expanded = true;
            } else if (full) {
                go_to (place.get_position () + 1);
            }
            return true;
        case Gdk.Key.Left:
        case Gdk.Key.KP_Left:
            if (full && place.expanded) {
                place.expanded = false;
            } else if (place.get_parent () != null) {
                go_to (place.get_parent ().get_position ());
            }
            return true;
        default:
            return false;
        }
    }

    /* With the selected row folded away, the one it is folded into. */
    private void select_folded () {
        if (announced_row == null || selected_places ().length > 0) {
            return;
        }
        for (var up = announced_row.parent; up != null; up = up.parent) {
            var place = place_of (up);
            if (place != null) {
                selection.select_item (place.get_position (), true);
                return;
            }
        }
    }

    private void go_to (uint position) {
        view.scroll_to (position, Gtk.ListScrollFlags.SELECT | Gtk.ListScrollFlags.FOCUS, null);
    }

    private Gtk.Box build_search () {
        var box = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 4);
        box.add_css_class ("sidebar-search");

        search_entry = new Gtk.SearchEntry ();
        search_entry.placeholder_text = "Search guests";
        search_entry.tooltip_text = "Filter every server by name, VMID, node, status, tag or type";
        search_entry.search_changed.connect (() => {
            filter_text = search_entry.text.strip ().down ();
            rebuild ();
            filter_changed ();
        });
        Ui.pack (box, search_entry, true);

        view_button = new Gtk.Button ();
        view_button.has_frame = false;
        view_image = new Gtk.Image.from_icon_name ("folder-symbolic");
        view_button.child = view_image;
        view_button.clicked.connect (cycle_view);
        Ui.pack (box, view_button);
        update_view_button ();
        return box;
    }

    private Gtk.Box build_empty_state () {
        var box = new Gtk.Box (Gtk.Orientation.VERTICAL, 10);
        box.valign = Gtk.Align.CENTER;
        box.halign = Gtk.Align.CENTER;
        box.visible = false;

        var label = new Gtk.Label ("No connections");
        label.add_css_class ("dim");
        Ui.pack (box, label);

        var button = new Gtk.Button.with_label ("Connect...");
        button.clicked.connect (() => connect_requested ());
        Ui.pack (box, button);
        return box;
    }

    private string[] pressed_on = {};
    private Gtk.Widget? drop_line = null;

    /* Dragging a guest onto a folder moves it, in folder view only, along
     * with any others selected with it. */
    private void setup_dnd () {
        // What was selected before the press, which is not what is selected
        // once the list has made of it what it will.
        var press = new Gtk.GestureClick ();
        press.propagation_phase = Gtk.PropagationPhase.CAPTURE;
        press.pressed.connect ((presses, x, y) => {
            var cell = cell_at (x, y);
            pressed_on = {};
            if (cell == null || cell.row.kind != "guest") {
                return;
            }
            var chosen = selected_keys ();
            pressed_on = cell.row.key in chosen ? chosen : new string[] { cell.row.key };
        });
        view.add_controller (press);

        var drag = new Gtk.DragSource ();
        drag.actions = Gdk.DragAction.MOVE;
        drag.prepare.connect ((x, y) => {
            var cell = cell_at (x, y);
            if (!folder_view || editing_key != null || cell == null || pressed_on.length == 0) {
                return null;
            }
            var value = Value (typeof (DraggedGuests));
            value.set_object (new DraggedGuests (pressed_on));
            return new Gdk.ContentProvider.for_value (value);
        });
        drag.drag_begin.connect ((moving) => {
            var first = guests.lookup (pressed_on[0]);
            Ui.drag_label (moving, pressed_on.length == 1 && first != null
                                   ? first.label : "%d guests".printf (pressed_on.length));
        });
        view.add_controller (drag);

        var drop = new Gtk.DropTarget (typeof (DraggedGuests), Gdk.DragAction.MOVE);
        drop.accept.connect ((offer) => folder_view && offer.drag != null
                                        && offer.formats.contain_gtype (typeof (DraggedGuests)));
        drop.motion.connect ((x, y) => {
            Gtk.Widget? line;
            var target = drop_folder (x, y, out line);
            mark_drop (target != null ? line : null);
            return target != null ? Gdk.DragAction.MOVE : 0;
        });
        drop.leave.connect (() => mark_drop (null));
        drop.drop.connect ((value, x, y) => {
            var target = drop_folder (x, y, null);
            mark_drop (null);
            if (target == null) {
                return false;
            }
            foreach (var key in ((DraggedGuests) value.get_object ()).keys) {
                if (guests.contains (key)) {
                    guest_moved (key, target);
                }
            }
            return true;
        });
        view.add_controller (drop);
    }

    private void mark_drop (Gtk.Widget? line) {
        if (line == drop_line) {
            return;
        }
        if (drop_line != null) {
            drop_line.remove_css_class ("drop-here");
        }
        drop_line = line;
        if (drop_line != null) {
            drop_line.add_css_class ("drop-here");
        }
    }

    /* The folder a point stands for: "" for the root, null for a row that
     * takes nothing. */
    private string? drop_folder (double x, double y, out Gtk.Widget? line) {
        var cell = cell_at (x, y, out line);
        if (cell == null || cell.row.kind == "connection") {
            return "";
        }
        if (cell.row.kind != "folder") {
            return null;
        }
        var id = cell.row.id;
        var tab = id.index_of ("\t");
        return tab >= 0 ? id.substring (tab + 1) : id;
    }

    // -- busy rows ---------------------------------------------------------

    /* Which guests are waiting on a change they asked for. The name lets a
     * rename show its new value at once. */
    public void set_busy (HashTable<string, BusyRow> next) {
        busy = new HashTable<string, BusyRow> (str_hash, str_equal);
        next.foreach ((key, row) => busy.insert (key, row));
        rebuild ();
    }

    // -- appearance --------------------------------------------------------

    public void update_view_button () {
        view_image.set_from_icon_name (SidebarViews.icon (view_mode));
        view_button.tooltip_text = "Grouped by %s".printf (view_mode);
    }

    /* Node, then folder, then tag, then back. */
    public void cycle_view () {
        int index = 0;
        for (int i = 0; i < SidebarViews.ALL.length; i++) {
            if (SidebarViews.ALL[i] == view_mode) {
                index = i;
            }
        }
        change_view_mode (SidebarViews.ALL[(index + 1) % SidebarViews.ALL.length]);
    }

    public void change_view_mode (string mode) {
        if (!(mode in SidebarViews.ALL) || mode == view_mode) {
            return;
        }
        view_mode = mode;
        update_view_button ();
        rebuild ();
        view_changed ();
    }

    /* Folders are the only view with machinery of their own -- drag and
     * drop, the folder menu entries, the notes scan. */
    public bool folder_view {
        get { return view_mode == SidebarViews.FOLDER; }
    }

    public void change_name_format (string style, bool templates_last) {
        if (style == name_format && templates_last == this.templates_last) {
            return;
        }
        name_format = style;
        this.templates_last = templates_last;
        rebuild ();
    }

    // -- renaming ----------------------------------------------------------

    /* Typed over the row itself, so it reads like renaming a file. */
    public void start_rename (string key) {
        var row = find_row (rows, key);
        var guest = guests.lookup (key);
        if (row == null || guest == null || editing_key != null) {
            return;
        }
        editing_key = key;
        select_row (row, false);
        view.scroll_to (place_of (row).get_position (), Gtk.ListScrollFlags.NONE, null);
        ulong done = 0;
        done = row.renamed.connect ((name) => {
            row.disconnect (done);
            editing_key = null;
            var now = guests.lookup (key);
            if (now != null && name != null && name != "" && name != now.name) {
                guest_renamed (key, name);
            }
            rebuild ();
            view.grab_focus ();
        });
        // The bare name, not the formatted "name (id)" the row shows.
        row.renaming = guest.name;
        row.changed ();
    }

    // -- filtering ---------------------------------------------------------

    public bool matches_filter (Guest guest) {
        if (filter_text == "") {
            return true;
        }
        var haystack = string.joinv (" ", {
            guest.name, guest.vmid.to_string (), guest.node, guest.status, guest.tags, guest.kind,
            guest.connection, string.joinv ("/", guest.folder),
            guest.is_container ? "container ct" : "vm",
        }).down ();
        foreach (var term in filter_text.split_set (" \t")) {
            if (term != "" && !(term in haystack)) {
                return false;
            }
        }
        return true;
    }

    // -- data --------------------------------------------------------------

    public void update (Connection[] list) {
        connections = list;
        guests.remove_all ();
        nodes.remove_all ();
        foreach (var connection in connections) {
            connection.mutex.lock ();
            connection.guests.foreach ((key, guest) => guests.insert (key, guest));
            connection.nodes.foreach ((key, node) => nodes.insert (key, node));
            connection.mutex.unlock ();
        }
        rebuild ();
    }

    public void rebuild () {
        if (editing_key != null) {
            return;  // an inline rename is open; leave it alone
        }
        var selected = selection_signature ();
        var chosen = selected_rows ();
        remember_open ();

        // Rows on their way out and back in again would otherwise announce
        // "nothing selected" in between.
        suppress_selection = true;
        var next = new GLib.ListStore (typeof (SidebarRow));
        foreach (var connection in connections) {
            add_connection (next, connection);
        }
        SidebarRow.merge (rows, next);
        var has_connections = connections.length > 0;
        scroll.visible = has_connections;
        empty_state.visible = !has_connections;
        open_fresh ();
        if (selection_signature () != selected) {
            // Moved to another place in the tree, some of them; whatever is
            // gone stays unselected.
            foreach (var row in chosen) {
                var now = place_of (row) != null ? row : (row.key != "" ? find_row (rows, row.key) : null);
                if (now != null) {
                    select_row (now, true);
                }
            }
        }
        suppress_selection = false;

        if (selection_signature () != selected) {
            announce_selection ();
        }
    }

    private string selection_signature () {
        return string.joinv ("\n", selected_keys ()) + "\n--\n" + string.joinv ("\n", selected_node_keys ());
    }

    private SidebarRow append_row (GLib.ListStore into, string key, string label, string tooltip, Icons.Look look,
                                   string kind, string id) {
        var row = new SidebarRow (key, label, tooltip, look, kind, id);
        into.append (row);
        return row;
    }

    private void add_connection (GLib.ListStore into, Connection connection) {
        string role;
        switch (connection.state) {
        case ConnectionState.CONNECTED: role = "group"; break;
        case ConnectionState.CONNECTING: role = "pending"; break;
        case ConnectionState.FAILED: role = "failed"; break;
        default: role = "stopped"; break;
        }
        var icon_name = connection.state == ConnectionState.CONNECTED ? "network-server-symbolic"
                                                                      : "network-error-symbolic";
        var label = connection.label;
        var tooltip = connection.label;
        if (connection.state == ConnectionState.FAILED) {
            label = "%s  (failed)".printf (connection.label);
            tooltip = "%s\n%s".printf (connection.label, connection.error);
        } else if (connection.state == ConnectionState.CONNECTING) {
            label = "%s  (connecting)".printf (connection.label);
        } else if (connection.state != ConnectionState.CONNECTED) {
            label = "%s  (%s)".printf (connection.label, connection.state.to_text ());
        }
        var root = append_row (into, "", label, tooltip, { icon_name, role }, "connection", connection.id).inner;

        if (connection.state == ConnectionState.CONNECTED && !connection.loaded) {
            append_row (root, "", "Loading...", "Fetching the inventory",
                        { "content-loading-symbolic", "stopped" }, "loading", connection.id);
            return;
        }

        Guest[] matching = {};
        connection.mutex.lock ();
        connection.guests.foreach ((key, guest) => {
            if (matches_filter (guest)) {
                matching += guest;
            }
        });
        connection.mutex.unlock ();

        if (view_mode == SidebarViews.FOLDER) {
            add_folder_view (root, connection, matching);
        } else if (view_mode == SidebarViews.TAG) {
            add_tag_view (root, connection, matching);
        } else {
            add_node_view (root, connection, matching);
        }
    }

    /* By whichever half of the label is shown first, the other half
     * breaking ties; templates optionally as a block at the end. */
    private int compare_guests (Guest a, Guest b) {
        var group_a = templates_last && a.template ? 1 : 0;
        var group_b = templates_last && b.template ? 1 : 0;
        if (group_a != group_b) {
            return group_a - group_b;
        }
        var by_id = a.vmid < b.vmid ? -1 : (a.vmid > b.vmid ? 1 : 0);
        var by_name = strcmp (a.name.down (), b.name.down ());
        if (name_format == "id") {
            return by_id != 0 ? by_id : by_name;
        }
        return by_name != 0 ? by_name : by_id;
    }

    private Guest[] sorted (Guest[] list) {
        var array = new GenericArray<Guest> ();
        foreach (var guest in list) {
            array.add (guest);
        }
        array.sort_with_data (compare_guests);
        return array.data;
    }

    private static int compare_folders (string[] a, string[] b) {
        for (int i = 0; i < int.min (a.length, b.length); i++) {
            var order = strcmp (a[i].down (), b[i].down ());
            if (order != 0) {
                return order;
            }
        }
        return a.length - b.length;
    }

    /* Every node this server has, from /nodes and from the guests both. */
    private string[] node_names (Connection connection) {
        var names = new GenericSet<string> (str_hash, str_equal);
        connection.mutex.lock ();
        connection.guests.foreach ((key, guest) => {
            if (guest.node != "") {
                names.add (guest.node);
            }
        });
        connection.nodes.foreach ((key, node) => names.add (node.name));
        connection.mutex.unlock ();
        var array = new GenericArray<string> ();
        names.foreach ((name) => array.add (name));
        array.sort (strcmp);
        return array.data;
    }

    private GLib.ListStore add_node_row (GLib.ListStore root, Connection connection, string node_name, Guest[] members) {
        var key = "%s/%s".printf (connection.id, node_name);
        var node = nodes.lookup (key);
        int running = 0;
        foreach (var guest in members) {
            if (guest.running) {
                running++;
            }
        }
        var label = "%s  (%d/%d)".printf (node_name, running, members.length);
        var tooltip = "%s\n%d of %d running".printf (node_name, running, members.length);
        if (node != null) {
            if (!node.online) {
                // The node not answering is the more important half.
                label = "%s  (%s)".printf (node_name, node.status);
                tooltip = "%s\n%s".printf (node_name, node.status);
            } else {
                tooltip += "\nCPU %s\nMemory %s\nUptime %s".printf (node.cpu_text (), node.memory_text (),
                                                                  node.uptime_text ());
            }
        }
        return append_row (root, key, label, tooltip, Icons.node_look (node), "node", key).inner;
    }

    private Guest[] guests_of (Connection connection) {
        Guest[] all = {};
        connection.mutex.lock ();
        connection.guests.foreach ((key, guest) => { all += guest; });
        connection.mutex.unlock ();
        return all;
    }

    private void add_node_view (GLib.ListStore root, Connection connection, Guest[] matching) {
        foreach (var node_name in node_names (connection)) {
            Guest[] members = {};
            foreach (var guest in matching) {
                if (guest.node == node_name) {
                    members += guest;
                }
            }
            // A node with no match drops out of a search -- unless the node
            // itself is what was typed.
            if (members.length == 0 && !(filter_text in node_name.down ())) {
                continue;
            }
            var node_row = add_node_row (root, connection, node_name, members);
            foreach (var guest in sorted (members)) {
                add_guest (node_row, guest);
            }
        }
    }

    /* Listed but not expanded into, counted over every guest so a search
     * narrows the groups without making a node look half empty. */
    private void add_node_rows (GLib.ListStore root, Connection connection) {
        var all = guests_of (connection);
        foreach (var node_name in node_names (connection)) {
            Guest[] members = {};
            foreach (var guest in all) {
                if (guest.node == node_name) {
                    members += guest;
                }
            }
            add_node_row (root, connection, node_name, members);
        }
    }

    private class TagGroup {
        public string spelling;
        public Guest[] members = {};

        public TagGroup (string spelling) {
            this.spelling = spelling;
        }
    }

    /* A group per tag, guests under every tag they carry. Grouped
     * case-insensitively, shown in the first spelling seen. Untagged is kept
     * apart from a tag genuinely called "untagged". */
    private void add_tag_view (GLib.ListStore root, Connection connection, Guest[] matching) {
        add_node_rows (root, connection);

        var groups = new HashTable<string, TagGroup> (str_hash, str_equal);
        TagGroup? untagged = null;
        foreach (var guest in sorted (matching)) {
            var tags = guest_tags (guest.tags);
            if (tags.length == 0) {
                if (untagged == null) {
                    untagged = new TagGroup (SidebarViews.UNTAGGED);
                }
                untagged.members += guest;
                continue;
            }
            foreach (var tag in tags) {
                var folded = tag.casefold ();
                var group = groups.lookup (folded);
                if (group == null) {
                    group = new TagGroup (tag);
                    groups.insert (folded, group);
                }
                group.members += guest;
            }
        }

        var ordered = new GenericArray<string> ();
        groups.foreach ((key, group) => ordered.add (key));
        ordered.sort (strcmp);
        TagGroup[] all = {};
        ordered.foreach ((key) => { all += groups.lookup (key); });
        if (untagged != null) {
            all += untagged;
        }

        foreach (var group in all) {
            int running = 0;
            foreach (var guest in group.members) {
                if (guest.running) {
                    running++;
                }
            }
            var role = group == untagged ? "stopped" : "group";
            var row = append_row (root, "", "%s  (%d/%d)".printf (group.spelling, running, group.members.length),
                                  "%s\n%d of %d running".printf (group.spelling, running, group.members.length),
                                  { "user-bookmarks-symbolic", role }, "tag",
                                  "%s#%s".printf (connection.id, group.spelling)).inner;
            foreach (var guest in group.members) {
                add_guest (row, guest);
            }
        }
    }

    /* Nodes first, then the folder tree. A guest whose notes have not been
     * read yet is held back rather than drawn at the root, where it would
     * jump into its folder a moment later. */
    private void add_folder_view (GLib.ListStore root, Connection connection, Guest[] matching) {
        Guest[] known = {};
        foreach (var guest in matching) {
            if (guest.notes_loaded) {
                known += guest;
            }
        }
        if (known.length == 0 && matching.length > 0) {
            append_row (root, "", "Loading folders...", "Reading guest notes",
                        { "content-loading-symbolic", "stopped" }, "loading", connection.id);
            return;
        }

        add_node_rows (root, connection);

        // Every folder any guest claims, including the levels above it.
        var paths = new GenericSet<string> (str_hash, str_equal);
        foreach (var guest in known) {
            var folder = guest.folder;
            for (int depth = 1; depth <= folder.length; depth++) {
                paths.add (string.joinv ("/", folder[0:depth]));
            }
        }
        var ordered = new GenericArray<string> ();
        paths.foreach ((joined) => ordered.add (joined));
        ordered.sort_with_data ((a, b) => compare_folders (a.split ("/"), b.split ("/")));

        var folder_rows = new HashTable<string, GLib.ListStore> (str_hash, str_equal);
        ordered.foreach ((joined) => {
            var path = joined.split ("/");
            var parent_key = string.joinv ("/", path[0:path.length - 1]);
            var parent = root;
            if (path.length > 1 && folder_rows.contains (parent_key)) {
                parent = folder_rows.lookup (parent_key);
            }
            var row = append_row (parent, "", path[path.length - 1], joined,
                                  { "folder-symbolic", "group" }, "folder",
                                  "%s\t%s".printf (connection.id, joined)).inner;
            folder_rows.insert (joined, row);
        });

        var array = new GenericArray<Guest> ();
        foreach (var guest in known) {
            array.add (guest);
        }
        array.sort_with_data ((a, b) => {
            var order = compare_folders (a.folder, b.folder);
            return order != 0 ? order : compare_guests (a, b);
        });
        array.foreach ((guest) => {
            var joined = string.joinv ("/", guest.folder);
            var parent = root;
            if (guest.folder.length > 0 && folder_rows.contains (joined)) {
                parent = folder_rows.lookup (joined);
            }
            add_guest (parent, guest);
        });
    }

    private void add_guest (GLib.ListStore parent, Guest guest) {
        var status = guest.status;
        if (guest.template) {
            status = "template";
        } else if (guest.@lock != "") {
            status = "%s (%s)".printf (guest.status, guest.@lock);
        }

        var pending = busy.lookup (guest.key);
        string label;
        if (pending != null && pending.name != null) {
            // The name asked for: flicking back to the old one while the
            // server catches up is what the spinner exists to avoid.
            label = name_format == "id" ? "%lld (%s)".printf (guest.vmid, pending.name)
                                        : "%s (%lld)".printf (pending.name, guest.vmid);
        } else {
            label = format_guest_name (guest, name_format);
        }
        if (guest.is_container) {
            label += "  [CT]";
        }

        var tooltip = "%s\n%s".printf (guest.name, pending != null ? pending.tooltip : status);
        if (guest.running) {
            tooltip += "\nUptime %s\nMemory %s".printf (guest.uptime_text (), guest.memory_text ());
        }
        tooltip += "\nNode %s".printf (guest.node);
        if (guest.folder.length > 0) {
            tooltip += "\nFolder %s".printf (string.joinv ("/", guest.folder));
        }
        append_row (parent, guest.key, label, tooltip, Icons.guest_look (guest), "guest",
                    guest.connection).spinning = pending != null;
    }

    // -- expansion / selection ---------------------------------------------

    private Gtk.TreeListRow[] places () {
        Gtk.TreeListRow[] result = {};
        for (uint i = 0; i < tree.get_n_items (); i++) {
            result += tree.get_row (i);
        }
        return result;
    }

    private Gtk.TreeListRow? place_of (SidebarRow row) {
        foreach (var place in places ()) {
            if (place.item == row) {
                return place;
            }
        }
        return null;
    }

    private void remember_open () {
        foreach (var place in places ()) {
            var row = (SidebarRow) place.item;
            // A row with nothing in it has nothing to say about being open.
            if (!row.holds_rows || row.inner.n_items == 0) {
                continue;
            }
            seen_rows.add (row.identity);
            if (place.expanded) {
                open_rows.add (row.identity);
            } else {
                open_rows.remove (row.identity);
            }
        }
    }

    /* Open the rows that have just come, if they were open before. */
    private void open_fresh () {
        for (uint i = 0; i < tree.get_n_items (); i++) {
            var place = tree.get_row (i);
            var row = (SidebarRow) place.item;
            // Not while it is empty: the first rows it gets are what count.
            if (!row.holds_rows || !row.fresh || row.inner.n_items == 0) {
                continue;
            }
            row.fresh = false;
            var id = row.identity;
            place.expanded = open_rows.contains (id) || (open_unseen && !seen_rows.contains (id));
        }
    }

    /* What is expanded right now, for saving across sessions. */
    public string[] expanded_ids () {
        remember_open ();
        var array = new GenericArray<string> ();
        open_rows.foreach ((id) => array.add (id));
        array.sort (strcmp);
        return array.data;
    }

    /* Applied as rows come: at startup the tree is still empty. With nothing
     * saved, everything is open. */
    public void restore_expansion (string[] identities) {
        open_unseen = identities.length == 0;
        foreach (var id in identities) {
            open_rows.add (id);
        }
    }

    /* Guest keys currently in the tree, after filtering. */
    public string[] visible_keys () {
        var keys = new GenericArray<string> ();
        collect_keys (rows, keys);
        return keys.data;
    }

    private void collect_keys (GLib.ListStore from, GenericArray<string> keys) {
        for (uint i = 0; i < from.n_items; i++) {
            var row = (SidebarRow) from.get_item (i);
            if (row.kind == "guest") {
                keys.add (row.key);
            }
            collect_keys (row.inner, keys);
        }
    }

    public Guest[] visible_guests () {
        Guest[] result = {};
        foreach (var key in visible_keys ()) {
            var guest = guests.lookup (key);
            if (guest != null) {
                result += guest;
            }
        }
        return result;
    }

    private Gtk.TreeListRow[] selected_places () {
        Gtk.TreeListRow[] result = {};
        var bits = selection.get_selection ();
        for (uint i = 0; i < bits.get_size (); i++) {
            result += tree.get_row (bits.get_nth (i));
        }
        return result;
    }

    private SidebarRow[] selected_rows () {
        SidebarRow[] result = {};
        foreach (var place in selected_places ()) {
            result += (SidebarRow) place.item;
        }
        return result;
    }

    /* Selected rows of one kind: a range can catch a node and the guests
     * under it, and every caller wants one kind or the other. */
    private string[] selected_of_kind (string kind) {
        string[] keys = {};
        foreach (var row in selected_rows ()) {
            if (row.key != "" && row.kind == kind) {
                keys += row.key;
            }
        }
        return keys;
    }

    public string[] selected_keys () {
        return selected_of_kind ("guest");
    }

    public string? selected_key () {
        var keys = selected_keys ();
        return keys.length > 0 ? keys[0] : null;
    }

    public string[] selected_node_keys () {
        return selected_of_kind ("node");
    }

    public string? selected_node_key () {
        var keys = selected_node_keys ();
        return keys.length > 0 ? keys[0] : null;
    }

    public Node? selected_node () {
        var key = selected_node_key ();
        return key != null ? nodes.lookup (key) : null;
    }

    public Guest? selected_guest () {
        var key = selected_key ();
        return key != null ? guests.lookup (key) : null;
    }

    public Guest[] selected_guests () {
        Guest[] result = {};
        foreach (var key in selected_keys ()) {
            var guest = guests.lookup (key);
            if (guest != null) {
                result += guest;
            }
        }
        return result;
    }

    private SidebarRow? find_row (GLib.ListStore from, string key) {
        for (uint i = 0; i < from.n_items; i++) {
            var row = (SidebarRow) from.get_item (i);
            var hit = row.key == key ? row : find_row (row.inner, key);
            if (hit != null) {
                return hit;
            }
        }
        return null;
    }

    public bool select_key (string key, bool add = false) {
        var row = find_row (rows, key);
        if (row == null) {
            return false;
        }
        select_row (row, add);
        return true;
    }

    private void select_row (SidebarRow row, bool add) {
        // What it is in has to be open for it to be there at all; the row
        // itself is left as it is.
        SidebarRow[] above = {};
        for (var up = row.parent; up != null; up = up.parent) {
            above += up;
        }
        for (int i = above.length - 1; i >= 0; i--) {
            place_of (above[i]).expanded = true;
        }
        var position = place_of (row).get_position ();
        if (!add && selection.is_selected (position) && selection.get_selection ().get_size () == 1) {
            return;
        }
        selection.select_item (position, !add);
    }

    // -- events ------------------------------------------------------------

    /* Both signals every time, empty ones included: a node's page has to
     * come down when a guest is clicked, and this is what says so. */
    private string announced = "";
    private SidebarRow? announced_row = null;

    private void announce_selection () {
        announced = selection_signature ();
        var chosen = selected_rows ();
        announced_row = chosen.length > 0 ? chosen[0] : null;
        guest_selected (selected_key () ?? "");
        node_selected (selected_node_key () ?? "");
    }

    private void on_row_activated (uint position) {
        var place = tree.get_row (position);
        var row = (SidebarRow) place.item;
        if (row.kind == "guest") {
            guest_activated (row.key);
        } else if (row.kind == "node") {
            // Opening the node, as every other row opens; the expander and
            // the keyboard still fold it.
            node_activated (row.key);
        } else {
            place.expanded = !place.expanded;
        }
    }

    private void on_context_click (double x, double y) {
        // The menu hangs from the sidebar itself.
        Graphene.Point at;
        if (view.compute_point (this, { (float) x, (float) y }, out at)) {
            menu_x = at.x;
            menu_y = at.y;
        }
        Gtk.Widget? line;
        var cell = cell_at (x, y, out line);
        if (cell == null) {
            show_background_menu ();
            return;
        }
        var row = cell.row;
        line.grab_focus ();
        var position = cell.expander.list_row.get_position ();
        if (!selection.is_selected (position)) {
            selection.select_item (position, true);
        }
        if (row.kind == "connection") {
            show_connection_menu (row.id);
        } else if (row.kind == "node") {
            show_node_menu (row.key);
        } else {
            var chosen = selected_guests ();
            // A folder or "Loading..." has nothing of its own to offer.
            if (chosen.length > 0) {
                show_menu (chosen);
            }
        }
    }

    private bool on_popup_menu_key () {
        menu_x = get_width () / 2;
        menu_y = get_height () / 3;
        var chosen = selected_guests ();
        if (chosen.length > 0) {
            show_menu (chosen);
            return true;
        }
        var node_key = selected_node_key ();
        if (node_key != null) {
            show_node_menu (node_key);
            return true;
        }
        return false;
    }

    // -- menus -------------------------------------------------------------

    private double menu_x;
    private double menu_y;

    private void popup (Ui.Menu next) {
        menu = next;
        next.popup_at (this, menu_x, menu_y);
    }

    private Ui.MenuItem item (Ui.Menu into, string label) {
        var entry = new Ui.MenuItem.with_label (label);
        into.append (entry);
        return entry;
    }

    private void show_background_menu () {
        var next = new Ui.Menu ();
        item (next, "Connect...").chosen.connect (() => connect_requested ());
        popup (next);
    }

    private void show_connection_menu (string connection_id) {
        var next = new Ui.Menu ();
        Connection? connection = null;
        foreach (var candidate in connections) {
            if (candidate.id == connection_id) {
                connection = candidate;
            }
        }
        if (connection != null && connection.state == ConnectionState.FAILED) {
            item (next, "Reconnect").chosen.connect (() => reconnect_requested (connection_id));
        }
        var datacenter = item (next, "Datacenter...");
        datacenter.sensitive = connection == null || connection.state != ConnectionState.FAILED;
        datacenter.tooltip_text = "Backup jobs, pools, high availability, storage and cluster options";
        datacenter.chosen.connect (() => datacenter_requested (connection_id));
        next.separate ();
        item (next, "Disconnect").chosen.connect (() => disconnect_requested (connection_id));
        next.separate ();
        item (next, "Connect...").chosen.connect (() => connect_requested ());
        popup (next);
    }

    /* Read it, or get a shell on it. */
    private void show_node_menu (string key) {
        var node = nodes.lookup (key);
        var online = node == null || node.online;
        var next = new Ui.Menu ();
        item (next, "Open Node").chosen.connect (() => node_activated (key));
        var shell = item (next, "Open Shell");
        shell.sensitive = online;
        shell.tooltip_text = online ? "A terminal on the node itself, as the web interface's Shell is"
                                    : "The node is not answering.";
        shell.chosen.connect (() => node_action (key, "shell"));
        next.separate ();
        string[] actions = { "create_vm", "create_ct", "storage", "manage" };
        string[] labels = { "Create Virtual Machine...", "Create Container...", "Storage...", "Manage Node..." };
        for (int i = 0; i < actions.length; i++) {
            var action = actions[i];
            var entry = item (next, labels[i]);
            entry.sensitive = online;
            entry.chosen.connect (() => node_action (key, action));
        }
        next.separate ();
        item (next, "Refresh").chosen.connect (() => node_action (key, "refresh"));
        popup (next);
    }

    private void show_menu (Guest[] chosen) {
        var next = new Ui.Menu ();
        if (chosen.length > 1) {
            build_bulk_menu (next, chosen);
        } else {
            build_single_menu (next, chosen[0]);
        }
        popup (next);
    }

    /* Snapshots are deliberately absent: they are on the toolbar and in the
     * VM menu, and a menu that lists everything is one nobody reads. */
    private void build_single_menu (Ui.Menu into, Guest guest) {
        var key = guest.key;
        if (guest.template) {
            // Cloning is the only thing you do with a template.
            item (into, "Clone...").chosen.connect (() => clone_requested (key));
            into.separate ();
            append_common_items (into, guest);
            return;
        }
        item (into, "Open Console").chosen.connect (() => guest_action (key, "console"));
        into.separate ();
        foreach (var action in Actions.visible_actions (guest)) {
            if (!(guest.kind in action.kinds)) {
                continue;
            }
            var entry = item (into, action.label);
            entry.sensitive = Actions.enabled_for (action, guest);
            var name = action.name;
            entry.chosen.connect (() => guest_action (key, name));
        }
        into.separate ();
        append_common_items (into, guest);
    }

    private void append_common_items (Ui.Menu into, Guest guest) {
        var key = guest.key;
        var host = nodes.lookup ("%s/%s".printf (guest.connection, guest.node));
        var online = host == null || host.online;
        string[,] manage = {
            { "hardware", "Hardware..." }, { "options", "Options..." }, { "firewall", "Firewall..." },
            { "backup", "Back Up Now..." }, { "backups", "Backups..." },
            { "migrate", "Migrate..." }, { "template", "Convert to Template..." },
        };
        for (int i = 0; i < manage.length[0]; i++) {
            var action = manage[i, 0];
            if (action == "template" && guest.template) {
                continue;
            }
            var entry = item (into, manage[i, 1]);
            entry.sensitive = online && (action != "template" || !guest.running);
            entry.chosen.connect (() => guest_action (key, action));
        }
        into.separate ();
        item (into, "Rename...").chosen.connect (() => start_rename (key));
        if (folder_view) {
            // Existing folders are a drag away; a new one has no other way in.
            item (into, "Move to New Subfolder...").chosen.connect (() => new_subfolder (key));
        }
        var destroy_item = item (into, "Delete...");
        var reason = delete_blocked_reason (guest);
        destroy_item.sensitive = reason == null;
        destroy_item.tooltip_text = reason ?? "Destroy this guest and its disks";
        destroy_item.chosen.connect (() => delete_requested (key));

        into.separate ();
        item (into, "Refresh").chosen.connect (() => guest_action (key, "refresh"));

        // Containers have none of the console settings this dialog holds.
        if (!guest.is_container) {
            into.separate ();
            var settings = item (into, "Settings");
            settings.tooltip_text = "Console settings for this VM, stored on the server";
            settings.chosen.connect (() => settings_requested (key));
        }
    }

    /* Greyed out with a reason beats a confirmation that then fails. */
    public static string? delete_blocked_reason (Guest guest) {
        if (guest.@protected == Tristate.YES) {
            return "Protected in Proxmox. Clear the protection flag before deleting.";
        }
        if (guest.@lock != "") {
            return "A task is running on it (%s).".printf (guest.@lock);
        }
        if (guest.status != "stopped" && guest.status != "unknown") {
            return "Stop the guest before deleting it.";
        }
        return null;
    }

    private void build_bulk_menu (Ui.Menu into, Guest[] chosen) {
        var heading = item (into, "%d guests selected".printf (chosen.length));
        heading.sensitive = false;
        into.separate ();

        foreach (var action in Actions.power_actions ()) {
            if (action.name == "resume") {
                continue;  // counted under Start, per guest
            }
            int applicable = 0;
            var labels = new GenericSet<string> (str_hash, str_equal);
            foreach (var guest in chosen) {
                if (Actions.enabled_for (Actions.resolve (action.name, guest), guest)) {
                    applicable++;
                    labels.add (Actions.resolve ("start", guest).label);
                }
            }
            var label = action.label;
            if (action.name == "start" && applicable > 0) {
                // A mixed selection can need both, so say so.
                var names = new GenericArray<string> ();
                labels.foreach ((name) => names.add (name));
                names.sort (strcmp);
                label = string.joinv ("/", names.data);
            }
            var entry = item (into, "%s (%d)".printf (label, applicable));
            entry.sensitive = applicable > 0;
            var name = action.name;
            entry.chosen.connect (() => bulk_action (name));
        }

        into.separate ();
        var snapshot = item (into, "Take Snapshot (%d)".printf (chosen.length));
        var any = false;
        foreach (var guest in chosen) {
            if (!guest.template) {
                any = true;
            }
        }
        snapshot.sensitive = any;
        snapshot.chosen.connect (() => bulk_action ("snapshot-take"));
    }
}

}
