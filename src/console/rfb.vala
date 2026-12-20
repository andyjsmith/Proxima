/* A small RFB (VNC) protocol client.
 *
 * Written out rather than taken from gtk-vnc: gtk-vnc is not part of a
 * default MSYS2 install, and its widget wants a file descriptor, which a
 * websocket transport cannot give it.
 *
 * Deliberately narrow -- this is the fallback for guests with no SPICE
 * display, not the main event:
 *
 *   * Encodings: Raw, CopyRect, zlib, and the DesktopSize and LastRect
 *     pseudo-encodings. Cursor pseudo-encodings are not requested, so the
 *     server draws the pointer into the framebuffer for us.
 *   * The pixel format is pinned to 32bpp little-endian true colour with red
 *     at shift 16: byte for byte what cairo's RGB24 wants, so frames go to
 *     the screen without a conversion pass.
 *
 * The client runs on its own thread and its signals are emitted from it.
 * It knows nothing about GTK; whoever draws must marshal to the main loop.
 */

namespace Proxima {

namespace Rfb {
    // Client -> server
    public const uint8 SET_PIXEL_FORMAT = 0;
    public const uint8 SET_ENCODINGS = 2;
    public const uint8 FRAMEBUFFER_UPDATE_REQUEST = 3;
    public const uint8 KEY_EVENT = 4;
    public const uint8 POINTER_EVENT = 5;
    public const uint8 CLIENT_CUT_TEXT = 6;

    // Server -> client
    public const uint8 FRAMEBUFFER_UPDATE = 0;
    public const uint8 SET_COLOUR_MAP_ENTRIES = 1;
    public const uint8 BELL = 2;
    public const uint8 SERVER_CUT_TEXT = 3;

    public const int32 ENC_RAW = 0;
    public const int32 ENC_COPY_RECT = 1;
    public const int32 ENC_ZLIB = 6;
    public const int32 ENC_DESKTOP_SIZE = -223;
    public const int32 ENC_LAST_RECT = -224;

    /* In the order they are preferred. */
    public const int32[] REQUESTED_ENCODINGS = { ENC_ZLIB, ENC_COPY_RECT, ENC_RAW, ENC_DESKTOP_SIZE, ENC_LAST_RECT };

    public const uint8 SEC_NONE = 1;
    public const uint8 SEC_VNC_AUTH = 2;

    public const int BYTES_PER_PIXEL = 4;

    /* The name the telemetry shows for an encoding the server chose. */
    public string encoding_name (int32 encoding) {
        switch (encoding) {
        case ENC_RAW: return "raw";
        case ENC_COPY_RECT: return "copyrect";
        case ENC_ZLIB: return "zlib";
        default: return encoding.to_string ();
        }
    }

    /* A transport failure in words worth showing a person. A dropped console
     * is normal -- the guest was powered off, reset or rolled back -- so the
     * panel says that, not 'WinError 10054'. Protocol errors keep their own
     * text, which is genuinely diagnostic. */
    public string friendly_reason (Error e) {
        if (e is StreamError.PROTOCOL || e is StreamError.CERTIFICATE) {
            return e.message;
        }
        if (e is StreamError.CLOSED || e is IOError) {
            return "The server closed the connection.";
        }
        var lowered = e.message.down ();
        if (e.message == "" || "closed" in lowered || "peer" in lowered) {
            return "The server closed the connection.";
        }
        return e.message;
    }
}

public class RfbClient : Object {
    public ByteStream stream { get; construct; }
    public string? password { get; construct; }
    public bool shared { get; construct; default = true; }
    public string name { get; construct; default = "vnc"; }

    public signal void resized (int width, int height);
    public signal void damaged (int x, int y, int width, int height);
    /* Everything one update from the server brought is in: a whole frame. */
    public signal void updated ();
    public signal void status (string text);
    /* Something went wrong while the client was meant to be running. */
    public signal void failed (string reason);
    public signal void bell ();
    /* The connection ended without stop() having been called. */
    public signal void closed (string reason);

    public int width { get; private set; }
    public int height { get; private set; }
    public string desktop_name { get; private set; default = ""; }

    /* Guarded by the framebuffer lock; see lock_framebuffer(). */
    public uint8[] framebuffer = new uint8[0];
    private RecMutex fb_mutex;

    // Telemetry, read by the UI: monotonic totals, so a sampler can take
    // deltas without coordinating with this thread.
    public uint64 bytes_in { get; private set; }
    public uint64 frames { get; private set; }
    private HashTable<string, uint> encoding_counts = new HashTable<string, uint> (str_hash, str_equal);

    private Mutex write_mutex;
    private bool running = true;
    private bool connected = false;
    private ZlibDecompressor? zstream = null;
    private Thread<bool>? thread = null;

    public RfbClient (ByteStream stream, string? password = null, bool shared = true, string name = "vnc") {
        Object (stream: stream, password: password, shared: shared, name: name);
    }

    public int stride { get { return width * Rfb.BYTES_PER_PIXEL; } }

    public void lock_framebuffer () {
        fb_mutex.lock ();
    }

    public void unlock_framebuffer () {
        fb_mutex.unlock ();
    }

    /* How often the server has used each encoding, name -> count. */
    public HashTable<string, uint> encodings () {
        lock (encoding_counts) {
            var copy = new HashTable<string, uint> (str_hash, str_equal);
            encoding_counts.foreach ((key, value) => copy.insert (key, value));
            return copy;
        }
    }

    // -- transport ---------------------------------------------------------

    private uint8[] read_bytes (size_t count) throws Error {
        if (count == 0) {
            return new uint8[0];
        }
        var data = stream.read (count);
        bytes_in += data.get_size ();
        return data.get_data ().copy ();
    }

    private uint8 read_u8 () throws Error {
        return read_bytes (1)[0];
    }

    private uint16 read_u16 () throws Error {
        return Wire.u16 (read_bytes (2), 0);
    }

    private uint32 read_u32 () throws Error {
        return Wire.u32 (read_bytes (4), 0);
    }

    private void send (uint8[] data) throws Error {
        write_mutex.lock ();
        try {
            if (running) {
                stream.write (data);
            }
        } finally {
            write_mutex.unlock ();
        }
    }

    // -- handshake ---------------------------------------------------------

    private void handshake () throws Error {
        var banner = read_bytes (12);
        var banner_text = Wire.text (banner);
        if (!banner_text.has_prefix ("RFB ")) {
            throw new StreamError.PROTOCOL ("not an RFB server (got %s)", banner_text.escape ());
        }
        int64 major = 0, minor = 0;
        if (!int64.try_parse (banner_text.substring (4, 3), out major, null, 10)
            || !int64.try_parse (banner_text.substring (8, 3), out minor, null, 10)) {
            throw new StreamError.PROTOCOL ("unparseable RFB version %s", banner_text.escape ());
        }

        // 3.8 is what QEMU and vncterm speak; anything newer accepts a 3.8
        // client.
        bool v38 = major > 3 || (major == 3 && minor >= 8);
        send ((v38 ? "RFB 003.008\n" : "RFB 003.003\n").data);
        status ("RFB %lld.%lld".printf (major, minor));

        uint32 security;
        if (!v38) {
            security = read_u32 ();
            if (security == 0) {
                throw new StreamError.PROTOCOL ("%s", failure_reason ());
            }
        } else {
            var count = read_u8 ();
            if (count == 0) {
                throw new StreamError.PROTOCOL ("%s", failure_reason ());
            }
            var offered = read_bytes (count);
            bool offers_vnc = Rfb.SEC_VNC_AUTH in offered;
            bool offers_none = Rfb.SEC_NONE in offered;
            var have_password = password != null && password != "";
            if (offers_vnc && have_password) {
                security = Rfb.SEC_VNC_AUTH;
            } else if (offers_none) {
                security = Rfb.SEC_NONE;
            } else if (offers_vnc) {
                throw new StreamError.PROTOCOL ("server wants a VNC password but none was given");
            } else {
                string[] names = {};
                foreach (var type in offered) {
                    names += type.to_string ();
                }
                throw new StreamError.PROTOCOL ("no supported security type (server offered [%s])",
                                                string.joinv (", ", names));
            }
            send ({ (uint8) security });
        }

        if (security == Rfb.SEC_VNC_AUTH) {
            var challenge = read_bytes (16);
            send (Des.vnc_response (password ?? "", challenge));
        } else if (security != Rfb.SEC_NONE) {
            throw new StreamError.PROTOCOL ("unsupported security type %u", security);
        }

        // 3.3 with security None sends no SecurityResult.
        if (v38 || security == Rfb.SEC_VNC_AUTH) {
            if (read_u32 () != 0) {
                throw new StreamError.PROTOCOL ("%s", v38 ? failure_reason () : "authentication failed");
            }
        }

        // ClientInit: 1 lets other clients stay connected.
        send ({ shared ? 1 : 0 });

        var header = read_bytes (24);
        var server_width = Wire.u16 (header, 0);
        var server_height = Wire.u16 (header, 2);
        var name_length = Wire.u32 (header, 20);
        desktop_name = name_length > 0 ? Wire.text (read_bytes (name_length)) : "";

        resize (server_width, server_height);
        status ("connected to %s (%ux%u)".printf (desktop_name != "" ? desktop_name : "guest",
                                                  server_width, server_height));
    }

    private string failure_reason () {
        try {
            var length = read_u32 ();
            return Wire.text (read_bytes (length));
        } catch (Error e) {
            return "connection rejected by server";
        }
    }

    // -- setup -------------------------------------------------------------

    /* 32bpp, depth 24, little-endian, true colour, R<<16 G<<8 B<<0: cairo's
     * RGB24 on a little-endian host, so no per-frame conversion. */
    private void set_pixel_format () throws Error {
        var message = new ByteArray ();
        message.append ({ Rfb.SET_PIXEL_FORMAT, 0, 0, 0 });
        message.append ({ 32, 24, 0, 1 });  // bpp, depth, big-endian, true-colour
        Wire.put_u16 (message, 255);
        Wire.put_u16 (message, 255);
        Wire.put_u16 (message, 255);
        message.append ({ 16, 8, 0, 0, 0, 0 });  // shifts, then padding
        send (message.data);
    }

    private void set_encodings () throws Error {
        var message = new ByteArray ();
        message.append ({ Rfb.SET_ENCODINGS, 0 });
        Wire.put_u16 (message, (uint16) Rfb.REQUESTED_ENCODINGS.length);
        foreach (var encoding in Rfb.REQUESTED_ENCODINGS) {
            Wire.put_u32 (message, (uint32) encoding);
        }
        send (message.data);
    }

    /* A width or height < 0 means the whole screen. */
    public void request_update (bool incremental = true, int x = 0, int y = 0, int w = -1, int h = -1) {
        if (!connected) {
            return;
        }
        w = w < 0 ? width : w;
        h = h < 0 ? height : h;
        if (w <= 0 || h <= 0) {
            return;
        }
        var message = new ByteArray ();
        message.append ({ Rfb.FRAMEBUFFER_UPDATE_REQUEST, incremental ? 1 : 0 });
        Wire.put_u16 (message, (uint16) x);
        Wire.put_u16 (message, (uint16) y);
        Wire.put_u16 (message, (uint16) w);
        Wire.put_u16 (message, (uint16) h);
        try {
            send (message.data);
        } catch (Error e) {
        }
    }

    // -- framebuffer -------------------------------------------------------

    private void resize (int new_width, int new_height) {
        fb_mutex.lock ();
        width = new_width;
        height = new_height;
        framebuffer = new uint8[new_width * new_height * Rfb.BYTES_PER_PIXEL];
        fb_mutex.unlock ();
        resized (new_width, new_height);
    }

    // -- the loop ----------------------------------------------------------

    public void start () {
        thread = new Thread<bool> ("rfb-" + name, run);
    }

    /* Block until the thread has finished. Mostly for tests. */
    public void join () {
        if (thread != null) {
            thread.join ();
            thread = null;
        }
    }

    private bool run () {
        var reason = "The server closed the connection.";
        try {
            handshake ();
            set_pixel_format ();
            set_encodings ();
            connected = true;
            request_update (false);
            while (running) {
                dispatch ();
            }
        } catch (Error e) {
            reason = Rfb.friendly_reason (e);
            if (running) {
                failed (reason);
            }
        }
        bool stopped = !running;  // stop() was called: intentional
        connected = false;
        running = false;
        stream.close ();
        if (!stopped) {
            closed (reason);
        }
        return true;
    }

    private void dispatch () throws Error {
        var type = read_u8 ();
        switch (type) {
        case Rfb.FRAMEBUFFER_UPDATE:
            read_framebuffer_update ();
            break;
        case Rfb.SET_COLOUR_MAP_ENTRIES:
            read_bytes (1);
            var header = read_bytes (4);
            var count = Wire.u16 (header, 2);
            read_bytes (count * 6);
            break;
        case Rfb.BELL:
            bell ();
            break;
        case Rfb.SERVER_CUT_TEXT:
            read_bytes (3);
            read_bytes (read_u32 ());
            break;
        default:
            throw new StreamError.PROTOCOL ("unexpected server message type %u", type);
        }
    }

    private void read_framebuffer_update () throws Error {
        frames++;
        read_bytes (1);  // padding
        var count = read_u16 ();

        for (int i = 0; i < count; i++) {
            var header = read_bytes (12);
            int x = Wire.u16 (header, 0);
            int y = Wire.u16 (header, 2);
            int w = Wire.u16 (header, 4);
            int h = Wire.u16 (header, 6);
            var encoding = Wire.s32 (header, 8);

            if (encoding == Rfb.ENC_LAST_RECT) {
                break;
            }
            var label = Rfb.encoding_name (encoding);
            lock (encoding_counts) {
                encoding_counts.insert (label, encoding_counts.lookup (label) + 1);
            }
            if (encoding == Rfb.ENC_DESKTOP_SIZE) {
                resize (w, h);
                // The whole screen is undefined after a resize.
                request_update (false);
                continue;
            }
            switch (encoding) {
            case Rfb.ENC_RAW:
                blit (x, y, w, h, read_bytes (w * h * Rfb.BYTES_PER_PIXEL));
                break;
            case Rfb.ENC_COPY_RECT:
                copy_rect (x, y, w, h);
                break;
            case Rfb.ENC_ZLIB:
                decode_zlib (x, y, w, h);
                break;
            default:
                throw new StreamError.PROTOCOL (
                    "server used encoding %d, which was never requested -- refusing to guess at the byte stream",
                    encoding);
            }
            damaged (x, y, w, h);
        }

        updated ();

        // RFB is strictly request/response: a missed request stalls the
        // console, so the next one goes out as soon as this one is in.
        request_update (true);
    }

    /* A tightly packed rect into the framebuffer, row by row, clipped to
     * it: a server is not trusted to stay inside its own screen. */
    private void blit (int x, int y, int w, int h, uint8[] pixels) {
        fb_mutex.lock ();
        if (x < width && framebuffer.length > 0) {
            int row_bytes = w * Rfb.BYTES_PER_PIXEL;
            int copy_bytes = int.min (w, width - x) * Rfb.BYTES_PER_PIXEL;
            for (int row = 0; row < h && y + row < height; row++) {
                Memory.copy (&framebuffer[(y + row) * stride + x * Rfb.BYTES_PER_PIXEL],
                             &pixels[row * row_bytes], copy_bytes);
            }
        }
        fb_mutex.unlock ();
    }

    private void decode_zlib (int x, int y, int w, int h) throws Error {
        var payload = read_bytes (read_u32 ());
        // One zlib stream spans the whole connection: the decompressor is
        // stateful and must never be recreated mid-session.
        if (zstream == null) {
            zstream = new ZlibDecompressor (ZlibCompressorFormat.ZLIB);
        }
        var expected = w * h * Rfb.BYTES_PER_PIXEL;
        // Room to spare, so a server sending too much is caught rather than
        // silently cut short.
        var pixels = new uint8[expected + 4096];
        size_t taken = 0, produced = 0;
        while (taken < payload.length) {
            size_t read, written;
            try {
                var result = zstream.convert (payload[taken:payload.length], pixels[produced:pixels.length],
                                              ConverterFlags.NONE, out read, out written);
                taken += read;
                produced += written;
                if (result == ConverterResult.FINISHED || (read == 0 && written == 0)) {
                    break;
                }
            } catch (IOError.PARTIAL_INPUT e) {
                // Everything this rect sent has been inflated; the server
                // flushed at the rect boundary, so nothing is held back.
                break;
            }
            if (produced >= pixels.length) {
                break;
            }
        }
        if (produced != expected) {
            throw new StreamError.PROTOCOL ("zlib rect decoded to %zu bytes, expected %d", produced, expected);
        }
        blit (x, y, w, h, pixels);
    }

    private void copy_rect (int x, int y, int w, int h) throws Error {
        var source = read_bytes (4);
        int sx = Wire.u16 (source, 0);
        int sy = Wire.u16 (source, 2);
        fb_mutex.lock ();
        if (framebuffer.length > 0 && sx + w <= width && sy + h <= height && x + w <= width && y + h <= height) {
            int row_bytes = w * Rfb.BYTES_PER_PIXEL;
            // Overlapping regions: walk rows in the direction that keeps the
            // source ahead of the destination. Memory.move handles overlap
            // within a row.
            for (int i = 0; i < h; i++) {
                int row = sy >= y ? i : h - 1 - i;
                Memory.move (&framebuffer[(y + row) * stride + x * Rfb.BYTES_PER_PIXEL],
                             &framebuffer[(sy + row) * stride + sx * Rfb.BYTES_PER_PIXEL], row_bytes);
            }
        }
        fb_mutex.unlock ();
    }

    // -- input -------------------------------------------------------------

    public void send_key (uint32 keysym, bool pressed) {
        if (!connected) {
            return;
        }
        var message = new ByteArray ();
        message.append ({ Rfb.KEY_EVENT, pressed ? 1 : 0, 0, 0 });
        Wire.put_u32 (message, keysym);
        try {
            send (message.data);
        } catch (Error e) {
        }
    }

    /* Press keys in order, then release them in reverse. */
    public void send_key_click (uint32[] keysyms) {
        foreach (var keysym in keysyms) {
            send_key (keysym, true);
        }
        for (int i = keysyms.length - 1; i >= 0; i--) {
            send_key (keysyms[i], false);
        }
    }

    public void send_pointer (double x, double y, uint8 button_mask) {
        if (!connected) {
            return;
        }
        var px = ((int) x).clamp (0, int.max (0, width - 1));
        var py = ((int) y).clamp (0, int.max (0, height - 1));
        var message = new ByteArray ();
        message.append ({ Rfb.POINTER_EVENT, button_mask });
        Wire.put_u16 (message, (uint16) px);
        Wire.put_u16 (message, (uint16) py);
        try {
            send (message.data);
        } catch (Error e) {
        }
    }

    /* Clipboard to the guest, in Latin-1 as RFB defines it. */
    public void send_cut_text (string text) {
        if (!connected) {
            return;
        }
        var payload = new ByteArray ();
        int index = 0;
        unichar c;
        while (text.get_next_char (ref index, out c)) {
            payload.append ({ c <= 0xff ? (uint8) c : '?' });
        }
        var message = new ByteArray ();
        message.append ({ Rfb.CLIENT_CUT_TEXT, 0, 0, 0 });
        Wire.put_u32 (message, payload.len);
        message.append (payload.data);
        try {
            send (message.data);
        } catch (Error e) {
        }
    }

    // -- lifecycle ---------------------------------------------------------

    public void stop () {
        running = false;
        connected = false;
        stream.close ();
    }
}

}
