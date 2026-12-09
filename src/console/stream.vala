/* What the console protocols read from and write to.
 *
 * RFB and termproxy are byte protocols that know nothing about how they are
 * carried. In practice that is always a websocket to the Proxmox API port,
 * but the protocols only ever see this interface -- which is also what lets
 * the tests drive them with a scripted stream instead of a server.
 */

namespace Proxima {

public errordomain StreamError {
    /* The far side went away. The ordinary way a console ends. */
    CLOSED,
    /* The far side said something this client cannot make sense of. */
    PROTOCOL,
    /* The certificate changed, or was never trusted. */
    CERTIFICATE,
    /* The connection could not be made at all. */
    CONNECT,
}

public interface ByteStream : Object {
    /* Block until exactly `count` bytes have arrived. */
    public abstract Bytes read (size_t count) throws Error;

    /* Block for at least one byte, then return whatever else is already
     * here, up to `limit`. For a protocol with no fixed message length. */
    public abstract Bytes read_some (size_t limit = 65536) throws Error;

    public abstract void write (uint8[] data) throws Error;

    /* Safe to call from any thread, and more than once. Unblocks a read in
     * progress on another thread. */
    public abstract void close ();
}

/* Big-endian helpers, which is the byte order of every wire format here. */
namespace Wire {
    public uint16 u16 (uint8[] data, int at) {
        return (uint16) ((data[at] << 8) | data[at + 1]);
    }

    public uint32 u32 (uint8[] data, int at) {
        return ((uint32) data[at] << 24) | ((uint32) data[at + 1] << 16)
            | ((uint32) data[at + 2] << 8) | (uint32) data[at + 3];
    }

    public int32 s32 (uint8[] data, int at) {
        return (int32) u32 (data, at);
    }

    public void put_u16 (ByteArray buffer, uint16 value) {
        buffer.append ({ (uint8) (value >> 8), (uint8) value });
    }

    public void put_u32 (ByteArray buffer, uint32 value) {
        buffer.append ({ (uint8) (value >> 24), (uint8) (value >> 16), (uint8) (value >> 8), (uint8) value });
    }

    /* Bytes as text, invalid UTF-8 replaced rather than refused. */
    public string text (uint8[] data) {
        var buffer = new StringBuilder.sized (data.length + 1);
        buffer.append_len ((string) data, data.length);
        return buffer.str.make_valid ();
    }
}

}
