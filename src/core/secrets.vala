/* Storage for saved connection passwords.
 *
 * A saved connection reconnects at startup without prompting, so the password
 * has to be recoverable. What can be avoided is leaving it readable in a
 * plain JSON file.
 *
 * On Windows that is DPAPI (see secrets_platform.c). Everywhere else there is
 * no equivalent without a keyring library, so the value is only obfuscated
 * and is_secure() says so: the UI warns rather than implying a protection
 * that is not there.
 *
 * The stored form is 1.x's -- "dpapi:<base64>" or
 * "plain:<base64>" -- so passwords saved by either are read by both.
 */

namespace Proxima.Secrets {

[CCode (cname = "proxima_secrets_platform_available")]
private extern bool platform_available ();
[CCode (cname = "proxima_secrets_platform_protect")]
private extern Bytes? platform_protect ([CCode (array_length_type = "gsize")] uint8[] data);
[CCode (cname = "proxima_secrets_platform_unprotect")]
private extern Bytes? platform_unprotect ([CCode (array_length_type = "gsize")] uint8[] data);

/* Whether stored secrets are actually encrypted on this platform. */
public bool is_secure () {
    return platform_available ();
}

/* A password, as a string safe to put in the settings file. */
public string encode (string password) {
    if (password == "") {
        return "";
    }
    unowned uint8[] raw = password.data;
    if (platform_available ()) {
        var sealed = platform_protect (raw);
        if (sealed != null) {
            return "dpapi:" + Base64.encode (sealed.get_data ());
        }
        warning ("DPAPI unavailable; storing obfuscated");
    }
    return "plain:" + Base64.encode (raw);
}

/* A password stored by encode(), or "" if it cannot be recovered. */
public string decode (string stored) {
    if (stored == "") {
        return "";
    }
    int colon = stored.index_of_char (':');
    if (colon < 0) {
        return "";
    }
    var scheme = stored.substring (0, colon);
    var payload = stored.substring (colon + 1);
    uint8[] raw = Base64.decode (payload);

    if (scheme == "dpapi") {
        if (!platform_available ()) {
            return "";
        }
        var opened = platform_unprotect (raw);
        return opened != null ? text_of (opened.get_data ()) : "";
    }
    if (scheme == "plain") {
        return text_of (raw);
    }
    return "";
}

private string text_of (uint8[] raw) {
    var text = new StringBuilder ();
    text.append_len ((string) raw, raw.length);
    return text.str.validate () ? text.str : "";
}

}
