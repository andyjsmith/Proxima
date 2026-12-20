/* Tables: rows of text in columns, some with a check mark or a bar, and
 * optionally rows within rows. */

namespace Proxima.Ui {

/* One row. `cells` is what its columns show; a screen that keeps more about
 * a row makes a class of its own. */
public class Row : Object {
    public string[] cells;
    public bool on = false;
    public double fraction = 0;
    /* What a column sorts by when its text is no guide: a size, a date. */
    public int64 number = 0;
    public string? tip = null;
    /* Rows within this one, in a tree. */
    public GLib.ListStore inner = new GLib.ListStore (typeof (Row));

    /* Say so after changing any of it. */
    public signal void changed ();

    public Row (string[] cells) {
        this.cells = cells;
    }

    public string cell (int index) {
        return index < cells.length ? cells[index] ?? "" : "";
    }

    internal bool same_as (Row other) {
        if (on != other.on || fraction != other.fraction || tip != other.tip || cells.length != other.cells.length) {
            return false;
        }
        for (int i = 0; i < cells.length; i++) {
            if (cell (i) != other.cell (i)) {
                return false;
            }
        }
        return true;
    }
}

private class Cell : Gtk.Box {
    public Row? row = null;
    public ulong watch = 0;
    public Gtk.Widget face;

    public Cell (Gtk.Widget face) {
        this.face = face;
        face.hexpand = true;
        append (face);
    }
}

public class Table : Object {
    public signal void selection_changed ();
    public signal void activated (Row row);
    /* A row was dragged to another place. */
    public signal void reordered ();

    private delegate Gtk.Widget Make ();
    private delegate void Fill (Gtk.Widget face, Row row);

    /* The widget, for a scrolled window to hold. */
    public Gtk.ColumnView view { get; private set; }
    public GLib.ListStore rows { get; private set; }
    private Gtk.SelectionModel selection;
    private Gtk.CustomFilter? filter = null;
    private Row[] last = {};
    /* Whether a click on a column's title sorts by it. Before any column is
     * added. */
    public bool sortable = false;
    private bool tree;
    private bool multiple;

    public delegate bool Keep (Row row);
    private Keep? keep = null;

    public Table (bool multiple = false, bool tree = false) {
        this.multiple = multiple;
        this.tree = tree;
        rows = new GLib.ListStore (typeof (Row));
        view = new Gtk.ColumnView (null);
        GLib.ListModel shown;
        if (tree) {
            shown = new Gtk.TreeListModel (rows, false, true, (each) => {
                var inner = ((Row) each).inner;
                return inner.n_items > 0 ? inner : null;
            });
        } else {
            filter = new Gtk.CustomFilter ((each) => keep == null || keep ((Row) each));
            shown = new Gtk.SortListModel (new Gtk.FilterListModel (rows, filter), view.sorter);
        }
        if (multiple) {
            selection = new Gtk.MultiSelection (shown);
        } else {
            var single = new Gtk.SingleSelection (shown);
            single.autoselect = false;
            single.can_unselect = true;
            selection = single;
        }
        view.model = selection;
        view.add_css_class ("data-table");
        view.show_row_separators = false;
        view.reorderable = false;
        selection.selection_changed.connect (() => check_selection ());
        // A row taken away leaves the selection too, and GTK says only that
        // the rows changed.
        selection.items_changed.connect (() => check_selection ());
        view.activate.connect ((position) => {
            var row = row_at (position);
            if (row != null) {
                activated (row);
            }
        });
    }

    private void check_selection () {
        var now = selected_rows ();
        var same = now.length == last.length;
        for (int i = 0; same && i < now.length; i++) {
            same = now[i] == last[i];
        }
        if (!same) {
            last = now;
            selection_changed ();
        }
    }

    /* The table in a frame that scrolls. */
    public Gtk.ScrolledWindow scrolled () {
        var scroll = new Gtk.ScrolledWindow ();
        scroll.has_frame = true;
        scroll.child = view;
        return scroll;
    }

    public void hide_titles () {
        view.get_first_child ().visible = false;
    }

    // -- columns ---------------------------------------------------------------

    private Gtk.ColumnViewColumn column (string title, bool expand, bool nested, owned Make make, owned Fill fill) {
        var factory = new Gtk.SignalListItemFactory ();
        factory.setup.connect ((each) => {
            var item = (Gtk.ListItem) each;
            var cell = new Cell (make ());
            if (nested) {
                var expander = new Gtk.TreeExpander ();
                expander.child = cell;
                item.child = expander;
            } else {
                item.child = cell;
            }
            if (reorders) {
                allow_drag (cell);
            }
        });
        factory.bind.connect ((each) => {
            var item = (Gtk.ListItem) each;
            var expander = item.child as Gtk.TreeExpander;
            var cell = (Cell) (expander != null ? expander.child : item.child);
            if (expander != null) {
                expander.list_row = (Gtk.TreeListRow) item.item;
            }
            var row = unwrap (item.item);
            cell.row = row;
            cell.tooltip_text = row.tip;
            fill (cell.face, row);
            cell.watch = row.changed.connect (() => {
                cell.tooltip_text = row.tip;
                fill (cell.face, row);
            });
        });
        factory.unbind.connect ((each) => {
            var item = (Gtk.ListItem) each;
            var expander = item.child as Gtk.TreeExpander;
            var cell = (Cell) (expander != null ? expander.child : item.child);
            if (cell.watch != 0) {
                cell.row.disconnect (cell.watch);
                cell.watch = 0;
            }
            cell.row = null;
            if (expander != null) {
                expander.list_row = null;
            }
        });
        var result = new Gtk.ColumnViewColumn (title, factory);
        result.resizable = title != "";
        result.expand = expand;
        view.append_column (result);
        return result;
    }

    /* A column showing one of the rows' cells. */
    public Gtk.ColumnViewColumn add_text (string title, int index, bool expand = false, bool by_number = false) {
        var nested = tree && view.columns.get_n_items () == 0;
        var result = column (title, expand, nested, () => {
            var label = new Gtk.Label (null);
            label.xalign = 0;
            label.ellipsize = expand ? Pango.EllipsizeMode.END : Pango.EllipsizeMode.NONE;
            return label;
        }, (face, row) => {
            ((Gtk.Label) face).label = row.cell (index);
        });
        if (sortable) {
            result.sorter = new Gtk.CustomSorter ((a, b) => {
                var first = (Row) a;
                var second = (Row) b;
                if (by_number) {
                    return first.number < second.number ? -1 : (first.number > second.number ? 1 : 0);
                }
                return strcmp (first.cell (index).casefold (), second.cell (index).casefold ());
            });
        }
        return result;
    }

    public delegate void Toggled (Row row);

    /* A column of check buttons. The row already has its new state when
     * `toggled` is called. */
    public Gtk.ColumnViewColumn add_check (string title, owned Toggled toggled) {
        var filling = false;
        return column (title, false, false, () => {
            var check = new Gtk.CheckButton ();
            check.halign = Gtk.Align.CENTER;
            check.toggled.connect (() => {
                var cell = check.get_parent () as Cell;
                if (!filling && cell != null && cell.row != null) {
                    cell.row.on = check.active;
                    toggled (cell.row);
                }
            });
            return check;
        }, (face, row) => {
            filling = true;
            ((Gtk.CheckButton) face).active = row.on;
            filling = false;
        });
    }

    /* A bar as long as the row's fraction, with one of its cells over it. */
    public Gtk.ColumnViewColumn add_bar (string title, int index) {
        return column (title, false, false, () => {
            var bar = new Gtk.ProgressBar ();
            bar.show_text = true;
            bar.valign = Gtk.Align.CENTER;
            bar.add_css_class ("table-bar");
            return bar;
        }, (face, row) => {
            ((Gtk.ProgressBar) face).fraction = row.fraction.clamp (0, 1);
            ((Gtk.ProgressBar) face).text = row.cell (index);
        });
    }

    // -- rows --------------------------------------------------------------------

    private static Row? unwrap (Object? item) {
        var nested = item as Gtk.TreeListRow;
        return (nested != null ? nested.item : item) as Row;
    }

    private Row? row_at (uint position) {
        return unwrap (selection.get_item (position));
    }

    public void append (Row row) {
        rows.append (row);
    }

    public void clear () {
        rows.remove_all ();
    }

    public int count { get { return (int) rows.n_items; } }

    public void sort_by (Gtk.ColumnViewColumn column, bool descending = false) {
        view.sort_by_column (column, descending ? Gtk.SortType.DESCENDING : Gtk.SortType.ASCENDING);
    }

    /* Show these rows instead. Those already there stay as they are, with
     * the selection and the place scrolled to. */
    public void replace (Row[] next) {
        int total = count, head = 0, tail = 0;
        while (head < total && head < next.length && next[head].same_as ((Row) rows.get_item (head))) {
            head++;
        }
        while (tail < total - head && tail < next.length - head
               && next[next.length - 1 - tail].same_as ((Row) rows.get_item (total - 1 - tail))) {
            tail++;
        }
        Object[] fresh = {};
        for (int i = head; i < next.length - tail; i++) {
            fresh += next[i];
        }
        if (fresh.length > 0 || total > head + tail) {
            rows.splice (head, total - head - tail, fresh);
        }
    }

    public Row[] all () {
        Row[] result = {};
        for (uint i = 0; i < rows.n_items; i++) {
            result += (Row) rows.get_item (i);
        }
        return result;
    }

    /* Show only the rows `keep` says to. */
    public void show_only (owned Keep keep) {
        this.keep = (owned) keep;
        refilter ();
    }

    public void refilter () {
        filter.changed (Gtk.FilterChange.DIFFERENT);
    }

    // -- selection ---------------------------------------------------------------

    public Row? selected () {
        var all = selected_rows ();
        return all.length > 0 ? all[0] : null;
    }

    public Row[] selected_rows () {
        Row[] result = {};
        var bits = selection.get_selection ();
        for (uint i = 0; i < bits.get_size (); i++) {
            var row = row_at (bits.get_nth (i));
            if (row != null) {
                result += row;
            }
        }
        return result;
    }

    public void select (Row? row) {
        if (row == null) {
            selection.unselect_all ();
            return;
        }
        for (uint i = 0; i < selection.get_n_items (); i++) {
            if (row_at (i) == row) {
                selection.select_item (i, true);
                return;
            }
        }
    }

    // -- order -------------------------------------------------------------------

    private bool reorders = false;

    /* Let rows be dragged into another order. Before any column is added. */
    public void allow_reordering () {
        reorders = true;
    }

    public void move (Row row, int to) {
        uint at;
        if (!rows.find (row, out at) || to < 0 || to >= rows.n_items || to == at) {
            return;
        }
        rows.remove (at);
        rows.insert (to, row);
        select (row);
        reordered ();
    }

    private void allow_drag (Cell cell) {
        var drag = new Gtk.DragSource ();
        drag.actions = Gdk.DragAction.MOVE;
        drag.prepare.connect ((x, y) => {
            if (cell.row == null) {
                return null;
            }
            var value = Value (typeof (Row));
            value.set_object (cell.row);
            return new Gdk.ContentProvider.for_value (value);
        });
        drag.drag_begin.connect ((moving) => drag_label (moving, cell.row.cell (0)));
        cell.add_controller (drag);
        var drop = new Gtk.DropTarget (typeof (Row), Gdk.DragAction.MOVE);
        drop.drop.connect ((value) => {
            var moved = value.get_object () as Row;
            uint to = 0;
            if (moved == null || cell.row == null || !rows.find (cell.row, out to)) {
                return false;
            }
            move (moved, (int) to);
            return true;
        });
        cell.add_controller (drop);
    }
}

}
