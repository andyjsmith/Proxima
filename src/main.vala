/* proxima -- the entry point.
 *
 * The order matters because a
 * couple of settings are read by GTK and Pango exactly once, when they first
 * initialise, so they are pushed into the environment before Gtk.init.
 *
 * --check connects to a server from the command line, so the API layer can
 * be tried against a real cluster without the window. --diagnose reports
 * what this build carries, for bug reports and the packaging smoke tests.
 */

namespace Proxima {

private string? level_from_args (string[] args) {
    foreach (unowned string arg in args) {
        if (arg.has_prefix ("--log-level=")) {
            return arg.substring ("--log-level=".length);
        }
    }
    return "--debug" in args ? "DEBUG" : null;
}

/* Whether this executable sits in a meson build directory: a development
 * build, whose version says nothing about how current it is. */
private bool in_build_tree (string argv0) {
    var path = argv0;
    if (Path.get_basename (path) == path) {
        path = Environment.find_program_in_path (path) ?? path;
    }
    var directory = Path.get_dirname (path);
    return FileUtils.test (Path.build_filename (directory, "build.ninja"), FileTest.EXISTS);
}

public int main (string[] args) {
    // Answered before the log file is opened, so that asking where the logs
    // go does not itself write one.
    if ("--logs" in args) {
        print ("%s\n", Logs.log_dir ());
        return 0;
    }
    if ("--version" in args) {
        print ("Proxima %s\n", BuildConfig.VERSION);
        return 0;
    }

    Logs.setup (level_from_args (args));
    Logs.log_environment ();

    var config = Config.load ();

    // Command line switches win over stored settings, which is what makes
    // them useful for one-off debugging.
    if ("--fontconfig" in args) {
        config.set_string ("font_backend", "fontconfig");
    } else if ("--win32-fonts" in args) {
        config.set_string ("font_backend", "win32");
    }
    if ("--sw-decoders" in args) {
        config.set_bool ("sw_decoders", true);
    }
    apply_environment (config);
    // A packaged build's own GTK data, before GTK or GStreamer look for it.
    foreach (var name in Bundle.apply (args[0]).get_keys ()) {
        debug ("bundle: %s set", name);
    }
    if ("--diagnose" in args) {
        Gtk.init ();
        return Diagnose.run ();
    }

    for (int i = 0; i < args.length; i++) {
        if (args[i] == "--check" && i + 1 < args.length) {
            return Check.run (config, args[i + 1], args);
        }
    }

    Environment.set_application_name ("Proxima");
    Environment.set_prgname ("proxima");
    Update.development_build = in_build_tree (args[0]);
    Gtk.init ();

    // The window opens straight away with no connection. Saved servers are
    // dialled afterwards, so a slow one delays nothing and fails visibly in
    // the tree rather than behind a modal dialog.
    Theme.apply (config);
    Icons.apply_default_icon ();
    var window = new MainWindow (config);
    window.present ();
    Idle.add (() => { window.connect_saved (); return false; });
#if HAVE_GST
    // The first start of a new version looks through all plugins, which takes
    // seconds on some computers. Without this, the first SPICE console would
    // hold up the window for it.
    new Thread<bool> ("gst-init", () => {
        unowned string[]? no_args = null;
        try {
            Gst.init_check (ref no_args);
        } catch (Error e) {
            warning ("GStreamer: %s", e.message);
        }
        return true;
    });
#endif
    Timeout.add_seconds (3, () => { window.check_for_updates (true); return false; });

    info ("entering the main loop");
    Ui.run_main ();
    info ("main loop finished");
    return 0;
}

}
