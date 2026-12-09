/* Trust on first use for a server's TLS certificate.
 *
 * Proxmox installs with a certificate signed by the cluster's own CA, which no
 * public root knows about. Strict verification therefore fails on a healthy
 * server, and turning verification off means talking to anything that
 * answers on port 8006 -- a poor trade for a program carrying root
 * credentials.
 *
 * So this is the trade browsers and ssh settled on. The first time a server
 * is seen its certificate is shown with its fingerprint and the user decides
 * once. The fingerprint is then pinned and checked instead of a CA. A server
 * whose certificate changes stops the client and says so.
 *
 *   * Under a pin the hostname is not checked: Proxmox certificates often do
 *     not name the address you reach them on, and the fingerprint *is* the
 *     identity.
 *   * A pin only replaces CA verification. A certificate that chains to a
 *     public root is never pinned, so it keeps verifying when renewed.
 */

namespace Proxima {

public class CertInfo : Object {
    public string host { get; set; default = ""; }
    public uint16 port { get; set; default = 0; }
    public string sha256 { get; set; default = ""; }
    public string subject { get; set; default = ""; }
    public string issuer { get; set; default = ""; }
    public string not_before { get; set; default = ""; }
    public string not_after { get; set; default = ""; }

    /* Everything the trust dialog shows, read off a certificate. */
    public static CertInfo from_certificate (TlsCertificate cert, string host, uint16 port) {
        var info = new CertInfo ();
        info.host = host;
        info.port = port;
        info.sha256 = Certs.fingerprint_of (cert);
        info.subject = cert.subject_name ?? "";
        info.issuer = cert.issuer_name ?? "";
        info.not_before = Certs.cert_time (cert.not_valid_before);
        info.not_after = Certs.cert_time (cert.not_valid_after);
        return info;
    }
}

namespace Certs {

/* Where the pins live in the config. */
public const string STORE = "trusted_certs";

public string store_key (string host, uint port) {
    return "%s:%u".printf (host, port);
}

/* SHA-256 of a DER certificate, as colon-separated uppercase hex: what
 * `openssl x509 -fingerprint -sha256` prints and what the Proxmox web UI
 * shows under Certificates, so the two compare by eye. */
public string fingerprint (uint8[] der) {
    var digest = Checksum.compute_for_data (ChecksumType.SHA256, der).up ();
    var buf = new StringBuilder ();
    for (int i = 0; i < digest.length; i += 2) {
        if (i > 0) {
            buf.append_c (':');
        }
        buf.append (digest.substring (i, 2));
    }
    return buf.str;
}

public string fingerprint_of (TlsCertificate cert) {
    ByteArray der = cert.certificate;
    return fingerprint (der.data);
}

/* The way Proxima 1.x printed validity dates, which is what is
 * already stored in the pins: "Jun  1 12:00:00 2030 GMT". */
internal string cert_time (DateTime? time) {
    if (time == null) {
        return "";
    }
    return time.to_utc ().format ("%b %e %H:%M:%S %Y GMT");
}

/* The certificate a server presents, without judging it. null if the server
 * could not be reached at all. */
public CertInfo? fetch (string host, uint16 port, uint timeout = 10) {
    var client = new SocketClient ();
    client.timeout = timeout;
    TlsCertificate? seen = null;
    try {
        var connection = client.connect_to_host (host, port);
        var tls = TlsClientConnection.new (connection, new NetworkAddress (host, port));
        tls.accept_certificate.connect ((peer, errors) => {
            seen = peer;
            return true;
        });
        tls.handshake ();
        seen = seen ?? tls.peer_certificate;
        tls.close ();
    } catch (Error e) {
        warning ("could not fetch the certificate for %s:%u: %s", host, port, e.message);
        if (seen == null) {
            return null;
        }
    }
    if (seen == null) {
        return null;
    }
    return CertInfo.from_certificate (seen, host, port);
}

// -- the pin store ------------------------------------------------------
//
// Plain functions over the config, like the rest of the settings: the store
// is small, read on every connect, and shared with Proxima 1.x.

/* The fingerprint trusted for a server, or null. */
public string? pinned (Config config, string host, uint port) {
    var store = config.get (STORE);
    if (store == null || !store.is_object) {
        return null;
    }
    var entry = store.get (store_key (host, port));
    if (entry == null) {
        return null;
    }
    if (entry.is_object) {
        var sha = entry.get_str ("sha256");
        return sha != "" ? sha : null;
    }
    // A bare string is what a hand-edited config would have.
    var bare = entry.as_string ("");
    return bare != "" ? bare : null;
}

/* Pin a certificate. Returns the fingerprint that was stored. */
public string trust (Config config, string host, uint port, CertInfo cert) {
    var store = config.get_object (STORE);
    var entry = JsonValue.new_object ();
    entry.set ("sha256", JsonValue.from_string (cert.sha256));
    entry.set ("subject", JsonValue.from_string (cert.subject));
    entry.set ("issuer", JsonValue.from_string (cert.issuer));
    entry.set ("not_after", JsonValue.from_string (cert.not_after));
    entry.set ("trusted", JsonValue.from_string (
        new DateTime.now_local ().format ("%Y-%m-%d %H:%M:%S")));
    store.set (store_key (host, port), entry);
    info ("pinned the certificate for %s:%u (%s)", host, port, cert.sha256);
    return cert.sha256;
}

/* Drop a pin, so the next connection asks again. */
public bool forget (Config config, string host, uint port) {
    var store = config.get (STORE);
    if (store == null || !store.remove (store_key (host, port))) {
        return false;
    }
    info ("forgot the pinned certificate for %s:%u", host, port);
    return true;
}

}

}
