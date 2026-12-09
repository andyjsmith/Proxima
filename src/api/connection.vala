/* One Proxmox server, and the set of them.
 *
 * A connection owns its own API client, its slice of the inventory and its
 * state, so a server that is down shows as failed in the tree while the
 * others keep working rather than taking the whole window with it.
 */

namespace Proxima {

public enum ConnectionState {
    DISCONNECTED,
    CONNECTING,
    CONNECTED,
    FAILED;

    /* The words the UI shows. */
    public unowned string to_text () {
        switch (this) {
        case CONNECTING: return "connecting";
        case CONNECTED: return "connected";
        case FAILED: return "failed";
        default: return "disconnected";
        }
    }
}

/* Accept 'host', 'host:port', '[v6]:port' and a pasted
 * 'https://host:8006/...'. */
public void split_host (string? value, out string host, out uint16 port) {
    var text = (value ?? "").strip ();
    foreach (unowned string prefix in new string[] { "https://", "http://" }) {
        if (text.has_prefix (prefix)) {
            text = text.substring (prefix.length);
        }
    }
    text = text.split ("/")[0];
    port = DEFAULT_PORT;

    if (text.has_prefix ("[")) {  // bracketed IPv6
        int close = text.index_of_char (']');
        string rest;
        if (close < 0) {
            host = text.substring (1);
            rest = "";
        } else {
            host = text.substring (1, close - 1);
            rest = text.substring (close + 1);
        }
        while (rest.has_prefix (":")) {
            rest = rest.substring (1);
        }
        port = parse_port (rest);
        return;
    }
    int colons = 0;
    for (int i = 0; i < text.length; i++) {
        if (text[i] == ':') {
            colons++;
        }
    }
    if (colons == 1) {
        int colon = text.index_of_char (':');
        host = text.substring (0, colon);
        port = parse_port (text.substring (colon + 1));
        return;
    }
    // No port, or a bare IPv6 address whose colons are not a port.
    host = text;
}

private uint16 parse_port (string text) {
    if (text == "") {
        return DEFAULT_PORT;
    }
    for (int i = 0; i < text.length; i++) {
        if (!text[i].isdigit ()) {
            return DEFAULT_PORT;
        }
    }
    uint64 value;
    if (!uint64.try_parse (text, out value, null, 10) || value > uint16.MAX) {
        return DEFAULT_PORT;
    }
    return (uint16) value;
}

public class Connection : Object {
    public string host { get; construct; }
    public uint16 port { get; construct; }
    public string username { get; set; }
    public string realm { get; set; }
    public string password { get; set; }
    public bool save { get; set; }

    public ProxmoxApi api { get; private set; }
    public ConnectionState state { get; set; default = ConnectionState.DISCONNECTED; }
    public string error { get; set; default = ""; }
    /* False until the first poll returns. The tree shows "Loading..." rather
     * than a half-populated server whose guests would briefly appear with
     * the wrong actions enabled. */
    public bool loaded { get; set; default = false; }

    // key -> Guest / Node. Guarded by `mutex`: polls run on worker threads.
    public HashTable<string, Guest> guests { get; private set; }
    public HashTable<string, Node> nodes { get; private set; }
    public RecMutex mutex;

    public Connection (string host, uint16 port = DEFAULT_PORT, string username = "root",
                       string realm = "pam", string password = "", bool save = false,
                       string? fingerprint = null) {
        Object (host: host, port: port);
        this.username = username;
        this.realm = realm;
        this.password = password;
        this.save = save;
        api = new ProxmoxApi (host, port, 20, fingerprint);
        guests = new HashTable<string, Guest> (str_hash, str_equal);
        nodes = new HashTable<string, Node> (str_hash, str_equal);
    }

    // -- identity ------------------------------------------------------

    /* Stable identifier, and what the tree shows as the root label. */
    public string id {
        owned get {
            return port == DEFAULT_PORT ? host : "%s:%u".printf (host, port);
        }
    }

    public string label { owned get { return id; } }

    public bool connected { get { return state == ConnectionState.CONNECTED; } }

    public string to_string () {
        return "<Connection %s %s>".printf (id, state.to_text ());
    }

    // -- lifecycle -----------------------------------------------------

    /* Log in. Raises on failure and records the reason. */
    public new void connect (string? new_password = null, string? otp = null) throws ApiError {
        state = ConnectionState.CONNECTING;
        error = "";
        var secret = new_password ?? password;
        info ("connecting to %s as %s@%s", host, username, realm);
        try {
            api.login (username, secret, realm, otp);
        } catch (ApiError e) {
            state = ConnectionState.FAILED;
            error = e.message;
            warning ("login to %s refused: %s", host, e.message);
            throw e;
        }
        state = ConnectionState.CONNECTED;
        info ("connected to %s", host);
        if (new_password != null) {
            password = new_password;
        }
    }

    public new void disconnect () {
        api.logout ();
        state = ConnectionState.DISCONNECTED;
        mutex.lock ();
        loaded = false;
        guests.remove_all ();
        nodes.remove_all ();
        mutex.unlock ();
    }

    // -- inventory -----------------------------------------------------

    /* Refresh this connection's guests, keeping the objects the window
     * already holds so their lazily loaded config survives. */
    public Guest[] poll () throws ApiError {
        var polled = api.guests ();
        foreach (var guest in polled) {
            guest.connection = id;
        }
        mutex.lock ();
        var merged = new HashTable<string, Guest> (str_hash, str_equal);
        foreach (var guest in polled) {
            var existing = guests.lookup (guest.key);
            if (existing != null) {
                existing.merge_live (guest);
                merged.insert (guest.key, existing);
            } else {
                merged.insert (guest.key, guest);
            }
        }
        guests = merged;
        loaded = true;
        mutex.unlock ();

        poll_nodes ();

        mutex.lock ();
        var result = guests.get_values ();
        mutex.unlock ();
        Guest[] list = {};
        foreach (var guest in result) {
            list += guest;
        }
        return list;
    }

    /* Refresh the node list. Never fails the guest poll: a login without
     * permission on /nodes still has a perfectly usable inventory. */
    public Node[] poll_nodes () {
        Node[] polled;
        try {
            polled = api.nodes ();
        } catch (ApiError e) {
            debug ("%s: could not list nodes: %s", id, e.message);
            mutex.lock ();
            Node[] current = {};
            foreach (var node in nodes.get_values ()) {
                current += node;
            }
            mutex.unlock ();
            return current;
        }
        foreach (var node in polled) {
            node.connection = id;
        }
        mutex.lock ();
        var merged = new HashTable<string, Node> (str_hash, str_equal);
        Node[] list = {};
        foreach (var node in polled) {
            var existing = nodes.lookup (node.key);
            if (existing != null) {
                existing.merge_live (node);
                node = existing;
            }
            merged.insert (node.key, node);
            list += node;
        }
        nodes = merged;
        mutex.unlock ();
        return list;
    }

    public JsonValue[] cluster_tasks (int limit = 50) throws ApiError {
        return api.cluster_tasks (limit);
    }

    // -- persistence ---------------------------------------------------

    public delegate string PasswordCodec (string value);

    public JsonValue to_config (PasswordCodec encode_password) {
        var entry = JsonValue.new_object ();
        entry.set ("host", JsonValue.from_string (host));
        entry.set ("port", JsonValue.from_int (port));
        entry.set ("username", JsonValue.from_string (username));
        entry.set ("realm", JsonValue.from_string (realm));
        entry.set ("save", JsonValue.from_bool (true));
        if (password != "") {
            entry.set ("password", JsonValue.from_string (encode_password (password)));
        }
        return entry;
    }

    /* Rebuild a saved server. The pinned fingerprint is not part of the
     * entry: it lives in one store keyed by host and port, so removing and
     * re-adding a server keeps a certificate the user already approved. */
    public static Connection from_config (JsonValue entry, PasswordCodec decode_password, string? fingerprint = null) {
        var port_value = entry.get_int ("port", DEFAULT_PORT);
        return new Connection (
            entry.get_str ("host"),
            (port_value > 0 && port_value <= uint16.MAX) ? (uint16) port_value : DEFAULT_PORT,
            entry.has ("username") ? entry.get ("username").as_string ("root") : "root",
            entry.has ("realm") ? entry.get ("realm").as_string ("pam") : "pam",
            decode_password (entry.has ("password") ? entry.get ("password").as_string ("") : ""),
            true,
            fingerprint
        );
    }
}

/* Every server the window is talking to, in the order they were added. */
public class ConnectionManager : Object {
    private GenericArray<Connection> connections = new GenericArray<Connection> ();

    public uint length { get { return connections.length; } }

    public Connection[] all () {
        return connections.data;
    }

    public Connection[] connected () {
        Connection[] result = {};
        foreach (var connection in connections.data) {
            if (connection.connected) {
                result += connection;
            }
        }
        return result;
    }

    public new Connection? get (string connection_id) {
        foreach (var connection in connections.data) {
            if (connection.id == connection_id) {
                return connection;
            }
        }
        return null;
    }

    /* Reconnecting to the same server replaces the old entry rather than
     * showing it twice. */
    public Connection add (Connection connection) {
        for (uint i = 0; i < connections.length; i++) {
            if (connections[i].id == connection.id) {
                connections[i] = connection;
                return connection;
            }
        }
        connections.add (connection);
        return connection;
    }

    public Connection? remove (string connection_id) {
        var connection = get (connection_id);
        if (connection == null) {
            return null;
        }
        connection.disconnect ();
        connections.remove (connection);
        return connection;
    }

    /* Every guest across every server. */
    public Guest[] guests () {
        Guest[] result = {};
        foreach (var connection in connections.data) {
            connection.mutex.lock ();
            foreach (var guest in connection.guests.get_values ()) {
                result += guest;
            }
            connection.mutex.unlock ();
        }
        return result;
    }

    public Guest? guest (string key) {
        foreach (var connection in connections.data) {
            connection.mutex.lock ();
            var found = connection.guests.lookup (key);
            connection.mutex.unlock ();
            if (found != null) {
                return found;
            }
        }
        return null;
    }

    public Node[] nodes () {
        Node[] result = {};
        foreach (var connection in connections.data) {
            connection.mutex.lock ();
            foreach (var node in connection.nodes.get_values ()) {
                result += node;
            }
            connection.mutex.unlock ();
        }
        return result;
    }

    public Node? node (string key) {
        foreach (var connection in connections.data) {
            connection.mutex.lock ();
            var found = connection.nodes.lookup (key);
            connection.mutex.unlock ();
            if (found != null) {
                return found;
            }
        }
        return null;
    }

    /* The client that owns a guest or node, by key: the connection id is
     * everything before the first '/'. */
    public ProxmoxApi? api_for_key (string key) {
        var connection = get (key.split ("/", 2)[0]);
        return connection != null ? connection.api : null;
    }

    public ProxmoxApi? api_for_guest (Guest guest) {
        var connection = get (guest.connection);
        return connection != null ? connection.api : null;
    }

    public ProxmoxApi? api_for_node (Node node) {
        var connection = get (node.connection);
        return connection != null ? connection.api : null;
    }
}

}
