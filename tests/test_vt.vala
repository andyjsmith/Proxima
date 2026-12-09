/* The terminal emulator and its key map -- every case 1.x was tested against.
 * Bytes in, grid out; no GTK. */

using Proxima;
using Proxima.Vt;

Terminal screen_of (string text, int cols = 20, int rows = 5) {
    var terminal = new Terminal (cols, rows);
    terminal.feed (text.data);
    return terminal;
}

string row (Terminal terminal, int y) {
    return terminal.screen.lines[y].text ();
}

class Replies : Object {
    public string[] items = {};

    public Replies (Terminal terminal) {
        terminal.response.connect ((data) => { items += data; });
    }
}

// -- the basics ------------------------------------------------------------

void test_plain_text_lands_where_it_was_written () {
    var terminal = screen_of ("hello\r\nworld");
    assert (row (terminal, 0) == "hello");
    assert (row (terminal, 1) == "world");
    assert (terminal.screen.cursor_x == 5 && terminal.screen.cursor_y == 1);
}

void test_a_sequence_split_across_reads_is_still_one_sequence () {
    var terminal = new Terminal (20, 5);
    terminal.feed ("a\x1b[".data);
    terminal.feed ("31mb\x1b".data);
    terminal.feed ("[0mc".data);
    assert (row (terminal, 0) == "abc");
    assert (terminal.screen.lines[0].cells[1].style.fg == 1);
}

void test_utf8_split_across_reads_is_reassembled () {
    var terminal = new Terminal (20, 5);
    terminal.feed ({ 'c', 'a', 'f', 0xc3 });
    terminal.feed ({ 0xa9 });
    assert (row (terminal, 0) == "café");
}

void test_a_combining_mark_joins_the_cell_before_it () {
    var terminal = screen_of ("e\xcc\x81");
    assert (terminal.screen.lines[0].cells[0].text == "e\xcc\x81");
    assert (terminal.screen.cursor_x == 1);
}

void test_a_wide_character_takes_two_cells () {
    var terminal = screen_of ("世x");
    assert (terminal.screen.cursor_x == 3);
    assert (terminal.screen.lines[0].cells[2].text == "x");
}

void test_invalid_utf8_becomes_a_replacement_character () {
    var terminal = new Terminal (20, 5);
    terminal.feed ({ 'a', 0xff, 'b' });
    assert (row (terminal, 0) == "a\xef\xbf\xbd" + "b");
}

// -- wrapping --------------------------------------------------------------

void test_a_full_row_does_not_wrap_until_the_next_character () {
    var terminal = screen_of (string.nfill (20, 'x'), 20);
    assert (terminal.screen.cursor_y == 0);
    terminal.feed ("y".data);
    assert (terminal.screen.cursor_y == 1);
    assert (row (terminal, 1) == "y");
}

void test_wrapping_marks_the_line_so_a_selection_can_rejoin_it () {
    var terminal = screen_of (string.nfill (25, 'x'), 20);
    assert (terminal.screen.lines[0].wrapped);
    assert (!terminal.screen.lines[1].wrapped);
}

void test_backspace_after_a_full_row_stays_on_that_row () {
    var terminal = screen_of (string.nfill (20, 'x') + "\by", 20);
    assert (terminal.screen.cursor_y == 0);
    assert (row (terminal, 0) == string.nfill (19, 'x') + "y");
}

void test_autowrap_off_overwrites_the_last_column () {
    var terminal = screen_of ("\x1b[?7labcdef", 4);
    assert (terminal.screen.cursor_y == 0);
    assert (row (terminal, 0) == "abcf");
}

// -- scrolling and history -------------------------------------------------

void test_output_past_the_bottom_scrolls_into_the_scrollback () {
    string[] lines = {};
    for (int n = 0; n < 8; n++) {
        lines += "line%d".printf (n);
    }
    var terminal = screen_of (string.joinv ("\r\n", lines));
    assert (row (terminal, 4) == "line7");
    var scrollback = terminal.screen.scrollback;
    assert (scrollback.length == 3);
    assert (scrollback[0].text () == "line0");
    assert (scrollback[1].text () == "line1");
    assert (scrollback[2].text () == "line2");
}

void test_a_scroll_region_keeps_the_rows_outside_it_still () {
    var terminal = screen_of ("\x1b[2;4r" + "\x1b[1;1Htop" + "\x1b[5;1Hbottom" + "\x1b[2;1Ha\r\nb\r\nc\r\nd");
    assert (row (terminal, 0) == "top");
    assert (row (terminal, 4) == "bottom");
    assert (row (terminal, 1) == "b");
    assert (row (terminal, 2) == "c");
    assert (row (terminal, 3) == "d");
}

bool scrollback_mentions (Terminal terminal, string needle) {
    foreach (var line in terminal.screen.scrollback.data) {
        if (needle in line.text ()) {
            return true;
        }
    }
    return false;
}

void test_the_alternate_screen_is_not_recorded_and_is_given_back () {
    var terminal = screen_of ("keep me\r\n");
    terminal.feed ("\x1b[?1049h".data);
    var filler = new StringBuilder ("\x1b[2J\x1b[HI am vim\r\n");
    for (int i = 0; i < 10; i++) {
        filler.append ("filler\r\n");
    }
    terminal.feed (filler.str.data);
    assert (!scrollback_mentions (terminal, "filler"));
    terminal.feed ("\x1b[?1049l".data);
    assert (row (terminal, 0) == "keep me");
}

void test_clear_pushes_the_screen_into_the_history_rather_than_destroying_it () {
    var terminal = screen_of ("something worth keeping\r\n", 40);
    terminal.feed ("\x1b[2J\x1b[H".data);
    assert (scrollback_mentions (terminal, "worth keeping"));
}

// -- editing ---------------------------------------------------------------

void test_line_editing_sequences () {
    assert (row (screen_of ("abcdef\x1b[1;3H\x1b[P"), 0) == "abdef");
    assert (row (screen_of ("abcdef\x1b[1;3H\x1b[2P"), 0) == "abef");
    assert (row (screen_of ("abcdef\x1b[1;3H\x1b[@"), 0) == "ab cdef");
    assert (row (screen_of ("abcdef\x1b[1;3H\x1b[K"), 0) == "ab");
    // Erase-to-start includes the cursor's own cell.
    assert (row (screen_of ("abcdef\x1b[1;3H\x1b[1K"), 0) == "   def");
    assert (row (screen_of ("abcdef\x1b[1;3H\x1b[X"), 0) == "ab def");
}

void test_insert_and_delete_lines_move_the_rows_below () {
    var terminal = screen_of ("a\r\nb\r\nc\x1b[2;1H\x1b[L");
    assert (row (terminal, 0) == "a");
    assert (row (terminal, 1) == "");
    assert (row (terminal, 2) == "b");
    assert (row (terminal, 3) == "c");
    terminal.feed ("\x1b[2;1H\x1b[M".data);
    assert (row (terminal, 0) == "a");
    assert (row (terminal, 1) == "b");
    assert (row (terminal, 2) == "c");
}

void test_repeat_writes_the_last_character_again () {
    assert (row (screen_of ("ab\x1b[3b"), 0) == "abbbb");
}

// -- styling ---------------------------------------------------------------

void test_sgr_colours_including_256_and_truecolor () {
    var style = apply_sgr (Style.plain (), { 1, 31, 44 });
    assert (style.bold && style.fg == 1 && style.bg == 4);

    style = apply_sgr (Style.plain (), { 38, 5, 208 });
    assert (style.fg == 208);

    style = apply_sgr (Style.plain (), { 38, 2, 10, 20, 30, 48, 5, 7 });
    assert (style.fg == rgb (10, 20, 30));
    assert (style.bg == 7);
}

void test_sgr_zero_resets_everything () {
    var styled = apply_sgr (Style.plain (), { 1, 4, 31 });
    assert (apply_sgr (styled, { 0 }).equal (Style.plain ()));
    // And the style it started from is untouched.
    assert (styled.bold && styled.underline && styled.fg == 1);
}

void test_the_line_drawing_charset_is_translated () {
    assert (row (screen_of ("\x1b(0lqk\x1b(B"), 0) == "┌─┐");
}

void test_erasing_carries_the_background_but_not_the_underline () {
    var terminal = screen_of ("\x1b[44;4mx\x1b[K");
    var style = terminal.screen.lines[0].cells[5].style;
    assert (style.bg == 4);
    assert (!style.underline);
}

// -- replies ---------------------------------------------------------------

void test_parameters_with_leading_zeros_are_decimal () {
    // Read as octal, 09 would be invalid and the move dropped.
    var terminal = screen_of ("\x1b[04;09H", 20, 10);
    assert (terminal.screen.cursor_y == 3 && terminal.screen.cursor_x == 8);
}

void test_a_cursor_position_report_is_answered () {
    var terminal = new Terminal (20, 5);
    var replies = new Replies (terminal);
    terminal.feed ("\x1b[3;7H\x1b[6n".data);
    assert (replies.items.length == 1 && replies.items[0] == "\x1b[3;7R");
}

void test_a_device_attributes_request_is_answered () {
    var terminal = new Terminal ();
    var replies = new Replies (terminal);
    terminal.feed ("\x1b[c".data);
    assert (replies.items.length == 1 && replies.items[0] == "\x1b[?6c");
}

void test_a_secondary_device_attributes_request_is_answered_in_kind () {
    // vim's t_RV: answering with the primary form is what broke insert mode.
    var terminal = new Terminal ();
    var replies = new Replies (terminal);
    terminal.feed ("\x1b[>c".data);
    assert (replies.items.length >= 1);
    assert (replies.items[0].has_prefix ("\x1b[>"));
    assert (replies.items[0].has_suffix ("c"));
}

void test_a_private_sequence_never_runs_the_command_of_the_same_name () {
    string[] sequences = {
        "\x1b[?u",  // the kitty keyboard protocol asking to be enabled
        "\x1b[>4;2m",  // modifyOtherKeys
        "\x1b[>1u",  // kitty keyboard, the other spelling
        "\x1b[?1004h\x1b[?1004l",  // focus reporting
    };
    foreach (var sequence in sequences) {
        var terminal = screen_of ("abcdef\x1b[1;4H");
        terminal.screen.save_cursor ();
        terminal.feed ("\x1b[1;1H".data);
        var before = terminal.screen.style.copy ();
        terminal.feed (sequence.data);
        if (terminal.screen.cursor_x != 0 || terminal.screen.cursor_y != 0) {
            error ("%s moved the cursor", sequence.escape ());
        }
        if (!terminal.screen.style.equal (before)) {
            error ("%s changed the styling", sequence.escape ());
        }
        if (row (terminal, 0) != "abcdef") {
            error ("%s altered the screen", sequence.escape ());
        }
    }
}

void test_a_private_query_is_not_answered_with_the_public_reply () {
    var terminal = new Terminal ();
    var replies = new Replies (terminal);
    terminal.feed ("\x1b[?6n".data);
    assert (replies.items.length == 1 && replies.items[0] == "\x1b[?1;1R");
}

void test_the_terminal_reports_its_size_when_asked () {
    var terminal = new Terminal (132, 43);
    var replies = new Replies (terminal);
    terminal.feed ("\x1b[18t".data);
    assert (replies.items.length == 1 && replies.items[0] == "\x1b[8;43;132t");
}

void test_an_unterminated_osc_does_not_swallow_the_rest_of_the_session () {
    var terminal = screen_of ("\x1b]0;a title\x07" + "after");
    assert (terminal.screen.title == "a title");
    assert (row (terminal, 0) == "after");
}

// -- resizing --------------------------------------------------------------

void test_resizing_keeps_the_cursor_on_the_grid () {
    var terminal = screen_of ("a\r\nb\r\nc\r\nd\r\ne\r\nf\r\ng\r\nh", 20, 10);
    terminal.resize (10, 4);
    var screen = terminal.screen;
    assert (screen.cols == 10 && screen.rows == 4);
    assert (0 <= screen.cursor_x < screen.cols);
    assert (0 <= screen.cursor_y < screen.rows);
}

void test_a_narrower_screen_does_not_leave_over_long_rows () {
    var terminal = screen_of (string.nfill (18, 'x'), 20, 5);
    terminal.resize (8, 5);
    foreach (var line in terminal.screen.lines.data) {
        assert (line.cells.length == 8);
    }
}

void test_touch_moves_the_revision () {
    var screen = new Screen (10, 3);
    var before = screen.revision;
    screen.touch ();
    assert (screen.revision > before);
}

// -- keys ------------------------------------------------------------------

void expect_key (uint keyval, string expected, bool ctrl = false, bool cursor_app = false) {
    var sequence = VtKeys.key_sequence (keyval, 0, ctrl, false, false, cursor_app);
    if (sequence == null || Wire.text (sequence.get_data ()) != expected) {
        error ("key 0x%x gave %s, expected %s", keyval,
               sequence == null ? "nothing" : Wire.text (sequence.get_data ()).escape (), expected.escape ());
    }
}

void test_special_keys_produce_the_sequence_the_far_side_expects () {
    expect_key (VtKeys.UP, "\x1b[A");
    expect_key (VtKeys.UP, "\x1bOA", false, true);
    expect_key (VtKeys.UP, "\x1b[1;5A", true);
    expect_key (VtKeys.HOME, "\x1b[H");
    expect_key (VtKeys.HOME, "\x1b[H", false, true);
    expect_key (VtKeys.PAGE_UP, "\x1b[5~");
    expect_key (VtKeys.DELETE, "\x1b[3~");
    expect_key (VtKeys.F1, "\x1bOP");
    expect_key (VtKeys.F1 + 4, "\x1b[15~");
    expect_key (VtKeys.F1 + 11, "\x1b[24~");
    expect_key (VtKeys.RETURN, "\r");
    expect_key (VtKeys.BACKSPACE, "\x7f");
    expect_key (VtKeys.BACKSPACE, "\b", true);
    expect_key (VtKeys.KP_LEFT, "\x1b[D");
}

void expect_control (unichar c, uint8 expected) {
    var sequence = VtKeys.key_sequence (c, c, true);
    assert (sequence != null && sequence.get_size () == 1 && sequence.get_data ()[0] == expected);
}

void test_control_combinations () {
    expect_control ('c', 0x03);
    expect_control ('C', 0x03);
    expect_control ('d', 0x04);
    expect_control ('[', 0x1b);
    expect_control (' ', 0x00);
}

void test_alt_prefixes_with_escape () {
    var sequence = VtKeys.key_sequence ('b', 'b', false, true);
    assert (sequence != null && Wire.text (sequence.get_data ()) == "\x1b" + "b");
}

void test_an_ordinary_key_is_sent_as_utf8 () {
    var sequence = VtKeys.key_sequence (0xe9, 0xe9);
    assert (sequence != null && Wire.text (sequence.get_data ()) == "é");
}

void test_a_modifier_pressed_alone_sends_nothing () {
    uint[] modifiers = { 0xFFE1, 0xFFE3, 0xFFE9, 0xFFE5 };
    foreach (var keyval in modifiers) {
        assert (VtKeys.key_sequence (keyval, 0) == null);
        assert (VtKeys.key_sequence (keyval, 0, true) == null);
    }
}

void test_a_send_key_combination_with_no_terminal_meaning_is_refused () {
    assert (VtKeys.menu_sequence ({ 0xFFE3, 0xFFE9, 0xFFBF }) == null);
}

int main (string[] args) {
    Test.init (ref args);
    Test.add_func ("/vt/plain-text", test_plain_text_lands_where_it_was_written);
    Test.add_func ("/vt/split-sequence", test_a_sequence_split_across_reads_is_still_one_sequence);
    Test.add_func ("/vt/split-utf8", test_utf8_split_across_reads_is_reassembled);
    Test.add_func ("/vt/combining-mark", test_a_combining_mark_joins_the_cell_before_it);
    Test.add_func ("/vt/wide-character", test_a_wide_character_takes_two_cells);
    Test.add_func ("/vt/invalid-utf8", test_invalid_utf8_becomes_a_replacement_character);
    Test.add_func ("/vt/deferred-wrap", test_a_full_row_does_not_wrap_until_the_next_character);
    Test.add_func ("/vt/wrapped-flag", test_wrapping_marks_the_line_so_a_selection_can_rejoin_it);
    Test.add_func ("/vt/backspace-at-wrap", test_backspace_after_a_full_row_stays_on_that_row);
    Test.add_func ("/vt/autowrap-off", test_autowrap_off_overwrites_the_last_column);
    Test.add_func ("/vt/scrollback", test_output_past_the_bottom_scrolls_into_the_scrollback);
    Test.add_func ("/vt/scroll-region", test_a_scroll_region_keeps_the_rows_outside_it_still);
    Test.add_func ("/vt/alternate-screen", test_the_alternate_screen_is_not_recorded_and_is_given_back);
    Test.add_func ("/vt/clear-keeps-history", test_clear_pushes_the_screen_into_the_history_rather_than_destroying_it);
    Test.add_func ("/vt/line-editing", test_line_editing_sequences);
    Test.add_func ("/vt/insert-delete-lines", test_insert_and_delete_lines_move_the_rows_below);
    Test.add_func ("/vt/repeat", test_repeat_writes_the_last_character_again);
    Test.add_func ("/vt/sgr-colours", test_sgr_colours_including_256_and_truecolor);
    Test.add_func ("/vt/sgr-reset", test_sgr_zero_resets_everything);
    Test.add_func ("/vt/line-drawing", test_the_line_drawing_charset_is_translated);
    Test.add_func ("/vt/erase-background", test_erasing_carries_the_background_but_not_the_underline);
    Test.add_func ("/vt/leading-zeros", test_parameters_with_leading_zeros_are_decimal);
    Test.add_func ("/vt/cursor-report",test_a_cursor_position_report_is_answered);
    Test.add_func ("/vt/device-attributes", test_a_device_attributes_request_is_answered);
    Test.add_func ("/vt/secondary-device-attributes", test_a_secondary_device_attributes_request_is_answered_in_kind);
    Test.add_func ("/vt/private-sequences", test_a_private_sequence_never_runs_the_command_of_the_same_name);
    Test.add_func ("/vt/private-cursor-report", test_a_private_query_is_not_answered_with_the_public_reply);
    Test.add_func ("/vt/size-report", test_the_terminal_reports_its_size_when_asked);
    Test.add_func ("/vt/osc", test_an_unterminated_osc_does_not_swallow_the_rest_of_the_session);
    Test.add_func ("/vt/resize-cursor", test_resizing_keeps_the_cursor_on_the_grid);
    Test.add_func ("/vt/resize-narrower", test_a_narrower_screen_does_not_leave_over_long_rows);
    Test.add_func ("/vt/touch", test_touch_moves_the_revision);
    Test.add_func ("/vt/keys/special", test_special_keys_produce_the_sequence_the_far_side_expects);
    Test.add_func ("/vt/keys/control", test_control_combinations);
    Test.add_func ("/vt/keys/alt", test_alt_prefixes_with_escape);
    Test.add_func ("/vt/keys/utf8", test_an_ordinary_key_is_sent_as_utf8);
    Test.add_func ("/vt/keys/modifier-alone", test_a_modifier_pressed_alone_sends_nothing);
    Test.add_func ("/vt/keys/menu-refused", test_a_send_key_combination_with_no_terminal_meaning_is_refused);
    return Test.run ();
}
