/* The C helpers in src/ui/input_platform.c. */

[CCode (cheader_filename = "src/ui/input_platform.h")]
namespace Proxima.InputPlatform {
    [CCode (cname = "ProximaKeyFunc")]
    public delegate void KeyFunc (uint scancode, bool pressed);

    [CCode (cname = "ProximaArea", has_type_id = false, has_copy_function = false, has_destroy_function = false)]
    public struct Area {
        public int x;
        public int y;
        public int width;
        public int height;
        public double pointer_x;
        public double pointer_y;
        public double scale;
    }
    [CCode (cname = "ProximaMovedFunc")]
    public delegate void MovedFunc ();

    [CCode (cname = "proxima_keyboard_grab")]
    public bool keyboard_grab (KeyFunc func);
    [CCode (cname = "proxima_keyboard_release")]
    public void keyboard_release (void* holder);
    [CCode (cname = "proxima_keycode_to_scancode")]
    public uint keycode_to_scancode (uint keycode);
    [CCode (cname = "proxima_keyboard_locks")]
    public int keyboard_locks ();
    [CCode (cname = "proxima_pointer_capture")]
    public bool pointer_capture (Gdk.Surface surface, Area area, MovedFunc moved);
    [CCode (cname = "proxima_pointer_delta")]
    public bool pointer_delta (out int dx, out int dy);
    [CCode (cname = "proxima_pointer_release")]
    public void pointer_release ();
}
