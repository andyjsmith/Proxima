/* JSON, read and written by hand.
 *
 * Proxima 1.x used Python's json module. GLib has no
 * JSON of its own, and json-glib would be a new library in every bundle for
 * the sake of two small jobs: reading API replies and reading and writing
 * settings.json. So it is written out here instead.
 *
 * Two promises matter more than the rest:
 *
 *   * Objects keep their keys in the order they arrived. Nothing depends on
 *     it for correctness, but a settings file that reshuffles itself on every
 *     save is a settings file nobody can diff.
 *   * write() with sort_keys and an indent of 2 produces what Python's
 *     json.dump(indent=2, sort_keys=True) does, byte for byte for anything
 *     a settings file holds. While the port is underway the two versions
 *     share one settings.json, and neither should rewrite the other's file
 *     just by opening it.
 */

namespace Proxima {

public errordomain JsonError {
    SYNTAX,
}

public enum JsonKind {
    NULL,
    BOOL,
    INT,
    DOUBLE,
    STRING,
    ARRAY,
    OBJECT,
}

public class JsonValue : Object {
    public JsonKind kind { get; private set; }

    private bool _bool;
    private int64 _int;
    private double _double;
    private string? _string;
    private GenericArray<JsonValue>? _items;
    private HashTable<string, JsonValue>? _members;
    private GenericArray<string>? _keys;

    private JsonValue (JsonKind kind) {
        this.kind = kind;
    }

    // -- construction ----------------------------------------------------

    public static JsonValue null_value () {
        return new JsonValue (JsonKind.NULL);
    }

    public static JsonValue from_bool (bool value) {
        var v = new JsonValue (JsonKind.BOOL);
        v._bool = value;
        return v;
    }

    public static JsonValue from_int (int64 value) {
        var v = new JsonValue (JsonKind.INT);
        v._int = value;
        return v;
    }

    public static JsonValue from_double (double value) {
        var v = new JsonValue (JsonKind.DOUBLE);
        v._double = value;
        return v;
    }

    public static JsonValue from_string (string value) {
        var v = new JsonValue (JsonKind.STRING);
        v._string = value;
        return v;
    }

    public static JsonValue new_array () {
        var v = new JsonValue (JsonKind.ARRAY);
        v._items = new GenericArray<JsonValue> ();
        return v;
    }

    public static JsonValue new_object () {
        var v = new JsonValue (JsonKind.OBJECT);
        v._members = new HashTable<string, JsonValue> (str_hash, str_equal);
        v._keys = new GenericArray<string> ();
        return v;
    }

    public static JsonValue from_strings (string[] values) {
        var array = new_array ();
        foreach (unowned string value in values) {
            array.append (from_string (value));
        }
        return array;
    }

    // -- what kind -------------------------------------------------------

    public bool is_null { get { return kind == JsonKind.NULL; } }
    public bool is_object { get { return kind == JsonKind.OBJECT; } }
    public bool is_array { get { return kind == JsonKind.ARRAY; } }
    public bool is_string { get { return kind == JsonKind.STRING; } }
    public bool is_number { get { return kind == JsonKind.INT || kind == JsonKind.DOUBLE; } }

    // -- reading a scalar ------------------------------------------------
    //
    // Lenient in the way 1.x was: `int(row.get("x") or 0)` takes
    // a number, a numeric string, a bool or nothing, and Proxmox sends all
    // four for the same field depending on the endpoint and the release.

    /* Truthiness as 1.x judged it: what `if value:` would decide. */
    public bool truthy () {
        switch (kind) {
        case JsonKind.NULL: return false;
        case JsonKind.BOOL: return _bool;
        case JsonKind.INT: return _int != 0;
        case JsonKind.DOUBLE: return _double != 0.0;
        case JsonKind.STRING: return _string.length > 0;
        case JsonKind.ARRAY: return _items.length > 0;
        default: return _keys.length > 0;
        }
    }

    public bool as_bool (bool fallback = false) {
        if (kind == JsonKind.NULL) {
            return fallback;
        }
        return truthy ();
    }

    public int64 as_int (int64 fallback = 0) {
        switch (kind) {
        case JsonKind.BOOL: return _bool ? 1 : 0;
        case JsonKind.INT: return _int;
        case JsonKind.DOUBLE: return (int64) _double;
        case JsonKind.STRING:
            double parsed;
            if (double.try_parse (_string.strip (), out parsed)) {
                return (int64) parsed;
            }
            return fallback;
        default: return fallback;
        }
    }

    public double as_double (double fallback = 0.0) {
        switch (kind) {
        case JsonKind.BOOL: return _bool ? 1.0 : 0.0;
        case JsonKind.INT: return (double) _int;
        case JsonKind.DOUBLE: return _double;
        case JsonKind.STRING:
            double parsed;
            if (double.try_parse (_string.strip (), out parsed)) {
                return parsed;
            }
            return fallback;
        default: return fallback;
        }
    }

    /* The value as text: a string as itself, a number or bool as Python's
     * str() would write it, anything else as the fallback. */
    public string as_string (string fallback = "") {
        switch (kind) {
        case JsonKind.STRING: return _string;
        case JsonKind.INT: return _int.to_string ();
        case JsonKind.DOUBLE: return format_double (_double);
        case JsonKind.BOOL: return _bool ? "True" : "False";
        default: return fallback;
        }
    }

    // -- arrays ----------------------------------------------------------

    public uint length {
        get {
            if (kind == JsonKind.ARRAY) {
                return _items.length;
            }
            if (kind == JsonKind.OBJECT) {
                return _keys.length;
            }
            return 0;
        }
    }

    public JsonValue? at (uint index) {
        if (kind != JsonKind.ARRAY || index >= _items.length) {
            return null;
        }
        return _items[index];
    }

    public void append (JsonValue value) {
        return_if_fail (kind == JsonKind.ARRAY);
        _items.add (value);
    }

    /* The elements, or nothing for anything that is not an array -- the
     * shape of `for row in (value or [])`. */
    public JsonValue[] items () {
        if (kind != JsonKind.ARRAY) {
            return {};
        }
        return _items.data;
    }

    public string[] string_items () {
        string[] result = {};
        foreach (var item in items ()) {
            if (item.is_string) {
                result += item.as_string ();
            }
        }
        return result;
    }

    // -- objects ---------------------------------------------------------

    public bool has (string key) {
        return kind == JsonKind.OBJECT && _members.contains (key);
    }

    public new JsonValue? get (string key) {
        if (kind != JsonKind.OBJECT) {
            return null;
        }
        return _members.lookup (key);
    }

    public new void set (string key, JsonValue value) {
        return_if_fail (kind == JsonKind.OBJECT);
        if (!_members.contains (key)) {
            _keys.add (key);
        }
        _members.insert (key, value);
    }

    public bool remove (string key) {
        if (kind != JsonKind.OBJECT || !_members.contains (key)) {
            return false;
        }
        _members.remove (key);
        for (uint i = 0; i < _keys.length; i++) {
            if (_keys[i] == key) {
                _keys.remove_index (i);
                break;
            }
        }
        return true;
    }

    public string[] keys () {
        if (kind != JsonKind.OBJECT) {
            return {};
        }
        string[] result = {};
        foreach (unowned string key in _keys.data) {
            result += key;
        }
        return result;
    }

    /* Member accessors in the shape of `row.get(key) or default`: a missing
     * key, a null and a falsy value all give the default. */
    public string get_str (string key, string fallback = "") {
        var value = this.get (key);
        if (value == null || !value.truthy ()) {
            return fallback;
        }
        return value.as_string (fallback);
    }

    public int64 get_int (string key, int64 fallback = 0) {
        var value = this.get (key);
        if (value == null || !value.truthy ()) {
            return fallback;
        }
        return value.as_int (fallback);
    }

    public double get_double (string key, double fallback = 0.0) {
        var value = this.get (key);
        if (value == null || !value.truthy ()) {
            return fallback;
        }
        return value.as_double (fallback);
    }

    public bool get_bool (string key, bool fallback = false) {
        var value = this.get (key);
        if (value == null || value.is_null) {
            return fallback;
        }
        return value.truthy ();
    }

    /* A member that is itself an object, or an empty one: `row.get(k) or {}`. */
    public JsonValue get_object (string key) {
        var value = this.get (key);
        if (value == null || !value.is_object) {
            return new_object ();
        }
        return value;
    }

    public JsonValue get_array (string key) {
        var value = this.get (key);
        if (value == null || !value.is_array) {
            return new_array ();
        }
        return value;
    }

    // -- copying ---------------------------------------------------------

    public JsonValue deep_copy () {
        switch (kind) {
        case JsonKind.ARRAY:
            var array = new_array ();
            foreach (var item in _items.data) {
                array.append (item.deep_copy ());
            }
            return array;
        case JsonKind.OBJECT:
            var object = new_object ();
            foreach (unowned string key in _keys.data) {
                object.set (key, _members.lookup (key).deep_copy ());
            }
            return object;
        default:
            var copy = new JsonValue (kind);
            copy._bool = _bool;
            copy._int = _int;
            copy._double = _double;
            copy._string = _string;
            return copy;
        }
    }

    public bool equal (JsonValue other) {
        return write (true, -1) == other.write (true, -1);
    }

    // -- writing ---------------------------------------------------------

    /* indent -1 is the compact form Python writes with separators=(",",":")
     * -- used for comparing, never for a file. INLINE is plain json.dumps():
     * one line, ", " and ": ". indent >= 0 matches json.dumps(indent=n):
     * ", " is ",\n" plus the indent and ": " after keys. */
    public const int INLINE = -2;

    public string write (bool sort_keys = false, int indent = -1) {
        var buf = new StringBuilder ();
        write_to (buf, sort_keys, indent, 0);
        return buf.str;
    }

    private void write_to (StringBuilder buf, bool sort_keys, int indent, int depth) {
        switch (kind) {
        case JsonKind.NULL:
            buf.append ("null");
            break;
        case JsonKind.BOOL:
            buf.append (_bool ? "true" : "false");
            break;
        case JsonKind.INT:
            buf.append (_int.to_string ());
            break;
        case JsonKind.DOUBLE:
            buf.append (format_double (_double));
            break;
        case JsonKind.STRING:
            write_string (buf, _string);
            break;
        case JsonKind.ARRAY:
            if (_items.length == 0) {
                buf.append ("[]");
                break;
            }
            buf.append_c ('[');
            for (uint i = 0; i < _items.length; i++) {
                if (i > 0) {
                    buf.append (indent == INLINE ? ", " : ",");
                }
                newline (buf, indent, depth + 1);
                _items[i].write_to (buf, sort_keys, indent, depth + 1);
            }
            newline (buf, indent, depth);
            buf.append_c (']');
            break;
        case JsonKind.OBJECT:
            if (_keys.length == 0) {
                buf.append ("{}");
                break;
            }
            string[] order = keys ();
            if (sort_keys) {
                sort_strings (order);
            }
            buf.append_c ('{');
            for (int i = 0; i < order.length; i++) {
                if (i > 0) {
                    buf.append (indent == INLINE ? ", " : ",");
                }
                newline (buf, indent, depth + 1);
                write_string (buf, order[i]);
                buf.append (indent >= 0 || indent == INLINE ? ": " : ":");
                _members.lookup (order[i]).write_to (buf, sort_keys, indent, depth + 1);
            }
            newline (buf, indent, depth);
            buf.append_c ('}');
            break;
        }
    }

    private static void newline (StringBuilder buf, int indent, int depth) {
        if (indent < 0) {
            return;
        }
        buf.append_c ('\n');
        for (int i = 0; i < indent * depth; i++) {
            buf.append_c (' ');
        }
    }

    /* Python sorts str keys by code point; strcmp on UTF-8 gives the same
     * order, which is the point of using it rather than a collation. */
    private static void sort_strings (string[] values) {
        for (int i = 1; i < values.length; i++) {
            string current = values[i];
            int j = i - 1;
            while (j >= 0 && strcmp (values[j], current) > 0) {
                values[j + 1] = values[j];
                j--;
            }
            values[j + 1] = current;
        }
    }

    /* Python's json escapes everything outside ASCII by default
     * (ensure_ascii=True), as \uXXXX with surrogate pairs above the BMP. */
    private static void write_string (StringBuilder buf, string value) {
        buf.append_c ('"');
        unichar c;
        int index = 0;
        while (value.get_next_char (ref index, out c)) {
            switch (c) {
            case '"': buf.append ("\\\""); break;
            case '\\': buf.append ("\\\\"); break;
            case '\n': buf.append ("\\n"); break;
            case '\r': buf.append ("\\r"); break;
            case '\t': buf.append ("\\t"); break;
            case '\b': buf.append ("\\b"); break;
            case '\f': buf.append ("\\f"); break;
            default:
                if (c < 0x20 || (c >= 0x7f && c <= 0xffff)) {
                    buf.append_printf ("\\u%04x", (uint) c);
                } else if (c > 0xffff) {
                    uint v = (uint) c - 0x10000;
                    buf.append_printf ("\\u%04x\\u%04x", 0xd800 + (v >> 10), 0xdc00 + (v & 0x3ff));
                } else {
                    buf.append_unichar (c);
                }
                break;
            }
        }
        buf.append_c ('"');
    }

    /* repr() of a float: the shortest text that reads back as the same
     * number, always with a decimal point or exponent. */
    public static string format_double (double value) {
        if (value.is_nan ()) {
            return "NaN";
        }
        if (value.is_infinity () != 0) {
            return value > 0 ? "Infinity" : "-Infinity";
        }
        char[] buffer = new char[double.DTOSTR_BUF_SIZE];
        string text = "";
        for (int precision = 1; precision <= 17; precision++) {
            text = value.format (buffer, "%." + precision.to_string () + "g");
            if (double.parse (text) == value) {
                break;
            }
        }
        if (!("." in text) && !("e" in text) && !("n" in text)) {
            text += ".0";
        }
        return text;
    }

    // -- reading ---------------------------------------------------------

    public static JsonValue parse (string text) throws JsonError {
        var reader = new JsonReader (text);
        return reader.read_document ();
    }

    public static JsonValue parse_bytes (Bytes data) throws JsonError {
        unowned uint8[] raw = data.get_data ();
        var text = new StringBuilder.sized (raw.length + 1);
        text.append_len ((string) raw, raw.length);
        // A server's text can hold bytes that are not UTF-8 (a journal line
        // from a misbehaving program, a file name in another encoding).
        // They become U+FFFD rather than costing the whole reply.
        if (!text.str.validate ()) {
            return parse (text.str.make_valid ());
        }
        return parse (text.str);
    }
}

private class JsonReader {
    private unowned string text;
    private int pos = 0;
    private int depth = 0;

    // Deep enough for anything Proxmox sends, shallow enough that a hostile
    // reply cannot run the stack buf.
    private const int MAX_DEPTH = 512;

    public JsonReader (string text) {
        this.text = text;
    }

    public JsonValue read_document () throws JsonError {
        var value = read_value ();
        skip_space ();
        if (pos < text.length) {
            throw error ("unexpected text after the value");
        }
        return value;
    }

    private JsonError error (string what) {
        return new JsonError.SYNTAX ("%s at offset %d", what, pos);
    }

    private void skip_space () {
        while (pos < text.length) {
            char c = text[pos];
            if (c != ' ' && c != '\t' && c != '\n' && c != '\r') {
                break;
            }
            pos++;
        }
    }

    private bool take (string literal) {
        if (text.substring (pos, int.min (literal.length, text.length - pos)) == literal) {
            pos += literal.length;
            return true;
        }
        return false;
    }

    private JsonValue read_value () throws JsonError {
        skip_space ();
        if (pos >= text.length) {
            throw error ("unexpected end of input");
        }
        char c = text[pos];
        switch (c) {
        case '{': return read_object ();
        case '[': return read_array ();
        case '"': return JsonValue.from_string (read_string ());
        case 't':
            if (take ("true")) return JsonValue.from_bool (true);
            break;
        case 'f':
            if (take ("false")) return JsonValue.from_bool (false);
            break;
        case 'n':
            if (take ("null")) return JsonValue.null_value ();
            break;
        // Python's reader accepts these and its writer produces them, so a
        // settings file can contain them.
        case 'N':
            if (take ("NaN")) return JsonValue.from_double (double.NAN);
            break;
        case 'I':
            if (take ("Infinity")) return JsonValue.from_double (double.INFINITY);
            break;
        default:
            if (c == '-' && take ("-Infinity")) {
                return JsonValue.from_double (-double.INFINITY);
            }
            if (c == '-' || (c >= '0' && c <= '9')) {
                return read_number ();
            }
            break;
        }
        throw error ("unexpected character");
    }

    private JsonValue read_object () throws JsonError {
        if (++depth > MAX_DEPTH) {
            throw error ("nested too deeply");
        }
        pos++; // {
        var object = JsonValue.new_object ();
        skip_space ();
        if (pos < text.length && text[pos] == '}') {
            pos++;
            depth--;
            return object;
        }
        while (true) {
            skip_space ();
            if (pos >= text.length || text[pos] != '"') {
                throw error ("expected a key");
            }
            string key = read_string ();
            skip_space ();
            if (pos >= text.length || text[pos] != ':') {
                throw error ("expected ':'");
            }
            pos++;
            object.set (key, read_value ());
            skip_space ();
            if (pos < text.length && text[pos] == ',') {
                pos++;
                continue;
            }
            if (pos < text.length && text[pos] == '}') {
                pos++;
                break;
            }
            throw error ("expected ',' or '}'");
        }
        depth--;
        return object;
    }

    private JsonValue read_array () throws JsonError {
        if (++depth > MAX_DEPTH) {
            throw error ("nested too deeply");
        }
        pos++; // [
        var array = JsonValue.new_array ();
        skip_space ();
        if (pos < text.length && text[pos] == ']') {
            pos++;
            depth--;
            return array;
        }
        while (true) {
            array.append (read_value ());
            skip_space ();
            if (pos < text.length && text[pos] == ',') {
                pos++;
                continue;
            }
            if (pos < text.length && text[pos] == ']') {
                pos++;
                break;
            }
            throw error ("expected ',' or ']'");
        }
        depth--;
        return array;
    }

    private JsonValue read_number () throws JsonError {
        int start = pos;
        bool is_float = false;
        if (text[pos] == '-') {
            pos++;
        }
        while (pos < text.length) {
            char c = text[pos];
            if (c >= '0' && c <= '9') {
                pos++;
            } else if (c == '.' || c == 'e' || c == 'E' || c == '+' || c == '-') {
                is_float = true;
                pos++;
            } else {
                break;
            }
        }
        string literal = text.substring (start, pos - start);
        if (!is_float) {
            int64 whole;
            if (int64.try_parse (literal, out whole, null, 10)) {
                return JsonValue.from_int (whole);
            }
            // Too big for 64 bits: Python would keep it exact; a double is
            // the closest this gets, and nothing Proxmox sends is that big.
        }
        double value;
        if (!double.try_parse (literal, out value)) {
            pos = start;
            throw error ("malformed number");
        }
        return JsonValue.from_double (value);
    }

    private string read_string () throws JsonError {
        pos++; // opening quote
        var buf = new StringBuilder ();
        while (true) {
            if (pos >= text.length) {
                throw error ("unterminated string");
            }
            char c = text[pos];
            if (c == '"') {
                pos++;
                break;
            }
            if (c == '\\') {
                pos++;
                if (pos >= text.length) {
                    throw error ("unterminated escape");
                }
                char e = text[pos++];
                switch (e) {
                case '"': buf.append_c ('"'); break;
                case '\\': buf.append_c ('\\'); break;
                case '/': buf.append_c ('/'); break;
                case 'b': buf.append_c ('\b'); break;
                case 'f': buf.append_c ('\f'); break;
                case 'n': buf.append_c ('\n'); break;
                case 'r': buf.append_c ('\r'); break;
                case 't': buf.append_c ('\t'); break;
                case 'u':
                    uint unit = read_hex4 ();
                    if (unit >= 0xd800 && unit <= 0xdbff && pos + 1 < text.length
                        && text[pos] == '\\' && text[pos + 1] == 'u') {
                        int saved = pos;
                        pos += 2;
                        uint low = read_hex4 ();
                        if (low >= 0xdc00 && low <= 0xdfff) {
                            unit = 0x10000 + ((unit - 0xd800) << 10) + (low - 0xdc00);
                        } else {
                            pos = saved;
                        }
                    }
                    if (unit >= 0xd800 && unit <= 0xdfff) {
                        unit = 0xfffd; // a lone surrogate has no UTF-8 spelling
                    }
                    buf.append_unichar ((unichar) unit);
                    break;
                default:
                    throw error ("unknown escape");
                }
                continue;
            }
            buf.append_c (c);
            pos++;
        }
        return buf.str;
    }

    private uint read_hex4 () throws JsonError {
        if (pos + 4 > text.length) {
            throw error ("short \\u escape");
        }
        uint value = 0;
        for (int i = 0; i < 4; i++) {
            int digit = text[pos + i].xdigit_value ();
            if (digit < 0) {
                throw error ("bad \\u escape");
            }
            value = value * 16 + digit;
        }
        pos += 4;
        return value;
    }
}

}
