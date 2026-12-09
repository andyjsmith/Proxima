/* The window icon, and the recoloured status icons the tree and the
 * summary share.
 *
 * The application icon is compiled into the executable as a GResource, so
 * there is no file to find: nothing has to search a checkout, a
 * bundle and an installed prefix for it. */

namespace Proxima.Icons {

public const string APP_ICON_RESOURCE = "/org/proxima/Client/proxima.png";
public const int ICON_SIZE = 16;

public void apply_default_icon () {
    try {
        Gtk.Window.set_default_icon (new Gdk.Pixbuf.from_resource (APP_ICON_RESOURCE));
    } catch (Error e) {
        warning ("could not load the application icon: %s", e.message);
    }
}

public unowned string status_icon_name (string status) {
    switch (status) {
    case "running": return "media-playback-start-symbolic";
    case "stopped": return "media-playback-stop-symbolic";
    // Up but held, or paused: a resume releases it either way.
    case "paused":
    case "suspended":
    case "prelaunch":
        return "media-playback-pause-symbolic";
    // The caution mark Proxmox shows for a guest stopped by a storage
    // failure. "unknown" keeps the question mark: it also means "not polled
    // yet", and a new row must not flash a warning.
    case "io-error": return "dialog-warning-symbolic";
    default: return "dialog-question-symbolic";
    }
}

/* The palette entry for a status or a structural role. */
public unowned string colour (string role, bool dark) {
    if (!dark) {
        switch (role) {
        case "running": return "#26a269";
        case "paused":
        case "suspended":
        case "prelaunch":
        case "pending":
            return "#c88800";
        case "io-error": return "#e5a50a";
        case "group": return "#3d3846";
        case "failed": return "#e01b24";
        default: return "#77767b";  // stopped, unknown, template
        }
    }
    switch (role) {
    case "running": return "#57e389";
    case "paused":
    case "suspended":
    case "prelaunch":
    case "pending":
        return "#f8e45c";
    case "io-error": return "#f9f06b";
    case "group": return "#deddda";
    case "failed": return "#ff7b63";
    default: return "#9a9996";
    }
}

/* Recoloured symbolic icons, cached so tree rows do not re-render them. */
public class IconCache : Object {
    private HashTable<string, Gdk.Pixbuf?> cache = new HashTable<string, Gdk.Pixbuf?> (str_hash, str_equal);

    public void clear () {
        cache.remove_all ();
    }

    public new Gdk.Pixbuf? get (string name, string colour, int size = ICON_SIZE) {
        var key = "%s|%s|%d".printf (name, colour, size);
        if (cache.contains (key)) {
            return cache.lookup (key);
        }
        Gdk.Pixbuf? pixbuf = null;
        var info = Gtk.IconTheme.get_default ().lookup_icon (name, size, Gtk.IconLookupFlags.FORCE_SIZE);
        if (info != null) {
            var rgba = Gdk.RGBA ();
            if (rgba.parse (colour)) {
                try {
                    bool was_symbolic;
                    pixbuf = info.load_symbolic (rgba, null, null, null, out was_symbolic);
                } catch (Error e) {
                }
            }
            if (pixbuf == null) {
                try {
                    pixbuf = info.load_icon ();
                } catch (Error e) {
                }
            }
        }
        cache.insert (key, pixbuf);
        return pixbuf;
    }
}

private IconCache? shared_cache = null;

public IconCache shared () {
    if (shared_cache == null) {
        shared_cache = new IconCache ();
    }
    return shared_cache;
}

/* A node wears the structural colour unless it has dropped out of the
 * cluster: being up is furniture, not an event. */
public Gdk.Pixbuf? node_icon (Node node, bool dark, int size = ICON_SIZE, IconCache? cache = null) {
    var icons = cache ?? shared ();
    var down = node.status != "online" && node.status != "unknown" && node.status != "";
    return icons.get ("computer-symbolic", colour (down ? "failed" : "group", dark), size);
}

/* The single source for what a guest looks like right now. */
public Gdk.Pixbuf? guest_icon (Guest guest, bool dark, int size = ICON_SIZE, IconCache? cache = null) {
    var icons = cache ?? shared ();
    if (guest.template) {
        return icons.get ("document-properties-symbolic", colour ("template", dark), size);
    }
    return icons.get (status_icon_name (guest.status), colour (guest.status, dark), size);
}

}

/* Handing a folder or a link to the desktop.
 *
 * Folders go to the platform's own opener: GIO on Windows has nothing
 * registered for a directory. Links stay with GIO, which is what respects
 * the user's chosen browser. */
namespace Proxima.Desktop {

private bool launch (string[] argv) {
    try {
        Process.spawn_async (null, argv, null, SpawnFlags.SEARCH_PATH, null, null);
        return true;
    } catch (SpawnError e) {
        warning ("could not run %s: %s", argv[0], e.message);
        return false;
    }
}

private bool gio_open (string uri, Gtk.Window? parent) {
    try {
        return Gtk.show_uri_on_window (parent, uri, Gdk.CURRENT_TIME);
    } catch (Error e) {
        info ("GIO would not open %s: %s", uri, e.message);
        return false;
    }
}

public bool open_folder (string path, Gtk.Window? parent = null) {
    if (!FileUtils.test (path, FileTest.EXISTS)) {
        warning ("cannot open %s: it does not exist", path);
        return false;
    }
#if WINDOWS
    return Platform.shell_open (path);
#elif DARWIN
    return launch ({ "open", path });
#else
    if (gio_open (File.new_for_path (path).get_uri (), parent)) {
        return true;
    }
    return launch ({ "xdg-open", path });
#endif
}

public bool open_uri (string uri, Gtk.Window? parent = null) {
    if (gio_open (uri, parent)) {
        return true;
    }
#if WINDOWS
    return Platform.shell_open (uri);
#elif DARWIN
    return launch ({ "open", uri });
#else
    return launch ({ "xdg-open", uri });
#endif
}

}
