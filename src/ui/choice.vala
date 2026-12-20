/* Choosing from a list: a drop-down of labelled rows, and an entry with a
 * list of suggestions beside it.
 *
 * Both keep one thing GTK's own drop-down does not: nothing is chosen until
 * something chooses it, and each row has an ID apart from its label. */

namespace Proxima.Ui {

/* One row: what it stands for, what it says, and what is said beside it. */
public class ChoiceRow : Object {
    public string? id { get; construct; }
    public string text { get; construct; }
    public string note { get; construct; }
    public string state { get; construct; }

    public ChoiceRow (string? id, string text, string note = "", string state = "") {
        Object (id: id, text: text, note: note, state: state);
    }
}

/* How a row is drawn, in the button and in the list alike. */
private class ChoiceFace : Gtk.Box {
    public Gtk.Label text = new Gtk.Label (null);
    private Gtk.Label note = new Gtk.Label (null);
    private Gtk.Label state = new Gtk.Label (null);
    private bool marked;
    public Gtk.Image mark = new Gtk.Image.from_icon_name ("object-select-symbolic");
    public ulong watch = 0;

    public ChoiceFace (bool marked) {
        Object (orientation: Gtk.Orientation.HORIZONTAL, spacing: 10);
        this.marked = marked;
        text.xalign = 0;
        text.ellipsize = Pango.EllipsizeMode.END;
        note.xalign = 0;
        note.hexpand = true;
        note.ellipsize = Pango.EllipsizeMode.END;
        note.add_css_class ("dim-label");
        state.add_css_class ("dim-label");
        append (text);
        append (note);
        append (state);
        if (marked) {
            append (mark);
        }
    }

    public void show_row (ChoiceRow row) {
        text.label = row.text;
        // The button may shorten a long one, but not down to nothing.
        text.width_chars = marked ? -1 : int.min (row.text.char_count (), 12);
        note.label = row.note;
        note.visible = row.note != "";
        text.hexpand = row.note == "";
        state.label = row.state;
        state.visible = row.state != "";
    }
}

/* A drop-down. Long lists get a search box of their own. */
public class Choice : Gtk.Box {
    /* A different row is chosen, or none is any more. */
    public signal void changed ();

    private const int SEARCH_FROM = 12;

    private GLib.ListStore rows = new GLib.ListStore (typeof (ChoiceRow));
    private Gtk.DropDown list;
    private int chosen = -1;
    private bool updating = false;
    private bool standing_in = false;

    construct {
        var expression = new Gtk.PropertyExpression (typeof (ChoiceRow), null, "text");
        list = new Gtk.DropDown (rows, expression);
        list.search_match_mode = Gtk.StringFilterMatchMode.SUBSTRING;
        list.factory = faces (false);
        list.list_factory = faces (true);
        list.hexpand = true;
        append_widget (list);
        list.notify["selected"].connect (() => {
            if (updating || standing_in) {
                return;
            }
            var now = list.selected == Gtk.INVALID_LIST_POSITION ? -1 : (int) list.selected;
            if (now != chosen) {
                chosen = now;
                changed ();
            }
        });
    }

    private void append_widget (Gtk.Widget widget) {
        base.append (widget);
    }

    private Gtk.ListItemFactory faces (bool marked) {
        var factory = new Gtk.SignalListItemFactory ();
        factory.setup.connect ((item) => ((Gtk.ListItem) item).child = new ChoiceFace (marked));
        factory.bind.connect ((each) => {
            var item = (Gtk.ListItem) each;
            var face = (ChoiceFace) item.child;
            face.show_row ((ChoiceRow) item.item);
            if (marked) {
                face.mark.opacity = list.selected_item == item.item ? 1 : 0;
                face.watch = list.notify["selected-item"].connect (() => {
                    face.mark.opacity = list.selected_item == item.item ? 1 : 0;
                });
            }
        });
        factory.unbind.connect ((each) => {
            var face = (ChoiceFace) ((Gtk.ListItem) each).child;
            if (face.watch != 0) {
                list.disconnect (face.watch);
                face.watch = 0;
            }
        });
        return factory;
    }

    /* Change the rows without GTK choosing one of its own accord. */
    private delegate void Edit ();

    private void edit (Edit change) {
        updating = true;
        if (standing_in) {
            rows.remove_all ();
            standing_in = false;
            list.sensitive = true;
        }
        change ();
        list.enable_search = rows.n_items >= SEARCH_FROM;
        list.selected = chosen < 0 ? Gtk.INVALID_LIST_POSITION : (uint) chosen;
        updating = false;
    }

    public new void append (string? id, string text, string note = "", string state = "") {
        edit (() => rows.append (new ChoiceRow (id, text, note, state)));
    }

    public void remove_all () {
        var had = chosen >= 0;
        chosen = -1;
        edit (() => rows.remove_all ());
        if (had) {
            changed ();
        }
    }

    /* With nothing to choose, say why: that it is loading, or is empty. */
    public void stand_in (string text) {
        remove_all ();
        edit (() => rows.append (new ChoiceRow (null, text)));
        standing_in = true;
        updating = true;
        list.selected = 0;
        updating = false;
        list.sensitive = false;
    }

    public int count { get { return standing_in ? 0 : (int) rows.n_items; } }

    public int active {
        get { return chosen; }
        set {
            var now = value >= 0 && value < count ? value : -1;
            if (now == chosen) {
                return;
            }
            chosen = now;
            edit (() => {});
            changed ();
        }
    }

    /* An ID no row has leaves what is chosen as it is. */
    public string? active_id {
        get { return chosen >= 0 ? ((ChoiceRow) rows.get_item (chosen)).id : null; }
        set {
            if (value == null) {
                active = -1;
                return;
            }
            for (int i = 0; i < count; i++) {
                if (((ChoiceRow) rows.get_item (i)).id == value) {
                    active = i;
                    return;
                }
            }
        }
    }

    public string? active_text {
        get { return chosen >= 0 ? ((ChoiceRow) rows.get_item (chosen)).text : null; }
    }
}

/* An entry, with a list to fill it from. The list narrows to what is typed. */
public class EntryChoice : Gtk.Box {
    /* What is in the entry is different, typed or picked. */
    public signal void changed ();

    public Gtk.Entry entry { get; private set; }
    private GLib.ListStore rows = new GLib.ListStore (typeof (ChoiceRow));
    private Gtk.MenuButton button = new Gtk.MenuButton ();
    private Gtk.Popover popover = new Gtk.Popover ();
    private Gtk.CustomFilter filter;
    private Gtk.SingleSelection found;
    private Gtk.ListView list;
    private string needle = "";

    construct {
        add_css_class ("linked");
        entry = new Gtk.Entry ();
        entry.hexpand = true;
        entry.changed.connect (() => changed ());
        append_widget (entry);

        filter = new Gtk.CustomFilter ((each) => needle in ((ChoiceRow) each).text.down ());
        found = new Gtk.SingleSelection (new Gtk.FilterListModel (rows, filter));
        found.autoselect = false;
        found.can_unselect = true;
        var factory = new Gtk.SignalListItemFactory ();
        factory.setup.connect ((item) => ((Gtk.ListItem) item).child = new ChoiceFace (false));
        factory.bind.connect ((each) => {
            var item = (Gtk.ListItem) each;
            ((ChoiceFace) item.child).show_row ((ChoiceRow) item.item);
        });
        list = new Gtk.ListView (found, factory);
        list.single_click_activate = true;
        list.activate.connect ((position) => {
            var row = (ChoiceRow) found.get_item (position);
            popover.popdown ();
            entry.text = row.text;
            entry.grab_focus ();
            entry.set_position (-1);
        });
        var scroll = new Gtk.ScrolledWindow ();
        scroll.hscrollbar_policy = Gtk.PolicyType.NEVER;
        scroll.propagate_natural_height = true;
        scroll.max_content_height = 320;
        scroll.child = list;

        popover.add_css_class ("menu");
        popover.has_arrow = false;
        popover.halign = Gtk.Align.END;
        popover.child = scroll;
        button.popover = popover;
        button.sensitive = false;
        button.tooltip_text = "Choose from a list";
        append_widget (button);
        button.notify["active"].connect (() => {
            if (button.active) {
                fill ();
            }
        });

        var keys = new Gtk.EventControllerKey ();
        keys.propagation_phase = Gtk.PropagationPhase.CAPTURE;
        keys.key_pressed.connect ((keyval) => {
            if (keyval == Gdk.Key.Down && rows.n_items > 0) {
                button.popup ();
                list.grab_focus ();
                return true;
            }
            return false;
        });
        entry.add_controller (keys);
    }

    private void append_widget (Gtk.Widget widget) {
        base.append (widget);
    }

    /* Everything, if what is in the entry is one of them or none of them. */
    private void fill () {
        list.set_size_request (get_width (), -1);
        needle = entry.text.strip ().down ();
        var current = row_of (entry.text);
        if (current >= 0) {
            needle = "";
        }
        filter.changed (Gtk.FilterChange.DIFFERENT);
        if (found.n_items == 0) {
            needle = "";
            filter.changed (Gtk.FilterChange.DIFFERENT);
        }
        found.selected = current >= 0 ? (uint) current : Gtk.INVALID_LIST_POSITION;
        if (current >= 0) {
            list.scroll_to (current, Gtk.ListScrollFlags.FOCUS, null);
        }
    }

    private int row_of (string text) {
        for (int i = 0; i < rows.n_items; i++) {
            if (((ChoiceRow) rows.get_item (i)).text == text) {
                return i;
            }
        }
        return -1;
    }

    public new void append (string? id, string text) {
        rows.append (new ChoiceRow (id, text));
        button.sensitive = true;
    }

    /* The suggestions; what is in the entry stays. */
    public void remove_all () {
        rows.remove_all ();
        button.sensitive = false;
    }

    public new void pick (int index) {
        if (index >= 0 && index < rows.n_items) {
            entry.text = ((ChoiceRow) rows.get_item (index)).text;
        }
    }

    /* The ID of the row the entry spells out, or null for anything else. */
    public string? active_id {
        get {
            var index = row_of (entry.text);
            return index >= 0 ? ((ChoiceRow) rows.get_item (index)).id : null;
        }
    }

    public string text {
        get { return entry.text; }
        set { entry.text = value; }
    }
}

}
