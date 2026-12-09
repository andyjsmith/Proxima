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
        if (tooltip != null) {
            key.tooltip_text = tooltip;
            widget.tooltip_text = tooltip;
        }
        row++;
        return widget;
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

/* Online nodes of one connection. */
public class NodePicker : Gtk.ComboBoxText {
    private ProxmoxApi api;

    public NodePicker (ProxmoxApi api, string initial) {
        this.api = api;
        append (initial, initial);
        active_id = initial;
        reload ();
    }

    public string node { owned get { return active_id ?? ""; } }

    public void reload () {
        Node[] nodes = {};
        Background.run ("nodes", () => { nodes = api.nodes (); }, (problem) => {
            if (problem != null || !(get_toplevel () is Gtk.Window)) {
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
            remove_all ();
            foreach (var name in names) {
                append (name, name);
            }
            active_id = current != null && current in names ? current : names[0];
        });
    }
}

/* Storages on a node that hold one kind of content, with their free space. */
public class StoragePicker : Gtk.ComboBoxText {
    private ProxmoxApi api;
    private string content;
    private bool allow_none;
    private string none_label;
    public signal void loaded ();

    public StoragePicker (ProxmoxApi api, string content, bool allow_none = false, string none_label = "None") {
        this.api = api;
        this.content = content;
        this.allow_none = allow_none;
        this.none_label = none_label;
        if (allow_none) {
            append ("", none_label);
            active_id = "";
        }
    }

    public string storage { owned get { return active_id ?? ""; } }

    public void load (string node, string? prefer = null) {
        JsonValue[] rows = {};
        Background.run ("storages", () => { rows = api.node_storages (node, content); }, (problem) => {
            if (!(get_toplevel () is Gtk.Window)) {
                return;
            }
            var current = prefer ?? active_id;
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
            loaded ();
        });
    }
}

/* The volumes of one content type on one storage: ISOs, templates. */
public class VolumePicker : Gtk.ComboBoxText {
    private ProxmoxApi api;
    private string content;

    public VolumePicker (ProxmoxApi api, string content) {
        this.api = api;
        this.content = content;
    }

    public string volume { owned get { return active_id ?? ""; } }

    public void load (string node, string storage, string? prefer = null) {
        remove_all ();
        if (storage == "") {
            return;
        }
        JsonValue[] rows = {};
        Background.run ("volumes", () => { rows = api.storage_content (node, storage, content); }, (problem) => {
            if (!(get_toplevel () is Gtk.Window)) {
                return;
            }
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
                append (id, GuestConfig.volume_name (id));
            }
            if (prefer != null && prefer in ids) {
                active_id = prefer;
            } else if (ids.length > 0) {
                active = 0;
            }
        });
    }
}

/* Bridges and SDN vnets on a node, as an editable combo. */
public class BridgePicker : Gtk.ComboBoxText {
    private ProxmoxApi api;

    public BridgePicker (ProxmoxApi api) {
        Object (has_entry: true);
        this.api = api;
        bridge = "vmbr0";
    }

    public string bridge {
        owned get { return ((Gtk.Entry) get_child ()).text.strip (); }
        set { ((Gtk.Entry) get_child ()).text = value; }
    }

    public void load (string node) {
        string[] names = {};
        Background.run ("bridges", () => { names = api.node_bridges (node); }, (problem) => {
            if (!(get_toplevel () is Gtk.Window) || problem != null) {
                return;
            }
            var current = bridge;
            remove_all ();
            foreach (var name in names) {
                append (name, name);
            }
            if (current == "" || (!(current in names) && names.length > 0 && current == "vmbr0")) {
                bridge = names.length > 0 ? names[0] : current;
            } else {
                bridge = current;
            }
        });
    }
}

}
