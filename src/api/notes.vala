/* Client metadata kept in a guest's notes.
 *
 * Proxmox has no folders and no per-guest storage for a client's settings,
 * but every guest has a free-text description. A delimited block is carved
 * out of it:
 *
 *     =====BEGIN PROXIMA=====
 *     {"folder": ["Production", "Customer A"]}
 *     =====END PROXIMA=====
 *
 * Rules for not destroying somebody's notes:
 *
 *   - the block is found wherever it is, so text after it survives;
 *   - writing replaces the block in place, or appends one;
 *   - a malformed block is treated as absent, never reinterpreted.
 *
 * The block is written exactly as Proxima 1.x wrote it,
 * so the two builds do not rewrite each other's notes. */

namespace Proxima.Notes {

public const string BEGIN = "=====BEGIN PROXIMA=====";
public const string END = "=====END PROXIMA=====";

private Regex? block_regex = null;

private unowned Regex block () {
    if (block_regex == null) {
        try {
            block_regex = new Regex (Regex.escape_string (BEGIN) + "\\s*(?P<body>.*?)\\s*" + Regex.escape_string (END),
                                     RegexCompileFlags.DOTALL);
        } catch (RegexError e) {
            error ("notes pattern: %s", e.message);
        }
    }
    return block_regex;
}

/* Collapse the blank lines left behind by removing a block. */
private string tidy (string text) {
    try {
        var collapsed = new Regex ("\\n{3,}");
        return collapsed.replace (text, -1, 0, "\n\n").strip ();
    } catch (RegexError e) {
        return text.strip ();
    }
}

private bool find (string text, out int start, out int end, out string body) {
    MatchInfo match;
    start = end = 0;
    body = "";
    if (!block ().match (text, 0, out match)) {
        return false;
    }
    match.fetch_pos (0, out start, out end);
    body = match.fetch_named ("body") ?? "";
    return true;
}

/* The metadata object, and the notes with the block removed. */
public JsonValue parse (string? notes, out string remainder) {
    var text = notes ?? "";
    int start, end;
    string body;
    if (!find (text, out start, out end, out body)) {
        remainder = text.strip ();
        return JsonValue.new_object ();
    }
    JsonValue data;
    try {
        data = JsonValue.parse (body != "" ? body : "{}");
        if (!data.is_object) {
            data = JsonValue.new_object ();
        }
    } catch (JsonError e) {
        // A corrupt block is left alone: guessing is worse than ignoring.
        data = JsonValue.new_object ();
    }
    remainder = tidy (text.substring (0, start) + text.substring (end));
    return data;
}

public string render (JsonValue metadata) {
    return "%s\n%s\n%s".printf (BEGIN, metadata.write (true, JsonValue.INLINE), END);
}

/* Metadata written into notes, everything else preserved. Empty metadata
 * removes the block rather than leaving an inert marker. */
public string update (string? notes, JsonValue metadata) {
    var text = notes ?? "";
    int start, end;
    string body;
    var found = find (text, out start, out end, out body);

    if (metadata.length == 0) {
        if (!found) {
            return text.strip ();
        }
        return tidy (text.substring (0, start) + text.substring (end));
    }
    var rendered = render (metadata);
    if (found) {
        return tidy (text.substring (0, start) + rendered + text.substring (end));
    }
    return text.strip () != "" ? (text.strip () + "\n\n" + rendered).strip () : rendered;
}

private string part_text (JsonValue part) {
    switch (part.kind) {
    case JsonKind.STRING: return part.as_string ();
    case JsonKind.INT: return part.as_int ().to_string ();
    case JsonKind.DOUBLE: return JsonValue.format_double (part.as_double ());
    case JsonKind.BOOL: return part.as_bool () ? "True" : "False";
    default: return "";
    }
}

// -- folders ----------------------------------------------------------

public string[] folder_of (string? notes) {
    string remainder;
    var metadata = parse (notes, out remainder);
    var path = metadata.get ("folder");
    string[] parts = {};
    if (path == null || !path.is_array) {
        return parts;
    }
    foreach (var part in path.items ()) {
        var text = part_text (part);
        if (text.strip () != "") {
            parts += text;
        }
    }
    return parts;
}

public string with_folder (string? notes, string[] path) {
    string remainder;
    var metadata = parse (notes, out remainder);
    if (path.length > 0) {
        metadata.set ("folder", JsonValue.from_strings (path));
    } else {
        metadata.remove ("folder");
    }
    return update (notes, metadata);
}

// -- per-guest settings -----------------------------------------------
//
// Settings that belong to the guest -- everyone who opens it gets the same
// answer -- so they live on the server, beside the folder. Anything about
// the machine you are sitting at is in Config's local defaults instead.

public const string[] SETTING_NAMES = { "clipboard", "file_transfer", "protocol", "folder_sharing" };

// Used to live here and moved to local storage. Read back when present so a
// guest configured before the move keeps its choice; never written.
public const string[] MOVED_TO_LOCAL = { "audio", "microphone" };

public string setting_default (string name) {
    switch (name) {
    case "clipboard": return "enabled";
    case "file_transfer": return "enabled";
    case "protocol": return "default";
    case "folder_sharing": return "disabled";
    default: return "";
    }
}

public HashTable<string, string> default_settings () {
    var settings = new HashTable<string, string> (str_hash, str_equal);
    foreach (var name in SETTING_NAMES) {
        settings.insert (name, setting_default (name));
    }
    return settings;
}

private string clipboard_alias (string value) {
    switch (value) {
    case "bidirectional":
    case "on":
    case "true":
        return "enabled";
    case "off":
    case "false":
        return "disabled";
    default:
        return value;
    }
}

/* A stored settings object, cleaned up and completed from the defaults. A
 * moved value is passed through as found, with no default filled in, so
 * "absent" and "chosen once" stay distinguishable for the migration. */
public HashTable<string, string> normalise_settings (JsonValue? stored) {
    var settings = default_settings ();
    if (stored == null || !stored.is_object) {
        return settings;
    }
    string[] names = SETTING_NAMES;
    foreach (var moved in MOVED_TO_LOCAL) {
        names += moved;
    }
    foreach (var name in names) {
        var value = stored.get (name);
        if (value == null || value.is_null) {
            continue;
        }
        var text = part_text (value).strip ().down ();
        if (name == "clipboard") {
            text = clipboard_alias (text);
        }
        settings.insert (name, text);
    }
    return settings;
}

public HashTable<string, string> settings_of (string? notes) {
    string remainder;
    var metadata = parse (notes, out remainder);
    return normalise_settings (metadata.get ("settings"));
}

/* Values at their default are dropped, so a guest left alone never grows
 * a settings block and one reset to the defaults loses it again. */
public string with_settings (string? notes, HashTable<string, string> settings) {
    string remainder;
    var metadata = parse (notes, out remainder);
    var trimmed = JsonValue.new_object ();
    foreach (var name in SETTING_NAMES) {
        var value = settings.lookup (name);
        if (value != null && value != setting_default (name)) {
            trimmed.set (name, JsonValue.from_string (value));
        }
    }
    if (trimmed.length > 0) {
        metadata.set ("settings", trimmed);
    } else {
        metadata.remove ("settings");
    }
    return update (notes, metadata);
}

}
