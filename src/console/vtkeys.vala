/* Keystrokes to terminal bytes.
 *
 * The graphical consoles hand the guest a keysym. A terminal has no keyboard,
 * only a byte stream, and every key that is not a character has to be spelled
 * as an escape sequence before it means anything -- getting this wrong is what
 * makes arrow keys print "^[[A" at a prompt.
 *
 * Keyvals are X11 keysyms, which is what GDK keyvals are, so they match
 * Gdk.Key exactly without this needing GDK. The dialect is xterm's, because
 * that is what TERM says we are.
 */

namespace Proxima.VtKeys {

public const uint BACKSPACE = 0xFF08;
public const uint TAB = 0xFF09;
public const uint LINEFEED = 0xFF0A;
public const uint RETURN = 0xFF0D;
public const uint ESCAPE = 0xFF1B;
public const uint ISO_LEFT_TAB = 0xFE20;

public const uint HOME = 0xFF50;
public const uint LEFT = 0xFF51;
public const uint UP = 0xFF52;
public const uint RIGHT = 0xFF53;
public const uint DOWN = 0xFF54;
public const uint PAGE_UP = 0xFF55;
public const uint PAGE_DOWN = 0xFF56;
public const uint END = 0xFF57;
public const uint INSERT = 0xFF63;
public const uint DELETE = 0xFFFF;

public const uint KP_ENTER = 0xFF8D;
public const uint KP_HOME = 0xFF95;
public const uint KP_LEFT = 0xFF96;
public const uint KP_UP = 0xFF97;
public const uint KP_RIGHT = 0xFF98;
public const uint KP_DOWN = 0xFF99;
public const uint KP_PAGE_UP = 0xFF9A;
public const uint KP_PAGE_DOWN = 0xFF9B;
public const uint KP_END = 0xFF9C;
public const uint KP_INSERT = 0xFF9E;
public const uint KP_DELETE = 0xFF9F;

public const uint F1 = 0xFFBE;

/* The keypad's arrows and friends are the main block's keys as far as
 * anything reading the stream is concerned. */
private uint unalias (uint keyval) {
    switch (keyval) {
    case KP_ENTER: return RETURN;
    case KP_HOME: return HOME;
    case KP_LEFT: return LEFT;
    case KP_UP: return UP;
    case KP_RIGHT: return RIGHT;
    case KP_DOWN: return DOWN;
    case KP_PAGE_UP: return PAGE_UP;
    case KP_PAGE_DOWN: return PAGE_DOWN;
    case KP_END: return END;
    case KP_INSERT: return INSERT;
    case KP_DELETE: return DELETE;
    default: return keyval;
    }
}

/* Keys that change shape with DECCKM: CSI normally, SS3 in application
 * mode -- which readline turns on, so this is every bash prompt. */
private char cursor_final (uint keyval) {
    switch (keyval) {
    case UP: return 'A';
    case DOWN: return 'B';
    case RIGHT: return 'C';
    case LEFT: return 'D';
    case HOME: return 'H';
    case END: return 'F';
    default: return 0;
    }
}

/* Keys that are always CSI <number> ~. */
private int tilde_number (uint keyval) {
    switch (keyval) {
    case INSERT: return 2;
    case DELETE: return 3;
    case PAGE_UP: return 5;
    case PAGE_DOWN: return 6;
    default: return 0;
    }
}

/* F1-F4 are SS3 in xterm; the rest are tilde sequences whose numbers skip
 * 16 and 22 for reasons now purely historical. */
private const char[] FUNCTION_SS3 = { 'P', 'Q', 'R', 'S' };
private const int[] FUNCTION_TILDE = { 0, 0, 0, 0, 15, 17, 18, 19, 20, 21, 23, 24 };

private Bytes text (string value) {
    return new Bytes (value.data);
}

/* xterm's modifier parameter: 1 plus a bitmask, or 0 for none held. */
public int modifier_code (bool shift = false, bool alt = false, bool ctrl = false) {
    int mask = (shift ? 1 : 0) | (alt ? 2 : 0) | (ctrl ? 4 : 0);
    return mask != 0 ? mask + 1 : 0;
}

private Bytes csi (char final, int modifier, bool app) {
    if (modifier != 0) {
        return text ("\x1b[1;%d%c".printf (modifier, final));
    }
    return text (app ? "\x1bO%c".printf (final) : "\x1b[%c".printf (final));
}

private Bytes tilde (int number, int modifier) {
    if (modifier != 0) {
        return text ("\x1b[%d;%d~".printf (number, modifier));
    }
    return text ("\x1b[%d~".printf (number));
}

private Bytes with_alt (uint8[] sequence, bool alt) {
    if (!alt) {
        return new Bytes (sequence);
    }
    var prefixed = new uint8[sequence.length + 1];
    prefixed[0] = 0x1b;
    Memory.copy (&prefixed[1], sequence, sequence.length);
    return new Bytes (prefixed);
}

/* The control byte Ctrl+<c> produces, or -1. The whole range Ctrl+@
 * through Ctrl+_ has to work, not just the letters: Ctrl+C is the reason a
 * console is worth having. */
public int control_byte (unichar c) {
    if (c == 0) {
        return -1;
    }
    unichar code = c.isalpha () ? c.toupper () : c;
    if (code >= 0x40 && code <= 0x5F) {  // @ A-Z [ \ ] ^ _
        return (int) (code & 0x1F);
    }
    if (c == ' ') {
        return 0x00;
    }
    if (c == '?') {
        return 0x7f;
    }
    if (c == '/') {
        // Ctrl+/ is Ctrl+_ on a US layout, which is undo in readline.
        return 0x1f;
    }
    return -1;
}

/* The bytes a key press puts on the wire, or null to ignore it.
 *
 * `c` is the character the key types on its own (0 for none), which the
 * caller gets from Gdk.keyval_to_unicode: the layout question -- where is @
 * on a German keyboard? -- stays with GDK, which actually knows. */
public Bytes? key_sequence (uint keyval, unichar c = 0, bool ctrl = false, bool alt = false,
                            bool shift = false, bool cursor_app = false) {
    keyval = unalias (keyval);
    var modifier = modifier_code (shift, alt, ctrl);

    var final = cursor_final (keyval);
    if (final != 0) {
        // Home and End have no application form worth sending: SS3 H is not
        // what a modern terminfo expects, and CSI H works everywhere.
        var app = cursor_app && keyval != HOME && keyval != END;
        return csi (final, modifier, app);
    }

    var number = tilde_number (keyval);
    if (number != 0) {
        return tilde (number, modifier);
    }

    if (keyval >= F1 && keyval <= F1 + 11) {
        var index = (int) (keyval - F1);
        if (index < 4) {
            if (modifier == 0) {
                return text ("\x1bO%c".printf (FUNCTION_SS3[index]));
            }
            return text ("\x1b[1;%d%c".printf (modifier, FUNCTION_SS3[index]));
        }
        return tilde (FUNCTION_TILDE[index], modifier);
    }

    switch (keyval) {
    case RETURN:
    case LINEFEED:
        return with_alt ({ '\r' }, alt);
    case TAB:
        return with_alt ({ '\t' }, alt);
    case ESCAPE:
        return with_alt ({ 0x1b }, alt);
    case ISO_LEFT_TAB:
        return with_alt ("\x1b[Z".data, alt);
    case BACKSPACE:
        // DEL, not BS: xterm has sent 0x7f for decades and every stty on a
        // Linux guest expects it. Ctrl+Backspace is word-erase, the one place
        // the key does send BS.
        return with_alt ({ ctrl ? 0x08 : 0x7f }, alt);
    default:
        break;
    }

    if (ctrl) {
        var control = control_byte (c);
        if (control >= 0) {
            return with_alt ({ (uint8) control }, alt);
        }
        return null;
    }

    if (c == 0) {
        return null;
    }
    // Alt as Meta: prefix with ESC rather than setting the high bit, as every
    // terminal has since the key stopped being called Meta.
    return with_alt (c.to_string ().data, alt);
}

/* What a Send Key menu combination means to a terminal, if anything. Most
 * of the menu is aimed at a graphical guest; the ones with a terminal
 * equivalent are translated and the rest refused (null), so the status bar
 * can say why nothing happened.
 *
 * Ctrl+Alt+F<n> switches virtual terminals, a thing a console driver does.
 * There is none behind a pty, and sending the function key alone would run
 * whatever F2 is bound to in the program on screen -- a different action,
 * silently. */
public Bytes? menu_sequence (uint32[] keysyms) {
    if (keysyms.length == 2 && keysyms[0] == Keys.CONTROL_L && keysyms[1] == Keys.ESCAPE) {
        return new Bytes ({ 0x1b });  // Ctrl+Esc -> just Escape
    }
    bool ctrl = false, alt = false;
    uint32[] rest = {};
    foreach (var keysym in keysyms) {
        if (keysym == Keys.CONTROL_L || keysym == Keys.CONTROL_R) {
            ctrl = true;
        } else if (keysym == Keys.ALT_L || keysym == Keys.ALT_R) {
            alt = true;
        } else if (keysym != Keys.SHIFT_L && keysym != Keys.SHIFT_R) {
            rest += keysym;
        }
    }
    if (rest.length != 1) {
        return null;
    }
    var keyval = rest[0];
    if (ctrl && alt && keyval >= F1 && keyval <= F1 + 11) {
        return null;
    }
    unichar c = (keyval >= 0x20 && keyval <= 0x7E) ? (unichar) keyval : 0;
    return key_sequence (keyval, c, ctrl, alt);
}

}
