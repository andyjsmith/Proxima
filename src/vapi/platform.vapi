/* The C helpers in src/ui/theme_platform.c. */

[CCode (cheader_filename = "src/ui/theme_platform.h")]
namespace Proxima.Platform {
    [CCode (cname = "proxima_windows_prefers_dark")]
    public int windows_prefers_dark ();

    [CCode (cname = "proxima_dark_titlebar")]
    public bool dark_titlebar (Gtk.Widget window, bool dark);

    [CCode (cname = "proxima_shell_open")]
    public bool shell_open (string target);

    [CCode (cname = "proxima_follow_maximized")]
    public void follow_maximized (Gtk.Window window);

    [CCode (cname = "proxima_maximize")]
    public void maximize (Gtk.Window window);

    /* Vala takes this for a constructor or not depending on its version. */
    [CCode (cname = "gtk_drag_icon_get_for_drag", cheader_filename = "gtk/gtk.h")]
    public unowned Gtk.Widget drag_icon (Gdk.Drag drag);

    /* GTK keeps these two, but binds them to a class it has deprecated. */
    [CCode (cname = "gtk_style_context_add_provider_for_display", cheader_filename = "gtk/gtk.h")]
    public void add_style (Gdk.Display display, Gtk.StyleProvider provider, uint priority);
    [CCode (cname = "gtk_style_context_remove_provider_for_display", cheader_filename = "gtk/gtk.h")]
    public void remove_style (Gdk.Display display, Gtk.StyleProvider provider);
}
