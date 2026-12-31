/* Slipstream's C library: a remote desktop, or a virtual machine's own
 * screen, as ready pictures. What everything means is in slipstream.h. */

[CCode (cheader_filename = "slipstream.h", cprefix = "slip_", lower_case_cprefix = "slip_")]
namespace Slip {
    [CCode (cname = "SLIP_ABI")]
    public const int ABI;
    [CCode (cname = "SLIP_NO_LIMIT")]
    public const uint32 NO_LIMIT;

    [CCode (cname = "int", cprefix = "SLIP_MODE_", has_type_id = false)]
    public enum Mode {
        SPEED, LOW_CPU, LOW_BANDWIDTH
    }

    [CCode (cname = "int", cprefix = "SLIP_SIZE_", has_type_id = false)]
    public enum Size {
        AUTO, VIEWER, HOST
    }

    [SimpleType]
    [CCode (cname = "slip_settings", has_type_id = false, has_copy_function = false, has_destroy_function = false)]
    public struct Settings {
        public uint32 fps;
        public uint32 quality;
        public uint32 bitrate_mbps;
        public bool exact;
        public bool sound;
        public Mode mode;
        public Size size;
    }

    [CCode (cname = "slip_screen", has_type_id = false, has_copy_function = false, has_destroy_function = false)]
    public struct Screen {
        public int32 x;
        public int32 y;
        public uint32 width;
        public uint32 height;
        public uint32 scale;
    }

    [CCode (cname = "slip_rect", has_type_id = false, has_copy_function = false, has_destroy_function = false)]
    public struct Rect {
        public uint32 x;
        public uint32 y;
        public uint32 width;
        public uint32 height;
    }

    [CCode (cname = "slip_picture", has_type_id = false, has_copy_function = false, has_destroy_function = false)]
    public struct Picture {
        public uint32 screen;
        public uint32 width;
        public uint32 height;
        public size_t stride;
        public uint8* pixels;
        public Rect* changed;
        public size_t changed_count;
    }

    [CCode (cname = "slip_cursor", has_type_id = false, has_copy_function = false, has_destroy_function = false)]
    public struct Cursor {
        public uint32 width;
        public uint32 height;
        public uint32 hot_x;
        public uint32 hot_y;
        public uint8* pixels;
    }

    [CCode (cname = "slip_event_kind", cprefix = "SLIP_", has_type_id = false)]
    public enum Kind {
        STATUS, TRUST, LOGIN, CONNECTED, LOST, ASK, ENDED, CURSOR, CLIPBOARD, ACCEPTS, RECORDING,
        NOTICE, COPIED_IMAGE, COPIED_FILES, TRANSFER, TRANSFER_ENDED
    }

    /* What Kind.ACCEPTS brings as its number. */
    [CCode (cname = "int", cprefix = "SLIP_TAKES_", has_type_id = false)]
    [Flags]
    public enum Takes {
        IMAGES, FILES, DROPS
    }

    [CCode (cname = "slip_transfer", has_type_id = false, has_copy_function = false, has_destroy_function = false)]
    public struct Transfer {
        public uint64 id;
        public unowned string name;
        public bool sending;
        public bool dropped;
        public uint64 done;
        public uint64 total;
    }

    [CCode (cname = "slip_event", has_type_id = false, has_copy_function = false, has_destroy_function = false)]
    public struct Event {
        public Kind kind;
        public bool flag;
        public uint32 number;
        public unowned string? text;
        public unowned string? detail;
        public Cursor* cursor;
        public uint8* data;
        public size_t size;
        public char** files;
        public size_t file_count;
        public Transfer* transfer;
    }

    [CCode (has_target = false, has_typedef = false)]
    public delegate void EventFunc (void* user_data, Event* event);
    [CCode (has_target = false, has_typedef = false)]
    public delegate void PictureFunc (void* user_data, Picture* picture);

    [CCode (cname = "slip_options", has_type_id = false, has_copy_function = false, has_destroy_function = false)]
    public struct Options {
        public int abi;
        public unowned string address;
        public unowned string? user;
        public unowned string? password;
        public unowned string? key;
        public unowned string? fingerprint;
        public bool accept_new;
        public bool remember;
        public bool clipboard;
        public bool no_gpu;
        public Settings settings;
        public Screen* screens;
        public size_t screen_count;
        public void* user_data;
        public EventFunc on_event;
        public PictureFunc on_picture;
    }

    [CCode (cname = "slip_stats", has_type_id = false, has_copy_function = false, has_destroy_function = false)]
    public struct Stats {
        public float fps;
        public float mbps;
        public float network_ms;
        public uint32 width;
        public uint32 height;
        public unowned string decoder;
    }

    [CCode (cname = "slip_button", cprefix = "SLIP_", has_type_id = false)]
    public enum Button {
        LEFT, RIGHT, MIDDLE, BACK, FORWARD
    }

    public unowned string version ();
    public Settings default_settings ();

    [Compact]
    [CCode (cname = "slip_client", free_function = "slip_close")]
    public class Client {
        [CCode (cname = "slip_connect")]
        public static Client? connect (Options* options, out unowned string error);
        [CCode (cname = "slip_trust")]
        public void trust ();
        [CCode (cname = "slip_login")]
        public void login (string user, string password);
        [CCode (cname = "slip_again")]
        public void again ();
        [CCode (cname = "slip_mouse_move")]
        public void mouse_move (uint32 screen, double x, double y);
        [CCode (cname = "slip_mouse_motion")]
        public void mouse_motion (int32 dx, int32 dy);
        [CCode (cname = "slip_takes_motion")]
        public bool takes_motion ();
        [CCode (cname = "slip_mouse_button")]
        public void mouse_button (Button button, bool pressed);
        [CCode (cname = "slip_wheel")]
        public void wheel (int32 dx, int32 dy);
        [CCode (cname = "slip_key_scancode")]
        public bool key_scancode (uint32 scancode, bool pressed);
        [CCode (cname = "slip_release_all")]
        public void release_all ();
        [CCode (cname = "slip_clipboard")]
        public void clipboard (string text);
        [CCode (cname = "slip_copy_image")]
        public void copy_image (uint8* png, size_t size);
        [CCode (cname = "slip_send_files")]
        public void send_files (char** files, size_t count);
        [CCode (cname = "slip_cancel_transfer")]
        public void cancel_transfer (uint64 id);
        [CCode (cname = "slip_microphone")]
        public void microphone (bool on);
        [CCode (cname = "slip_change_settings")]
        public void change_settings (Settings* settings);
        [CCode (cname = "slip_change_screens")]
        public void change_screens (Screen* screens, size_t count);
        [CCode (cname = "slip_get_stats")]
        public bool get_stats (out Stats stats);
    }
}
