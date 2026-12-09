/* Log files: one per run, pruned by run rather than by file. */

using Proxima;

string scratch_dir () {
    try {
        return DirUtils.make_tmp ("proxima-logs-XXXXXX");
    } catch (FileError e) {
        assert_not_reached ();
    }
}

void touch (string dir, string name) {
    try {
        FileUtils.set_contents (Path.build_filename (dir, name), "x");
    } catch (FileError e) {
        assert_not_reached ();
    }
}

bool exists (string dir, string name) {
    return FileUtils.test (Path.build_filename (dir, name), FileTest.EXISTS);
}

void test_run_names () {
    assert_cmpstr (Logs.run_stamp ("proxima-20260805-143000.log"), CompareOperator.EQ, "20260805-143000");
    assert_cmpstr (Logs.run_stamp ("proxima-20260805-143000.log.1"), CompareOperator.EQ, "20260805-143000");
    assert (Logs.run_stamp ("proxima-20260805-143000.log.") == null);
    assert (Logs.run_stamp ("proxima-2026080-1430000.log") == null);
    assert (Logs.run_stamp ("other-20260805-143000.log") == null);
    assert (Logs.run_stamp ("proxima-20260805-143000.txt") == null);
}

void test_prune_keeps_the_newest_runs_with_their_chunks () {
    var dir = scratch_dir ();
    touch (dir, "proxima-20260101-000000.log");
    touch (dir, "proxima-20260102-000000.log");
    touch (dir, "proxima-20260102-000000.log.1");
    touch (dir, "proxima-20260103-000000.log");
    touch (dir, "notes.txt");

    // Two runs kept: the newest, and the one with a rolled chunk, which
    // counts as one run and not two.
    assert (Logs.prune (dir, 2) == 1);
    assert (!exists (dir, "proxima-20260101-000000.log"));
    assert (exists (dir, "proxima-20260102-000000.log"));
    assert (exists (dir, "proxima-20260102-000000.log.1"));
    assert (exists (dir, "proxima-20260103-000000.log"));
    assert (exists (dir, "notes.txt"));

    assert (Logs.prune (dir, 0) == 3);
}

void test_setup_writes_a_file () {
    var path = Logs.setup ("WARNING", false);
    assert (path != null);
    info ("a line from the test");
    string text;
    try {
        FileUtils.get_contents (path, out text);
    } catch (FileError e) {
        assert_not_reached ();
    }
    // The file gets everything, whatever the console level. Vala puts the
    // source location in front of the message, which is worth keeping.
    assert ("INFO    Proxima: test_logs.vala:" in text);
    var line_end = "a line from the test\n";
    assert (line_end in text);
    // And a second setup changes nothing.
    assert_cmpstr (Logs.setup (), CompareOperator.EQ, path);
}

int main (string[] args) {
    Test.init (ref args);
    // These tests trigger warnings on purpose (a broken file, a refused
    // certificate); only a critical is a failure.
    Log.set_always_fatal (LogLevelFlags.LEVEL_ERROR | LogLevelFlags.LEVEL_CRITICAL);
    Test.add_func ("/logs/run-names", test_run_names);
    Test.add_func ("/logs/prune-keeps-the-newest-runs-with-their-chunks", test_prune_keeps_the_newest_runs_with_their_chunks);
    Test.add_func ("/logs/setup-writes-a-file", test_setup_writes_a_file);
    return Test.run ();
}
