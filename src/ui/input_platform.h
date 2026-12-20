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

/* A rectangle of a surface and where the pointer is on it, in device pixels. */
typedef struct {
    int x, y, width, height;
    double pointer_x, pointer_y;
    double scale;
} ProximaArea;

typedef void (*ProximaMovedFunc) (gpointer user_data);

/* Hold the pointer inside an area. `moved` is called when there is a delta
 * to collect that no motion event will announce. FALSE if it cannot be held. */
gboolean proxima_pointer_capture (GdkSurface *surface, const ProximaArea *area, ProximaMovedFunc moved,
                                  gpointer user_data);
/* How far it has been pushed since the last call. */
gboolean proxima_pointer_delta (int *dx, int *dy);
void proxima_pointer_release (void);

#endif
