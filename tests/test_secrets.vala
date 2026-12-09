/* Saved passwords: recoverable, and in 1.x's format. */

using Proxima;

void test_round_trip () {
    foreach (unowned string password in new string[] { "hunter2", "pässwörd ✓", " spaced " }) {
        var stored = Secrets.encode (password);
        assert (stored.has_prefix (Secrets.is_secure () ? "dpapi:" : "plain:"));
        assert (!(password in stored));
        assert_cmpstr (Secrets.decode (stored), CompareOperator.EQ, password);
    }
}

void test_empty_and_garbage () {
    assert_cmpstr (Secrets.encode (""), CompareOperator.EQ, "");
    assert_cmpstr (Secrets.decode (""), CompareOperator.EQ, "");
    assert_cmpstr (Secrets.decode ("nonsense"), CompareOperator.EQ, "");
    assert_cmpstr (Secrets.decode ("rot13:abc"), CompareOperator.EQ, "");
}

void test_reads_what_1x_stored () {
    // base64.b64encode(b"hunter2"), as 1.x wrote it.
    assert_cmpstr (Secrets.decode ("plain:aHVudGVyMg=="), CompareOperator.EQ, "hunter2");
}

int main (string[] args) {
    Test.init (ref args);
    Test.add_func ("/secrets/round-trip", test_round_trip);
    Test.add_func ("/secrets/empty-and-garbage", test_empty_and_garbage);
    Test.add_func ("/secrets/reads-what-1x-stored", test_reads_what_1x_stored);
    return Test.run ();
}
