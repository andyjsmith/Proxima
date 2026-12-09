/* Cluster task feed.
 *
 * /cluster/tasks reports recent tasks across every node. Hidden until opened
 * from the toolbar and closed with its own X; polling runs only while the
 * pane is visible. */

namespace Proxima {

public class TaskFeed : Gtk.Box {
    private enum Col { START, END, SERVER, NODE, USER, DESC, STATUS, UPID }
    public const string RUNNING = "running";

    public signal void closed ();

    public ConnectionManager connections;
    public uint interval;
    private uint source;
    private bool busy;
    private Gtk.Label title_label;
    private Gtk.ListStore store;
    private Gtk.TreeView view;

    public TaskFeed (ConnectionManager connections, uint interval = 5) {
        Object (orientation: Gtk.Orientation.VERTICAL, spacing: 0);
        this.connections = connections;
        this.interval = interval;
        // show_all() on the window must not reveal this.
        no_show_all = true;

        var header = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6);
        header.get_style_context ().add_class ("pane-header");
        title_label = new Gtk.Label ("Tasks");
        title_label.xalign = 0;
        header.pack_start (title_label, true, true, 0);
        var close_button = new Gtk.Button ();
        close_button.relief = Gtk.ReliefStyle.NONE;
        close_button.add (new Gtk.Image.from_icon_name ("window-close-symbolic", Gtk.IconSize.MENU));
        close_button.tooltip_text = "Close";
        close_button.clicked.connect (() => close ());
        header.pack_start (close_button, false, false, 0);
        header.show_all ();
        pack_start (header, false, false, 0);

        store = new Gtk.ListStore (8, typeof (string), typeof (string), typeof (string), typeof (string),
                                   typeof (string), typeof (string), typeof (string), typeof (string));
        view = new Gtk.TreeView.with_model (store);
        view.enable_search = false;
        // Only the description ellipsizes: an ellipsizing renderer reports a
        // minimum width of almost nothing, which collapsed every column.
        string[] titles = { "Start", "End", "Server", "Node", "User" };
        for (int i = 0; i < titles.length; i++) {
            add_column (titles[i], i, false);
        }
        var description = add_column ("Description", Col.DESC, true);
        description.expand = true;
        description.min_width = 160;
        add_column ("Status", Col.STATUS, false);
        view.row_activated.connect (on_row_activated);

        var scroll = new Gtk.ScrolledWindow (null, null);
        scroll.set_policy (Gtk.PolicyType.AUTOMATIC, Gtk.PolicyType.AUTOMATIC);
        scroll.set_size_request (-1, 170);
        scroll.add (view);
        scroll.show_all ();
        pack_start (scroll, true, true, 0);
    }

    private Gtk.TreeViewColumn add_column (string title, int index, bool ellipsize) {
        var renderer = new Gtk.CellRendererText ();
        renderer.ypad = 1;
        if (ellipsize) {
            renderer.ellipsize = Pango.EllipsizeMode.END;
        }
        var column = new Gtk.TreeViewColumn.with_attributes (title, renderer, "text", index);
        column.resizable = true;
        view.append_column (column);
        return column;
    }

    // -- visibility ------------------------------------------------------

    public void open () {
        show ();
        refresh ();
        if (source == 0) {
            source = Timeout.add_seconds (interval, tick);
        }
    }

    public void close () {
        hide ();
        stop ();
        closed ();
    }

    public void toggle () {
        if (get_visible ()) {
            close ();
        } else {
            open ();
        }
    }

    // -- polling ---------------------------------------------------------

    private bool tick () {
        refresh ();
        return Source.CONTINUE;
    }

    public void stop () {
        if (source != 0) {
            Source.remove (source);
            source = 0;
        }
    }

    /* Re-arm the timer, e.g. after the interval setting changed. */
    public void restart () {
        if (!get_visible ()) {
            return;
        }
        stop ();
        source = Timeout.add_seconds (interval, tick);
    }

    private class TaskRow {
        public JsonValue row;
        public string server;
        public TaskRow (JsonValue row, string server) {
            this.row = row;
            this.server = server;
        }
    }

    public void refresh () {
        // Polling a hidden pane is a wasted round trip per server.
        if (busy || !get_visible ()) {
            return;
        }
        busy = true;
        var targets = connections.connected ();
        new Thread<bool> ("task-feed", () => {
            var rows = new GenericArray<TaskRow> ();
            string[] errors = {};
            foreach (var connection in targets) {
                try {
                    foreach (var row in connection.cluster_tasks ()) {
                        rows.add (new TaskRow (row, connection.label));
                    }
                } catch (Error e) {
                    errors += "%s: %s".printf (connection.label, e.message);
                }
            }
            // Newest first across every server, not grouped by server.
            rows.sort ((a, b) => {
                var x = a.row.get_int ("starttime");
                var y = b.row.get_int ("starttime");
                return x > y ? -1 : (x < y ? 1 : 0);
            });
            if (errors.length > 0 && rows.length == 0) {
                var message = string.joinv ("; ", errors.length > 2 ? errors[0:2] : errors);
                Idle.add (() => { failed (message); return false; });
            } else {
                Idle.add (() => { populate (rows); return false; });
            }
            return true;
        });
    }

    private void failed (string message) {
        busy = false;
        title_label.label = "Tasks - %s".printf (message);
    }

    /* Date and time: a list without dates is unreadable past midnight. */
    private static string clock (JsonValue row, string key) {
        var value = row.get_int (key);
        if (value == 0) {
            return "";
        }
        var stamp = new DateTime.from_unix_local (value);
        return stamp != null ? stamp.format ("%Y-%m-%d %H:%M:%S") : "";
    }

    private static string describe (JsonValue row) {
        return "%s  %s".printf (row.get_str ("type"), row.get_str ("id")).strip ();
    }

    private static string status_of (JsonValue row) {
        var end = row.get ("endtime");
        if (end == null || end.is_null) {
            return RUNNING;
        }
        return row.get_str ("status", "unknown");
    }

    private void populate (GenericArray<TaskRow> rows) {
        busy = false;
        store.clear ();
        int running = 0;
        rows.foreach ((item) => {
            var row = item.row;
            var state = status_of (row);
            if (state == RUNNING) {
                running++;
            }
            Gtk.TreeIter iter;
            store.append (out iter);
            store.set (iter,
                       Col.START, clock (row, "starttime"),
                       Col.END, clock (row, "endtime"),
                       Col.SERVER, item.server,
                       Col.NODE, row.get_str ("node"),
                       Col.USER, row.get_str ("user"),
                       Col.DESC, describe (row),
                       Col.STATUS, state,
                       Col.UPID, row.get_str ("upid"), -1);
        });
        title_label.label = running > 0 ? "Tasks (%d running)".printf (running) : "Tasks";
    }

    // -- task log --------------------------------------------------------

    private void on_row_activated (Gtk.TreePath path, Gtk.TreeViewColumn column) {
        Gtk.TreeIter iter;
        if (!store.get_iter (out iter, path)) {
            return;
        }
        string upid, node, desc, server;
        store.get (iter, Col.UPID, out upid, Col.NODE, out node, Col.DESC, out desc, Col.SERVER, out server);
        if (upid == null || upid == "" || node == null || node == "") {
            return;
        }
        show_log (node, upid, desc, server);
    }

    private ProxmoxApi? api_for_server (string server) {
        foreach (var connection in connections.connected ()) {
            if (connection.label == server) {
                return connection.api;
            }
        }
        return null;
    }

    private void show_log (string node, string upid, string title, string server) {
        var window = new Gtk.Dialog ();
        window.title = "Task log - %s".printf (title);
        window.transient_for = get_toplevel () as Gtk.Window;
        window.modal = true;
        // Saving is offered once the log has actually arrived, the way
        // Proxmox VE 9.2's own task viewer offers a Download button.
        var save = window.add_button ("Save...", RESPONSE_SAVE);
        save.sensitive = false;
        window.add_button ("Close", Gtk.ResponseType.CLOSE);
        window.set_default_size (720, 420);

        var buffer = new Gtk.TextBuffer (null);
        buffer.text = "Loading...";
        var text = new Gtk.TextView.with_buffer (buffer);
        text.editable = false;
        text.monospace = true;
        text.wrap_mode = Gtk.WrapMode.WORD_CHAR;
        var scroll = new Gtk.ScrolledWindow (null, null);
        scroll.add (text);
        window.get_content_area ().pack_start (scroll, true, true, 0);
        Theme.decorate (window);
        window.show_all ();

        var api = api_for_server (server);
        new Thread<bool> ("task-log", () => {
            string body;
            var loaded = false;
            if (api == null) {
                body = "could not read the task log: %s is no longer connected".printf (server);
            } else {
                try {
                    body = string.joinv ("\n", api.task_log (node, upid));
                    if (body == "") {
                        body = "(empty)";
                    }
                    loaded = true;
                } catch (Error e) {
                    body = "could not read the task log: %s".printf (e.message);
                }
            }
            Idle.add (() => {
                buffer.text = body;
                save.sensitive = loaded;
                return false;
            });
            return true;
        });
        while (window.run () == RESPONSE_SAVE) {
            save_task_log (window, upid, buffer.text);
        }
        window.destroy ();
    }

    private const int RESPONSE_SAVE = 1;

    /* A file name for a saved task log, from the parts of its UPID:
     * UPID:node:pid:pstart:starttime:type:id:user: -- node, type, id and
     * start time tell two saved logs apart; the rest is noise. */
    public static string task_log_filename (string? upid) {
        var parts = (upid ?? "").split (":");
        string[] chosen = {};
        if (parts.length >= 8 && parts[0] == "UPID") {
            foreach (var index in new int[] { 1, 5, 6, 4 }) {
                if (parts[index] != "") {
                    chosen += parts[index];
                }
            }
        } else if (upid != null && upid != "") {
            chosen += upid;
        }
        var name = string.joinv ("-", chosen);
        var safe = new StringBuilder ();
        for (int i = 0; i < name.length; i++) {
            var c = name[i];
            safe.append_c (c.isalnum () || c == '-' || c == '_' || c == '.' ? c : '_');
        }
        return "task-%s.log".printf (safe.len > 0 ? safe.str : "log");
    }

    private static void save_task_log (Gtk.Window parent, string upid, string text) {
        var chooser = new Gtk.FileChooserDialog ("Save task log", parent, Gtk.FileChooserAction.SAVE,
                                                 "Cancel", Gtk.ResponseType.CANCEL,
                                                 "Save", Gtk.ResponseType.ACCEPT);
        chooser.do_overwrite_confirmation = true;
        chooser.set_current_name (task_log_filename (upid));
        if (chooser.run () == Gtk.ResponseType.ACCEPT) {
            var path = chooser.get_filename ();
            try {
                FileUtils.set_contents (path, text.chomp () + "\n");
            } catch (FileError e) {
                Dialogs.error (parent, "Could not save the task log", e.message);
            }
        }
        chooser.destroy ();
    }
}

}
