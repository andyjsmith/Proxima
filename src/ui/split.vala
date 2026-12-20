/* Up to four console panes in one window.
 *
 * The layout is built once and never rebuilt: all four notebooks and the
 * paneds around them exist from the start, and splitting only shows and
 * hides them.
 *
 *     halves (horizontal)
 *     +- left  (vertical): pane 0 over pane 2
 *     +- right (vertical): pane 1 over pane 3
 *
 * Dragging tabs between panes is GtkNotebook's own, through a shared group
 * name. An empty notebook draws no tab strip, so splitting moves the
 * console in front into the new pane, and an emptied pane hides itself.
 *
 * Clicking a pane puts it in charge; the tab the window acts on is bold.
 * Not focus: a SPICE console takes focus when the pointer merely crosses it. */

namespace Proxima {

namespace SplitMode {
    public const string NONE = "none";
    public const string SIDE_BY_SIDE = "side-by-side";  // pane 0 | pane 1
    public const string STACKED = "stacked";            // pane 0 over pane 2
    public const string OTHER = "other";

    /* What the button does next: none, side by side, stacked, and round. */
    public string next (string mode) {
        switch (mode) {
        case NONE: return SIDE_BY_SIDE;
        case SIDE_BY_SIDE: return STACKED;
        default: return NONE;
        }
    }
}

public class SplitView : Gtk.Box {
    public const int MAX_PANES = 4;
    // Shared only by these notebooks: tabs drag between panes and nowhere else.
    public const string GROUP_NAME = "proxima-consoles";

    /* Forwarded from whichever notebook emitted it. */
    public signal void page_switched (Gtk.Notebook notebook, Gtk.Widget page, uint index);
    public signal void panes_changed ();
    public signal void pane_activated ();

    public Gtk.Notebook[] notebooks = new Gtk.Notebook[MAX_PANES];
    public Gtk.Notebook active;
    private Gtk.Paned left;
    private Gtk.Paned right;
    private Gtk.Paned halves;
    private bool suppress;
    private Gtk.GestureClick click_gesture;

    public SplitView () {
        Object (orientation: Gtk.Orientation.VERTICAL, spacing: 0);
        for (int i = 0; i < MAX_PANES; i++) {
            var notebook = new Gtk.Notebook ();
            notebook.scrollable = true;
            notebook.group_name = GROUP_NAME;
            notebook.switch_page.connect ((page, index) => on_switch_page (notebook, page, index));
            notebook.page_added.connect (() => on_pages_changed ());
            notebook.page_removed.connect (() => on_pages_changed ());
            notebook.visible = false;
            notebooks[i] = notebook;
        }

        // Hidden to begin with: nothing is in them yet.
        left = new Gtk.Paned (Gtk.Orientation.VERTICAL);
        left.start_child = notebooks[0];
        left.resize_start_child = true;
        left.shrink_start_child = false;
        left.end_child = notebooks[2];
        left.resize_end_child = true;
        left.shrink_end_child = false;
        left.visible = false;
        right = new Gtk.Paned (Gtk.Orientation.VERTICAL);
        right.start_child = notebooks[1];
        right.resize_start_child = true;
        right.shrink_start_child = false;
        right.end_child = notebooks[3];
        right.resize_end_child = true;
        right.shrink_end_child = false;
        right.visible = false;
        halves = new Gtk.Paned (Gtk.Orientation.HORIZONTAL);
        halves.start_child = left;
        halves.resize_start_child = true;
        halves.shrink_start_child = false;
        halves.end_child = right;
        halves.resize_end_child = true;
        halves.shrink_end_child = false;
        Ui.pack (this, halves, true);

        // Pane 0 is where consoles land, so it shows at rest.
        left.visible = true;
        notebooks[0].visible = true;
        active = notebooks[0];

        // One capture-phase gesture for the whole view: a gesture per
        // notebook misses presses on windowless labels and blank space.
        click_gesture = new Gtk.GestureClick ();
        click_gesture.button = 0;
        click_gesture.propagation_phase = Gtk.PropagationPhase.CAPTURE;
        click_gesture.pressed.connect ((presses, x, y) => {
            var notebook = pane_at (x, y);
            if (notebook != null) {
                set_active (notebook);
            }
        });
        add_controller (click_gesture);
    }

    // -- structure -------------------------------------------------------

    public Gtk.Notebook primary { get { return notebooks[0]; } }

    public Gtk.Notebook[] visible_notebooks () {
        Gtk.Notebook[] result = {};
        foreach (var notebook in notebooks) {
            if (notebook.visible) {
                result += notebook;
            }
        }
        return result;
    }

    public int pane_count () {
        return visible_notebooks ().length;
    }

    private Gtk.Notebook? first_hidden () {
        foreach (var notebook in notebooks) {
            if (!notebook.visible) {
                return notebook;
            }
        }
        return null;
    }

    private Gtk.Notebook first_visible () {
        foreach (var notebook in notebooks) {
            if (notebook.visible) {
                return notebook;
            }
        }
        return primary;
    }

    private Gtk.Paned paned_of (int index) {
        return index % 2 == 0 ? left : right;
    }

    /* Show or hide the containers around whatever has pages. Pane 0 stays
     * only when the whole window is empty: consoles need somewhere to land,
     * but an empty pane 0 beside a full one is a hole. */
    private void sync_visibility () {
        var changed = false;
        var empty = total_pages () == 0;
        for (int i = 0; i < MAX_PANES; i++) {
            var wanted = notebooks[i].get_n_pages () > 0 || (i == 0 && empty);
            if (notebooks[i].visible != wanted) {
                notebooks[i].visible = wanted;
                changed = true;
            }
        }
        var left_wanted = notebooks[0].visible || notebooks[2].visible;
        var right_wanted = notebooks[1].visible || notebooks[3].visible;
        if (left.visible != left_wanted) {
            left.visible = left_wanted;
            changed = true;
        }
        if (right.visible != right_wanted) {
            right.visible = right_wanted;
            changed = true;
        }
        if (changed) {
            place_dividers ();
            if (!active.visible) {
                active = first_visible ();
            }
            panes_changed ();
        }
        // Outside the check: splitting shows the new pane itself first.
        mark_active ();
    }

    // -- which pane the window acts on -----------------------------------

    public bool set_active (Gtk.Notebook? notebook) {
        if (notebook == null || notebook == active) {
            return false;
        }
        active = notebook;
        mark_active ();
        pane_activated ();
        return true;
    }

    /* Which visible pane covers a point, in this view's coordinates. */
    public Gtk.Notebook? pane_at (double x, double y) {
        foreach (var notebook in visible_notebooks ()) {
            Graphene.Rect area;
            if (notebook.compute_bounds (this, out area) && area.contains_point ({ (float) x, (float) y })) {
                return notebook;
            }
        }
        return null;
    }

    /* Bold the tab the window acts on -- only once split, where every pane
     * has a tab in front. */
    public void mark_active () {
        var split = pane_count () > 1;
        foreach (var notebook in notebooks) {
            var current = notebook.get_nth_page (notebook.page);
            foreach (var page in Ui.pages (notebook)) {
                var label = notebook.get_tab_label (page) as ConsoleTabLabel;
                if (label != null) {
                    label.set_current (split && notebook == active && page == current);
                }
            }
        }
    }

    /* Give a pane that has just appeared half of what it splits. */
    private void place_dividers () {
        var width = int.max (halves.get_width (), 400);
        var height = int.max (left.get_height (), 300);
        if (right.visible) {
            halves.position = width / 2;
        }
        if (notebooks[0].visible && notebooks[2].visible) {
            left.position = height / 2;
        }
        if (notebooks[1].visible && notebooks[3].visible) {
            right.position = height / 2;
        }
    }

    public string split_mode () {
        int[] visible = {};
        for (int i = 0; i < MAX_PANES; i++) {
            if (notebooks[i].visible) {
                visible += i;
            }
        }
        if (visible.length < 2) {
            return SplitMode.NONE;
        }
        if (visible.length == 2 && visible[0] == 0 && visible[1] == 1) {
            return SplitMode.SIDE_BY_SIDE;
        }
        if (visible.length == 2 && visible[0] == 0 && visible[1] == 2) {
            return SplitMode.STACKED;
        }
        return SplitMode.OTHER;
    }

    public string next_split_mode () {
        return SplitMode.next (split_mode ());
    }

    /* Arrange the panes as `mode` says, always from one pane outwards, so
     * the arrangement is exactly what its name says. */
    public bool set_split_mode (string mode) {
        if (mode == SplitMode.NONE) {
            if (pane_count () <= 1) {
                return false;
            }
            gather ();
            return true;
        }
        int target;
        if (mode == SplitMode.SIDE_BY_SIDE) {
            target = 1;
        } else if (mode == SplitMode.STACKED) {
            target = 2;
        } else {
            return false;
        }
        var page = current_page ();
        gather ();
        // Moving the only console out of pane 0 would just empty it.
        if (page == null || primary.get_n_pages () < 2) {
            return false;
        }
        return split (page, notebooks[target]) != null;
    }

    private void move_page (Gtk.Notebook source, Gtk.Notebook target, Gtk.Widget page) {
        var label = source.get_tab_label (page);
        suppress = true;
        // The label is kept alive across the removal: it carries the tab's
        // title and close handler, which are still correct.
        if (label != null) {
            label.ref ();
        }
        page.ref ();
        source.remove_page (source.page_num (page));
        target.append_page (page, label ?? new Gtk.Label ("console"));
        target.set_tab_reorderable (page, true);
        target.set_tab_detachable (page, true);
        page.unref ();
        if (label != null) {
            label.unref ();
        }
        suppress = false;
    }

    /* Move a page into a pane of its own. Returns the new notebook. */
    public Gtk.Notebook? split (Gtk.Widget page, Gtk.Notebook? target = null) {
        var source = notebook_of (page);
        if (source == null) {
            return null;
        }
        var destination = target ?? first_hidden ();
        if (destination == null || destination == source) {
            return null;
        }
        move_page (source, destination, page);
        // Active before the sync, which redraws the marks.
        active = destination;
        present (destination, page);
        destination.page = destination.page_num (page);
        sync_visibility ();
        return destination;
    }

    /* Bring every console back into pane 0, closing the others. */
    public void gather () {
        for (int i = 1; i < MAX_PANES; i++) {
            foreach (var page in Ui.pages (notebooks[i])) {
                move_page (notebooks[i], primary, page);
                present (primary, page);
            }
        }
        active = primary;
        sync_visibility ();
    }

    /* Make a page and its pane visible. */
    private void present (Gtk.Notebook notebook, Gtk.Widget page) {
        notebook.visible = true;
        for (int i = 0; i < MAX_PANES; i++) {
            if (notebooks[i] == notebook) {
                paned_of (i).visible = true;
            }
        }
    }

    // -- pages -----------------------------------------------------------

    public Gtk.Notebook? notebook_of (Gtk.Widget page) {
        foreach (var notebook in notebooks) {
            if (notebook.page_num (page) >= 0) {
                return notebook;
            }
        }
        return null;
    }

    /* Every page, pane by pane, then in tab order. */
    public Gtk.Widget[] all_pages () {
        Gtk.Widget[] pages = {};
        foreach (var notebook in notebooks) {
            foreach (var page in Ui.pages (notebook)) {
                pages += page;
            }
        }
        return pages;
    }

    public int total_pages () {
        int total = 0;
        foreach (var notebook in notebooks) {
            total += notebook.get_n_pages ();
        }
        return total;
    }

    /* Add a page to a pane -- the active one unless told otherwise. */
    public int add_page (Gtk.Widget page, Gtk.Widget label, Gtk.Notebook? notebook = null) {
        var target = notebook ?? active ?? primary;
        var index = target.append_page (page, label);
        target.set_tab_reorderable (page, true);
        target.set_tab_detachable (page, true);
        present (target, page);
        target.page = index;
        sync_visibility ();
        return index;
    }

    public int insert (Gtk.Widget page, Gtk.Widget label, Gtk.Notebook notebook, int position) {
        var index = notebook.insert_page (page, label, position);
        notebook.set_tab_reorderable (page, true);
        notebook.set_tab_detachable (page, true);
        present (notebook, page);
        sync_visibility ();
        return index;
    }

    public bool remove_page (Gtk.Widget page) {
        var notebook = notebook_of (page);
        if (notebook == null) {
            return false;
        }
        notebook.remove_page (notebook.page_num (page));
        sync_visibility ();
        return true;
    }

    /* Remove a page but keep the widget alive, for a pop-out. The caller
     * must hold its own reference. */
    public bool detach (Gtk.Widget page) {
        var notebook = notebook_of (page);
        if (notebook == null) {
            return false;
        }
        notebook.remove_page (notebook.page_num (page));
        sync_visibility ();
        return true;
    }

    public bool focus_page (Gtk.Widget page) {
        var notebook = notebook_of (page);
        if (notebook == null) {
            return false;
        }
        notebook.page = notebook.page_num (page);
        active = notebook;
        return true;
    }

    /* The page in front, in the pane last used. */
    public Gtk.Widget? current_page () {
        var notebook = active ?? primary;
        if (!notebook.visible) {
            // Pane 0 can be the hidden one, while a console shows elsewhere.
            notebook = first_visible ();
        }
        var index = notebook.page;
        if (index < 0) {
            return null;
        }
        return notebook.get_nth_page (index);
    }

    public void set_show_tabs (bool shown) {
        foreach (var notebook in notebooks) {
            notebook.show_tabs = shown;
        }
    }

    // -- signals ---------------------------------------------------------

    private void on_switch_page (Gtk.Notebook notebook, Gtk.Widget page, uint index) {
        if (suppress) {
            return;
        }
        active = notebook;
        // Before the signal, so whoever handles it reads fresh marks. The
        // notebook's current page is not updated yet, so mark by hand.
        mark_active ();
        var label = notebook.get_tab_label (page) as ConsoleTabLabel;
        if (label != null) {
            label.set_current (pane_count () > 1);
            foreach (var other in Ui.pages (notebook)) {
                var other_label = notebook.get_tab_label (other) as ConsoleTabLabel;
                if (other != page && other_label != null) {
                    other_label.set_current (false);
                }
            }
        }
        page_switched (notebook, page, index);
    }

    private void on_pages_changed () {
        if (suppress) {
            return;
        }
        // A tab dragged out empties the pane it left.
        sync_visibility ();
    }
}

}
