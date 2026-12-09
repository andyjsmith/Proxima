/* proxima --check host[:port] [--user=root@pam]
 *
 * Logs in to one server from the command line and lists what it finds: a way
 * to try the API layer against a real cluster before the window exists. Goes
 * through the same certificate pinning as the window will. A new
 * certificate is shown and pinned only if you say so, into the same
 * settings the window uses.
 *
 * The password comes from PROXIMA_PASSWORD if it is set, otherwise from the
 * terminal (and is echoed -- this is a developer's tool, not a login screen).
 */

namespace Proxima.Check {

private string? ask (string prompt) {
    stdout.printf ("%s", prompt);
    stdout.flush ();
    var line = stdin.read_line ();
    return line != null ? line.strip () : null;
}

public int run (Config config, string target, string[] args) {
    string host;
    uint16 port;
    split_host (target, out host, out port);
    if (host == "") {
        stderr.printf ("no host given\n");
        return 2;
    }

    var user = "root@pam";
    foreach (unowned string arg in args) {
        if (arg.has_prefix ("--user=")) {
            user = arg.substring ("--user=".length);
        }
    }
    var username = user;
    var realm = "pam";
    int at = user.last_index_of_char ('@');
    if (at > 0) {
        username = user.substring (0, at);
        realm = user.substring (at + 1);
    }

    var password = Environment.get_variable ("PROXIMA_PASSWORD") ?? ask ("Password for %s@%s: ".printf (username, realm));
    if (password == null) {
        return 2;
    }

    var connection = new Connection (host, port, username, realm, password, false,
                                     Certs.pinned (config, host, port));
    string? otp = null;
    for (int attempt = 0; attempt < 3; attempt++) {
        try {
            connection.connect (null, otp);
            break;
        } catch (ApiError e) {
            var detail = ApiErrorDetail.last ();
            if (e is ApiError.CERT_UNTRUSTED && detail.cert != null) {
                var cert = detail.cert;
                print ("\n%s:%u presents a certificate this computer has not seen:\n", host, port);
                print ("  subject   %s\n  issuer    %s\n  expires   %s\n  SHA-256   %s\n\n",
                       cert.subject, cert.issuer, cert.not_after, cert.sha256);
                var answer = ask ("Trust it from now on? [y/N] ");
                if (answer == null || answer.down () != "y") {
                    return 1;
                }
                connection.api.trust (Certs.trust (config, host, port, cert));
                config.save ();
                continue;
            }
            if (e is ApiError.CERT_MISMATCH) {
                stderr.printf ("REFUSED: %s\n  pinned    %s\n  presented %s\n", e.message,
                               detail.expected, detail.cert != null ? detail.cert.sha256 : "?");
                return 1;
            }
            if (e is ApiError.TWO_FACTOR) {
                otp = ask ("Two-factor code: ");
                if (otp == null) {
                    return 1;
                }
                // The partial ticket stands in for the password from here on.
                connection.password = detail.partial_ticket;
                continue;
            }
            stderr.printf ("login failed: %s\n", e.message);
            return 1;
        }
    }
    if (!connection.connected) {
        return 1;
    }

    try {
        var version = connection.api.version ();
        print ("connected to %s -- Proxmox VE %s\n\n", connection.id, version.get_str ("version", "?"));
        var guests = connection.poll ();
        print ("nodes:\n");
        foreach (var node in connection.poll_nodes ()) {
            print ("  %-20s %-8s cpu %-14s mem %s\n", node.name, node.status, node.cpu_text (), node.memory_text ());
        }
        print ("\nguests (%d):\n", guests.length);
        foreach (var guest in guests) {
            print ("  %-6lld %-4s %-30s %-10s on %s\n", guest.vmid, guest.kind, guest.name, guest.status, guest.node);
        }
    } catch (ApiError e) {
        stderr.printf ("listing failed: %s\n", e.message);
        return 1;
    } finally {
        connection.disconnect ();
    }
    return 0;
}

}
