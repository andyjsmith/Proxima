/* A place each thread has to itself. GLib's own binding can only make one in a
 * way GLib has deprecated. */

[CCode (cheader_filename = "glib-object.h")]
namespace Proxima.Threads {
    [CCode (cname = "GPrivate", default_value = "G_PRIVATE_INIT (g_object_unref)", has_type_id = false,
            has_copy_function = false, has_destroy_function = false, lvalue_access = false)]
    public struct Slot {
        [CCode (cname = "g_private_get")]
        public void* get ();
        [CCode (cname = "g_private_replace")]
        public void replace (void* data);
    }
}
