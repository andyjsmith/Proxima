/* The API client and trust on first use, against a real TLS server.
 *
 * Stubbing TLS would test the stubs. These tests
 * make self-signed certificates with openssl, serve HTTPS on a loopback port
 * with GIO's own TLS server, and drive the client against it. Every test
 * that needs a certificate skips rather than fails without openssl.
 */

using Proxima;

// -- certificates ------------------------------------------------------

string? cert_dir = null;

/* A self-signed certificate, the way a Proxmox node's own CA looks. Returns
 * the path of the PEM holding both key and certificate, or null. */
string? make_certificate (string common_name) {
    var openssl = Environment.get_variable ("OPENSSL");
    if (openssl == null || openssl == "") {
        return null;
    }
    if (cert_dir == null) {
        try {
            cert_dir = DirUtils.make_tmp ("proxima-certs-XXXXXX");
        } catch (FileError e) {
            return null;
        }
    }
    var key = Path.build_filename (cert_dir, common_name + ".key");
    var crt = Path.build_filename (cert_dir, common_name + ".crt");
    var both = Path.build_filename (cert_dir, common_name + ".pem");
    if (FileUtils.test (both, FileTest.EXISTS)) {
        return both;
    }
    try {
        int status;
        Process.spawn_sync (null, {
            openssl, "req", "-x509", "-newkey", "rsa:2048", "-keyout", key, "-out", crt,
            "-days", "1", "-nodes", "-subj", "/CN=" + common_name
        }, null, SpawnFlags.STDOUT_TO_DEV_NULL | SpawnFlags.STDERR_TO_DEV_NULL, null, null, null, out status);
        string key_text, crt_text;
        FileUtils.get_contents (key, out key_text);
        FileUtils.get_contents (crt, out crt_text);
        FileUtils.set_contents (both, crt_text + key_text);
        return both;
    } catch (Error e) {
        return null;
    }
}

string? need_certificate (string common_name) {
    var path = make_certificate (common_name);
    if (path == null) {
        Test.skip ("no openssl to build a test certificate");
    }
    return path;
}

// -- a server ----------------------------------------------------------

public class Reply : Object {
    public uint status;
    public string body;
    public bool chunked;

    public Reply (uint status, string body, bool chunked = false) {
        this.status = status;
        this.body = body;
        this.chunked = chunked;
    }
}

public class Request : Object {
    public string method;
    public string target;
    public HashTable<string, string> headers = new HashTable<string, string> (str_hash, str_equal);
    public string body = "";
}

/* HTTPS on a loopback port. Routes are "METHOD /path" without the query;
 * each holds replies that are used in turn, the last one repeating. Anything
 * unrouted gets 501, like a bare HTTP server. */
public class FakeServer : Object {
    public uint16 port;
    private SocketListener listener = new SocketListener ();
    private Cancellable stopping = new Cancellable ();
    private TlsCertificate cert;
    private Thread<bool>? thread;
    private Mutex mutex;
    private HashTable<string, GenericArray<Reply>> routes =
        new HashTable<string, GenericArray<Reply>> (str_hash, str_equal);
    private GenericArray<Request> seen = new GenericArray<Request> ();

    public FakeServer (string pem) throws Error {
        cert = new TlsCertificate.from_file (pem);
        port = listener.add_any_inet_port (null);
        thread = new Thread<bool> ("fake-pve", serve);
    }

    public void route (string key, Reply reply) {
        mutex.lock ();
        var list = routes.lookup (key);
        if (list == null) {
            list = new GenericArray<Reply> ();
            routes.insert (key, list);
        }
        list.add (reply);
        mutex.unlock ();
    }

    public Request[] requests () {
        mutex.lock ();
        Request[] copy = {};
        foreach (var request in seen.data) {
            copy += request;
        }
        mutex.unlock ();
        return copy;
    }

    public void stop () {
        if (thread == null) {
            return;
        }
        stopping.cancel ();
        listener.close ();
        thread.join ();
        thread = null;
    }

    private bool serve () {
        while (!stopping.is_cancelled ()) {
            SocketConnection connection;
            try {
                connection = listener.accept (null, stopping);
            } catch (Error e) {
                break;
            }
            try {
                handle (connection);
            } catch (Error e) {
                // A client that refused the certificate hangs up mid-handshake.
            }
        }
        return true;
    }

    private void handle (SocketConnection connection) throws Error {
        var tls = TlsServerConnection.new (connection, cert);
        tls.handshake ();
        var input = new DataInputStream (tls.input_stream);
        input.newline_type = DataStreamNewlineType.CR_LF;

        var request = new Request ();
        var first = input.read_line_utf8 ();
        if (first == null) {
            return; // a handshake and nothing else: Certs.fetch looking
        }
        var parts = first.split (" ");
        request.method = parts[0];
        request.target = parts[1];
        string? line;
        while ((line = input.read_line_utf8 ()) != null && line != "") {
            int colon = line.index_of_char (':');
            request.headers.insert (line.substring (0, colon).down (), line.substring (colon + 1).strip ());
        }
        var length = request.headers.lookup ("content-length");
        if (length != null && int.parse (length) > 0) {
            var buffer = new uint8[int.parse (length)];
            size_t got;
            input.read_all (buffer, out got);
            var text = new StringBuilder ();
            text.append_len ((string) buffer, (ssize_t) got);
            request.body = text.str;
        }

        var key = "%s %s".printf (request.method, request.target.split ("?")[0]);
        mutex.lock ();
        seen.add (request);
        Reply reply = new Reply (501, "");
        var list = routes.lookup (key);
        if (list != null && list.length > 0) {
            reply = list[0];
            if (list.length > 1) {
                list.remove_index (0);
            }
        }
        mutex.unlock ();

        var buf = new StringBuilder ();
        buf.append_printf ("HTTP/1.1 %u Whatever\r\nContent-Type: application/json\r\n", reply.status);
        if (reply.chunked) {
            buf.append ("Transfer-Encoding: chunked\r\n\r\n");
            // Split mid-way, to prove the chunks are joined.
            var half = reply.body.length / 2;
            foreach (var piece in new string[] { reply.body.substring (0, half), reply.body.substring (half) }) {
                buf.append_printf ("%x;ext=1\r\n%s\r\n", piece.length, piece);
            }
            buf.append ("0\r\n\r\n");
        } else {
            buf.append_printf ("Content-Length: %d\r\n\r\n%s", reply.body.length, reply.body);
        }
        tls.output_stream.write_all (buf.str.data, null);
        tls.close ();
    }
}

ProxmoxApi api_for (FakeServer server, string? fingerprint = null) {
    return new ProxmoxApi ("127.0.0.1", server.port, 10, fingerprint);
}

/* The smallest request there is. TLS is what is under test. */
ApiError? reach (ProxmoxApi api) {
    try {
        api.restore_ticket ("root@pam", "PVE:test", null);
        return null;
    } catch (ApiError e) {
        return e;
    }
}

// -- fingerprints -------------------------------------------------------

void test_the_fingerprint_is_the_one_openssl_prints () {
    var pem = need_certificate ("proxmox-one.invalid");
    if (pem == null) {
        return;
    }
    string output;
    try {
        Process.spawn_sync (null, { Environment.get_variable ("OPENSSL"), "x509", "-in", pem, "-noout",
                                    "-fingerprint", "-sha256" },
                            null, 0, null, out output, null, null);
        var expected = output.strip ().split ("=", 2)[1];
        var cert = new TlsCertificate.from_file (pem);
        assert_cmpstr (Certs.fingerprint_of (cert), CompareOperator.EQ, expected);
    } catch (Error e) {
        Test.skip ("openssl cannot read the certificate back");
    }
}

void test_fetch_reads_the_certificate_without_trusting_it () {
    var pem = need_certificate ("proxmox-one.invalid");
    if (pem == null) {
        return;
    }
    try {
        var server = new FakeServer (pem);
        var info = Certs.fetch ("127.0.0.1", server.port, 10);
        server.stop ();
        assert (info != null);
        assert (info.sha256.split (":").length == 32);
        // A self-signed certificate names itself twice.
        assert ("proxmox-one.invalid" in info.subject);
        assert_cmpstr (info.subject, CompareOperator.EQ, info.issuer);
        assert (info.not_after.has_suffix (" GMT"));
    } catch (Error e) {
        error ("%s", e.message);
    }
}

void test_fetch_of_something_that_is_not_there_returns_null () {
    var probe = new SocketListener ();
    uint16 closed = 0;
    try {
        closed = probe.add_any_inet_port (null);
    } catch (Error e) {
        assert_not_reached ();
    }
    probe.close ();
    assert (Certs.fetch ("127.0.0.1", closed, 2) == null);
}

// -- the flow -----------------------------------------------------------

void test_an_unknown_certificate_is_a_question_not_a_failure () {
    var pem = need_certificate ("proxmox-one.invalid");
    if (pem == null) {
        return;
    }
    try {
        var server = new FakeServer (pem);
        var refusal = reach (api_for (server));
        server.stop ();
        assert (refusal is ApiError.CERT_UNTRUSTED);
        var detail = ApiErrorDetail.last ();
        assert (detail.cert != null && detail.cert.sha256 != "");
        assert_cmpstr (detail.cert.host, CompareOperator.EQ, "127.0.0.1");
        assert (detail.cert.port == server.port);
    } catch (Error e) {
        error ("%s", e.message);
    }
}

void test_trusting_it_once_is_enough () {
    var pem = need_certificate ("proxmox-one.invalid");
    if (pem == null) {
        return;
    }
    try {
        var server = new FakeServer (pem);
        var config = new Config ();
        var api = api_for (server);
        assert (reach (api) is ApiError.CERT_UNTRUSTED);

        Certs.trust (config, "127.0.0.1", server.port, ApiErrorDetail.last ().cert);
        api.trust (Certs.pinned (config, "127.0.0.1", server.port));

        // Through TLS: 501 is an HTTP reply, so proof the handshake passed.
        var after = reach (api);
        assert (after is ApiError.FAILED);
        assert ("HTTP 501" in after.message);

        // A second client built from the stored pin needs no prompt at all.
        var again = reach (api_for (server, Certs.pinned (config, "127.0.0.1", server.port)));
        assert ("HTTP 501" in again.message);
        server.stop ();
    } catch (Error e) {
        error ("%s", e.message);
    }
}

void test_a_changed_certificate_stops_everything () {
    // The case the whole arrangement exists to catch: a different server on
    // the same address must not collect a credential.
    var first = need_certificate ("proxmox-one.invalid");
    var second = need_certificate ("proxmox-two.invalid");
    if (first == null || second == null) {
        return;
    }
    try {
        var server = new FakeServer (first);
        var config = new Config ();
        Certs.trust (config, "127.0.0.1", server.port, Certs.fetch ("127.0.0.1", server.port));
        var pin = Certs.pinned (config, "127.0.0.1", server.port);
        server.stop ();

        var impostor = new FakeServer (second);
        var refusal = reach (api_for (impostor, pin));
        assert (refusal is ApiError.CERT_MISMATCH);
        assert ("changed" in refusal.message);
        assert_cmpstr (ApiErrorDetail.last ().expected, CompareOperator.EQ, pin);
        // And nothing was sent: the impostor never saw a request.
        assert (impostor.requests ().length == 0);
        impostor.stop ();
    } catch (Error e) {
        error ("%s", e.message);
    }
}

void test_a_pin_beats_ca_verification_rather_than_adding_to_it () {
    // Not a public CA, and the name does not match 127.0.0.1: neither is a
    // reason to refuse a certificate the user already approved.
    var pem = need_certificate ("proxmox-one.invalid");
    if (pem == null) {
        return;
    }
    try {
        var server = new FakeServer (pem);
        var info = Certs.fetch ("127.0.0.1", server.port);
        var outcome = reach (api_for (server, info.sha256));
        server.stop ();
        assert ("HTTP 501" in outcome.message);
    } catch (Error e) {
        error ("%s", e.message);
    }
}

// -- the store ----------------------------------------------------------

CertInfo cert_with (string sha) {
    var info = new CertInfo ();
    info.sha256 = sha;
    info.subject = "CN=one";
    return info;
}

void test_pins_are_kept_per_host_and_port () {
    var config = new Config ();
    Certs.trust (config, "one.invalid", 8006, cert_with ("AA:BB"));
    Certs.trust (config, "one.invalid", 9006, cert_with ("CC:DD"));
    assert_cmpstr (Certs.pinned (config, "one.invalid", 8006), CompareOperator.EQ, "AA:BB");
    assert_cmpstr (Certs.pinned (config, "one.invalid", 9006), CompareOperator.EQ, "CC:DD");
    assert (Certs.pinned (config, "two.invalid", 8006) == null);
}

void test_forgetting_a_pin_asks_again_next_time () {
    var config = new Config ();
    Certs.trust (config, "one.invalid", 8006, cert_with ("AA:BB"));
    assert (Certs.forget (config, "one.invalid", 8006));
    assert (Certs.pinned (config, "one.invalid", 8006) == null);
    assert (!Certs.forget (config, "one.invalid", 8006));
}

void test_a_pin_survives_being_saved_and_read_back () {
    var config = new Config ();
    Certs.trust (config, "one.invalid", 8006, cert_with ("AA:BB"));
    assert (config.save ());
    assert_cmpstr (Certs.pinned (Config.load (), "one.invalid", 8006), CompareOperator.EQ, "AA:BB");
}

void test_a_bare_string_pin_is_tolerated () {
    try {
        var config = new Config (JsonValue.parse ("{\"trusted_certs\": {\"h:8006\": \"AA\"}}"));
        assert_cmpstr (Certs.pinned (config, "h", 8006), CompareOperator.EQ, "AA");
    } catch (JsonError e) {
        assert_not_reached ();
    }
}

// -- talking to Proxmox --------------------------------------------------

FakeServer? trusted_server (out ProxmoxApi api) {
    api = null;
    var pem = need_certificate ("proxmox-one.invalid");
    if (pem == null) {
        return null;
    }
    try {
        var server = new FakeServer (pem);
        api = api_for (server, Certs.fetch ("127.0.0.1", server.port).sha256);
        return server;
    } catch (Error e) {
        error ("%s", e.message);
    }
}

void test_login_then_cookie_and_csrf () {
    ProxmoxApi api;
    var server = trusted_server (out api);
    if (server == null) {
        return;
    }
    server.route ("POST /api2/json/access/ticket", new Reply (200,
        """{"data":{"ticket":"PVE:root@pam:ABC","CSRFPreventionToken":"CSRF1","username":"root@pam"}}"""));
    server.route ("GET /api2/json/cluster/resources", new Reply (200,
        """{"data":[{"type":"qemu","vmid":100,"name":"a","node":"n"},{"type":"storage","id":"x"},{"type":"lxc","vmid":200,"name":"b","node":"n"}]}""",
        true));
    server.route ("POST /api2/json/nodes/n/qemu/100/status/start", new Reply (200, """{"data":"UPID:n:1:2:3:qmstart:100:root@pam:"}"""));
    try {
        assert_cmpstr (api.login ("root", "secret", "pam"), CompareOperator.EQ, "root@pam");
        var guests = api.guests ();
        assert (guests.length == 2);
        assert (guests[1].is_container);
        var upid = task_upid (api.power ("n", 100, "start"));
        assert (upid != null && upid.has_prefix ("UPID:"));
    } catch (ApiError e) {
        error ("%s", e.message);
    }
    server.stop ();

    var seen = server.requests ();
    assert (seen.length == 3);
    assert_cmpstr (seen[0].body, CompareOperator.EQ, "username=root%40pam&password=secret");
    assert (seen[0].headers.lookup ("cookie") == null);
    assert_cmpstr (seen[1].target, CompareOperator.EQ, "/api2/json/cluster/resources?type=vm");
    assert_cmpstr (seen[1].headers.lookup ("cookie"), CompareOperator.EQ, "PVEAuthCookie=PVE:root@pam:ABC");
    // Reads carry no CSRF token; writes must.
    assert (seen[1].headers.lookup ("csrfpreventiontoken") == null);
    assert_cmpstr (seen[2].headers.lookup ("csrfpreventiontoken"), CompareOperator.EQ, "CSRF1");
}

void test_two_factor_is_a_question () {
    ProxmoxApi api;
    var server = trusted_server (out api);
    if (server == null) {
        return;
    }
    server.route ("POST /api2/json/access/ticket", new Reply (200,
        """{"data":{"ticket":"PVE2FA!partial","CSRFPreventionToken":"C","NeedTFA":1}}"""));
    try {
        api.login ("root", "secret", "pam");
        assert_not_reached ();
    } catch (ApiError e) {
        assert (e is ApiError.TWO_FACTOR);
        assert_cmpstr (ApiErrorDetail.last ().partial_ticket, CompareOperator.EQ, "PVE2FA!partial");
    }
    assert (api.ticket == null);
    server.stop ();
}

void test_http_errors_say_what_went_wrong () {
    ProxmoxApi api;
    var server = trusted_server (out api);
    if (server == null) {
        return;
    }
    server.route ("GET /api2/json/version", new Reply (400,
        """{"message":"Parameter verification failed.","errors":{"name":"invalid format"}}"""));
    server.route ("GET /api2/json/version", new Reply (401, ""));
    try {
        api.restore_ticket ("root@pam", "PVE:x", null);
        assert_not_reached ();
    } catch (ApiError e) {
        assert (e is ApiError.FAILED);
        assert_cmpstr (e.message, CompareOperator.EQ, "HTTP 400: Parameter verification failed. name: invalid format");
        var detail = ApiErrorDetail.last ();
        assert (detail.status == 400);
        assert_cmpstr (detail.errors.get_str ("name"), CompareOperator.EQ, "invalid format");
    }
    try {
        api.restore_ticket ("root@pam", "PVE:x", null);
        assert_not_reached ();
    } catch (ApiError e) {
        assert (e is ApiError.AUTH);
        assert (ApiErrorDetail.last ().status == 401);
    }
    server.stop ();
}

void test_spice_proxy_falls_back_and_unescapes_the_ca () {
    ProxmoxApi api;
    var server = trusted_server (out api);
    if (server == null) {
        return;
    }
    var path = "POST /api2/json/nodes/n/qemu/100/spiceproxy";
    server.route ("GET /api2/json/version", new Reply (200, """{"data":{"version":"8.2"}}"""));
    server.route (path, new Reply (400, """{"errors":{"proxy":"bad"}}"""));
    server.route (path, new Reply (200, """{"data":{"proxy":"http://n:3128","ca":"-----BEGIN\\nX\\n-----END"}}"""));
    try {
        api.restore_ticket ("root@pam", "PVE:x", "C");
        var spice = api.spice_config ("n", 100);
        assert_cmpstr (spice.get_str ("ca"), CompareOperator.EQ, "-----BEGIN\nX\n-----END");
    } catch (ApiError e) {
        error ("%s", e.message);
    }
    server.stop ();
    var seen = server.requests ();
    assert_cmpstr (seen[1].body, CompareOperator.EQ, "proxy=127.0.0.1");
    assert_cmpstr (seen[2].body, CompareOperator.EQ, "");
}

void test_a_node_has_an_address_and_a_fingerprint () {
    ProxmoxApi api;
    var server = trusted_server (out api);
    if (server == null) {
        return;
    }
    server.route ("GET /api2/json/version", new Reply (200, "{\"data\":{}}"));
    server.route ("GET /api2/json/cluster/status", new Reply (200, """{"data":[{"type":"cluster","name":"one"},
        {"type":"node","name":"one","ip":"10.0.0.1","local":1},{"type":"node","name":"two","ip":"10.0.0.2","local":0}]}"""));
    server.route ("GET /api2/json/nodes/one/certificates/info", new Reply (200,
        """{"data":[{"filename":"pve-root-ca.pem","fingerprint":"00:11"},{"filename":"pve-ssl.pem","fingerprint":"AA:BB"}]}"""));
    server.route ("GET /api2/json/nodes/two/certificates/info", new Reply (200,
        """{"data":[{"filename":"pveproxy-ssl.pem","fingerprint":"CC:DD"},{"filename":"pve-ssl.pem","fingerprint":"AA:BB"}]}"""));
    try {
        api.restore_ticket ("root@pam", "PVE:x", null);
    } catch (ApiError e) {
        error ("%s", e.message);
    }
    // The node this client talks to is reached the way it already is.
    assert_cmpstr (api.node_address ("one"), CompareOperator.EQ, "127.0.0.1");
    assert_cmpstr (api.node_address ("two"), CompareOperator.EQ, "10.0.0.2");
    assert_cmpstr (api.node_address ("three"), CompareOperator.EQ, "three");
    assert_cmpstr (api.node_fingerprint ("one"), CompareOperator.EQ, "aabb");
    assert_cmpstr (api.node_fingerprint ("two"), CompareOperator.EQ, "ccdd");
    assert_cmpstr (api.node_fingerprint ("three"), CompareOperator.EQ, "");
    server.stop ();
}

void test_a_failed_task_brings_its_log () {
    ProxmoxApi api;
    var server = trusted_server (out api);
    if (server == null) {
        return;
    }
    var upid = "UPID:n:0001:0002:0003:qmstart:100:root@pam:";
    var base_path = "/api2/json/nodes/n/tasks/" + quote_path (upid);
    server.route ("GET /api2/json/version", new Reply (200, "{\"data\":{}}"));
    server.route ("GET " + base_path + "/status", new Reply (200, """{"data":{"status":"running"}}"""));
    server.route ("GET " + base_path + "/status", new Reply (200, """{"data":{"status":"stopped","exitstatus":"start failed"}}"""));
    server.route ("GET " + base_path + "/log", new Reply (200,
        """{"data":[{"n":1,"t":"one"},{"n":2,"t":""},{"n":3,"t":"Could not open disk"}]}"""));
    try {
        api.restore_ticket ("root@pam", "PVE:x", null);
        var outcome = api.wait_for_task ("n", upid, 10, 0.05);
        assert (!outcome.ok);
        assert_cmpstr (outcome.message (), CompareOperator.EQ, "start failed\n\none\nCould not open disk");
    } catch (ApiError e) {
        error ("%s", e.message);
    }
    server.stop ();
    // The colons in a UPID are escaped in the path.
    assert (!(":" in base_path.substring ("/api2/json/nodes/n/tasks/".length)));
}

int main (string[] args) {
    Test.init (ref args);
    // These tests trigger warnings on purpose (a broken file, a refused
    // certificate); only a critical is a failure.
    Log.set_always_fatal (LogLevelFlags.LEVEL_ERROR | LogLevelFlags.LEVEL_CRITICAL);
    Test.add_func ("/certs/the-fingerprint-is-the-one-openssl-prints", test_the_fingerprint_is_the_one_openssl_prints);
    Test.add_func ("/certs/fetch-reads-the-certificate-without-trusting-it", test_fetch_reads_the_certificate_without_trusting_it);
    Test.add_func ("/certs/fetch-of-something-that-is-not-there-returns-null", test_fetch_of_something_that_is_not_there_returns_null);
    Test.add_func ("/certs/an-unknown-certificate-is-a-question-not-a-failure", test_an_unknown_certificate_is_a_question_not_a_failure);
    Test.add_func ("/certs/trusting-it-once-is-enough", test_trusting_it_once_is_enough);
    Test.add_func ("/certs/a-changed-certificate-stops-everything", test_a_changed_certificate_stops_everything);
    Test.add_func ("/certs/a-pin-beats-ca-verification-rather-than-adding-to-it", test_a_pin_beats_ca_verification_rather_than_adding_to_it);
    Test.add_func ("/certs/pins-are-kept-per-host-and-port", test_pins_are_kept_per_host_and_port);
    Test.add_func ("/certs/forgetting-a-pin-asks-again-next-time", test_forgetting_a_pin_asks_again_next_time);
    Test.add_func ("/certs/a-pin-survives-being-saved-and-read-back", test_a_pin_survives_being_saved_and_read_back);
    Test.add_func ("/certs/a-bare-string-pin-is-tolerated", test_a_bare_string_pin_is_tolerated);
    Test.add_func ("/client/login-then-cookie-and-csrf", test_login_then_cookie_and_csrf);
    Test.add_func ("/client/two-factor-is-a-question", test_two_factor_is_a_question);
    Test.add_func ("/client/http-errors-say-what-went-wrong", test_http_errors_say_what_went_wrong);
    Test.add_func ("/client/spice-proxy-falls-back-and-unescapes-the-ca", test_spice_proxy_falls_back_and_unescapes_the_ca);
    Test.add_func ("/client/a-node-has-an-address-and-a-fingerprint", test_a_node_has_an_address_and_a_fingerprint);
    Test.add_func ("/client/a-failed-task-brings-its-log", test_a_failed_task_brings_its_log);
    return Test.run ();
}
