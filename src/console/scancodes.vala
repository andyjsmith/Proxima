/* PC XT (set 1) scancodes, which is what SPICE carries: a key's place on
 * the keyboard, not the letter on it. A code that has an 0xE0 prefix on the
 * wire is written 0x100 | code. */

namespace Proxima.Scancodes {

public const uint ENTER = 0x1C;
public const uint KP_ENTER = 0x11C;
public const uint CONTROL_L = 0x1D;
public const uint ALT_L = 0x38;
public const uint CONTROL_R = 0x11D;
public const uint ALT_R = 0x138;

/* Linux numbers its first 88 keys as the PC did; these are the rest. */
private const uint[] EVDEV = {
    89, 0x73, 92, 0x79, 93, 0x70, 94, 0x7B, 96, 0x11C, 97, 0x11D, 98, 0x135, 99, 0x137, 100, 0x138,
    102, 0x147, 103, 0x148, 104, 0x149, 105, 0x14B, 106, 0x14D, 107, 0x14F, 108, 0x150, 109, 0x151,
    110, 0x152, 111, 0x153, 113, 0x120, 114, 0x12E, 115, 0x130, 117, 0x59, 119, 0x146, 124, 0x7D,
    125, 0x15B, 126, 0x15C, 127, 0x15D,
};

/* By macOS virtual key code, 0x00 to 0x7E. */
private const uint[] MACOS = {
    0x1E, 0x1F, 0x20, 0x21, 0x23, 0x22, 0x2C, 0x2D, 0x2E, 0x2F, 0x56, 0x30, 0x10, 0x11, 0x12, 0x13,
    0x15, 0x14, 0x02, 0x03, 0x04, 0x05, 0x07, 0x06, 0x0D, 0x0A, 0x08, 0x0C, 0x09, 0x0B, 0x1B, 0x18,
    0x16, 0x1A, 0x17, 0x19, 0x1C, 0x26, 0x24, 0x28, 0x25, 0x27, 0x2B, 0x33, 0x35, 0x31, 0x32, 0x34,
    0x0F, 0x39, 0x29, 0x0E, 0, 0x01, 0x15C, 0x15B, 0x2A, 0x3A, 0x38, 0x1D, 0x36, 0x138, 0x11D, 0,
    0, 0x53, 0, 0x37, 0, 0x4E, 0, 0x45, 0x130, 0x12E, 0x120, 0x135, 0x11C, 0, 0x4A, 0,
    0, 0x59, 0x52, 0x4F, 0x50, 0x51, 0x4B, 0x4C, 0x4D, 0x47, 0, 0x48, 0x49, 0, 0, 0,
    0x3F, 0x40, 0x41, 0x3D, 0x42, 0x43, 0, 0x57, 0, 0x137, 0, 0x46, 0, 0x44, 0x15D, 0x58,
    0, 0x146, 0x152, 0x147, 0x149, 0x153, 0x3E, 0x14F, 0x3C, 0x151, 0x3B, 0x14B, 0x14D, 0x150, 0x148,
};

/* The keys the Send Key menu presses, which must not depend on what this
 * machine's keyboard layout has. */
private const uint[] KEYSYMS = {
    0xFFE3, 0x1D, 0xFFE4, 0x11D, 0xFFE1, 0x2A, 0xFFE2, 0x36, 0xFFE9, 0x38, 0xFFEA, 0x138,
    0xFFFF, 0x153, 0xFF08, 0x0E, 0xFF09, 0x0F, 0xFF1B, 0x01, 0xFF0D, 0x1C, 0xFF61, 0x137,
    0xFFEB, 0x15B, 0xFFEC, 0x15C,
    0xFFC8, 0x57, 0xFFC9, 0x58,
};

private uint find (uint[] pairs, uint key) {
    for (int i = 0; i + 1 < pairs.length; i += 2) {
        if (pairs[i] == key) {
            return pairs[i + 1];
        }
    }
    return 0;
}

/* From an X11 or Wayland hardware keycode, which is evdev's plus eight.
 * Zero, here and below, is a key with no PC equivalent. */
public uint from_x11 (uint keycode) {
    if (keycode <= 8) {
        return 0;
    }
    var code = keycode - 8;
    return code <= 88 && code != 84 && code != 85 ? code : find (EVDEV, code);
}

public uint from_macos (uint keycode) {
    return keycode < MACOS.length ? MACOS[keycode] : 0;
}

public uint from_keysym (uint32 keysym) {
    if (keysym >= Keys.F1 && keysym < Keys.F1 + 10) {
        return 0x3B + (keysym - Keys.F1);
    }
    return find (KEYSYMS, keysym);
}

/* Watches for Ctrl+Alt pressed and let go with nothing else: the way out of
 * a console that has the keyboard. Ctrl+Alt+F2 must not count. */
public class ReleaseChord : Object {
    private GenericSet<uint> down = new GenericSet<uint> (direct_hash, direct_equal);
    private bool armed;

    /* True when this event completes the chord. */
    public bool feed (uint scancode, bool pressed) {
        if (pressed) {
            down.add (scancode);
            armed = down.length == 2 && CONTROL_L in down && ALT_L in down;
            return false;
        }
        down.remove (scancode);
        var complete = armed && (scancode == CONTROL_L || scancode == ALT_L);
        armed = false;
        return complete;
    }

    public void reset () {
        down.remove_all ();
        armed = false;
    }
}

}
