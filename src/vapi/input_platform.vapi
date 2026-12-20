/* The C helpers in src/gtk4/input_platform.c. */

[CCode (cheader_filename = "src/gtk4/input_platform.h")]
namespace Proxima.InputPlatform {
    [CCode (cname = "ProximaKeyFunc")]
    public delegate void KeyFunc (uint scancode, bool pressed);

    [CCode (cname = "proxima_keyboard_grab")]
    public bool keyboard_grab (KeyFunc func);
    [CCode (cname = "proxima_keyboard_release")]
    public void keyboard_release (void* holder);
    [CCode (cname = "proxima_keycode_to_scancode")]
    public uint keycode_to_scancode (uint keycode);
    [CCode (cname = "proxima_keyboard_locks")]
    public int keyboard_locks ();
    [CCode (cname = "proxima_pointer_capture")]
    public bool pointer_capture (Gdk.Surface surface, int x, int y, int width, int height);
    [CCode (cname = "proxima_pointer_delta")]
    public bool pointer_delta (out int dx, out int dy);
    [CCode (cname = "proxima_pointer_release")]
    public void pointer_release ();
}
