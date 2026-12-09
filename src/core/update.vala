/* Is there a newer Proxima than this one?.
 *
 * Asks GitHub for the latest release and compares it with the running
 * version. It only ever reads; a development build never checks on its own;
 * and failure is silence, with the reason in the log. */

namespace Proxima.Update {

public const string REPO = "andyjsmith/Proxima";
public const string RELEASES_HOST = "api.github.com";
public const string RELEASES_PATH = "/repos/" + REPO + "/releases/latest";
public const string RELEASES_PAGE = "https://github.com/" + REPO + "/releases/latest";
public const uint TIMEOUT = 10;
/* A version this client cannot place is one it must not act on. */
public const string UNKNOWN = "0.0.0+unknown";

/* Set by main when the executable sits in a meson build tree: its version
 * is whatever meson.build says, so the answer would be noise. */
public bool development_build = false;

public class Release : Object {
    public string version = "";
    public string tag = "";
    public string name = "";
    public string notes = "";
    public string url = "";
    public string published = "";
}

/* Four numbers and whether it is a release, for comparison only. 'v1.2.0'
 * and '1.2.0' are the same; '1.2.0-rc1' is less than '1.2.0'; build
 * metadata after '+' is dropped. Returns false for unparseable input. */
public bool parse_version (string? text, out int64[] numbers, out bool is_release) {
    numbers = { 0, 0, 0, 0 };
    is_release = false;
    var clean = (text ?? "").strip ();
    while (clean.has_prefix ("v") || clean.has_prefix ("V")) {
        clean = clean.substring (1);
    }
    var plus = clean.index_of ("+");
    if (plus >= 0) {
        clean = clean.substring (0, plus);
    }
    var dash = clean.index_of ("-");
    var core = dash >= 0 ? clean.substring (0, dash) : clean;
    var suffix = dash >= 0 ? clean.substring (dash + 1) : "";

    int found = 0;
    int i = 0;
    while (i < core.length && found < 4) {
        if (!core[i].isdigit ()) {
            i++;
            continue;
        }
        int start = i;
        while (i < core.length && core[i].isdigit ()) {
            i++;
        }
        numbers[found++] = int64.parse (core.substring (start, i - start), 10);
    }
    if (found == 0) {
        return false;
    }
    is_release = suffix == "";
    return true;
}

/* Whether `candidate` is a version worth telling somebody about. */
public bool is_newer (string candidate, string current) {
    // Not knowing our own version is not the same as being out of date.
    if (current.strip () == UNKNOWN) {
        return false;
    }
    int64[] left, right;
    bool left_release, right_release;
    if (!parse_version (candidate, out left, out left_release)) {
        return false;
    }
    if (!parse_version (current, out right, out right_release)) {
        return false;
    }
    for (int i = 0; i < 4; i++) {
        if (left[i] != right[i]) {
            return left[i] > right[i];
        }
    }
    // Same numbers: the release beats its prerelease.
    return left_release && !right_release;
}

private string strip_v (string text) {
    var result = text;
    while (result.has_prefix ("v") || result.has_prefix ("V")) {
        result = result.substring (1);
    }
    return result;
}

/* The newest published release, or null. GitHub's 'latest' already leaves
 * out prereleases and drafts, which is what a stable build wants. */
public Release? latest_release () {
    try {
        var client = new HttpsClient (RELEASES_HOST, 443);
        client.timeout = TIMEOUT;
        var response = client.request ("GET", RELEASES_PATH, {
            "Accept: application/vnd.github+json",
            "User-Agent: proxima (%s)".printf (REPO),
        });
        if (response.status != 200) {
            info ("could not check for updates: HTTP %u", response.status);
            return null;
        }
        var payload = JsonValue.parse (response.body_text ());
        var tag = payload.get_str ("tag_name", payload.get_str ("name"));
        if (tag == "") {
            info ("the latest release has no tag name");
            return null;
        }
        var release = new Release ();
        release.version = strip_v (tag);
        release.tag = tag;
        release.name = payload.get_str ("name", tag);
        release.notes = payload.get_str ("body").strip ();
        release.url = payload.get_str ("html_url", RELEASES_PAGE);
        release.published = payload.get_str ("published_at");
        return release;
    } catch (Error e) {
        info ("could not check for updates: %s", e.message);
        return null;
    }
}

/* Whether an automatic check is wanted now; a manual one always is. */
public bool should_check (Config config, bool automatic = true) {
    if (!automatic) {
        return true;
    }
    var stored = config.get ("check_updates");
    if (stored != null && !stored.truthy ()) {
        return false;
    }
    if (development_build) {
        debug ("development build: not checking for updates");
        return false;
    }
    if (BuildConfig.VERSION == UNKNOWN) {
        info ("this build does not know its own version; not checking");
        return false;
    }
    return true;
}

/* Release notes as readable text rather than Markdown source: headings lose
 * their hashes, bullets become bullets, links keep their text. Not a
 * Markdown renderer; the notes are read, not published. */
public string plain_notes (string? text, int limit = 8000) {
    string[] lines = {};
    try {
        var heading = new Regex ("^\\s{0,3}#{1,6}\\s*");
        var bullet = new Regex ("^(\\s*)[-*+]\\s+");
        var link = new Regex ("\\[([^\\]]+)\\]\\(([^)]+)\\)");
        var emphasis = new Regex ("(\\*\\*|__|\\*|`)");
        foreach (var raw in (text ?? "").replace ("\r\n", "\n").split ("\n")) {
            var line = heading.replace (raw, -1, 0, "");
            line = bullet.replace (line, -1, 0, "\\1• ");
            line = link.replace (line, -1, 0, "\\1");
            line = emphasis.replace (line, -1, 0, "");
            lines += line.chomp ();
        }
    } catch (RegexError e) {
        return (text ?? "").strip ();
    }
    var joined = string.joinv ("\n", lines).strip ();
    if (joined.char_count () > limit) {
        joined = joined.substring (0, joined.index_of_nth_char (limit)).chomp ()
                 + "\n\n(truncated -- see the full notes online)";
    }
    return joined != "" ? joined : "No release notes were published.";
}

/* on_result(release or null, up_to_date) runs on the main loop.
 * 'up_to_date' tells "asked, nothing newer" from "could not ask". */
public delegate void ResultHandler (Release? release, bool up_to_date);

public bool check (Config config, owned ResultHandler on_result, bool automatic = true) {
    if (!should_check (config, automatic)) {
        return false;
    }
    new Thread<bool> ("update-check", () => {
        var release = latest_release ();
        var reached = release != null;
        var newer = reached && is_newer (release.version, BuildConfig.VERSION);
        if (reached) {
            info ("latest release is %s, running %s%s", release.version, BuildConfig.VERSION,
                  newer ? " -- update available" : "");
        }
        Idle.add (() => {
            on_result (newer ? release : null, reached);
            return false;
        });
        return true;
    });
    return true;
}

}
