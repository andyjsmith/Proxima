/* The C helpers in src/ui/theme_platform.c. */

[CCode (cheader_filename = "src/ui/theme_platform.h")]
namespace Proxima.Platform {
    [CCode (cname = "proxima_windows_prefers_dark")]
    public int windows_prefers_dark ();

    [CCode (cname = "proxima_dark_titlebar")]
    public bool dark_titlebar (Gtk.Widget window, bool dark);

    [CCode (cname = "proxima_shell_open")]
    public bool shell_open (string target);
}
