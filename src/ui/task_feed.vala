/* Cluster task feed.
 *
 * /cluster/tasks reports recent tasks across every node. Hidden until opened
 * from the toolbar and closed with its own X; polling runs only while the
 * pane is visible. */

namespace Proxima {

public class TaskFeed : Gtk.Box {
    public const string RUNNING = "running";

    public signal void closed ();

    public ConnectionManager connections;
    public uint interval;
    private uint source;
    private bool busy;
    private Gtk.Label title_label;
    private Ui.Table table = new Ui.Table ();   // ..., and the task's ID

    public TaskFeed (ConnectionManager connections, uint interval = 5) {
        Object (orientation: Gtk.Orientation.VERTICAL, spacing: 0);
        this.connections = connections;
        this.interval = interval;
        visible = false;

        var header = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6);
        header.add_css_class ("pane-header");
        title_label = new Gtk.Label ("Tasks");
        title_label.xalign = 0;
        Ui.pack (header, title_label, true);
        var close_button = new Gtk.Button ();
        close_button.has_frame = false;
        close_button.child = new Gtk.Image.from_icon_name ("window-close-symbolic");
        close_button.tooltip_text = "Close";
        close_button.clicked.connect (() => close ());
        Ui.pack (header, close_button);
        Ui.pack (this, header);

        string[] titles = { "Start", "End", "Server", "Node", "User", "Description", "Status" };
        for (int i = 0; i < titles.length; i++) {
            table.add_text (titles[i], i, i == 5);
        }
        table.activated.connect ((row) => {
            if (row.cell (7) != "" && row.cell (3) != "") {
                show_log (row.cell (3), row.cell (7), row.cell (5), row.cell (2));
            }
        });

        var scroll = new Gtk.ScrolledWindow ();
        scroll.set_size_request (-1, 170);
        scroll.child = table.view;
        Ui.pack (this, scroll, true);
    }

    // -- visibility ------------------------------------------------------

    public void open () {
        visible = true;
        refresh ();
        if (source == 0) {
            source = Timeout.add_seconds (interval, tick);
        }
    }

    public void close () {
        visible = false;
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
        Ui.Row[] shown = {};
        int running = 0;
        rows.foreach ((item) => {
            var row = item.row;
            var state = status_of (row);
            if (state == RUNNING) {
                running++;
            }
            shown += new Ui.Row ({ clock (row, "starttime"), clock (row, "endtime"), item.server,
                                   row.get_str ("node"), row.get_str ("user"), describe (row), state,
                                   row.get_str ("upid") });
        });
        table.replace (shown);
        title_label.label = running > 0 ? "Tasks (%d running)".printf (running) : "Tasks";
    }

    // -- task log --------------------------------------------------------

    private ProxmoxApi? api_for_server (string server) {
        foreach (var connection in connections.connected ()) {
            if (connection.label == server) {
                return connection.api;
            }
        }
        return null;
    }

    private void show_log (string node, string upid, string title, string server) {
        var window = new Ui.Dialog ();
        window.title = "Task log - %s".printf (title);
        window.transient_for = Ui.window_of (this);
        window.modal = true;
        // Saving is offered once the log has actually arrived, the way
        // Proxmox VE 9.2's own task viewer offers a Download button.
        var save = window.add_button ("Save...", RESPONSE_SAVE);
        save.sensitive = false;
        window.add_button ("Close", Ui.Answer.CLOSE);
        window.set_default_size (720, 420);

        var buffer = new Gtk.TextBuffer (null);
        buffer.text = "Loading...";
        var text = new Gtk.TextView.with_buffer (buffer);
        text.editable = false;
        text.monospace = true;
        text.wrap_mode = Gtk.WrapMode.WORD_CHAR;
        var scroll = new Gtk.ScrolledWindow ();
        scroll.child = text;
        Ui.pack (window.get_content_area (), scroll, true);
        Theme.decorate (window);
        window.present ();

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
        while (Ui.run (window) == RESPONSE_SAVE) {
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
        var path = Ui.Files.save (parent, "Save Task Log", task_log_filename (upid));
        if (path != null) {
            try {
                FileUtils.set_contents (path, text.chomp () + "\n");
            } catch (FileError e) {
                Dialogs.error (parent, "Could not save the task log", e.message);
            }
        }
    }
}

}
