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
proxima_pointer_capture (GdkSurface *surface, int x, int y, int width, int height)
{
    POINT corner = { x, y };
    RECT area;

    if (!GDK_IS_WIN32_SURFACE (surface) || width < 4 || height < 4)
        return FALSE;
    if (!ClientToScreen (gdk_win32_surface_get_handle (surface), &corner))
        return FALSE;
    SetRect (&area, corner.x, corner.y, corner.x + width, corner.y + height);
    if (!ClipCursor (&area))
        return FALSE;
    centre.x = corner.x + width / 2;
    centre.y = corner.y + height / 2;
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

gboolean proxima_keyboard_grab (ProximaKeyFunc func, gpointer user_data) { return FALSE; }
void proxima_keyboard_release (gpointer user_data) { }
/* The tables for these are in Vala, where the tests can reach them. */
guint proxima_keycode_to_scancode (guint keycode) { return 0; }
int proxima_keyboard_locks (void) { return -1; }
gboolean proxima_pointer_capture (GdkSurface *surface, int x, int y, int width, int height) { return FALSE; }
gboolean proxima_pointer_delta (int *dx, int *dy) { *dx = *dy = 0; return FALSE; }
void proxima_pointer_release (void) { }

#endif
