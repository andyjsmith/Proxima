/* Where a guest's screen lands inside a widget, and the way back for the
 * pointer. Widget coordinates are GTK's logical pixels; `scale` is how many
 * device pixels one of those is, and may be fractional. */

namespace Proxima {

public class Viewport : Object {
    public double x { get; private set; }
    public double y { get; private set; }
    public double width { get; private set; }
    public double height { get; private set; }
    /* One guest pixel is exactly one device pixel: draw without filtering. */
    public bool exact { get; private set; }

    private int guest_width;
    private int guest_height;

    /* With `fit` the guest fills the widget as far as its shape allows;
     * without, each guest pixel is `zoom` percent of a device pixel. A guest
     * larger than the widget starts at its top left corner. */
    public void update (int guest_width, int guest_height, double widget_width, double widget_height,
                        double scale, bool fit, int zoom) {
        this.guest_width = guest_width;
        this.guest_height = guest_height;
        if (guest_width <= 0 || guest_height <= 0 || widget_width <= 0 || widget_height <= 0 || scale <= 0) {
            x = y = width = height = 0;
            exact = false;
            return;
        }
        var device_width = widget_width * scale;
        var device_height = widget_height * scale;
        var factor = fit ? double.min (device_width / guest_width, device_height / guest_height) : zoom / 100.0;
        // A guest asked to match the window is a pixel out when the window
        // is not a whole number of device pixels; that is still one to one.
        if (fit && Math.fabs (guest_width * factor - guest_width) < 1.5
            && Math.fabs (guest_height * factor - guest_height) < 1.5) {
            factor = 1;
        }
        exact = factor == 1;
        width = guest_width * factor / scale;
        height = guest_height * factor / scale;
        // Whole device pixels, or every line of text is drawn across two.
        x = double.max (0, Math.floor ((device_width - guest_width * factor) / 2)) / scale;
        y = double.max (0, Math.floor ((device_height - guest_height * factor) / 2)) / scale;
    }

    /* The guest pixel under a point, held to the screen's edges. False when
     * the point was off the guest's screen. */
    public bool to_guest (double at_x, double at_y, out int guest_x, out int guest_y) {
        guest_x = guest_y = 0;
        if (width <= 0 || height <= 0) {
            return false;
        }
        var px = (int) Math.floor ((at_x - x) * guest_width / width);
        var py = (int) Math.floor ((at_y - y) * guest_height / height);
        guest_x = px.clamp (0, guest_width - 1);
        guest_y = py.clamp (0, guest_height - 1);
        return px == guest_x && py == guest_y;
    }

    /* How many pixels a guest should have to fill a widget at this zoom. */
    public static void wanted_size (double widget_width, double widget_height, double scale, int zoom,
                                    out int guest_width, out int guest_height) {
        guest_width = (int) Math.round (widget_width * scale * 100 / zoom);
        guest_height = (int) Math.round (widget_height * scale * 100 / zoom);
    }
}

}
