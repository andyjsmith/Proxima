/* The clipboard shared between this computer and a SPICE guest.
 *
 * The protocol is an offer and a request: whichever side copied something
 * announces the kinds it has, and the other side asks for one. What the
 * guest offers is fetched straight away and put on this computer's
 * clipboard, so pasting never has to wait for the guest.
 *
 * Text travels with the guest's own line endings, which its agent states.
 *
 * One of these shares one selection. Linux has a second beside the
 * clipboard: whatever is selected, pasted with the middle button. */

namespace Proxima {

public class SpiceClipboard : Object {
    public const uint CLIPBOARD = 0;      // VD_AGENT_CLIPBOARD_SELECTION_CLIPBOARD
    public const uint PRIMARY = 1;        // VD_AGENT_CLIPBOARD_SELECTION_PRIMARY
    private const uint32 NONE = 0;
    private const uint32 TEXT = 1;        // VD_AGENT_CLIPBOARD_UTF8_TEXT
    private const uint32 PNG = 2;         // VD_AGENT_CLIPBOARD_IMAGE_PNG
    // What a picture is asked for as, best first. Not every agent makes a PNG.
    private const uint32[] PICTURES = { PNG, 5, 3, 4 };  // then JPG, BMP, TIFF
    private const uint32 CAP_BY_DEMAND = 5;  // VD_AGENT_CAP_CLIPBOARD_BY_DEMAND
    private const uint32 CAP_SELECTION = 6;  // VD_AGENT_CAP_CLIPBOARD_SELECTION
    private const uint32 CAP_CRLF = 9;    // VD_AGENT_CAP_GUEST_LINEEND_CRLF

    private Spice.MainChannel channel;
    private Gdk.Clipboard clipboard;
    private uint selection;
    private Gdk.ContentProvider? from_guest = null;
    private ulong[] handlers = {};
    private ulong changed_handler;
    private bool offered;

    private bool _enabled = false;
    public bool enabled {
        get { return _enabled; }
        set {
            if (value == _enabled) {
                return;
            }
            _enabled = value;
            if (value) {
                offer ();
            } else {
                withdraw ();
            }
        }
    }

    public SpiceClipboard (Spice.MainChannel channel, Gdk.Clipboard clipboard, uint selection = CLIPBOARD) {
        this.selection = selection;
        this.channel = channel;
        this.clipboard = clipboard;
        changed_handler = clipboard.changed.connect (() => {
            // What the guest gave us is not news to the guest. Another
            // guest's console has its own provider, and does offer it.
            if (!holds_guest_content ()) {
                offer ();
            }
        });
        handlers += channel.notify["agent-connected"].connect (() => {
            offered = false;
            offer ();
        });
        // The agent says what it can do a moment after it connects, and
        // nothing can be offered before that.
        handlers += channel.main_agent_update.connect (() => {
            if (!offered && !holds_guest_content ()) {
                offer ();
            }
        });
        handlers += channel.main_clipboard_selection_grab.connect (on_guest_offer);
        handlers += channel.main_clipboard_selection.connect (on_guest_data);
        handlers += channel.main_clipboard_selection_request.connect (on_guest_request);
    }

    public void detach () {
        enabled = false;
        if (changed_handler != 0) {
            clipboard.disconnect (changed_handler);
            changed_handler = 0;
        }
        foreach (var handler in handlers) {
            // Not channel.disconnect (), which would drop the connection.
            SignalHandler.disconnect (channel, handler);
        }
        handlers = {};
    }

    // -- this computer to the guest --------------------------------------------

    private bool holds_guest_content () {
        return from_guest != null && clipboard.content == from_guest;
    }

    private void offer () {
        if (!enabled || !channel.agent_connected || !channel.agent_test_capability (CAP_BY_DEMAND)) {
            return;
        }
        if (selection != CLIPBOARD && !channel.agent_test_capability (CAP_SELECTION)) {
            return;  // an agent that knows only the one would take it for that
        }
        uint32[] kinds = {};
        var formats = clipboard.formats;
        if (formats.contain_gtype (typeof (string)) || formats.contain_mime_type ("text/plain;charset=utf-8")
            || formats.contain_mime_type ("text/plain")) {
            kinds += TEXT;
        }
        if (formats.contain_gtype (typeof (Gdk.Texture)) || formats.contain_mime_type ("image/png")) {
            kinds += PNG;
        }
        if (kinds.length == 0) {
            withdraw ();
            return;
        }
        channel.clipboard_selection_grab (selection, kinds);
        offered = true;
    }

    private void withdraw () {
        if (offered && channel.agent_connected) {
            channel.clipboard_selection_release (selection);
        }
        offered = false;
    }

    private bool on_guest_request (uint which, uint kind) {
        if (which != selection || !enabled) {
            return false;
        }
        if (kind == TEXT) {
            send_text.begin ();
        } else if (kind == PNG) {
            send_picture.begin ();
        } else {
            return false;
        }
        return true;
    }

    private async void send_text () {
        string? text = null;
        try {
            text = yield clipboard.read_text_async (null);
        } catch (Error e) {
            debug ("clipboard text not read: %s", e.message);
        }
        if (text == null || text == "" || !enabled) {
            channel.clipboard_selection_notify (selection, NONE, {});
            return;
        }
        text = text.replace ("\r\n", "\n");
        if (channel.agent_test_capability (CAP_CRLF)) {
            text = text.replace ("\n", "\r\n");
        }
        if (too_big (text.length)) {
            return;
        }
        channel.clipboard_selection_notify (selection, TEXT, text.data);
    }

    private async void send_picture () {
        Gdk.Texture? picture = null;
        try {
            picture = yield clipboard.read_texture_async (null);
        } catch (Error e) {
            debug ("clipboard picture not read: %s", e.message);
        }
        if (picture == null || !enabled) {
            channel.clipboard_selection_notify (selection, NONE, {});
            return;
        }
        var bytes = picture.save_to_png_bytes ();
        if (!too_big ((int64) bytes.get_size ())) {
            channel.clipboard_selection_notify (selection, PNG, bytes.get_data ());
        }
    }

    /* The session's own ceiling, past which the agent would choke. */
    private bool too_big (int64 size) {
        var limit = channel.max_clipboard;
        if (limit < 0 || size <= limit) {
            return false;
        }
        info ("clipboard: %lld bytes is more than the %d this session allows", size, limit);
        channel.clipboard_selection_notify (selection, NONE, {});
        return true;
    }

    // -- the guest to this computer ----------------------------------------------

    private bool on_guest_offer (uint which, uint32[] kinds) {
        if (which != selection || !enabled) {
            return false;
        }
        offered = false;  // the guest has taken it over
        if (TEXT in kinds) {
            channel.clipboard_selection_request (selection, TEXT);
        } else {
            foreach (var picture in PICTURES) {
                if (picture in kinds) {
                    channel.clipboard_selection_request (selection, picture);
                    break;
                }
            }
        }
        return true;
    }

    private void on_guest_data (uint which, uint kind, uint8[] data) {
        if (which != selection || !enabled || data.length == 0) {
            return;
        }
        Gdk.ContentProvider? provider = null;
        if (kind == TEXT) {
            // Not NUL-terminated, and some agents count a NUL of their own.
            var text = new StringBuilder.sized (data.length + 1);
            text.append_len ((string) data, data.length);
            var value = Value (typeof (string));
            value.set_string (text.str.make_valid ().replace ("\r\n", "\n"));
            provider = new Gdk.ContentProvider.for_value (value);
        } else if (kind in PICTURES) {
            try {
                var value = Value (typeof (Gdk.Texture));
                value.set_object (Gdk.Texture.from_bytes (new Bytes (data)));
                provider = new Gdk.ContentProvider.for_value (value);
            } catch (Error e) {
                debug ("the guest's picture could not be read: %s", e.message);
            }
        }
        if (provider != null) {
            from_guest = provider;
            clipboard.set_content (provider);
        }
    }
}

}
