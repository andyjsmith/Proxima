/* DES and the VNC password response. The expected responses were produced
 * by Proxima 1.x. */

using Proxima;

void test_standard_vector () {
    // The textbook example every DES implementation is checked against.
    var cipher = Des.encrypt_ecb (hex ("133457799BBCDFF1"), hex ("0123456789ABCDEF"));
    assert (Memory.cmp (cipher, hex ("85e813540f0ab405"), 8) == 0);
}

void check_response (string password, uint8[] challenge, string expected) {
    var response = Des.vnc_response (password, challenge);
    assert (response.length == 16);
    assert (Memory.cmp (response, hex (expected), 16) == 0);
}

void test_vnc_response_matches_1x () {
    var counting = new uint8[16];
    var later = new uint8[16];
    for (int i = 0; i < 16; i++) {
        counting[i] = (uint8) i;
        later[i] = (uint8) (i + 16);
    }
    check_response ("secret", counting, "ee22539f33a5983ec12f9c2edbc995dd");
    // Only the first eight characters count.
    check_response ("a longer password", later, "bb41fa37ffdb54da37909aa36ef79d7d");
    // Latin-1, not UTF-8: one byte per accented letter.
    check_response ("pässwörd", new uint8[16], "ea79993603a0f19aea79993603a0f19a");
}

void test_the_key_is_padded_and_bit_reversed () {
    var key = Des.vnc_key ("a");
    assert (key.length == 8);
    assert (key[0] == 0x86);  // 'a' is 0x61, 01100001 reversed
    for (int i = 1; i < 8; i++) {
        assert (key[i] == 0);
    }
}

int main (string[] args) {
    Test.init (ref args);
    Test.add_func ("/des/standard-vector", test_standard_vector);
    Test.add_func ("/des/vnc-response-matches-1x", test_vnc_response_matches_1x);
    Test.add_func ("/des/key-is-padded-and-bit-reversed", test_the_key_is_padded_and_bit_reversed);
    return Test.run ();
}
