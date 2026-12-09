/* The websocket client against a small server on localhost. Plain TCP: the
 * TLS underneath is HttpsClient's and is tested with the API client. */

using Proxima;

const string GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

/* The far side of one connection: the handshake, then frames. */
public class WsServer : Object {
    public SocketConnection connection;
    public DataInputStream input;
    public OutputStream output;
    public string request = "";

    private SocketListener listener = new SocketListener ();
    public uint16 port;

    public WsServer () throws Error {
        port = listener.add_any_inet_port (null);
    }

    /* Accepts one client and answers its upgrade. */
    public void accept (string? protocol = "binary", string? accept_override = null) throws Error {
        connection = listener.accept ();
        input = new DataInputStream (connection.input_stream);
        input.newline_type = DataStreamNewlineType.CR_LF;
        output = connection.output_stream;
        string key = "";
        var lines = new StringBuilder ();
        while (true) {
            var line = input.read_line ();
            if (line == null || line == "") {
                break;
            }
            lines.append (line).append ("\n");
            if (line.down ().has_prefix ("sec-websocket-key:")) {
                key = line.substring (line.index_of (":") + 1).strip ();
            }
        }
        request = lines.str;
        var checksum = new Checksum (ChecksumType.SHA1);
        checksum.update ((key + GUID).data, -1);
        var digest = new uint8[20];
        size_t length = 20;
        checksum.get_digest (digest, ref length);
        var reply = new StringBuilder ("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n");
        reply.append_printf ("Sec-WebSocket-Accept: %s\r\n", accept_override ?? Base64.encode (digest));
        if (protocol != null) {
            reply.append_printf ("Sec-WebSocket-Protocol: %s\r\n", protocol);
        }
        reply.append ("\r\n");
        output.write_all (reply.str.data, null);
    }

    /* A server frame: never masked. */
    public void send (uint8 opcode, uint8[] payload, bool final = true) throws Error {
        var frame = new ByteArray ();
        frame.append ({ (final ? 0x80 : 0) | opcode });
        if (payload.length < 126) {
            frame.append ({ (uint8) payload.length });
        } else {
            frame.append ({ 126, (uint8) (payload.length >> 8), (uint8) payload.length });
        }
        frame.append (payload);
        output.write_all (frame.data, null);
    }

    /* A client frame, unmasked for the test to read. */
    public uint8[] receive (out uint8 opcode, out bool was_masked) throws Error {
        var header = new uint8[2];
        size_t got;
        input.read_all (header, out got);
        opcode = header[0] & 0x0f;
        was_masked = (header[1] & 0x80) != 0;
        size_t length = header[1] & 0x7f;
        if (length == 126) {
            var extended = new uint8[2];
            input.read_all (extended, out got);
            length = (extended[0] << 8) | extended[1];
        }
        var mask = new uint8[4];
        if (was_masked) {
            input.read_all (mask, out got);
        }
        var payload = new uint8[length];
        if (length > 0) {
            input.read_all (payload, out got);
        }
        for (size_t i = 0; i < length; i++) {
            payload[i] ^= mask[i % 4];
        }
        return payload;
    }
}

/* Connects a client to a fresh server, with the server's side run by
 * `script` on a thread of its own. */
public delegate void Script (WsServer server) throws Error;

public class Pair : Object {
    public WsServer server;
    public WebSocketStream client;
    public Error? server_error = null;
    private Thread<bool> thread;
    private unowned Script script;
    private string? protocol;
    private string? accept_override;

    public Pair (Script script, string? protocol = "binary", string? accept_override = null) throws Error {
        server = new WsServer ();
        this.script = script;
        this.protocol = protocol;
        this.accept_override = accept_override;
        thread = new Thread<bool> ("ws-server", run);
        var socket_client = new SocketClient ();
        var connection = socket_client.connect_to_host ("127.0.0.1", server.port);
        client = new WebSocketStream.over (connection, "127.0.0.1:%u".printf (server.port),
                                           "/api2/json/vncwebsocket?port=5900", { "Cookie: PVEAuthCookie=abc" });
    }

    private bool run () {
        try {
            server.accept (protocol, accept_override);
            script (server);
        } catch (Error e) {
            server_error = e;
        }
        return true;
    }

    public void finish () {
        thread.join ();
        if (server_error != null) {
            error ("server: %s", server_error.message);
        }
    }
}

string text_of (Bytes bytes) {
    return Wire.text (bytes.get_data ());
}

void test_the_handshake_carries_the_path_and_headers () {
    try {
        var pair = new Pair ((server) => {});
        pair.finish ();
        var request = pair.server.request;
        assert (request.has_prefix ("GET /api2/json/vncwebsocket?port=5900 HTTP/1.1\n"));
        assert ("Cookie: PVEAuthCookie=abc\n" in request);
        assert ("Sec-WebSocket-Protocol: binary\n" in request);
        assert ("Sec-WebSocket-Version: 13\n" in request);
        pair.client.close ();
    } catch (Error e) {
        error ("%s", e.message);
    }
}

void test_a_wrong_accept_token_is_refused () {
    try {
        new Pair ((server) => {}, "binary", "bm90IHRoZSB0b2tlbg==");
        assert_not_reached ();
    } catch (Error e) {
        assert (e is StreamError.PROTOCOL);
    }
}

void test_fragments_are_put_back_together_and_pings_answered () {
    try {
        var pair = new Pair ((server) => {
            server.send (0x2, "hel".data, false);
            server.send (0x0, "lo".data, true);
            server.send (0x9, "are you there".data);
            server.send (0x2, "world".data);
            uint8 opcode;
            bool masked;
            var payload = server.receive (out opcode, out masked);
            assert (opcode == 0xA && masked);
            assert (Wire.text (payload) == "are you there");
        });
        assert (text_of (pair.client.read (5)) == "hello");
        assert (text_of (pair.client.read_some ()) == "world");
        pair.finish ();
        pair.client.close ();
    } catch (Error e) {
        error ("%s", e.message);
    }
}

void test_reads_take_exactly_what_was_asked_for () {
    try {
        var pair = new Pair ((server) => {
            server.send (0x2, "abcdef".data);
        });
        assert (text_of (pair.client.read (2)) == "ab");
        assert (text_of (pair.client.read_some (3)) == "cde");
        assert (text_of (pair.client.read_some ()) == "f");
        pair.finish ();
        pair.client.close ();
    } catch (Error e) {
        error ("%s", e.message);
    }
}

void test_client_frames_are_masked_and_long_ones_use_the_extended_length () {
    var long_payload = new uint8[300];
    for (int i = 0; i < long_payload.length; i++) {
        long_payload[i] = (uint8) i;
    }
    try {
        var pair = new Pair ((server) => {
            uint8 opcode;
            bool masked;
            var payload = server.receive (out opcode, out masked);
            assert (opcode == 0x2 && masked);
            assert (Wire.text (payload) == "short");
            payload = server.receive (out opcode, out masked);
            assert (masked && payload.length == 300);
            for (int i = 0; i < 300; i++) {
                assert (payload[i] == (uint8) i);
            }
        });
        pair.client.write ("short".data);
        pair.client.write (long_payload);
        pair.finish ();
        pair.client.close ();
    } catch (Error e) {
        error ("%s", e.message);
    }
}

void test_the_base64_subprotocol_is_decoded_and_encoded () {
    try {
        var pair = new Pair ((server) => {
            server.send (0x1, Base64.encode ("RFB 003.008\n".data).data);
            uint8 opcode;
            bool masked;
            var payload = server.receive (out opcode, out masked);
            assert (opcode == 0x1);
            assert (Wire.text (Base64.decode (Wire.text (payload))) == "RFB 003.008\n");
        }, "base64");
        assert (text_of (pair.client.read (12)) == "RFB 003.008\n");
        pair.client.write ("RFB 003.008\n".data);
        pair.finish ();
        pair.client.close ();
    } catch (Error e) {
        error ("%s", e.message);
    }
}

void test_a_close_frame_ends_the_stream () {
    try {
        var pair = new Pair ((server) => {
            server.send (0x8, { 0x03, 0xe8 });
        });
        try {
            pair.client.read_some ();
            assert_not_reached ();
        } catch (Error e) {
            assert (e is StreamError.CLOSED);
            assert ("closed" in Rfb.friendly_reason (e));
        }
        pair.finish ();
        pair.client.close ();
    } catch (Error e) {
        error ("%s", e.message);
    }
}

void test_close_wakes_a_read_blocked_on_another_thread () {
    try {
        var release = new Mailbox ();
        var pair = new Pair ((server) => {
            // Hold the connection open, silent, until the test is done.
            release.get (8000);
        });
        var client = pair.client;
        var outcome = new Mailbox ();
        var reader = new Thread<bool> ("reader", () => {
            try {
                client.read_some ();
                outcome.put ("data");
            } catch (Error e) {
                outcome.put ("error");
            }
            return true;
        });
        Thread.usleep (100000);
        client.close ();
        assert (outcome.get () == "error");
        reader.join ();
        release.put ("done");
        pair.finish ();
    } catch (Error e) {
        error ("%s", e.message);
    }
}

int main (string[] args) {
    Test.init (ref args);
    Log.set_always_fatal (LogLevelFlags.LEVEL_ERROR | LogLevelFlags.LEVEL_CRITICAL);
    Test.add_func ("/websocket/handshake", test_the_handshake_carries_the_path_and_headers);
    Test.add_func ("/websocket/wrong-accept", test_a_wrong_accept_token_is_refused);
    Test.add_func ("/websocket/fragments-and-ping", test_fragments_are_put_back_together_and_pings_answered);
    Test.add_func ("/websocket/exact-reads", test_reads_take_exactly_what_was_asked_for);
    Test.add_func ("/websocket/masked-and-long", test_client_frames_are_masked_and_long_ones_use_the_extended_length);
    Test.add_func ("/websocket/base64", test_the_base64_subprotocol_is_decoded_and_encoded);
    Test.add_func ("/websocket/close-frame", test_a_close_frame_ends_the_stream);
    Test.add_func ("/websocket/close-wakes-reader", test_close_wakes_a_read_blocked_on_another_thread);
    return Test.run ();
}
