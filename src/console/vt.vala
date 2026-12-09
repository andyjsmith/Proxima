/* A VT100/xterm terminal emulator: escape sequences in, screen buffer out.
 *
 * Proxmox's third console is a real character terminal, and nothing on the
 * way to the screen will emulate it for us: VTE does not exist on Windows --
 * MSYS2 ships no vte3 for any mingw target, because VTE is built around
 * POSIX ptys -- so the emulator is here, written out like the RFB client.
 *
 * Nothing in this file touches GTK. It turns bytes into a grid of styled
 * cells and answers questions about that grid; the console widget draws it.
 * That split is what keeps the awkward half testable without a display.
 *
 * The dialect is xterm's, which is what TERM=xterm-256color promises and
 * what Proxmox sets: 256-colour and truecolor SGR, the DEC private modes
 * full-screen programs use (autowrap, origin, alternate screen, application
 * cursor keys), and the line-drawing charset -- without which every ncurses
 * box, dialog and whiptail included, is a fence of lowercase letters.
 */

namespace Proxima.Vt {

// -- styling ---------------------------------------------------------------
//
// A colour is DEFAULT ("whatever the theme says"), 0-255 for a palette entry,
// or RGB_FLAG | 0xRRGGBB for a truecolor SGR. Palette entries stay indices so
// the widget can theme the 16 ANSI colours without the emulator knowing.

public const int DEFAULT = -1;
public const int RGB_FLAG = 0x1000000;

public int rgb (uint8 red, uint8 green, uint8 blue) {
    return RGB_FLAG | (red << 16) | (green << 8) | blue;
}

public bool is_rgb (int colour) {
    return colour >= RGB_FLAG;
}

/* One cell's appearance. Treated as immutable and shared: a run of text in
 * one colour is the same object repeated, which is what lets the renderer
 * split a row into runs by identity. Change one with with_*(), which makes
 * a new one. */
public class Style {
    public int fg = DEFAULT;
    public int bg = DEFAULT;
    public bool bold;
    public bool dim;
    public bool italic;
    public bool underline;
    public bool blink;
    public bool reverse;
    public bool hidden;
    public bool strike;

    private static Style? _plain = null;

    public static Style plain () {
        if (_plain == null) {
            _plain = new Style ();
        }
        return _plain;
    }

    public Style copy () {
        var other = new Style ();
        other.fg = fg;
        other.bg = bg;
        other.bold = bold;
        other.dim = dim;
        other.italic = italic;
        other.underline = underline;
        other.blink = blink;
        other.reverse = reverse;
        other.hidden = hidden;
        other.strike = strike;
        return other;
    }

    public bool equal (Style other) {
        return fg == other.fg && bg == other.bg && bold == other.bold && dim == other.dim
            && italic == other.italic && underline == other.underline && blink == other.blink
            && reverse == other.reverse && hidden == other.hidden && strike == other.strike;
    }

    public bool is_plain () {
        return equal (plain ());
    }
}

/* A cell's text rather than a single character, because a combining mark
 * belongs to the cell before it: "e" then U+0301 is one cell holding "é".
 *
 * The second half of a double-width character holds "" -- the renderer
 * skips it, and the emulator overwrites both halves together so a pair can
 * never be left with one side of it. */
public struct Cell {
    public string text;
    public Style style;

    public bool is_continuation { get { return text == ""; } }
}

private Cell blank () {
    return Cell () { text = " ", style = Style.plain () };
}

private Cell continuation () {
    return Cell () { text = "", style = Style.plain () };
}

/* A row of cells, and whether it ran into the next one. 'wrapped' is read
 * when copying a selection: a prompt long enough to fold is one line to the
 * person reading it, and pasting it back with a newline in the middle runs
 * half a command. */
public class Line {
    public Cell[] cells;
    public bool wrapped;

    public Line (int cols, bool wrapped = false) {
        cells = new Cell[cols];
        for (int i = 0; i < cols; i++) {
            cells[i] = blank ();
        }
        this.wrapped = wrapped;
    }

    /* The row as text, with the trailing blanks dropped. */
    public string text (int start = 0, int end = -1) {
        if (end < 0 || end > cells.length) {
            end = cells.length;
        }
        var buffer = new StringBuilder ();
        for (int i = start; i < end; i++) {
            buffer.append (cells[i].text);
        }
        return buffer.str.chomp ();
    }

    public void resize (int cols) {
        var current = cells.length;
        if (cols == current) {
            return;
        }
        cells.resize (cols);
        for (int i = current; i < cols; i++) {
            cells[i] = blank ();
        }
        if (cols < current) {
            wrapped = false;
        }
    }

    internal void fill (int from, int to, Cell cell) {
        for (int i = int.max (from, 0); i < int.min (to, cells.length); i++) {
            cells[i] = cell;
        }
    }
}

// -- character measurement -------------------------------------------------

/* Cells a character occupies: 0 for a combining mark, 2 for wide, else 1. */
public int char_width (unichar c) {
    if (c.iszerowidth ()) {
        return 0;
    }
    return c.iswide () ? 2 : 1;
}

/* The DEC Special Graphics set, selected with ESC ( 0 and left in force
 * until ESC ( B -- which is how every ncurses program draws a box. */
public unichar graphic (unichar c) {
    switch (c) {
    case '_': return ' ';
    case '`': return 0x25C6;  // ◆
    case 'a': return 0x2592;  // ▒
    case 'b': return 0x2409;  // ␉
    case 'c': return 0x240C;  // ␌
    case 'd': return 0x240D;  // ␍
    case 'e': return 0x240A;  // ␊
    case 'f': return 0x00B0;  // °
    case 'g': return 0x00B1;  // ±
    case 'h': return 0x2424;  // ␤
    case 'i': return 0x240B;  // ␋
    case 'j': return 0x2518;  // ┘
    case 'k': return 0x2510;  // ┐
    case 'l': return 0x250C;  // ┌
    case 'm': return 0x2514;  // └
    case 'n': return 0x253C;  // ┼
    case 'o': return 0x23BA;  // ⎺
    case 'p': return 0x23BB;  // ⎻
    case 'q': return 0x2500;  // ─
    case 'r': return 0x23BC;  // ⎼
    case 's': return 0x23BD;  // ⎽
    case 't': return 0x251C;  // ├
    case 'u': return 0x2524;  // ┤
    case 'v': return 0x2534;  // ┴
    case 'w': return 0x252C;  // ┬
    case 'x': return 0x2502;  // │
    case 'y': return 0x2264;  // ≤
    case 'z': return 0x2265;  // ≥
    case '{': return 0x03C0;  // π
    case '|': return 0x2260;  // ≠
    case '}': return 0x00A3;  // £
    case '~': return 0x00B7;  // ·
    default: return c;
    }
}

// -- the screen ------------------------------------------------------------

public const int DEFAULT_SCROLLBACK = 5000;

private struct SavedCursor {
    int x;
    int y;
    Style style;
    bool origin_mode;
    bool graphics;
    char charset0;
    char charset1;
    bool autowrap;
}

/* The grid, the cursor, and the modes that govern what writing does. */
public class Screen {
    public int cols { get; private set; }
    public int rows { get; private set; }
    public GenericArray<Line> lines;
    public GenericArray<Line> scrollback = new GenericArray<Line> ();
    public int scrollback_limit;
    /* Bumped on every change. The widget compares it with what it last drew,
     * so a sequence that changes nothing costs no redraw. */
    public uint64 revision;
    public string title = "";
    public int bell_count;

    public Style style;
    public int cursor_x;
    public int cursor_y;
    public bool cursor_visible;
    public int top;
    public int bottom;
    public bool autowrap;
    public bool origin_mode;
    public bool insert_mode;
    public bool cursor_keys_app;
    public bool keypad_app;
    public bool bracketed_paste;
    public int mouse_tracking;
    public bool[] tabstops;

    internal GenericArray<Line>? alternate;
    internal bool wrap_pending;
    internal bool graphics;
    internal char charsets[2];
    private SavedCursor? saved;

    public Screen (int cols = 80, int rows = 24, int scrollback = DEFAULT_SCROLLBACK) {
        this.cols = int.max (1, cols);
        this.rows = int.max (1, rows);
        scrollback_limit = scrollback;
        reset ();
    }

    // -- state -------------------------------------------------------------

    public void reset () {
        lines = new GenericArray<Line> ();
        for (int i = 0; i < rows; i++) {
            lines.add (new Line (cols));
        }
        alternate = null;
        style = Style.plain ();
        cursor_x = 0;
        cursor_y = 0;
        cursor_visible = true;
        top = 0;
        bottom = rows - 1;
        autowrap = true;
        origin_mode = false;
        insert_mode = false;
        cursor_keys_app = false;
        keypad_app = false;
        bracketed_paste = false;
        mouse_tracking = 0;
        wrap_pending = false;
        saved = null;
        graphics = false;
        charsets[0] = 'B';
        charsets[1] = 'B';
        reset_tabstops ();
        touch ();
    }

    private void reset_tabstops () {
        tabstops = new bool[cols];
        for (int x = 8; x < cols; x += 8) {
            tabstops[x] = true;
        }
    }

    public void touch () {
        revision++;
    }

    public bool in_alternate { get { return alternate != null; } }

    private void remember (Line line) {
        scrollback.add (line);
        if (scrollback.length > scrollback_limit) {
            scrollback.remove_range (0, scrollback.length - scrollback_limit);
        }
    }

    // -- geometry ----------------------------------------------------------

    /* Fit the grid to a new size, keeping as much as possible. No reflow: the
     * far side is told the new size and the shell redraws its prompt at it.
     * What matters is that nothing is lost off the top and the cursor stays
     * on the grid. */
    public bool resize (int new_cols, int new_rows) {
        new_cols = int.max (1, new_cols);
        new_rows = int.max (1, new_rows);
        if (new_cols == cols && new_rows == rows) {
            return false;
        }
        foreach (var line in lines.data) {
            line.resize (new_cols);
        }
        foreach (var line in scrollback.data) {
            line.resize (new_cols);
        }

        if (new_rows < rows) {
            // Off the top, not the bottom: the bottom is where the prompt and
            // the cursor are. Rows never written to are dropped rather than
            // filling the scrollback with blanks.
            var surplus = rows - new_rows;
            var keep_from = int.min (surplus, int.max (0, cursor_y - new_rows + 1));
            for (int i = 0; i < keep_from; i++) {
                if (lines[i].text () != "" && !in_alternate) {
                    remember (lines[i]);
                }
            }
            if (keep_from > 0) {
                lines.remove_range (0, keep_from);
            }
            if (lines.length > new_rows) {
                lines.remove_range (new_rows, lines.length - new_rows);
            }
            cursor_y -= keep_from;
        } else if (new_rows > rows) {
            for (int i = rows; i < new_rows; i++) {
                lines.add (new Line (new_cols));
            }
        }

        cols = new_cols;
        rows = new_rows;
        reset_tabstops ();
        top = 0;
        bottom = rows - 1;
        cursor_x = int.min (cursor_x, cols - 1);
        cursor_y = cursor_y.clamp (0, rows - 1);
        wrap_pending = false;
        touch ();
        return true;
    }

    // -- the grid ----------------------------------------------------------

    public Line line (int y) {
        return lines[y];
    }

    /* The rows to draw, `offset` lines back into the scrollback. Always
     * exactly `rows` Lines, so the renderer never runs off the history. */
    public Line[] display (int offset = 0) {
        offset = offset.clamp (0, scrollback.length);
        var result = new Line[rows];
        for (int i = 0; i < rows; i++) {
            int index = i - offset;
            result[i] = index < 0 ? scrollback[scrollback.length + index] : lines[index];
        }
        return result;
    }

    /* The scroll region moves up, as new output does. Only the primary
     * screen keeps history: letting vim's redraws in is how a terminal ends
     * up with a history full of half-drawn editor frames. */
    public void scroll_up (int count = 1) {
        for (int i = 0; i < count; i++) {
            var line = lines[top];
            lines.remove_index (top);
            if (top == 0 && !in_alternate) {
                remember (line);
            }
            lines.insert (bottom, new Line (cols));
        }
        touch ();
    }

    public void scroll_down (int count = 1) {
        for (int i = 0; i < count; i++) {
            lines.remove_index (bottom);
            lines.insert (top, new Line (cols));
        }
        touch ();
    }

    // -- writing -----------------------------------------------------------

    /* Printable text at the cursor, wrapping and scrolling as needed. */
    public void write (string text) {
        int index = 0;
        unichar c;
        while (text.get_next_char (ref index, out c)) {
            var width = char_width (c);
            if (width == 0) {
                // Joins the cell to the left -- which after a wide character
                // is two columns back, not one.
                combine (c);
                continue;
            }

            if (wrap_pending && autowrap) {
                line (cursor_y).wrapped = true;
                cursor_x = 0;
                index_down ();
                wrap_pending = false;
            }

            if (width == 2 && cursor_x == cols - 1) {
                // No room for both halves. Wrapping is what xterm does; the
                // alternative is drawing half a character.
                if (autowrap) {
                    line (cursor_y).wrapped = true;
                    cursor_x = 0;
                    index_down ();
                } else {
                    continue;
                }
            }
            if (width == 2 && cols < 2) {
                continue;
            }

            if (graphics) {
                c = graphic (c);
            }

            var row = line (cursor_y);
            if (insert_mode) {
                for (int x = cols - 1; x >= cursor_x + width; x--) {
                    row.cells[x] = row.cells[x - width];
                }
            }

            clear_pair (row, cursor_x);
            row.cells[cursor_x] = Cell () { text = c.to_string (), style = style };
            if (width == 2) {
                clear_pair (row, cursor_x + 1);
                row.cells[cursor_x + 1] = continuation ();
            }

            if (cursor_x + width >= cols) {
                // Deferred: a character in the last column leaves the cursor
                // on it. Only the *next* character wraps. Get this wrong and
                // every line exactly as wide as the terminal gains a blank
                // line after it.
                cursor_x = cols - 1;
                wrap_pending = true;
            } else {
                cursor_x += width;
            }
        }
        touch ();
    }

    /* Overwriting half a wide character clears the other half. */
    private void clear_pair (Line row, int x) {
        if (x >= 0 && x < cols && row.cells[x].is_continuation && x > 0) {
            row.cells[x - 1] = blank ();
        } else if (x + 1 >= 0 && x + 1 < cols && row.cells[x + 1].is_continuation) {
            row.cells[x + 1] = blank ();
        }
    }

    private void combine (unichar c) {
        var row = line (cursor_y);
        int x = cursor_x - 1;
        while (x >= 0 && row.cells[x].is_continuation) {
            x--;
        }
        if (x < 0) {
            return;
        }
        row.cells[x] = Cell () { text = row.cells[x].text + c.to_string (), style = row.cells[x].style };
    }

    // -- the cursor ----------------------------------------------------------

    /* x or y < 0 leaves that coordinate alone. */
    public void move_to (int x = -1, int y = -1) {
        if (y >= 0) {
            int low = origin_mode ? top : 0;
            int high = origin_mode ? bottom : rows - 1;
            if (origin_mode) {
                y += top;
            }
            cursor_y = y.clamp (low, high);
        }
        if (x >= 0) {
            cursor_x = x.clamp (0, cols - 1);
        }
        wrap_pending = false;
        touch ();
    }

    /* Vertical movement stops at the scroll region rather than scrolling it,
     * which keeps a full-screen program's status line still. */
    public void move_by (int dx = 0, int dy = 0) {
        if (dy != 0) {
            int low = cursor_y >= top ? top : 0;
            int high = cursor_y <= bottom ? bottom : rows - 1;
            cursor_y = (cursor_y + dy).clamp (low, high);
        }
        if (dx != 0) {
            cursor_x = (cursor_x + dx).clamp (0, cols - 1);
        }
        wrap_pending = false;
        touch ();
    }

    /* Down one row, scrolling at the bottom of the region. */
    internal void index_down () {
        if (cursor_y == bottom) {
            scroll_up ();
        } else if (cursor_y < rows - 1) {
            cursor_y++;
        }
    }

    internal void reverse_index () {
        if (cursor_y == top) {
            scroll_down ();
        } else if (cursor_y > 0) {
            cursor_y--;
        }
    }

    public void save_cursor () {
        saved = SavedCursor () {
            x = cursor_x, y = cursor_y, style = style, origin_mode = origin_mode,
            graphics = graphics, charset0 = charsets[0], charset1 = charsets[1], autowrap = autowrap
        };
    }

    public void restore_cursor () {
        if (saved == null) {
            move_to (0, 0);
            return;
        }
        cursor_x = int.min (saved.x, cols - 1);
        cursor_y = int.min (saved.y, rows - 1);
        style = saved.style;
        origin_mode = saved.origin_mode;
        graphics = saved.graphics;
        charsets[0] = saved.charset0;
        charsets[1] = saved.charset1;
        autowrap = saved.autowrap;
        wrap_pending = false;
        touch ();
    }

    // -- erasing and editing -------------------------------------------------

    public void erase_in_display (int mode = 0) {
        if (mode == 2 || mode == 3) {
            if (mode == 3) {
                scrollback.remove_range (0, scrollback.length);
            } else if (!in_alternate) {
                // `clear` at a prompt pushes the screen into the history
                // rather than destroying it -- that is where a terminal
                // session's scrollback actually comes from.
                foreach (var row in lines.data) {
                    if (row.text () != "") {
                        remember (row);
                    }
                }
            }
            for (int y = 0; y < rows; y++) {
                lines[y] = new Line (cols);
            }
        } else if (mode == 0) {
            erase_in_line (0);
            for (int y = cursor_y + 1; y < rows; y++) {
                lines[y] = new Line (cols);
            }
        } else if (mode == 1) {
            erase_in_line (1);
            for (int y = 0; y < cursor_y; y++) {
                lines[y] = new Line (cols);
            }
        }
        wrap_pending = false;
        touch ();
    }

    /* A blank in the current background, which is what erasing leaves. Only
     * the background travels: bold and underline are not visible on a space
     * and would surprise whatever writes there next. */
    private Cell erased () {
        if (style.bg == DEFAULT && !style.reverse) {
            return blank ();
        }
        var only = new Style ();
        only.bg = style.bg;
        only.reverse = style.reverse;
        return Cell () { text = " ", style = only };
    }

    public void erase_in_line (int mode = 0) {
        var row = line (cursor_y);
        var cell = erased ();
        if (mode == 0) {
            row.fill (cursor_x, cols, cell);
            row.wrapped = false;
        } else if (mode == 1) {
            row.fill (0, cursor_x + 1, cell);
        } else if (mode == 2) {
            row.fill (0, cols, cell);
            row.wrapped = false;
        }
        wrap_pending = false;
        touch ();
    }

    public void erase_chars (int count = 1) {
        line (cursor_y).fill (cursor_x, int.min (cursor_x + count, cols), erased ());
        touch ();
    }

    public void insert_lines (int count = 1) {
        if (cursor_y < top || cursor_y > bottom) {
            return;
        }
        for (int i = 0; i < int.min (count, bottom - cursor_y + 1); i++) {
            lines.remove_index (bottom);
            lines.insert (cursor_y, new Line (cols));
        }
        cursor_x = 0;
        touch ();
    }

    public void delete_lines (int count = 1) {
        if (cursor_y < top || cursor_y > bottom) {
            return;
        }
        for (int i = 0; i < int.min (count, bottom - cursor_y + 1); i++) {
            lines.remove_index (cursor_y);
            lines.insert (bottom, new Line (cols));
        }
        cursor_x = 0;
        touch ();
    }

    public void insert_chars (int count = 1) {
        var row = line (cursor_y);
        count = int.min (count, cols - cursor_x);
        for (int x = cols - 1; x >= cursor_x + count; x--) {
            row.cells[x] = row.cells[x - count];
        }
        row.fill (cursor_x, cursor_x + count, erased ());
        touch ();
    }

    public void delete_chars (int count = 1) {
        var row = line (cursor_y);
        count = int.min (count, cols - cursor_x);
        for (int x = cursor_x; x < cols - count; x++) {
            row.cells[x] = row.cells[x + count];
        }
        row.fill (cols - count, cols, erased ());
        touch ();
    }

    /* REP: the preceding character again, which some ncurses builds use. */
    public void repeat_last (int count = 1) {
        int x = cursor_x - 1;
        if (x < 0) {
            return;
        }
        var text = line (cursor_y).cells[x].text;
        if (text != "") {
            var repeated = new StringBuilder ();
            for (int i = 0; i < count; i++) {
                repeated.append (text);
            }
            write (repeated.str);
        }
    }

    // -- tabs ----------------------------------------------------------------

    public void tab (int count = 1) {
        for (int i = 0; i < count; i++) {
            int next = cols - 1;
            for (int x = cursor_x + 1; x < cols; x++) {
                if (tabstops[x]) {
                    next = x;
                    break;
                }
            }
            cursor_x = next;
        }
        wrap_pending = false;
        touch ();
    }

    public void back_tab (int count = 1) {
        for (int i = 0; i < count; i++) {
            int previous = 0;
            for (int x = cursor_x - 1; x >= 0; x--) {
                if (tabstops[x]) {
                    previous = x;
                    break;
                }
            }
            cursor_x = previous;
        }
        touch ();
    }

    // -- the alternate screen ------------------------------------------------

    public void set_alternate (bool enabled) {
        if (enabled == in_alternate) {
            return;
        }
        if (enabled) {
            alternate = lines;
            lines = new GenericArray<Line> ();
            for (int i = 0; i < rows; i++) {
                lines.add (new Line (cols));
            }
        } else {
            lines = alternate;
            alternate = null;
            foreach (var row in lines.data) {
                row.resize (cols);
            }
            while (lines.length < rows) {
                lines.add (new Line (cols));
            }
            if (lines.length > rows) {
                lines.remove_range (rows, lines.length - rows);
            }
        }
        top = 0;
        bottom = rows - 1;
        cursor_x = int.min (cursor_x, cols - 1);
        cursor_y = int.min (cursor_y, rows - 1);
        touch ();
    }

    // -- reading it back -----------------------------------------------------

    /* The screen as plain text, one row per line. */
    public string text (bool include_scrollback = false) {
        string[] parts = {};
        if (include_scrollback) {
            foreach (var row in scrollback.data) {
                parts += row.text ();
            }
        }
        foreach (var row in lines.data) {
            parts += row.text ();
        }
        return string.joinv ("\n", parts);
    }
}

// -- SGR -------------------------------------------------------------------

/* Fold a Select Graphic Rendition parameter list into a style. */
public Style apply_sgr (Style current, int[] arguments) {
    int[] params = arguments.length == 0 ? new int[] { 0 } : arguments;
    var style = current;
    Style? changed = null;  // copied on first change, so the input is never touched

    int index = 0;
    while (index < params.length) {
        var code = params[index++];
        if (code == 0) {
            style = Style.plain ();
            changed = null;
            continue;
        }
        if (changed == null) {
            changed = style.copy ();
            style = changed;
        }
        switch (code) {
        case 1: changed.bold = true; break;
        case 2: changed.dim = true; break;
        case 3: changed.italic = true; break;
        case 4: changed.underline = true; break;
        case 5:
        case 6: changed.blink = true; break;
        case 7: changed.reverse = true; break;
        case 8: changed.hidden = true; break;
        case 9: changed.strike = true; break;
        case 21: changed.bold = false; break;
        case 22: changed.bold = false; changed.dim = false; break;
        case 23: changed.italic = false; break;
        case 24: changed.underline = false; break;
        case 25: changed.blink = false; break;
        case 27: changed.reverse = false; break;
        case 28: changed.hidden = false; break;
        case 29: changed.strike = false; break;
        case 39: changed.fg = DEFAULT; break;
        case 49: changed.bg = DEFAULT; break;
        case 38:
        case 48:
            int colour;
            if (extended_colour (params, ref index, out colour)) {
                if (code == 38) {
                    changed.fg = colour;
                } else {
                    changed.bg = colour;
                }
            }
            break;
        default:
            if (code >= 30 && code <= 37) {
                changed.fg = code - 30;
            } else if (code >= 40 && code <= 47) {
                changed.bg = code - 40;
            } else if (code >= 90 && code <= 97) {
                changed.fg = code - 90 + 8;
            } else if (code >= 100 && code <= 107) {
                changed.bg = code - 100 + 8;
            }
            break;
        }
    }
    return style;
}

/* A 38/48 colour argument. The colon form (38:2:...) and the historical
 * semicolon form (38;2;...) arrive here already flattened into one list,
 * which is why this counts arguments rather than trusting a separator. */
private bool extended_colour (int[] params, ref int index, out int colour) {
    colour = DEFAULT;
    if (index >= params.length) {
        return false;
    }
    var kind = params[index++];
    if (kind == 5 && index < params.length) {
        colour = params[index++] & 0xFF;
        return true;
    }
    if (kind == 2 && index + 2 < params.length) {
        colour = rgb ((uint8) (params[index] & 0xFF), (uint8) (params[index + 1] & 0xFF),
                      (uint8) (params[index + 2] & 0xFF));
        index += 3;
        return true;
    }
    return false;
}

// -- UTF-8 ---------------------------------------------------------------

/* UTF-8 that may be split anywhere across reads: an incomplete sequence at
 * the end of one chunk is held for the next. Bytes that can never be UTF-8
 * become U+FFFD, as a replacing decoder does. */
public class Utf8Decoder {
    private uint8[] pending = new uint8[0];

    public string decode (uint8[] data) {
        uint8[] bytes;
        if (pending.length > 0) {
            bytes = new uint8[pending.length + data.length];
            Memory.copy (bytes, pending, pending.length);
            Memory.copy (&bytes[pending.length], data, data.length);
        } else {
            bytes = data;
        }
        pending = new uint8[0];

        var result = new StringBuilder.sized (bytes.length + 1);
        int i = 0;
        while (i < bytes.length) {
            uint8 lead = bytes[i];
            int need;
            unichar value;
            unichar minimum;
            if (lead < 0x80) {
                result.append_c ((char) lead);
                i++;
                continue;
            } else if (lead >= 0xC2 && lead <= 0xDF) {
                need = 1; value = lead & 0x1F; minimum = 0x80;
            } else if (lead >= 0xE0 && lead <= 0xEF) {
                need = 2; value = lead & 0x0F; minimum = 0x800;
            } else if (lead >= 0xF0 && lead <= 0xF4) {
                need = 3; value = lead & 0x07; minimum = 0x10000;
            } else {
                result.append_unichar (0xFFFD);
                i++;
                continue;
            }

            int j = 1;
            bool valid = true;
            for (; j <= need && i + j < bytes.length; j++) {
                if ((bytes[i + j] & 0xC0) != 0x80) {
                    valid = false;
                    break;
                }
                value = (value << 6) | (bytes[i + j] & 0x3F);
            }
            if (valid && i + need >= bytes.length) {
                // Ran out mid-sequence: hold it for the next chunk.
                pending = bytes[i:bytes.length];
                break;
            }
            if (!valid || value < minimum || value > 0x10FFFF || (value >= 0xD800 && value <= 0xDFFF)) {
                result.append_unichar (0xFFFD);
                i += valid ? need + 1 : j;
                continue;
            }
            result.append_unichar (value);
            i += need + 1;
        }
        return result.str;
    }
}

// -- the parser ------------------------------------------------------------

private enum State {
    GROUND,
    ESCAPE,
    CSI,
    OSC,
    STRING,
    CHARSET,
}

/* Bytes in, screen changes out, plus the replies the far side expects.
 *
 * Replies matter more than they look: a program asking "where is the
 * cursor?" (DSR) or "what are you?" (DA) waits for an answer, and silence
 * leaves it hanging. They go out through the response signal. */
public class Terminal : Object {
    public Screen screen;
    public signal void response (string data);

    private Utf8Decoder decoder = new Utf8Decoder ();
    private State state = State.GROUND;
    private StringBuilder params_text = new StringBuilder ();
    private StringBuilder private_text = new StringBuilder ();
    private StringBuilder intermediate = new StringBuilder ();
    private StringBuilder string_text = new StringBuilder ();
    private unichar string_kind = 0;
    private int charset_slot = 0;

    public Terminal (int cols = 80, int rows = 24, int scrollback = DEFAULT_SCROLLBACK) {
        screen = new Screen (cols, rows, scrollback);
    }

    public uint64 revision { get { return screen.revision; } }

    public bool resize (int cols, int rows) {
        return screen.resize (cols, rows);
    }

    // -- feeding -------------------------------------------------------------

    /* Any number of bytes, split anywhere: a UTF-8 sequence split across two
     * reads is held by the decoder, an escape sequence by the state machine.
     * A terminal that assumed whole sequences per read would corrupt roughly
     * whenever the network felt like it. */
    public void feed (uint8[] data) {
        var text = decoder.decode (data);
        if (text == "") {
            return;
        }
        var pending = new StringBuilder ();
        int index = 0;
        unichar c;
        while (text.get_next_char (ref index, out c)) {
            if (state == State.GROUND) {
                if (c < ' ' || c == 0x7f) {
                    if (pending.len > 0) {
                        screen.write (pending.str);
                        pending.truncate ();
                    }
                    control (c);
                } else {
                    pending.append_unichar (c);
                }
                continue;
            }
            switch (state) {
            case State.ESCAPE: escape (c); break;
            case State.CSI: csi (c); break;
            case State.OSC:
            case State.STRING: string_char (c); break;
            case State.CHARSET: designate (c); break;
            default: break;
            }
        }
        if (pending.len > 0) {
            screen.write (pending.str);
        }
    }

    public void feed_text (string text) {
        feed (text.data);
    }

    // -- C0 ------------------------------------------------------------------

    private void control (unichar c) {
        switch (c) {
        case 0x1b:
            state = State.ESCAPE;
            params_text.truncate ();
            private_text.truncate ();
            intermediate.truncate ();
            break;
        case '\r':
            screen.move_to (0);
            break;
        case '\n':
        case 0x0b:
        case 0x0c:
            screen.index_down ();
            screen.wrap_pending = false;
            screen.touch ();
            break;
        case 0x08:
            // Back over the deferred wrap first: after a character in the last
            // column the cursor is still on it, and a backspace there means
            // "leave that column", not "go to the one before it".
            if (screen.wrap_pending) {
                screen.wrap_pending = false;
            } else if (screen.cursor_x > 0) {
                screen.cursor_x--;
            }
            screen.touch ();
            break;
        case '\t':
            screen.tab ();
            break;
        case 0x07:
            screen.bell_count++;
            break;
        case 0x0e:
            charset_slot = 1;
            screen.graphics = screen.charsets[1] == '0';
            break;
        case 0x0f:
            charset_slot = 0;
            screen.graphics = screen.charsets[0] == '0';
            break;
        default:
            // NUL padding, XON and the rest: meaningless here.
            break;
        }
    }

    // -- ESC -----------------------------------------------------------------

    private void escape (unichar c) {
        switch (c) {
        case '[':
            state = State.CSI;
            params_text.truncate ();
            private_text.truncate ();
            intermediate.truncate ();
            return;
        case ']':
            state = State.OSC;
            string_text.truncate ();
            string_kind = ']';
            return;
        case 'P':
        case '^':
        case '_':
        case 'X':
            // DCS, PM, APC, SOS: nothing here answers them, but they are
            // swallowed to the terminator or their payload gets printed.
            state = State.STRING;
            string_text.truncate ();
            string_kind = c;
            return;
        case '(':
        case ')':
        case '*':
        case '+':
            state = State.CHARSET;
            charset_slot = "()*+".index_of_char (c);
            return;
        default:
            break;
        }

        state = State.GROUND;
        switch (c) {
        case '7': screen.save_cursor (); break;
        case '8': screen.restore_cursor (); break;
        case 'D': screen.index_down (); screen.touch (); break;
        case 'E': screen.index_down (); screen.move_to (0); break;
        case 'M': screen.reverse_index (); screen.touch (); break;
        case 'H':
            if (screen.cursor_x < screen.cols) {
                screen.tabstops[screen.cursor_x] = true;
            }
            break;
        case 'c': screen.reset (); break;
        case '=': screen.keypad_app = true; break;
        case '>': screen.keypad_app = false; break;
        default: break;
        }
    }

    /* ESC ( <c> and friends: which character set a slot holds. Only the slot
     * shifted in changes what is drawn, and nothing outside a DEC terminal
     * shifts to G1. */
    private void designate (unichar c) {
        state = State.GROUND;
        var slot = charset_slot < 2 ? charset_slot : 0;
        screen.charsets[slot] = c < 0x80 ? (char) c : 'B';
        screen.graphics = screen.charsets[0] == '0';
    }

    // -- strings ---------------------------------------------------------------

    /* Ended by BEL (xterm's shortcut) or ST, which is ESC \. */
    private void string_char (unichar c) {
        if (c == 0x07) {
            end_string ();
        } else if (c == 0x1b) {
            string_text.append_c ('\x1b');
        } else if (c == '\\' && string_text.str.has_suffix ("\x1b")) {
            string_text.truncate (string_text.len - 1);
            end_string ();
        } else if (c < ' ') {
            // A stray control byte means the string was never terminated;
            // abandoning it beats swallowing the rest of the session.
            end_string ();
            control (c);
        } else {
            string_text.append_unichar (c);
        }
    }

    private void end_string () {
        if (string_kind == ']') {
            osc (string_text.str);
        }
        state = State.GROUND;
        string_text.truncate ();
    }

    /* Operating System Command. In practice: the window title. 0 sets icon
     * name and title, 2 the title; 1 is the icon name alone. */
    private void osc (string payload) {
        int semicolon = payload.index_of_char (';');
        var code = semicolon >= 0 ? payload.substring (0, semicolon) : payload;
        var text = semicolon >= 0 ? payload.substring (semicolon + 1) : "";
        if (code == "0" || code == "2") {
            screen.title = text;
            screen.touch ();
        }
    }

    // -- CSI -------------------------------------------------------------------

    private void csi (unichar c) {
        if ((c >= '0' && c <= '9') || c == ';' || c == ':') {
            params_text.append_unichar (c);
            return;
        }
        if (c >= '<' && c <= '?') {
            private_text.append_unichar (c);
            return;
        }
        if (c >= ' ' && c <= '/') {
            intermediate.append_unichar (c);
            return;
        }

        state = State.GROUND;
        // Sub-parameters (the colon form of SGR) flatten into the same list.
        int[] params = {};
        foreach (unowned string part in params_text.str.replace (":", ";").split (";")) {
            int64 value = 0;
            if (part != "" && int64.try_parse (part, out value, null, 10) && value >= 0 && value <= int.MAX) {
                params += (int) value;
            } else {
                params += 0;
            }
        }
        dispatch (c, params, private_text.str, intermediate.str);
        params_text.truncate ();
        private_text.truncate ();
        intermediate.truncate ();
    }

    private static int arg (int[] params, int index = 0, int fallback = 1) {
        var value = index < params.length ? params[index] : 0;
        return value != 0 ? value : fallback;
    }

    private void dispatch (unichar final, int[] params, string private_prefix, string intermediates) {
        if (private_prefix != "") {
            // A private prefix makes it a different sequence, not a variant
            // of the same one. Falling through to the table below is how
            // ESC[>c -- vim asking what terminal this is -- was once answered
            // with a primary device-attributes report, which vim then read as
            // keystrokes: ESC left insert mode and 'c' started a change.
            private_dispatch (final, params, private_prefix);
            return;
        }
        if (intermediates != "") {
            // Only DECSCUSR (cursor shape) is common, and it is cosmetic
            // here, so intermediates are dropped rather than guessed at.
            return;
        }

        switch (final) {
        case '@': screen.insert_chars (arg (params)); break;
        case 'A': screen.move_by (0, -arg (params)); break;
        case 'B': screen.move_by (0, arg (params)); break;
        case 'C': screen.move_by (arg (params), 0); break;
        case 'D': screen.move_by (-arg (params), 0); break;
        case 'E': screen.move_by (0, arg (params)); screen.move_to (0); break;
        case 'F': screen.move_by (0, -arg (params)); screen.move_to (0); break;
        case 'G':
        case '`': screen.move_to (arg (params) - 1); break;
        case 'H':
        case 'f': screen.move_to (arg (params, 1) - 1, arg (params, 0) - 1); break;
        case 'I': screen.tab (arg (params)); break;
        case 'J': screen.erase_in_display (arg (params, 0, 0)); break;
        case 'K': screen.erase_in_line (arg (params, 0, 0)); break;
        case 'L': screen.insert_lines (arg (params)); break;
        case 'M': screen.delete_lines (arg (params)); break;
        case 'P': screen.delete_chars (arg (params)); break;
        case 'S': screen.scroll_up (arg (params)); break;
        case 'T': screen.scroll_down (arg (params)); break;
        case 'X': screen.erase_chars (arg (params)); break;
        case 'Z': screen.back_tab (arg (params)); break;
        case 'b': screen.repeat_last (arg (params)); break;
        case 'd': screen.move_to (-1, arg (params) - 1); break;
        case 'c':
            // "I am a VT102": enough for anything that asks, and a smaller
            // promise than a VT220 with options.
            response ("\x1b[?6c");
            break;
        case 'g':
            if (arg (params, 0, 0) == 3) {
                for (int x = 0; x < screen.tabstops.length; x++) {
                    screen.tabstops[x] = false;
                }
            } else if (screen.cursor_x < screen.tabstops.length) {
                screen.tabstops[screen.cursor_x] = false;
            }
            break;
        case 'h':
        case 'l':
            foreach (var code in params) {
                if (code == 4) {
                    screen.insert_mode = final == 'h';
                }
            }
            break;
        case 'm':
            screen.style = apply_sgr (screen.style, params);
            break;
        case 'n':
            if (arg (params, 0, 0) == 6) {
                response ("\x1b[%d;%dR".printf (report_row (), screen.cursor_x + 1));
            } else if (arg (params, 0, 0) == 5) {
                response ("\x1b[0n");
            }
            break;
        case 'r':
            var region_top = arg (params) - 1;
            var region_bottom = arg (params, 1, screen.rows) - 1;
            if (0 <= region_top && region_top < region_bottom && region_bottom < screen.rows) {
                screen.top = region_top;
                screen.bottom = region_bottom;
                screen.move_to (0, 0);
            }
            break;
        case 's': screen.save_cursor (); break;
        case 'u': screen.restore_cursor (); break;
        case 't':
            // XTWINOPS. Window manipulation is refused by every terminal
            // worth using, but the size questions are asked in earnest and go
            // unanswered at the cost of a startup stall.
            if (arg (params, 0, 0) == 18) {
                response ("\x1b[8;%d;%dt".printf (screen.rows, screen.cols));
            } else if (arg (params, 0, 0) == 14) {
                // In pixels, which only the widget knows. Zero is the
                // documented way to say so.
                response ("\x1b[4;0;0t");
            }
            break;
        default:
            break;
        }
    }

    private int report_row () {
        var row = screen.cursor_y + 1;
        if (screen.origin_mode) {
            row -= screen.top;
        }
        return row;
    }

    /* CSI with a private prefix: ?, >, < or =. A short list that ends in
     * silence. Most of what arrives is a program negotiating a feature this
     * terminal lacks -- modifyOtherKeys, the kitty keyboard protocol, focus
     * reporting -- and the answer to those is to do nothing. Queries are the
     * exception: the asker waits, so they get a reply in the form asked. */
    private void private_dispatch (unichar final, int[] params, string prefix) {
        if (prefix == "?" && (final == 'h' || final == 'l')) {
            set_private_modes (params, final == 'h');
        } else if (prefix == ">" && final == 'c') {
            // Secondary DA, answered as an unremarkable VT220. The '>' in
            // the reply is what makes it match the question.
            response ("\x1b[>0;10;1c");
        } else if (prefix == "=" && final == 'c') {
            // Tertiary DA: no unit ID, so an empty DECRPTUI.
            response ("\x1bP!|00000000\x1b\\");
        } else if (prefix == "?" && final == 'n' && params.length > 0 && params[0] == 6) {
            // DECXCPR: DSR 6's answer, marked as the private form.
            response ("\x1b[?%d;%dR".printf (report_row (), screen.cursor_x + 1));
        }
    }

    private void set_private_modes (int[] params, bool enabled) {
        foreach (var code in params) {
            switch (code) {
            case 1: screen.cursor_keys_app = enabled; break;
            case 6:
                screen.origin_mode = enabled;
                screen.move_to (0, 0);
                break;
            case 7: screen.autowrap = enabled; break;
            case 25:
                screen.cursor_visible = enabled;
                screen.touch ();
                break;
            case 9:
            case 1000:
            case 1002:
            case 1003:
            case 1005:
            case 1006:
            case 1015:
                // Remembered, not acted on: whether the far side wants mouse
                // reports decides whether a click goes to it or selects text.
                screen.mouse_tracking = enabled ? code : 0;
                break;
            case 47:
            case 1047:
            case 1049:
                if (code == 1049 && enabled) {
                    screen.save_cursor ();
                }
                screen.set_alternate (enabled);
                if (code == 1049) {
                    if (enabled) {
                        screen.erase_in_display (2);
                    } else {
                        screen.restore_cursor ();
                    }
                }
                break;
            case 1048:
                if (enabled) {
                    screen.save_cursor ();
                } else {
                    screen.restore_cursor ();
                }
                break;
            case 2004: screen.bracketed_paste = enabled; break;
            default: break;
            }
        }
    }
}

}
