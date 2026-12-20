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

#else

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
