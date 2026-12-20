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

public class ConsoleWindow : Gtk.Window, ShortcutHost {
    public ConsoleView? console;
    public string guest_key;
    public FullscreenController fullscreen_control;

    private unowned MainWindow main;
    private Ui.ToolBar bar;
    private Gtk.Overlay overlay;
    private Ui.ToolButton usb_item;
    private Toolbar.Controls action_items = new Toolbar.Controls ();
    private Toolbar.Controls snapshot_items = new Toolbar.Controls ();

    public ConsoleWindow (MainWindow main, ConsoleView console, Guest guest) {
        Object (title: "%s - %s".printf (guest.name, guest.node));
        this.main = main;
        this.console = console;
        this.guest_key = guest.key;
        set_default_size (1100, 760);
        close_request.connect (() => { return_to_tabs (); return true; });
        // Alt-tabbing away must not leave the guest holding the keyboard.
        notify["is-active"].connect (() => {
            if (!is_active && this.console != null) {
                this.console.release_input ();
            }
        });

        var root = new Gtk.Box (Gtk.Orientation.VERTICAL, 0);
        child = root;
        bar = build_toolbar ();
        Ui.pack (root, bar);
        overlay = new Gtk.Overlay ();
        overlay.child = console;
        Ui.pack (root, overlay, true);

        var key = guest_key;
        fullscreen_control = new FullscreenController (
            this, overlay, () => this.console, () => { return new Gtk.Widget[] { bar }; },
            () => main.all_monitors_enabled (), (keys) => send_key (keys),
            action_items, (name) => main.run_action_for (key, name),
            snapshot_items, (which) => main.snapshot_action_for (key, which));
        fullscreen_control.set_title (guest.name);
        fullscreen_control.watch_keys (this);
        Theme.decorate (this);
        update_sensitivity ();
    }

    private Ui.ToolBar build_toolbar () {
        var toolbar = new Ui.ToolBar ();
        var key = guest_key;
        Toolbar.add_power_buttons (toolbar, action_items, (name) => main.run_action_for (key, name));
        toolbar.separate ();
        Toolbar.add_snapshot_buttons (toolbar, snapshot_items, (which) => main.snapshot_action_for (key, which));
        toolbar.separate ();

        var send = Toolbar.send_key_button ((keys) => send_key (keys));
        send.sensitive = true;
        toolbar.append (send);

        // The main window offers this on the VM menu, which a pop-out lacks.
        usb_item = Toolbar.tool_button ("USB", "drive-removable-media-symbolic", "Share a USB device with this guest");
        usb_item.clicked.connect (() => {
            if (console != null) {
                main.open_usb_dialog (console);
            }
        });
        toolbar.append (usb_item);

        var full = Toolbar.tool_button ("Full Screen", "view-fullscreen-symbolic", "Full screen (Ctrl+Alt+Enter)");
        full.sensitive = true;
        full.clicked.connect (() => fullscreen_control.toggle ());
        toolbar.append (full);

        toolbar.spring ();

        var back = Toolbar.tool_button ("Return to Tabs", "view-restore-symbolic",
                                        "Put this console back in the main window");
        back.sensitive = true;
        back.clicked.connect (return_to_tabs);
        toolbar.append (back);
        return toolbar;
    }

    public bool guest_shortcut (uint scancode) {
        return fullscreen_control.handle_scancode (scancode);
    }

    public void update_sensitivity () {
        var guest = main.sidebar.guests.lookup (guest_key);
        Toolbar.apply_power_state (action_items, guest);
        Toolbar.apply_snapshot_state (snapshot_items, guest);
        usb_item.sensitive = console != null && console.usb_host () != null;
    }

    /* Swap in a rebuilt console without disturbing the window. */
    public void replace_console (ConsoleView next) {
        console = next;
        overlay.child = next;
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
        overlay.child = null;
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
