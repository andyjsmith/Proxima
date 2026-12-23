/* What GTK 4 has no call for: taking the keyboard from the system, and
 * holding the pointer while the guest draws its own.
 *
 * On Windows the keyboard is a low-level hook, as in spice-gtk: nothing
 * else sees Alt+Tab or the Windows key. The hook runs on the thread that
 * installed it, from its message loop, so the callback is on GTK's thread. */

#include "input_platform.h"

#ifdef G_OS_WIN32
#include <gdk/win32/gdkwin32.h>
#include <windows.h>

static HHOOK hook;
static ProximaKeyFunc hook_func;
static gpointer hook_data;
/* Keys whose press went to the guest. A key already down when the grab
 * began belongs to Windows, which must see it come up. */
static guint8 held[0x200];

static guint
scancode_for (DWORD vk, DWORD scan, gboolean extended)
{
    switch (vk) {
    case VK_PAUSE:
        return 0x146;
    case VK_NUMLOCK: /* reported as extended, which it is not */
        return 0x45;
    case VK_SNAPSHOT:
        return 0x137;
    default:
        return (scan & 0x7f) | (extended ? 0x100 : 0);
    }
}

static LRESULT CALLBACK
keyboard_hook (int code, WPARAM message, LPARAM param)
{
    const KBDLLHOOKSTRUCT *event = (const KBDLLHOOKSTRUCT *) param;

    if (code != HC_ACTION || hook_func == NULL || (event->flags & LLKHF_INJECTED))
        return CallNextHookEx (hook, code, message, param);

    /* The left Ctrl Windows makes up in front of AltGr. */
    if (event->scanCode & 0x200)
        return 1;

    guint scancode = scancode_for (event->vkCode, event->scanCode, (event->flags & LLKHF_EXTENDED) != 0);
    gboolean pressed = (event->flags & LLKHF_UP) == 0;
    if ((scancode & 0x7f) == 0 || (!pressed && !held[scancode]))
        return CallNextHookEx (hook, code, message, param);
    held[scancode] = pressed;
    hook_func (scancode, pressed, hook_data);
    return 1;
}

gboolean
proxima_keyboard_grab (ProximaKeyFunc func, gpointer user_data)
{
    memset (held, 0, sizeof held);
    hook_func = func;
    hook_data = user_data;
    if (hook == NULL)
        hook = SetWindowsHookExW (WH_KEYBOARD_LL, keyboard_hook, GetModuleHandleW (NULL), 0);
    if (hook == NULL) {
        g_warning ("keyboard hook refused: error %lu", GetLastError ());
        hook_func = NULL;
        hook_data = NULL;
    }
    return hook != NULL;
}

void
proxima_keyboard_release (gpointer user_data)
{
    if (hook == NULL || user_data != hook_data)
        return;
    UnhookWindowsHookEx (hook);
    hook = NULL;
    hook_func = NULL;
    hook_data = NULL;
}

guint
proxima_keycode_to_scancode (guint keycode)
{
    switch (keycode) {
    /* MapVirtualKey answers these with the number pad's keys. */
    case VK_PRIOR: case VK_NEXT: case VK_END: case VK_HOME:
    case VK_LEFT: case VK_UP: case VK_RIGHT: case VK_DOWN:
    case VK_INSERT: case VK_DELETE: case VK_DIVIDE:
    case VK_LWIN: case VK_RWIN: case VK_APPS: case VK_RCONTROL: case VK_RMENU:
        return scancode_for (keycode, MapVirtualKeyW (keycode, MAPVK_VK_TO_VSC), TRUE);
    default: {
        UINT code = MapVirtualKeyW (keycode, MAPVK_VK_TO_VSC_EX);
        return scancode_for (keycode, code & 0xff, (code & 0xff00) == 0xe000);
    }
    }
}

int
proxima_keyboard_locks (void)
{
    return ((GetKeyState (VK_SCROLL) & 1) ? 1 : 0)
        | ((GetKeyState (VK_NUMLOCK) & 1) ? 2 : 0)
        | ((GetKeyState (VK_CAPITAL) & 1) ? 4 : 0);
}

static gboolean captured;
static POINT centre;

gboolean
proxima_pointer_capture (GdkSurface *surface, const ProximaArea *area, ProximaMovedFunc moved, gpointer user_data)
{
    POINT corner = { area->x, area->y };
    RECT edges;

    if (!GDK_IS_WIN32_SURFACE (surface) || area->width < 4 || area->height < 4)
        return FALSE;
    if (!ClientToScreen (gdk_win32_surface_get_handle (surface), &corner))
        return FALSE;
    SetRect (&edges, corner.x, corner.y, corner.x + area->width, corner.y + area->height);
    if (!ClipCursor (&edges))
        return FALSE;
    centre.x = corner.x + area->width / 2;
    centre.y = corner.y + area->height / 2;
    captured = TRUE;
    SetCursorPos (centre.x, centre.y);
    return TRUE;
}

gboolean
proxima_pointer_delta (int *dx, int *dy)
{
    POINT at;

    *dx = *dy = 0;
    if (!captured || !GetCursorPos (&at))
        return FALSE;
    *dx = at.x - centre.x;
    *dy = at.y - centre.y;
    if (*dx == 0 && *dy == 0)
        return FALSE;
    SetCursorPos (centre.x, centre.y);
    return TRUE;
}

void
proxima_pointer_release (void)
{
    if (captured)
        ClipCursor (NULL);
    captured = FALSE;
}

#else

/* Not on Windows: the keyboard is asked for through GTK, which has a call
 * for it, and the tables of keycodes are in Vala where the tests reach them. */
gboolean proxima_keyboard_grab (ProximaKeyFunc func, gpointer user_data) { return FALSE; }
void proxima_keyboard_release (gpointer user_data) { }
guint proxima_keycode_to_scancode (guint keycode) { return 0; }

#ifdef __APPLE__

#include <ApplicationServices/ApplicationServices.h>

/* A Mac keyboard has no Num Lock and its number pad always types digits. */
int
proxima_keyboard_locks (void)
{
    CGEventFlags flags = CGEventSourceFlagsState (kCGEventSourceStateCombinedSessionState);
    return 2 | ((flags & kCGEventFlagMaskAlphaShift) ? 4 : 0);
}

static gboolean captured;
static CGPoint centre;

static gboolean
pointer_at (CGPoint *at)
{
    CGEventRef event = CGEventCreate (NULL);
    if (event == NULL)
        return FALSE;
    *at = CGEventGetLocation (event);
    CFRelease (event);
    return TRUE;
}

static void
put_back (void)
{
    CGWarpMouseCursorPosition (centre);
    /* A warp makes macOS ignore the mouse for a quarter of a second, unless
     * it is told again that the mouse moves the pointer. */
    CGAssociateMouseAndMouseCursorPosition (true);
}

/* Nothing holds the pointer in on macOS, so it is put back in the middle
 * every time it is looked at, and the caller looks on every frame. */
gboolean
proxima_pointer_capture (GdkSurface *surface, const ProximaArea *area, ProximaMovedFunc moved, gpointer user_data)
{
    CGPoint at;

    if (area->width < 4 || area->height < 4 || area->scale <= 0 || !pointer_at (&at))
        return FALSE;
    /* Where the pointer is, on the screen and on the surface, says where on
     * the screen the surface is. */
    centre.x = at.x + (area->x + area->width / 2.0 - area->pointer_x) / area->scale;
    centre.y = at.y + (area->y + area->height / 2.0 - area->pointer_y) / area->scale;
    captured = TRUE;
    put_back ();
    return TRUE;
}

gboolean
proxima_pointer_delta (int *dx, int *dy)
{
    CGPoint at;

    *dx = *dy = 0;
    if (!captured || !pointer_at (&at))
        return FALSE;
    *dx = (int) (at.x - centre.x);
    *dy = (int) (at.y - centre.y);
    if (*dx == 0 && *dy == 0)
        return FALSE;
    put_back ();
    return TRUE;
}

void
proxima_pointer_release (void)
{
    captured = FALSE;
}

#else

int
proxima_keyboard_locks (void)
{
    GdkDisplay *display = gdk_display_get_default ();
    GdkSeat *seat = display != NULL ? gdk_display_get_default_seat (display) : NULL;
    GdkDevice *keyboard = seat != NULL ? gdk_seat_get_keyboard (seat) : NULL;

    if (keyboard == NULL)
        return -1;
    return (gdk_device_get_scroll_lock_state (keyboard) ? 1 : 0)
        | (gdk_device_get_num_lock_state (keyboard) ? 2 : 0)
        | (gdk_device_get_caps_lock_state (keyboard) ? 4 : 0);
}

#ifdef HAVE_WAYLAND_CAPTURE

#include <gdk/wayland/gdkwayland.h>
#include "pointer-constraints-unstable-v1-client-protocol.h"
#include "relative-pointer-unstable-v1-client-protocol.h"

/* Wayland lets nobody move the pointer. The compositor is asked to stop it
 * where it is, and reports how far the mouse went instead. */

static struct zwp_pointer_constraints_v1 *constraints;
static struct zwp_relative_pointer_manager_v1 *relatives;
static struct zwp_locked_pointer_v1 *locked;
static struct zwp_relative_pointer_v1 *relative;
static double pushed_x, pushed_y;
static ProximaMovedFunc moved_func;
static gpointer moved_data;

static void
global_added (void *data, struct wl_registry *registry, uint32_t name, const char *interface, uint32_t version)
{
    if (strcmp (interface, zwp_pointer_constraints_v1_interface.name) == 0)
        constraints = wl_registry_bind (registry, name, &zwp_pointer_constraints_v1_interface, 1);
    else if (strcmp (interface, zwp_relative_pointer_manager_v1_interface.name) == 0)
        relatives = wl_registry_bind (registry, name, &zwp_relative_pointer_manager_v1_interface, 1);
}

static void global_removed (void *data, struct wl_registry *registry, uint32_t name) { }

static const struct wl_registry_listener registry_listener = { global_added, global_removed };

/* Once, on a queue of our own: waiting on GTK's would run its handlers from
 * inside this call. */
static gboolean
find_wayland_globals (struct wl_display *display)
{
    static gboolean looked;

    if (!looked) {
        struct wl_event_queue *queue = wl_display_create_queue (display);
        struct wl_display *wrapped = wl_proxy_create_wrapper (display);
        wl_proxy_set_queue ((struct wl_proxy *) wrapped, queue);
        struct wl_registry *registry = wl_display_get_registry (wrapped);
        wl_proxy_wrapper_destroy (wrapped);
        wl_registry_add_listener (registry, &registry_listener, NULL);
        wl_display_roundtrip_queue (display, queue);
        wl_registry_destroy (registry);
        /* What they make is heard on GTK's queue, with everything else. */
        if (constraints != NULL)
            wl_proxy_set_queue ((struct wl_proxy *) constraints, NULL);
        if (relatives != NULL)
            wl_proxy_set_queue ((struct wl_proxy *) relatives, NULL);
        wl_event_queue_destroy (queue);
        looked = TRUE;
    }
    return constraints != NULL && relatives != NULL;
}

static void
pointer_pushed (void *data, struct zwp_relative_pointer_v1 *object, uint32_t time_hi, uint32_t time_lo,
                wl_fixed_t dx, wl_fixed_t dy, wl_fixed_t raw_dx, wl_fixed_t raw_dy)
{
    pushed_x += wl_fixed_to_double (dx);
    pushed_y += wl_fixed_to_double (dy);
    if (moved_func != NULL)
        moved_func (moved_data);
}

static const struct zwp_relative_pointer_v1_listener relative_listener = { pointer_pushed };

static void pointer_locked (void *data, struct zwp_locked_pointer_v1 *object) { }
static void pointer_unlocked (void *data, struct zwp_locked_pointer_v1 *object) { }

static const struct zwp_locked_pointer_v1_listener locked_listener = { pointer_locked, pointer_unlocked };

static gboolean
wayland_capture (GdkSurface *surface, const ProximaArea *area, ProximaMovedFunc moved, gpointer user_data)
{
    GdkDisplay *display = gdk_surface_get_display (surface);
    GdkDevice *device = gdk_seat_get_pointer (gdk_display_get_default_seat (display));
    struct wl_pointer *pointer = device != NULL ? gdk_wayland_device_get_wl_pointer (device) : NULL;

    if (pointer == NULL || !find_wayland_globals (gdk_wayland_display_get_wl_display (display)))
        return FALSE;
    struct wl_region *region = wl_compositor_create_region (gdk_wayland_display_get_wl_compositor (display));
    wl_region_add (region, (int) (area->x / area->scale), (int) (area->y / area->scale),
                   (int) (area->width / area->scale), (int) (area->height / area->scale));
    locked = zwp_pointer_constraints_v1_lock_pointer (constraints, gdk_wayland_surface_get_wl_surface (surface),
                                                      pointer, region,
                                                      ZWP_POINTER_CONSTRAINTS_V1_LIFETIME_PERSISTENT);
    wl_region_destroy (region);
    zwp_locked_pointer_v1_add_listener (locked, &locked_listener, NULL);
    relative = zwp_relative_pointer_manager_v1_get_relative_pointer (relatives, pointer);
    zwp_relative_pointer_v1_add_listener (relative, &relative_listener, NULL);
    pushed_x = pushed_y = 0;
    moved_func = moved;
    moved_data = user_data;
    return TRUE;
}

static gboolean
wayland_delta (int *dx, int *dy)
{
    /* A slow hand moves it by fractions, which add up. */
    *dx = (int) pushed_x;
    *dy = (int) pushed_y;
    pushed_x -= *dx;
    pushed_y -= *dy;
    return *dx != 0 || *dy != 0;
}

static void
wayland_release (void)
{
    g_clear_pointer (&relative, zwp_relative_pointer_v1_destroy);
    g_clear_pointer (&locked, zwp_locked_pointer_v1_destroy);
    moved_func = NULL;
    moved_data = NULL;
}

#endif

#ifdef HAVE_X11_CAPTURE

#include <gdk/x11/gdkx.h>
#include <X11/extensions/Xfixes.h>

/* As on Windows, the pointer is put back in the middle each time it moves.
 * Barriers round the console stop a fast one leaving in between. */

static GdkDisplay *x_display;
static Window x_window;
static int x_centre_x, x_centre_y;
static PointerBarrier barriers[4];

static void
x11_warp (void)
{
    XWarpPointer (gdk_x11_display_get_xdisplay (x_display), None, x_window, 0, 0, 0, 0, x_centre_x, x_centre_y);
}

static void
x11_release (void)
{
    Display *xdisplay = gdk_x11_display_get_xdisplay (x_display);

    gdk_x11_display_error_trap_push (x_display);
    for (int i = 0; i < 4; i++) {
        if (barriers[i] != None)
            XFixesDestroyPointerBarrier (xdisplay, barriers[i]);
        barriers[i] = None;
    }
    gdk_x11_display_error_trap_pop_ignored (x_display);
    XFlush (xdisplay);
    x_display = NULL;
}

static gboolean
x11_capture (GdkSurface *surface, const ProximaArea *area)
{
    int event, error, major = 5, minor = 0, left, top;
    Window child;

    if (area->width < 4 || area->height < 4)
        return FALSE;
    x_display = gdk_surface_get_display (surface);
    x_window = gdk_x11_surface_get_xid (surface);
    x_centre_x = area->x + area->width / 2;
    x_centre_y = area->y + area->height / 2;

    Display *xdisplay = gdk_x11_display_get_xdisplay (x_display);
    Window root = DefaultRootWindow (xdisplay);
    gdk_x11_display_error_trap_push (x_display);
    XTranslateCoordinates (xdisplay, x_window, root, area->x, area->y, &left, &top, &child);
    if (XFixesQueryExtension (xdisplay, &event, &error) && XFixesQueryVersion (xdisplay, &major, &minor)
        && major >= 5) {
        int right = left + area->width - 1, bottom = top + area->height - 1;
        barriers[0] = XFixesCreatePointerBarrier (xdisplay, root, left, top, left, bottom, 0, 0, NULL);
        barriers[1] = XFixesCreatePointerBarrier (xdisplay, root, right, top, right, bottom, 0, 0, NULL);
        barriers[2] = XFixesCreatePointerBarrier (xdisplay, root, left, top, right, top, 0, 0, NULL);
        barriers[3] = XFixesCreatePointerBarrier (xdisplay, root, left, bottom, right, bottom, 0, 0, NULL);
    }
    x11_warp ();
    if (gdk_x11_display_error_trap_pop (x_display)) {
        x11_release ();
        return FALSE;
    }
    return TRUE;
}

static gboolean
x11_delta (int *dx, int *dy)
{
    Display *xdisplay = gdk_x11_display_get_xdisplay (x_display);
    Window root, child;
    int root_x, root_y, x = x_centre_x, y = x_centre_y;
    unsigned int mask;

    gdk_x11_display_error_trap_push (x_display);
    if (XQueryPointer (xdisplay, x_window, &root, &child, &root_x, &root_y, &x, &y, &mask)
        && (x != x_centre_x || y != x_centre_y)) {
        // By a distance, not to a place: what it moved meanwhile counts next time.
        XWarpPointer (xdisplay, None, None, 0, 0, 0, 0, x_centre_x - x, x_centre_y - y);
        XFlush (xdisplay);
    }
    gdk_x11_display_error_trap_pop_ignored (x_display);
    *dx = x - x_centre_x;
    *dy = y - x_centre_y;
    return *dx != 0 || *dy != 0;
}

#endif

gboolean
proxima_pointer_capture (GdkSurface *surface, const ProximaArea *area, ProximaMovedFunc moved, gpointer user_data)
{
#ifdef HAVE_WAYLAND_CAPTURE
    if (GDK_IS_WAYLAND_SURFACE (surface))
        return wayland_capture (surface, area, moved, user_data);
#endif
#ifdef HAVE_X11_CAPTURE
    if (GDK_IS_X11_SURFACE (surface))
        return x11_capture (surface, area);
#endif
    return FALSE;
}

gboolean
proxima_pointer_delta (int *dx, int *dy)
{
    *dx = *dy = 0;
#ifdef HAVE_WAYLAND_CAPTURE
    if (locked != NULL)
        return wayland_delta (dx, dy);
#endif
#ifdef HAVE_X11_CAPTURE
    if (x_display != NULL)
        return x11_delta (dx, dy);
#endif
    return FALSE;
}

void
proxima_pointer_release (void)
{
#ifdef HAVE_WAYLAND_CAPTURE
    if (locked != NULL)
        wayland_release ();
#endif
#ifdef HAVE_X11_CAPTURE
    if (x_display != NULL)
        x11_release ();
#endif
}

#endif
#endif
