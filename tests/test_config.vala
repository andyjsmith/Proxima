/* Settings: the same file, read and written the same way, as Proxima 1.x
 * version. */

using Proxima;

string fixture (string name) {
    return Path.build_filename (Environment.get_variable ("PROXIMA_FIXTURES"), name);
}

void fresh_config_dir () {
    var dir = Config.config_dir ();
    FileUtils.unlink (Path.build_filename (dir, "settings.json"));
}

void test_defaults_match_1x_byte_for_byte () {
    string expected;
    try {
        FileUtils.get_contents (fixture ("default-settings.json"), out expected);
    } catch (FileError e) {
        assert_not_reached ();
    }
    var config = new Config ();
    assert_cmpstr (config.data.write (true, 2), CompareOperator.EQ, expected.replace ("\r\n", "\n"));
}

void test_unknown_keys_are_dropped () {
    try {
        var config = new Config (JsonValue.parse ("{\"verify_ssl\": false, \"color_mode\": \"dark\"}"));
        assert (!config.data.has ("verify_ssl"));
        assert_cmpstr (config.get_string ("color_mode"), CompareOperator.EQ, "dark");
    } catch (JsonError e) {
        assert_not_reached ();
    }
}

void test_old_font_backend_is_migrated () {
    try {
        var old = new Config (JsonValue.parse ("{\"font_backend\": \"default\"}"));
        assert_cmpstr (old.get_string ("font_backend"), CompareOperator.EQ, "fontconfig");
        assert (old.get_int ("config_version") == CONFIG_VERSION);

        // A choice made after version 1 existed is a deliberate one.
        var chosen = new Config (JsonValue.parse ("{\"config_version\": 1, \"font_backend\": \"default\"}"));
        assert_cmpstr (chosen.get_string ("font_backend"), CompareOperator.EQ, "default");
    } catch (JsonError e) {
        assert_not_reached ();
    }
}

void test_save_and_load_round_trip () {
    fresh_config_dir ();
    var config = new Config ();
    config.set_string ("color_mode", "dark");
    config.set_int ("sidebar_width", 333);
    config.get_object ("guest_prefs").set ("pve/qemu/100", JsonValue.new_object ());
    assert (config.save ());

    var loaded = Config.load ();
    assert_cmpstr (loaded.get_string ("color_mode"), CompareOperator.EQ, "dark");
    assert (loaded.get_int ("sidebar_width") == 333);
    assert (loaded.get_object ("guest_prefs").has ("pve/qemu/100"));
    assert (!FileUtils.test (Path.build_filename (Config.config_dir (), "settings.tmp"), FileTest.EXISTS));
}

void test_a_broken_file_gives_defaults () {
    fresh_config_dir ();
    DirUtils.create_with_parents (Config.config_dir (), 0755);
    try {
        FileUtils.set_contents (Config.config_file (), "{ not json");
    } catch (FileError e) {
        assert_not_reached ();
    }
    var config = Config.load ();
    assert_cmpstr (config.get_string ("color_mode"), CompareOperator.EQ, "system");
}

void test_no_way_to_switch_certificate_checking_off () {
    // The prompt is the answer to a self-signed server; an option to skip it
    // is set once and forgotten on the connection carrying root credentials.
    assert (!new Config ().data.has ("verify_ssl"));
}

void test_decoder_demotion_keeps_existing_ranks () {
    var fresh = Proxima.demoted_decoder_ranks (null);
    assert (fresh.has_prefix ("d3d11h264dec:NONE,"));
    assert (fresh.has_suffix ("vtdec_hw:NONE"));
    var kept = Proxima.demoted_decoder_ranks ("vp8dec:PRIMARY");
    assert (kept.has_prefix ("vp8dec:PRIMARY,d3d11h264dec:NONE"));
}

int main (string[] args) {
    Test.init (ref args);
    // These tests trigger warnings on purpose (a broken file, a refused
    // certificate); only a critical is a failure.
    Log.set_always_fatal (LogLevelFlags.LEVEL_ERROR | LogLevelFlags.LEVEL_CRITICAL);
    Test.add_func ("/config/defaults-match-1x-byte-for-byte", test_defaults_match_1x_byte_for_byte);
    Test.add_func ("/config/unknown-keys-are-dropped", test_unknown_keys_are_dropped);
    Test.add_func ("/config/old-font-backend-is-migrated", test_old_font_backend_is_migrated);
    Test.add_func ("/config/save-and-load-round-trip", test_save_and_load_round_trip);
    Test.add_func ("/config/a-broken-file-gives-defaults", test_a_broken_file_gives_defaults);
    Test.add_func ("/config/no-way-to-switch-certificate-checking-off", test_no_way_to_switch_certificate_checking_off);
    Test.add_func ("/config/decoder-demotion-keeps-existing-ranks", test_decoder_demotion_keeps_existing_ranks);
    return Test.run ();
}
