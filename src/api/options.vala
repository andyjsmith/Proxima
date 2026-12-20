/* Working out what an options form changes in a guest's config.
 *
 * A form shows a value for every option, set or not, and reads one that
 * equals the default back as "not set". An option nobody touched must
 * therefore keep what the config says: "memory: 512" is not a request to
 * delete memory, which Proxmox refuses anyway. */

namespace Proxima.Options {

/* One field's say in an option: what it read back when it was filled in,
 * and what it reads now. Null is "not set". */
public class Edit {
    public string key;
    public string? sub;
    public string? before;
    public string? after;

    public Edit (string key, string? sub, string? before, string? after) {
        this.key = key;
        this.sub = sub;
        this.before = before;
        this.after = after;
    }
}

/* A property string's main value may be written bare ("host,flags=")
 * or by name ("cputype=host"); whichever it was stays. */
public string? get_sub (string? text, string sub) {
    var pairs = Devices.parse_pairs (text);
    var named = Devices.get_pair (pairs, sub);
    if (named == null && sub == "cputype") {
        foreach (var pair in pairs) {
            if (pair.key == null) {
                return pair.value;
            }
        }
    }
    return named;
}

private Devices.Pair[] set_sub (Devices.Pair[] pairs, string sub, string? value) {
    if (sub == "cputype") {
        Devices.Pair[] result = {};
        var done = false;
        foreach (var pair in pairs) {
            if (pair.key == null) {
                if (value != null && !done) {
                    result += new Devices.Pair (null, value);
                    done = true;
                }
                continue;
            }
            result += pair;
        }
        if (done) {
            return Devices.set_pair (result, sub, null);
        }
        return Devices.set_pair (result, sub, value);
    }
    return Devices.set_pair (pairs, sub, value);
}

/* The value of 'key' after the edits to it, or null to delete it. With
 * nothing edited it is 'original' exactly. */
public string? merged (Edit[] edits, string key, string? original) {
    string? plain = original;
    var pairs = Devices.parse_pairs (original);
    var sub_edited = false;
    foreach (var edit in edits) {
        if (edit.key != key || edit.before == edit.after) {
            continue;
        }
        if (edit.sub == null) {
            plain = edit.after;
        } else {
            sub_edited = true;
            pairs = set_sub (pairs, edit.sub, edit.after);
        }
    }
    if (!sub_edited) {
        return plain;
    }
    var text = Devices.render_pairs (pairs);
    return text != "" ? text : null;
}

}
