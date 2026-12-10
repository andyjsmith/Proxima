/* The hand-written JSON: it reads what Proxmox sends and writes settings.json
 * the way Proxima 1.x did, so the two builds can share the file. */

using Proxima;

void test_writes_like_1x () {
    try {
        var value = JsonValue.parse (
            """{"b": [1, 2.5, {"z": null, "a": true}], "a": "h\u00e9llo \ud83d\ude00 \"q\" \\ \n\u007f",""" +
            """ "e": {}, "f": [], "n": -0.1, "big": 1e100, "small": 1e-05, "third": 0.3333333333333333}""");
        // Exactly json.dumps(..., indent=2, sort_keys=True), captured from 1.x.
        var expected = "{\n  \"a\": \"h\\u00e9llo \\ud83d\\ude00 \\\"q\\\" \\\\ \\n\\u007f\",\n  \"b\": [\n    1,\n    2.5,\n    {\n      \"a\": true,\n      \"z\": null\n    }\n  ],\n  \"big\": 1e+100,\n  \"e\": {},\n  \"f\": [],\n  \"n\": -0.1,\n  \"small\": 1e-05,\n  \"third\": 0.3333333333333333\n}";
        assert_cmpstr (value.write (true, 2), CompareOperator.EQ, expected);
    } catch (JsonError e) {
        assert_not_reached ();
    }
}

void test_keeps_key_order () {
    try {
        var value = JsonValue.parse ("{\"z\": 1, \"a\": 2, \"m\": 3}");
        assert_cmpstr (value.write (), CompareOperator.EQ, "{\"z\":1,\"a\":2,\"m\":3}");
        assert_cmpstr (value.write (true), CompareOperator.EQ, "{\"a\":2,\"m\":3,\"z\":1}");
    } catch (JsonError e) {
        assert_not_reached ();
    }
}

void test_reads_a_proxmox_reply () {
    try {
        var reply = JsonValue.parse ("""{"data":[{"vmid":100,"name":"web","cpu":0.0123,"template":0,"maxmem":"2147483648","uptime":null}]}""");
        var row = reply.get_array ("data").at (0);
        assert (row.get_int ("vmid") == 100);
        assert_cmpstr (row.get_str ("name"), CompareOperator.EQ, "web");
        assert (row.get_double ("cpu") == 0.0123);
        assert (!row.get_bool ("template"));
        // Numbers as strings, and nulls, read the way int(x or 0) did.
        assert (row.get_int ("maxmem") == 2147483648);
        assert (row.get_int ("uptime") == 0);
        assert (row.get_int ("missing", 7) == 7);
    } catch (JsonError e) {
        assert_not_reached ();
    }
}

void test_rejects_malformed_input () {
    string[] bad = { "", "{", "[1,]", "{\"a\" 1}", "\"open", "tru", "{} x", "[\"\\q\"]" };
    foreach (unowned string text in bad) {
        try {
            JsonValue.parse (text);
            Test.message ("accepted: %s", text);
            Test.fail ();
        } catch (JsonError e) {
        }
    }
}

void test_unicode_round_trip () {
    try {
        var value = JsonValue.parse ("\"caf\\u00e9 \\ud83d\\ude00\"");
        assert_cmpstr (value.as_string (), CompareOperator.EQ, "café 😀");
        var back = JsonValue.parse (value.write ());
        assert_cmpstr (back.as_string (), CompareOperator.EQ, "café 😀");
    } catch (JsonError e) {
        assert_not_reached ();
    }
}

void test_deep_nesting_is_refused () {
    var text = string.nfill (10000, '[');
    try {
        JsonValue.parse (text);
        assert_not_reached ();
    } catch (JsonError e) {
        assert ("deep" in e.message);
    }
}

void test_invalid_utf8_is_replaced () {
    // A journal line with a stray Latin-1 byte, as journald can hand over.
    uint8[] raw = { '[', '"', 'o', 'k', '"', ',', '"', 'c', 'a', 'f', 0xe9, '"', ']' };
    try {
        var value = JsonValue.parse_bytes (new Bytes (raw));
        var items = value.string_items ();
        assert (items.length == 2);
        assert (items[0] == "ok");
        assert (items[1] == "caf�");
    } catch (JsonError e) {
        assert_not_reached ();
    }
}

int main (string[] args) {
    Test.init (ref args);
    Test.add_func ("/json/writes-like-1x", test_writes_like_1x);
    Test.add_func ("/json/keeps-key-order", test_keeps_key_order);
    Test.add_func ("/json/reads-a-proxmox-reply", test_reads_a_proxmox_reply);
    Test.add_func ("/json/rejects-malformed-input", test_rejects_malformed_input);
    Test.add_func ("/json/unicode-round-trip", test_unicode_round_trip);
    Test.add_func ("/json/deep-nesting-is-refused", test_deep_nesting_is_refused);
    Test.add_func ("/json/invalid-utf8-is-replaced", test_invalid_utf8_is_replaced);
    return Test.run ();
}
