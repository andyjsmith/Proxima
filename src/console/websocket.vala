/* A minimal RFC 6455 client, enough to carry RFB and termproxy over
 * Proxmox's HTTPS port.
 *
 * Proxmox exposes a guest's console socket at
 *
 *     wss://<host>:8006/api2/json/nodes/<node>/<kind>/<vmid>/vncwebsocket
 *         ?port=<port>&vncticket=<ticket>
 *
 * which is the only route that survives a normal firewall. The handshake
 * needs the PVEAuthCookie as well as the ticket in the query: the cookie
 * authorises the API call, the ticket the specific console.
 *
 * Proxmox negotiates 'binary' or 'base64'. Binary is asked for, and base64
 * handled if the server insists, because older releases only speak that.
 *
 * The TLS connection is the API client's own (HttpsClient.open), so a
 * console is held to exactly the certificate the user approved: left to CA
 * verification it would refuse that certificate, and every console would
 * fail.
 */

namespace Proxima {

private const string WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

private const uint8 OP_CONTINUATION = 0x0;
private const uint8 OP_TEXT = 0x1;
private const uint8 OP_BINARY = 0x2;
private const uint8 OP_CLOSE = 0x8;
private const uint8 OP_PING = 0x9;
private const uint8 OP_PONG = 0xA;

/* A websocket presented as a blocking byte stream: the thing on the far side
 * is a byte protocol that knows nothing about frames. */
public class WebSocketStream : Object, ByteStream {
    private IOStream connection;
    private DataInputStream input;
    private OutputStream output;
    private Cancellable cancellable = new Cancellable ();
    private Socket? socket = null;
    private bool use_base64 = false;
    private bool closed = false;
    private ByteArray buffer = new ByteArray ();
    private Mutex write_mutex;

    /* Connect and complete the handshake. `transport` decides the TLS rules
     * for a wss:// URL; it is the API client's, see ProxmoxApi.transport(). */
    public WebSocketStream (string url, string[] headers = {}, HttpsClient? transport = null,
                            uint timeout = 20, string[] subprotocols = { "binary" }) throws Error {
        Uri uri;
        try {
            uri = Uri.parse (url, UriFlags.ENCODED);
        } catch (UriError e) {
            throw new StreamError.CONNECT ("not a websocket URL: %s", url);
        }
        var scheme = uri.get_scheme ();
        if (scheme != "ws" && scheme != "wss") {
            throw new StreamError.CONNECT ("not a websocket URL: %s", url);
        }
        var host = uri.get_host ();
        var port = uri.get_port () > 0 ? (uint16) uri.get_port () : (scheme == "wss" ? 443 : 80);
        var path = uri.get_path () + (uri.get_query () != null ? "?" + uri.get_query () : "");

        SocketConnection raw;
        if (scheme == "wss") {
            var tls_client = transport;
            if (tls_client == null || tls_client.host != host || tls_client.port != port) {
                // Never let one server's pin vouch for another address.
                tls_client = new HttpsClient (host, port);
                tls_client.timeout = timeout;
            }
            TlsClientConnection tls;
            try {
                tls = tls_client.open ();
            } catch (ApiError e) {
                if (e is ApiError.CERT_MISMATCH) {
                    throw new StreamError.CERTIFICATE (
                        "the certificate for %s has changed since it was trusted; refusing to send the console ticket", host);
                }
                if (e is ApiError.CERT_UNTRUSTED) {
                    throw new StreamError.CERTIFICATE ("%s", e.message);
                }
                throw new StreamError.CONNECT ("%s", e.message);
            }
            raw = (SocketConnection) tls.base_io_stream;
            connection = tls;
        } else {
            var client = new SocketClient ();
            client.timeout = timeout;
            raw = client.connect_to_host (host, port);
            connection = raw;
        }

        // Nagle plus an interactive remote-desktop protocol is a bad pairing:
        // it turns every small input event into a round-trip delay.
        try {
            raw.socket.set_option (6 /* IPPROTO_TCP */, 1 /* TCP_NODELAY */, 1);
        } catch (Error e) {
            debug ("could not set TCP_NODELAY: %s", e.message);
        }

        socket = raw.socket;
        input = new DataInputStream (connection.input_stream);
        output = connection.output_stream;
        handshake ("%s:%u".printf (host.contains (":") ? "[%s]".printf (host) : host, port),
                   path, headers, subprotocols);
        // The read path blocks while the guest is idle, which is normal, so
        // no timeout once the stream is live.
        raw.socket.timeout = 0;
    }

    /* Over a stream that is already connected. For tests. */
    public WebSocketStream.over (IOStream connection, string authority, string path,
                                 string[] headers = {}, string[] subprotocols = { "binary" }) throws Error {
        this.connection = connection;
        input = new DataInputStream (connection.input_stream);
        output = connection.output_stream;
        handshake (authority, path, headers, subprotocols);
    }

    // -- handshake -------------------------------------------------------

    private void handshake (string authority, string path, string[] headers, string[] subprotocols) throws Error {
        var raw_nonce = new uint8[16];
        for (int i = 0; i < 16; i++) {
            raw_nonce[i] = (uint8) Random.int_range (0, 256);
        }
        var nonce = Base64.encode (raw_nonce);

        var request = new StringBuilder ();
        request.append_printf ("GET %s HTTP/1.1\r\n", path);
        request.append_printf ("Host: %s\r\n", authority);
        request.append ("Upgrade: websocket\r\nConnection: Upgrade\r\n");
        request.append_printf ("Sec-WebSocket-Key: %s\r\n", nonce);
        request.append ("Sec-WebSocket-Version: 13\r\n");
        if (subprotocols.length > 0) {
            request.append_printf ("Sec-WebSocket-Protocol: %s\r\n", string.joinv (", ", subprotocols));
        }
        foreach (unowned string line in headers) {
            request.append (line);
            request.append ("\r\n");
        }
        request.append ("\r\n");
        output.write_all (request.str.data, null, cancellable);
        output.flush (cancellable);

        var head = HttpsClient.read_head (input);
        if (head.status != 101) {
            throw new StreamError.CONNECT ("server refused the upgrade: %u %s", head.status, head.reason);
        }

        var checksum = new Checksum (ChecksumType.SHA1);
        checksum.update ((nonce + WS_GUID).data, -1);
        var digest = new uint8[20];
        size_t digest_length = 20;
        checksum.get_digest (digest, ref digest_length);
        if (head.header ("sec-websocket-accept") != Base64.encode (digest)) {
            throw new StreamError.PROTOCOL ("websocket accept token did not match");
        }
        use_base64 = (head.header ("sec-websocket-protocol") ?? "").down () == "base64";
    }

    // -- frames ----------------------------------------------------------

    private uint8[] recv_exact (size_t count) throws Error {
        var data = new uint8[count];
        if (count == 0) {
            return data;
        }
        size_t got;
        if (!input.read_all (data, out got, cancellable) || got < count) {
            throw new StreamError.CLOSED ("connection closed by peer");
        }
        return data;
    }

    private uint64 frame_length (uint8 second) throws Error {
        uint64 length = second & 0x7f;
        if (length == 126) {
            var extended = recv_exact (2);
            length = Wire.u16 (extended, 0);
        } else if (length == 127) {
            var extended = recv_exact (8);
            length = ((uint64) Wire.u32 (extended, 0) << 32) | Wire.u32 (extended, 4);
        }
        return length;
    }

    /* One whole message: fragmented data frames are legal, and are put back
     * together before anything sees them. */
    private uint8[] read_frame (out uint8 opcode) throws Error {
        var payload = new ByteArray ();
        opcode = 0;
        bool first = true;
        while (true) {
            var header = recv_exact (2);
            bool final = (header[0] & 0x80) != 0;
            if (first) {
                opcode = header[0] & 0x0f;
                first = false;
            }
            bool masked = (header[1] & 0x80) != 0;
            var length = frame_length (header[1]);
            if (length > 64 * 1024 * 1024) {
                throw new StreamError.PROTOCOL ("a websocket frame of %llu bytes", length);
            }
            uint8[]? mask = masked ? recv_exact (4) : null;
            var data = recv_exact ((size_t) length);
            if (mask != null) {
                for (size_t i = 0; i < data.length; i++) {
                    data[i] ^= mask[i % 4];
                }
            }
            payload.append (data);
            if (final) {
                break;
            }
        }
        return payload.steal ();
    }

    /* Frames until one carries application data. */
    private uint8[] pump () throws Error {
        while (true) {
            uint8 opcode;
            var payload = read_frame (out opcode);
            switch (opcode) {
            case OP_BINARY:
            case OP_TEXT:
            case OP_CONTINUATION:
                if (use_base64 && payload.length > 0) {
                    var text = new StringBuilder ();
                    text.append_len ((string) payload, payload.length);
                    payload = Base64.decode (text.str);
                }
                if (payload.length > 0) {
                    return payload;
                }
                break;
            case OP_PING:
                send_frame (OP_PONG, payload);
                break;
            case OP_PONG:
                break;
            case OP_CLOSE:
                closed = true;
                throw new StreamError.CLOSED ("peer closed the websocket");
            default:
                break;
            }
        }
    }

    private void send_frame (uint8 opcode, uint8[] payload) throws Error {
        var frame = new ByteArray.sized ((uint) payload.length + 14);
        frame.append ({ 0x80 | opcode });
        // Client frames are always masked, per the RFC.
        var length = payload.length;
        if (length < 126) {
            frame.append ({ (uint8) (0x80 | length) });
        } else if (length < 65536) {
            frame.append ({ 0x80 | 126 });
            Wire.put_u16 (frame, (uint16) length);
        } else {
            frame.append ({ 0x80 | 127 });
            Wire.put_u32 (frame, 0);
            Wire.put_u32 (frame, (uint32) length);
        }
        uint8 mask[4];
        for (int i = 0; i < 4; i++) {
            mask[i] = (uint8) Random.int_range (0, 256);
        }
        frame.append (mask);
        var masked = new uint8[length];
        for (int i = 0; i < length; i++) {
            masked[i] = payload[i] ^ mask[i % 4];
        }
        frame.append (masked);

        write_mutex.lock ();
        try {
            if (closed) {
                throw new StreamError.CLOSED ("websocket is closed");
            }
            output.write_all (frame.data, null, cancellable);
            output.flush (cancellable);
        } finally {
            write_mutex.unlock ();
        }
    }

    // -- the stream --------------------------------------------------------

    public Bytes read (size_t count) throws Error {
        while (buffer.len < count) {
            buffer.append (pump ());
        }
        var chunk = new Bytes (buffer.data[0:count]);
        buffer.remove_range (0, (uint) count);
        return chunk;
    }

    public Bytes read_some (size_t limit = 65536) throws Error {
        if (buffer.len == 0) {
            buffer.append (pump ());
        }
        var count = size_t.min (limit, buffer.len);
        var chunk = new Bytes (buffer.data[0:count]);
        buffer.remove_range (0, (uint) count);
        return chunk;
    }

    public void write (uint8[] data) throws Error {
        if (use_base64) {
            send_frame (OP_TEXT, Base64.encode (data).data);
        } else {
            send_frame (OP_BINARY, data);
        }
    }

    public void close () {
        if (closed) {
            return;
        }
        try {
            // 1000, normal closure.
            send_frame (OP_CLOSE, { 0x03, 0xe8 });
        } catch (Error e) {
        }
        closed = true;
        // Wakes a read blocked on another thread; closing under it would
        // trip GIO's one-operation-at-a-time rule.
        cancellable.cancel ();
        try {
            connection.close ();
        } catch (Error e) {
            // A read still unwinding on another thread holds the stream;
            // the socket underneath can be shut regardless.
            if (socket != null) {
                try {
                    socket.close ();
                } catch (Error e2) {
                }
            }
        }
    }
}

}
