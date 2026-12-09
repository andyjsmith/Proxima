/* The connection dialog and the certificate question --
 *
 * Login runs on a worker thread so a slow or unreachable host cannot freeze
 * the UI, which is exactly when a responsive Cancel matters most. */

namespace Proxima {

/* Two questions of the same shape and very different weight:
 *
 *   a server seen for the first time -- ordinary, and the answer is usually
 *   yes, but the fingerprint is put in front of the user first;
 *
 *   a server whose certificate has changed since it was pinned -- sometimes
 *   a renewal, sometimes somebody in the middle. Cancel is the default, and
 *   accepting takes a deliberate click.
 *
 * The fingerprint is selectable and monospaced, since the only way to check
 * it is against what the server prints about itself. */
public class TrustCertificateDialog : Gtk.Dialog {
    public const int TRUST = 1;
    public const int CANCEL = 2;

    public TrustCertificateDialog (Gtk.Window? parent, string host, uint port, CertInfo cert,
                                   bool mismatch = false, string expected = "") {
        Object (title: mismatch ? "Certificate Changed" : "Unknown Certificate", transient_for: parent,
                modal: true);
        add_button ("Cancel", CANCEL);
        var accept = add_button (mismatch ? "Trust the New Certificate" : "Trust This Server", TRUST);
        if (mismatch) {
            // The one case where the safe answer should be the easy one.
            accept.get_style_context ().add_class ("destructive-action");
            set_default_response (CANCEL);
        } else {
            accept.get_style_context ().add_class ("suggested-action");
            set_default_response (TRUST);
        }
        set_default_size (560, -1);
        var content = get_content_area ();
        content.border_width = 12;
        content.spacing = 10;
        content.pack_start (heading (host, port, mismatch), false, false, 0);
        content.pack_start (facts (cert, expected, mismatch), false, false, 0);
        Theme.decorate (this);
        show_all ();
    }

    private static Gtk.Box heading (string host, uint port, bool mismatch) {
        var box = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 12);
        var icon = new Gtk.Image.from_icon_name (mismatch ? "dialog-warning-symbolic" : "channel-secure-symbolic",
                                                 Gtk.IconSize.DIALOG);
        icon.valign = Gtk.Align.START;
        box.pack_start (icon, false, false, 0);

        var text = new Gtk.Box (Gtk.Orientation.VERTICAL, 4);
        var title = new Gtk.Label (null);
        title.xalign = 0;
        var where = Markup.escape_text ("%s:%u".printf (host, port));
        title.set_markup (mismatch ? "<b>The certificate for %s is not the one you trusted.</b>".printf (where)
                                   : "<b>%s has not been seen before.</b>".printf (where));
        title.wrap = true;
        text.pack_start (title, false, false, 0);

        var detail = new Gtk.Label (mismatch
            ? "This happens when a certificate is renewed or replaced -- and it is also what somebody "
              + "intercepting the connection would look like. Nothing here can tell the two apart, so "
              + "check the fingerprint against the server before accepting."
            : "Proxmox signs its own certificate, so there is no authority to vouch for it. Check the "
              + "fingerprint below against the server -- Datacenter > Certificates in the Proxmox web "
              + "interface shows the same value -- and it will be remembered for next time.");
        detail.xalign = 0;
        detail.wrap = true;
        text.pack_start (detail, false, false, 0);
        box.pack_start (text, true, true, 0);
        return box;
    }

    private static Gtk.Grid facts (CertInfo cert, string expected, bool mismatch) {
        var grid = new Gtk.Grid ();
        grid.row_spacing = 6;
        grid.column_spacing = 12;
        grid.margin_top = 4;

        string[] labels = { "SHA-256" };
        string[] values = { cert.sha256 != "" ? cert.sha256 : "unknown" };
        if (mismatch && expected != "") {
            labels += "Trusted before";
            values += expected;
        }
        if (cert.subject != "") {
            labels += "Subject";
            values += cert.subject;
        }
        if (cert.issuer != "") {
            labels += "Issuer";
            values += cert.issuer;
        }
        if (cert.not_after != "") {
            labels += "Expires";
            values += cert.not_after;
        }
        for (int row = 0; row < labels.length; row++) {
            var caption = new Gtk.Label (labels[row]);
            caption.xalign = 1;
            caption.get_style_context ().add_class ("dim");
            caption.valign = Gtk.Align.START;
            grid.attach (caption, 0, row, 1, 1);

            var shown = new Gtk.Label (values[row]);
            shown.xalign = 0;
            shown.selectable = true;
            shown.wrap = true;
            shown.wrap_mode = Pango.WrapMode.CHAR;  // a fingerprint has no words
            shown.hexpand = true;
            if (row == 0 || labels[row] == "Trusted before") {
                shown.get_style_context ().add_class ("mono");
            }
            grid.attach (shown, 1, row, 1, 1);
        }
        return grid;
    }

    /* Put the question and wait. */
    public static bool ask (Gtk.Window? parent, string host, uint port, CertInfo cert, bool mismatch = false,
                            string expected = "") {
        var dialog = new TrustCertificateDialog (parent, host, port, cert, mismatch, expected);
        var answer = dialog.run () == TRUST;
        dialog.destroy ();
        return answer;
    }
}

/* Collects a host and credentials and returns a connected Connection. */
public class LoginDialog : Gtk.Dialog {
    public Connection? connection = null;
    private Config config;
    private bool busy = false;

    private Gtk.Widget connect_button;
    private Gtk.Entry host_entry;
    private Gtk.Entry user_entry;
    private Gtk.ComboBoxText realm_combo;
    private Gtk.Entry password_entry;
    private Gtk.Entry otp_entry;
    private Gtk.CheckButton save_check;
    private Gtk.Spinner spinner;
    private Gtk.Label message;

    public LoginDialog (Gtk.Window? parent, Config config) {
        Object (title: "Connect to Proxmox VE", transient_for: parent, modal: true);
        this.config = config;

        add_button ("Cancel", Gtk.ResponseType.CANCEL);
        connect_button = add_button ("Connect", Gtk.ResponseType.OK);
        connect_button.get_style_context ().add_class ("suggested-action");
        set_default_response (Gtk.ResponseType.OK);
        set_default_size (420, -1);

        var content = get_content_area ();
        content.spacing = 6;
        content.border_width = 12;

        var grid = new Gtk.Grid ();
        grid.row_spacing = 6;
        grid.column_spacing = 10;
        content.pack_start (grid, false, false, 0);

        host_entry = entry_row (grid, 0, "Server", config.get_string ("host"),
                                "pve.example.com  or  10.0.0.5:8006");
        var stored_user = config.get_string ("username");
        user_entry = entry_row (grid, 1, "Username", stored_user != "" ? stored_user : "root");

        grid.attach (caption ("Realm"), 0, 2, 1, 1);
        realm_combo = new Gtk.ComboBoxText ();
        realm_combo.append ("pam", "pam (Linux PAM)");
        realm_combo.append ("pve", "pve (Proxmox VE)");
        var realm = config.get_string ("realm");
        realm_combo.active_id = realm != "" ? realm : "pam";
        grid.attach (realm_combo, 1, 2, 1, 1);

        grid.attach (caption ("Password"), 0, 3, 1, 1);
        password_entry = new Gtk.Entry ();
        password_entry.visibility = false;
        password_entry.input_purpose = Gtk.InputPurpose.PASSWORD;
        password_entry.activates_default = true;
        password_entry.hexpand = true;
        grid.attach (password_entry, 1, 3, 1, 1);

        grid.attach (caption ("TFA code"), 0, 4, 1, 1);
        otp_entry = new Gtk.Entry ();
        otp_entry.placeholder_text = "if TFA is enabled";
        otp_entry.activates_default = true;
        grid.attach (otp_entry, 1, 4, 1, 1);

        save_check = new Gtk.CheckButton.with_label ("Save connection");
        save_check.active = true;
        save_check.tooltip_text = "Reconnect on startup. The password is stored "
            + (Secrets.is_secure () ? "encrypted for your Windows account."
                                    : "obfuscated, not encrypted, in the settings file.");
        content.pack_start (save_check, false, false, 0);

        spinner = new Gtk.Spinner ();
        message = new Gtk.Label (null);
        message.xalign = 0;
        message.wrap = true;
        var row = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6);
        row.pack_start (spinner, false, false, 0);
        row.pack_start (message, true, true, 0);
        content.pack_start (row, false, false, 0);

        response.connect (on_response);
        Theme.decorate (this);
        show_all ();
        spinner.hide ();

        if (host_entry.text != "") {
            password_entry.grab_focus ();
        }
    }

    private static Gtk.Label caption (string text) {
        var label = new Gtk.Label (text);
        label.xalign = 1;
        label.get_style_context ().add_class ("dim");
        return label;
    }

    private Gtk.Entry entry_row (Gtk.Grid grid, int row, string label, string value, string placeholder = "") {
        grid.attach (caption (label), 0, row, 1, 1);
        var entry = new Gtk.Entry ();
        entry.text = value;
        entry.hexpand = true;
        entry.activates_default = true;
        if (placeholder != "") {
            entry.placeholder_text = placeholder;
        }
        grid.attach (entry, 1, row, 1, 1);
        return entry;
    }

    private void set_busy (bool value, string text = "") {
        busy = value;
        connect_button.sensitive = !value;
        foreach (Gtk.Widget widget in new Gtk.Widget[] { host_entry, user_entry, password_entry, otp_entry,
                                                          realm_combo, save_check }) {
            widget.sensitive = !value;
        }
        spinner.visible = value;
        if (value) {
            spinner.start ();
        } else {
            spinner.stop ();
        }
        set_message (text);
    }

    private void set_message (string text, bool error = false) {
        if (text == "") {
            message.set_text ("");
            return;
        }
        var escaped = Markup.escape_text (text);
        message.set_markup (error ? "<span foreground='#e01b24'>%s</span>".printf (escaped)
                                  : "<span alpha='70%%'>%s</span>".printf (escaped));
    }

    // -- flow --------------------------------------------------------------

    private void on_response (int response_id) {
        if (response_id != Gtk.ResponseType.OK || busy) {
            return;
        }
        Signal.stop_emission_by_name (this, "response");
        attempt ();
    }

    private void attempt () {
        var host_value = host_entry.text.strip ();
        if (host_value == "") {
            set_message ("Enter a server address.", true);
            host_entry.grab_focus ();
            return;
        }
        string host;
        uint16 port;
        split_host (host_value, out host, out port);
        var username = user_entry.text.strip ();
        var realm = realm_combo.active_id ?? "pam";
        var password = password_entry.text;
        var otp = otp_entry.text.strip ();
        var save = save_check.active;
        var pin = Certs.pinned (config, host, port);

        set_busy (true, "Connecting to %s...".printf (host));
        new Thread<bool> ("proxmox-login", () => {
            var attempt = new Connection (host, port, username, realm, "", save, pin);
            try {
                attempt.connect (password, otp != "" ? otp : null);
            } catch (ApiError e) {
                var detail = ApiErrorDetail.last ();
                if (e is ApiError.TWO_FACTOR) {
                    var partial = detail.partial_ticket;
                    Idle.add (() => { need_tfa (attempt, username, realm, partial); return false; });
                } else if (e is ApiError.CERT_MISMATCH || e is ApiError.CERT_UNTRUSTED) {
                    var cert = detail.cert;
                    var expected = detail.expected;
                    var mismatch = e is ApiError.CERT_MISMATCH;
                    Idle.add (() => {
                        need_trust (host, port, cert, mismatch, expected);
                        return false;
                    });
                } else {
                    var text = e.message;
                    Idle.add (() => { failed (text); return false; });
                }
                return true;
            }
            attempt.password = password;
            Idle.add (() => { succeeded (attempt); return false; });
            return true;
        });
    }

    private void need_tfa (Connection attempt, string username, string realm, string partial) {
        set_busy (false);
        var otp = otp_entry.text.strip ();
        if (otp == "") {
            set_message ("Two-factor code required.", true);
            otp_entry.grab_focus ();
            return;
        }
        // A code was given but the first attempt still asked for one: it has
        // to be posted against the partial ticket instead.
        set_busy (true, "Verifying code...");
        var password = password_entry.text;
        new Thread<bool> ("proxmox-login-tfa", () => {
            try {
                attempt.api.login_tfa (username, partial, otp, realm);
            } catch (ApiError e) {
                var text = e.message;
                Idle.add (() => { failed (text); return false; });
                return true;
            }
            attempt.state = ConnectionState.CONNECTED;
            attempt.password = password;
            Idle.add (() => { succeeded (attempt); return false; });
            return true;
        });
    }

    /* Asked on the main thread, and the whole attempt made again afterwards:
     * the connection that raised this never sent a credential. */
    private void need_trust (string host, uint16 port, CertInfo? cert, bool mismatch, string expected) {
        set_busy (false);
        if (cert == null || cert.sha256 == "") {
            set_message ("Could not read the certificate for %s.".printf (host), true);
            return;
        }
        if (!TrustCertificateDialog.ask (this, host, port, cert, mismatch, expected)) {
            set_message ("The certificate was not trusted, so nothing was sent.", true);
            return;
        }
        Certs.trust (config, host, port, cert);
        config.save ();
        attempt ();
    }

    private void failed (string text) {
        set_busy (false);
        set_message (text, true);
        password_entry.grab_focus ();
        password_entry.select_region (0, -1);
    }

    private void succeeded (Connection attempt) {
        connection = attempt;
        // The next dialog starts from the last-used values.
        config.set_string ("host", attempt.id);
        config.set_string ("username", attempt.username);
        config.set_string ("realm", attempt.realm);
        config.save ();
        set_busy (false);
        response (Gtk.ResponseType.APPLY);
    }

    /* Show the dialog; a connected Connection, or null. */
    public static Connection? run_login (Gtk.Window? parent, Config config) {
        var dialog = new LoginDialog (parent, config);
        Connection? result = null;
        while (true) {
            var answer = dialog.run ();
            if (answer == Gtk.ResponseType.APPLY) {
                result = dialog.connection;
                break;
            }
            if (answer == Gtk.ResponseType.CANCEL || answer == Gtk.ResponseType.DELETE_EVENT
                || answer == Gtk.ResponseType.NONE) {
                break;
            }
        }
        dialog.destroy ();
        return result;
    }
}

}
