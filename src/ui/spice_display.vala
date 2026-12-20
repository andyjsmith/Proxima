/* One monitor of a SPICE session, on spice-client-glib alone. This is what
 * spice-gtk's SpiceDisplay is for; that widget exists only for GTK 3.
 *
 * The session makes channels as the server offers them and leaves it to
 * the client to connect the ones it wants. A monitor wants four: its
 * display channel, the cursor channel with the same number, and the
 * session's inputs and main channels. */

namespace Proxima {

public class SpiceDisplay : GuestView {
    private const int MOUSE_MODE_SERVER = 1;
    private const int WHEEL_UP = 4;
    private const int WHEEL_DOWN = 5;

    public Spice.Session session { get; construct; }
    public int channel_id { get; construct; }
    public int monitor_id { get; construct; }
    /* The guest is told to match the widget's size. */
    private bool _resize_guest = true;
    public bool resize_guest {
        get { return _resize_guest; }
        set {
            _resize_guest = value;
            if (value) {
                announce_size ();
            }
        }
    }
    /* There is a picture: the guest has made this monitor. */
    public bool ready { get; private set; }

    private Spice.DisplayChannel? display;
    private Spice.CursorChannel? cursor_channel;
    private Spice.InputsChannel? inputs;
    private Spice.MainChannel? main;
    private int buttons;

    private class Link {
        public Object on;
        public ulong id;
        public Link (Object on, ulong id) {
            this.on = on;
            this.id = id;
        }
    }
    private GenericArray<Link> links = new GenericArray<Link> ();

    public SpiceDisplay (Spice.Session session, int channel_id = 0, int monitor_id = 0) {
        Object (session: session, channel_id: channel_id, monitor_id: monitor_id);
    }

    construct {
        link (session, session.channel_new.connect (add_channel));
        link (session, session.channel_destroy.connect (drop_channel));
        foreach (var channel in session.get_channels ()) {
            add_channel (channel);
        }
        pointer_moved.connect ((x, y) => {
            if (inputs != null) {
                inputs.position (x, y, display_number (), buttons);
            }
        });
        pointer_pushed.connect ((dx, dy) => {
            if (inputs != null) {
                inputs.motion (dx, dy, buttons);
            }
        });
        button.connect (on_button);
        wheel.connect ((down) => {
            if (inputs != null) {
                inputs.button_press (down ? WHEEL_DOWN : WHEEL_UP, buttons);
                inputs.button_release (down ? WHEEL_DOWN : WHEEL_UP, buttons);
            }
        });
        key.connect ((scancode, pressed) => {
            if (inputs == null) {
                return;
            }
            if (pressed) {
                inputs.key_press (scancode);
            } else {
                inputs.key_release (scancode);
            }
        });
        locks_wanted.connect ((locks) => {
            if (inputs != null) {
                inputs.set_key_locks (locks);
            }
        });
        size_wanted.connect (on_size_wanted);
    }

    /* The session outlives its displays, so nothing of ours may stay
     * connected to it. */
    public void detach () {
        release_input ();
        forget_source ();
        foreach (var each in links) {
            if (SignalHandler.is_connected (each.on, each.id)) {
                SignalHandler.disconnect (each.on, each.id);
            }
        }
        links.length = 0;
        display = null;
        cursor_channel = null;
        inputs = null;
        main = null;
    }

    private void link (Object on, ulong id) {
        links.add (new Link (on, id));
    }

    /* How the agent counts monitors: those of the first channel, or one to
     * a channel when there are several. */
    private int display_number () {
        return channel_id == 0 ? monitor_id : channel_id;
    }

    // -- channels ----------------------------------------------------------------

    private void add_channel (Spice.Channel channel) {
        if (channel is Spice.MainChannel) {
            main = (Spice.MainChannel) channel;
            link (main, main.main_mouse_update.connect (update_mouse_mode));
            link (main, main.main_agent_update.connect (() => {
                if (resize_guest) {
                    announce_size ();
                }
            }));
            update_mouse_mode ();
        } else if (channel is Spice.InputsChannel) {
            inputs = (Spice.InputsChannel) channel;
            channel.connect ();
        } else if (channel is Spice.CursorChannel && channel.channel_id == channel_id) {
            cursor_channel = (Spice.CursorChannel) channel;
            link (cursor_channel, cursor_channel.notify["cursor"].connect (update_guest_cursor));
            link (cursor_channel, cursor_channel.cursor_hide.connect (() => hide_guest_cursor ()));
            link (cursor_channel, cursor_channel.cursor_move.connect ((x, y) => move_guest_cursor (x, y)));
            link (cursor_channel, cursor_channel.cursor_reset.connect (() => set_guest_cursor (null, 0, 0, 0, 0)));
            update_guest_cursor ();
            channel.connect ();
        } else if (channel is Spice.DisplayChannel && channel.channel_id == channel_id) {
            display = (Spice.DisplayChannel) channel;
            link (display, display.display_primary_create.connect (() => update_source ()));
            link (display, display.display_primary_destroy.connect (() => forget_source ()));
            link (display, display.display_mark.connect (() => update_source ()));
            link (display, display.notify["monitors"].connect (() => update_source ()));
            link (display, display.display_invalidate.connect ((x, y, w, h) => damaged (x, y, w, h)));
            update_source ();
            channel.connect ();
        }
    }

    private void drop_channel (Spice.Channel channel) {
        if (channel == display) {
            forget_source ();
            display = null;
        } else if (channel == cursor_channel) {
            cursor_channel = null;
        } else if (channel == inputs) {
            inputs = null;
        } else if (channel == main) {
            main = null;
        }
    }

    // -- the picture ---------------------------------------------------------------

    /* The guest's layout. The array holds the structs themselves, while
     * Vala's own index() would read it as an array of pointers. */
    public static Spice.DisplayMonitorConfig[] monitors_of (Spice.DisplayChannel channel) {
        Spice.DisplayMonitorConfig[] found = {};
        var monitors = channel.monitors;
        if (monitors != null) {
            var first = (Spice.DisplayMonitorConfig*) ((Array<uint8>) monitors).data;
            for (uint i = 0; i < monitors.length; i++) {
                found += first[i];
            }
        }
        return found;
    }

    private void forget_source () {
        clear_source ();
        ready = false;
    }

    private void update_source () {
        SpiceFrames.Primary primary;
        if (display == null) {
            forget_source ();
            return;
        }
        if (!SpiceFrames.get_primary (display, 0, out primary)) {
            forget_source ();
            return;
        }
        int x = 0, y = 0;
        int width = primary.width, height = primary.height;
        var found = monitor_id <= 0;
        var monitors = monitors_of (display);
        if (monitors.length > 0) {
            found = false;
            foreach (var monitor in monitors) {
                if (monitor.id == monitor_id && monitor.width > 0 && monitor.height > 0) {
                    x = (int) monitor.x;
                    y = (int) monitor.y;
                    width = (int) monitor.width;
                    height = (int) monitor.height;
                    found = true;
                }
            }
        }
        // The layout and the framebuffer change in separate messages. Only
        // what is inside both can be read.
        if (!found || primary.data == null || x >= primary.width || y >= primary.height) {
            forget_source ();
            return;
        }
        set_source (primary.data, primary.format, primary.stride, x, y, int.min (width, primary.width - x),
                    int.min (height, primary.height - y));
        ready = primary.marked;
    }

    private void on_size_wanted (int width, int height) {
        if (!resize_guest || main == null) {
            return;
        }
        main.update_display_enabled (display_number (), true, false);
        main.update_display (display_number (), 0, 0, width, height, true);
    }

    // -- the pointer -----------------------------------------------------------------

    private void update_mouse_mode () {
        relative = main != null && main.mouse_mode == MOUSE_MODE_SERVER;
    }

    private void update_guest_cursor () {
        var shape = cursor_channel != null ? cursor_channel.cursor : null;
        if (shape == null || shape.data == null || shape.width == 0 || shape.height == 0) {
            set_guest_cursor (null, 0, 0, 0, 0);
            return;
        }
        var pixels = new uint8[(int) shape.width * shape.height * 4];
        Memory.copy (pixels, shape.data, pixels.length);
        set_guest_cursor (new Bytes.take ((owned) pixels), shape.width, shape.height, shape.hot_spot_x,
                          shape.hot_spot_y);
    }

    /* SPICE's button mask has bit n - 1 for button n. */
    private void on_button (GuestView.Button which, bool pressed) {
        var bit = 1 << ((int) which - 1);
        if (pressed) {
            buttons |= bit;
        } else {
            buttons &= ~bit;
        }
        if (inputs == null) {
            return;
        }
        if (pressed) {
            inputs.button_press (which, buttons);
        } else {
            inputs.button_release (which, buttons);
        }
    }
}

}
