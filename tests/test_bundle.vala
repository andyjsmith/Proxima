/* Packaged-build detection and the relocated caches. A bundle that gets
 * these wrong starts, but with no icons or no video, and only on a user's
 * machine: the build tree is never a bundle. */

using Proxima;

string make_bundle () {
    string dir;
    try {
        dir = DirUtils.make_tmp ("proxima-bundle-XXXXXX");
    } catch (FileError e) {
        error ("tmp: %s", e.message);
    }
    var loaders = Path.build_filename (dir, "lib", "gdk-pixbuf-2.0", "2.10.0");
    DirUtils.create_with_parents (loaders, 0700);
    DirUtils.create_with_parents (Path.build_filename (dir, "lib", "gstreamer-1.0"), 0700);
    try {
        FileUtils.set_contents (Path.build_filename (dir, Bundle.MARKER), "Proxima test\n");
        FileUtils.set_contents (Path.build_filename (loaders, "loaders.cache"),
                                "\"@BUNDLE_ROOT@/lib/gdk-pixbuf-2.0/2.10.0/loaders/libpixbufloader-svg.so\"\n");
    } catch (FileError e) {
        error ("write: %s", e.message);
    }
    return dir;
}

void test_a_bundle_is_found_from_argv0_and_its_caches_relocated () {
    var dir = make_bundle ();
    Environment.unset_variable ("GDK_PIXBUF_MODULE_FILE");
    Environment.unset_variable ("GST_PLUGIN_SYSTEM_PATH_1_0");
    Environment.unset_variable ("XDG_DATA_DIRS");
    var applied = Bundle.apply (Path.build_filename (dir, "proxima"));
    assert (Bundle.root () == dir);

    var module_file = applied.lookup ("GDK_PIXBUF_MODULE_FILE");
    assert (module_file != null);
    // Written into the config directory, never into the bundle itself.
    assert (module_file.has_prefix (Bundle.cache_dir ()));
    string text;
    try {
        FileUtils.get_contents (module_file, out text);
    } catch (FileError e) {
        error ("read: %s", e.message);
    }
    assert (!text.contains (Bundle.ROOT_TOKEN));
    assert (text.contains (dir + "/lib/gdk-pixbuf-2.0"));

    assert (Environment.get_variable ("GST_PLUGIN_SYSTEM_PATH_1_0")
            == Path.build_filename (dir, "lib", "gstreamer-1.0"));
    assert (Environment.get_variable ("XDG_DATA_DIRS").has_prefix (Path.build_filename (dir, "share")));
#if !WINDOWS
    // Added to the system's own, even where the desktop left them unsaid.
    assert (Environment.get_variable ("XDG_DATA_DIRS").has_suffix (":/usr/local/share:/usr/share"));
#endif

    // Nothing marked MISSING but what is genuinely absent from this one.
    var report = string.joinv ("\n", Bundle.report ());
    assert ("[ok] pixbuf loaders" in report);
    assert ("[ok] gstreamer plugins" in report);
    assert ("[MISSING] icon themes" in report);
}

int main (string[] args) {
    Test.init (ref args);
    Test.add_func ("/bundle/found-from-argv0-and-caches-relocated",
                   test_a_bundle_is_found_from_argv0_and_its_caches_relocated);
    return Test.run ();
}
