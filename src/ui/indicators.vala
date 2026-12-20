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
 * feedback and keyboard access. */

namespace Proxima {

public enum Support {
    UNSUPPORTED,  // not applicable here
    OFF,          // supported, but not working right now
    ON
}

/* An icon that can be struck through, corner to corner. */
public class StruckImage : Gtk.Widget {
    public Gtk.Image? image { get; private set; }
    private bool _struck;
    public bool struck {
        get { return _struck; }
        set { _struck = value; queue_draw (); }
    }

    public StruckImage (string icon_name) {
        layout_manager = new Gtk.BinLayout ();
        image = new Gtk.Image.from_icon_name (icon_name);
        image.set_parent (this);
    }

    public override void dispose () {
        if (image != null) {
            image.unparent ();
            image = null;
        }
        base.dispose ();
    }

    public override void snapshot (Gtk.Snapshot snapshot) {
        base.snapshot (snapshot);
        var width = get_width ();
        var height = get_height ();
        if (!struck || width <= 0 || height <= 0) {
            return;
        }
        var bounds = Graphene.Rect ();
        bounds.init (0, 0, width, height);
        var context = snapshot.append_cairo (bounds);
        var colour = get_color ();
        const double INSET = 1.5;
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
    }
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

    private StruckImage image;
    public Gtk.Button? button = null;
    public bool struck { get; private set; }

    public StatusIndicator (string icon_name, string label, bool toggleable = false) {
        Object (orientation: Gtk.Orientation.HORIZONTAL, label_text: label);
        image = new StruckImage (icon_name);
        image.image.pixel_size = ICON_PIXELS;

        if (!toggleable) {
            image.margin_start = ALIGN_PAD;
            image.margin_end = ALIGN_PAD;
            Ui.pack (this, image);
        } else {
            button = new Gtk.Button ();
            button.has_frame = false;
            button.focus_on_click = false;
            button.add_css_class ("status-toggle");
            button.child = image;
            button.clicked.connect (() => toggled ());
            Ui.pack (this, button);
        }
    }

    public void set_icon_name (string icon_name) {
        image.image.set_from_icon_name (icon_name);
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
        image.struck = struck;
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
    }

    public bool can_toggle {
        get { return button != null && button.sensitive; }
    }

}

}
