/* X11 keysyms, and the combinations the Send Key menu offers.
 *
 * Both graphical protocols speak keysyms -- spice-gtk takes them as
 * integers, RFB carries them on the wire -- so the table lives here once.
 *
 * The menu is for the combinations the host will not let through: Alt+Tab
 * switches windows here, Ctrl+Alt+F2 switches this machine's virtual
 * terminals on a Linux desktop, PrintScreen belongs to screenshot tools.
 * None reach the guest by being pressed, so they are asked for by name.
 */

namespace Proxima.Keys {

public const uint32 CONTROL_L = 0xFFE3;
public const uint32 CONTROL_R = 0xFFE4;
public const uint32 SHIFT_L = 0xFFE1;
public const uint32 SHIFT_R = 0xFFE2;
public const uint32 ALT_L = 0xFFE9;
public const uint32 ALT_R = 0xFFEA;
public const uint32 DELETE = 0xFFFF;
public const uint32 BACKSPACE = 0xFF08;
public const uint32 TAB = 0xFF09;
public const uint32 ESCAPE = 0xFF1B;
public const uint32 PRINT = 0xFF61;

/* F1..F12 are consecutive. */
public const uint32 F1 = 0xFFBE;
public const int FUNCTION_KEYS = 12;

public const uint32[] CTRL_ALT_DEL = { CONTROL_L, ALT_L, DELETE };

/* The keysym for F<number>, counting from 1. */
public uint32 function_key (int number) {
    return_val_if_fail (number >= 1 && number <= FUNCTION_KEYS, F1);
    return F1 + number - 1;
}

/* One entry in the Send Key menu, or a separator (label null). */
public class Combination : Object {
    public string? label { get; construct; }
    public uint32[] keysyms;

    public Combination (string? label, uint32[] keysyms = {}) {
        Object (label: label);
        this.keysyms = keysyms;
    }

    public bool is_separator { get { return label == null; } }
}

private Combination[]? menu = null;

public unowned Combination[] send_keys () {
    if (menu == null) {
        Combination[] entries = {
            new Combination ("Ctrl+Alt+Del", CTRL_ALT_DEL),
            // Kills the X server on a Linux guest that allows it: the way out
            // of a wedged desktop.
            new Combination ("Ctrl+Alt+Backspace", { CONTROL_L, ALT_L, BACKSPACE }),
            new Combination (null),
        };
        for (int n = 1; n <= FUNCTION_KEYS; n++) {
            entries += new Combination ("Ctrl+Alt+F%d".printf (n), { CONTROL_L, ALT_L, function_key (n) });
        }
        entries += new Combination (null);
        entries += new Combination ("Alt+Tab", { ALT_L, TAB });
        entries += new Combination ("Alt+Shift+Tab", { ALT_L, SHIFT_L, TAB });
        entries += new Combination ("Alt+F4", { ALT_L, function_key (4) });
        entries += new Combination ("Ctrl+Esc", { CONTROL_L, ESCAPE });
        entries += new Combination ("PrintScreen", { PRINT });
        menu = entries;
    }
    return menu;
}

}
