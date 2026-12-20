#ifndef PROXIMA_INPUT_PLATFORM_H
#define PROXIMA_INPUT_PLATFORM_H

#include <gtk/gtk.h>

typedef void (*ProximaKeyFunc) (guint scancode, gboolean pressed, gpointer user_data);

/* The whole keyboard, system shortcuts included, until released. One
 * holder at a time. FALSE where the platform has no such thing here. */
gboolean proxima_keyboard_grab (ProximaKeyFunc func, gpointer user_data);
void proxima_keyboard_release (gpointer user_data);

/* A GDK hardware keycode on this platform, as a set 1 scancode. */
guint proxima_keycode_to_scancode (guint keycode);

/* Scroll, num and caps lock as SPICE's bits 1, 2 and 4; -1 if unknown. */
int proxima_keyboard_locks (void);

/* Hold the pointer inside a rectangle of the surface, in device pixels. */
gboolean proxima_pointer_capture (GdkSurface *surface, int x, int y, int width, int height);
/* How far it has been pushed since the last call; it is put back. */
gboolean proxima_pointer_delta (int *dx, int *dy);
void proxima_pointer_release (void);

#endif
