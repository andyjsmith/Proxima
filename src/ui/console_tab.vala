/* Notebook tab labels. */

namespace Proxima {

public class ConsoleTabLabel : Gtk.Box {
    public const int MAX_CHARS = 28;

    public signal void close_requested ();

    private Gtk.Image icon;
    private Gtk.Label label;
    private string? icon_name = "video-display-symbolic";
    // Set by set_tab_icon(), after which the protocol no longer chooses.
    private bool fixed_icon = false;
    private bool current = false;
    private string title = "";

    public ConsoleTabLabel (string title, string protocol) {
        // Middle click closes the tab, as in every browser.
        var middle = new Gtk.GestureClick ();
        middle.button = Gdk.BUTTON_MIDDLE;
        middle.released.connect (() => close_requested ());
        add_controller (middle);

        var box = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 4);
        append (box);
        icon = new Gtk.Image.from_icon_name ("video-display-symbolic");
        Ui.pack (box, icon);

        // No ellipsizing: an ellipsizing label reports a minimum width of
        // nothing, and the notebook shrinks it to "...".
        label = new Gtk.Label (null);
        this.title = fit (title);
        render ();
        Ui.pack (box, label);
        set_protocol (protocol);

        var close = new Gtk.Button ();
        close.has_frame = false;
        close.focus_on_click = false;
        close.add_css_class ("tab-close");
        close.child = new Gtk.Image.from_icon_name ("window-close-symbolic");
        close.tooltip_text = "Close";
        close.clicked.connect (() => close_requested ());
        Ui.pack (box, close);
    }

    /* Trim only genuinely long names; the tooltip keeps the full one. */
    private static string fit (string text) {
        if (text.char_count () <= MAX_CHARS) {
            return text;
        }
        return text.substring (0, text.index_of_nth_char (MAX_CHARS - 3)) + "...";
    }

    public void set_title (string text) {
        title = fit (text);
        render ();
    }

    /* Mark this as the tab the window acts on. Only meaningful once split:
     * every pane then has a tab in front, and this says which one the
     * toolbar is aimed at. */
    public void set_current (bool value) {
        if (value == current) {
            return;
        }
        current = value;
        render ();
    }

    // Bold rather than a colour: it survives every theme.
    private void render () {
        var text = Markup.escape_text (title);
        label.set_markup (current ? "<b>%s</b>".printf (text) : text);
    }

    /* Wear a given picture instead of a protocol icon -- a node's tab shows
     * what the tree shows -- and stop following the protocol. */
    public void set_tab_icon (Icons.Look look, string tooltip = "") {
        fixed_icon = true;
        icon_name = null;
        Icons.show (icon, look);
        icon.tooltip_text = tooltip;
        label.tooltip_text = tooltip;
    }

    /* The same icon for SPICE and VNC; serial gets its own, since it is text
     * rather than a picture and the mouse does not work in it. */
    public void set_protocol (string? protocol) {
        if (fixed_icon) {
            return;
        }
        var name = "video-display-symbolic";
        string tooltip;
        if (protocol == "serial") {
            name = "utilities-terminal-symbolic";
            tooltip = "Serial console: text only, with selectable output";
        } else if (protocol == "vnc") {
            tooltip = "VNC: no guest resize, clipboard or audio";
        } else if (protocol == "slipstream") {
            tooltip = "Slipstream";
        } else if (protocol != null && protocol != "") {
            tooltip = "SPICE";
        } else {
            tooltip = "No console open";
        }
        if (name != icon_name) {
            icon.set_from_icon_name (name);
            icon_name = name;
        }
        icon.tooltip_text = tooltip;
        label.tooltip_text = tooltip;
    }
}

}
