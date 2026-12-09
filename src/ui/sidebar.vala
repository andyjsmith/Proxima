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
 * Rebuilt from scratch on each poll; expansion and selection are saved and
 * restored around the rebuild rather than tracked row by row. */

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

public class Sidebar : Gtk.Box {
    private enum Col {
        KEY,      // guest or node key, or "" for structural rows
        LABEL,
        TOOLTIP,
        ICON,
        KIND,     // connection | node | folder | tag | guest | loading
        ID        // connection id, folder path, tag
    }

    public const uint PULSE_MS = 100;
    private const string DRAG_TARGET = "proxima/guest";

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
    public Icons.IconCache icons = new Icons.IconCache ();
    public string filter_text { get; private set; default = ""; }
    public string view_mode { get; private set; default = SidebarViews.NODE; }
    public string name_format { get; private set; default = "name"; }
    public bool templates_last { get; private set; default = true; }

    private bool dark = false;
    public bool is_dark { get { return dark; } }
    private Connection[] connections = {};
    private Gtk.Menu? menu = null;
    private bool suppress_selection = false;
    private GenericSet<string> saved_expanded = new GenericSet<string> (str_hash, str_equal);
    // An inline rename holds off rebuilds, which would take the editor away.
    private string? editing_key = null;
    private bool reinserting = false;
    private HashTable<string, BusyRow> busy = new HashTable<string, BusyRow> (str_hash, str_equal);
    private uint pulse = 0;
    private uint pulse_source = 0;

    public Gtk.TreeStore store;
    public Gtk.TreeView view;
    private Gtk.TreeViewColumn name_column;
    private Gtk.CellRendererText name_renderer;
    private Gtk.SearchEntry search_entry;
    private Gtk.Button view_button;
    private Gtk.Image view_image;
    private Gtk.ScrolledWindow scroll;
    private Gtk.Box empty_state;

    public Sidebar (int row_ypad = 1, string name_format = "name", bool templates_last = true) {
        Object (orientation: Gtk.Orientation.VERTICAL);
        this.name_format = name_format;
        this.templates_last = templates_last;

        store = new Gtk.TreeStore (6, typeof (string), typeof (string), typeof (string), typeof (Gdk.Pixbuf),
                                   typeof (string), typeof (string));
        view = new Gtk.TreeView.with_model (store);
        view.headers_visible = false;
        view.enable_tree_lines = true;
        view.enable_search = false;
        view.tooltip_column = Col.TOOLTIP;
        view.get_selection ().mode = Gtk.SelectionMode.MULTIPLE;

        build_columns (row_ypad);
        setup_dnd ();

        view.get_selection ().changed.connect (() => {
            if (!suppress_selection) {
                announce_selection ();
            }
        });
        view.row_activated.connect (on_row_activated);
        view.button_press_event.connect (on_button_press);
        view.popup_menu.connect (on_popup_menu_key);

        var search = build_search ();
        pack_start (search, false, false, 0);

        scroll = new Gtk.ScrolledWindow (null, null);
        scroll.set_policy (Gtk.PolicyType.AUTOMATIC, Gtk.PolicyType.AUTOMATIC);
        scroll.add (view);
        pack_start (scroll, true, true, 0);

        empty_state = build_empty_state ();
        pack_start (empty_state, true, true, 0);

        // A hidden sidebar must stay hidden through the window's show_all(),
        // so its children are shown here and the sidebar itself opts out.
        search.show_all ();
        scroll.show_all ();
        no_show_all = true;
    }

    // -- construction ------------------------------------------------------

    private void build_columns (int row_ypad) {
        var column = new Gtk.TreeViewColumn ();

        // The spinner stands in the icon's place, so a working row does not
        // get wider than its neighbours.
        var spinner = new Gtk.CellRendererSpinner ();
        spinner.xpad = 2;
        spinner.size = Gtk.IconSize.MENU;
        spinner.active = true;
        column.pack_start (spinner, false);
        column.set_cell_data_func (spinner, (col, cell, model, row) => {
            var key = row_string (model, row, Col.KEY);
            var is_busy = key != "" && busy.contains (key);
            cell.visible = is_busy;
            if (is_busy) {
                // One counter for all, so they turn together.
                ((Gtk.CellRendererSpinner) cell).pulse = pulse;
            }
        });

        var icon = new Gtk.CellRendererPixbuf ();
        icon.xpad = 2;
        column.pack_start (icon, false);
        column.add_attribute (icon, "pixbuf", Col.ICON);
        column.set_cell_data_func (icon, (col, cell, model, row) => {
            var key = row_string (model, row, Col.KEY);
            cell.visible = !(key != "" && busy.contains (key));
        });

        name_renderer = new Gtk.CellRendererText ();
        name_renderer.ypad = row_ypad;
        name_renderer.ellipsize = Pango.EllipsizeMode.END;
        // Editable only for the duration of one deliberate rename: left on,
        // a second click on a selected row renames a VM by accident.
        name_renderer.edited.connect (on_name_edited);
        name_renderer.editing_started.connect ((editable, path) => {
            if (editable is Gtk.Entry) {
                ((Gtk.Entry) editable).insert_text.connect (on_name_insert);
            }
        });
        name_renderer.editing_canceled.connect (end_editing);
        column.pack_start (name_renderer, true);
        column.add_attribute (name_renderer, "text", Col.LABEL);
        column.expand = true;
        name_column = column;
        view.append_column (column);
    }

    private static string row_string (Gtk.TreeModel model, Gtk.TreeIter row, int column) {
        Value value;
        model.get_value (row, column, out value);
        unowned string? text = value.get_string ();
        return text ?? "";
    }

    private Gtk.Box build_search () {
        var box = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 4);
        box.get_style_context ().add_class ("sidebar-search");

        search_entry = new Gtk.SearchEntry ();
        search_entry.placeholder_text = "Search guests";
        search_entry.tooltip_text = "Filter every server by name, VMID, node, status, tag or type";
        search_entry.search_changed.connect (() => {
            filter_text = search_entry.text.strip ().down ();
            rebuild ();
            filter_changed ();
        });
        box.pack_start (search_entry, true, true, 0);

        view_button = new Gtk.Button ();
        view_button.relief = Gtk.ReliefStyle.NONE;
        view_image = new Gtk.Image.from_icon_name ("folder-symbolic", Gtk.IconSize.MENU);
        view_button.add (view_image);
        view_button.clicked.connect (cycle_view);
        box.pack_start (view_button, false, false, 0);
        update_view_button ();
        return box;
    }

    private Gtk.Box build_empty_state () {
        var box = new Gtk.Box (Gtk.Orientation.VERTICAL, 10);
        box.valign = Gtk.Align.CENTER;
        box.halign = Gtk.Align.CENTER;
        box.no_show_all = true;

        var label = new Gtk.Label ("No connections");
        label.get_style_context ().add_class ("dim");
        box.pack_start (label, false, false, 0);

        var button = new Gtk.Button.with_label ("Connect...");
        button.clicked.connect (() => connect_requested ());
        box.pack_start (button, false, false, 0);
        label.show ();
        button.show ();
        return box;
    }

    /* Dragging a guest onto a folder moves it, in folder view only. A
     * private target keeps drops from other applications out. */
    private void setup_dnd () {
        Gtk.TargetEntry[] targets = { { DRAG_TARGET, Gtk.TargetFlags.SAME_WIDGET, 0 } };
        view.drag_data_get.connect (on_drag_data_get);
        view.drag_data_received.connect (on_drag_data_received);
        view.drag_motion.connect (on_drag_motion);
        view.enable_model_drag_source (Gdk.ModifierType.BUTTON1_MASK, targets, Gdk.DragAction.MOVE);
        view.enable_model_drag_dest (targets, Gdk.DragAction.MOVE);
    }

    // -- busy rows ---------------------------------------------------------

    /* Which guests are waiting on a change they asked for. The name lets a
     * rename show its new value at once. */
    public void set_busy (HashTable<string, BusyRow> next) {
        var had = busy.size () > 0;
        var relabel = false;
        var same = next.size () == busy.size ();
        next.foreach ((key, row) => {
            var old = busy.lookup (key);
            if (old == null || old.tooltip != row.tooltip || old.name != row.name) {
                same = false;
            }
            if ((old == null ? null : old.name) != row.name) {
                relabel = true;
            }
        });
        busy.foreach ((key, row) => {
            if (!next.contains (key) && row.name != null) {
                relabel = true;
            }
        });
        if (same) {
            return;
        }
        busy = new HashTable<string, BusyRow> (str_hash, str_equal);
        next.foreach ((key, row) => busy.insert (key, row));
        if (relabel) {
            rebuild ();
        } else {
            view.queue_draw ();
        }
        if ((busy.size () > 0) != had) {
            sync_pulse ();
        }
    }

    /* The animation timer runs only while something is spinning. */
    private void sync_pulse () {
        if (busy.size () > 0 && pulse_source == 0) {
            pulse_source = Timeout.add (PULSE_MS, () => {
                if (busy.size () == 0) {
                    pulse_source = 0;
                    return Source.REMOVE;
                }
                pulse++;
                view.queue_draw ();
                return Source.CONTINUE;
            });
        } else if (busy.size () == 0 && pulse_source != 0) {
            Source.remove (pulse_source);
            pulse_source = 0;
        }
    }

    /* Drop the animation timer, so a closing window leaves none behind. */
    public void stop () {
        busy.remove_all ();
        sync_pulse ();
    }

    // -- appearance --------------------------------------------------------

    public void set_row_ypad (int ypad) {
        name_renderer.ypad = ypad;
        view.queue_resize ();
    }

    public void set_dark (bool value) {
        if (value == dark) {
            return;
        }
        dark = value;
        icons.clear ();
        rebuild ();
    }

    public void update_view_button () {
        view_image.set_from_icon_name (SidebarViews.icon (view_mode), Gtk.IconSize.MENU);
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

    /* GTK's own row editor, so it reads like renaming a file. */
    public void start_rename (string key) {
        Gtk.TreeIter row;
        if (!find_row (key, out row)) {
            return;
        }
        var guest = guests.lookup (key);
        if (guest == null) {
            return;
        }
        editing_key = key;
        // The bare name, not the formatted "name (id)" the row shows.
        store.set (row, Col.LABEL, guest.name);
        name_renderer.editable = true;
        view.set_cursor (store.get_path (row), name_column, true);
    }

    /* Only what Proxmox will accept can be typed; the rest is dropped
     * silently, since a typed space is a slip, not a question. */
    private void on_name_insert (Gtk.Editable editable, string text, int length, ref int position) {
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

    private void on_name_edited (string path, string text) {
        var key = editing_key;
        editing_key = null;
        name_renderer.editable = false;
        var guest = key != null ? guests.lookup (key) : null;
        var name = text.strip ();
        if (guest != null && name != "" && name != guest.name) {
            guest_renamed (key, name);
        }
        rebuild ();
    }

    private void end_editing () {
        editing_key = null;
        name_renderer.editable = false;
        rebuild ();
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
        var selected_keys_now = selected_keys ();
        var selected_nodes_now = selected_node_keys ();
        var expanded = expanded_set ();
        if (expanded.length == 0) {
            expanded = saved_expanded;
        }

        // Clearing the store empties the selection, which would otherwise
        // announce "nothing selected" on every poll -- the flicker.
        suppress_selection = true;
        store.clear ();
        foreach (var connection in connections) {
            add_connection (connection);
        }
        var has_connections = connections.length > 0;
        scroll.visible = has_connections;
        empty_state.visible = !has_connections;

        restore_expansion_now (expanded);
        Gtk.TreeIter first;
        if (store.get_iter_first (out first)) {
            saved_expanded = new GenericSet<string> (str_hash, str_equal);
        }
        foreach (var key in selected_keys_now) {
            select_key (key, true);
        }
        foreach (var key in selected_nodes_now) {
            select_key (key, true);
        }
        suppress_selection = false;

        if (selection_signature () != selected) {
            announce_selection ();
        }
    }

    private string selection_signature () {
        return string.joinv ("\n", selected_keys ()) + "\n--\n" + string.joinv ("\n", selected_node_keys ());
    }

    private Gtk.TreeIter append_row (Gtk.TreeIter? parent, string key, string label, string tooltip,
                                     Gdk.Pixbuf? icon, string kind, string id) {
        Gtk.TreeIter row;
        store.append (out row, parent);
        store.set (row, Col.KEY, key, Col.LABEL, label, Col.TOOLTIP, tooltip, Col.ICON, icon,
                   Col.KIND, kind, Col.ID, id);
        return row;
    }

    private string palette (string role) {
        return Icons.colour (role, dark);
    }

    private void add_connection (Connection connection) {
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
        var root = append_row (null, "", label, tooltip, icons.get (icon_name, palette (role)), "connection",
                               connection.id);

        if (connection.state == ConnectionState.CONNECTED && !connection.loaded) {
            append_row (root, "", "Loading...", "Fetching the inventory",
                        icons.get ("content-loading-symbolic", palette ("stopped")), "loading", connection.id);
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

    private Gtk.TreeIter add_node_row (Gtk.TreeIter root, Connection connection, string node_name, Guest[] members) {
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
        var icon = node != null ? Icons.node_icon (node, dark, Icons.ICON_SIZE, icons)
                                : icons.get ("computer-symbolic", palette ("group"));
        return append_row (root, key, label, tooltip, icon, "node", key);
    }

    private Guest[] guests_of (Connection connection) {
        Guest[] all = {};
        connection.mutex.lock ();
        connection.guests.foreach ((key, guest) => { all += guest; });
        connection.mutex.unlock ();
        return all;
    }

    private void add_node_view (Gtk.TreeIter root, Connection connection, Guest[] matching) {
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
    private void add_node_rows (Gtk.TreeIter root, Connection connection) {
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
    private void add_tag_view (Gtk.TreeIter root, Connection connection, Guest[] matching) {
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
                                  icons.get ("user-bookmarks-symbolic", palette (role)), "tag",
                                  "%s#%s".printf (connection.id, group.spelling));
            foreach (var guest in group.members) {
                add_guest (row, guest);
            }
        }
    }

    /* Nodes first, then the folder tree. A guest whose notes have not been
     * read yet is held back rather than drawn at the root, where it would
     * jump into its folder a moment later. */
    private void add_folder_view (Gtk.TreeIter root, Connection connection, Guest[] matching) {
        Guest[] known = {};
        foreach (var guest in matching) {
            if (guest.notes_loaded) {
                known += guest;
            }
        }
        if (known.length == 0 && matching.length > 0) {
            append_row (root, "", "Loading folders...", "Reading guest notes",
                        icons.get ("content-loading-symbolic", palette ("stopped")), "loading", connection.id);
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

        var folder_rows = new HashTable<string, Gtk.TreeIter?> (str_hash, str_equal);
        ordered.foreach ((joined) => {
            var path = joined.split ("/");
            var parent_key = string.joinv ("/", path[0:path.length - 1]);
            Gtk.TreeIter parent = root;
            if (path.length > 1 && folder_rows.contains (parent_key)) {
                parent = folder_rows.lookup (parent_key);
            }
            var row = append_row (parent, "", path[path.length - 1], joined,
                                  icons.get ("folder-symbolic", palette ("group")), "folder",
                                  "%s\t%s".printf (connection.id, joined));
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
            Gtk.TreeIter parent = root;
            if (guest.folder.length > 0 && folder_rows.contains (joined)) {
                parent = folder_rows.lookup (joined);
            }
            add_guest (parent, guest);
        });
    }

    private void add_guest (Gtk.TreeIter parent, Guest guest) {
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
        append_row (parent, guest.key, label, tooltip, Icons.guest_icon (guest, dark, Icons.ICON_SIZE, icons),
                    "guest", guest.connection);
    }

    // -- expansion / selection ---------------------------------------------

    private string row_identity (Gtk.TreeIter row) {
        return "%s:%s".printf (row_string (store, row, Col.KIND), row_string (store, row, Col.ID));
    }

    private GenericSet<string> expanded_set () {
        var expanded = new GenericSet<string> (str_hash, str_equal);
        view.map_expanded_rows ((tree, path) => {
            Gtk.TreeIter row;
            if (store.get_iter (out row, path)) {
                expanded.add (row_identity (row));
            }
        });
        return expanded;
    }

    /* What is expanded right now, for saving across sessions. */
    public string[] expanded_ids () {
        var expanded = expanded_set ();
        if (expanded.length == 0) {
            expanded = saved_expanded;
        }
        var array = new GenericArray<string> ();
        expanded.foreach ((id) => array.add (id));
        array.sort (strcmp);
        return array.data;
    }

    /* Applied on the next rebuild: at startup the tree is still empty. */
    public void restore_expansion (string[] identities) {
        saved_expanded = new GenericSet<string> (str_hash, str_equal);
        foreach (var id in identities) {
            saved_expanded.add (id);
        }
    }

    private void restore_expansion_now (GenericSet<string> expanded) {
        if (expanded.length == 0) {
            view.expand_all ();
            return;
        }
        walk_expand (null, expanded);
    }

    private void walk_expand (Gtk.TreeIter? parent, GenericSet<string> expanded) {
        Gtk.TreeIter row;
        if (!store.iter_children (out row, parent)) {
            return;
        }
        do {
            if (expanded.contains (row_identity (row))) {
                view.expand_row (store.get_path (row), false);
            }
            walk_expand (row, expanded);
        } while (store.iter_next (ref row));
    }

    /* Guest keys currently in the tree, after filtering. */
    public string[] visible_keys () {
        string[] keys = {};
        store.foreach ((model, path, row) => {
            var key = row_string (model, row, Col.KEY);
            if (key != "" && row_string (model, row, Col.KIND) == "guest") {
                keys += key;
            }
            return false;
        });
        return keys;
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

    /* Selected rows of one kind: a rubber band can catch a node and the
     * guests under it, and every caller wants one kind or the other. */
    private string[] selected_of_kind (string kind) {
        Gtk.TreeModel model;
        var paths = view.get_selection ().get_selected_rows (out model);
        string[] keys = {};
        foreach (var path in paths) {
            Gtk.TreeIter row;
            if (model.get_iter (out row, path)) {
                var key = row_string (model, row, Col.KEY);
                if (key != "" && row_string (model, row, Col.KIND) == kind) {
                    keys += key;
                }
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

    private bool find_row (string key, out Gtk.TreeIter found) {
        Gtk.TreeIter? hit = null;
        store.foreach ((model, path, row) => {
            if (row_string (model, row, Col.KEY) == key) {
                hit = row;
                return true;
            }
            return false;
        });
        if (hit != null) {
            found = hit;
            return true;
        }
        found = Gtk.TreeIter ();
        return false;
    }

    public bool select_key (string key, bool add = false) {
        Gtk.TreeIter row;
        if (!find_row (key, out row)) {
            return false;
        }
        var path = store.get_path (row);
        // Ancestors only: expand_to_path expands the row itself too, which
        // made a selected node impossible to collapse -- every poll's
        // rebuild sprang it open again.
        var parent = path.copy ();
        if (parent.up () && parent.get_depth () > 0) {
            view.expand_to_path (parent);
        }
        var selection = view.get_selection ();
        if (!add) {
            if (selection.count_selected_rows () == 1 && selection.path_is_selected (path)) {
                return true;
            }
            selection.unselect_all ();
        }
        selection.select_path (path);
        return true;
    }

    // -- drag and drop -----------------------------------------------------

    private void on_drag_data_get (Gdk.DragContext context, Gtk.SelectionData data, uint info, uint time) {
        var keys = selected_keys ();
        if (keys.length > 0) {
            data.set (data.get_target (), 8, string.joinv ("\n", keys).data);
        }
    }

    private bool on_drag_motion (Gdk.DragContext context, int x, int y, uint time) {
        if (!folder_view) {
            Gdk.drag_status (context, 0, time);
            return true;
        }
        Gtk.TreePath? path;
        Gtk.TreeViewDropPosition position;
        if (!view.get_dest_row_at_pos (x, y, out path, out position) || path == null) {
            Gdk.drag_status (context, Gdk.DragAction.MOVE, time);
            return true;
        }
        Gtk.TreeIter row;
        store.get_iter (out row, path);
        var kind = row_string (store, row, Col.KIND);
        var allowed = kind == "folder" || kind == "connection";
        Gdk.drag_status (context, allowed ? Gdk.DragAction.MOVE : 0, time);
        return true;
    }

    private void on_drag_data_received (Gdk.DragContext context, int x, int y, Gtk.SelectionData data,
                                        uint info, uint time) {
        Signal.stop_emission_by_name (view, "drag-data-received");
        if (!folder_view) {
            Gtk.drag_finish (context, false, false, time);
            return;
        }
        var payload = data.get_data ();
        var text = payload != null && payload.length > 0 ? Wire.text (payload) : "";
        var target = "";
        Gtk.TreePath? path;
        Gtk.TreeViewDropPosition position;
        if (view.get_dest_row_at_pos (x, y, out path, out position) && path != null) {
            Gtk.TreeIter row;
            store.get_iter (out row, path);
            var kind = row_string (store, row, Col.KIND);
            if (kind == "folder") {
                var id = row_string (store, row, Col.ID);
                var tab = id.index_of ("\t");
                target = tab >= 0 ? id.substring (tab + 1) : id;
            } else if (kind != "connection") {
                Gtk.drag_finish (context, false, false, time);
                return;
            }
        }
        foreach (var key in text.split ("\n")) {
            if (key != "" && guests.contains (key)) {
                guest_moved (key, target);
            }
        }
        Gtk.drag_finish (context, true, false, time);
    }

    // -- events ------------------------------------------------------------

    /* Both signals every time, empty ones included: a node's page has to
     * come down when a guest is clicked, and this is what says so. */
    private void announce_selection () {
        guest_selected (selected_key () ?? "");
        node_selected (selected_node_key () ?? "");
    }

    private void on_row_activated (Gtk.TreePath path, Gtk.TreeViewColumn column) {
        Gtk.TreeIter row;
        store.get_iter (out row, path);
        var key = row_string (store, row, Col.KEY);
        var kind = row_string (store, row, Col.KIND);
        if (key != "" && kind == "guest") {
            guest_activated (key);
        } else if (key != "" && kind == "node") {
            // Opening the node, as every other row opens; the expander and
            // the keyboard still fold it.
            node_activated (key);
        } else if (view.is_row_expanded (path)) {
            view.collapse_row (path);
        } else {
            view.expand_row (path, false);
        }
    }

    private bool on_button_press (Gdk.EventButton event) {
        if (event.type != Gdk.EventType.BUTTON_PRESS || event.button != 3) {
            return false;
        }
        Gtk.TreePath? path;
        if (!view.get_path_at_pos ((int) event.x, (int) event.y, out path, null, null, null) || path == null) {
            show_background_menu (event);
            return true;
        }
        var selection = view.get_selection ();
        if (!selection.path_is_selected (path)) {
            selection.unselect_all ();
            selection.select_path (path);
        }
        Gtk.TreeIter row;
        store.get_iter (out row, path);
        var kind = row_string (store, row, Col.KIND);
        if (kind == "connection") {
            show_connection_menu (row_string (store, row, Col.ID), event);
            return true;
        }
        if (kind == "node") {
            show_node_menu (row_string (store, row, Col.KEY), event);
            return true;
        }
        var chosen = selected_guests ();
        if (chosen.length == 0) {
            // A folder or "Loading...": nothing of its own to offer.
            return true;
        }
        show_menu (chosen, event);
        return true;
    }

    private bool on_popup_menu_key () {
        var chosen = selected_guests ();
        if (chosen.length > 0) {
            show_menu (chosen, null);
            return true;
        }
        var node_key = selected_node_key ();
        if (node_key != null) {
            show_node_menu (node_key, null);
            return true;
        }
        return false;
    }

    // -- menus -------------------------------------------------------------

    private void popup (Gtk.Menu next, Gdk.Event? event) {
        next.show_all ();
        menu = next;
        if (event != null) {
            next.popup_at_pointer (event);
        } else {
            next.popup_at_widget (view, Gdk.Gravity.CENTER, Gdk.Gravity.NORTH_WEST, null);
        }
    }

    private Gtk.MenuItem item (Gtk.Menu into, string label) {
        var entry = new Gtk.MenuItem.with_label (label);
        into.append (entry);
        return entry;
    }

    private void show_background_menu (Gdk.Event event) {
        var next = new Gtk.Menu ();
        item (next, "Connect...").activate.connect (() => connect_requested ());
        popup (next, event);
    }

    private void show_connection_menu (string connection_id, Gdk.Event event) {
        var next = new Gtk.Menu ();
        Connection? connection = null;
        foreach (var candidate in connections) {
            if (candidate.id == connection_id) {
                connection = candidate;
            }
        }
        if (connection != null && connection.state == ConnectionState.FAILED) {
            item (next, "Reconnect").activate.connect (() => reconnect_requested (connection_id));
        }
        var datacenter = item (next, "Datacenter...");
        datacenter.sensitive = connection == null || connection.state != ConnectionState.FAILED;
        datacenter.tooltip_text = "Backup jobs, pools, high availability, storage and cluster options";
        datacenter.activate.connect (() => datacenter_requested (connection_id));
        next.append (new Gtk.SeparatorMenuItem ());
        item (next, "Disconnect").activate.connect (() => disconnect_requested (connection_id));
        next.append (new Gtk.SeparatorMenuItem ());
        item (next, "Connect...").activate.connect (() => connect_requested ());
        popup (next, event);
    }

    /* Read it, or get a shell on it. */
    private void show_node_menu (string key, Gdk.Event? event) {
        var node = nodes.lookup (key);
        var online = node == null || node.online;
        var next = new Gtk.Menu ();
        item (next, "Open Node").activate.connect (() => node_activated (key));
        var shell = item (next, "Open Shell");
        shell.sensitive = online;
        shell.tooltip_text = online ? "A terminal on the node itself, as the web interface's Shell is"
                                    : "The node is not answering.";
        shell.activate.connect (() => node_action (key, "shell"));
        next.append (new Gtk.SeparatorMenuItem ());
        string[] actions = { "create_vm", "create_ct", "storage", "manage" };
        string[] labels = { "Create Virtual Machine...", "Create Container...", "Storage...", "Manage Node..." };
        for (int i = 0; i < actions.length; i++) {
            var action = actions[i];
            var entry = item (next, labels[i]);
            entry.sensitive = online;
            entry.activate.connect (() => node_action (key, action));
        }
        next.append (new Gtk.SeparatorMenuItem ());
        item (next, "Refresh").activate.connect (() => node_action (key, "refresh"));
        popup (next, event);
    }

    private void show_menu (Guest[] chosen, Gdk.Event? event) {
        var next = new Gtk.Menu ();
        if (chosen.length > 1) {
            build_bulk_menu (next, chosen);
        } else {
            build_single_menu (next, chosen[0]);
        }
        popup (next, event);
    }

    /* Snapshots are deliberately absent: they are on the toolbar and in the
     * VM menu, and a menu that lists everything is one nobody reads. */
    private void build_single_menu (Gtk.Menu into, Guest guest) {
        var key = guest.key;
        if (guest.template) {
            // Cloning is the only thing you do with a template.
            item (into, "Clone...").activate.connect (() => clone_requested (key));
            into.append (new Gtk.SeparatorMenuItem ());
            append_common_items (into, guest);
            return;
        }
        item (into, "Open Console").activate.connect (() => guest_action (key, "console"));
        into.append (new Gtk.SeparatorMenuItem ());
        foreach (var action in Actions.visible_actions (guest)) {
            if (!(guest.kind in action.kinds)) {
                continue;
            }
            var entry = item (into, action.label);
            entry.sensitive = Actions.enabled_for (action, guest);
            var name = action.name;
            entry.activate.connect (() => guest_action (key, name));
        }
        into.append (new Gtk.SeparatorMenuItem ());
        append_common_items (into, guest);
    }

    private void append_common_items (Gtk.Menu into, Guest guest) {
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
            entry.activate.connect (() => guest_action (key, action));
        }
        into.append (new Gtk.SeparatorMenuItem ());
        item (into, "Rename...").activate.connect (() => start_rename (key));
        if (folder_view) {
            // Existing folders are a drag away; a new one has no other way in.
            item (into, "Move to New Subfolder...").activate.connect (() => new_subfolder (key));
        }
        var delete = item (into, "Delete...");
        var reason = delete_blocked_reason (guest);
        delete.sensitive = reason == null;
        delete.tooltip_text = reason ?? "Destroy this guest and its disks";
        delete.activate.connect (() => delete_requested (key));

        into.append (new Gtk.SeparatorMenuItem ());
        item (into, "Refresh").activate.connect (() => guest_action (key, "refresh"));

        // Containers have none of the console settings this dialog holds.
        if (!guest.is_container) {
            into.append (new Gtk.SeparatorMenuItem ());
            var settings = item (into, "Settings");
            settings.tooltip_text = "Console settings for this VM, stored on the server";
            settings.activate.connect (() => settings_requested (key));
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

    private void build_bulk_menu (Gtk.Menu into, Guest[] chosen) {
        var heading = item (into, "%d guests selected".printf (chosen.length));
        heading.sensitive = false;
        into.append (new Gtk.SeparatorMenuItem ());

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
            entry.activate.connect (() => bulk_action (name));
        }

        into.append (new Gtk.SeparatorMenuItem ());
        var snapshot = item (into, "Take Snapshot (%d)".printf (chosen.length));
        var any = false;
        foreach (var guest in chosen) {
            if (!guest.template) {
                any = true;
            }
        }
        snapshot.sensitive = any;
        snapshot.activate.connect (() => bulk_action ("snapshot-take"));
    }
}

}
