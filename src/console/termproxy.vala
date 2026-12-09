/* Proxmox's termproxy protocol: a character terminal over the same websocket.
 *
 * The third console Proxmox offers, and the only one carrying text rather
 * than pixels. Getting a session takes two calls:
 *
 *     POST /nodes/<node>/lxc/<vmid>/termproxy   -> {user, ticket, port, upid}
 *     wss://<host>:8006/api2/json/nodes/<node>/lxc/<vmid>/vncwebsocket
 *         ?port=<port>&vncticket=<ticket>
 *
 * and then an authentication line of its own, because the websocket
 * handshake proves only that the API session is valid:
 *
 *     ->  <user>:<ticket>\n
 *     <-  OK
 *
 * After that the server sends raw terminal output with no framing, and the
 * client frames what it sends:
 *
 *     0:<byte length>:<data>   keystrokes
 *     1:<cols>:<rows>:         the window changed size
 *     2                        keepalive
 *
 * Nothing here is specific to containers: the same class serves a node shell
 * (/nodes/<node>/termproxy) -- only the URL differs.
 */

namespace Proxima {

namespace TermProxy {
    /* The server's own timeout is minutes long, but an idle console behind a
     * NAT or load balancer is dropped long before that by something in the
     * middle. xterm.js pings every 30 seconds; so do we. */
    public const uint KEEPALIVE_SECONDS = 30;

    /* What termproxy answers the authentication line with. */
    public const string AUTH_OK = "OK";

    /* The ordinary way this ends is the container stopping or its shell
     * exiting, which is not a fault and is not reported as one. */
    public string friendly_reason (Error e) {
        if (e is StreamError.PROTOCOL || e is StreamError.CERTIFICATE) {
            return e.message;
        }
        if (e is StreamError.CLOSED || e is IOError) {
            return "The connection to the console closed.";
        }
        var lowered = e.message.down ();
        if (e.message == "" || "closed" in lowered || "peer" in lowered) {
            return "The connection to the console closed.";
        }
        return e.message;
    }

    /* What a session needs: the socket to open and the line to send on it. */
    public class Session : Object {
        public string url { get; construct; }
        public string[] headers;
        public string user { get; construct; }
        public string ticket { get; construct; }

        public Session (string url, string[] headers, string user, string ticket) {
            Object (url: url, user: user, ticket: ticket);
            this.headers = headers;
        }
    }

    /* A ticket and the websocket URL for it: the two calls that always go
     * together. vmid < 0 is the node's own shell. */
    public Session open_session (ProxmoxApi api, string node, int64 vmid = -1, string kind = "lxc") throws ApiError {
        var ticket = api.term_ticket (node, vmid, kind);
        var port = ticket.get ("port").as_string ("");
        var secret = ticket.get_str ("ticket");
        return new Session (
            api.term_websocket_url (node, vmid, port, secret, kind),
            api.basic_ws_headers (),
            ticket.get_str ("user"),
            secret
        );
    }
}

/* Speaks termproxy over a ByteStream. Signals are emitted from its own
 * thread; anything touching GTK marshals itself to the main loop. */
public class TermProxyClient : Object {
    public ByteStream stream { get; construct; }
    public string user { get; construct; }
    public string ticket { get; construct; }
    public string name { get; construct; default = "serial"; }

    public signal void data_received (Bytes data);
    public signal void status (string text);
    public signal void closed (string reason);

    public int cols { get; private set; }
    public int rows { get; private set; }
    public uint64 bytes_in { get; private set; }
    public uint64 bytes_out { get; private set; }
    public bool authenticated { get; private set; }

    private bool running = true;
    // Typing comes from the main loop and the keepalive from a timer of its
    // own; without this a keystroke can land in the middle of a ping and
    // neither message survives.
    private Mutex write_mutex;
    private Thread<bool>? thread = null;
    private Thread<bool>? keepalive = null;
    private Mutex stop_mutex;
    private Cond stop_cond;

    public TermProxyClient (ByteStream stream, string user, string ticket, int cols = 80, int rows = 24,
                            string name = "serial") {
        Object (stream: stream, user: user, ticket: ticket, name: name);
        this.cols = cols;
        this.rows = rows;
    }

    // -- the wire ------------------------------------------------------------

    private void send (uint8[] payload) throws Error {
        if (!running) {
            return;
        }
        write_mutex.lock ();
        try {
            stream.write (payload);
            bytes_out += payload.length;
        } finally {
            write_mutex.unlock ();
        }
    }

    /* Keystrokes; the length prefix counts bytes, not characters. */
    public void send_input (uint8[] data) {
        if (data.length == 0) {
            return;
        }
        var message = new ByteArray ();
        message.append ("0:%d:".printf (data.length).data);
        message.append (data);
        try {
            send (message.data);
        } catch (Error e) {
            debug ("%s: input not sent: %s", name, e.message);
        }
    }

    public void send_text (string text) {
        send_input (text.data);
    }

    /* Returns whether anything changed and was sent. */
    public bool send_resize (int new_cols, int new_rows) {
        new_cols = int.max (1, new_cols);
        new_rows = int.max (1, new_rows);
        if (new_cols == cols && new_rows == rows) {
            return false;
        }
        cols = new_cols;
        rows = new_rows;
        try {
            send ("1:%d:%d:".printf (cols, rows).data);
        } catch (Error e) {
            debug ("%s: resize not sent: %s", name, e.message);
        }
        return true;
    }

    public void send_ping () {
        try {
            send ("2".data);
        } catch (Error e) {
        }
    }

    // -- lifecycle -----------------------------------------------------------

    public void start () {
        thread = new Thread<bool> ("termproxy-" + name, run);
    }

    public void join () {
        if (thread != null) {
            thread.join ();
            thread = null;
        }
    }

    private bool run () {
        var reason = "The connection to the console closed.";
        try {
            authenticate ();
            status ("connected");
            keepalive = new Thread<bool> (name + "-keepalive", tick);
            // The size the widget worked out before it had a connection to
            // tell. Sent unconditionally: the far side starts at 80x24 and has
            // no other way to learn otherwise.
            send ("1:%d:%d:".printf (cols, rows).data);
            while (running) {
                var data = stream.read_some ();
                if (data.get_size () == 0) {
                    throw new StreamError.CLOSED ("the console closed the connection");
                }
                bytes_in += data.get_size ();
                data_received (data);
            }
        } catch (Error e) {
            if (running) {
                info ("%s: %s", name, e.message);
            }
            reason = TermProxy.friendly_reason (e);
        }
        stop ();
        if (keepalive != null) {
            keepalive.join ();
            keepalive = null;
        }
        closed (reason);
        return true;
    }

    private void authenticate () throws Error {
        status ("authenticating...");
        stream.write ("%s:%s\n".printf (user, ticket).data);

        // Up to the two bytes of "OK". They arrive in one frame in practice,
        // but a stream is a stream.
        var reply = new ByteArray ();
        while (reply.len < TermProxy.AUTH_OK.length) {
            var chunk = stream.read_some (TermProxy.AUTH_OK.length - reply.len);
            if (chunk.get_size () == 0) {
                throw new StreamError.PROTOCOL ("the console closed before authenticating");
            }
            reply.append (chunk.get_data ());
        }
        var said = Wire.text (reply.data);
        if (!said.has_prefix (TermProxy.AUTH_OK)) {
            // Quoted rather than guessed at: the failure worth naming is an
            // expired ticket, and the server says so in no structured way.
            throw new StreamError.PROTOCOL ("the console refused the ticket (said '%s')", said);
        }
        authenticated = true;
    }

    /* Pings every KEEPALIVE_SECONDS, and wakes at once when stopped rather
     * than leaving a thread asleep for half a minute after the tab closed. */
    private bool tick () {
        while (true) {
            stop_mutex.lock ();
            var deadline = get_monotonic_time () + TermProxy.KEEPALIVE_SECONDS * TimeSpan.SECOND;
            while (running) {
                if (!stop_cond.wait_until (stop_mutex, deadline)) {
                    break;  // timed out: time for a ping
                }
            }
            var still = running;
            stop_mutex.unlock ();
            if (!still) {
                return true;
            }
            send_ping ();
        }
    }

    public void stop () {
        stop_mutex.lock ();
        var was_running = running;
        running = false;
        stop_cond.broadcast ();
        stop_mutex.unlock ();
        if (was_running) {
            stream.close ();
        }
    }
}

}
