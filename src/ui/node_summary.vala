/* The summary side of a node's tab.
 *
 * Three bands: the meters (is it in trouble now), the graphs (has it been),
 * and the facts that do not move. /nodes/<node>/status feeds the meters and
 * is re-read on the window's poll; /nodes/<node>/rrddata feeds the graphs
 * and is re-read at most once a minute, since the server records no faster.
 * Neither call is allowed in flight twice at once. */

namespace Proxima {

/* One labelled bar, with the reading beside the name rather than inside the
 * bar, where it is unreadable exactly when the bar is half full. */
public class Meter : Gtk.Box {
    private Gtk.Label value;
    private Gtk.ProgressBar bar;

    public Meter (string label) {
        Object (orientation: Gtk.Orientation.VERTICAL, spacing: 2);
        var header = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 8);
        var name = new Gtk.Label (label);
        name.xalign = 0;
        name.get_style_context ().add_class ("summary-key");
        header.pack_start (name, false, false, 0);

        value = new Gtk.Label ("-");
        value.xalign = 1;
        value.get_style_context ().add_class ("summary-value");
        value.selectable = true;
        header.pack_end (value, false, false, 0);
        pack_start (header, false, false, 0);

        bar = new Gtk.ProgressBar ();
        bar.get_style_context ().add_class ("meter");
        bar.show_text = false;
        bar.hexpand = true;
        pack_start (bar, false, false, 0);
    }

    public void set_reading (double fraction, string text) {
        bar.fraction = fraction.clamp (0.0, 1.0);
        value.label = text != "" ? text : "-";
    }

    public void clear () {
        bar.fraction = 0;
        value.label = "-";
    }
}

public class NodeSummary : Gtk.ScrolledWindow {
    public const int HEADING_ICON = 24;
    public const int RRD_INTERVAL = 60;

    private const string[] TIMEFRAME_IDS = { "hour", "day", "week", "month", "year" };
    private const string[] TIMEFRAME_LABELS = { "Hour", "Day", "Week", "Month", "Year" };
    private const string[] METER_KEYS = { "cpu", "wait", "load", "memory", "swap", "disk" };
    private const string[] METER_LABELS = { "CPU usage", "IO delay", "Load average", "RAM usage",
                                            "SWAP usage", "HD space (root)" };
    private const string[] FIELD_KEYS = { "status", "uptime", "guests", "processors", "kernel", "manager" };
    private const string[] FIELD_LABELS = { "Status", "Uptime", "Guests", "Processors", "Kernel version",
                                            "PVE manager" };

    public signal void open_shell ();

    public Node? node { get; private set; }
    public NodeStatus? status { get; private set; }
    private ProxmoxApi? api;
    private string? shown_key;
    private uint generation;
    private bool status_busy;
    private bool rrd_busy;
    private int64 rrd_at;
    private string timeframe = "hour";

    private Gtk.Image status_icon;
    private Gtk.Label title;
    private Gtk.Label subtitle;
    private Gtk.Button shell_button;
    private HashTable<string, Meter> meters = new HashTable<string, Meter> (str_hash, str_equal);
    private HashTable<string, Gtk.Label> values = new HashTable<string, Gtk.Label> (str_hash, str_equal);
    private Gtk.Grid meter_grid;
    private int meter_columns = 2;
    private Gtk.ComboBoxText timeframe_combo;
    private Graphs.TimeSeriesGraph cpu_graph;
    private Graphs.TimeSeriesGraph memory_graph;
    private Graphs.TimeSeriesGraph network_graph;
    private Graphs.TimeSeriesGraph pressure_graph;
    private Gtk.Frame pressure_frame;

    public NodeSummary () {
        Object (hadjustment: null, vadjustment: null);
        set_policy (Gtk.PolicyType.AUTOMATIC, Gtk.PolicyType.AUTOMATIC);
        var outer = new Gtk.Box (Gtk.Orientation.VERTICAL, 12);
        outer.border_width = 14;
        outer.pack_start (build_heading (), false, false, 0);
        outer.pack_start (build_meters (), false, false, 0);
        outer.pack_start (build_details (), false, false, 0);
        outer.pack_start (build_graphs (), true, true, 0);
        add (outer);
    }

    // -- construction ----------------------------------------------------

    private Gtk.Widget build_heading () {
        var box = new Gtk.Box (Gtk.Orientation.VERTICAL, 8);
        var heading = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 8);
        status_icon = new Gtk.Image ();
        heading.pack_start (status_icon, false, false, 0);
        title = new Gtk.Label (null);
        title.xalign = 0;
        title.set_markup ("<b>No node selected</b>");
        heading.pack_start (title, false, false, 0);
        box.pack_start (heading, false, false, 0);

        subtitle = new Gtk.Label ("Select a node in the sidebar.");
        subtitle.xalign = 0;
        subtitle.get_style_context ().add_class ("dim");
        box.pack_start (subtitle, false, false, 0);

        var actions = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 8);
        actions.halign = Gtk.Align.START;
        shell_button = new Gtk.Button.with_label ("Open Shell");
        shell_button.always_show_image = true;
        shell_button.get_style_context ().add_class ("labelled-icon");
        shell_button.image = new Gtk.Image.from_icon_name ("utilities-terminal-symbolic", Gtk.IconSize.BUTTON);
        shell_button.tooltip_text = "Open a terminal on the node itself, as the web interface's Shell does";
        shell_button.sensitive = false;
        shell_button.clicked.connect (() => open_shell ());
        actions.pack_start (shell_button, false, false, 0);
        box.pack_start (actions, false, false, 0);
        return box;
    }

    /* Two columns of bars, collapsing to one when the tab is narrow: a bar
     * squeezed under 200px stops reading as a proportion. */
    private Gtk.Widget build_meters () {
        meter_grid = new Gtk.Grid ();
        meter_grid.row_spacing = 8;
        meter_grid.column_spacing = 24;
        meter_grid.column_homogeneous = true;
        for (int i = 0; i < METER_KEYS.length; i++) {
            var meter = new Meter (METER_LABELS[i]);
            meters.insert (METER_KEYS[i], meter);
            meter_grid.attach (meter, i % 2, i / 2, 1, 1);
        }
        meter_grid.size_allocate.connect ((allocation) => {
            var wanted = allocation.width >= 560 ? 2 : 1;
            if (wanted == meter_columns) {
                return;
            }
            meter_columns = wanted;
            // Re-laying out inside size-allocate asks for another allocation.
            Idle.add (() => { relayout_meters (); return false; });
        });
        return meter_grid;
    }

    private void relayout_meters () {
        for (int i = 0; i < METER_KEYS.length; i++) {
            var meter = meters.lookup (METER_KEYS[i]);
            meter_grid.remove (meter);
            meter_grid.attach (meter, i % meter_columns, i / meter_columns, 1, 1);
        }
        meter_grid.show_all ();
    }

    private Gtk.Widget build_details () {
        var grid = new Gtk.Grid ();
        grid.row_spacing = 3;
        grid.column_spacing = 20;
        for (int row = 0; row < FIELD_KEYS.length; row++) {
            var name = new Gtk.Label (FIELD_LABELS[row]);
            name.xalign = 0;
            name.get_style_context ().add_class ("summary-key");
            var value = new Gtk.Label ("-");
            value.xalign = 0;
            value.get_style_context ().add_class ("summary-value");
            value.selectable = true;
            value.wrap = true;
            grid.attach (name, 0, row, 1, 1);
            grid.attach (value, 1, row, 1, 1);
            values.insert (FIELD_KEYS[row], value);
        }
        return grid;
    }

    private Gtk.Widget build_graphs () {
        var box = new Gtk.Box (Gtk.Orientation.VERTICAL, 6);
        var header = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 8);
        var label = new Gtk.Label ("History");
        label.xalign = 0;
        label.get_style_context ().add_class ("summary-key");
        header.pack_start (label, false, false, 0);

        timeframe_combo = new Gtk.ComboBoxText ();
        for (int i = 0; i < TIMEFRAME_IDS.length; i++) {
            timeframe_combo.append (TIMEFRAME_IDS[i], TIMEFRAME_LABELS[i]);
        }
        timeframe_combo.active_id = timeframe;
        timeframe_combo.changed.connect (on_timeframe_changed);
        header.pack_end (timeframe_combo, false, false, 0);
        box.pack_start (header, false, false, 0);

        // CPU and IO delay share a plot: reading one without the other is how
        // a storage problem gets diagnosed as a busy CPU.
        cpu_graph = new Graphs.TimeSeriesGraph ("CPU usage", Graphs.percent_label, Graphs.MIN_HEIGHT, 1.0, false);
        memory_graph = new Graphs.TimeSeriesGraph ("Memory usage", Graphs.bytes_label, Graphs.MIN_HEIGHT, -1,
                                                   true, true);
        network_graph = new Graphs.TimeSeriesGraph ("Network traffic", Graphs.rate_label, Graphs.MIN_HEIGHT, -1,
                                                    false, true);
        // Pressure stall information, which nodes record from Proxmox VE 9.0:
        // the share of time something waited for CPU, IO or memory. Busy is
        // not the same as starved, and this graph tells them apart. Hidden
        // for nodes that do not record it.
        pressure_graph = new Graphs.TimeSeriesGraph ("Pressure stall", Graphs.pressure_label, Graphs.MIN_HEIGHT,
                                                     -1, false);
        foreach (var graph in new Graphs.TimeSeriesGraph[] { cpu_graph, pressure_graph, memory_graph,
                                                             network_graph }) {
            var frame = new Gtk.Frame (null);
            frame.get_style_context ().add_class ("summary-preview");
            frame.add (graph);
            box.pack_start (frame, false, false, 0);
            if (graph == pressure_graph) {
                frame.no_show_all = true;
                graph.show ();
                pressure_frame = frame;
            }
        }
        return box;
    }

    // -- population ------------------------------------------------------

    private void clear_meters () {
        meters.foreach ((key, meter) => meter.clear ());
    }

    public void clear () {
        node = null;
        status = null;
        shown_key = null;
        generation++;
        title.set_markup ("<b>No node selected</b>");
        status_icon.clear ();
        subtitle.label = "Select a node in the sidebar.";
        shell_button.sensitive = false;
        clear_meters ();
        values.foreach ((key, value) => value.label = "-");
    }

    /* Draw what the inventory already knows, then fetch the rest. Re-entered
     * on every poll, so the per-node calls are throttled separately. */
    public void show_node (Node? shown, ProxmoxApi? api = null, Guest[]? guests = null) {
        if (shown == null) {
            clear ();
            return;
        }
        var changed = shown_key != shown.key;
        node = shown;
        this.api = api;
        if (changed) {
            shown_key = shown.key;
            generation++;
            status = null;
            rrd_at = 0;
            clear_meters ();
            cpu_graph.set_series ({});
            memory_graph.set_series ({});
            network_graph.set_series ({});
            pressure_graph.set_series ({});
            pressure_frame.hide ();
        }

        title.set_markup ("<b>%s</b>".printf (Markup.escape_text (shown.name)));
        var pixbuf = Icons.node_icon (shown, Theme.current_dark (), HEADING_ICON);
        if (pixbuf == null) {
            status_icon.clear ();
        } else {
            status_icon.set_from_pixbuf (pixbuf);
        }
        subtitle.label = shown.connection != "" ? "Node on %s".printf (shown.connection) : "Node";
        shell_button.sensitive = shown.online && api != null;

        set_value ("status", shown.status);
        set_value ("uptime", shown.uptime_text ());
        if (guests != null) {
            int running = 0;
            foreach (var guest in guests) {
                if (guest.running) {
                    running++;
                }
            }
            set_value ("guests", "%d running of %d".printf (running, guests.length));
        }

        if (!shown.online) {
            // The last figures a silent node sent are history; leaving them
            // on the bars says it is fine.
            status = null;
            clear_meters ();
            return;
        }
        // The cluster's coarse figures, until the per-node call answers.
        if (status == null) {
            apply_coarse (shown);
        }
        refresh ();
    }

    private void apply_coarse (Node shown) {
        meters.lookup ("cpu").set_reading (shown.cpu, shown.cpu_text ());
        if (shown.maxmem != 0) {
            meters.lookup ("memory").set_reading ((double) shown.mem / shown.maxmem, shown.memory_text ());
        }
        if (shown.maxdisk != 0) {
            meters.lookup ("disk").set_reading ((double) shown.disk / shown.maxdisk, shown.disk_text ());
        }
    }

    private void set_value (string key, string? text) {
        var widget = values.lookup (key);
        if (widget != null) {
            widget.label = text != null && text != "" ? text : "-";
        }
    }

    // -- the per-node calls ----------------------------------------------

    /* Ask for whatever is stale. Safe to call on every poll. */
    public void refresh () {
        if (node == null || api == null || !node.online) {
            return;
        }
        if (!status_busy) {
            load_status (node, api);
        }
        if (!rrd_busy && GLib.get_monotonic_time () - rrd_at >= (int64) RRD_INTERVAL * 1000000) {
            load_rrd (node, api, timeframe);
        }
    }

    private void on_timeframe_changed () {
        var chosen = timeframe_combo.active_id ?? TIMEFRAME_IDS[0];
        if (chosen == timeframe) {
            return;
        }
        timeframe = chosen;
        // A different range is a different question: ask now.
        rrd_at = 0;
        if (node != null && api != null && !rrd_busy) {
            load_rrd (node, api, chosen);
        }
    }

    private void load_status (Node target, ProxmoxApi client) {
        var asked = generation;
        var name = target.name;
        status_busy = true;
        new Thread<bool> ("node-status-" + name, () => {
            JsonValue? raw = null;
            try {
                raw = client.node_status (name);
            } catch (Error e) {
                raw = null;
            }
            Idle.add (() => { apply_status (asked, raw); return false; });
            return true;
        });
    }

    private void apply_status (uint asked, JsonValue? raw) {
        status_busy = false;
        // A single failed call is not evidence the node stopped reporting:
        // leave the page as it was and let the next poll try again.
        if (asked != generation || raw == null || !raw.truthy ()) {
            return;
        }
        var read = NodeStatus.from_api (raw);
        status = read;
        meters.lookup ("cpu").set_reading (read.cpu, read.cpu_text ());
        meters.lookup ("wait").set_reading (read.wait, "%.1f%%".printf (read.wait * 100));
        meters.lookup ("load").set_reading (read.load_fraction, read.load_text ());
        meters.lookup ("memory").set_reading (read.memory_fraction, read.memory_text ());
        meters.lookup ("swap").set_reading (read.swap_fraction, read.swap_text ());
        meters.lookup ("disk").set_reading (read.disk_fraction, read.disk_text ());
        if (read.uptime != 0) {
            set_value ("uptime", read.uptime_text ());
        }
        set_value ("processors", read.processors_text ());
        set_value ("kernel", read.kernel);
        set_value ("manager", read.pve_version);
    }

    private void load_rrd (Node target, ProxmoxApi client, string range) {
        var asked = generation;
        var name = target.name;
        rrd_busy = true;
        new Thread<bool> ("node-rrd-" + name, () => {
            JsonValue[]? rows = null;
            var failed = false;
            try {
                rows = client.node_rrd (name, range);
            } catch (Error e) {
                failed = true;
            }
            Idle.add (() => { apply_rrd (asked, range, failed ? null : rows, failed); return false; });
            return true;
        });
    }

    private void apply_rrd (uint asked, string range, JsonValue[]? rows, bool failed) {
        rrd_busy = false;
        if (asked != generation || range != timeframe || failed) {
            return;
        }
        rrd_at = GLib.get_monotonic_time ();
        var colours = Graphs.SERIES_COLOURS;
        cpu_graph.set_series ({
            new Graphs.Series ("CPU", series (rows, "cpu"), colours[0]),
            new Graphs.Series ("IO delay", series (rows, "iowait"), colours[2]),
        });
        // The installed memory is the ceiling, so the graph is a proportion
        // of the machine and "Total" runs along the top.
        var total = series (rows, "memtotal");
        double installed = 0;
        foreach (var point in total) {
            if (point.present) {
                installed = double.max (installed, point.value);
            }
        }
        memory_graph.maximum = installed > 0 ? installed : -1;
        // The ZFS ARC counts as used but gives itself back under pressure, so
        // a node can look full when it is not. Proxmox VE 9.0 records its
        // size; older nodes have no such column.
        var arc = new Graphs.Series ("ZFS ARC", series (rows, "arcsize"), colours[3]);
        if (arc.peak () > 0) {
            memory_graph.set_series ({
                new Graphs.Series ("Used", series (rows, "memused"), colours[0]),
                new Graphs.Series ("Total", total, colours[1]),
                arc,
            });
        } else {
            memory_graph.set_series ({
                new Graphs.Series ("Used", series (rows, "memused"), colours[0]),
                new Graphs.Series ("Total", total, colours[1]),
            });
        }
        Graphs.Series[] pressure = {
            new Graphs.Series ("CPU", series (rows, "pressurecpusome"), colours[0]),
            new Graphs.Series ("IO", series (rows, "pressureiosome"), colours[2]),
            new Graphs.Series ("Memory", series (rows, "pressurememorysome"), colours[1]),
        };
        var recorded = false;
        foreach (var line in pressure) {
            if (line.has_values ()) {
                recorded = true;
            }
        }
        pressure_graph.set_series (recorded ? pressure : new Graphs.Series[] {});
        pressure_frame.visible = recorded;
        network_graph.set_series ({
            new Graphs.Series ("In", series (rows, "netin"), colours[1]),
            new Graphs.Series ("Out", series (rows, "netout"), colours[2]),
        });
    }

    /* One column of an rrddata reply. A missing key is a gap, never a zero:
     * Proxmox omits the key when it has no sample. */
    public static Graphs.Point[] series (JsonValue[]? rows, string name) {
        var points = new GenericArray<Graphs.Point?> ();
        if (rows != null) {
            foreach (var row in rows) {
                var at = row.get ("time");
                if (at == null || at.is_null) {
                    continue;
                }
                var value = row.get (name);
                Graphs.Point point = { (double) at.as_int (0), 0, false };
                if (value != null && !value.is_null) {
                    double parsed = value.as_double (double.NAN);
                    if (!parsed.is_nan ()) {
                        point.value = parsed;
                        point.present = true;
                    }
                }
                points.add (point);
            }
        }
        points.sort ((a, b) => a.at < b.at ? -1 : (a.at > b.at ? 1 : 0));
        Graphs.Point[] result = new Graphs.Point[points.length];
        for (int i = 0; i < points.length; i++) {
            result[i] = points[i];
        }
        return result;
    }
}

}
