/* Proxmox VE API client.
 *
 * Authentication, which is not obvious from the docs:
 *
 *   * POST /access/ticket returns a ticket that goes in the PVEAuthCookie
 *     cookie. Reads need only that.
 *   * Every write (POST/PUT/DELETE) also needs the CSRFPreventionToken header
 *     from the same response.
 *   * Tickets last two hours and renew by posting the ticket back as the
 *     password, with no need to prompt again.
 *   * With TFA on, the first response carries NeedTFA=1 and a partial ticket
 *     beginning "PVE2FA!", which is posted back as the password with the OTP.
 *
 * Every call blocks. Call them off the main thread, as the UI
 * did; the mutex guards only the ticket, the one piece of shared state.
 */

namespace Proxima {

public const uint16 DEFAULT_PORT = 8006;
private const int64 TICKET_LIFETIME = 7200;  // what PVE grants
private const int64 RENEW_MARGIN = 900;      // renew with 15 minutes to spare

/* How a server-side task ended. 'status' is Proxmox's exitstatus line,
 * 'detail' the tail of the task log: empty on success, and on failure only
 * if the log could not be read. */
public class TaskOutcome : Object {
    public bool ok { get; construct; }
    public string status { get; construct; }
    public string detail { get; construct; }

    public TaskOutcome (bool ok, string status, string detail) {
        Object (ok: ok, status: status, detail: detail);
    }

    /* One string to show a person, headline first. */
    public string message () {
        if (ok) {
            return "";
        }
        return detail != "" ? "%s\n\n%s".printf (status, detail) : status;
    }
}

/* A UPID out of whatever a write returned, or null. A few endpoints do the
 * work inline and return null; there is nothing to follow then. */
public string? task_upid (JsonValue? value) {
    if (value == null || !value.is_string) {
        return null;
    }
    var text = value.as_string ();
    return text.has_prefix ("UPID:") ? text : null;
}

public class ProxmoxApi : Object {
    public string host { get; construct; }
    public uint16 port { get; construct; }
    public uint timeout { get; construct; }

    /* Whether this login may use the QEMU monitor. Starts optimistic and is
     * switched off for good the first time the server says the privilege is
     * missing, so a token without VM.Monitor costs one refused call rather
     * than one before every console. */
    public bool monitor_available { get; set; default = true; }

    private HttpsClient http;
    private Mutex ticket_lock;
    private string? _ticket = null;
    private string? _csrf = null;
    private int64 _issued = 0;     // monotonic microseconds
    private string? _username = null;
    private string? _password = null;  // kept only to renew after expiry

    public ProxmoxApi (string host, uint16 port = DEFAULT_PORT, uint timeout = 20, string? fingerprint = null) {
        Object (host: host, port: port, timeout: timeout);
        http = new HttpsClient (host, port);
        http.timeout = timeout;
        http.pin = (fingerprint != null && fingerprint != "") ? fingerprint : null;
    }

    // -- TLS -----------------------------------------------------------

    /* The pinned SHA-256, if this server has been trusted. It takes
     * precedence over CA verification. */
    public string? fingerprint {
        get { return http.pin; }
    }

    /* Pin a fingerprint and use it from the next request onwards. */
    public void trust (string? fingerprint) {
        http.pin = (fingerprint != null && fingerprint != "") ? fingerprint : null;
    }

    /* What this server is presenting, for the user to look at. */
    public CertInfo? certificate () {
        return Certs.fetch (host, port, timeout);
    }

    /* The same TLS checks, for the console websockets. */
    public HttpsClient transport () {
        return http;
    }

    // -- plumbing ------------------------------------------------------

    public string base_url {
        owned get { return "https://%s/api2/json".printf (http.authority ()); }
    }

    public string? username {
        get { return _username; }
    }

    public string? ticket {
        owned get {
            ticket_lock.lock ();
            var value = _ticket;
            ticket_lock.unlock ();
            return value;
        }
    }

    private JsonValue? request (string method, string path, FormData? data = null,
                                FormData? params = null, bool authed = true) throws ApiError {
        var target = "/api2/json" + path;
        if (params != null && !params.is_empty ()) {
            target += (path.contains ("?") ? "&" : "?") + params.encode ();
        }

        string[] headers = { "Accept: application/json", "User-Agent: proxima/0.1" };
        Bytes? body = null;
        if (data != null) {
            body = new Bytes (data.encode ().data);
            headers += "Content-Type: application/x-www-form-urlencoded";
        }
        if (authed) {
            ticket_lock.lock ();
            if (_ticket == null) {
                ticket_lock.unlock ();
                throw Fail.auth ("not logged in");
            }
            headers += "Cookie: PVEAuthCookie=" + _ticket;
            if (method != "GET" && _csrf != null) {
                headers += "CSRFPreventionToken: " + _csrf;
            }
            ticket_lock.unlock ();
        }

        // Every call, with how long it took: the record that says whether a
        // console that never opened was waiting on the server or never
        // asked it anything.
        var started = get_monotonic_time ();
        debug ("%s %s", method, path);
        HttpResponse response;
        try {
            response = http.request (method, target, headers, body);
        } catch (ApiError e) {
            var elapsed = (get_monotonic_time () - started) / 1e6;
            if (e is ApiError.TIMEOUT) {
                warning ("%s %s timed out after %.2fs", method, path, elapsed);
            } else if (e is ApiError.FAILED) {
                warning ("%s %s failed after %.2fs: %s", method, path, elapsed, e.message);
            }
            throw e;
        }
        var elapsed = (get_monotonic_time () - started) / 1e6;

        if (response.status >= 300) {
            var error = http_error (response);
            warning ("%s %s -> HTTP %u in %.2fs: %s", method, path, response.status, elapsed, error.message);
            throw error;
        }
        debug ("%s %s -> %u in %.2fs (%zu bytes)", method, path, response.status, elapsed,
               response.body.get_size ());

        if (response.body.get_size () == 0) {
            return null;
        }
        try {
            return JsonValue.parse_bytes (response.body);
        } catch (JsonError e) {
            warning ("%s %s: unreadable JSON: %s", method, path, e.message);
            throw Fail.failed ("server returned malformed JSON");
        }
    }

    private static ApiError http_error (HttpResponse response) {
        var detail = "";
        JsonValue errors = JsonValue.new_object ();
        try {
            var parsed = JsonValue.parse_bytes (response.body);
            errors = parsed.get_object ("errors");
            detail = parsed.get_str ("message");
            if (errors.length > 0) {
                string[] parts = {};
                foreach (unowned string key in errors.keys ()) {
                    parts += "%s: %s".printf (key, errors.get (key).as_string (""));
                }
                detail += " " + string.joinv ("; ", parts);
            }
        } catch (JsonError e) {
        }
        detail = (detail != "" ? detail : response.reason).strip ();

        if (response.status == 401 || response.status == 403) {
            return Fail.auth (detail != "" ? detail : "authentication failed", response.status, errors);
        }
        var message = "HTTP %u: %s".printf (response.status, detail);
        // rstrip(": ") of an empty detail
        while (message.has_suffix (" ") || message.has_suffix (":")) {
            message = message.substring (0, message.length - 1);
        }
        return Fail.failed (message, response.status, errors);
    }

    /* The 'data' member of a reply, which is where Proxmox puts the answer. */
    private static JsonValue? unwrap (JsonValue? result) {
        if (result == null) {
            return null;
        }
        if (result.is_object && result.has ("data")) {
            return result.get ("data");
        }
        return result;
    }

    public new JsonValue? get (string path, FormData? params = null) throws ApiError {
        ensure_ticket ();
        return unwrap (request ("GET", path, null, params));
    }

    public new JsonValue? post (string path, FormData? data = null) throws ApiError {
        ensure_ticket ();
        return unwrap (request ("POST", path, data ?? new FormData ()));
    }

    public new JsonValue? put (string path, FormData? data = null) throws ApiError {
        ensure_ticket ();
        return unwrap (request ("PUT", path, data ?? new FormData ()));
    }

    public new JsonValue? delete (string path) throws ApiError {
        ensure_ticket ();
        return unwrap (request ("DELETE", path));
    }

    /* A reply that should be an object, as one: `get(...) or {}`. */
    private static JsonValue object_or_empty (JsonValue? value) {
        return (value != null && value.is_object) ? value : JsonValue.new_object ();
    }

    private static JsonValue[] rows_of (JsonValue? value) {
        return value != null ? value.items () : new JsonValue[0];
    }

    // -- authentication ------------------------------------------------

    private static string qualified (string username, string? realm) {
        if (realm != null && realm != "" && !username.contains ("@")) {
            return "%s@%s".printf (username, realm);
        }
        return username;
    }

    /* Obtain a ticket. Raises TWO_FACTOR if a code is needed; the partial
     * ticket is in ApiErrorDetail.last(). */
    public string login (string username, string password, string? realm = null, string? otp = null) throws ApiError {
        var user = qualified (username, realm);
        var data = new FormData ().add ("username", user).add ("password", password);
        if (otp != null && otp != "") {
            data.add ("otp", otp);
        }

        var result = unwrap (request ("POST", "/access/ticket", data, null, false));
        if (result == null || result.get_str ("ticket") == "") {
            throw Fail.auth ("server accepted the request but returned no ticket");
        }
        var ticket = result.get_str ("ticket");
        var csrf = result.get_str ("CSRFPreventionToken");

        // A partial ticket means the first factor passed and PVE wants the
        // second. It is posted back as the password, not as the ticket.
        if (result.get_bool ("NeedTFA") || ticket.has_prefix ("PVE2FA!")) {
            throw Fail.two_factor (ticket, csrf);
        }

        ticket_lock.lock ();
        _ticket = ticket;
        _csrf = csrf != "" ? csrf : null;
        _issued = get_monotonic_time ();
        _username = result.get_str ("username", user);
        _password = password;
        var name = _username;
        ticket_lock.unlock ();
        return name;
    }

    /* Finish a two-factor login with the partial ticket. */
    public string login_tfa (string username, string partial_ticket, string code, string? realm = null) throws ApiError {
        return login (qualified (username, realm), partial_ticket, null, code);
    }

    /* Adopt a previously saved ticket without a password round trip. */
    public string restore_ticket (string username, string ticket, string? csrf) throws ApiError {
        ticket_lock.lock ();
        _username = username;
        _ticket = ticket;
        _csrf = csrf;
        _issued = get_monotonic_time ();
        _password = null;
        ticket_lock.unlock ();
        // Cheapest authenticated call there is; proves the ticket still lives.
        get ("/version");
        return username;
    }

    private void ensure_ticket () throws ApiError {
        ticket_lock.lock ();
        if (_ticket == null) {
            ticket_lock.unlock ();
            throw Fail.auth ("not logged in");
        }
        var age = (get_monotonic_time () - _issued) / 1000000;
        if (age < TICKET_LIFETIME - RENEW_MARGIN) {
            ticket_lock.unlock ();
            return;
        }
        var user = _username;
        string?[] secrets = { _ticket, _password };
        ticket_lock.unlock ();

        // Renewing with the ticket itself is the documented path and needs no
        // password; the password is the fallback, if we kept one.
        foreach (unowned string? secret in secrets) {
            if (secret == null || secret == "") {
                continue;
            }
            JsonValue? result;
            try {
                var data = new FormData ().add ("username", user ?? "").add ("password", secret);
                result = unwrap (request ("POST", "/access/ticket", data, null, false));
            } catch (ApiError e) {
                if (e is ApiError.CERT_MISMATCH || e is ApiError.CERT_UNTRUSTED) {
                    throw e;
                }
                continue;
            }
            if (result != null && result.get_str ("ticket") != "" && !result.get_bool ("NeedTFA")) {
                ticket_lock.lock ();
                _ticket = result.get_str ("ticket");
                var csrf = result.get_str ("CSRFPreventionToken");
                _csrf = csrf != "" ? csrf : null;
                _issued = get_monotonic_time ();
                ticket_lock.unlock ();
                return;
            }
        }
        throw Fail.auth ("session expired; please log in again");
    }

    public void logout () {
        ticket_lock.lock ();
        _ticket = null;
        _csrf = null;
        _password = null;
        ticket_lock.unlock ();
    }

    // -- inventory -----------------------------------------------------

    public JsonValue version () throws ApiError {
        return object_or_empty (get ("/version"));
    }

    public Node[] nodes () throws ApiError {
        Node[] result = {};
        foreach (var row in rows_of (get ("/nodes"))) {
            result += Node.from_api (row);
        }
        return result;
    }

    /* Every VM and container in the cluster in one call: /cluster/resources
     * is the only endpoint with live status for the whole cluster at once. */
    public Guest[] guests () throws ApiError {
        Guest[] result = {};
        var rows = get ("/cluster/resources", new FormData ().add ("type", "vm"));
        foreach (var row in rows_of (rows)) {
            var type = row.get_str ("type");
            if (type == "qemu" || type == "lxc") {
                result += Guest.from_api (row);
            }
        }
        return result;
    }

    /* Load, memory, versions: the per-node detail /cluster/resources lacks. */
    public JsonValue node_status (string node) throws ApiError {
        return object_or_empty (get ("/nodes/%s/status".printf (node)));
    }

    /* What Proxmox's own graphs offer, shortest first. */
    public const string[] RRD_TIMEFRAMES = { "hour", "day", "week", "month", "year" };

    /* The node's round-robin history, one row per sample. A gap is a missing
     * key, and nothing here fills it in: a graph that invents a zero draws a
     * cliff that never happened. */
    public JsonValue[] node_rrd (string node, string timeframe = "hour", string cf = "AVERAGE") throws ApiError {
        if (!(timeframe in RRD_TIMEFRAMES)) {
            throw Fail.failed ("unknown timeframe '%s'".printf (timeframe));
        }
        var rows = get ("/nodes/%s/rrddata".printf (node),
                        new FormData ().add ("timeframe", timeframe).add ("cf", cf));
        JsonValue[] result = {};
        foreach (var row in rows_of (rows)) {
            if (row.is_object) {
                result += row;
            }
        }
        return result;
    }

    public JsonValue guest_config (string node, int64 vmid, string kind = "qemu") throws ApiError {
        return object_or_empty (get ("/nodes/%s/%s/%lld/config".printf (node, kind, vmid)));
    }

    /* A VM has a 'name', a container a 'hostname'. PUT .../config merges, so
     * nothing else in the config is touched. */
    public JsonValue? rename_guest (string node, int64 vmid, string name, string kind = "qemu") throws ApiError {
        var field = kind == "lxc" ? "hostname" : "name";
        return put ("/nodes/%s/%s/%lld/config".printf (node, kind, vmid), new FormData ().add (field, name));
    }

    public JsonValue guest_status (string node, int64 vmid, string kind = "qemu") throws ApiError {
        return object_or_empty (get ("/nodes/%s/%s/%lld/status/current".printf (node, kind, vmid)));
    }

    /* Guest agent ping; null when the agent is not answering. */
    public JsonValue? guest_agent_info (string node, int64 vmid) {
        try {
            return get ("/nodes/%s/qemu/%lld/agent/get-osinfo".printf (node, vmid));
        } catch (ApiError e) {
            return null;
        }
    }

    public JsonValue[] guest_interfaces (string node, int64 vmid) {
        try {
            var result = get ("/nodes/%s/qemu/%lld/agent/network-get-interfaces".printf (node, vmid));
            if (result != null && result.is_object) {
                return result.get_array ("result").items ();
            }
        } catch (ApiError e) {
        }
        return {};
    }

    // -- cloning -------------------------------------------------------

    /* The lowest free VMID, as the web UI's clone dialog offers. */
    public int64 next_vmid () throws ApiError {
        var value = get ("/cluster/nextid");
        return value != null ? value.as_int (-1) : -1;
    }

    /* Storages on a node, optionally only those holding a content type --
     * 'images' for a VM clone, 'rootdir' for a container. */
    public JsonValue[] node_storages (string node, string? content = null) throws ApiError {
        FormData? params = content != null ? new FormData ().add ("content", content) : null;
        JsonValue[] result = {};
        foreach (var row in rows_of (get ("/nodes/%s/storage".printf (node), params))) {
            var active = row.get ("active");
            if (active == null || active.truthy ()) {
                result += row;
            }
        }
        return result;
    }

    /* Clone a guest or template. Returns the clone task's UPID reply.
     *
     * A linked clone (full=false) is instant and nearly free but can only be
     * made from a template and cannot move storage; Proxmox rejects
     * 'storage' unless the clone is full. */
    public JsonValue? clone_guest (string node, int64 vmid, int64 newid, string? name = null,
                                   string? target = null, bool full = false,
                                   string? storage = null, string kind = "qemu") throws ApiError {
        var data = new FormData ().add_int ("newid", newid);
        if (name != null && name != "") {
            data.add (kind == "lxc" ? "hostname" : "name", name);
        }
        if (target != null && target != "") {
            data.add ("target", target);
        }
        if (full) {
            data.add_int ("full", 1);
            if (storage != null && storage != "") {
                data.add ("storage", storage);
            }
        }
        return post ("/nodes/%s/%s/%lld/clone".printf (node, kind, vmid), data);
    }

    /* Destroy a guest and its disks. 'purge' also strips it from backup jobs
     * and HA resources -- without it a deleted guest leaves a backup job
     * failing nightly on a VMID that no longer exists. */
    public JsonValue? delete_guest (string node, int64 vmid, string kind = "qemu", bool purge = true,
                                    bool destroy_unreferenced = false) throws ApiError {
        var params = new FormData ();
        if (purge) {
            params.add_int ("purge", 1);
        }
        if (destroy_unreferenced) {
            params.add_int ("destroy-unreferenced-disks", 1);
        }
        var path = "/nodes/%s/%s/%lld".printf (node, kind, vmid);
        if (!params.is_empty ()) {
            path += "?" + params.encode ();
        }
        return delete (path);
    }

    // -- power ---------------------------------------------------------

    public const string[] POWER_ACTIONS = { "start", "shutdown", "stop", "reboot", "reset", "suspend", "resume" };

    public JsonValue? power (string node, int64 vmid, string action, string kind = "qemu") throws ApiError {
        if (!(action in POWER_ACTIONS)) {
            throw Fail.failed ("unknown power action '%s'".printf (action));
        }
        if (action == "reset" && kind != "qemu") {
            throw Fail.failed ("%s is not supported for %s guests".printf (action, kind));
        }
        return post ("/nodes/%s/%s/%lld/status/%s".printf (node, kind, vmid, action));
    }

    public JsonValue task_status (string node, string upid) throws ApiError {
        return object_or_empty (get ("/nodes/%s/tasks/%s/status".printf (node, quote_path (upid))));
    }

    /* Follow a server-side task to its end. Blocking.
     *
     * Proxmox answers a write with a UPID long before the work is done or
     * has failed, so a start it refuses looks from here exactly like one
     * still booting until the task is asked. A failure carries its reason
     * twice: the exitstatus line, and the log, which says what actually went
     * wrong. Both are collected. */
    public TaskOutcome wait_for_task (string node, string upid, double timeout = 600,
                                      double poll = 1.0, int log_lines = 6) throws ApiError {
        var deadline = get_monotonic_time () + (int64) (timeout * 1e6);
        JsonValue status;
        while (true) {
            status = task_status (node, upid);
            if (status.get_str ("status") != "running") {
                break;
            }
            if (get_monotonic_time () >= deadline) {
                return new TaskOutcome (false, "timeout",
                    "still running after %gs; see the task log".printf (timeout));
            }
            Thread.usleep ((ulong) (poll * 1e6));
        }

        var exit_status = status.get_str ("exitstatus");
        if (exit_status.up () == "OK") {
            return new TaskOutcome (true, exit_status, "");
        }
        var detail = "";
        try {
            string[] lines = {};
            foreach (unowned string line in task_log (node, upid)) {
                if (line.strip () != "") {
                    lines += line;
                }
            }
            int first = int.max (0, lines.length - log_lines);
            detail = string.joinv ("\n", lines[first:lines.length]);
        } catch (ApiError e) {
            info ("could not read the log of failed task %s: %s", upid, e.message);
        }
        return new TaskOutcome (false, exit_status != "" ? exit_status : "failed", detail);
    }

    /* Recent cluster-wide tasks, newest first. */
    public JsonValue[] cluster_tasks (int limit = 50) throws ApiError {
        var rows = rows_of (get ("/cluster/tasks"));
        return rows.length > limit ? rows[0:limit] : rows;
    }

    public string[] task_log (string node, string upid, int limit = 200) throws ApiError {
        var rows = get ("/nodes/%s/tasks/%s/log".printf (node, quote_path (upid)),
                        new FormData ().add_int ("limit", limit));
        string[] lines = {};
        foreach (var row in rows_of (rows)) {
            lines += row.get_str ("t");
        }
        return lines;
    }

    // -- snapshots -----------------------------------------------------

    /* Snapshots for a guest, newest first. Proxmox includes a synthetic
     * 'current' for the running state; it is never a rollback target, but
     * its 'parent' is the only thing that says which branch the guest is on,
     * so the snapshot tree asks for it. */
    public JsonValue[] snapshots (string node, int64 vmid, string kind = "qemu",
                                  bool include_current = false) throws ApiError {
        JsonValue[] rows = {};
        foreach (var row in rows_of (get ("/nodes/%s/%s/%lld/snapshot".printf (node, kind, vmid)))) {
            if (include_current || row.get_str ("name") != "current") {
                rows += row;
            }
        }
        // Stable, newest first, as Proxima has always listed them.
        for (int i = 1; i < rows.length; i++) {
            var current = rows[i];
            var time = current.get_int ("snaptime");
            int j = i - 1;
            while (j >= 0 && rows[j].get_int ("snaptime") < time) {
                rows[j + 1] = rows[j];
                j--;
            }
            rows[j + 1] = current;
        }
        return rows;
    }

    public JsonValue? create_snapshot (string node, int64 vmid, string name, string description = "",
                                       bool vmstate = false, string kind = "qemu") throws ApiError {
        var data = new FormData ().add ("snapname", name);
        if (description != "") {
            data.add ("description", description);
        }
        // Guest RAM only means anything for QEMU; containers reject it.
        if (vmstate && kind == "qemu") {
            data.add_int ("vmstate", 1);
        }
        return post ("/nodes/%s/%s/%lld/snapshot".printf (node, kind, vmid), data);
    }

    public JsonValue? rollback_snapshot (string node, int64 vmid, string name, string kind = "qemu") throws ApiError {
        return post ("/nodes/%s/%s/%lld/snapshot/%s/rollback".printf (node, kind, vmid, quote_path (name)));
    }

    public JsonValue? delete_snapshot (string node, int64 vmid, string name, string kind = "qemu") throws ApiError {
        return delete ("/nodes/%s/%s/%lld/snapshot/%s".printf (node, kind, vmid, quote_path (name)));
    }

    // -- notes ---------------------------------------------------------

    public string guest_notes (string node, int64 vmid, string kind = "qemu") throws ApiError {
        return guest_config (node, vmid, kind).get_str ("description");
    }

    /* Replace a guest's description; PUT merges, so only that changes. */
    public JsonValue? set_guest_notes (string node, int64 vmid, string text, string kind = "qemu") throws ApiError {
        return put ("/nodes/%s/%s/%lld/config".printf (node, kind, vmid),
                    new FormData ().add ("description", text));
    }

    // -- configuration -------------------------------------------------

    /* Change these config keys and only these. 'digest' is the checksum
     * that came with the config being edited: Proxmox refuses the write if
     * the guest changed since, which turns two people editing at once from a
     * silent overwrite into an error somebody can act on. */
    public JsonValue? set_guest_config (string node, int64 vmid, FormData? changes = null,
                                        string[]? delete_keys = null, string kind = "qemu",
                                        string? digest = null) throws ApiError {
        var data = changes ?? new FormData ();
        if (delete_keys != null && delete_keys.length > 0) {
            data.add ("delete", string.joinv (",", delete_keys));
        }
        if (digest != null && digest != "") {
            data.add ("digest", digest);
        }
        if (data.is_empty ()) {
            return null;
        }
        return put ("/nodes/%s/%s/%lld/config".printf (node, kind, vmid), data);
    }

    /* Interface types a guest NIC can attach to. SDN vnets are the same
     * thing from the guest's side, and leaving them out means an SDN network
     * cannot be chosen at all. */
    public const string[] BRIDGE_TYPES = { "bridge", "OVSBridge", "vnet" };

    /* Everything a guest NIC can attach to on a node. Filtered here rather
     * than by the API's 'type' parameter, whose meaning has changed across
     * releases and which an older server rejects outright. */
    public string[] node_bridges (string node) throws ApiError {
        var names = new GenericSet<string> (str_hash, str_equal);
        foreach (var row in rows_of (get ("/nodes/%s/network".printf (node)))) {
            if (row.get_str ("type") in BRIDGE_TYPES && row.get_str ("iface") != "") {
                names.add (row.get_str ("iface"));
            }
        }
        // And the cluster's view of SDN, for releases that do not list vnets
        // per node. Best effort: SDN is optional.
        try {
            foreach (var row in rows_of (get ("/cluster/sdn/vnets"))) {
                if (row.get_str ("vnet") != "") {
                    names.add (row.get_str ("vnet"));
                }
            }
        } catch (ApiError e) {
            debug ("no SDN vnets listed: %s", e.message);
        }

        string[] sorted = {};
        foreach (unowned string name in names.get_values ()) {
            sorted += name;
        }
        for (int i = 1; i < sorted.length; i++) {
            var current = sorted[i];
            int j = i - 1;
            while (j >= 0 && strcmp (sorted[j], current) > 0) {
                sorted[j + 1] = sorted[j];
                j--;
            }
            sorted[j + 1] = current;
        }
        return sorted;
    }

    /* What a guest NIC can attach to, as rows with iface, active and
     * comments, sorted by name: the node's bridges, then SDN vnets. */
    public JsonValue[] bridge_rows (string node) throws ApiError {
        var seen = new GenericSet<string> (str_hash, str_equal);
        JsonValue[] rows = {};
        foreach (var row in rows_of (get ("/nodes/%s/network".printf (node)))) {
            var name = row.get_str ("iface");
            if (row.get_str ("type") in BRIDGE_TYPES && name != "" && !seen.contains (name)) {
                seen.add (name);
                rows += row;
            }
        }
        try {
            foreach (var vnet in rows_of (get ("/cluster/sdn/vnets"))) {
                var name = vnet.get_str ("vnet");
                if (name != "" && !seen.contains (name)) {
                    seen.add (name);
                    var row = JsonValue.new_object ();
                    row.set ("iface", JsonValue.from_string (name));
                    row.set ("active", JsonValue.from_int (1));
                    var alias = vnet.get_str ("alias");
                    row.set ("comments", JsonValue.from_string (alias != "" ? "SDN: %s".printf (alias) : "SDN vnet"));
                    rows += row;
                }
            }
        } catch (ApiError e) {
            debug ("no SDN vnets listed: %s", e.message);
        }
        for (int i = 1; i < rows.length; i++) {
            var current = rows[i];
            int j = i - 1;
            while (j >= 0 && strcmp (rows[j].get_str ("iface"), current.get_str ("iface")) > 0) {
                rows[j + 1] = rows[j];
                j--;
            }
            rows[j + 1] = current;
        }
        return rows;
    }

    // -- guest agent ---------------------------------------------------

    /* True when the QEMU guest agent answers. */
    public bool agent_ping (string node, int64 vmid) {
        try {
            post ("/nodes/%s/qemu/%lld/agent/ping".printf (node, vmid));
            return true;
        } catch (ApiError e) {
            return false;
        }
    }

    /* Start a command through the agent. Returns its pid, or -1. */
    public int64 agent_exec (string node, int64 vmid, string command, string? input_data = null) throws ApiError {
        var data = new FormData ().add ("command", command);
        if (input_data != null && input_data != "") {
            data.add ("input-data", input_data);
        }
        var result = post ("/nodes/%s/qemu/%lld/agent/exec".printf (node, vmid), data);
        if (result == null || !result.is_object || !result.has ("pid")) {
            return -1;
        }
        return result.get ("pid").as_int (-1);
    }

    public JsonValue agent_exec_status (string node, int64 vmid, int64 pid) throws ApiError {
        return object_or_empty (get ("/nodes/%s/qemu/%lld/agent/exec-status".printf (node, vmid),
                                     new FormData ().add_int ("pid", pid)));
    }

    /* Run a command and block until it exits or the timeout passes. */
    public JsonValue agent_exec_wait (string node, int64 vmid, string command,
                                      double timeout = 30, double interval = 0.5) throws ApiError {
        var pid = agent_exec (node, vmid, command);
        if (pid < 0) {
            throw Fail.failed ("guest agent did not return a pid");
        }
        var deadline = get_monotonic_time () + (int64) (timeout * 1e6);
        while (get_monotonic_time () < deadline) {
            var status = agent_exec_status (node, vmid, pid);
            if (status.get_bool ("exited")) {
                return status;
            }
            Thread.usleep ((ulong) (interval * 1e6));
        }
        throw Fail.failed ("command did not finish within %gs".printf (timeout));
    }

    // -- consoles ------------------------------------------------------

    /* SPICE connection parameters: what a .vv file would contain.
     *
     * The 'proxy' parameter is an *address*, not a URL: Proxmox builds
     * "http://<proxy>:3128" from it and rejects anything with a scheme. It is
     * worth sending because the default is the node running the VM, which
     * often is not the host you can actually reach.
     *
     * In the reply 'proxy' is the real target and 'host' an opaque proxy
     * ticket, and 'ca' arrives with literal backslash-n sequences that have
     * to be unescaped before the PEM parses. */
    public JsonValue spice_config (string node, int64 vmid, string kind = "qemu") throws ApiError {
        var path = "/nodes/%s/%s/%lld/spiceproxy".printf (node, kind, vmid);
        JsonValue? data;
        try {
            data = post (path, new FormData ().add ("proxy", host));
        } catch (ApiError e) {
            // Some addresses the client is happy with still fail PVE's format
            // check. No proxy lets the server pick its own node, which beats
            // refusing to connect.
            if (ApiErrorDetail.last ().status != 400) {
                throw e;
            }
            info ("spiceproxy rejected proxy='%s' (%s); retrying without it", host, e.message);
            data = post (path, new FormData ());
        }
        if (data == null || !data.truthy ()) {
            throw Fail.failed ("spiceproxy returned nothing");
        }
        var settings = data.deep_copy ();
        var ca = settings.get_str ("ca");
        if (ca != "") {
            settings.set ("ca", JsonValue.from_string (ca.replace ("\\n", "\n")));
        }
        return settings;
    }

    // -- who else is watching ------------------------------------------

    /* One HMP command against a running VM. Needs VM.Monitor, which a
     * restricted token often lacks; callers treat a failure as "cannot tell",
     * never as an answer. */
    public string qemu_monitor (string node, int64 vmid, string command) throws ApiError {
        JsonValue? result;
        try {
            result = post ("/nodes/%s/qemu/%lld/monitor".printf (node, vmid),
                           new FormData ().add ("command", command));
        } catch (ApiError e) {
            // A missing privilege or a missing endpoint will not fix itself,
            // so stop asking. Anything else is about this call alone.
            var status = ApiErrorDetail.last ().status;
            if (status == 401 || status == 403 || status == 404 || status == 501) {
                monitor_available = false;
            }
            throw e;
        }
        if (result != null && result.is_object) {
            // Older builds wrap it; newer ones return the bare string.
            result = result.get ("data");
        }
        if (result != null && result.is_string && result.as_string ().strip () != "") {
            return result.as_string ();
        }
        // Not a refusal, and not an answer either.
        var what = result == null ? "NoneType" : result.kind.to_string ();
        throw Fail.failed ("the monitor returned nothing usable for '%s' (%s)".printf (command, what));
    }

    /* How many SPICE clients QEMU has on a VM, and from where. Raises if the
     * question could not be asked or the answer was unrecognisable -- which
     * is not zero, and must not be read as zero, or somebody gets displaced
     * every time the monitor is unavailable. */
    public int spice_clients (string node, int64 vmid, out string[] addresses) throws ApiError {
        var text = qemu_monitor (node, vmid, "info spice");
        int count;
        if (!parse_spice_clients (text, out count, out addresses)) {
            // In full, because the only way this gets fixed is by seeing what
            // the server actually said.
            info ("unrecognised 'info spice' output:");
            var lines = text.split ("\n");
            for (int i = 0; i < int.min (20, lines.length); i++) {
                info ("  %s", lines[i]);
            }
            throw Fail.failed ("could not read the monitor's SPICE report");
        }
        return count;
    }

    /* A websocket-capable VNC proxy session. websocket=1 serves it through
     * the 8006 listener rather than a raw port on the node, the only variant
     * that survives a typical firewall. */
    /* Where a node can be reached from here: the address this client already
     * uses if it is that one, or else what the cluster knows it by. */
    public string node_address (string node) {
        try {
            var entries = get ("/cluster/status");
            if (entries != null && entries.is_array) {
                foreach (var entry in entries.items ()) {
                    if (entry.get_str ("type") == "node" && entry.get_str ("name") == node) {
                        var ip = entry.get_str ("ip");
                        if (entry.get_bool ("local")) {
                            return host;
                        }
                        return ip != "" ? ip : node;
                    }
                }
            }
        } catch (ApiError e) {
            info ("%s: its address is not known (%s)", node, e.message);
        }
        return node;
    }

    /* The SHA-256 of the certificate a node shows, as plain hex, or "". Its
     * Slipstream service shows the same one. */
    public string node_fingerprint (string node) {
        var found = "";
        try {
            var entries = get ("/nodes/%s/certificates/info".printf (node));
            if (entries != null && entries.is_array) {
                foreach (var entry in entries.items ()) {
                    var name = entry.get_str ("filename");
                    // One put there on purpose takes the place of the node's own.
                    if (name == "pveproxy-ssl.pem" || (name == "pve-ssl.pem" && found == "")) {
                        found = entry.get_str ("fingerprint").replace (":", "").down ();
                    }
                }
            }
        } catch (ApiError e) {
            info ("%s: its certificate is not known (%s)", node, e.message);
        }
        return found;
    }

    public JsonValue vnc_ticket (string node, int64 vmid, string kind = "qemu") throws ApiError {
        var data = post ("/nodes/%s/%s/%lld/vncproxy".printf (node, kind, vmid),
                         new FormData ().add_int ("websocket", 1));
        if (data == null || !data.has ("port") || !data.has ("ticket")) {
            throw Fail.failed ("vncproxy returned an unusable response");
        }
        return data;
    }

    public string vnc_websocket_url (string node, int64 vmid, string port, string vncticket, string kind = "qemu") {
        var query = new FormData ().add ("port", port).add ("vncticket", vncticket).encode ();
        return "wss://%s/api2/json/nodes/%s/%s/%lld/vncwebsocket?%s".printf (
            http.authority (), node, kind, vmid, query);
    }

    /* Where a console endpoint lives: a guest's, or with vmid < 0 the node's
     * own shell, which Proxmox hangs directly off /nodes/<node>. */
    private static string console_base (string node, int64 vmid = -1, string kind = "lxc") {
        if (vmid < 0) {
            return "/nodes/%s".printf (node);
        }
        return "/nodes/%s/%s/%lld".printf (node, kind, vmid);
    }

    /* A termproxy session: a character terminal, the console the web UI
     * opens with xterm.js. Returns 'user' as well as 'ticket', and termproxy
     * wants an authentication line of its own once the socket is up. */
    public JsonValue term_ticket (string node, int64 vmid = -1, string kind = "lxc") throws ApiError {
        var data = post (console_base (node, vmid, kind) + "/termproxy", new FormData ());
        if (data == null || !data.has ("port") || !data.has ("ticket") || !data.has ("user")) {
            throw Fail.failed ("termproxy returned an unusable response");
        }
        return data;
    }

    /* The same vncwebsocket endpoint the VNC console uses: which proxy minted
     * the ticket decides the protocol, not the URL. */
    public string term_websocket_url (string node, int64 vmid, string port, string ticket, string kind = "lxc") {
        var query = new FormData ().add ("port", port).add ("vncticket", ticket).encode ();
        return "wss://%s/api2/json%s/vncwebsocket?%s".printf (
            http.authority (), console_base (node, vmid, kind), query);
    }

    // -- creating guests -----------------------------------------------

    /* POST /nodes/{node}/qemu or /lxc with a create (or restore) form. */
    public JsonValue? create_guest (string node, string kind, FormData form) throws ApiError {
        return post ("/nodes/%s/%s".printf (node, kind), form);
    }

    /* Turn a stopped guest into a template. Cannot be undone. */
    public JsonValue? convert_to_template (string node, int64 vmid, string kind = "qemu") throws ApiError {
        return post ("/nodes/%s/%s/%lld/template".printf (node, kind, vmid));
    }

    /* Resource pools, for the create dialogs. */
    public string[] pools () throws ApiError {
        string[] names = {};
        foreach (var row in rows_of (get ("/pools"))) {
            var name = row.get_str ("poolid");
            if (name != "") {
                names += name;
            }
        }
        return names;
    }

    // -- storage content -----------------------------------------------

    /* What a storage holds: 'iso', 'vztmpl', 'backup', 'images',
     * 'rootdir', 'import', 'snippets', or everything when null. */
    public JsonValue[] storage_content (string node, string storage, string? content = null,
                                        int64 vmid = -1) throws ApiError {
        var params = new FormData ();
        if (content != null) {
            params.add ("content", content);
        }
        if (vmid > 0) {
            params.add_int ("vmid", vmid);
        }
        return rows_of (get ("/nodes/%s/storage/%s/content".printf (node, storage), params));
    }

    public JsonValue? delete_volume (string node, string storage, string volid) throws ApiError {
        return delete ("/nodes/%s/storage/%s/content/%s".printf (node, storage, Uri.escape_string (volid, null)));
    }

    /* Change a backup's notes or protection flag. */
    public JsonValue? update_volume (string node, string storage, string volid, string? notes,
                                     int protect = -1) throws ApiError {
        var data = new FormData ();
        if (notes != null) {
            data.add ("notes", notes);
        }
        if (protect >= 0) {
            data.add_int ("protected", protect);
        }
        return put ("/nodes/%s/storage/%s/content/%s".printf (node, storage, Uri.escape_string (volid, null)), data);
    }

    /* What a URL will download as, so the dialog can fill in the name. */
    public JsonValue query_url_metadata (string node, string url, bool verify = true) throws ApiError {
        var params = new FormData ().add ("url", url);
        if (!verify) {
            params.add_int ("verify-certificates", 0);
        }
        return object_or_empty (get ("/nodes/%s/query-url-metadata".printf (node), params));
    }

    /* Have the node fetch a URL into a storage. 'content' is 'iso',
     * 'vztmpl' or 'import'. */
    public JsonValue? download_url (string node, string storage, string content, string url, string filename,
                                    string? checksum = null, string? algorithm = null,
                                    bool verify = true, string? compression = null) throws ApiError {
        var data = new FormData ()
            .add ("content", content)
            .add ("url", url)
            .add ("filename", filename);
        if (checksum != null && checksum != "" && algorithm != null && algorithm != "") {
            data.add ("checksum", checksum);
            data.add ("checksum-algorithm", algorithm);
        }
        if (!verify) {
            data.add_int ("verify-certificates", 0);
        }
        if (compression != null && compression != "") {
            data.add ("compression", compression);
        }
        return post ("/nodes/%s/storage/%s/download-url".printf (node, storage), data);
    }

    /* Upload a local file into a storage. Returns the import task's reply. */
    public JsonValue? upload_file (string node, string storage, string content, File file,
                                   HttpsClient.UploadProgress? progress = null) throws ApiError {
        ensure_ticket ();
        var boundary = "----proxima%08x%08x".printf (Random.next_int (), Random.next_int ());
        var name = file.get_basename () ?? "upload";
        var safe = name.replace ("\"", "_").replace ("\r", "_").replace ("\n", "_");
        var prefix = "--%s\r\nContent-Disposition: form-data; name=\"content\"\r\n\r\n%s\r\n".printf (boundary, content)
            + "--%s\r\nContent-Disposition: form-data; name=\"filename\"; filename=\"%s\"\r\n".printf (boundary, safe)
            + "Content-Type: application/octet-stream\r\n\r\n";
        var suffix = "\r\n--%s--\r\n".printf (boundary);
        string[] headers = {
            "Accept: application/json",
            "User-Agent: proxima/0.1",
            "Content-Type: multipart/form-data; boundary=" + boundary,
        };
        ticket_lock.lock ();
        headers += "Cookie: PVEAuthCookie=" + (_ticket ?? "");
        if (_csrf != null) {
            headers += "CSRFPreventionToken: " + _csrf;
        }
        ticket_lock.unlock ();
        var target = "/api2/json/nodes/%s/storage/%s/upload".printf (node, storage);
        var response = http.upload (target, headers, new Bytes (prefix.data), file, new Bytes (suffix.data),
                                    progress);
        if (response.status >= 300) {
            throw http_error (response);
        }
        try {
            return unwrap (JsonValue.parse_bytes (response.body));
        } catch (JsonError e) {
            return null;
        }
    }

    /* The appliance index: container templates the node can download. */
    public JsonValue[] appliance_templates (string node) throws ApiError {
        return rows_of (get ("/nodes/%s/aplinfo".printf (node)));
    }

    public JsonValue? download_appliance (string node, string storage, string template) throws ApiError {
        return post ("/nodes/%s/aplinfo".printf (node),
                     new FormData ().add ("storage", storage).add ("template", template));
    }

    // -- disks -----------------------------------------------------------

    /* Grow a disk. 'size' is absolute ("40G") or relative ("+8G"). */
    public JsonValue? resize_disk (string node, int64 vmid, string disk, string size,
                                   string kind = "qemu") throws ApiError {
        var data = new FormData ().add ("disk", disk).add ("size", size);
        return put ("/nodes/%s/%s/%lld/resize".printf (node, kind, vmid), data);
    }

    /* Move a disk to another storage. 'delete_source' removes the original
     * once the copy is done; without it the old one is left as unusedN. */
    public JsonValue? move_disk (string node, int64 vmid, string disk, string storage,
                                 bool delete_source = true, string? format = null,
                                 string kind = "qemu") throws ApiError {
        var data = new FormData ().add ("storage", storage);
        if (delete_source) {
            data.add_int ("delete", 1);
        }
        if (kind == "qemu") {
            data.add ("disk", disk);
            if (format != null && format != "") {
                data.add ("format", format);
            }
            return post ("/nodes/%s/qemu/%lld/move_disk".printf (node, vmid), data);
        }
        data.add ("volume", disk);
        return post ("/nodes/%s/lxc/%lld/move_volume".printf (node, vmid), data);
    }

    /* Reassign a disk to another guest on the same node. */
    public JsonValue? reassign_disk (string node, int64 vmid, string disk, int64 target_vmid, string target_key,
                                     string kind = "qemu") throws ApiError {
        var data = new FormData ().add_int ("target-vmid", target_vmid);
        if (kind == "qemu") {
            data.add ("disk", disk).add ("target-disk", target_key);
            return post ("/nodes/%s/qemu/%lld/move_disk".printf (node, vmid), data);
        }
        data.add ("volume", disk).add ("target-volume", target_key);
        return post ("/nodes/%s/lxc/%lld/move_volume".printf (node, vmid), data);
    }

    /* Detach disks from a VM, and with force destroy their volumes too. */
    public JsonValue? unlink_disks (string node, int64 vmid, string[] keys, bool destroy) throws ApiError {
        var data = new FormData ().add ("idlist", string.joinv (",", keys));
        if (destroy) {
            data.add_int ("force", 1);
        }
        return put ("/nodes/%s/qemu/%lld/unlink".printf (node, vmid), data);
    }

    /* The host's USB and PCI devices, for passthrough. */
    public JsonValue[] node_usb_devices (string node) throws ApiError {
        return rows_of (get ("/nodes/%s/hardware/usb".printf (node)));
    }

    public JsonValue[] node_pci_devices (string node) throws ApiError {
        return rows_of (get ("/nodes/%s/hardware/pci".printf (node)));
    }

    /* Cluster-wide resource mappings (PVE 8+), which let a passthrough
     * device follow a guest across nodes. Empty from older servers. */
    public JsonValue[] hardware_mappings (string type) {
        try {
            return rows_of (get ("/cluster/mapping/%s".printf (type)));
        } catch (ApiError e) {
            return new JsonValue[0];
        }
    }

    /* Changes that wait for the next reboot. */
    public JsonValue[] pending_changes (string node, int64 vmid, string kind = "qemu") throws ApiError {
        return rows_of (get ("/nodes/%s/%s/%lld/pending".printf (node, kind, vmid)));
    }

    public JsonValue? regenerate_cloudinit (string node, int64 vmid) throws ApiError {
        return put ("/nodes/%s/qemu/%lld/cloudinit".printf (node, vmid));
    }

    // -- migration -------------------------------------------------------

    /* What stands in the way of migrating a VM: allowed_nodes,
     * not_allowed_nodes, local_disks, local_resources. */
    public JsonValue migrate_check (string node, int64 vmid, string? target = null) throws ApiError {
        FormData? params = target != null ? new FormData ().add ("target", target) : null;
        return object_or_empty (get ("/nodes/%s/qemu/%lld/migrate".printf (node, vmid), params));
    }

    /* Move a guest to another node. A running VM migrates live; a running
     * container is restarted on the other side. */
    public JsonValue? migrate_guest (string node, int64 vmid, string target, string kind = "qemu",
                                     bool live = false, bool with_local_disks = false,
                                     string? target_storage = null, int restart_timeout = -1) throws ApiError {
        var data = new FormData ().add ("target", target);
        if (kind == "qemu") {
            if (live) {
                data.add_int ("online", 1);
            }
            if (with_local_disks) {
                data.add_int ("with-local-disks", 1);
            }
        } else if (live) {
            data.add_int ("restart", 1);
            if (restart_timeout > 0) {
                data.add_int ("timeout", restart_timeout);
            }
        }
        if (target_storage != null && target_storage != "") {
            data.add ("targetstorage", target_storage);
        }
        return post ("/nodes/%s/%s/%lld/migrate".printf (node, kind, vmid), data);
    }

    // -- backup and restore ----------------------------------------------

    /* Back one guest up now. 'mode' is snapshot, suspend or stop;
     * 'compress' is zstd, lzo, gzip or 0. */
    public JsonValue? backup_guest (string node, int64 vmid, string storage, string mode = "snapshot",
                                    string compress = "zstd", string? notes = null,
                                    bool protect = false, bool remove_old = false) throws ApiError {
        var data = new FormData ()
            .add_int ("vmid", vmid)
            .add ("storage", storage)
            .add ("mode", mode)
            .add ("compress", compress);
        if (notes != null && notes != "") {
            data.add ("notes-template", notes);
        }
        if (protect) {
            data.add_int ("protected", 1);
        }
        if (remove_old) {
            data.add_int ("remove", 1);
        }
        return post ("/nodes/%s/vzdump".printf (node), data);
    }

    /* Restore a backup as 'vmid'. 'force' overwrites an existing guest of
     * that id, which must be stopped; 'unique' gives a restored VM new MAC
     * addresses so it can run next to the original. */
    public JsonValue? restore_backup (string node, string kind, int64 vmid, string archive,
                                      string? storage = null, bool force = false, bool unique = false,
                                      bool start = false) throws ApiError {
        var data = new FormData ().add_int ("vmid", vmid);
        if (kind == "qemu") {
            data.add ("archive", archive);
        } else {
            data.add ("ostemplate", archive);
            data.add_int ("restore", 1);
        }
        if (storage != null && storage != "") {
            data.add ("storage", storage);
        }
        if (force) {
            data.add_int ("force", 1);
        }
        if (unique) {
            data.add_int ("unique", 1);
        }
        if (start) {
            data.add_int ("start", 1);
        }
        return post ("/nodes/%s/%s".printf (node, kind), data);
    }

    // -- storage: definitions ------------------------------------------

    /* Every storage the datacenter defines, with its type-specific keys. */
    public JsonValue[] storage_definitions () throws ApiError {
        return rows_of (get ("/storage"));
    }

    public JsonValue storage_definition (string storage) throws ApiError {
        return object_or_empty (get ("/storage/%s".printf (storage)));
    }

    public JsonValue? create_storage (FormData data) throws ApiError {
        return post ("/storage", data);
    }

    public JsonValue? update_storage (string storage, FormData data) throws ApiError {
        return put ("/storage/%s".printf (storage), data);
    }

    public JsonValue? delete_storage (string storage) throws ApiError {
        return delete ("/storage/%s".printf (storage));
    }

    /* Every storage on a node with its usage, inactive and disabled ones
     * included -- what the storage window lists. */
    public JsonValue[] node_storage_status (string node) throws ApiError {
        return rows_of (get ("/nodes/%s/storage".printf (node)));
    }

    /* Discover what a server offers: 'nfs' (exports), 'cifs' (shares),
     * 'pbs' (datastores), 'lvm' (volume groups), 'lvmthin' (thin pools
     * of a vg), 'zfs' (pools), 'iscsi' (targets). */
    public JsonValue[] storage_scan (string node, string type, FormData? params = null) throws ApiError {
        return rows_of (get ("/nodes/%s/scan/%s".printf (node, type), params));
    }

    // -- storage: a node's disks -----------------------------------------

    public JsonValue[] node_disks (string node, bool partitions = false) throws ApiError {
        FormData? params = partitions ? new FormData ().add_int ("include-partitions", 1) : null;
        return rows_of (get ("/nodes/%s/disks/list".printf (node), params));
    }

    public JsonValue disk_smart (string node, string disk) throws ApiError {
        return object_or_empty (get ("/nodes/%s/disks/smart".printf (node), new FormData ().add ("disk", disk)));
    }

    public JsonValue? init_gpt (string node, string disk) throws ApiError {
        return post ("/nodes/%s/disks/initgpt".printf (node), new FormData ().add ("disk", disk));
    }

    public JsonValue? wipe_disk (string node, string disk) throws ApiError {
        return put ("/nodes/%s/disks/wipedisk".printf (node), new FormData ().add ("disk", disk));
    }

    /* The pools, volume groups, thin pools and directory mounts a node has
     * made on its disks. 'kind' is zfs, lvm, lvmthin or directory. */
    public JsonValue[] node_disk_pools (string node, string kind) throws ApiError {
        var value = get ("/nodes/%s/disks/%s".printf (node, kind));
        if (value != null && value.is_object && value.has ("children")) {
            // GET disks/lvm answers with a tree, volume groups as children.
            return rows_of (value.get ("children"));
        }
        return rows_of (value);
    }

    public JsonValue? create_disk_pool (string node, string kind, FormData data) throws ApiError {
        return post ("/nodes/%s/disks/%s".printf (node, kind), data);
    }

    /* Remove a pool. 'cleanup_config' also drops the storage definition
     * that points at it; 'cleanup_disks' wipes the disks it was made of. */
    public JsonValue? delete_disk_pool (string node, string kind, string name, bool cleanup_config,
                                        bool cleanup_disks, string? volume_group = null) throws ApiError {
        var params = new FormData ();
        if (cleanup_config) {
            params.add_int ("cleanup-config", 1);
        }
        if (cleanup_disks) {
            params.add_int ("cleanup-disks", 1);
        }
        if (volume_group != null) {
            params.add ("volume-group", volume_group);
        }
        var path = "/nodes/%s/disks/%s/%s".printf (node, kind, Uri.escape_string (name, null));
        if (!params.is_empty ()) {
            path += "?" + params.encode ();
        }
        return delete (path);
    }

    // -- node management -------------------------------------------------

    public JsonValue[] node_services (string node) throws ApiError {
        return rows_of (get ("/nodes/%s/services".printf (node)));
    }

    /* 'action' is start, stop, restart or reload. */
    public JsonValue? service_action (string node, string service, string action) throws ApiError {
        return post ("/nodes/%s/services/%s/%s".printf (node, quote_path (service), action));
    }

    public JsonValue[] node_network (string node) throws ApiError {
        return rows_of (get ("/nodes/%s/network".printf (node)));
    }

    public JsonValue? create_interface (string node, FormData data) throws ApiError {
        return post ("/nodes/%s/network".printf (node), data);
    }

    public JsonValue? update_interface (string node, string iface, FormData data) throws ApiError {
        return put ("/nodes/%s/network/%s".printf (node, quote_path (iface)), data);
    }

    public JsonValue? delete_interface (string node, string iface) throws ApiError {
        return delete ("/nodes/%s/network/%s".printf (node, quote_path (iface)));
    }

    /* Make the staged /etc/network/interfaces.new live (a task). */
    public JsonValue? apply_network (string node) throws ApiError {
        return put ("/nodes/%s/network".printf (node));
    }

    public JsonValue? revert_network (string node) throws ApiError {
        return delete ("/nodes/%s/network".printf (node));
    }

    /* Packages with an update waiting, from the last refresh. */
    public JsonValue[] apt_updates (string node) throws ApiError {
        return rows_of (get ("/nodes/%s/apt/update".printf (node)));
    }

    /* apt-get update, as a task. */
    public JsonValue? apt_refresh (string node) throws ApiError {
        return post ("/nodes/%s/apt/update".printf (node));
    }

    public JsonValue[] apt_versions (string node) throws ApiError {
        return rows_of (get ("/nodes/%s/apt/versions".printf (node)));
    }

    public JsonValue apt_repositories (string node) throws ApiError {
        return object_or_empty (get ("/nodes/%s/apt/repositories".printf (node)));
    }

    /* Switch one repository entry on or off, by file and index. */
    public JsonValue? set_repository (string node, string path, int64 index, bool enabled,
                                      string? digest) throws ApiError {
        var data = new FormData ().add ("path", path).add_int ("index", index).add_int ("enabled", enabled ? 1 : 0);
        if (digest != null && digest != "") {
            data.add ("digest", digest);
        }
        return post ("/nodes/%s/apt/repositories".printf (node), data);
    }

    /* Add one of Proxmox's standard repositories by handle, such as
     * "no-subscription" or "ceph-squid-no-subscription". */
    public JsonValue? add_standard_repository (string node, string handle) throws ApiError {
        return put ("/nodes/%s/apt/repositories".printf (node), new FormData ().add ("handle", handle));
    }

    /* The last lines of the system journal, oldest first. */
    public string[] journal (string node, int lines = 500) throws ApiError {
        var reply = get ("/nodes/%s/journal".printf (node), new FormData ().add_int ("lastentries", lines));
        return reply != null ? reply.string_items () : new string[0];
    }

    public JsonValue node_dns (string node) throws ApiError {
        return object_or_empty (get ("/nodes/%s/dns".printf (node)));
    }

    public JsonValue? set_node_dns (string node, string search, string[] servers) throws ApiError {
        var data = new FormData ().add ("search", search);
        string[] cleared = {};
        for (int i = 0; i < 3; i++) {
            if (i < servers.length && servers[i] != "") {
                data.add ("dns%d".printf (i + 1), servers[i]);
            } else {
                cleared += "dns%d".printf (i + 1);
            }
        }
        if (cleared.length > 0) {
            data.add ("delete", string.joinv (",", cleared));
        }
        return put ("/nodes/%s/dns".printf (node), data);
    }

    public JsonValue node_time (string node) throws ApiError {
        return object_or_empty (get ("/nodes/%s/time".printf (node)));
    }

    public JsonValue? set_node_timezone (string node, string zone) throws ApiError {
        return put ("/nodes/%s/time".printf (node), new FormData ().add ("timezone", zone));
    }

    public JsonValue node_hosts (string node) throws ApiError {
        return object_or_empty (get ("/nodes/%s/hosts".printf (node)));
    }

    public JsonValue? set_node_hosts (string node, string text, string? digest) throws ApiError {
        var data = new FormData ().add ("data", text);
        if (digest != null && digest != "") {
            data.add ("digest", digest);
        }
        return post ("/nodes/%s/hosts".printf (node), data);
    }

    /* Reboot or shut down the node itself. */
    public JsonValue? node_power (string node, string command) throws ApiError {
        return post ("/nodes/%s/status".printf (node), new FormData ().add ("command", command));
    }

    /* Start or stop every guest marked to start at boot (startall), or all
     * of them (stopall), in their start-up order. */
    public JsonValue? node_bulk (string node, string action, bool force = false) throws ApiError {
        var data = new FormData ();
        if (force && action == "startall") {
            data.add_int ("force", 1);
        }
        return post ("/nodes/%s/%s".printf (node, action), data);
    }

    public JsonValue[] node_certificates (string node) throws ApiError {
        return rows_of (get ("/nodes/%s/certificates/info".printf (node)));
    }

    // -- datacenter ------------------------------------------------------

    public JsonValue[] backup_jobs () throws ApiError {
        return rows_of (get ("/cluster/backup"));
    }

    public JsonValue? create_backup_job (FormData data) throws ApiError {
        return post ("/cluster/backup", data);
    }

    public JsonValue? update_backup_job (string id, FormData data) throws ApiError {
        return put ("/cluster/backup/%s".printf (quote_path (id)), data);
    }

    public JsonValue? delete_backup_job (string id) throws ApiError {
        return delete ("/cluster/backup/%s".printf (quote_path (id)));
    }

    public JsonValue[] pool_list () throws ApiError {
        return rows_of (get ("/pools"));
    }

    public JsonValue pool_members (string pool) throws ApiError {
        return object_or_empty (get ("/pools/%s".printf (quote_path (pool))));
    }

    public JsonValue? create_pool (string pool, string comment) throws ApiError {
        var data = new FormData ().add ("poolid", pool);
        if (comment != "") {
            data.add ("comment", comment);
        }
        return post ("/pools", data);
    }

    /* Add guests or storages to a pool, or take them out ('remove'). */
    public JsonValue? update_pool (string pool, string? comment, string[] vms, string[] storages,
                                   bool remove = false) throws ApiError {
        var data = new FormData ();
        if (comment != null) {
            data.add ("comment", comment);
        }
        if (vms.length > 0) {
            data.add ("vms", string.joinv (",", vms));
        }
        if (storages.length > 0) {
            data.add ("storage", string.joinv (",", storages));
        }
        if (remove) {
            data.add_int ("delete", 1);
        }
        return put ("/pools/%s".printf (quote_path (pool)), data);
    }

    public JsonValue? delete_pool (string pool) throws ApiError {
        return delete ("/pools/%s".printf (quote_path (pool)));
    }

    public JsonValue[] ha_resources () throws ApiError {
        return rows_of (get ("/cluster/ha/resources"));
    }

    public JsonValue[] ha_status () throws ApiError {
        return rows_of (get ("/cluster/ha/status/current"));
    }

    /* Put a guest ("vm:100", "ct:101") under HA, in state started,
     * stopped, ignored or disabled. */
    public JsonValue? add_ha_resource (string sid, string state, int max_restart, int max_relocate,
                                       string comment) throws ApiError {
        var data = new FormData ().add ("sid", sid).add ("state", state)
            .add_int ("max_restart", max_restart).add_int ("max_relocate", max_relocate);
        if (comment != "") {
            data.add ("comment", comment);
        }
        return post ("/cluster/ha/resources", data);
    }

    public JsonValue? update_ha_resource (string sid, FormData data) throws ApiError {
        return put ("/cluster/ha/resources/%s".printf (quote_path (sid)), data);
    }

    public JsonValue? delete_ha_resource (string sid) throws ApiError {
        return delete ("/cluster/ha/resources/%s".printf (quote_path (sid)));
    }

    public JsonValue cluster_options () throws ApiError {
        return object_or_empty (get ("/cluster/options"));
    }

    public JsonValue? set_cluster_options (FormData data) throws ApiError {
        return put ("/cluster/options", data);
    }

    public JsonValue[] replication_jobs () throws ApiError {
        return rows_of (get ("/cluster/replication"));
    }

    public JsonValue[] cluster_log (int max = 200) throws ApiError {
        return rows_of (get ("/cluster/log", new FormData ().add_int ("max", max)));
    }

    // -- firewall --------------------------------------------------------

    /* A guest's firewall rules, in order. */
    public JsonValue[] firewall_rules (string node, int64 vmid, string kind = "qemu") throws ApiError {
        return rows_of (get ("/nodes/%s/%s/%lld/firewall/rules".printf (node, kind, vmid)));
    }

    public JsonValue firewall_options (string node, int64 vmid, string kind = "qemu") throws ApiError {
        return object_or_empty (get ("/nodes/%s/%s/%lld/firewall/options".printf (node, kind, vmid)));
    }

    public JsonValue? set_firewall_options (string node, int64 vmid, FormData data, string kind = "qemu") throws ApiError {
        return put ("/nodes/%s/%s/%lld/firewall/options".printf (node, kind, vmid), data);
    }

    public JsonValue? add_firewall_rule (string node, int64 vmid, FormData rule, string kind = "qemu") throws ApiError {
        return post ("/nodes/%s/%s/%lld/firewall/rules".printf (node, kind, vmid), rule);
    }

    public JsonValue? update_firewall_rule (string node, int64 vmid, int64 pos, FormData rule,
                                           string kind = "qemu") throws ApiError {
        return put ("/nodes/%s/%s/%lld/firewall/rules/%lld".printf (node, kind, vmid, pos), rule);
    }

    public JsonValue? delete_firewall_rule (string node, int64 vmid, int64 pos, string kind = "qemu") throws ApiError {
        return delete ("/nodes/%s/%s/%lld/firewall/rules/%lld".printf (node, kind, vmid, pos));
    }

    /* Security groups and IP sets defined for the datacenter, for rules. */
    public string[] firewall_groups () {
        string[] names = {};
        try {
            foreach (var row in rows_of (get ("/cluster/firewall/groups"))) {
                names += row.get_str ("group");
            }
        } catch (ApiError e) {
        }
        return names;
    }

    /* Sent raw, matching the REST calls: a ticket is only base64 and
     * punctuation, so it survives PVE's uri-unescaping either way. */
    public string auth_cookie_header () {
        ticket_lock.lock ();
        var value = "PVEAuthCookie=" + (_ticket ?? "");
        ticket_lock.unlock ();
        return value;
    }

    /* Headers a websocket handshake to this server needs. */
    public string[] basic_ws_headers () {
        return {
            "Cookie: " + auth_cookie_header (),
            "Origin: https://" + http.authority (),
        };
    }
}

}
