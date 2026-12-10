/* HTTPS to one Proxmox server, by hand.
 *
 * HTTP/1.1 written out over GIO's
 * TLS, which every GTK bundle already carries (glib-networking). One request
 * per connection, as urllib did: the API is polled every few seconds, not
 * hammered, and a connection that is never reused is a connection that can
 * never be found half-dead.
 *
 * How a certificate is judged is decided per client, two ways and no third:
 * against a fingerprint the user has already approved, or against the public
 * CAs. There is deliberately no way to skip the question. See certs.vala.
 */

namespace Proxima {

public class HttpResponse : Object {
    public uint status { get; construct; }
    public string reason { get; construct; }
    public Bytes body { get; construct; }
    private HashTable<string, string> headers;

    public HttpResponse (uint status, string reason, HashTable<string, string> headers, Bytes body) {
        Object (status: status, reason: reason, body: body);
        this.headers = headers;
    }

    /* A header by case-insensitive name, or null. */
    public string? header (string name) {
        return headers.lookup (name.down ());
    }

    public string body_text () {
        unowned uint8[] raw = body.get_data ();
        var text = new StringBuilder.sized (raw.length + 1);
        text.append_len ((string) raw, raw.length);
        return text.str.make_valid ();
    }
}

public class HttpsClient : Object {
    public string host { get; construct; }
    public uint16 port { get; construct; }
    public uint timeout { get; set; default = 20; }
    /* The pinned SHA-256, or null to verify against the public CAs. */
    public string? pin { get; set; default = null; }

    public HttpsClient (string host, uint16 port) {
        Object (host: host, port: port);
    }

    /* host:port as it goes in a Host header or a URL: IPv6 in brackets. */
    public string authority () {
        var name = host.contains (":") ? "[%s]".printf (host) : host;
        return "%s:%u".printf (name, port);
    }

    /* A TLS stream to the server that has passed the certificate check.
     *
     * The pin is checked after the handshake and before a single byte of
     * request goes buf. accept-certificate is only asked when ordinary
     * validation fails, so with a pin it accepts everything and the
     * comparison afterwards is the real check -- a pinned certificate that
     * happens to chain to a public CA is still held to its pin. */
    public TlsClientConnection open () throws ApiError {
        var client = new SocketClient ();
        client.timeout = timeout;
        SocketConnection raw;
        try {
            raw = client.connect_to_host (host, port);
        } catch (Error e) {
            throw unreachable (e);
        }

        TlsClientConnection tls;
        TlsCertificate? refused = null;
        try {
            tls = TlsClientConnection.new (raw, new NetworkAddress (host, port));
        } catch (Error e) {
            // No TLS backend: a bundle without glib-networking's module.
            throw Fail.failed ("cannot reach %s: no TLS support (%s)".printf (host, e.message));
        }
        var pinned = pin;
        tls.accept_certificate.connect ((peer, errors) => {
            if (pinned != null) {
                return true;
            }
            refused = peer;
            return false;
        });

        try {
            tls.handshake ();
        } catch (Error e) {
            if (e is TlsError.BAD_CERTIFICATE && pinned == null) {
                // No pin yet and no public CA behind it -- which is what an
                // ordinary Proxmox install looks like. A question for the
                // user rather than a failure.
                CertInfo? presented = refused != null
                    ? CertInfo.from_certificate (refused, host, port)
                    : Certs.fetch (host, port, timeout);
                info ("%s:%u is not trusted yet: %s", host, port, e.message);
                throw Fail.untrusted (host, port, presented, e.message);
            }
            throw unreachable (e);
        }

        if (pinned != null) {
            var peer = tls.peer_certificate;
            var got = peer != null ? Certs.fingerprint_of (peer) : "";
            if (got != pinned) {
                try {
                    tls.close ();
                } catch (Error e) {
                }
                warning ("%s:%u presented a certificate that does not match its pin", host, port);
                throw Fail.mismatch (host, port, pinned,
                    peer != null ? CertInfo.from_certificate (peer, host, port) : null);
            }
        }
        return tls;
    }

    private ApiError unreachable (Error e) {
        if (e is IOError.TIMED_OUT) {
            return Fail.timeout (host);
        }
        return Fail.failed ("cannot reach %s: %s".printf (host, e.message));
    }

    /* One request and its whole response. Never raises for an HTTP status:
     * what a 4xx means is the caller's business. */
    public HttpResponse request (string method, string target, string[] headers = {},
                                 Bytes? body = null) throws ApiError {
        var tls = open ();
        try {
            var head = new StringBuilder ();
            head.append_printf ("%s %s HTTP/1.1\r\n", method, target);
            head.append_printf ("Host: %s\r\n", authority ());
            head.append ("Connection: close\r\n");
            head.append ("Accept-Encoding: identity\r\n");
            foreach (unowned string line in headers) {
                head.append (line);
                head.append ("\r\n");
            }
            if (body != null || method == "POST" || method == "PUT") {
                head.append_printf ("Content-Length: %zu\r\n", body != null ? body.get_size () : 0);
            }
            head.append ("\r\n");

            var output = tls.output_stream;
            output.write_all (head.str.data, null);
            if (body != null && body.get_size () > 0) {
                output.write_all (body.get_data (), null);
            }
            output.flush ();

            var response = read_response (new DataInputStream (tls.input_stream), method);
            tls.close ();
            return response;
        } catch (ApiError e) {
            throw e;
        } catch (Error e) {
            throw unreachable (e);
        }
    }

    /* A file sent as the body, streamed between a prefix and a suffix --
     * a multipart upload of an ISO is gigabytes, never held in memory.
     * 'progress' is told the bytes sent so far; returning false from it
     * cancels the upload. */
    public delegate bool UploadProgress (int64 sent, int64 total);

    public HttpResponse upload (string target, string[] headers, Bytes prefix, File file, Bytes suffix,
                                UploadProgress? progress = null) throws ApiError {
        int64 file_size;
        try {
            file_size = file.query_info (FileAttribute.STANDARD_SIZE, FileQueryInfoFlags.NONE).get_size ();
        } catch (Error e) {
            throw Fail.failed ("cannot read %s: %s".printf (file.get_parse_name (), e.message));
        }
        var total = (int64) prefix.get_size () + file_size + (int64) suffix.get_size ();
        var tls = open ();
        try {
            var head = new StringBuilder ();
            var crlf = "%c%c".printf (13, 10);
            head.append_printf ("POST %s HTTP/1.1%s", target, crlf);
            head.append_printf ("Host: %s%s", authority (), crlf);
            head.append ("Connection: close" + crlf);
            head.append ("Accept-Encoding: identity" + crlf);
            foreach (unowned string line in headers) {
                head.append (line);
                head.append (crlf);
            }
            head.append_printf ("Content-Length: %lld%s%s", total, crlf, crlf);
            var output = tls.output_stream;
            output.write_all (head.str.data, null);
            output.write_all (prefix.get_data (), null);
            int64 sent = prefix.get_size ();
            var input = file.read ();
            var buffer = new uint8[1 << 20];
            while (true) {
                var read = input.read (buffer);
                if (read <= 0) {
                    break;
                }
                output.write_all (buffer[0:read], null);
                sent += read;
                if (progress != null && !progress (sent, total)) {
                    input.close ();
                    tls.close ();
                    throw Fail.failed ("upload cancelled");
                }
            }
            input.close ();
            output.write_all (suffix.get_data (), null);
            output.flush ();
            if (progress != null) {
                progress (total, total);
            }
            // The server writes the file out before it answers; a big one
            // can take longer than the ordinary timeout to be acknowledged.
            var response = read_response (new DataInputStream (tls.input_stream), "POST");
            tls.close ();
            return response;
        } catch (ApiError e) {
            throw e;
        } catch (Error e) {
            throw unreachable (e);
        }
    }

    /* Status line, headers, then the body by whichever framing the server
     * chose. Shared with the websocket handshake, which stops after the
     * headers. */
    public static HttpResponse read_head (DataInputStream input) throws Error {
        input.newline_type = DataStreamNewlineType.CR_LF;
        var status_line = input.read_line_utf8 ();
        if (status_line == null) {
            throw new IOError.CONNECTION_CLOSED ("the server closed the connection without answering");
        }
        // HTTP/1.1 200 OK
        var parts = status_line.split (" ", 3);
        uint64 status = 0;
        if (parts.length < 2 || !parts[0].has_prefix ("HTTP/") || !uint64.try_parse (parts[1], out status, null, 10)) {
            throw new IOError.INVALID_DATA ("not an HTTP response: %s", status_line);
        }
        var reason = parts.length > 2 ? parts[2] : "";

        var headers = new HashTable<string, string> (str_hash, str_equal);
        while (true) {
            var line = input.read_line_utf8 ();
            if (line == null || line == "") {
                break;
            }
            int colon = line.index_of_char (':');
            if (colon <= 0) {
                continue;
            }
            var name = line.substring (0, colon).strip ().down ();
            var value = line.substring (colon + 1).strip ();
            var existing = headers.lookup (name);
            headers.insert (name, existing != null ? existing + ", " + value : value);
        }
        return new HttpResponse ((uint) status, reason, headers, new Bytes ({}));
    }

    private static HttpResponse read_response (DataInputStream input, string method) throws Error {
        var head = read_head (input);
        var body = new ByteArray ();

        bool bodiless = method == "HEAD" || head.status == 204 || head.status == 304
            || (head.status >= 100 && head.status < 200);
        var encoding = (head.header ("transfer-encoding") ?? "").down ();
        var length_text = head.header ("content-length");

        if (bodiless) {
            // nothing follows
        } else if ("chunked" in encoding) {
            while (true) {
                var size_line = input.read_line_utf8 ();
                if (size_line == null) {
                    throw new IOError.CONNECTION_CLOSED ("the response ended inside a chunk");
                }
                // Chunk extensions after ';' are allowed and meaningless here.
                var size_text = size_line.split (";", 2)[0].strip ();
                uint64 size;
                if (!uint64.try_parse (size_text, out size, null, 16)) {
                    throw new IOError.INVALID_DATA ("bad chunk size: %s", size_line);
                }
                if (size == 0) {
                    // Trailers, then the blank line that ends them.
                    string? trailer;
                    while ((trailer = input.read_line_utf8 ()) != null && trailer != "") {
                    }
                    break;
                }
                read_exactly (input, body, (size_t) size);
                input.read_line_utf8 (); // the CRLF after the data
            }
        } else if (length_text != null) {
            uint64 length;
            if (!uint64.try_parse (length_text, out length, null, 10)) {
                throw new IOError.INVALID_DATA ("bad Content-Length: %s", length_text);
            }
            read_exactly (input, body, (size_t) length);
        } else {
            // No framing at all: the body is everything until the server
            // hangs up, which Connection: close makes it do.
            var buffer = new uint8[16384];
            ssize_t got;
            while ((got = input.read (buffer)) > 0) {
                body.append (buffer[0:got]);
            }
        }

        // Rebuilt with the body; the headers are not needed twice.
        var headers = new HashTable<string, string> (str_hash, str_equal);
        foreach (unowned string name in new string[] { "content-type", "transfer-encoding", "content-length" }) {
            var value = head.header (name);
            if (value != null) {
                headers.insert (name, value);
            }
        }
        return new HttpResponse (head.status, head.reason, headers, ByteArray.free_to_bytes (body));
    }

    private static void read_exactly (InputStream input, ByteArray into, size_t length) throws Error {
        var buffer = new uint8[16384];
        while (length > 0) {
            var want = length < buffer.length ? length : buffer.length;
            var got = input.read (buffer[0:want]);
            if (got <= 0) {
                throw new IOError.CONNECTION_CLOSED ("the response ended early");
            }
            into.append (buffer[0:got]);
            length -= got;
        }
    }
}

/* application/x-www-form-urlencoded, in the order given, the way
 * urllib.parse.urlencode builds it. */
public class FormData : Object {
    private GenericArray<string> names = new GenericArray<string> ();
    private GenericArray<string> values = new GenericArray<string> ();

    public FormData add (string name, string value) {
        names.add (name);
        values.add (value);
        return this;
    }

    public FormData add_int (string name, int64 value) {
        return add (name, value.to_string ());
    }

    public bool is_empty () {
        return names.length == 0;
    }

    public uint length { get { return names.length; } }

    public string name_at (uint index) {
        return names[index];
    }

    public string value_at (uint index) {
        return values[index];
    }

    public string encode () {
        var buf = new StringBuilder ();
        for (uint i = 0; i < names.length; i++) {
            if (i > 0) {
                buf.append_c ('&');
            }
            buf.append (quote_plus (names[i]));
            buf.append_c ('=');
            buf.append (quote_plus (values[i]));
        }
        return buf.str;
    }

    /* quote_plus: everything but unreserved characters escaped, and spaces
     * as '+'. */
    public static string quote_plus (string value) {
        return Uri.escape_string (value, null, true).replace ("%20", "+");
    }
}

/* urllib.parse.quote with its default safe='/': for a path segment such as
 * a UPID, whose colons are escaped. */
public string quote_path (string value) {
    return Uri.escape_string (value, "/", true);
}

}
