#ifndef PROXIMA_THEME_NATIVE_H
#define PROXIMA_THEME_NATIVE_H

#include <gtk/gtk.h>

int proxima_windows_prefers_dark (void);
gboolean proxima_dark_titlebar (GtkWidget *window, gboolean dark);
gboolean proxima_shell_open (const char *target);

#endif
