/* Where a guest's screen is drawn, and which key is which. */

using Proxima;

bool near (double a, double b) {
    return Math.fabs (a - b) < 0.001;
}

void test_fit_keeps_the_shape_and_centres () {
    var view = new Viewport ();
    view.update (800, 600, 1600, 600, 1, true, 100);
    assert (near (view.width, 800) && near (view.height, 600));
    assert (near (view.x, 400) && near (view.y, 0));
    assert (view.exact);
    view.update (1600, 1200, 800, 800, 1, true, 100);
    assert (near (view.width, 800) && near (view.height, 600) && near (view.y, 100));
    assert (!view.exact);
}

void test_fractional_scaling_stays_one_to_one () {
    var view = new Viewport ();
    int w, h;
    Viewport.wanted_size (801, 601, 1.25, 100, out w, out h);
    assert (w == 1001 && h == 751);
    view.update (w, h, 801, 601, 1.25, true, 100);
    assert (view.exact);
    assert (near (view.width * 1.25, 1001));
    // 200% asks the guest for a quarter of the pixels.
    Viewport.wanted_size (800, 600, 1, 200, out w, out h);
    assert (w == 400 && h == 300);
}

void test_pointer_maps_back () {
    var view = new Viewport ();
    int x, y;
    assert (!view.to_guest (5, 5, out x, out y));
    view.update (1600, 1200, 800, 800, 1, true, 100);
    assert (view.to_guest (0, 100, out x, out y) && x == 0 && y == 0);
    assert (view.to_guest (799.9, 699.9, out x, out y) && x == 1599 && y == 1199);
    assert (!view.to_guest (400, 50, out x, out y) && x == 800 && y == 0);
    // Without fitting, a larger guest starts at its corner.
    view.update (1600, 1200, 800, 800, 1, false, 100);
    assert (near (view.x, 0) && near (view.y, 0) && view.exact);
    assert (view.to_guest (10, 20, out x, out y) && x == 10 && y == 20);
}

void test_scancodes () {
    assert (Scancodes.from_x11 (38) == 0x1E);    // A
    assert (Scancodes.from_x11 (113) == 0x14B);  // Left
    assert (Scancodes.from_x11 (133) == 0x15B);  // Super
    assert (Scancodes.from_x11 (3) == 0);
    assert (Scancodes.from_macos (0x00) == 0x1E);
    assert (Scancodes.from_macos (0x35) == 0x01);
    assert (Scancodes.from_macos (0x7A) == 0x3B);  // F1
    assert (Scancodes.from_macos (0x7E) == 0x148); // Up
    assert (Scancodes.from_macos (0x7F) == 0);
    // Everything the Send Key menu offers can be sent.
    foreach (unowned Keys.Combination entry in Keys.send_keys ()) {
        foreach (var keysym in entry.keysyms) {
            assert (Scancodes.from_keysym (keysym) != 0);
        }
    }
    assert (Scancodes.from_keysym (Keys.function_key (12)) == 0x58);
}

void test_release_chord () {
    var chord = new Scancodes.ReleaseChord ();
    assert (!chord.feed (Scancodes.CONTROL_L, true));
    assert (!chord.feed (Scancodes.ALT_L, true));
    assert (!chord.feed (Scancodes.ALT_L, true));  // auto-repeat
    assert (chord.feed (Scancodes.ALT_L, false));
    assert (!chord.feed (Scancodes.CONTROL_L, false));
    // Ctrl+Alt+F2 is for the guest.
    chord.feed (Scancodes.CONTROL_L, true);
    chord.feed (Scancodes.ALT_L, true);
    chord.feed (0x3C, true);
    assert (!chord.feed (0x3C, false));
    assert (!chord.feed (Scancodes.ALT_L, false));
}

int main (string[] args) {
    Test.init (ref args);
    Test.add_func ("/display/fit", test_fit_keeps_the_shape_and_centres);
    Test.add_func ("/display/fractional", test_fractional_scaling_stays_one_to_one);
    Test.add_func ("/display/pointer", test_pointer_maps_back);
    Test.add_func ("/display/scancodes", test_scancodes);
    Test.add_func ("/display/release-chord", test_release_chord);
    return Test.run ();
}
