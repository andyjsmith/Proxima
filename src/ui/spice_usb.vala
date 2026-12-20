/* USB redirection over SPICE.
 *
 * spice-gtk speaks usbredir and owns the host side; this is a UI-shaped
 * wrapper over SpiceUsbDeviceManager. What is not guessable from the API:
 *
 *   * The guest needs a redirection port ('usbN: spice' in its config).
 *     Without one the manager lists every host device and redirects none,
 *     which is what free-channels reports.
 *   * On Windows, claiming a device needs the UsbDk driver. Enumeration
 *     works without it; the failure arrives only when a device is claimed.
 *   * spice_usb_device_get_description() hands its argument to printf with
 *     a fixed argument list, so no format string is ever passed.
 *
 * auto-connect stays off: it would grab anything plugged in, silently, and
 * taking a keyboard away from the host without asking is not a favour. */

namespace Proxima {

public class UsbRedirection : Object, UsbHost {
    // The devices already plugged in are announced one at a time, not
    // reliably before the manager is handed over. They are not somebody
    // reaching for a port, so the prompt waits for the flurry to end.
    public const uint SETTLE_MS = 2000;
    // Devices from the seeding enumeration, kept for good as 1.x
    // version does: a handful of small objects per console, once.
    private static GenericArray<GenericArray<Spice.UsbDevice>> seeded;

    public signal void changed ();
    /* A redirectable device has just appeared on the host. */
    public signal void plugged (string key, string label);
    public signal void error (string message);

    /* Why there is no USB redirection here at all, or "". */
    public string note { get; private set; default = ""; }
    /* Why it is there but will not work, or "". */
    public string advice { get; private set; default = ""; }
    /* The host cannot claim a device however healthy the rest looks. */
    public bool blocked { get; private set; }

    private unowned Spice.UsbDeviceManager? manager;
    private HashTable<string, Spice.UsbDevice> known = new HashTable<string, Spice.UsbDevice> (str_hash, str_equal);
    private GenericSet<string> busy = new GenericSet<string> (str_hash, str_equal);
    private bool settled;
    private uint settle_source;
    private ulong[] handlers = {};

    public UsbRedirection (Spice.Session session) {
        try {
            manager = Spice.UsbDeviceManager.get (session);
        } catch (Error e) {
            note = "USB redirection unavailable: %s".printf (e.message);
            info ("no device manager: %s", e.message);
            return;
        }
        if (manager == null) {
            note = "this spice-gtk build has no USB redirection support";
            return;
        }
        manager.auto_connect = false;
        handlers += manager.device_added.connect (on_device_added);
        handlers += manager.device_removed.connect (on_device_removed);
        handlers += manager.device_error.connect (on_device_error);
        seed ();
        arm_settle ();
        if (!Usb.usbdk_installed ()) {
            advice = Usb.USBDK_ADVICE;
            blocked = true;
        }
    }

    public bool supported { get { return manager != null; } }

    public string usb_note () {
        return note;
    }

    public string usb_advice () {
        return advice;
    }

    private void seed () {
        var found = manager.get_devices ();
        if (seeded == null) {
            seeded = new GenericArray<GenericArray<Spice.UsbDevice>> ();
        }
        seeded.add (found);
        foreach (unowned Spice.UsbDevice device in found.data) {
            var key = describe (device);
            if (key != null && !known.contains (key)) {
                known.insert (key, device);
            }
        }
    }

    /* The device's own description, which doubles as its key: its default
     * carries the bus and address, unique enough to key on. */
    private static string? describe (Spice.UsbDevice device) {
        var text = device.get_description (null);
        if (text == null || text.strip () == "") {
            return null;
        }
        var words = new StringBuilder ();
        foreach (var word in text.split_set (" \t\n\r")) {
            if (word != "") {
                if (words.len > 0) {
                    words.append_c (' ');
                }
                words.append (word);
            }
        }
        return words.str;
    }

    private bool is_connected (Spice.UsbDevice device) {
        return manager != null && manager.is_device_connected (device);
    }

    /* spice-gtk would say yes without the host driver and fail at the
     * moment of claiming, so the driver is checked first. */
    private bool can_redirect (Spice.UsbDevice device, out string reason) {
        reason = "";
        if (blocked) {
            reason = advice != "" ? advice : "USB redirection is not available";
            return false;
        }
        try {
            return manager.can_redirect_device (device);
        } catch (Error e) {
            reason = e.message;
            return false;
        }
    }

    /* Every host device with its state, sorted by name. */
    public UsbDeviceInfo[] devices () {
        UsbDeviceInfo[] result = {};
        if (manager == null) {
            return result;
        }
        var keys = new GenericArray<string> ();
        known.foreach ((key, device) => keys.add (key));
        keys.sort (strcmp);
        foreach (var key in keys.data) {
            unowned Spice.UsbDevice device = known.lookup (key);
            var connected = is_connected (device);
            string reason;
            var allowed = can_redirect (device, out reason);
            result += new UsbDeviceInfo (key, connected, connected || allowed, reason);
        }
        return result;
    }

    /* How many redirection ports the guest offers in total. free-channels
     * counts only unused ones, so a guest with one port in use would
     * otherwise read as unable to do USB the moment it starts working. */
    public int channels () {
        if (manager == null) {
            return 0;
        }
        var total = manager.free_channels;
        foreach (var device in devices ()) {
            if (device.connected) {
                total++;
            }
        }
        return total;
    }

    public bool is_busy (string key) {
        return busy.contains (key);
    }

    // -- actions -------------------------------------------------------------

    public void connect_device (string key, owned UsbDone? done = null) {
        if (blocked) {
            finish (done, false, advice != "" ? advice : "USB redirection is not available");
            return;
        }
        Spice.UsbDevice? device = manager != null ? known.lookup (key) : null;
        if (device == null) {
            finish (done, false, "the device is no longer plugged in");
            return;
        }
        string reason;
        if (!can_redirect (device, out reason)) {
            finish (done, false, reason != "" ? reason : "this device cannot be redirected");
            return;
        }
        busy.add (key);
        changed ();
        manager.connect_device_async.begin (device, null, (obj, result) => {
            busy.remove (key);
            try {
                ((Spice.UsbDeviceManager) obj).connect_device_async.end (result);
                finish (done, true, "");
            } catch (Error e) {
                finish (done, false, e.message);
            }
            changed ();
        });
    }

    public void disconnect_device (string key, owned UsbDone? done = null) {
        Spice.UsbDevice? device = manager != null ? known.lookup (key) : null;
        if (device == null) {
            // Unplugged while redirected: spice-gtk has already let go.
            finish (done, true, "");
            changed ();
            return;
        }
        busy.add (key);
        changed ();
        manager.disconnect_device_async.begin (device, null, (obj, result) => {
            busy.remove (key);
            try {
                ((Spice.UsbDeviceManager) obj).disconnect_device_async.end (result);
                finish (done, true, "");
            } catch (Error e) {
                finish (done, false, e.message);
            }
            changed ();
        });
    }

    public void toggle (string key, owned UsbDone? done = null) {
        Spice.UsbDevice? device = manager != null ? known.lookup (key) : null;
        if (device != null && is_connected (device)) {
            disconnect_device (key, (owned) done);
        } else {
            connect_device (key, (owned) done);
        }
    }

    private static void finish (UsbDone? done, bool ok, string message) {
        if (done != null) {
            done (ok, message);
        }
    }

    // -- signals ---------------------------------------------------------------

    /* Re-armed by each arrival in the opening burst, so a slow enumeration
     * does not queue questions about devices that were already there. */
    private void arm_settle () {
        if (settle_source != 0) {
            Source.remove (settle_source);
        }
        settle_source = Timeout.add (SETTLE_MS, () => {
            settle_source = 0;
            settled = true;
            return false;
        });
    }

    private void on_device_added (Spice.UsbDevice device) {
        var key = describe (device);
        if (key != null) {
            known.insert (key, device);
        }
        changed ();
        if (!settled) {
            arm_settle ();
            return;
        }
        // Asking to connect what cannot be connected is worse than silence.
        if (key == null || blocked) {
            return;
        }
        string reason;
        if (can_redirect (device, out reason)) {
            plugged (key, key);
        }
    }

    private void on_device_removed (Spice.UsbDevice device) {
        var key = describe (device);
        if (key != null) {
            known.remove (key);
        }
        changed ();
    }

    private void on_device_error (Spice.UsbDevice device, Error failure) {
        var key = describe (device) ?? "USB device";
        busy.remove (key);
        error ("%s: %s".printf (key, failure.message));
        changed ();
    }

    /* Give the guest's devices back to the host now: spice-gtk would when
     * the session dies, but not promptly, and a keyboard dead for seconds
     * after a console closes looks lost for good. */
    public void shutdown () {
        if (settle_source != 0) {
            Source.remove (settle_source);
            settle_source = 0;
        }
        if (manager == null) {
            return;
        }
        foreach (var handler in handlers) {
            SignalHandler.disconnect (manager, handler);
        }
        handlers = {};
        foreach (var device in devices ()) {
            if (device.connected) {
                Spice.UsbDevice? live = known.lookup (device.key);
                if (live != null) {
                    manager.disconnect_device_async.begin (live, null);
                }
            }
        }
        manager = null;
    }
}

}
