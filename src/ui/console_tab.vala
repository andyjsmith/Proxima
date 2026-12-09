/* Notebook tab labels.
 *
 * An EventBox rather than a Box: a Box has no GdkWindow, so a middle click
 * on the tab would never reach a handler. */

namespace Proxima {

public class ConsoleTabLabel : Gtk.EventBox {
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
        visible_window = false;
        add_events (Gdk.EventMask.BUTTON_PRESS_MASK);
        button_press_event.connect ((event) => {
            // Middle click closes the tab, as in every browser.
            if (event.button == 2) {
                close_requested ();
                return true;
            }
            return false;
        });

        var box = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 4);
        add (box);
        icon = new Gtk.Image.from_icon_name ("video-display-symbolic", Gtk.IconSize.MENU);
        box.pack_start (icon, false, false, 0);

        // No ellipsizing: an ellipsizing label reports a minimum width of
        // nothing, and the notebook shrinks it to "...".
        label = new Gtk.Label (null);
        this.title = fit (title);
        render ();
        box.pack_start (label, false, false, 0);
        set_protocol (protocol);

        var close = new Gtk.Button ();
        close.relief = Gtk.ReliefStyle.NONE;
        close.focus_on_click = false;
        close.get_style_context ().add_class ("tab-close");
        close.add (new Gtk.Image.from_icon_name ("window-close-symbolic", Gtk.IconSize.MENU));
        close.tooltip_text = "Close";
        close.clicked.connect (() => close_requested ());
        box.pack_start (close, false, false, 0);
        show_all ();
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
    public void set_tab_icon (Gdk.Pixbuf? pixbuf, string tooltip = "") {
        fixed_icon = true;
        icon_name = null;
        if (pixbuf != null) {
            icon.set_from_pixbuf (pixbuf);
        }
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
        } else if (protocol != null && protocol != "") {
            tooltip = "SPICE";
        } else {
            tooltip = "No console open";
        }
        if (name != icon_name) {
            icon.set_from_icon_name (name, Gtk.IconSize.MENU);
            icon_name = name;
        }
        icon.tooltip_text = tooltip;
        label.tooltip_text = tooltip;
    }
}

}
