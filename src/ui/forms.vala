/* Pieces the guest and storage dialogs share: running API calls off the
 * main thread, a labelled form grid, and pickers for nodes, storages,
 * bridges and volumes that fill themselves in the background.
 *
 * The API is synchronous, so every call happens on a worker thread and its
 * answer comes back through the main loop. A dialog that closes before the
 * answer arrives simply ignores it: each picker checks it is still in a
 * window before touching itself. */

namespace Proxima {

namespace Background {
    public delegate void Job () throws Error;
    public delegate void Done (string? error);

    /* Run 'job' on a worker thread, then 'done' on the main thread with the
     * error message, or null if it worked. */
    public void run (string name, owned Job job, owned Done done) {
        new Thread<bool> (name, () => {
            string? problem = null;
            try {
                job ();
            } catch (Error e) {
                problem = e.message;
            }
            Idle.add (() => {
                done (problem);
                return false;
            });
            return true;
        });
    }
}

/* A two-column grid of labelled rows, with headings and notes between. */
public class FormGrid : Gtk.Grid {
    private int row = 0;

    public FormGrid () {
        row_spacing = 6;
        column_spacing = 12;
        border_width = 12;
    }

    public Gtk.Widget add_row (string label, Gtk.Widget widget, string? tooltip = null) {
        var key = Dialogs.key_label (label);
        attach (key, 0, row, 1, 1);
        widget.hexpand = true;
        attach (widget, 1, row, 1, 1);
        widget.set_data<Gtk.Widget> ("form-label", key);
        if (tooltip != null) {
            key.tooltip_text = tooltip;
            widget.tooltip_text = tooltip;
        }
        row++;
        return widget;
    }

    /* Show or hide a row: its widget and the label beside it. */
    public static void show_row (Gtk.Widget widget, bool visible) {
        widget.visible = visible;
        var label = widget.get_data<Gtk.Widget> ("form-label");
        if (label != null) {
            label.visible = visible;
        }
    }

    /* A widget across both columns, such as a check button. */
    public Gtk.Widget add_wide (Gtk.Widget widget, string? tooltip = null) {
        attach (widget, 0, row++, 2, 1);
        if (tooltip != null) {
            widget.tooltip_text = tooltip;
        }
        return widget;
    }

    public void add_heading (string text) {
        var label = new Gtk.Label (null);
        label.set_markup ("<b>%s</b>".printf (Markup.escape_text (text)));
        label.xalign = 0;
        label.margin_top = row > 0 ? 10 : 0;
        attach (label, 0, row++, 2, 1);
    }

    public Gtk.Label add_note (string text) {
        var label = new Gtk.Label (text);
        label.xalign = 0;
        label.wrap = true;
        label.max_width_chars = 60;
        label.get_style_context ().add_class ("dim-label");
        attach (label, 0, row++, 2, 1);
        return label;
    }
}

namespace Forms {
    public Gtk.SpinButton spin (double min, double max, double step, double value) {
        var widget = new Gtk.SpinButton.with_range (min, max, step);
        widget.value = value;
        widget.numeric = true;
        return widget;
    }

    /* A spin button in MiB that also takes sizes with units: "4G", "4GB",
     * "1.5 GiB", "512M" are converted as the box is left or Enter pressed. */
    public Gtk.SpinButton memory (Gtk.SpinButton widget) {
        widget.numeric = false;
        widget.input.connect ((out new_value) => {
            var mib = GuestConfig.parse_mib (widget.text);
            if (mib < 0) {
                new_value = widget.value;
                return Gtk.INPUT_ERROR;
            }
            new_value = (double) mib;
            return 1;
        });
        if (widget.tooltip_text == null) {
            widget.tooltip_text = "MiB, or a size with its unit: 4G, 4GB, 512M";
        }
        return widget;
    }

    public Gtk.ComboBoxText choices (string[,] pairs, string? active = null) {
        var combo = new Gtk.ComboBoxText ();
        for (int i = 0; i < pairs.length[0]; i++) {
            combo.append (pairs[i, 0], pairs[i, 1]);
        }
        if (active != null) {
            combo.active_id = active;
        }
        if (combo.active_id == null && pairs.length[0] > 0) {
            combo.active = 0;
        }
        return combo;
    }

    public void sort (string[] items) {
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

    /* A GenericArray's data is not NULL-terminated; string.joinv needs it to be. */
    public string[] strings (GenericArray<string> items) {
        string[] result = {};
        foreach (var item in items) {
            result += item;
        }
        return result;
    }

    public bool digits (string text) {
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

    /* A dialog's message area: red for problems, dim for hints. */
    public void say (Gtk.Label label, string text, bool problem = true) {
        if (problem && text != "") {
            label.set_markup ("<span foreground='#d0403a'>%s</span>".printf (Markup.escape_text (text)));
        } else {
            label.label = text;
        }
    }
}

/* Whether a widget is still worth updating when an answer comes back:
 * not destroyed, and still inside a window. */
namespace Alive {
    public void track (Gtk.Widget widget) {
        widget.destroy.connect (() => widget.set_data<bool> ("proxima-gone", true));
    }

    public bool check (Gtk.Widget widget) {
        return !widget.get_data<bool> ("proxima-gone") && widget.get_toplevel () is Gtk.Window;
    }
}

/* A list (or anything) with a spinner over it while it loads. Calls nest:
 * the spinner goes once every start has its stop. */
public class Busy : Gtk.Overlay {
    private Gtk.Box indicator;
    private Gtk.Spinner spinner;
    private int count = 0;

    public Busy (Gtk.Widget? child = null, string text = "Loading...") {
        if (child != null) {
            add (child);
        }
        spinner = new Gtk.Spinner ();
        var label = new Gtk.Label (text);
        label.get_style_context ().add_class ("dim-label");
        indicator = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 8);
        indicator.halign = Gtk.Align.CENTER;
        indicator.valign = Gtk.Align.CENTER;
        indicator.pack_start (spinner, false, false, 0);
        indicator.pack_start (label, false, false, 0);
        indicator.no_show_all = true;
        add_overlay (indicator);
        set_overlay_pass_through (indicator, true);
    }

    public void start () {
        if (count++ == 0) {
            spinner.start ();
            spinner.show ();
            foreach (var child in indicator.get_children ()) {
                child.show ();
            }
            indicator.show ();
        }
    }

    public void stop () {
        if (count > 0 && --count == 0) {
            spinner.stop ();
            indicator.hide ();
        }
    }

    /* Background.run with the spinner showing until the answer is in. */
    public void fetch (string name, owned Background.Job job, owned Background.Done done) {
        start ();
        Background.run (name, (owned) job, (problem) => {
            stop ();
            done (problem);
        });
    }
}

/* Online nodes of one connection. */
public class NodePicker : Gtk.ComboBoxText {
    private ProxmoxApi api;

    public NodePicker (ProxmoxApi api, string initial) {
        this.api = api;
        Alive.track (this);
        if (initial != "") {
            append (initial, initial);
            active_id = initial;
        }
        reload ();
    }

    public string node { owned get { return active_id ?? ""; } }

    public void reload () {
        Node[] nodes = {};
        Background.run ("nodes", () => { nodes = api.nodes (); }, (problem) => {
            if (problem != null || !Alive.check (this)) {
                return;
            }
            string[] names = {};
            foreach (var node in nodes) {
                if (node.online) {
                    names += node.name;
                }
            }
            if (names.length == 0) {
                return;
            }
            Forms.sort (names);
            var current = active_id;
            var chosen = current != null && current in names ? current : names[0];
            // Pickers that follow this one ignore the moment with no node.
            if (current == chosen && names.length == get_model ().iter_n_children (null)) {
                return;
            }
            remove_all ();
            foreach (var name in names) {
                append (name, name);
            }
            active_id = chosen;
        });
    }
}

/* Storages on a node that hold one kind of content, with their free space. */
public class StoragePicker : Gtk.ComboBoxText {
    private ProxmoxApi api;
    private string content;
    private bool allow_none;
    private string none_label;
    private HashTable<string, string> types = new HashTable<string, string> (str_hash, str_equal);
    private int generation = 0;
    private const string LOADING = "(loading)";
    private string? pending = null;
    private bool loading = false;
    public signal void loaded ();

    public StoragePicker (ProxmoxApi api, string content, bool allow_none = false, string none_label = "None") {
        this.api = api;
        this.content = content;
        this.allow_none = allow_none;
        this.none_label = none_label;
        Alive.track (this);
        if (allow_none) {
            append ("", none_label);
            active_id = "";
        }
    }

    public string storage {
        owned get {
            var id = active_id ?? "";
            return id == LOADING ? "" : id;
        }
    }

    /* "dir", "lvmthin", "zfspool"...: what decides the disk formats offered. */
    public string storage_type (string? id = null) {
        return types.lookup (id ?? storage) ?? "";
    }

    public void load (string node, string? prefer = null) {
        if (node == "") {
            return;
        }
        var mine = ++generation;
        var current = prefer ?? (active_id == LOADING ? pending : active_id);
        pending = current;
        remove_all ();
        append (LOADING, "Loading...");
        active_id = LOADING;
        sensitive_loading (true);
        JsonValue[] rows = {};
        Background.run ("storages", () => { rows = api.node_storages (node, content); }, (problem) => {
            if (!Alive.check (this) || mine != generation) {
                return;
            }
            sensitive_loading (false);
            remove_all ();
            if (allow_none) {
                append ("", none_label);
            }
            string[] ids = {};
            foreach (var row in rows) {
                var id = row.get_str ("storage");
                if (id == "") {
                    continue;
                }
                ids += id;
                types.insert (id, row.get_str ("type"));
                var avail = row.get_int ("avail", -1);
                var label = avail >= 0 ? "%s (%s free)".printf (id, GuestConfig.human_size (avail)) : id;
                append (id, label);
            }
            if (current != null && (current in ids || (allow_none && current == ""))) {
                active_id = current;
            } else if (ids.length > 0 && !allow_none) {
                // local-lvm and local-zfs are where the web UI puts disks.
                active_id = "local-lvm" in ids ? "local-lvm" : ("local-zfs" in ids ? "local-zfs" : ids[0]);
            } else if (allow_none) {
                active_id = "";
            }
            if (problem != null) {
                tooltip_text = problem;
            }
            loaded ();
        });
    }

    private bool was_sensitive = true;

    private void sensitive_loading (bool now) {
        if (now && !loading) {
            was_sensitive = sensitive;
            sensitive = false;
        } else if (!now && loading) {
            sensitive = was_sensitive;
        }
        loading = now;
    }

    /* Callers that switch sensitivity while a load is under way. */
    public void set_usable (bool usable) {
        if (loading) {
            was_sensitive = usable;
        } else {
            sensitive = usable;
        }
    }
}

/* The volumes of one content type on one storage (ISOs, templates), with
 * type-to-filter: what is typed narrows the list to names containing it. */
public class VolumePicker : Gtk.ComboBoxText {
    private ProxmoxApi api;
    private string content;
    private HashTable<string, string> by_name = new HashTable<string, string> (str_hash, str_equal);
    private int generation = 0;

    public VolumePicker (ProxmoxApi api, string content) {
        Object (has_entry: true);
        this.api = api;
        this.content = content;
        Alive.track (this);
        var entry = (Gtk.Entry) get_child ();
        entry.placeholder_text = "Type to search";
        var completion = new Gtk.EntryCompletion ();
        completion.model = get_model ();
        completion.text_column = 0;
        completion.minimum_key_length = 1;
        completion.popup_completion = true;
        completion.inline_completion = false;
        completion.set_match_func ((comp, key, iter) => {
            string? text;
            comp.model.get (iter, 0, out text);
            return text != null && text.down ().contains (key.down ());
        });
        completion.match_selected.connect ((comp, model, iter) => {
            string? text;
            model.get (iter, 0, out text);
            entry.text = text ?? "";
            changed ();
            return true;
        });
        entry.completion = completion;
        entry.changed.connect (() => changed ());
    }

    /* The chosen volume's ID, or "" if what is typed names none. */
    public string volume {
        owned get {
            if (active_id != null) {
                return active_id;
            }
            var text = ((Gtk.Entry) get_child ()).text.strip ();
            return by_name.lookup (text) ?? "";
        }
    }

    public void load (string node, string storage, string? prefer = null) {
        var mine = ++generation;
        remove_all ();
        by_name.remove_all ();
        var entry = (Gtk.Entry) get_child ();
        if (node == "" || storage == "") {
            entry.text = "";
            return;
        }
        entry.text = "";
        entry.placeholder_text = "Loading...";
        JsonValue[] rows = {};
        Background.run ("volumes", () => { rows = api.storage_content (node, storage, content); }, (problem) => {
            if (!Alive.check (this) || mine != generation) {
                return;
            }
            entry.placeholder_text = problem != null ? problem : (rows.length == 0 ? "Nothing here" : "Type to search");
            remove_all ();
            string[] ids = {};
            foreach (var row in rows) {
                var volid = row.get_str ("volid");
                if (volid != "") {
                    ids += volid;
                }
            }
            Forms.sort (ids);
            foreach (var id in ids) {
                var name = GuestConfig.volume_name (id);
                append (id, name);
                by_name.insert (name, id);
            }
            if (prefer != null && prefer in ids) {
                active_id = prefer;
            } else if (ids.length > 0) {
                active = 0;
            }
        });
    }
}

/* Bridges and SDN vnets on a node, shown with their comments as the web
 * UI does: "vmbr1   HAZARD". */
public class BridgePicker : Gtk.ComboBox {
    private ProxmoxApi api;
    private Gtk.ListStore store;     // name, comment, active text
    private string wanted = "vmbr0";
    private int generation = 0;

    public BridgePicker (ProxmoxApi api) {
        this.api = api;
        Alive.track (this);
        store = new Gtk.ListStore (3, typeof (string), typeof (string), typeof (string));
        model = store;
        id_column = 0;
        var name = new Gtk.CellRendererText ();
        pack_start (name, false);
        add_attribute (name, "text", 0);
        var comment = new Gtk.CellRendererText ();
        comment.foreground = "#888888";
        comment.ellipsize = Pango.EllipsizeMode.END;
        comment.xpad = 12;
        pack_start (comment, true);
        add_attribute (comment, "text", 1);
        var state = new Gtk.CellRendererText ();
        state.foreground = "#888888";
        pack_end (state, false);
        add_attribute (state, "text", 2);
        changed.connect (() => {
            if (active_id != null) {
                wanted = active_id;
            }
        });
    }

    public string bridge {
        owned get { return active_id ?? wanted; }
        set {
            wanted = value;
            active_id = value;
            if (active_id == null && value != "") {
                // Not (yet) listed: keep it choosable rather than lose it.
                Gtk.TreeIter iter;
                store.append (out iter);
                store.set (iter, 0, value, 1, "", 2, "");
                active_id = value;
            }
        }
    }

    public void load (string node) {
        if (node == "") {
            return;
        }
        var mine = ++generation;
        JsonValue[] rows = {};
        Background.run ("bridges", () => { rows = api.bridge_rows (node); }, (problem) => {
            if (!Alive.check (this) || mine != generation || problem != null) {
                return;
            }
            var keep = wanted;
            store.clear ();
            string[] names = {};
            foreach (var row in rows) {
                var name = row.get_str ("iface");
                names += name;
                var active = row.get ("active") == null || row.get ("active").truthy ();
                Gtk.TreeIter iter;
                store.append (out iter);
                store.set (iter, 0, name, 1, row.get_str ("comments").strip (), 2, active ? "" : "inactive");
            }
            if (keep in names) {
                active_id = keep;
            } else if (names.length > 0) {
                active_id = names[0];
            }
        });
    }
}

/* A dialog that walks through pages like the web UI's wizards: tabs along
 * the top, Back and Next along the bottom, and Finish on the last page.
 * A page can only be left forward once it is valid; any page already
 * reached can be returned to by its tab. */
public abstract class Wizard : Gtk.Dialog {
    protected Gtk.Stack stack;
    protected Gtk.Label message;
    private Gtk.Box tab_box;
    private Gtk.ToggleButton[] tabs = {};
    private string[] names = {};
    private int reached = 0;
    private int current = 0;
    private bool switching = false;
    private Gtk.Button back_button;
    private Gtk.Button next_button;
    private string finish_label;

    protected void build (int width, int height, string finish_label = "Finish") {
        this.finish_label = finish_label;
        set_default_size (width, height);
        tab_box = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 0);
        tab_box.get_style_context ().add_class ("linked");
        tab_box.margin = 8;
        tab_box.halign = Gtk.Align.START;
        stack = new Gtk.Stack ();
        stack.transition_type = Gtk.StackTransitionType.NONE;
        stack.vexpand = true;

        message = new Gtk.Label (null);
        message.xalign = 0;
        message.wrap = true;
        message.hexpand = true;
        var cancel = new Gtk.Button.with_label ("Cancel");
        cancel.clicked.connect (() => response (Gtk.ResponseType.CANCEL));
        back_button = new Gtk.Button.with_label ("Back");
        back_button.clicked.connect (() => go (current - 1));
        next_button = new Gtk.Button.with_label ("Next");
        next_button.get_style_context ().add_class ("suggested-action");
        next_button.clicked.connect (() => {
            if (current == names.length - 1) {
                response (Gtk.ResponseType.OK);
            } else {
                go (current + 1);
            }
        });
        var bottom = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6);
        bottom.margin = 8;
        bottom.pack_start (message, true, true, 0);
        bottom.pack_end (next_button, false, false, 0);
        bottom.pack_end (back_button, false, false, 0);
        bottom.pack_end (cancel, false, false, 12);

        var content = get_content_area ();
        content.pack_start (tab_box, false, false, 0);
        content.pack_start (new Gtk.Separator (Gtk.Orientation.HORIZONTAL), false, false, 0);
        content.pack_start (stack, true, true, 0);
        content.pack_start (new Gtk.Separator (Gtk.Orientation.HORIZONTAL), false, false, 0);
        content.pack_start (bottom, false, false, 0);
    }

    protected void add_page (string name, string title, Gtk.Widget page) {
        var index = names.length;
        names += name;
        var tab = new Gtk.ToggleButton.with_label (title);
        tab.toggled.connect (() => {
            if (!switching) {
                go (index);
            }
        });
        tab_box.pack_start (tab, false, false, 0);
        tabs += tab;
        var scroll = new Gtk.ScrolledWindow (null, null);
        scroll.hscrollbar_policy = Gtk.PolicyType.NEVER;
        scroll.add (page);
        stack.add_named (scroll, name);
    }

    /* Why this page cannot be left forward yet, or null. */
    protected abstract string? page_problem (string page);

    /* Called as a page is shown: the confirmation page fills itself here. */
    protected virtual void entering (string page) {}

    public string current_page { owned get { return names[current]; } }

    private void go (int index) {
        if (index < 0 || index >= names.length) {
            sync_tabs ();
            return;
        }
        // Forward only through valid pages.
        for (int i = current; i < index; i++) {
            var problem = page_problem (names[i]);
            if (problem != null) {
                Forms.say (message, problem);
                go_to (i);
                return;
            }
        }
        go_to (index);
    }

    private void go_to (int index) {
        current = index;
        reached = int.max (reached, index);
        stack.visible_child_name = names[index];
        entering (names[index]);
        sync_tabs ();
        refresh ();
    }

    private void sync_tabs () {
        switching = true;
        for (int i = 0; i < tabs.length; i++) {
            tabs[i].active = i == current;
            tabs[i].sensitive = i <= reached + 1 || i <= current;
        }
        switching = false;
    }

    /* Re-check the page shown: call whenever a field on it changes. */
    protected void refresh () {
        if (names.length == 0 || next_button == null) {
            return;
        }
        var problem = page_problem (names[current]);
        Forms.say (message, problem ?? "");
        back_button.sensitive = current > 0;
        next_button.sensitive = problem == null;
        next_button.label = current == names.length - 1 ? finish_label : "Next";
        // A later tab is only open once everything before it is valid.
        var open = true;
        switching = true;
        for (int i = 0; i < tabs.length; i++) {
            tabs[i].sensitive = open || i <= reached;
            if (i >= current && page_problem (names[i]) != null) {
                open = false;
            }
        }
        switching = false;
    }

    protected void start () {
        show_all ();
        go_to (0);
    }
}

}
