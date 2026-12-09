/* Choosing which USB devices the guest gets.
 *
 * Two dialogs, because there are two moments worth asking about: the list
 * opened on purpose from the VM menu, and the question that comes to you
 * when something is plugged in while a console is in front of you. Neither
 * is modal: a device can be plugged or pulled while the list is open.
 *
 * The device model lives here rather than with spice-gtk so that the window
 * code can talk about USB in a build without SPICE. */

namespace Proxima {

public class UsbDeviceInfo {
    public string key;
    public string label;
    public bool connected;
    public bool redirectable;
    public string reason;

    public UsbDeviceInfo (string key, bool connected, bool redirectable, string reason) {
        this.key = key;
        this.label = key;
        this.connected = connected;
        this.redirectable = redirectable;
        this.reason = reason;
    }
}

public delegate void UsbDone (bool ok, string message);

/* What a console offers for USB redirection. */
public interface UsbHost : Object {
    /* Why there is no USB redirection here at all, or "". */
    public abstract string usb_note ();
    /* Why it is there but will not work, or "". */
    public abstract string usb_advice ();
    public abstract UsbDeviceInfo[] devices ();
    /* Redirection ports the guest offers; 0 is "nowhere to put a device". */
    public abstract int channels ();
    public abstract bool is_busy (string key);
    public abstract void connect_device (string key, owned UsbDone? done = null);
    public abstract void disconnect_device (string key, owned UsbDone? done = null);
    public abstract void toggle (string key, owned UsbDone? done = null);
}

namespace Usb {
    public const string USBDK_RELEASES = "https://github.com/daynix/UsbDk/releases/latest";
    public const string USBDK_ADVICE = "the UsbDk driver is not installed, so Windows will not hand a device over. "
                                       + "Install UsbDk to redirect USB devices.";
    /* Proxmox writes this line itself when the device is added, but naming
     * the line is faster than describing where the button is. */
    public const string NO_PORT_HINT = "This VM has no SPICE USB port, so nothing can be redirected to it. Add one "
                                       + "in Proxmox under Hardware -> Add -> USB Device -> Spice Port (it writes "
                                       + "'usb0: spice'), then reopen the console.";

    /* Whether the Windows host driver is there; true elsewhere. */
    public bool usbdk_installed () {
#if WINDOWS
        var root = Environment.get_variable ("SYSTEMROOT") ?? "C:\\Windows";
        return FileUtils.test (Path.build_filename (root, "System32", "drivers", "UsbDk.sys"), FileTest.EXISTS);
#else
        return true;
#endif
    }
}

/* The host's USB devices, with a switch each. Holds no device state of its
 * own: every row is rebuilt from the console whenever anything moves. */
public class UsbDeviceDialog : Gtk.Dialog {
    public signal void status (string text);

    public ConsoleView console;
    private UsbHost usb;
    private Gtk.Label note;
    private Gtk.ListBox listbox;
    private bool updating;
    private ulong changed_handler;

    public UsbDeviceDialog (Gtk.Window parent, ConsoleView console, UsbHost usb, string guest_label) {
        Object (title: "USB Devices - %s".printf (guest_label), transient_for: parent);
        this.console = console;
        this.usb = usb;
        add_button ("Close", Gtk.ResponseType.CLOSE);
        set_default_size (460, -1);

        var content = get_content_area ();
        content.border_width = 12;
        content.spacing = 8;
        // The one thing that cannot be fixed from inside this dialog, so it
        // goes above everything and carries the way to fix it.
        if (!Usb.usbdk_installed ()) {
            content.pack_start (usbdk_banner (), false, false, 0);
        }
        note = new Gtk.Label (null);
        note.xalign = 0;
        note.wrap = true;
        note.get_style_context ().add_class ("dim");
        content.pack_start (note, false, false, 0);

        listbox = new Gtk.ListBox ();
        listbox.selection_mode = Gtk.SelectionMode.NONE;
        var frame = new Gtk.Frame (null);
        frame.add (listbox);
        content.pack_start (frame, true, true, 0);

        response.connect (() => destroy ());
        changed_handler = console.usb_changed.connect (() => refresh ());
        destroy.connect (() => {
            if (changed_handler != 0) {
                SignalHandler.disconnect (console, changed_handler);
                changed_handler = 0;
            }
        });
        Theme.decorate (this);
        refresh ();
        show_all ();
    }

    /* Devices still list without UsbDk and the list looks healthy, so the
     * requirement has to be stated somewhere other than the failure. */
    private static Gtk.Widget usbdk_banner () {
        var frame = new Gtk.Frame (null);
        frame.get_style_context ().add_class ("usb-driver-notice");
        var box = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 10);
        box.border_width = 8;
        var icon = new Gtk.Image.from_icon_name ("dialog-warning-symbolic", Gtk.IconSize.LARGE_TOOLBAR);
        icon.valign = Gtk.Align.START;
        box.pack_start (icon, false, false, 0);
        var text = new Gtk.Box (Gtk.Orientation.VERTICAL, 2);
        var heading = new Gtk.Label (null);
        heading.xalign = 0;
        heading.set_markup ("<b>The UsbDk driver is not installed</b>");
        text.pack_start (heading, false, false, 0);
        var detail = new Gtk.Label ("Windows will not hand a USB device to the VM without it. Devices are listed "
                                    + "below either way, but connecting one will fail. Proxima's installer can put "
                                    + "it on for you, or:");
        detail.xalign = 0;
        detail.wrap = true;
        text.pack_start (detail, false, false, 0);
        var link = new Gtk.LinkButton.with_label (Usb.USBDK_RELEASES, "Download UsbDk");
        link.halign = Gtk.Align.START;
        text.pack_start (link, false, false, 0);
        box.pack_start (text, true, true, 0);
        frame.add (box);
        return frame;
    }

    public void refresh () {
        updating = true;
        foreach (var child in listbox.get_children ()) {
            listbox.remove (child);
        }
        var devices = usb.devices ();
        var channels = usb.channels ();
        var reason = usb.usb_note ();
        if (reason != "") {
            note.label = reason;
        } else if (channels == 0) {
            note.label = Usb.NO_PORT_HINT;
        } else if (devices.length == 0) {
            note.label = "No USB devices are attached to this computer.";
        } else {
            var redirected = 0;
            foreach (var device in devices) {
                if (device.connected) {
                    redirected++;
                }
            }
            var summary = "%d redirection %s, %d in use.".printf (channels, channels == 1 ? "port" : "ports",
                                                                  redirected);
            var advice = usb.usb_advice ();
            if (advice != "") {
                summary += " " + advice.substring (0, 1).up () + advice.substring (1);
            }
            note.label = summary;
        }
        foreach (var device in devices) {
            listbox.add (row (device, channels));
        }
        listbox.show_all ();
        updating = false;
    }

    private Gtk.Widget row (UsbDeviceInfo device, int channels) {
        var item = new Gtk.ListBoxRow ();
        item.activatable = false;
        var box = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 10);
        box.border_width = 8;
        var label = new Gtk.Label (device.label);
        label.xalign = 0;
        label.wrap = true;
        label.hexpand = true;
        box.pack_start (label, true, true, 0);

        var toggle = new Gtk.Switch ();
        toggle.valign = Gtk.Align.CENTER;
        toggle.active = device.connected;
        var usable = device.redirectable && channels > 0;
        toggle.sensitive = usable && !usb.is_busy (device.key);
        if (!usable) {
            toggle.tooltip_text = device.reason != "" ? device.reason
                                  : (channels == 0 ? Usb.NO_PORT_HINT : "This device cannot be shared");
        }
        var key = device.key;
        toggle.notify["active"].connect (() => on_switched (toggle, key));
        box.pack_start (toggle, false, false, 0);
        item.add (box);
        return item;
    }

    private void on_switched (Gtk.Switch toggle, string key) {
        if (updating) {
            return;
        }
        toggle.sensitive = false;
        UsbDone done = (ok, message) => {
            if (!ok) {
                status ("USB: " + message);
                Dialogs.error (this, "That device could not be shared with the VM", "%s\n\n%s".printf (key, message));
            }
            refresh ();
        };
        if (toggle.active) {
            usb.connect_device (key, (owned) done);
        } else {
            usb.disconnect_device (key, (owned) done);
        }
    }
}

/* Whether the guest should have the device that just appeared. Both answers
 * are buttons and neither is destructive. */
public class UsbPlugPrompt : Gtk.Dialog {
    public const int CONNECT = 1;
    public const int KEEP = 2;

    public signal void answered (bool connect, bool stop_asking);

    private Gtk.CheckButton remember;

    public UsbPlugPrompt (Gtk.Window parent, string guest_label, string device_label) {
        Object (title: "New USB Device", transient_for: parent);
        add_button ("Keep on This Computer", KEEP);
        var connect_button = add_button ("Connect to %s".printf (guest_label), CONNECT);
        connect_button.get_style_context ().add_class ("suggested-action");
        set_default_response (CONNECT);

        var content = get_content_area ();
        content.border_width = 12;
        content.spacing = 8;
        var box = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 12);
        var icon = new Gtk.Image.from_icon_name ("drive-removable-media-symbolic", Gtk.IconSize.DIALOG);
        icon.valign = Gtk.Align.START;
        box.pack_start (icon, false, false, 0);
        var text = new Gtk.Box (Gtk.Orientation.VERTICAL, 4);
        var heading = new Gtk.Label (null);
        heading.xalign = 0;
        heading.set_markup ("<b>A USB device was plugged in</b>");
        text.pack_start (heading, false, false, 0);
        var detail = new Gtk.Label (device_label);
        detail.xalign = 0;
        detail.wrap = true;
        text.pack_start (detail, false, false, 0);
        var explain = new Gtk.Label ("Connecting it hands the device to %s and takes it away from this computer "
                                     .printf (guest_label) + "until the console is closed.");
        explain.xalign = 0;
        explain.wrap = true;
        explain.get_style_context ().add_class ("dim");
        text.pack_start (explain, false, false, 0);
        remember = new Gtk.CheckButton.with_label ("Stop asking about USB devices");
        remember.tooltip_text = "Turn the question back on in Preferences -> Console";
        text.pack_start (remember, false, false, 4);
        box.pack_start (text, true, true, 0);
        content.pack_start (box, true, true, 0);

        response.connect ((id) => {
            var connect = id == CONNECT;
            var stop_asking = remember.active;
            destroy ();
            answered (connect, stop_asking);
        });
        Theme.decorate (this);
        show_all ();
    }
}

}
