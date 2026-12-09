/* What a packaged build has to be told at run time.
 *
 * A packaged build ships its own GTK: pixbuf loaders, GSettings schemas,
 * icon themes, GStreamer plugins. GTK finds those from paths compiled into
 * the libraries on the build machine, which on a user's computer point at
 * nothing, so the bundle's own are put into the environment before GTK or
 * GStreamer start. Nothing here runs from a build tree or a system install:
 * there the system's GTK is already right.
 *
 * The layout, made by packaging/bundle-*.sh:
 *
 *   Windows  proxima/proxima.exe, its DLLs beside it, lib/ share/ etc/
 *   Linux    proxima/proxima, proxima/lib/*.so, lib/ share/ beside them
 *   macOS    Proxima.app/Contents/MacOS/proxima, data in Contents/Resources
 *
 * A bundle is recognised by the marker file packaging writes into its root,
 * so a development tree is never mistaken for one. */

namespace Proxima.Bundle {

public const string MARKER = "proxima-bundle";
/* Written into a relocatable cache at packaging time, replaced at run time. */
public const string ROOT_TOKEN = "@BUNDLE_ROOT@";

private string? cached_root = null;
private bool root_known = false;

private string? executable_dir () {
#if WINDOWS
    var path = Win32.get_package_installation_directory_of_module (null);
    // That strips a trailing "bin"; the bundle keeps the exe at its root,
    // so a root with no marker is retried one level down.
    return path;
#else
    try {
        var link = FileUtils.read_link ("/proc/self/exe");
        return Path.get_dirname (link);
    } catch (FileError e) {
    }
    return null;
#endif
}

/* Where the bundle's data is, or null when this is not a bundle. */
public string? root (string? argv0 = null) {
    if (root_known) {
        return cached_root;
    }
    root_known = true;
    string[] starts = {};
    var here = executable_dir ();
    if (here != null) {
        starts += here;
    }
    // macOS has no /proc: argv[0] is all there is, and from a terminal it
    // may be relative to where the command was typed.
    if (argv0 != null && argv0.contains (Path.DIR_SEPARATOR_S)) {
        var full = Path.is_absolute (argv0) ? argv0 : Path.build_filename (Environment.get_current_dir (), argv0);
        starts += Path.get_dirname (full);
    }
    foreach (var start in starts) {
        foreach (var candidate in new string[] {
            start,
            Path.build_filename (start, "bin"),
            Path.build_filename (start, "..", "Resources"),
        }) {
            if (FileUtils.test (Path.build_filename (candidate, MARKER), FileTest.EXISTS)) {
                cached_root = candidate;
                return cached_root;
            }
        }
    }
    return null;
}

/* Somewhere writable for the caches a bundle has to generate: nothing
 * writes to Program Files or /opt. */
public string cache_dir () {
    return Path.build_filename (Config.config_dir (), "bundle");
}

private void set_unless_set (string name, string value, HashTable<string, string> applied) {
    var current = Environment.get_variable (name);
    if (current != null && current != "") {
        // Somebody debugging a build with this pointed elsewhere means it.
        return;
    }
    Environment.set_variable (name, value, true);
    applied.insert (name, value);
}

/* A cache written with the bundle's root as a token, made real for this
 * install. Rewritten only when what it would say has changed. */
private string? relocated (string source, string root, string name) {
    string text;
    try {
        FileUtils.get_contents (source, out text);
    } catch (FileError e) {
        return null;
    }
    if (!text.contains (ROOT_TOKEN)) {
        return source;
    }
    var fixed = text.replace (ROOT_TOKEN, root);
    var target = Path.build_filename (cache_dir (), name);
    try {
        string existing;
        if (FileUtils.test (target, FileTest.EXISTS)) {
            FileUtils.get_contents (target, out existing);
            if (existing == fixed) {
                return target;
            }
        }
        DirUtils.create_with_parents (cache_dir (), 0700);
        FileUtils.set_contents (target, fixed);
        return target;
    } catch (FileError e) {
        warning ("could not write %s: %s", target, e.message);
        return null;
    }
}

/* Put the bundle's paths into the environment. Returns what it set; empty
 * outside a bundle. */
public HashTable<string, string> apply (string? argv0 = null) {
    var applied = new HashTable<string, string> (str_hash, str_equal);
    var base_dir = root (argv0);
    if (base_dir == null) {
        return applied;
    }
    var share = Path.build_filename (base_dir, "share");
    var data_dirs = Environment.get_variable ("XDG_DATA_DIRS");
    var joined = data_dirs != null && data_dirs != "" ? share + Path.SEARCHPATH_SEPARATOR_S + data_dirs : share;
    Environment.set_variable ("XDG_DATA_DIRS", joined, true);
    applied.insert ("XDG_DATA_DIRS", joined);

    set_unless_set ("GSETTINGS_SCHEMA_DIR", Path.build_filename (share, "glib-2.0", "schemas"), applied);
    set_unless_set ("GIO_MODULE_DIR", Path.build_filename (base_dir, "lib", "gio", "modules"), applied);

    var loaders = Path.build_filename (base_dir, "lib", "gdk-pixbuf-2.0", "2.10.0", "loaders.cache");
    var module_file = relocated (loaders, base_dir, "loaders.cache");
    if (module_file != null) {
        set_unless_set ("GDK_PIXBUF_MODULE_FILE", module_file, applied);
    }

    // GTK's input-method modules, on Linux only: without its own cache GTK
    // reads the host's, and loads modules built against the host's GTK.
    var immodules = Path.build_filename (base_dir, "lib", "gtk-3.0", "3.0.0", "immodules.cache");
    if (FileUtils.test (immodules, FileTest.EXISTS)) {
        var im_file = relocated (immodules, base_dir, "immodules.cache");
        if (im_file != null) {
            set_unless_set ("GTK_IM_MODULE_FILE", im_file, applied);
        }
    }

    // GStreamer looks only here, never at the build machine's plugins.
    set_unless_set ("GST_PLUGIN_SYSTEM_PATH_1_0", Path.build_filename (base_dir, "lib", "gstreamer-1.0"), applied);
    set_unless_set ("GST_PLUGIN_PATH_1_0", "", applied);
#if WINDOWS
    var scanner = "gst-plugin-scanner.exe";
#else
    var scanner = "gst-plugin-scanner";
#endif
    var scanner_path = Path.build_filename (base_dir, "libexec", "gstreamer-1.0", scanner);
    if (FileUtils.test (scanner_path, FileTest.EXISTS)) {
        set_unless_set ("GST_PLUGIN_SCANNER_1_0", scanner_path, applied);
    }
    // In the config directory, or the registry is rebuilt by scanning every
    // plugin on every start of an installed copy.
    DirUtils.create_with_parents (cache_dir (), 0700);
    set_unless_set ("GST_REGISTRY_1_0", Path.build_filename (cache_dir (), "gst-registry.bin"), applied);

    // Fontconfig on Windows looks beside the DLL that loaded it, which in a
    // bundle is nothing, and then has no font directories at all.
    var fonts = Path.build_filename (base_dir, "etc", "fonts");
    if (FileUtils.test (Path.build_filename (fonts, "fonts.conf"), FileTest.EXISTS)) {
        set_unless_set ("FONTCONFIG_PATH", fonts, applied);
        set_unless_set ("FONTCONFIG_FILE", Path.build_filename (fonts, "fonts.conf"), applied);
    }
    return applied;
}

/* What the bundle carries, for --diagnose. "MISSING" in capitals marks only
 * required data that is absent: CI greps for exactly that. */
public string[] report () {
    string[] lines = { "--- bundle ---" };
    var base_dir = root ();
    if (base_dir == null) {
        lines += "not a packaged build; using the system GTK";
        return lines;
    }
    lines += "  root: %s".printf (base_dir);
#if WINDOWS
    var fonts_required = true;
#else
    var fonts_required = false;
#endif
    string[,] contents = {
        { "pixbuf loaders", "lib/gdk-pixbuf-2.0", "yes" },
        { "gstreamer plugins", "lib/gstreamer-1.0", "yes" },
        { "gsettings schemas", "share/glib-2.0/schemas", "yes" },
        { "icon themes", "share/icons", "yes" },
        { "gio modules", "lib/gio/modules", "no" },
        { "fontconfig", "etc/fonts", fonts_required ? "yes" : "no" },
    };
    for (int i = 0; i < contents.length[0]; i++) {
        var path = Path.build_filename (base_dir, contents[i, 1]);
        string state;
        if (FileUtils.test (path, FileTest.EXISTS)) {
            state = "ok";
        } else {
            state = contents[i, 2] == "yes" ? "MISSING" : "not bundled";
        }
        lines += "  [%s] %s: %s".printf (state, contents[i, 0], contents[i, 1]);
    }
    foreach (var name in new string[] { "FONTCONFIG_FILE", "GDK_PIXBUF_MODULE_FILE", "GIO_MODULE_DIR",
                                         "GSETTINGS_SCHEMA_DIR", "GTK_IM_MODULE_FILE", "GST_PLUGIN_SCANNER_1_0",
                                         "GST_PLUGIN_SYSTEM_PATH_1_0", "GST_REGISTRY_1_0", "XDG_DATA_DIRS" }) {
        lines += "  %s = %s".printf (name, Environment.get_variable (name) ?? "(unset)");
    }
    return lines;
}

}
