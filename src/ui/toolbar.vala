/* The controls the main window and a popped-out console both carry --
 * Both offer the same power actions and snapshot
 * buttons, enabled by the same rules; only what a click does differs. */

namespace Proxima.Toolbar {

public delegate void NameHandler (string name);
public delegate void KeysHandler (uint32[] keysyms);

public struct SnapshotButton {
    public unowned string name;
    public unowned string label;
    public unowned string icon;
    public unowned string tooltip;
}

public const SnapshotButton[] SNAPSHOT_BUTTONS = {
    { "manage", "Manage", "document-open-recent-symbolic", "Manage snapshots" },
    { "take", "Snapshot", "appointment-new-symbolic", "Take a snapshot" },
    { "revert", "Revert", "object-rotate-left-symbolic", "Roll back to the most recent snapshot" },
};

public const string SEND_KEY_ICON = "input-keyboard-symbolic";
public const string SEND_KEY_TOOLTIP = "Send Ctrl+Alt+Del to the guest";

/* Tooltip for Revert, naming what it would roll back to. */
public string describe_revert (JsonValue? latest) {
    if (latest == null || !latest.is_object) {
        return "No snapshots to revert to";
    }
    var name = latest.get_str ("name", "?");
    var stamp = latest.get_int ("snaptime");
    var age = stamp > 0 ? human_age (stamp) : "";
    return age != "" ? "Revert to \"%s\" (%s)".printf (name, age) : "Revert to \"%s\"".printf (name);
}

public Ui.ToolButton tool_button (string label, string icon, string tooltip, bool important = false,
                                   bool sensitive = false) {
    var item = new Ui.ToolButton (label);
    item.icon_name = icon;
    item.tooltip_text = tooltip;
    item.is_important = important;
    item.sensitive = sensitive;
    return item;
}

/* A fresh Send Key menu every time: a menu belongs to one place. */
public Ui.Menu send_key_menu (owned KeysHandler on_send) {
    var menu = new Ui.Menu ();
    foreach (var entry in Keys.send_keys ()) {
        if (entry.is_separator) {
            menu.separate ();
            continue;
        }
        var item = new Ui.MenuItem.with_label (entry.label);
        var keysyms = entry.keysyms;
        item.chosen.connect (() => on_send (keysyms));
        menu.append (item);
    }
    return menu;
}

/* Ctrl+Alt+Del as the click, the rest behind the arrow. */
public Ui.MenuToolButton send_key_button (owned KeysHandler on_send) {
    // Both the menu and the click want the handler; a delegate can be
    // owned once, so the click goes through the menu's copy via a closure.
    KeysHandler handler = (owned) on_send;
    var item = new Ui.MenuToolButton ("Ctrl+Alt+Del", SEND_KEY_ICON, SEND_KEY_TOOLTIP, "Send another key combination",
                                      send_key_menu ((keys) => handler (keys)));
    item.sensitive = false;
    item.clicked.connect (() => handler (Keys.CTRL_ALT_DEL));
    return item;
}

/* The widgets standing for one action: a toolbar button and the menu entry
 * that does the same thing, for instance. */
public class Controls : Object {
    private HashTable<string, GenericArray<Gtk.Widget>> items =
        new HashTable<string, GenericArray<Gtk.Widget>> (str_hash, str_equal);

    public void add (string name, Gtk.Widget widget) {
        var list = items.lookup (name);
        if (list == null) {
            list = new GenericArray<Gtk.Widget> ();
            items.insert (name, list);
        }
        list.add (widget);
    }

    public string[] names () {
        return items.get_keys_as_array ();
    }

    public unowned GenericArray<Gtk.Widget>? widgets (string name) {
        return items.lookup (name);
    }
}

public void add_power_buttons (Ui.ToolBar bar, Controls controls, owned NameHandler on_click,
                               string[] important = {}) {
    NameHandler handler = (owned) on_click;
    foreach (var name in Actions.TOOLBAR_ACTIONS) {
        var action = Actions.by_name (name);
        var item = tool_button (action.label, action.icon, action.tooltip, name in important);
        var which = name;
        item.clicked.connect (() => handler (which));
        controls.add (name, item);
        bar.append (item);
    }
}

public void add_snapshot_buttons (Ui.ToolBar bar, Controls controls, owned NameHandler on_click,
                                  string[] important = {}) {
    NameHandler handler = (owned) on_click;
    foreach (var entry in SNAPSHOT_BUTTONS) {
        var item = tool_button (entry.label, entry.icon, entry.tooltip, entry.name in important);
        var which = entry.name;
        item.clicked.connect (() => handler (which));
        controls.add (entry.name, item);
        bar.append (item);
    }
}

/* A flat icon-only button, the size of the fullscreen bar's own controls.
 * Relabelling is inert: apply_power_state relabels Start/Resume, which here
 * would throw the icon away; the tooltip carries the difference. */
public class BarButton : Gtk.Button {
    public BarButton (string icon, string tooltip, bool sensitive = false) {
        has_frame = false;
        focus_on_click = false;
        child = new Gtk.Image.from_icon_name (icon);
        tooltip_text = tooltip;
        this.sensitive = sensitive;
    }
}

public void add_bar_power_buttons (Gtk.Box bar, Controls controls, owned NameHandler on_click) {
    NameHandler handler = (owned) on_click;
    foreach (var name in Actions.TOOLBAR_ACTIONS) {
        var action = Actions.by_name (name);
        var item = new BarButton (action.icon, action.tooltip);
        var which = name;
        item.clicked.connect (() => handler (which));
        controls.add (name, item);
        Ui.pack (bar, item);
    }
}

public void add_bar_snapshot_buttons (Gtk.Box bar, Controls controls, owned NameHandler on_click) {
    NameHandler handler = (owned) on_click;
    foreach (var entry in SNAPSHOT_BUTTONS) {
        var item = new BarButton (entry.icon, entry.tooltip);
        var which = entry.name;
        item.clicked.connect (() => handler (which));
        controls.add (entry.name, item);
        Ui.pack (bar, item);
    }
}

public void add_bar_send_key_button (Gtk.Box bar, owned KeysHandler on_send, out BarButton keys,
                                     out Gtk.MenuButton arrow) {
    KeysHandler handler = (owned) on_send;
    keys = new BarButton (SEND_KEY_ICON, SEND_KEY_TOOLTIP, true);
    keys.clicked.connect (() => handler (Keys.CTRL_ALT_DEL));
    Ui.pack (bar, keys);

    arrow = new Gtk.MenuButton ();
    arrow.has_frame = false;
    arrow.focus_on_click = false;
    arrow.child = new Gtk.Image.from_icon_name ("pan-down-symbolic");
    arrow.tooltip_text = "Send another key combination";
    send_key_menu ((k) => handler (k)).attach (arrow);
    Ui.pack (bar, arrow);
}

private void relabel (Gtk.Widget widget, string label) {
    if (widget is Ui.ToolButton) {
        ((Ui.ToolButton) widget).label = label;
    } else if (widget is Ui.MenuItem) {
        ((Ui.MenuItem) widget).label = label;
    }
    // BarButton and anything else: inert, see BarButton.
}

/* Enable each power control for the guest, if it applies to it. */
public void apply_power_state (Controls controls, Guest? guest) {
    foreach (var name in controls.names ()) {
        var action = Actions.resolve (name, guest);
        if (action == null) {
            continue;
        }
        var enabled = Actions.enabled_for (action, guest);
        controls.widgets (name).foreach ((widget) => {
            widget.sensitive = enabled;
            if (name == "start") {
                relabel (widget, action.label);
                widget.tooltip_text = action.tooltip;
            }
        });
    }
}

/* Snapshots work on stopped guests too; only templates are excluded.
 * Revert also needs a snapshot to exist, and names it. */
public void apply_snapshot_state (Controls controls, Guest? guest) {
    var can_snapshot = guest != null && !guest.template;
    var latest = guest != null ? guest.latest_snapshot : null;
    foreach (var name in new string[] { "take", "manage" }) {
        var list = controls.widgets (name);
        if (list != null) {
            list.foreach ((widget) => widget.sensitive = can_snapshot);
        }
    }
    var revert = controls.widgets ("revert");
    if (revert != null) {
        var tooltip = describe_revert (latest);
        revert.foreach ((widget) => {
            widget.sensitive = can_snapshot && latest != null;
            widget.tooltip_text = tooltip;
        });
    }
}

}
