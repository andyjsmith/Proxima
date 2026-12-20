/* The two Windows calls the theme needs, which have no binding: whether
 * apps are meant to be dark, and a dark native titlebar to match.
 *
 * DWM's "use dark mode" attribute changed number between builds -- 19 in
 * 1809, 20 from 2004 on -- so both are tried. Everything here is a no-op
 * off Windows. */

#include <gtk/gtk.h>
#include "theme_platform.h"

#ifdef G_OS_WIN32
#include <gdk/win32/gdkwin32.h>
#include <windows.h>
#include <dwmapi.h>

/* 1 dark, 0 light, -1 the registry will not say. */
int
proxima_windows_prefers_dark (void)
{
    DWORD value = 0;
    DWORD size = sizeof value;
    LSTATUS status = RegGetValueW (HKEY_CURRENT_USER,
                                   L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
                                   L"AppsUseLightTheme", RRF_RT_REG_DWORD, NULL, &value, &size);
    if (status != ERROR_SUCCESS)
        return -1;
    return value == 0 ? 1 : 0;
}

gboolean
proxima_dark_titlebar (GtkWidget *window, gboolean dark)
{
    GdkSurface *surface = gtk_native_get_surface (GTK_NATIVE (window));
    if (surface == NULL || !GDK_IS_WIN32_SURFACE (surface))
        return FALSE;
    HWND hwnd = gdk_win32_surface_get_handle (surface);
    if (hwnd == NULL)
        return FALSE;

    BOOL value = dark ? TRUE : FALSE;
    gboolean applied = FALSE;
    const DWORD attributes[] = { 20, 19 };
    for (int i = 0; i < 2 && !applied; i++)
        applied = SUCCEEDED (DwmSetWindowAttribute (hwnd, attributes[i], &value, sizeof value));

    /* Repaint the frame now rather than at the next activation. */
    SetWindowPos (hwnd, NULL, 0, 0, 0, 0,
                  SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_FRAMECHANGED);
    return applied;
}

/* ShellExecute, which is what a double click in Explorer does. GIO has no
 * handler registered for a directory on Windows. */
gboolean
proxima_shell_open (const char *target)
{
    wchar_t *wide = g_utf8_to_utf16 (target, -1, NULL, NULL, NULL);
    if (wide == NULL)
        return FALSE;
    HINSTANCE result = ShellExecuteW (NULL, L"open", wide, NULL, NULL, SW_SHOWNORMAL);
    g_free (wide);
    return (INT_PTR) result > 32;
}

/* GDK remembers whether the application asked for a window to be maximized,
 * and not that Windows did: the title bar, a snap or a shortcut. While the
 * two disagree, the next menu or tooltip to open -- it shares the window's
 * frame clock -- puts the window back to its old size, with Windows still
 * calling it maximized.
 *
 * Telling GDK is no way out for a window with Windows' own title bar: it
 * then makes the contents as tall as the screen has room for, title bar or
 * no title bar, and the bottom is cut off. So those are only ever maximized
 * by Windows, and when GDK asks what size they want to be, the answer is the
 * size they are. */
static void
on_compute_size (GdkToplevel *toplevel, GdkToplevelSize *size, gpointer data)
{
    GdkSurface *surface = GDK_SURFACE (toplevel);
    HWND hwnd = gdk_win32_surface_get_handle (surface);
    RECT client;
    if (!IsZoomed (hwnd) || IsIconic (hwnd) || !GetClientRect (hwnd, &client)
        || client.right <= 0 || client.bottom <= 0)
        return;
    int scale = gdk_surface_get_scale_factor (surface);
    gdk_toplevel_size_set_size (size, (client.right + scale - 1) / scale, (client.bottom + scale - 1) / scale);
}

/* A window that draws its own title bar has no such trouble being told, and
 * GTK's own buttons do tell it. The size Windows chose is put back over the
 * one GDK sets as it listens. */
static void
on_maximized (GtkWindow *window, GParamSpec *pspec, gpointer data)
{
    GdkSurface *surface = gtk_native_get_surface (GTK_NATIVE (window));
    if (surface == NULL || !GDK_IS_WIN32_SURFACE (surface)
        || g_object_get_data (G_OBJECT (window), "proxima-settling") != NULL
        || (gdk_toplevel_get_state (GDK_TOPLEVEL (surface))
            & (GDK_TOPLEVEL_STATE_FULLSCREEN | GDK_TOPLEVEL_STATE_MINIMIZED)))
        return;
    HWND hwnd = gdk_win32_surface_get_handle (surface);
    RECT chosen;
    if (!IsWindowVisible (hwnd) || !GetWindowRect (hwnd, &chosen))
        return;
    g_object_set_data (G_OBJECT (window), "proxima-settling", window);
    if (gtk_window_is_maximized (window))
        gtk_window_maximize (window);
    else
        gtk_window_unmaximize (window);
    SetWindowPos (hwnd, NULL, chosen.left, chosen.top, chosen.right - chosen.left, chosen.bottom - chosen.top,
                  SWP_NOACTIVATE | SWP_NOZORDER);
    g_object_set_data (G_OBJECT (window), "proxima-settling", NULL);
}

static void
on_realize (GtkWindow *window, gpointer data)
{
    GdkSurface *surface = gtk_native_get_surface (GTK_NATIVE (window));
    if (surface == NULL || !GDK_IS_WIN32_SURFACE (surface))
        return;
    if (gtk_window_get_titlebar (window) != NULL)
        g_signal_connect (window, "notify::maximized", G_CALLBACK (on_maximized), NULL);
    else // after GTK's own answer, which this replaces
        g_signal_connect_after (surface, "compute-size", G_CALLBACK (on_compute_size), NULL);
}

void
proxima_follow_maximized (GtkWindow *window)
{
    if (gtk_widget_get_realized (GTK_WIDGET (window)))
        on_realize (window, NULL);
    else
        g_signal_connect_after (window, "realize", G_CALLBACK (on_realize), NULL);
}

static void
maximize_on_map (GtkWindow *window, gpointer data)
{
    g_signal_handlers_disconnect_by_func (window, maximize_on_map, data);
    proxima_maximize (window);
}

void
proxima_maximize (GtkWindow *window)
{
    GdkSurface *surface = gtk_native_get_surface (GTK_NATIVE (window));
    if (gtk_window_get_titlebar (window) != NULL)
        gtk_window_maximize (window);
    else if (surface == NULL || !gtk_widget_get_mapped (GTK_WIDGET (window)))
        g_signal_connect_after (window, "map", G_CALLBACK (maximize_on_map), NULL);
    else
        ShowWindow (gdk_win32_surface_get_handle (surface), SW_MAXIMIZE);
}

#else

void
proxima_follow_maximized (GtkWindow *window)
{
}

void
proxima_maximize (GtkWindow *window)
{
    gtk_window_maximize (window);
}

int
proxima_windows_prefers_dark (void)
{
    return -1;
}

gboolean
proxima_dark_titlebar (GtkWidget *window, gboolean dark)
{
    return FALSE;
}

gboolean
proxima_shell_open (const char *target)
{
    return FALSE;
}

#endif
