/* The update check's version comparison and notes flattening, with the cases
 * 1.x was held to. */

using Proxima;

void test_a_newer_release_is_offered () {
    string[,] cases = {
        { "0.2.0", "0.1.0" },
        { "0.1.1", "0.1.0" },
        { "1.0.0", "0.9.9" },
        { "0.1.10", "0.1.9" },
        { "v0.2.0", "0.1.0" },
        { "0.2.0", "0.2.0-rc1" },
    };
    for (int i = 0; i < cases.length[0]; i++) {
        assert (Update.is_newer (cases[i, 0], cases[i, 1]));
    }
}

void test_nothing_else_is_offered () {
    string[,] cases = {
        { "0.1.0", "0.1.0" },
        { "0.1.0", "0.2.0" },
        { "0.2", "0.2.0" },
        { "0.2.0-rc1", "0.2.0" },
        { "", "0.1.0" },
        { "garbage", "0.1.0" },
        { "0.2.0", "0.0.0+unknown" },
    };
    for (int i = 0; i < cases.length[0]; i++) {
        assert (!Update.is_newer (cases[i, 0], cases[i, 1]));
    }
}

void test_build_metadata_is_not_part_of_the_version () {
    int64[] with_build, without;
    bool a, b;
    assert (Update.parse_version ("0.1.0+g1234", out with_build, out a));
    assert (Update.parse_version ("0.1.0", out without, out b));
    for (int i = 0; i < 4; i++) {
        assert (with_build[i] == without[i]);
    }
}

void test_the_setting_switches_the_automatic_check_off () {
    var config = new Config ();
    config.set_bool ("check_updates", false);
    assert (!Update.should_check (config, true));
    // Asking by hand always gets an answer.
    assert (Update.should_check (config, false));
}

void test_a_development_build_never_checks_by_itself () {
    var config = new Config ();
    config.set_bool ("check_updates", true);
    Update.development_build = true;
    assert (!Update.should_check (config, true));
    assert (Update.should_check (config, false));
    Update.development_build = false;
}

void test_release_notes_are_flattened () {
    var notes = Update.plain_notes ("## What's New\n- **Faster** consoles\n* A [link](https://example.com) to somewhere\n`code`\n");
    assert (!("##" in notes));
    assert (!("**" in notes));
    assert (!("`" in notes));
    assert ("• Faster consoles" in notes);
    assert ("• A link to somewhere" in notes);
    assert (!("https://example.com" in notes));
}

void test_empty_and_long_notes () {
    assert (Update.plain_notes ("").strip () != "");
    var flattened = Update.plain_notes (string.nfill (20000, 'x'), 100);
    assert (flattened.length < 200);
    assert ("truncated" in flattened);
}

int main (string[] args) {
    Test.init (ref args);
    Log.set_always_fatal (LogLevelFlags.LEVEL_ERROR | LogLevelFlags.LEVEL_CRITICAL);
    Test.add_func ("/update/newer", test_a_newer_release_is_offered);
    Test.add_func ("/update/not-newer", test_nothing_else_is_offered);
    Test.add_func ("/update/build-metadata", test_build_metadata_is_not_part_of_the_version);
    Test.add_func ("/update/setting-off", test_the_setting_switches_the_automatic_check_off);
    Test.add_func ("/update/development-build", test_a_development_build_never_checks_by_itself);
    Test.add_func ("/update/notes-flattened", test_release_notes_are_flattened);
    Test.add_func ("/update/notes-empty-and-long", test_empty_and_long_notes);
    return Test.run ();
}
