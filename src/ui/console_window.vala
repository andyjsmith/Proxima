/* A console in a window of its own.
 *
 * Keeps the power and snapshot controls so the guest is still manageable,
 * but drops the inventory tree: the point of popping out is to give the
 * guest a monitor to itself.
 *
 * Closing the window returns the console to a tab rather than disconnecting
 * it. Tearing a console out and shutting the window should not be a way to
 * lose a session by accident; the tab's own close button ends it. */

namespace Proxima {

public class ConsoleWindow : Gtk.Window {
    public ConsoleView? console;
    public string guest_key;
    public FullscreenController fullscreen_control;

    private unowned MainWindow main;
    private Gtk.Toolbar bar;
    private Gtk.Overlay overlay;
    private Gtk.ToolButton usb_item;
    private Toolbar.Controls action_items = new Toolbar.Controls ();
    private Toolbar.Controls snapshot_items = new Toolbar.Controls ();

    public ConsoleWindow (MainWindow main, ConsoleView console, Guest guest) {
        Object (title: "%s - %s".printf (guest.name, guest.node));
        this.main = main;
        this.console = console;
        this.guest_key = guest.key;
        set_default_size (1100, 760);
        delete_event.connect (() => { return_to_tabs (); return true; });
        key_press_event.connect ((event) => fullscreen_control.handle_key_press (event));
        key_release_event.connect ((event) => fullscreen_control.handle_key_release (event));
        // Alt-tabbing away must not leave the guest holding the keyboard.
        notify["is-active"].connect (() => {
            if (!is_active && this.console != null) {
                this.console.release_input ();
            }
        });

        var root = new Gtk.Box (Gtk.Orientation.VERTICAL, 0);
        add (root);
        bar = build_toolbar ();
        root.pack_start (bar, false, false, 0);
        overlay = new Gtk.Overlay ();
        overlay.add (console);
        root.pack_start (overlay, true, true, 0);

        var key = guest_key;
        fullscreen_control = new FullscreenController (
            this, overlay, () => this.console, () => { return new Gtk.Widget[] { bar }; },
            () => main.all_monitors_enabled (), (keys) => send_key (keys),
            action_items, (name) => main.run_action_for (key, name),
            snapshot_items, (which) => main.snapshot_action_for (key, which));
        fullscreen_control.set_title (guest.name);
        Theme.decorate (this);
        update_sensitivity ();
    }

    private Gtk.Toolbar build_toolbar () {
        var toolbar = new Gtk.Toolbar ();
        toolbar.toolbar_style = Gtk.ToolbarStyle.BOTH_HORIZ;
        toolbar.icon_size = Gtk.IconSize.SMALL_TOOLBAR;
        var key = guest_key;
        Toolbar.add_power_buttons (toolbar, action_items, (name) => main.run_action_for (key, name));
        toolbar.insert (new Gtk.SeparatorToolItem (), -1);
        Toolbar.add_snapshot_buttons (toolbar, snapshot_items, (which) => main.snapshot_action_for (key, which));
        toolbar.insert (new Gtk.SeparatorToolItem (), -1);

        var send = Toolbar.send_key_button ((keys) => send_key (keys));
        send.sensitive = true;
        toolbar.insert (send, -1);

        // The main window offers this on the VM menu, which a pop-out lacks.
        usb_item = Toolbar.tool_button ("USB", "drive-removable-media-symbolic", "Share a USB device with this guest");
        usb_item.clicked.connect (() => {
            if (console != null) {
                main.open_usb_dialog (console);
            }
        });
        toolbar.insert (usb_item, -1);

        var full = Toolbar.tool_button ("Full Screen", "view-fullscreen-symbolic", "Full screen (Ctrl+Alt+Enter)");
        full.sensitive = true;
        full.clicked.connect (() => fullscreen_control.toggle ());
        toolbar.insert (full, -1);

        var spacer = new Gtk.SeparatorToolItem ();
        spacer.draw = false;
        spacer.set_expand (true);
        toolbar.insert (spacer, -1);

        var back = Toolbar.tool_button ("Return to Tabs", "view-restore-symbolic",
                                        "Put this console back in the main window");
        back.sensitive = true;
        back.clicked.connect (return_to_tabs);
        toolbar.insert (back, -1);
        return toolbar;
    }

    public void update_sensitivity () {
        var guest = main.sidebar.guests.lookup (guest_key);
        Toolbar.apply_power_state (action_items, guest);
        Toolbar.apply_snapshot_state (snapshot_items, guest);
        usb_item.sensitive = console != null && console.usb_host () != null;
    }

    /* Swap in a rebuilt console without disturbing the window. */
    public void replace_console (ConsoleView next) {
        if (console != null && console.get_parent () == overlay) {
            overlay.remove (console);
        }
        console = next;
        overlay.add (next);
        next.show_all ();
        update_sensitivity ();
    }

    /* One combination to this window's own console, not the tab in front. */
    private void send_key (uint32[] keys) {
        if (console == null) {
            return;
        }
        console.send_keys (keys);
        console.grab_focus_display ();
    }

    public void return_to_tabs () {
        if (console == null) {
            return;
        }
        var held = console;
        console = null;
        fullscreen_control.leave ();
        overlay.remove (held);
        main.reclaim_console (guest_key, held);
        destroy ();
    }

    /* The application is closing down. */
    public void shutdown () {
        fullscreen_control.stop ();
        console = null;
    }
}

}
