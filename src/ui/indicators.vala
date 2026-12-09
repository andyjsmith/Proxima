/* Status bar indicators.
 *
 * Three states rather than two, because "the guest cannot do this" and "you
 * turned this off" are different answers:
 *
 *     available     full strength
 *     switched off  struck through -- a deliberate choice, reversible here
 *     unsupported   dimmed
 *
 * A toggleable indicator is a real flat Gtk.Button: it brings hover
 * feedback, keyboard access and a GdkWindow of its own, so a pointer cursor
 * set on it is not set on the whole application window. */

namespace Proxima {

public enum Support {
    UNSUPPORTED,  // not applicable here
    OFF,          // supported, but not working right now
    ON
}

public class StatusIndicator : Gtk.Box {
    public const double OPACITY_ON = 1.0;
    public const double OPACITY_OFF = 0.75;
    public const double OPACITY_UNSUPPORTED = 0.25;
    // Two pixels short of the menu size, which puts air between the icon
    // and the edge of the strip without making the strip taller.
    public const int ICON_PIXELS = 14;
    // Matches .status-toggle's horizontal padding, for the plain ones.
    public const int ALIGN_PAD = 2;

    public string label_text { get; construct; }
    public signal void toggled ();

    public Gtk.Image image;
    public Gtk.Button? button = null;
    public bool struck { get; private set; }

    public StatusIndicator (string icon_name, string label, bool toggleable = false) {
        Object (orientation: Gtk.Orientation.HORIZONTAL, label_text: label);
        image = new Gtk.Image.from_icon_name (icon_name, Gtk.IconSize.MENU);
        image.pixel_size = ICON_PIXELS;
        // After the default handler, so the strike lands on top of the icon.
        image.draw.connect_after (on_draw);

        if (!toggleable) {
            image.margin_start = ALIGN_PAD;
            image.margin_end = ALIGN_PAD;
            pack_start (image, false, false, 0);
        } else {
            button = new Gtk.Button ();
            button.relief = Gtk.ReliefStyle.NONE;
            button.focus_on_click = false;
            button.get_style_context ().add_class ("status-toggle");
            button.add (image);
            button.clicked.connect (() => toggled ());
            pack_start (button, false, false, 0);
        }
    }

    public void set_icon_name (string icon_name) {
        image.set_from_icon_name (icon_name, Gtk.IconSize.MENU);
        // set_from_icon_name carries a size of its own; re-assert ours.
        image.pixel_size = ICON_PIXELS;
    }

    public new void set_tooltip_text (string? text) {
        base.set_tooltip_text (text);
        if (button != null) {
            button.set_tooltip_text (text);
        }
    }

    /* enabled is the user's own switch, drawn as a strike. can_toggle says
     * whether a click would mean anything right now; -1 works it out. */
    public new void set_state (Support supported, string tooltip, bool enabled = true, int can_toggle = -1) {
        struck = !enabled;
        if (supported == Support.UNSUPPORTED) {
            opacity = OPACITY_UNSUPPORTED;
        } else if (!enabled) {
            opacity = OPACITY_OFF;
        } else if (supported == Support.ON) {
            opacity = OPACITY_ON;
        } else {
            opacity = 0.45;
        }
        set_tooltip_text (tooltip);
        if (button != null) {
            var toggle = can_toggle < 0 ? supported != Support.UNSUPPORTED : can_toggle > 0;
            button.sensitive = toggle;
        }
        queue_draw ();
    }

    public bool can_toggle {
        get { return button != null && button.sensitive; }
    }

    /* Strike the icon corner to corner when it is switched off. */
    private bool on_draw (Gtk.Widget widget, Cairo.Context context) {
        if (!struck) {
            return false;
        }
        Gtk.Allocation allocation;
        widget.get_allocation (out allocation);
        double width = allocation.width;
        double height = allocation.height;
        if (width <= 0 || height <= 0) {
            return false;
        }
        var colour = widget.get_style_context ().get_color (widget.get_state_flags ());
        const double INSET = 1.5;
        context.save ();
        context.set_line_cap (Cairo.LineCap.ROUND);
        // A dark backing line under the bright one, so the strike shows
        // over light and dark parts of an icon alike.
        context.set_source_rgba (0, 0, 0, 0.55);
        context.set_line_width (3.0);
        context.move_to (INSET, height - INSET);
        context.line_to (width - INSET, INSET);
        context.stroke ();
        context.set_source_rgba (colour.red, colour.green, colour.blue, 1.0);
        context.set_line_width (1.6);
        context.move_to (INSET, height - INSET);
        context.line_to (width - INSET, INSET);
        context.stroke ();
        context.restore ();
        return false;
    }
}

}
