/* How the API says something went wrong.
 *
 * There is one error code per case, each carrying what the
 * caller needs to act on it: the HTTP status, the per-field errors Proxmox
 * returns, the partial ticket of a two-factor login, the certificate that is
 * not trusted yet. Vala errors carry a code and a message and nothing else,
 * so the rest travels beside the error: the thread that raised it records an
 * ApiErrorDetail, and the code that catches it -- on the same thread, as
 * every API call is synchronous -- reads it back with ApiErrorDetail.last().
 */

namespace Proxima {

public errordomain ApiError {
    /* Anything API-level: refused, malformed, unreachable. */
    FAILED,
    /* Credentials rejected, or a ticket that expired and could not renew. */
    AUTH,
    /* The first factor passed; a second is needed to finish. */
    TWO_FACTOR,
    /* No pin for this server and no public CA behind its certificate. Not a
     * failure so much as a question for the user -- see certs.vala. */
    CERT_UNTRUSTED,
    /* A pin exists and the server presented something else. Never resolved
     * without asking. */
    CERT_MISMATCH,
    /* Took longer than the client's timeout. */
    TIMEOUT,
}

public class ApiErrorDetail : Object {
    /* The HTTP status, or 0 when the request never got an answer. */
    public uint status { get; set; default = 0; }
    /* Proxmox's per-parameter errors, field -> message. */
    public JsonValue errors { get; set; default = JsonValue.new_object (); }
    /* TWO_FACTOR: the partial ticket to post back with the code. */
    public string partial_ticket { get; set; default = ""; }
    public string csrf { get; set; default = ""; }
    /* CERT_*: what could be read off the certificate, for the user. */
    public CertInfo? cert { get; set; default = null; }
    /* CERT_MISMATCH: the fingerprint that was pinned. */
    public string expected { get; set; default = ""; }

    private static Private slot = new Private (Object.unref);

    /* What the last ApiError raised on this thread carried. Never null: an
     * error raised without detail reads as an empty one. */
    public static ApiErrorDetail last () {
        var detail = (ApiErrorDetail?) slot.get ();
        return detail ?? new ApiErrorDetail ();
    }

    internal static void record (ApiErrorDetail detail) {
        slot.replace (detail.ref ());
    }
}

/* Raise helpers, so a throw and its detail cannot drift apart. */
namespace Fail {
    internal ApiError failed (string message, uint status = 0, JsonValue? errors = null) {
        var detail = new ApiErrorDetail ();
        detail.status = status;
        if (errors != null) {
            detail.errors = errors;
        }
        ApiErrorDetail.record (detail);
        return new ApiError.FAILED ("%s", message);
    }

    internal ApiError auth (string message, uint status = 0, JsonValue? errors = null) {
        var detail = new ApiErrorDetail ();
        detail.status = status;
        if (errors != null) {
            detail.errors = errors;
        }
        ApiErrorDetail.record (detail);
        return new ApiError.AUTH ("%s", message);
    }

    internal ApiError two_factor (string partial_ticket, string csrf) {
        var detail = new ApiErrorDetail ();
        detail.partial_ticket = partial_ticket;
        detail.csrf = csrf;
        ApiErrorDetail.record (detail);
        return new ApiError.TWO_FACTOR ("Two-factor code required");
    }

    internal ApiError untrusted (string host, uint16 port, CertInfo? info, string reason) {
        var detail = new ApiErrorDetail ();
        detail.cert = info;
        ApiErrorDetail.record (detail);
        var message = "the certificate for %s:%u is not trusted yet".printf (host, port);
        if (reason != "") {
            message += " (%s)".printf (reason);
        }
        return new ApiError.CERT_UNTRUSTED ("%s", message);
    }

    internal ApiError mismatch (string host, uint16 port, string expected, CertInfo? info) {
        var detail = new ApiErrorDetail ();
        detail.cert = info;
        detail.expected = expected;
        ApiErrorDetail.record (detail);
        return new ApiError.CERT_MISMATCH (
            "the certificate for %s:%u has changed since it was trusted", host, port);
    }

    internal ApiError timeout (string host) {
        ApiErrorDetail.record (new ApiErrorDetail ());
        return new ApiError.TIMEOUT ("timed out talking to %s", host);
    }
}

}
