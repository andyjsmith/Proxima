/* Line charts drawn with cairo, for the figures a node reports over time --
 * GTK 3 has no chart widget, but a drawing area and
 * cairo are all a line over a time axis needs.
 *
 * Nothing here knows what it is drawing: a Series is a name, a colour and
 * (timestamp, value) points, and the axis labels come from a formatter. The
 * series colours are fixed, so a line keeps its identity in the legend on
 * either background; text and grid follow the theme's foreground. */

namespace Proxima.Graphs {

public struct Colour {
    public double red;
    public double green;
    public double blue;
}

public const Colour[] SERIES_COLOURS = {
    { 0.21, 0.52, 0.89 },  // blue
    { 0.18, 0.76, 0.49 },  // green
    { 0.96, 0.47, 0.00 },  // orange
    { 0.57, 0.25, 0.67 },  // purple
};

public const int PAD_LEFT = 58;
public const int PAD_RIGHT = 10;
public const int PAD_TOP = 22;
public const int PAD_BOTTOM = 20;
public const int MIN_HEIGHT = 128;

/* One sample; a gap is a sample with no value, drawn as a gap rather than
 * a straight line through a period nobody measured. */
public struct Point {
    public double at;
    public double value;
    public bool present;
}

public class Series {
    public string name;
    public Point[] points;
    public Colour colour;

    public Series (string name, Point[] points, Colour? colour = null) {
        this.name = name;
        this.points = points;
        this.colour = colour ?? SERIES_COLOURS[0];
    }

    public bool has_values () {
        foreach (var point in points) {
            if (point.present) {
                return true;
            }
        }
        return false;
    }

    public double peak () {
        double best = 0;
        foreach (var point in points) {
            if (point.present && point.value > best) {
                best = point.value;
            }
        }
        return best;
    }
}

public delegate string Formatter (double value);

public string percent_label (double value) {
    return "%.0f%%".printf (value * 100);
}

/* A pressure-stall average, which Proxmox already gives as a percentage. */
public string pressure_label (double value) {
    return value.abs () < 10 ? "%.1f%%".printf (value) : "%.0f%%".printf (value);
}

/* A byte count, short enough to sit in an axis gutter. */
public string bytes_label (double value) {
    string[] units = { "B", "K", "M", "G", "T" };
    foreach (var unit in units) {
        if (value.abs () < 1024 || unit == "T") {
            return unit == "B" ? "%.0f%s".printf (value, unit) : "%.1f%s".printf (value, unit);
        }
        value /= 1024;
    }
    return "%.1fT".printf (value);
}

public string rate_label (double value) {
    return bytes_label (value) + "/s";
}

public string plain_label (double value) {
    return value.abs () < 10 ? "%.2f".printf (value) : "%.0f".printf (value);
}

/* A peak rounded up to something worth writing on an axis: 1, 2, 2.5 or 5
 * times a power of ten. Bytes climb in their own base, so the label a
 * 1024-dividing formatter writes lands on whole units. */
public double nice_maximum (double value, bool binary = false) {
    if (value <= 0) {
        return 1.0;
    }
    var base_value = binary ? 1024.0 : 10.0;
    var exponent = Math.floor (Math.log (value) / Math.log (base_value));
    var unit = Math.pow (base_value, exponent);
    double[] steps = binary ? new double[] { 1, 2, 4, 8, 16, 32, 64, 128, 256, 512, 1024 }
                            : new double[] { 1, 2, 2.5, 5, 10 };
    foreach (var step in steps) {
        if (value <= step * unit) {
            return step * unit;
        }
    }
    return base_value * unit;
}

private string local_time (string pattern, double at) {
    var stamp = new DateTime.from_unix_local ((int64) at);
    return stamp != null ? stamp.format (pattern) : "";
}

/* One plot: a title, a legend, a time axis and any number of lines. */
public class TimeSeriesGraph : Gtk.DrawingArea {
    public string title;
    public bool binary;
    // A fixed ceiling, for a scale known in advance: a percentage graph
    // that rescales to its own peak makes 3% look like 90%.
    public double maximum;
    public bool fill;
    public Series[] series = {};
    private Formatter formatter;
    private double hover = -1;

    public TimeSeriesGraph (string title, owned Formatter? formatter = null, int height = MIN_HEIGHT,
                            double maximum = -1, bool fill = true, bool binary = false) {
        this.title = title;
        if (formatter != null) {
            this.formatter = (owned) formatter;
        } else {
            this.formatter = plain_label;
        }
        this.binary = binary;
        this.maximum = maximum;
        this.fill = fill;
        set_size_request (-1, int.max (MIN_HEIGHT, height));
        hexpand = true;
        add_events (Gdk.EventMask.POINTER_MOTION_MASK | Gdk.EventMask.ENTER_NOTIFY_MASK
                    | Gdk.EventMask.LEAVE_NOTIFY_MASK);
        motion_notify_event.connect ((event) => {
            hover = event.x;
            queue_draw ();
            return false;
        });
        leave_notify_event.connect (() => {
            hover = -1;
            queue_draw ();
            return false;
        });
    }

    public void set_series (Series[] next) {
        series = next;
        queue_draw ();
    }

    public bool has_data () {
        foreach (var line in series) {
            if (line.has_values ()) {
                return true;
            }
        }
        return false;
    }

    private bool span (out double first, out double last) {
        first = double.MAX;
        last = -double.MAX;
        var any = false;
        foreach (var line in series) {
            foreach (var point in line.points) {
                if (!point.present) {
                    continue;
                }
                any = true;
                first = double.min (first, point.at);
                last = double.max (last, point.at);
            }
        }
        if (!any) {
            return false;
        }
        if (last <= first) {
            last = first + 1;
        }
        return true;
    }

    private double ceiling () {
        if (maximum > 0) {
            return maximum;
        }
        double peak = 0;
        foreach (var line in series) {
            peak = double.max (peak, line.peak ());
        }
        return nice_maximum (peak, binary);
    }

    /* The widget's own PangoContext, not one from the cairo target: a target
     * context has no resolution, and on macOS that made every label a third
     * too large. */
    private Pango.Layout label_layout (string description) {
        var layout = new Pango.Layout (get_pango_context ());
        layout.set_font_description (Pango.FontDescription.from_string (description));
        return layout;
    }

    private void text_colour (Cairo.Context context, Gdk.RGBA colour, double alpha) {
        context.set_source_rgba (colour.red, colour.green, colour.blue, alpha);
    }

    public override bool draw (Cairo.Context context) {
        var width = get_allocated_width ();
        var height = get_allocated_height ();
        var colour = get_style_context ().get_color (Gtk.StateFlags.NORMAL);
        var alpha = colour.alpha;
        var layout = label_layout ("Sans 8");

        double plot_x = PAD_LEFT;
        double plot_y = PAD_TOP;
        double plot_w = int.max (1, width - PAD_LEFT - PAD_RIGHT);
        double plot_h = int.max (1, height - PAD_TOP - PAD_BOTTOM);

        if (title != "") {
            var title_layout = label_layout ("Sans Bold 8");
            title_layout.set_text (title, -1);
            text_colour (context, colour, alpha * 0.85);
            context.move_to (PAD_LEFT, 2);
            Pango.cairo_show_layout (context, title_layout);
        }
        draw_legend (context, layout, colour, alpha, plot_x + plot_w);

        double first, last;
        if (!span (out first, out last)) {
            text_colour (context, colour, alpha * 0.5);
            layout.set_text ("No data yet", -1);
            int text_w, text_h;
            layout.get_pixel_size (out text_w, out text_h);
            context.move_to (plot_x + (plot_w - text_w) / 2, plot_y + (plot_h - text_h) / 2);
            Pango.cairo_show_layout (context, layout);
            return false;
        }

        var top = ceiling ();
        draw_grid (context, layout, colour, alpha, plot_x, plot_y, plot_w, plot_h, top);
        draw_time_axis (context, layout, colour, alpha, plot_x, plot_y, plot_w, plot_h, first, last);
        foreach (var line in series) {
            draw_series (context, line, plot_x, plot_y, plot_w, plot_h, first, last, top);
        }
        draw_hover (context, layout, colour, alpha, plot_x, plot_y, plot_w, plot_h, first, last);
        return false;
    }

    /* Series names along the top, right aligned, swatch first. */
    private void draw_legend (Cairo.Context context, Pango.Layout layout, Gdk.RGBA colour, double alpha,
                              double right) {
        Series[] named = {};
        foreach (var line in series) {
            if (line.name != "") {
                named += line;
            }
        }
        if (named.length < 2 && !(named.length > 0 && title != "")) {
            return;
        }
        var x = right;
        for (int i = named.length - 1; i >= 0; i--) {
            layout.set_text (named[i].name, -1);
            int label_w, label_h;
            layout.get_pixel_size (out label_w, out label_h);
            x -= label_w;
            text_colour (context, colour, alpha * 0.75);
            context.move_to (x, 3);
            Pango.cairo_show_layout (context, layout);
            x -= 6;
            context.set_source_rgb (named[i].colour.red, named[i].colour.green, named[i].colour.blue);
            context.rectangle (x - 8, 8, 8, 3);
            context.fill ();
            x -= 14;
        }
    }

    private void draw_grid (Cairo.Context context, Pango.Layout layout, Gdk.RGBA colour, double alpha,
                            double x, double y, double w, double h, double top) {
        context.set_line_width (1);
        for (int step = 0; step < 5; step++) {
            var line_y = y + h - (h * step / 4);
            text_colour (context, colour, alpha * 0.12);
            context.move_to (x, Math.floor (line_y) + 0.5);
            context.line_to (x + w, Math.floor (line_y) + 0.5);
            context.stroke ();
            // Every other label, so a short graph does not stack them.
            if (step % 2 == 0 || h > 90) {
                layout.set_text (formatter (top * step / 4), -1);
                int label_w, label_h;
                layout.get_pixel_size (out label_w, out label_h);
                text_colour (context, colour, alpha * 0.6);
                context.move_to (x - 6 - label_w, line_y - label_h / 2.0);
                Pango.cairo_show_layout (context, layout);
            }
        }
    }

    private void draw_time_axis (Cairo.Context context, Pango.Layout layout, Gdk.RGBA colour, double alpha,
                                 double x, double y, double w, double h, double first, double last) {
        // Dates once the clock alone is ambiguous.
        var pattern = (last - first) <= 2 * 86400 ? "%H:%M" : "%d %b";
        for (int step = 0; step < 3; step++) {
            var at = first + (last - first) * step / 2;
            layout.set_text (local_time (pattern, at), -1);
            int label_w, label_h;
            layout.get_pixel_size (out label_w, out label_h);
            var position = x + w * step / 2;
            double offset = step == 0 ? 0 : (step == 2 ? -label_w : -label_w / 2.0);
            text_colour (context, colour, alpha * 0.6);
            context.move_to (position + offset, y + h + 4);
            Pango.cairo_show_layout (context, layout);
        }
    }

    private void draw_series (Cairo.Context context, Series line, double x, double y, double w, double h,
                              double first, double last, double top) {
        // Runs of screen coordinates, split at every gap.
        var runs = new GenericArray<GenericArray<Point?>> ();
        GenericArray<Point?>? current = null;
        foreach (var point in line.points) {
            if (!point.present) {
                current = null;
                continue;
            }
            if (current == null) {
                current = new GenericArray<Point?> ();
                runs.add (current);
            }
            Point screen = {
                x + w * (point.at - first) / (last - first),
                y + h - h * (point.value / top).clamp (0.0, 1.0),
                true
            };
            current.add (screen);
        }
        if (runs.length == 0) {
            return;
        }
        var c = line.colour;
        if (fill && series.length == 1) {
            runs.foreach ((run) => {
                if (run.length < 2) {
                    return;
                }
                context.move_to (run[0].at, y + h);
                run.foreach ((p) => context.line_to (p.at, p.value));
                context.line_to (run[run.length - 1].at, y + h);
                context.close_path ();
                context.set_source_rgba (c.red, c.green, c.blue, 0.18);
                context.fill ();
            });
        }
        context.set_source_rgb (c.red, c.green, c.blue);
        context.set_line_width (1.4);
        runs.foreach ((run) => {
            if (run.length == 1) {
                // A single sample is a dot rather than nothing at all.
                context.arc (run[0].at, run[0].value, 1.4, 0, 2 * Math.PI);
                context.fill ();
                return;
            }
            context.move_to (run[0].at, run[0].value);
            for (int i = 1; i < run.length; i++) {
                context.line_to (run[i].at, run[i].value);
            }
            context.stroke ();
        });
    }

    /* A rule under the pointer and what every series read there. */
    private void draw_hover (Cairo.Context context, Pango.Layout layout, Gdk.RGBA colour, double alpha,
                             double x, double y, double w, double h, double first, double last) {
        if (hover < 0 || hover < x || hover > x + w) {
            return;
        }
        var at = first + (last - first) * (hover - x) / w;
        string[] lines = {};
        double stamp = -1;
        foreach (var line in series) {
            var found = false;
            Point best = {};
            foreach (var point in line.points) {
                if (!point.present) {
                    continue;
                }
                if (!found || (point.at - at).abs () < (best.at - at).abs ()) {
                    best = point;
                    found = true;
                }
            }
            if (!found) {
                continue;
            }
            if (stamp < 0) {
                stamp = best.at;
                lines += local_time ("%d %b %H:%M", stamp);
            }
            lines += (line.name != "" ? line.name + ": " : "") + formatter (best.value);
        }
        if (stamp < 0) {
            return;
        }
        var px = x + w * (stamp - first) / (last - first);
        text_colour (context, colour, alpha * 0.35);
        context.set_line_width (1);
        context.move_to (Math.floor (px) + 0.5, y);
        context.line_to (Math.floor (px) + 0.5, y + h);
        context.stroke ();

        layout.set_text (string.joinv ("\n", lines), -1);
        int box_w, box_h;
        layout.get_pixel_size (out box_w, out box_h);
        // Flipped left near the right-hand edge, where the newest samples
        // are and so where the pointer usually is.
        var box_x = px + 8;
        if (box_x + box_w + 8 > x + w) {
            box_x = px - box_w - 14;
        }
        var box_y = double.min (y + 4, y + h - box_h - 8);
        context.set_source_rgba (colour.red, colour.green, colour.blue, 0.08 + alpha * 0.06);
        context.rectangle (box_x - 4, box_y - 2, box_w + 8, box_h + 4);
        context.fill ();
        text_colour (context, colour, alpha * 0.9);
        context.move_to (box_x, box_y);
        Pango.cairo_show_layout (context, layout);
    }
}

}
