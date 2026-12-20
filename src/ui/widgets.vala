/* Small pieces GTK 4 does not provide itself: boxes packed from both ends,
 * dialogs that are waited for, and menus, toolbars and folder buttons built
 * from ordinary widgets.
 *
 * Menus are widgets in a popover rather than a menu model, because the code
 * that enables, relabels and explains an action treats a toolbar button and
 * its menu entry alike. */

namespace Proxima.Ui {

// -- boxes -----------------------------------------------------------------

private void place (Gtk.Box box, Gtk.Widget child, bool expand, bool fill, int padding) {
    var across = box.orientation == Gtk.Orientation.HORIZONTAL;
    // An expanding child asks its box for room, not the box's own parents:
    // how the box itself grows is for whoever packs it to say.
    if (across) {
        if (!box.hexpand_set) {
            box.hexpand = false;
        }
        if (expand) {
            child.hexpand = true;
            if (!fill) {
                child.halign = Gtk.Align.CENTER;
            }
        }
        child.margin_start += padding;
        child.margin_end += padding;
    } else {
        if (!box.vexpand_set) {
            // The one exception: a dialog's contents fill it.
            var dialog = box.get_root () as Gtk.Dialog;
            box.vexpand = dialog != null && dialog.get_content_area () == box;
        }
        if (expand) {
            child.vexpand = true;
            if (!fill) {
                child.valign = Gtk.Align.CENTER;
            }
        }
        child.margin_top += padding;
        child.margin_bottom += padding;
    }
}

/* Add a child after those already at the start of the box. */
public void pack (Gtk.Box box, Gtk.Widget child, bool expand = false, bool fill = true, int padding = 0) {
    place (box, child, expand, fill, padding);
    var gap = box.get_data<Gtk.Widget> ("proxima-gap");
    if (gap == null) {
        box.append (child);
    } else {
        box.insert_child_after (child, gap.get_prev_sibling ());
    }
}

/* Add a child before those already at the end of the box, with whatever room
 * is left over between the two ends. */
public void pack_end (Gtk.Box box, Gtk.Widget child, bool expand = false, bool fill = true, int padding = 0) {
    place (box, child, expand, fill, padding);
    var gap = box.get_data<Gtk.Widget> ("proxima-gap");
    if (gap == null) {
        gap = new Gtk.Box (box.orientation, 0);
        if (box.orientation == Gtk.Orientation.HORIZONTAL) {
            gap.hexpand = true;
        } else {
            gap.vexpand = true;
        }
        // Only there to push: no room of its own when a child expands.
        for (var each = box.get_first_child (); each != null; each = each.get_next_sibling ()) {
            if (box.orientation == Gtk.Orientation.HORIZONTAL ? each.hexpand : each.vexpand) {
                gap.hexpand = gap.vexpand = false;
            }
        }
        box.append (gap);
        box.set_data<Gtk.Widget> ("proxima-gap", gap);
    }
    box.insert_child_after (child, gap);
}

/* The same margin on every side. */
public void border (Gtk.Widget widget, int width) {
    widget.margin_start = width;
    widget.margin_end = width;
    widget.margin_top = width;
    widget.margin_bottom = width;
}

public Gtk.Widget[] children (Gtk.Widget parent) {
    Gtk.Widget[] result = {};
    for (var child = parent.get_first_child (); child != null; child = child.get_next_sibling ()) {
        result += child;
    }
    return result;
}

public Gtk.Widget[] pages (Gtk.Notebook notebook) {
    Gtk.Widget[] result = {};
    for (int i = 0; i < notebook.get_n_pages (); i++) {
        result += notebook.get_nth_page (i);
    }
    return result;
}

/* Take a widget out of whatever holds it. */
public void detach (Gtk.Widget widget) {
    var parent = widget.get_parent ();
    if (parent == null) {
        return;
    }
    if (parent is Gtk.Box) {
        ((Gtk.Box) parent).remove (widget);
    } else if (parent is Gtk.Overlay && ((Gtk.Overlay) parent).child == widget) {
        ((Gtk.Overlay) parent).child = null;
    } else if (parent is Gtk.Overlay) {
        ((Gtk.Overlay) parent).remove_overlay (widget);
    } else if (parent is Gtk.Grid) {
        ((Gtk.Grid) parent).remove (widget);
    } else if (parent is Gtk.Window) {
        ((Gtk.Window) parent).child = null;
    } else {
        widget.unparent ();
    }
}

public Gtk.Window? window_of (Gtk.Widget widget) {
    return widget.get_root () as Gtk.Window;
}

/* A picture and a label on one button. */
public Gtk.Image icon_and_label (Gtk.Button button, string icon, string label) {
    var image = new Gtk.Image.from_icon_name (icon);
    var box = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6);
    box.halign = Gtk.Align.CENTER;
    box.append (image);
    box.append (new Gtk.Label (label));
    button.child = box;
    return image;
}

public Gtk.CheckButton radio (Gtk.CheckButton group, string label) {
    var button = new Gtk.CheckButton.with_label (label);
    button.group = group;
    return button;
}

public void copy_text (Gtk.Widget widget, string text) {
    widget.get_clipboard ().set_text (text);
}

// -- the main loop -----------------------------------------------------------

private MainLoop? main_loop = null;

public void run_main () {
    main_loop = new MainLoop ();
    main_loop.run ();
}

public void quit () {
    if (main_loop != null) {
        main_loop.quit ();
    }
}

// -- windows and dialogs -----------------------------------------------------

public delegate void Callback ();

/* Whether a window has not been destroyed. A destroyed one can live on for
 * as long as a worker thread's answer refers to it. */
public bool window_open (Gtk.Window window) {
    var all = Gtk.Window.get_toplevels ();
    for (uint i = 0; i < all.get_n_items (); i++) {
        if (all.get_item (i) == window) {
            return true;
        }
    }
    return false;
}

/* Run something once, as a window is destroyed. */
public void on_closed (Gtk.Window window, owned Callback callback) {
    Callback? once = (owned) callback;
    ((Gtk.Widget) window).unrealize.connect (() => {
        if (once != null && !window_open (window)) {
            Callback now = (owned) once;
            once = null;
            now ();
        }
    });
}

/* Show a dialog and wait for its answer. */
public int run (Gtk.Dialog dialog) {
    var loop = new MainLoop ();
    int answer = Gtk.ResponseType.NONE;
    var answered = dialog.response.connect ((id) => {
        answer = id;
        loop.quit ();
    });
    var gone = ((Gtk.Widget) dialog).unrealize.connect (() => loop.quit ());
    dialog.modal = true;
    if (dialog is Gtk.MessageDialog) {
        // GTK gives these neither a title nor any room under the titlebar.
        dialog.title = "Proxima";
        dialog.get_content_area ().margin_top = 12;
    }
    dialog.present ();
    loop.run ();
    dialog.disconnect (answered);
    dialog.disconnect (gone);
    return answer;
}

/* The same for a window with no responses, such as About. */
public void run_window (Gtk.Window window) {
    var loop = new MainLoop ();
    var gone = ((Gtk.Widget) window).unrealize.connect (() => loop.quit ());
    window.modal = true;
    window.present ();
    // Otherwise the first label is focused, with its text selected.
    if (window.get_focus () is Gtk.Label) {
        ((Gtk.Label) window.get_focus ()).select_region (0, 0);
    }
    window.set_focus (null);
    loop.run ();
    window.disconnect (gone);
}

public int run_native (Gtk.NativeDialog dialog) {
    var loop = new MainLoop ();
    int answer = Gtk.ResponseType.NONE;
    var answered = dialog.response.connect ((id) => {
        answer = id;
        loop.quit ();
    });
    dialog.modal = true;
    dialog.show ();
    loop.run ();
    dialog.disconnect (answered);
    return answer;
}

public string? chosen_path (Gtk.FileChooser chooser) {
    var file = chooser.get_file ();
    return file != null ? file.get_path () : null;
}

/* A button naming a folder, which opens a chooser for another. */
public class FolderButton : Gtk.Button {
    public signal void chosen ();
    public string? path { get; private set; default = null; }
    private string heading;

    public FolderButton (string heading) {
        this.heading = heading;
        choose (null);
        clicked.connect (() => {
            var chooser = new Gtk.FileChooserNative (this.heading, window_of (this),
                                                     Gtk.FileChooserAction.SELECT_FOLDER, "Choose", "Cancel");
            if (path != null) {
                try {
                    chooser.set_current_folder (File.new_for_path (path));
                } catch (Error e) {
                    debug ("folder not preselected: %s", e.message);
                }
            }
            if (run_native (chooser) == Gtk.ResponseType.ACCEPT) {
                choose (chosen_path (chooser));
                chosen ();
            }
            chooser.destroy ();
        });
    }

    public void choose (string? folder) {
        path = folder != "" ? folder : null;
        label = path != null ? Path.get_basename (path) : "(None)";
        tooltip_text = path;
    }
}

// GTK 4 closes Gtk.ScrolledWindow and Gtk.ComboBoxText to subclasses. These
// two stand in where the app wants one of its own.

/* A scrolling page. */
public class ScrolledPage : Gtk.Box {
    protected Gtk.ScrolledWindow scroller = new Gtk.ScrolledWindow ();

    construct {
        scroller.set_policy (Gtk.PolicyType.AUTOMATIC, Gtk.PolicyType.AUTOMATIC);
        scroller.hexpand = true;
        scroller.vexpand = true;
        append (scroller);
    }

    public Gtk.Widget? child {
        get { return scroller.child; }
        set { scroller.child = value; }
    }
}

/* A list of labels, each with an ID. */
public class TextCombo : Gtk.ComboBox {
    private Gtk.ListStore rows = new Gtk.ListStore (2, typeof (string), typeof (string));

    construct {
        model = rows;
        id_column = 1;
        if (has_entry) {
            entry_text_column = 0;
        } else {
            var cell = new Gtk.CellRendererText ();
            pack_start (cell, true);
            add_attribute (cell, "text", 0);
        }
    }

    public void append (string? id, string text) {
        Gtk.TreeIter row;
        rows.append (out row);
        rows.set (row, 0, text, 1, id);
    }

    public void remove_all () {
        rows.clear ();
    }
}

// -- menus -------------------------------------------------------------------

private void close_menus (Gtk.Widget from) {
    for (Gtk.Widget? widget = from; widget != null; widget = widget.get_parent ()) {
        if (widget is Gtk.Popover) {
            ((Gtk.Popover) widget).popdown ();
        }
    }
}

public class MenuItem : Gtk.Button {
    /* Picked, by pointer or keyboard. Emitted once the menu has closed, so a
     * dialog opened from it does not have the menu hanging over it. */
    public signal void chosen ();

    private Gtk.Box row = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 8);
    private Gtk.Label text = new Gtk.Label (null);
    private Gtk.Label shortcut = new Gtk.Label (null);
    private Gtk.Image arrow = new Gtk.Image.from_icon_name ("pan-end-symbolic");
    protected Gtk.Image mark = new Gtk.Image ();
    private Gtk.Popover? flyout = null;
    private Menu? nested = null;

    static construct {
        set_css_name ("modelbutton");
    }

    public MenuItem.with_label (string label) {
        this.label = label;
    }

    construct {
        has_frame = false;
        mark.visible = false;
        mark.pixel_size = 16;
        text.xalign = 0;
        text.hexpand = true;
        shortcut.add_css_class ("dim-label");
        shortcut.margin_start = 18;
        shortcut.visible = false;
        arrow.visible = false;
        row.append (mark);
        row.append (text);
        row.append (shortcut);
        row.append (arrow);
        child = row;
        clicked.connect (() => {
            if (nested != null) {
                open_submenu ();
                return;
            }
            close_menus (this);
            Idle.add (() => { picked (); return Source.REMOVE; });
        });
        var motion = new Gtk.EventControllerMotion ();
        motion.enter.connect (() => {
            var menu = get_parent () as Menu;
            if (menu != null) {
                menu.close_submenus (this);
            }
            if (nested != null && sensitive) {
                open_submenu ();
            }
        });
        add_controller (motion);
        var keys = new Gtk.EventControllerKey ();
        keys.key_pressed.connect ((keyval) => {
            if (keyval == Gdk.Key.Right && nested != null) {
                open_submenu ();
                nested.child_focus (Gtk.DirectionType.TAB_FORWARD);
                return true;
            }
            var menu = get_parent () as Menu;
            if (keyval == Gdk.Key.Left && menu != null && menu.owner != null) {
                menu.owner.close_submenu ();
                menu.owner.grab_focus ();
                return true;
            }
            return false;
        });
        add_controller (keys);
    }

    protected virtual void picked () {
        chosen ();
    }

    public new string label {
        get { return text.label; }
        set { text.label = value; }
    }

    /* Leave room for the marks other entries in the menu have. */
    internal void align_with_marks () {
        mark.visible = true;
    }

    public void show_shortcut (uint key, Gdk.ModifierType modifiers) {
        shortcut.label = Gtk.accelerator_get_label (key, modifiers);
        shortcut.visible = true;
    }

    public Menu? submenu {
        get { return nested; }
        set {
            nested = value;
            arrow.visible = value != null;
            if (value != null) {
                value.owner = this;
            }
        }
    }

    private void open_submenu () {
        if (flyout == null) {
            flyout = new Gtk.Popover ();
            flyout.add_css_class ("menu");
            flyout.has_arrow = false;
            // The menu this hangs from has the grab; this is part of it.
            flyout.autohide = false;
            flyout.position = Gtk.PositionType.RIGHT;
            flyout.valign = Gtk.Align.START;
            flyout.child = nested;
            flyout.set_parent (this);
        }
        if (!flyout.visible) {
            nested.opening ();
            flyout.popup ();
        }
    }

    internal void close_submenu () {
        if (flyout != null && flyout.visible) {
            nested.close_submenus (null);
            flyout.popdown ();
        }
    }

    public override void dispose () {
        if (flyout != null) {
            flyout.unparent ();
            flyout = null;
        }
        base.dispose ();
    }
}

public class CheckMenuItem : MenuItem {
    public signal void toggled ();
    private bool is_active = false;

    public CheckMenuItem.with_label (string label) {
        this.label = label;
    }

    construct {
        mark.visible = true;
    }

    /* As with any toggle, setting it from code also emits toggled. */
    public bool active {
        get { return is_active; }
        set {
            if (value == is_active) {
                return;
            }
            is_active = value;
            draw_mark ();
            toggled ();
        }
    }

    protected virtual void draw_mark () {
        if (is_active) {
            mark.set_from_icon_name ("object-select-symbolic");
        } else {
            mark.clear ();
        }
    }

    protected override void picked () {
        active = !active;
    }
}

/* One of several: picking it clears the rest of its group. */
public class RadioMenuItem : CheckMenuItem {
    private GenericArray<RadioMenuItem> group;

    public RadioMenuItem (GenericArray<RadioMenuItem> group, string label) {
        this.label = label;
        this.group = group;
        group.add (this);
        toggled.connect (() => {
            if (active) {
                for (int i = 0; i < this.group.length; i++) {
                    if (this.group[i] != this) {
                        this.group[i].active = false;
                    }
                }
            }
        });
    }

    protected override void picked () {
        active = true;
    }
}

public class Menu : Gtk.Box {
    /* About to be shown: the moment to fill it in. */
    public signal void opening ();
    internal unowned MenuItem? owner = null;
    private bool marks = false;

    public Menu () {
        Object (orientation: Gtk.Orientation.VERTICAL, spacing: 0);
        unmap.connect (() => close_submenus (null));
    }

    public new void append (Gtk.Widget widget) {
        base.append (widget);
        if (widget is CheckMenuItem) {
            marks = true;
            foreach (var each in children (this)) {
                align (each);
            }
        } else if (marks) {
            align (widget);
        }
    }

    private static void align (Gtk.Widget widget) {
        if (widget is MenuItem) {
            ((MenuItem) widget).align_with_marks ();
        }
    }

    public void separate () {
        append (new Gtk.Separator (Gtk.Orientation.HORIZONTAL));
    }

    public void clear () {
        foreach (var child in children (this)) {
            remove (child);
        }
        marks = false;
    }

    internal void close_submenus (MenuItem? except) {
        foreach (var child in children (this)) {
            if (child != except && child is MenuItem) {
                ((MenuItem) child).close_submenu ();
            }
        }
    }

    private Gtk.Popover in_popover () {
        var popover = new Gtk.Popover ();
        popover.add_css_class ("menu");
        popover.has_arrow = false;
        popover.halign = Gtk.Align.START;
        popover.child = this;
        return popover;
    }

    /* Hang the menu from a button. */
    public void attach (Gtk.MenuButton button) {
        var popover = in_popover ();
        popover.position = Gtk.PositionType.BOTTOM;
        popover.map.connect (() => opening ());
        button.popover = popover;
    }

    /* Open at a point in a widget, as a context menu. */
    public void popup_at (Gtk.Widget widget, double x, double y) {
        var popover = in_popover ();
        popover.set_parent (widget);
        popover.position = Gtk.PositionType.BOTTOM;
        popover.pointing_to = { (int) x, (int) y, 1, 1 };
        popover.closed.connect (() => {
            Idle.add (() => { popover.unparent (); return Source.REMOVE; });
        });
        opening ();
        popover.popup ();
    }
}

/* Menus across the top: GTK's own menu bar, holding these menus. */
public class MenuBar : Gtk.Box {
    private GLib.Menu model = new GLib.Menu ();
    private Gtk.PopoverMenuBar bar;

    public MenuBar () {
        Object (orientation: Gtk.Orientation.HORIZONTAL);
        bar = new Gtk.PopoverMenuBar.from_model (model);
        base.append (bar);
    }

    public void add_menu (string label, Menu menu) {
        var id = "menu-%d".printf (model.get_n_items ());
        var item = new GLib.MenuItem (null, null);
        item.set_attribute ("custom", "s", id);
        var holder = new GLib.Menu ();
        holder.append_item (item);
        model.append_submenu (label, holder);
        if (!bar.add_child (menu, id)) {
            warning ("menu %s has no place in the menu bar", label);
        }
        menu.map.connect (() => menu.opening ());
    }
}

// -- toolbars ------------------------------------------------------------------

/* What a toolbar button shows: its icon, and its name if it matters. */
private class ToolFace : Gtk.Box {
    public Gtk.Image image = new Gtk.Image ();
    public Gtk.Label text = new Gtk.Label (null);

    public ToolFace () {
        Object (orientation: Gtk.Orientation.HORIZONTAL, spacing: 6);
        text.visible = false;
        append (image);
        append (text);
    }
}

public class ToolButton : Gtk.Button {
    private ToolFace face = new ToolFace ();

    public ToolButton (string label) {
        this.label = label;
    }

    construct {
        has_frame = false;
        focus_on_click = false;
        child = face;
    }

    public new string label {
        get { return face.text.label; }
        set { face.text.label = value; }
    }

    public new string icon_name {
        set { face.image.set_from_icon_name (value); }
    }

    public bool is_important {
        get { return face.text.visible; }
        set { face.text.visible = value; }
    }
}

public class ToggleToolButton : Gtk.ToggleButton {
    private ToolFace face = new ToolFace ();

    construct {
        has_frame = false;
        focus_on_click = false;
        child = face;
    }

    public new string label {
        get { return face.text.label; }
        set { face.text.label = value; }
    }

    public new string icon_name {
        set { face.image.set_from_icon_name (value); }
    }

    public bool is_important {
        get { return face.text.visible; }
        set { face.text.visible = value; }
    }
}

/* A button with a menu of alternatives beside it. */
public class MenuToolButton : Gtk.Box {
    public signal void clicked ();
    public ToolButton button;
    public Gtk.MenuButton arrow = new Gtk.MenuButton ();

    public MenuToolButton (string label, string icon, string tooltip, string arrow_tooltip, Menu menu) {
        Object (orientation: Gtk.Orientation.HORIZONTAL, spacing: 0);
        button = new ToolButton (label);
        button.icon_name = icon;
        button.tooltip_text = tooltip;
        button.clicked.connect (() => clicked ());
        arrow.has_frame = false;
        arrow.tooltip_text = arrow_tooltip;
        arrow.add_css_class ("narrow");
        menu.attach (arrow);
        append (button);
        append (arrow);
    }
}

public class ToolBar : Gtk.Box {
    public ToolBar () {
        Object (orientation: Gtk.Orientation.HORIZONTAL, spacing: 0);
        add_css_class ("proxima-toolbar");
    }

    public void separate () {
        append (new Gtk.Separator (Gtk.Orientation.VERTICAL));
    }

    /* Everything after this goes to the far end. */
    public void spring () {
        var space = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 0);
        space.hexpand = true;
        append (space);
    }
}

}
