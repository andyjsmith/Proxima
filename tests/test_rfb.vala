/* The RFB client against a scripted server: the whole conversation is fed
 * in up front, then the far side hangs up and the framebuffer is checked. */

using Proxima;

const string PASSWORD = "secret";

uint8[] u16 (uint value) {
    return { (uint8) (value >> 8), (uint8) value };
}

uint8[] u32 (uint32 value) {
    return { (uint8) (value >> 24), (uint8) (value >> 16), (uint8) (value >> 8), (uint8) value };
}

uint8[] rect_header (int x, int y, int w, int h, int32 encoding) {
    var header = new ByteArray ();
    header.append (u16 (x));
    header.append (u16 (y));
    header.append (u16 (w));
    header.append (u16 (h));
    header.append (u32 ((uint32) encoding));
    return header.steal ();
}

/* Pixels in the client's format: B, G, R, pad. */
uint8[] pixels (uint32[] colours) {
    var data = new uint8[colours.length * 4];
    for (int i = 0; i < colours.length; i++) {
        data[i * 4] = (uint8) colours[i];
        data[i * 4 + 1] = (uint8) (colours[i] >> 8);
        data[i * 4 + 2] = (uint8) (colours[i] >> 16);
    }
    return data;
}

/* Compressed with a sync flush, as a VNC server ends each rect. Not called
 * "deflate": on Linux that would replace the one GLib calls in zlib. */
uint8[] zlib_flushed (ZlibCompressor compressor, uint8[] data) {
    var output = new ByteArray ();
    var buffer = new uint8[data.length * 2 + 1024];
    size_t taken = 0;
    while (true) {
        size_t read, written;
        try {
            compressor.convert (data[taken:data.length], buffer, ConverterFlags.FLUSH, out read, out written);
        } catch (Error e) {
            error ("%s", e.message);
        }
        taken += read;
        output.append (buffer[0:written]);
        if (taken >= data.length && written < buffer.length) {
            break;
        }
    }
    return output.steal ();
}

uint8[] server_greeting (string version, uint8[] challenge, int width, int height) {
    var script = new ByteArray ();
    script.append (version.data);
    script.append ({ 1, Rfb.SEC_VNC_AUTH });
    script.append (challenge);
    script.append (u32 (0));  // SecurityResult: OK
    script.append (u16 (width));
    script.append (u16 (height));
    script.append (new uint8[16]);  // the server's pixel format, ignored
    script.append (u32 (4));
    script.append ("test".data);
    return script.steal ();
}

uint32 pixel_at (RfbClient client, int x, int y) {
    client.lock_framebuffer ();
    var at = y * client.stride + x * 4;
    var fb = client.framebuffer;
    uint32 value = fb[at] | (fb[at + 1] << 8) | (fb[at + 2] << 16);
    client.unlock_framebuffer ();
    return value;
}

void test_a_session_from_handshake_to_pixels () {
    var challenge = new uint8[16];
    for (int i = 0; i < 16; i++) {
        challenge[i] = (uint8) (i * 7);
    }
    var stream = new FakeStream (server_greeting ("RFB 003.008\n", challenge, 4, 2));
    var compressor = new ZlibCompressor (ZlibCompressorFormat.ZLIB, -1);

    // Update one: raw into the top left, a copy of it to the top right, and
    // the bottom row compressed.
    var update = new ByteArray ();
    update.append ({ Rfb.FRAMEBUFFER_UPDATE, 0 });
    update.append (u16 (3));
    update.append (rect_header (0, 0, 2, 1, Rfb.ENC_RAW));
    update.append (pixels ({ 0xff0000, 0x00ff00 }));
    update.append (rect_header (2, 0, 2, 1, Rfb.ENC_COPY_RECT));
    update.append (u16 (0));
    update.append (u16 (0));
    var bottom = zlib_flushed (compressor, pixels ({ 0x111111, 0x222222, 0x333333, 0x444444 }));
    update.append (rect_header (0, 1, 4, 1, Rfb.ENC_ZLIB));
    update.append (u32 (bottom.length));
    update.append (bottom);

    // Update two: the same zlib stream carries on. A decompressor made anew
    // per rect would fail here.
    var again = zlib_flushed (compressor, pixels ({ 0xabcdef, 0x123456 }));
    update.append ({ Rfb.FRAMEBUFFER_UPDATE, 0 });
    update.append (u16 (2));
    update.append (rect_header (1, 1, 2, 1, Rfb.ENC_ZLIB));
    update.append (u32 (again.length));
    update.append (again);
    update.append (rect_header (0, 0, 0, 0, Rfb.ENC_LAST_RECT));
    update.append ({ Rfb.BELL });
    stream.feed (update.data);

    var client = new RfbClient (stream, PASSWORD);
    var closed = new Mailbox ();
    var rang = new Mailbox ();
    client.closed.connect ((reason) => closed.put (reason));
    client.failed.connect ((reason) => closed.put (reason));
    client.bell.connect (() => rang.put ("ding"));
    client.start ();
    if (rang.get () == null) {
        error ("no bell: %s", closed.get (0) ?? "still running");
    }
    stream.hang_up ();
    assert (closed.get () != null);
    client.join ();

    assert (client.width == 4 && client.height == 2);
    assert (client.desktop_name == "test");
    assert (pixel_at (client, 0, 0) == 0xff0000);
    assert (pixel_at (client, 1, 0) == 0x00ff00);
    assert (pixel_at (client, 2, 0) == 0xff0000);
    assert (pixel_at (client, 3, 0) == 0x00ff00);
    assert (pixel_at (client, 0, 1) == 0x111111);
    assert (pixel_at (client, 1, 1) == 0xabcdef);
    assert (pixel_at (client, 2, 1) == 0x123456);
    assert (pixel_at (client, 3, 1) == 0x444444);
    assert (client.frames == 2);
    var seen = client.encodings ();
    assert (seen.lookup ("zlib") == 2);

    // What the client said: its version, the security type, the DES answer
    // and a shared ClientInit, in that order.
    var said = new ByteArray ();
    said.append ("RFB 003.008\n".data);
    said.append ({ Rfb.SEC_VNC_AUTH });
    said.append (Des.vnc_response (PASSWORD, challenge));
    said.append ({ 1 });
    var written = stream.written ();
    assert (written.length > said.len);
    assert (Memory.cmp (written, said.data, said.len) == 0);
}

void test_a_version_33_server_picks_the_security_type_itself () {
    var script = new ByteArray ();
    script.append ("RFB 003.003\n".data);
    script.append (u32 (Rfb.SEC_NONE));
    // No SecurityResult for 3.3 with None.
    script.append (u16 (2));
    script.append (u16 (2));
    script.append (new uint8[16]);
    script.append (u32 (0));
    var stream = new FakeStream (script.data);
    var client = new RfbClient (stream);
    var closed = new Mailbox ();
    client.closed.connect ((reason) => closed.put (reason));
    client.start ();
    // The SetPixelFormat that follows ServerInit says the handshake is done.
    assert (stream.wait_written ({ Rfb.SET_PIXEL_FORMAT, 0, 0, 0, 32, 24 }));
    stream.hang_up ();
    assert (closed.get () != null);
    client.join ();
    var written = stream.written ();
    assert (Memory.cmp (written, "RFB 003.003\n".data, 12) == 0);
    assert (written[12] == 1);  // ClientInit, shared, straight after the version
    assert (client.width == 2);
}

void test_a_password_with_no_password_given_is_refused_by_name () {
    var stream = new FakeStream (server_greeting ("RFB 003.008\n", new uint8[16], 1, 1));
    var client = new RfbClient (stream);
    var failed = new Mailbox ();
    client.failed.connect ((reason) => failed.put (reason));
    client.start ();
    var reason = failed.get ();
    assert (reason != null && "password" in reason);
    client.join ();
}

void test_a_rejection_carries_the_servers_reason () {
    var script = new ByteArray ();
    script.append ("RFB 003.008\n".data);
    script.append ({ 0 });
    script.append (u32 (9));
    script.append ("too many!".data);
    var stream = new FakeStream (script.data);
    var client = new RfbClient (stream);
    var failed = new Mailbox ();
    client.failed.connect ((reason) => failed.put (reason));
    client.start ();
    var reason = failed.get ();
    assert (reason != null && "too many!" in reason);
    client.join ();
}

void test_a_rect_outside_the_screen_is_clipped_not_written_past_the_end () {
    var stream = new FakeStream (server_greeting ("RFB 003.008\n", new uint8[16], 2, 2));
    var update = new ByteArray ();
    update.append ({ Rfb.FRAMEBUFFER_UPDATE, 0 });
    update.append (u16 (1));
    update.append (rect_header (1, 1, 3, 3, Rfb.ENC_RAW));
    var colours = new uint32[9];
    for (int i = 0; i < 9; i++) {
        colours[i] = 0x0000ff;
    }
    update.append (pixels (colours));
    update.append ({ Rfb.BELL });
    stream.feed (update.data);

    var client = new RfbClient (stream, PASSWORD);
    var rang = new Mailbox ();
    client.bell.connect (() => rang.put ("ding"));
    client.start ();
    assert (rang.get () == "ding");
    stream.hang_up ();
    client.join ();
    assert (pixel_at (client, 1, 1) == 0x0000ff);
    assert (pixel_at (client, 0, 0) == 0);
}

void test_input_is_framed_as_rfb_expects () {
    var stream = new FakeStream (server_greeting ("RFB 003.008\n", new uint8[16], 100, 100));
    var client = new RfbClient (stream, PASSWORD);
    client.start ();
    assert (stream.wait_written ({ Rfb.FRAMEBUFFER_UPDATE_REQUEST, 0 }));

    client.send_key_click ({ 0xffe3, 0x63 });
    var keys = new ByteArray ();
    keys.append ({ Rfb.KEY_EVENT, 1, 0, 0 });
    keys.append (u32 (0xffe3));
    keys.append ({ Rfb.KEY_EVENT, 1, 0, 0 });
    keys.append (u32 (0x63));
    keys.append ({ Rfb.KEY_EVENT, 0, 0, 0 });
    keys.append (u32 (0x63));
    keys.append ({ Rfb.KEY_EVENT, 0, 0, 0 });
    keys.append (u32 (0xffe3));
    assert (stream.wait_written (keys.data));

    // Clamped to the screen.
    client.send_pointer (250, -3, 1);
    assert (stream.wait_written ({ Rfb.POINTER_EVENT, 1, 0, 99, 0, 0 }));

    client.send_cut_text ("é!");
    assert (stream.wait_written ({ Rfb.CLIENT_CUT_TEXT, 0, 0, 0, 0, 0, 0, 2, 0xe9, '!' }));

    client.stop ();
    client.join ();
}

int main (string[] args) {
    Test.init (ref args);
    Log.set_always_fatal (LogLevelFlags.LEVEL_ERROR | LogLevelFlags.LEVEL_CRITICAL);
    Test.add_func ("/rfb/session", test_a_session_from_handshake_to_pixels);
    Test.add_func ("/rfb/version-3.3", test_a_version_33_server_picks_the_security_type_itself);
    Test.add_func ("/rfb/missing-password", test_a_password_with_no_password_given_is_refused_by_name);
    Test.add_func ("/rfb/rejection-reason", test_a_rejection_carries_the_servers_reason);
    Test.add_func ("/rfb/clipped-rect", test_a_rect_outside_the_screen_is_clipped_not_written_past_the_end);
    Test.add_func ("/rfb/input", test_input_is_framed_as_rfb_expects);
    return Test.run ();
}
