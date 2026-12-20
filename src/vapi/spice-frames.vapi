/* spice-client-glib's own binding gives SpiceDisplayPrimary the wrong field
 * types, so the framebuffer is bound again here. */

[CCode (cheader_filename = "spice-client.h")]
namespace Proxima.SpiceFrames {
    [CCode (cname = "SpiceDisplayPrimary", has_type_id = false, has_copy_function = false, has_destroy_function = false)]
    public struct Primary {
        public int format;
        public int width;
        public int height;
        public int stride;
        public int shmid;
        public uint8* data;
        public bool marked;
    }

    [CCode (cname = "spice_display_channel_get_primary")]
    public bool get_primary (Spice.Channel channel, uint32 surface_id, out Primary primary);
}
