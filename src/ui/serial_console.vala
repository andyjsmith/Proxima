/* A Proxmox termproxy console.
 *
 * The text console. A container's VNC console is a picture of a terminal:
 * you cannot select a path out of it, the font is the server's and a
 * 200-column window still gets 80 columns. This talks to the real thing, so
 * the text stays text.
 *
 * Drawing is cell-based. The emulator (console/vt.vala) owns the grid; this
 * reads it, splits each row into runs sharing a style and draws each run as
 * one Pango layout -- a screen of output is a handful of runs per row and
 * two thousand cells.
 *
 * The emulator is fed on the reader thread, so a boot log arriving in one
 * burst of tens of kilobytes never blocks the main loop. A single thread made
 * reading the grid from the draw handler safe enough; here a mutex does. */

namespace Proxima {

namespace SerialColours {
    // Tango, which is what GNOME Terminal ships and most people picture as
    // "terminal colours". 8 is a grey, not a lighter black, because programs
    // that use it for dimmed text expect that.
    public const uint8[] ANSI = {
        0x2E, 0x34, 0x36, 0xCC, 0x00, 0x00, 0x4E, 0x9A, 0x06, 0xC4, 0xA0, 0x00,
        0x34, 0x65, 0xA4, 0x75, 0x50, 0x7B, 0x06, 0x98, 0x9A, 0xD3, 0xD7, 0xCF,
        0x55, 0x57, 0x53, 0xEF, 0x29, 0x29, 0x8A, 0xE2, 0x34, 0xFC, 0xE9, 0x4F,
        0x72, 0x9F, 0xCF, 0xAD, 0x7F, 0xA8, 0x34, 0xE2, 0xE2, 0xEE, 0xEE, 0xEC,
    };
    public const uint32 DEFAULT_FG = 0xD3D7CF;
    public const uint32 DEFAULT_BG = 0x1C1C1C;
    public const uint32 CURSOR = 0xD3D7CF;
    public const uint32 SELECTION_BG = 0x3D5A80;

    /* The xterm 256-colour palette: 16 named, a 6x6x6 cube, 24 greys. */
    public uint32 palette (int index) {
        if (index < 16) {
            return ((uint32) ANSI[index * 3] << 16) | ((uint32) ANSI[index * 3 + 1] << 8) | ANSI[index * 3 + 2];
        }
        if (index < 232) {
            uint8[] steps = { 0, 95, 135, 175, 215, 255 };
            var cube = index - 16;
            return ((uint32) steps[cube / 36] << 16) | ((uint32) steps[(cube / 6) % 6] << 8) | steps[cube % 6];
        }
        var level = (uint32) (8 + (index - 232) * 10);
        return (level << 16) | (level << 8) | level;
    }

    public uint32 resolve (int colour, uint32 fallback) {
        if (colour == Vt.DEFAULT) {
            return fallback;
        }
        if (Vt.is_rgb (colour)) {
            return (uint32) (colour & 0xFFFFFF);
        }
        return colour >= 0 && colour < 256 ? palette (colour) : fallback;
    }

    public void source (Cairo.Context context, uint32 colour) {
        context.set_source_rgb (((colour >> 16) & 0xFF) / 255.0, ((colour >> 8) & 0xFF) / 255.0,
                                (colour & 0xFF) / 255.0);
    }
}

public class SerialConsole : ConsoleView {
    public const int MIN_FONT_SIZE = 6;
    public const int MAX_FONT_SIZE = 32;
    public const int DEFAULT_FONT_SIZE = 11;

    /* The font size changed from the keyboard or wheel, to be remembered. */
    public signal void font_size_changed (int size);

    private Vt.Terminal terminal;
    private Mutex grid;
    private TermProxyClient? client;
    private TermProxy.Session session;
    private HttpsClient? transport;
    private bool closed;
    private bool is_connected;
    private uint64 drawn_revision = uint64.MAX;
    private int scroll_offset;
    private int font_size;
    private Pango.FontDescription font;
    private int cell_width = 8;
    private int cell_height = 16;
    private uint resize_source;
    private int64 last_sample = -1;
    private uint64 last_bytes;
    private bool updating_adjustment;

    // Selection, held in absolute rows (scrollback plus screen) so that
    // scrolling the view does not move what is selected.
    private bool has_selection;
    private int sel_start_row;
    private int sel_start_col;
    private int sel_end_row;
    private int sel_end_col;
    private bool selecting;

    private Gtk.DrawingArea area;
    private Gtk.Scrollbar scrollbar;
    private Gtk.Adjustment adjustment;
    private ConsoleStatusPanel panel;

    public SerialConsole (string guest_key, TermProxy.Session session, HttpsClient? transport, string title,
                          int font_size = DEFAULT_FONT_SIZE, int scrollback = Vt.DEFAULT_SCROLLBACK,
                          bool view_only = false) {
        Object (orientation: Gtk.Orientation.VERTICAL, protocol: "serial", guest_key: guest_key, title: title);
        this.session = session;
        this.transport = transport;
        no_input = view_only;
        this.font_size = font_size > 0 ? font_size.clamp (MIN_FONT_SIZE, MAX_FONT_SIZE) : DEFAULT_FONT_SIZE;
        terminal = new Vt.Terminal (80, 24, scrollback);
        terminal.response.connect ((data) => send ((uint8[]) data.to_utf8 ()));

        area = new Gtk.DrawingArea ();
        area.can_focus = true;
        area.hexpand = true;
        area.vexpand = true;
        area.add_events (Gdk.EventMask.BUTTON_PRESS_MASK | Gdk.EventMask.BUTTON_RELEASE_MASK
                         | Gdk.EventMask.POINTER_MOTION_MASK | Gdk.EventMask.SCROLL_MASK
                         | Gdk.EventMask.SMOOTH_SCROLL_MASK | Gdk.EventMask.KEY_PRESS_MASK
                         | Gdk.EventMask.ENTER_NOTIFY_MASK | Gdk.EventMask.FOCUS_CHANGE_MASK);
        area.draw.connect (on_draw);
        area.size_allocate.connect ((allocation) => apply_size (allocation.width, allocation.height));
        area.key_press_event.connect (on_key);
        area.button_press_event.connect (on_button_press);
        area.button_release_event.connect (on_button_release);
        area.motion_notify_event.connect (on_motion);
        area.scroll_event.connect (on_scroll);
        area.enter_notify_event.connect (() => { area.grab_focus (); return false; });
        // The block cursor is filled while the terminal has the keyboard and
        // hollow while it does not: the only cue that typing goes elsewhere.
        area.focus_in_event.connect (() => { invalidate (); return false; });
        area.focus_out_event.connect (() => { invalidate (); return false; });
        area.realize.connect (measure_font);
        measure_font ();

        scrollbar = new Gtk.Scrollbar (Gtk.Orientation.VERTICAL, null);
        adjustment = scrollbar.adjustment;
        adjustment.value_changed.connect (on_scrollbar);
        scrollbar.no_show_all = true;

        var row = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 0);
        row.pack_start (area, true, true, 0);
        row.pack_start (scrollbar, false, false, 0);

        var overlay = new Gtk.Overlay ();
        overlay.add (row);
        panel = new ConsoleStatusPanel ();
        panel.reconnect.connect (() => reconnect_requested ());
        overlay.add_overlay (panel);
        pack_start (overlay, true, true, 0);
        panel.show_message (CONNECTING_TITLE, "Opening the console session.", CONNECTING_ICON, false, null, true);

        report ("connecting...");
        connect_session ();
    }

    public override bool connected { get { return is_connected; } }

    public override bool supports (string feature) {
        // A terminal has no framebuffer: nothing to scale, no codec, no
        // frame to refresh, and no keyboard controller for Ctrl+Alt+Del.
        return feature == "send_keys" || feature == "view_only";
    }

    public int current_font_size { get { return font_size; } }

    // -- setup ---------------------------------------------------------------

    private void connect_session () {
        int cols, rows;
        grid.lock ();
        cols = terminal.screen.cols;
        rows = terminal.screen.rows;
        grid.unlock ();
        var url = session.url;
        var headers = session.headers;
        new Thread<bool> ("serial-connect-" + title, () => {
            WebSocketStream stream;
            try {
                stream = new WebSocketStream (url, headers, transport);
            } catch (Error e) {
                var reason = TermProxy.friendly_reason (e);
                Idle.add (() => { on_closed (reason); return false; });
                return false;
            }
            var made = new TermProxyClient (stream, session.user, session.ticket, cols, rows, title);
            made.data_received.connect (on_data);
            made.status.connect ((text) => Idle.add (() => { on_client_status (text); return false; }));
            made.closed.connect ((reason) => Idle.add (() => { on_closed (reason); return false; }));
            Idle.add (() => {
                if (closed) {
                    made.stop ();
                    return false;
                }
                client = made;
                made.start ();
                return false;
            });
            return true;
        });
    }

    private void on_client_status (string text) {
        if (closed) {
            return;
        }
        if (text == "connected") {
            is_connected = true;
            panel.hide_message ();
            invalidate ();
        }
        report (text);
    }

    // -- font and geometry ---------------------------------------------------

    /* The cell box, measured rather than guessed: a monospace font's advance
     * is not its em, and a cell built from the wrong one drifts a pixel per
     * column until the right of the screen is visibly wrong. */
    private void measure_font () {
        font = Pango.FontDescription.from_string ("monospace %d".printf (font_size));
        var metrics = area.get_pango_context ().get_metrics (font, null);
        cell_width = int.max (1, metrics.get_approximate_digit_width () / Pango.SCALE);
        var ascent = metrics.get_ascent () / Pango.SCALE;
        var descent = metrics.get_descent () / Pango.SCALE;
        cell_height = int.max (1, ascent + descent);
    }

    public bool set_font_size (int size) {
        size = size.clamp (MIN_FONT_SIZE, MAX_FONT_SIZE);
        if (size == font_size) {
            return false;
        }
        font_size = size;
        measure_font ();
        font_size_changed (size);
        // The window did not change, so the number of cells that fit did.
        apply_size (area.get_allocated_width (), area.get_allocated_height ());
        invalidate ();
        return true;
    }

    private void apply_size (int width, int height) {
        var cols = int.max (1, width / cell_width);
        var rows = int.max (1, height / cell_height);
        grid.lock ();
        var same = cols == terminal.screen.cols && rows == terminal.screen.rows;
        if (!same) {
            terminal.resize (cols, rows);
        }
        grid.unlock ();
        if (same) {
            return;
        }
        sync_adjustment ();
        invalidate ();
        // Coalesced: dragging a window edge gives an allocation per frame,
        // and telling the far side about each makes the shell redraw its
        // prompt dozens of times for one resize.
        if (resize_source != 0) {
            Source.remove (resize_source);
        }
        resize_source = Timeout.add (120, () => {
            resize_source = 0;
            if (client != null && !closed) {
                grid.lock ();
                var c = terminal.screen.cols;
                var r = terminal.screen.rows;
                grid.unlock ();
                client.send_resize (c, r);
            }
            return false;
        });
    }

    // -- incoming data -------------------------------------------------------

    /* The reader thread: parse here, draw on the main loop. */
    private void on_data (Bytes data) {
        if (closed) {
            return;
        }
        grid.lock ();
        terminal.feed (data.get_data ());
        grid.unlock ();
        // Output means the person wants the bottom, which is what makes
        // `tail -f` usable at all.
        AtomicInt.set (ref scroll_offset, 0);
        queue_draw_soon ();
    }

    private void send (uint8[] data) {
        if (client != null && !closed) {
            client.send_input (data);
        }
    }

    private void queue_draw_soon () {
        if (AtomicInt.compare_and_exchange (ref pending_draw_flag, 0, 1)) {
            Idle.add (() => {
                AtomicInt.set (ref pending_draw_flag, 0);
                if (closed) {
                    return false;
                }
                if (terminal.revision != drawn_revision) {
                    sync_adjustment ();
                    area.queue_draw ();
                }
                return false;
            });
        }
    }

    private int pending_draw_flag;

    private void invalidate () {
        drawn_revision = uint64.MAX;
        if (!closed) {
            area.queue_draw ();
        }
    }

    // -- scrollback ----------------------------------------------------------

    private int history_length () {
        grid.lock ();
        var history = terminal.screen.scrollback.length;
        grid.unlock ();
        return history;
    }

    private void sync_adjustment () {
        grid.lock ();
        var history = terminal.screen.scrollback.length;
        var rows = terminal.screen.rows;
        grid.unlock ();
        updating_adjustment = true;
        adjustment.configure (history - scroll_offset, 0, history + rows, 1, int.max (1, rows - 1), rows);
        updating_adjustment = false;
        scrollbar.visible = history > 0;
    }

    private void on_scrollbar () {
        if (updating_adjustment || closed) {
            return;
        }
        var history = history_length ();
        var offset = (history - (int) adjustment.value).clamp (0, history);
        if (offset != scroll_offset) {
            scroll_offset = offset;
            invalidate ();
        }
    }

    /* Move the view through the history. Positive is back in time. */
    public bool scroll_by (int lines) {
        var history = history_length ();
        var offset = (scroll_offset + lines).clamp (0, history);
        if (offset != scroll_offset) {
            scroll_offset = offset;
            sync_adjustment ();
            invalidate ();
        }
        return true;
    }

    private bool on_scroll (Gdk.EventScroll event) {
        var direction = scroll_direction (event);
        if ((event.state & Gdk.ModifierType.CONTROL_MASK) != 0) {
            if (direction != 0) {
                set_font_size (font_size + (direction < 0 ? 1 : -1));
            }
            return true;
        }
        if (direction != 0) {
            return scroll_by (-direction * 3);
        }
        return false;
    }

    /* -1 up, 1 down, 0 neither. Horizontal wheels report neither rather than
     * falling through to "down" and scrolling the history sideways. */
    private static int scroll_direction (Gdk.EventScroll event) {
        if (event.direction == Gdk.ScrollDirection.SMOOTH) {
            double dx, dy;
            event.get_scroll_deltas (out dx, out dy);
            return dy < 0 ? -1 : (dy > 0 ? 1 : 0);
        }
        if (event.direction == Gdk.ScrollDirection.UP) {
            return -1;
        }
        return event.direction == Gdk.ScrollDirection.DOWN ? 1 : 0;
    }

    // -- drawing -------------------------------------------------------------

    private void colours (Vt.Style style, bool selected, out uint32 foreground, out uint32 background) {
        foreground = SerialColours.resolve (style.fg, SerialColours.DEFAULT_FG);
        background = SerialColours.resolve (style.bg, SerialColours.DEFAULT_BG);
        if (style.bold && style.fg >= 0 && style.fg < 8) {
            // Bold has meant "the bright half" for as long as there has been
            // one, and plenty of prompts still rely on it for their colour.
            foreground = SerialColours.palette (style.fg + 8);
        }
        if (style.reverse) {
            var swap = foreground;
            foreground = background;
            background = swap;
        }
        if (style.dim) {
            foreground = ((foreground >> 1) & 0x7F7F7F);
        }
        if (style.hidden) {
            foreground = background;
        }
        if (selected) {
            background = SerialColours.SELECTION_BG;
        }
    }

    /* A layout from the widget's own PangoContext, never one built from the
     * cairo target: that carries no resolution, so Pango assumes 96 dpi
     * while the cells were measured at the screen's. The two agree on Linux
     * and Windows and not on macOS, where every glyph drifted right of its
     * cell. The widget's context also carries the font options. */
    private Pango.Layout text_layout () {
        var layout = new Pango.Layout (area.get_pango_context ());
        layout.set_font_description (font);
        return layout;
    }

    private bool on_draw (Cairo.Context context) {
        if (closed) {
            return false;
        }
        paint (context, area.get_allocated_width (), area.get_allocated_height (), !is_connected || pending);
        return false;
    }

    private void paint (Cairo.Context context, int width, int height, bool offline) {
        SerialColours.source (context, SerialColours.DEFAULT_BG);
        context.paint ();
        var layout = text_layout ();

        grid.lock ();
        var lines = terminal.screen.display (scroll_offset);
        var history = terminal.screen.scrollback.length;
        var cols = terminal.screen.cols;
        for (int row = 0; row < lines.length; row++) {
            var y = row * cell_height;
            if (y > height) {
                break;
            }
            draw_line (context, layout, lines[row], y, history - scroll_offset + row, cols);
        }
        draw_cursor (context, layout);
        drawn_revision = terminal.revision;
        grid.unlock ();

        if (offline) {
            draw_offline_effect (context, width, height);
        }
    }

    /* A row as runs sharing one style, each split further only where the
     * selection cuts through it. */
    private void draw_line (Cairo.Context context, Pango.Layout layout, Vt.Line line, int y, int absolute,
                            int cols) {
        int low = -1, high = -1;
        if (has_selection) {
            int sr, sc, er, ec;
            selection_span (out sr, out sc, out er, out ec);
            if (absolute >= sr && absolute <= er) {
                low = absolute == sr ? sc : 0;
                high = absolute == er ? ec : cols;
            }
        }
        int start = 0;
        Vt.Style? current = null;
        bool current_selected = false;
        var text = new StringBuilder ();
        for (int column = 0; column < line.cells.length; column++) {
            var cell = line.cells[column];
            if (cell.is_continuation) {
                // The right half of a wide character: its glyph was drawn
                // with the left half, so it has no text of its own.
                continue;
            }
            var selected = column >= low && column < high;
            if (current == null) {
                start = column;
                current = cell.style;
                current_selected = selected;
            } else if (selected != current_selected || (cell.style != current && !cell.style.equal (current))) {
                draw_run (context, layout, start, y, text.str, current, current_selected);
                start = column;
                current = cell.style;
                current_selected = selected;
                text.truncate ();
            }
            text.append (cell.text != "" ? cell.text : " ");
        }
        if (current != null && text.len > 0) {
            draw_run (context, layout, start, y, text.str, current, current_selected);
        }
    }

    private void draw_run (Cairo.Context context, Pango.Layout layout, int column, int y, string text,
                           Vt.Style style, bool selected) {
        uint32 foreground, background;
        colours (style, selected, out foreground, out background);
        var x = column * cell_width;
        var width = text.char_count () * cell_width;
        if (background != SerialColours.DEFAULT_BG) {
            SerialColours.source (context, background);
            context.rectangle (x, y, width, cell_height);
            context.fill ();
        }
        if (text.strip () == "") {
            return;
        }
        layout.set_text (text, -1);
        var attrs = new Pango.AttrList ();
        if (style.bold) {
            attrs.insert (Pango.attr_weight_new (Pango.Weight.BOLD));
        }
        if (style.italic) {
            attrs.insert (Pango.attr_style_new (Pango.Style.ITALIC));
        }
        if (style.underline) {
            attrs.insert (Pango.attr_underline_new (Pango.Underline.SINGLE));
        }
        if (style.strike) {
            attrs.insert (Pango.attr_strikethrough_new (true));
        }
        layout.set_attributes (attrs);
        SerialColours.source (context, foreground);
        context.move_to (x, y);
        Pango.cairo_show_layout (context, layout);
    }

    /* Called with the grid locked. */
    private void draw_cursor (Cairo.Context context, Pango.Layout layout) {
        var screen = terminal.screen;
        if (!screen.cursor_visible || scroll_offset != 0 || !is_connected) {
            return;
        }
        var x = screen.cursor_x * cell_width;
        var y = screen.cursor_y * cell_height;
        SerialColours.source (context, SerialColours.CURSOR);
        if (!area.has_focus) {
            // Hollow: the terminal is still there, the keyboard is not.
            context.set_line_width (1);
            context.rectangle (x + 0.5, y + 0.5, cell_width - 1, cell_height - 1);
            context.stroke ();
            return;
        }
        context.rectangle (x, y, cell_width, cell_height);
        context.fill ();
        if (screen.cursor_y < 0 || screen.cursor_y >= screen.lines.length) {
            return;
        }
        var line = screen.lines[screen.cursor_y];
        if (screen.cursor_x < 0 || screen.cursor_x >= line.cells.length) {
            return;
        }
        var text = line.cells[screen.cursor_x].text;
        if (text.strip () != "") {
            layout.set_attributes (new Pango.AttrList ());
            layout.set_text (text, -1);
            SerialColours.source (context, SerialColours.DEFAULT_BG);
            context.move_to (x, y);
            Pango.cairo_show_layout (context, layout);
        }
    }

    // -- selection -----------------------------------------------------------

    private void position (double x, double y, out int row, out int column) {
        grid.lock ();
        var history = terminal.screen.scrollback.length;
        var cols = terminal.screen.cols;
        grid.unlock ();
        row = history - scroll_offset + int.max (0, (int) (y / cell_height));
        column = int.min (int.max (0, (int) (x / cell_width)), cols);
    }

    /* The selection in reading order. */
    private void selection_span (out int start_row, out int start_col, out int end_row, out int end_col) {
        var forward = sel_start_row < sel_end_row || (sel_start_row == sel_end_row && sel_start_col <= sel_end_col);
        start_row = forward ? sel_start_row : sel_end_row;
        start_col = forward ? sel_start_col : sel_end_col;
        end_row = forward ? sel_end_row : sel_start_row;
        end_col = forward ? sel_end_col : sel_start_col;
    }

    private bool on_button_press (Gdk.EventButton event) {
        area.grab_focus ();
        if (event.button == 2) {
            paste (Gdk.SELECTION_PRIMARY);
            return true;
        }
        if (event.button != 1) {
            return false;
        }
        if (event.type != Gdk.EventType.BUTTON_PRESS) {
            // Double click selects a word, triple the line: the first thing
            // anyone tries when copying a path.
            select_word_or_line (event);
            return true;
        }
        int row, column;
        position (event.x, event.y, out row, out column);
        sel_start_row = sel_end_row = row;
        sel_start_col = sel_end_col = column;
        has_selection = true;
        selecting = true;
        invalidate ();
        return true;
    }

    private bool on_motion (Gdk.EventMotion event) {
        if (!selecting) {
            return false;
        }
        position (event.x, event.y, out sel_end_row, out sel_end_col);
        invalidate ();
        return true;
    }

    private bool on_button_release (Gdk.EventButton event) {
        if (event.button != 1 || !selecting) {
            return false;
        }
        selecting = false;
        var text = selected_text ();
        if (text != "") {
            // X11's primary selection, which middle click pastes. Harmless
            // on Windows, where nothing reads it.
            Gtk.Clipboard.get (Gdk.SELECTION_PRIMARY).set_text (text, -1);
        } else {
            has_selection = false;
            invalidate ();
        }
        return true;
    }

    private void select_word_or_line (Gdk.EventButton event) {
        int row, column;
        position (event.x, event.y, out row, out column);
        grid.lock ();
        var lines = terminal.screen.display (scroll_offset);
        var top = terminal.screen.scrollback.length - scroll_offset;
        var index = row - top;
        if (index < 0 || index >= lines.length) {
            grid.unlock ();
            return;
        }
        var cells = lines[index].cells;
        if (event.type == Gdk.EventType.TRIPLE_BUTTON_PRESS) {
            sel_start_col = 0;
            sel_end_col = cells.length;
        } else {
            var separators = " \t\"'`()[]{}<>|;,";
            column = int.min (column, cells.length - 1);
            int start = column, end = column;
            while (start > 0 && !(cells[start - 1].text in separators && cells[start - 1].text != "")) {
                start--;
            }
            while (end < cells.length && !(cells[end].text in separators && cells[end].text != "")) {
                end++;
            }
            sel_start_col = start;
            sel_end_col = end;
        }
        grid.unlock ();
        sel_start_row = sel_end_row = row;
        has_selection = true;
        invalidate ();
        var text = selected_text ();
        if (text != "") {
            Gtk.Clipboard.get (Gdk.SELECTION_PRIMARY).set_text (text, -1);
        }
    }

    /* The selection as text, joining rows that wrapped rather than ended: a
     * command long enough to fold is one command, and pasting it back with
     * a newline in the middle runs half of it. */
    public string selected_text () {
        if (!has_selection) {
            return "";
        }
        int start_row, start_col, end_row, end_col;
        selection_span (out start_row, out start_col, out end_row, out end_col);
        grid.lock ();
        var screen = terminal.screen;
        var history = screen.scrollback.length;
        var total = history + screen.lines.length;
        string[] parts = {};
        var pending_text = new StringBuilder ();
        for (int row = int.max (0, start_row); row <= int.min (end_row, total - 1); row++) {
            var line = row < history ? screen.scrollback[row] : screen.lines[row - history];
            var low = row == start_row ? start_col : 0;
            var high = row == end_row ? end_col : line.cells.length;
            var piece = new StringBuilder ();
            for (int i = int.max (0, low); i < int.min (high, line.cells.length); i++) {
                piece.append (line.cells[i].text);
            }
            if (row != end_row) {
                pending_text.append (line.wrapped ? piece.str : piece.str.chomp ());
                if (!line.wrapped) {
                    parts += pending_text.str;
                    pending_text.truncate ();
                }
            } else {
                pending_text.append (piece.str.chomp ());
                parts += pending_text.str;
                pending_text.truncate ();
            }
        }
        grid.unlock ();
        if (pending_text.len > 0) {
            parts += pending_text.str;
        }
        return string.joinv ("\n", parts);
    }

    public bool copy_selection () {
        var text = selected_text ();
        if (text == "") {
            return false;
        }
        Gtk.Clipboard.get (Gdk.SELECTION_CLIPBOARD).set_text (text, -1);
        report ("copied the selection");
        return true;
    }

    /* The clipboard answers asynchronously: X11 has to ask the owner. */
    public void paste (Gdk.Atom selection = Gdk.SELECTION_CLIPBOARD) {
        Gtk.Clipboard.get (selection).request_text ((clipboard, text) => paste_text (text));
    }

    public bool paste_text (string? text) {
        if (text == null || text == "" || client == null) {
            return false;
        }
        if (view_only) {
            report ("view only: nothing was pasted");
            return false;
        }
        // Newlines become carriage returns: a pasted line is a line the
        // shell should see as Enter.
        var body = text.replace ("\r\n", "\r").replace ("\n", "\r");
        grid.lock ();
        var bracketed = terminal.screen.bracketed_paste;
        grid.unlock ();
        // An editor that asked to be told about pastes does not auto-indent
        // them into a staircase.
        send ((uint8[]) (bracketed ? "\x1b[200~" + body + "\x1b[201~" : body).to_utf8 ());
        scroll_offset = 0;
        return true;
    }

    // -- input ---------------------------------------------------------------

    private bool on_key (Gdk.EventKey event) {
        if (client == null) {
            return false;
        }
        var ctrl = (event.state & Gdk.ModifierType.CONTROL_MASK) != 0;
        var shift = (event.state & Gdk.ModifierType.SHIFT_MASK) != 0;
        var alt = (event.state & Gdk.ModifierType.MOD1_MASK) != 0;
        var keyval = event.keyval;

        if (ctrl && shift) {
            // The terminal's own bindings, on Ctrl+Shift because Ctrl+C has a
            // job here that predates the clipboard.
            var name = Gdk.keyval_name (Gdk.keyval_to_lower (keyval)) ?? "";
            if (name == "c") {
                copy_selection ();
                return true;
            }
            if (name == "v" || name == "Insert") {
                paste ();
                return true;
            }
        }
        if (shift && (keyval == VtKeys.PAGE_UP || keyval == VtKeys.PAGE_DOWN)) {
            grid.lock ();
            var half = terminal.screen.rows / 2;
            grid.unlock ();
            return scroll_by (keyval == VtKeys.PAGE_UP ? half : -half);
        }
        if (ctrl && (keyval == Gdk.Key.plus || keyval == Gdk.Key.equal || keyval == Gdk.Key.KP_Add)) {
            set_font_size (font_size + 1);
            return true;
        }
        if (ctrl && (keyval == Gdk.Key.minus || keyval == Gdk.Key.KP_Subtract)) {
            set_font_size (font_size - 1);
            return true;
        }
        if (ctrl && keyval == Gdk.Key.@0) {
            set_font_size (DEFAULT_FONT_SIZE);
            return true;
        }

        // A modifier on its own types nothing, and NUL is a character: this
        // keeps a stray byte off the wire every time someone reaches for
        // Shift.
        unichar c = keyval != 0 ? Gdk.keyval_to_unicode (keyval) : 0;
        grid.lock ();
        var cursor_app = terminal.screen.cursor_keys_app;
        grid.unlock ();
        var data = VtKeys.key_sequence (keyval, c, ctrl, alt, shift, cursor_app);
        if (data == null) {
            return false;
        }
        if (view_only) {
            // Swallowed: it was meant for the guest, and GTK would move the
            // focus with it instead.
            return true;
        }
        // Typing means the bottom, and the selection is about nothing on
        // screen any more.
        scroll_offset = 0;
        if (has_selection) {
            has_selection = false;
            invalidate ();
        }
        send (data.get_data ());
        return true;
    }

    public override bool send_keys (uint32[] keysyms) {
        if (view_only) {
            report ("view only: keys are not sent");
            return false;
        }
        if (client == null) {
            report ("not connected");
            return false;
        }
        var data = VtKeys.menu_sequence (keysyms);
        if (data == null) {
            report ("that combination has no meaning on a serial console");
            return false;
        }
        send (data.get_data ());
        return true;
    }

    public override bool send_ctrl_alt_del () {
        report ("Ctrl+Alt+Del does not apply to a serial console");
        return false;
    }

    /* Only the sending stops: copying, scrolling and the font bindings stay,
     * since reading a boot log is most of what a read-only console is for. */
    public override bool set_view_only (bool enabled) {
        no_input = enabled;
        return true;
    }

    public override void grab_focus_display () {
        area.grab_focus ();
    }

    // -- the console interface -----------------------------------------------

    /* Throughput and the grid size. No frame rate: there are no frames. */
    public override bool telemetry (out Telemetry sample) {
        sample = { -1, -1, "", "" };
        if (client == null) {
            return false;
        }
        var now = get_monotonic_time ();
        var total = client.bytes_in;
        if (last_sample >= 0 && now > last_sample) {
            sample.rate = (double) (total - last_bytes) / ((now - last_sample) / 1000000.0);
        }
        last_sample = now;
        last_bytes = total;
        grid.lock ();
        sample.size = "%dx%d".printf (terminal.screen.cols, terminal.screen.rows);
        grid.unlock ();
        return true;
    }

    /* The screen as a PNG, through the same draw path so it cannot drift
     * from what is shown. Sized to the grid, not the widget, so the margin
     * left over when the tab is not a multiple of the cell is not in it. */
    public override bool screenshot (string path) {
        if (closed) {
            return false;
        }
        grid.lock ();
        var width = int.max (1, terminal.screen.cols * cell_width);
        var height = int.max (1, terminal.screen.rows * cell_height);
        grid.unlock ();
        var surface = new Cairo.ImageSurface (Cairo.Format.RGB24, width, height);
        var context = new Cairo.Context (surface);
        paint (context, width, height, !is_connected);
        surface.flush ();
        return surface.write_to_png (path) == Cairo.Status.SUCCESS;
    }

    /* Everything the terminal holds, as text. */
    public string text (bool include_scrollback = true) {
        grid.lock ();
        var result = terminal.screen.text (include_scrollback);
        grid.unlock ();
        return result;
    }

    // -- lifecycle -----------------------------------------------------------

    public override void show_pending_state (string heading, string detail = "") {
        if (closed) {
            return;
        }
        pending = true;
        panel.show_message (heading, detail, "network-offline-symbolic", false, null, true);
        invalidate ();
    }

    public override void clear_pending_state () {
        if (!pending) {
            return;
        }
        pending = false;
        if (is_connected) {
            panel.hide_message ();
        }
        invalidate ();
    }

    public override void show_guest_state (string status) {
        if (closed) {
            return;
        }
        is_connected = false;
        var state = GuestState.describe (status, GuestState.CONTAINER);
        panel.show_message (state.title, state.detail, state.icon, false);
        invalidate ();
    }

    private void on_closed (string reason) {
        if (closed) {
            return;
        }
        var was_connected = is_connected;
        is_connected = false;
        panel.show_message ("Connection closed", reason);
        invalidate ();
        report (reason);
        if (was_connected) {
            disconnected (reason);
        }
    }

    public override void shutdown () {
        closed = true;
        if (resize_source != 0) {
            Source.remove (resize_source);
            resize_source = 0;
        }
        if (client != null) {
            client.stop ();
            client = null;
        }
    }
}

}
