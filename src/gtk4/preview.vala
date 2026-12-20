/* A small GTK 4 window to judge the port by before the rest of the app
 * moves: a SPICE console on the new display, a drawn screen that needs no
 * server, and sample text. It reads Proxima's saved servers and never
 * writes them. It goes away once the main window is on GTK 4. */

namespace Proxima {

/* A pretend guest: a framebuffer drawn here, the size it is asked for. */
public class PatternView : GuestView {
    private Cairo.ImageSurface? screen;
    public signal void note (string text);

    construct {
        size_wanted.connect (draw_screen);
        pointer_moved.connect ((x, y) => note ("Pointer %d, %d".printf (x, y)));
        pointer_pushed.connect ((dx, dy) => note ("Pointer pushed %+d, %+d".printf (dx, dy)));
        button.connect ((which, pressed) => note ("Button %d %s".printf (which, pressed ? "down" : "up")));
        wheel.connect ((down) => note (down ? "Wheel down" : "Wheel up"));
        key.connect ((code, pressed) => note ("Key 0x%03x %s".printf (code, pressed ? "down" : "up")));
        draw_screen (640, 480);
    }

    private void draw_screen (int width, int height) {
        var next = new Cairo.ImageSurface (Cairo.Format.RGB24, width, height);
        var context = new Cairo.Context (next);
        context.set_source_rgb (0.13, 0.16, 0.22);
        context.paint ();
        // One-pixel lines: any blur or uneven scaling shows at once.
        context.set_source_rgb (0.85, 0.87, 0.9);
        for (int x = 0; x < 200; x += 2) {
            context.rectangle (20 + x, 20, 1, 60);
        }
        for (int y = 0; y < 60; y += 2) {
            context.rectangle (240, 20 + y, 200, 1);
        }
        context.fill ();
        double[,] bars = { { 1, 0, 0 }, { 0, 1, 0 }, { 0, 0, 1 }, { 1, 1, 0 }, { 0, 1, 1 }, { 1, 0, 1 } };
        for (int i = 0; i < 6; i++) {
            context.set_source_rgb (bars[i, 0], bars[i, 1], bars[i, 2]);
            context.rectangle (20 + i * 70, 100, 70, 40);
            context.fill ();
        }
        context.set_source_rgb (1, 1, 1);
        context.rectangle (0.5, 0.5, width - 1, height - 1);
        context.set_line_width (1);
        context.stroke ();
        context.select_font_face ("Segoe UI", Cairo.FontSlant.NORMAL, Cairo.FontWeight.NORMAL);
        context.set_font_size (14);
        context.move_to (20, 175);
        context.show_text ("Guest screen, %d x %d. Red, green, blue, yellow, cyan, magenta.".printf (width, height));
        next.flush ();
        set_source (next.get_data (), FORMAT_XRGB, next.get_stride (), 0, 0, width, height);
        screen = next;  // only now may the old one go
    }
}

public class PreviewWindow : Gtk.ApplicationWindow {
    private Config config;
    private Connection? connection;
    private Guest[] guests = {};
    private Spice.Session? session;
    private SpiceDisplay? console;

    public Gtk.Stack pages;
    private Gtk.Stack console_stack;
    private Gtk.DropDown server_list;
    private Connection[] servers = {};
    private Gtk.PasswordEntry password;
    private Gtk.Entry code;
    private Gtk.Button connect_button;
    private Gtk.Button trust_button;
    private Gtk.DropDown guest_list;
    private Gtk.Button open_button;
    private Gtk.Label message;
    private Gtk.Label status;
    private Gtk.Box holder;

    public signal void relaunch (string fonts);

    public PreviewWindow (Gtk.Application app, Config config, string fonts) {
        Object (application: app, title: "Proxima GTK 4 preview", default_width: 1000, default_height: 700);
        this.config = config;
        pages = new Gtk.Stack ();
        pages.add_titled (console_page (), "console", "SPICE console");
        pages.add_titled (pattern_page (), "pattern", "Test screen");
        pages.add_titled (text_page (fonts), "text", "Text");
        var switcher = new Gtk.StackSwitcher ();
        switcher.stack = pages;
        var header = new Gtk.HeaderBar ();
        header.title_widget = switcher;
        set_titlebar (header);
        child = pages;
        close_request.connect (() => {
            close_console ("");
            return false;
        });
    }

    private static Gtk.Label label (string text, string? style = null) {
        var made = new Gtk.Label (text);
        made.xalign = 0;
        made.wrap = true;
        if (style != null) {
            made.add_css_class (style);
        }
        return made;
    }

    private static void pad (Gtk.Widget widget, int margin) {
        widget.margin_top = widget.margin_bottom = widget.margin_start = widget.margin_end = margin;
    }

    // -- text ------------------------------------------------------------------

    private Gtk.Widget text_page (string fonts) {
        var box = new Gtk.Box (Gtk.Orientation.VERTICAL, 10);
        pad (box, 20);
        box.append (label ("Text drawn by: %s".printf (fonts == "win32" ? "DirectWrite" : "FreeType"), "heading"));
        var row = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6);
        foreach (var backend in new string[] { "win32", "fontconfig" }) {
            var restart = new Gtk.Button.with_label (backend == "win32" ? "Restart with DirectWrite"
                                                                       : "Restart with FreeType");
            restart.sensitive = backend != fonts;
            restart.clicked.connect (() => relaunch (backend));
            row.append (restart);
        }
        box.append (row);
        foreach (var font in new string[] { "Segoe UI 9", "Segoe UI 10", "Segoe UI 11", "Segoe UI Semibold 10",
                                            "Cascadia Mono 10", "Consolas 10" }) {
            var sample = label ("%s: web-01 is running on pve1, 4 vCPU, 8.0 GiB of 16.0 GiB. Illinois 0O1lI".printf (
                font));
            var attributes = new Pango.AttrList ();
            attributes.insert (new Pango.AttrFontDesc (Pango.FontDescription.from_string (font)));
            sample.attributes = attributes;
            box.append (sample);
        }
        box.append (label ("The theme's own text, with a button, an entry and a check box:"));
        var controls = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6);
        controls.append (new Gtk.Button.with_label ("Snapshot"));
        var entry = new Gtk.Entry ();
        entry.text = "before-upgrade";
        controls.append (entry);
        controls.append (new Gtk.CheckButton.with_label ("Include memory"));
        box.append (controls);
        return box;
    }

    // -- the drawn screen --------------------------------------------------------

    private Gtk.Widget pattern_page () {
        var box = new Gtk.Box (Gtk.Orientation.VERTICAL, 0);
        var view = new PatternView ();
        var said = label ("Click the screen and type. Ctrl+Alt gives the keyboard back.");
        pad (said, 6);
        view.note.connect ((text) => { said.label = text + (view.keyboard_grabbed ? "  (keyboard held)" : ""); });
        box.append (view);
        box.append (view_controls (view));
        box.append (said);
        return box;
    }

    private Gtk.Widget view_controls (GuestView view) {
        var row = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 10);
        pad (row, 6);
        var fit = new Gtk.CheckButton.with_label ("Fit to window");
        fit.active = view.fit;
        fit.toggled.connect (() => { view.fit = fit.active; });
        row.append (fit);
        var zoom = new Gtk.DropDown.from_strings ({ "100%", "125%", "150%", "200%" });
        int[] levels = { 100, 125, 150, 200 };
        zoom.notify["selected"].connect (() => { view.zoom = levels[zoom.selected]; });
        row.append (zoom);
        var only = new Gtk.CheckButton.with_label ("View only");
        only.toggled.connect (() => { view.view_only = only.active; });
        row.append (only);
        var relative = new Gtk.CheckButton.with_label ("Captured pointer");
        if (view is PatternView) {
            relative.toggled.connect (() => { view.relative = relative.active; });
            row.append (relative);
        }
        return row;
    }

    // -- the console ---------------------------------------------------------------

    private Gtk.Widget console_page () {
        var form = new Gtk.Box (Gtk.Orientation.VERTICAL, 8);
        form.halign = Gtk.Align.CENTER;
        form.valign = Gtk.Align.CENTER;
        form.width_request = 420;
        string[] names = {};
        foreach (var entry in config.get_array ("connections").items ()) {
            if (entry.is_object && entry.get_str ("host") != "") {
                var port = (uint) entry.get_int ("port", DEFAULT_PORT);
                var server = Connection.from_config (entry, Secrets.decode,
                                                     Certs.pinned (config, entry.get_str ("host"), port));
                servers += server;
                names += "%s@%s on %s".printf (server.username, server.realm, server.label);
            }
        }
        form.append (label ("Server", "heading"));
        server_list = new Gtk.DropDown.from_strings (names);
        form.append (server_list);
        password = new Gtk.PasswordEntry ();
        password.placeholder_text = "Password, if it is not saved";
        password.show_peek_icon = true;
        form.append (password);
        code = new Gtk.Entry ();
        code.placeholder_text = "Two-factor code, if it is used";
        form.append (code);
        connect_button = new Gtk.Button.with_label ("List virtual machines");
        connect_button.add_css_class ("suggested-action");
        connect_button.clicked.connect (() => log_in (null));
        form.append (connect_button);
        trust_button = new Gtk.Button.with_label ("Trust this certificate until I close the window");
        trust_button.visible = false;
        form.append (trust_button);
        guest_list = new Gtk.DropDown.from_strings ({});
        guest_list.sensitive = false;
        form.append (guest_list);
        open_button = new Gtk.Button.with_label ("Open SPICE console");
        open_button.sensitive = false;
        open_button.clicked.connect (open_guest);
        form.append (open_button);
        message = label (names.length > 0 ? "" : "No saved servers. Save one in Proxima first.");
        form.append (message);
        connect_button.sensitive = names.length > 0;

        holder = new Gtk.Box (Gtk.Orientation.VERTICAL, 0);
        console_stack = new Gtk.Stack ();
        console_stack.add_named (form, "form");
        console_stack.add_named (holder, "console");
        return console_stack;
    }

    private void log_in (string? trusted) {
        var chosen = servers[server_list.selected];
        if (trusted != null) {
            chosen.api.trust (trusted);
        }
        var secret = password.text != "" ? password.text : chosen.password;
        var otp = code.text.strip ();
        connect_button.sensitive = false;
        trust_button.visible = false;
        message.label = "Connecting to %s...".printf (chosen.label);
        new Thread<bool> ("preview-login", () => {
            Guest[] found = {};
            string? problem = null;
            CertInfo? unknown = null;
            try {
                try {
                    chosen.connect (secret, otp != "" ? otp : null);
                } catch (ApiError.TWO_FACTOR e) {
                    if (otp == "") {
                        throw e;
                    }
                    chosen.api.login_tfa (chosen.username, ApiErrorDetail.last ().partial_ticket, otp, chosen.realm);
                }
                foreach (var guest in chosen.api.guests ()) {
                    if (!guest.is_container && guest.running) {
                        found += guest;
                    }
                }
            } catch (ApiError e) {
                problem = e.message;
                if (e is ApiError.CERT_UNTRUSTED || e is ApiError.CERT_MISMATCH) {
                    unknown = ApiErrorDetail.last ().cert;
                }
            }
            Idle.add (() => {
                logged_in (chosen, found, problem, unknown);
                return false;
            });
            return true;
        });
    }

    private void logged_in (Connection chosen, Guest[] found, string? problem, CertInfo? unknown) {
        connect_button.sensitive = true;
        if (problem != null) {
            message.label = problem;
            if (unknown != null && unknown.sha256 != "") {
                message.label = "%s\nSHA-256 fingerprint: %s".printf (problem, unknown.sha256);
                trust_button.visible = true;
                var fingerprint = unknown.sha256;
                ulong handler = 0;
                handler = trust_button.clicked.connect (() => {
                    trust_button.disconnect (handler);
                    log_in (fingerprint);
                });
            }
            return;
        }
        connection = chosen;
        guests = found;
        string[] names = {};
        foreach (var guest in found) {
            names += "%lld  %s".printf (guest.vmid, guest.name);
        }
        guest_list.model = new Gtk.StringList (names);
        guest_list.sensitive = open_button.sensitive = names.length > 0;
        message.label = names.length > 0 ? "Choose a running VM whose display is SPICE (qxl) or VirtIO-GPU."
                                         : "No virtual machine is running there.";
    }

    private void open_guest () {
        var guest = guests[guest_list.selected];
        var api = connection.api;
        open_button.sensitive = false;
        message.label = "Opening %s...".printf (guest.name);
        new Thread<bool> ("preview-spice", () => {
            JsonValue? found = null;
            string problem = "";
            try {
                found = api.spice_config (guest.node, guest.vmid);
            } catch (ApiError e) {
                problem = e.message;
            }
            Idle.add (() => {
                open_button.sensitive = true;
                message.label = problem;
                if (found != null) {
                    start_console (guest.name, found);
                }
                return false;
            });
            return true;
        });
    }

    private void start_console (string name, JsonValue given) {
        close_console ("");
        session = new Spice.Session ();
        // Sound is not what this window is for.
        session.enable_audio = false;
        session.host = given.get_str ("host");
        if (given.get_str ("port") != "") {
            session.port = given.get_str ("port");
        }
        if (given.get_str ("tls-port") != "") {
            session.tls_port = given.get_str ("tls-port");
        }
        session.password = given.get_str ("password");
        session.proxy = given.get_str ("proxy");
        if (given.get_str ("ca") != "") {
            var authority = new ByteArray ();
            authority.append (given.get_str ("ca").data);
            session.ca = authority;
        }
        session.cert_subject = given.get_str ("host-subject");
        session.verify = Spice.SessionVerify.SUBJECT;
        session.channel_new.connect ((channel) => {
            channel.channel_event.connect ((event) => {
                if (event != Spice.ChannelEvent.OPENED && event != Spice.ChannelEvent.CLOSED
                    && event != Spice.ChannelEvent.NONE && event != Spice.ChannelEvent.SWITCHING) {
                    var error = channel.get_error ();
                    status.label = "%s channel failed: %s".printf (
                        Spice.Channel.type_to_string (channel.channel_type),
                        error != null ? error.message : event.to_string ());
                }
            });
        });
        session.disconnected.connect (() => {
            // Not from inside the session's own signal.
            Idle.add (() => { close_console ("The session ended."); return false; });
        });

        console = new SpiceDisplay (session);
        var controls = (Gtk.Box) view_controls (console);
        var keys = new Gtk.Button.with_label ("Send Ctrl+Alt+Del");
        keys.clicked.connect (() => { console.send_keysyms (Keys.CTRL_ALT_DEL); });
        controls.append (keys);
        var follow = new Gtk.CheckButton.with_label ("Resize guest");
        follow.active = true;
        follow.toggled.connect (() => { console.resize_guest = follow.active; });
        controls.append (follow);
        var leave = new Gtk.Button.with_label ("Disconnect");
        leave.clicked.connect (() => close_console ("Disconnected."));
        controls.append (leave);
        status = label ("Waiting for %s...".printf (name));
        controls.append (status);
        console.notify["ready"].connect (() => {
            status.label = console.ready ? "Connected to %s".printf (name) : "Waiting for a picture...";
        });
        console.grab_changed.connect (() => {
            if (console.ready) {
                status.label = console.pointer_grabbed ? "Pointer captured. Ctrl+Alt lets it go."
                    : console.keyboard_grabbed ? "Keyboard held. Ctrl+Alt lets it go." : "Connected to %s".printf (name);
            }
        });
        holder.append (console);
        holder.append (controls);
        console_stack.visible_child_name = "console";
        if (!session.connect ()) {
            close_console ("The SPICE session would not start.");
        }
    }

    private void close_console (string reason) {
        if (session == null) {
            return;
        }
        var ending = session;
        session = null;
        console.detach ();
        for (var each = holder.get_first_child (); each != null; each = holder.get_first_child ()) {
            holder.remove (each);
        }
        console = null;
        ending.disconnect ();
        message.label = reason;
        console_stack.visible_child_name = "form";
    }

    // -- a picture of itself ---------------------------------------------------------

    public void save_picture (string path) throws Error {
        var paintable = new Gtk.WidgetPaintable (child);
        var snapshot = new Gtk.Snapshot ();
        Gdk.RGBA backdrop = { 0.5f, 0.5f, 0.5f, 1 };
        var bounds = Graphene.Rect ();
        bounds.init (0, 0, child.get_width (), child.get_height ());
        snapshot.append_color (backdrop, bounds);
        paintable.snapshot (snapshot, child.get_width (), child.get_height ());
        var texture = get_renderer ().render_texture (snapshot.to_node (), null);
        FileUtils.set_data (path, texture.save_to_png_bytes ().get_data ());
    }
}

private string? option (string[] args, string name) {
    foreach (unowned string arg in args) {
        if (arg.has_prefix (name + "=")) {
            return arg.substring (name.length + 1);
        }
    }
    return null;
}

public int main (string[] args) {
    Logs.setup ("--debug" in args ? "DEBUG" : null);
    var config = Config.load ();
    var fonts = option (args, "--fonts") ?? "win32";
#if !WINDOWS
    fonts = "fontconfig";
#endif
    Environment.set_variable ("PANGOCAIRO_BACKEND", fonts, true);
    Environment.set_application_name ("Proxima GTK 4 preview");

    var program = args[0];
    var picture = option (args, "--picture");
    var page = option (args, "--page");
    var result = 0;
    var app = new Gtk.Application ("io.github.andyjsmith.ProximaPreview", ApplicationFlags.NON_UNIQUE);
    app.activate.connect (() => {
        var window = new PreviewWindow (app, config, fonts);
        window.relaunch.connect ((backend) => {
            try {
                Process.spawn_async (null, { program, "--fonts=" + backend, "--page=text" }, null,
                                     SpawnFlags.SEARCH_PATH, null, null);
                window.close ();
            } catch (SpawnError e) {
                warning ("could not restart: %s", e.message);
            }
        });
        if (page != null) {
            window.pages.visible_child_name = page;
        }
        window.present ();
        if (picture != null) {
            Timeout.add (1200, () => {
                try {
                    window.save_picture (picture);
                } catch (Error e) {
                    warning ("no picture: %s", e.message);
                    result = 1;
                }
                window.close ();
                return false;
            });
        }
    });
    app.run (null);
    return result;
}

}
