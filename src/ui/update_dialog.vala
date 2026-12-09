/* Telling somebody there is a newer Proxima. */

namespace Proxima {

public class UpdateDialog : Gtk.Dialog {
    public const int DOWNLOAD = 1;
    public const int LATER = 2;

    /* Whether the user left automatic checks on, sent on any response. */
    public signal void setting_chosen (bool enabled);

    private Update.Release release;
    private Gtk.CheckButton remember;

    public UpdateDialog (Gtk.Window? parent, Update.Release release, string current_version) {
        Object (title: "Update Available", transient_for: parent, use_header_bar: 0);
        this.release = release;
        add_button ("Not Now", LATER);
        var download = add_button ("Download", DOWNLOAD);
        download.get_style_context ().add_class ("suggested-action");
        set_default_response (DOWNLOAD);
        set_default_size (560, 460);

        var content = get_content_area ();
        content.border_width = 12;
        content.spacing = 10;

        var heading = new Gtk.Label (null);
        heading.xalign = 0;
        heading.set_markup ("<b>%s</b>\n<small>You have %s</small>".printf (
            Markup.escape_text (release.name), Markup.escape_text (current_version)));
        content.pack_start (heading, false, false, 0);

        var notes = new Gtk.Label (Update.plain_notes (release.notes));
        notes.xalign = 0;
        notes.wrap = true;
        notes.selectable = true;
        notes.valign = Gtk.Align.START;
        var scroller = new Gtk.ScrolledWindow (null, null);
        scroller.set_policy (Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC);
        scroller.shadow_type = Gtk.ShadowType.IN;
        scroller.add (notes);
        content.pack_start (scroller, true, true, 0);

        remember = new Gtk.CheckButton.with_label ("Check for updates automatically");
        remember.active = true;
        remember.tooltip_text = "Also in Preferences -> Behaviour";
        content.pack_start (remember, false, false, 0);

        response.connect (on_response);
        Theme.decorate (this);
        show_all ();
    }

    private void on_response (int response_id) {
        setting_chosen (remember.active);
        var url = release.url;
        var parent = transient_for;
        destroy ();
        if (response_id == DOWNLOAD && url != "") {
            Desktop.open_uri (url, parent);
        }
    }
}

}
