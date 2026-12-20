/* The window icon, and the status icons the tree, the tabs and the summary
 * share.
 *
 * The application icon is compiled into the executable as a GResource laid
 * out as an icon theme, so there is no file to find: nothing has to search a
 * checkout, a bundle and an installed prefix for it. */

namespace Proxima.Icons {

public const string ICON_RESOURCES = "/org/proxima/Client/icons";
public const string APP_ICON = "proxima";
public const int ICON_SIZE = 16;

public void apply_default_icon () {
    var display = Gdk.Display.get_default ();
    if (display != null) {
        Gtk.IconTheme.get_for_display (display).add_resource_path (ICON_RESOURCES);
    }
    Gtk.Window.set_default_icon_name (APP_ICON);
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

/* An icon and what it is there to say, which is what colours it. */
public struct Look {
    public string name;
    public string role;
}

private const string[] ROLES = {
    "running", "paused", "pending", "io-error", "group", "failed", "stopped",
};

/* The colours, for every icon show () has dressed. */
public string build_css (bool dark) {
    var css = new StringBuilder ();
    foreach (unowned string role in ROLES) {
        css.append_printf ("image.look-%s { color: %s; }\n", role, colour (role, dark));
    }
    if (!dark) {
        // The deep colours that show on white do not show on the selection.
        css.append (".sidebar-tree > row:selected image { color: @theme_selected_fg_color; }\n");
    }
    return css.str;
}

/* Put a look on an image. */
public void show (Gtk.Image image, Look look) {
    string role;
    switch (look.role) {
    case "suspended":
    case "prelaunch":
        role = "paused";
        break;
    default:
        role = look.role in ROLES ? look.role : "stopped";
        break;
    }
    image.icon_name = look.name;
    foreach (unowned string each in ROLES) {
        if (each == role) {
            image.add_css_class ("look-" + each);
        } else {
            image.remove_css_class ("look-" + each);
        }
    }
}

/* A node wears the structural colour unless it has dropped out of the
 * cluster: being up is furniture, not an event. */
public Look node_look (Node? node) {
    var down = node != null && node.status != "online" && node.status != "unknown" && node.status != "";
    return { "computer-symbolic", down ? "failed" : "group" };
}

/* The single source for what a guest looks like right now. */
public Look guest_look (Guest guest) {
    if (guest.template) {
        return { "document-properties-symbolic", "template" };
    }
    return { status_icon_name (guest.status), guest.status };
}

}

/* Handing a folder or a link to the desktop.
 *
 * Folders go to the platform's own opener: GIO on Windows has nothing
 * registered for a directory. Links stay with GIO, which is what respects
 * the user's chosen browser. */
namespace Proxima.Desktop {

#if !WINDOWS
private bool launch (string[] argv) {
    try {
        Process.spawn_async (null, argv, null, SpawnFlags.SEARCH_PATH, null, null);
        return true;
    } catch (SpawnError e) {
        warning ("could not run %s: %s", argv[0], e.message);
        return false;
    }
}
#endif

private bool gio_open (string uri, Gtk.Window? parent) {
    try {
        return AppInfo.launch_default_for_uri (uri, null);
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
