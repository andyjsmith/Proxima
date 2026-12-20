/* Dialogs: a window with contents, a row of buttons and an answer, waited
 * for where it is asked. Also the system's own file choosers. */

namespace Proxima.Ui {

/* What a dialog's buttons answer. A dialog may have answers of its own, as
 * positive numbers. */
namespace Answer {
    public const int NONE = -1;      // gone without answering
    public const int OK = -5;
    public const int CANCEL = -6;
    public const int CLOSE = -7;
    public const int APPLY = -10;
    public const int DISMISSED = -4; // closed by its title bar or Escape
}

public class Dialog : Gtk.Window {
    /* A button was pressed, or the dialog is being closed. */
    public signal void response (int answer);

    /* Where the dialog's own widgets go. */
    private Gtk.Box contents = new Gtk.Box (Gtk.Orientation.VERTICAL, 0);
    private Gtk.Box buttons = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6);
    private HashTable<int, Gtk.Button> by_answer = new HashTable<int, Gtk.Button> (direct_hash, direct_equal);

    public Dialog.with_buttons (string title, Gtk.Window? parent, string? first = null, int first_answer = 0,
                                string? second = null, int second_answer = 0) {
        Object (title: title, transient_for: parent, modal: true);
        if (first != null) {
            add_button (first, first_answer);
        }
        if (second != null) {
            add_button (second, second_answer);
        }
    }

    construct {
        var root = new Gtk.Box (Gtk.Orientation.VERTICAL, 0);
        contents.vexpand = true;
        buttons.add_css_class ("dialog-buttons");
        buttons.halign = Gtk.Align.END;
        buttons.visible = false;
        root.append (contents);
        root.append (buttons);
        child = root;

        close_request.connect (() => {
            response (Answer.DISMISSED);
            return false;
        });
        notify["visible"].connect (() => leave_label (this));
        var keys = new Gtk.ShortcutController ();
        keys.add_shortcut (new Gtk.Shortcut (Gtk.ShortcutTrigger.parse_string ("Escape"),
                                             new Gtk.CallbackAction (() => {
            close ();
            return true;
        })));
        ((Gtk.Widget) this).add_controller (keys);
    }

    public Gtk.Box get_content_area () {
        return contents;
    }

    public Gtk.Button add_button (string label, int answer) {
        var button = new Gtk.Button.with_mnemonic (label);
        button.clicked.connect (() => response (answer));
        buttons.append (button);
        buttons.visible = true;
        by_answer.insert (answer, button);
        return button;
    }

    /* What Enter presses, from an entry or anywhere that has no use for it. */
    public void set_default_response (int answer) {
        set_default_widget (by_answer.lookup (answer));
    }
}

/* A question or a piece of news: a heading, and what there is to say. */
public class MessageDialog : Dialog {
    private Gtk.Box text = new Gtk.Box (Gtk.Orientation.VERTICAL, 8);

    public MessageDialog (Gtk.Window? parent, string heading, string detail, string? icon = null) {
        Object (title: "Proxima", transient_for: parent, modal: true, resizable: false);
        var row = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 14);
        border (row, 16);
        if (icon != null) {
            var image = new Gtk.Image.from_icon_name (icon);
            image.pixel_size = 32;
            image.valign = Gtk.Align.START;
            row.append (image);
        }
        var title = new Gtk.Label (heading);
        title.add_css_class ("message-heading");
        var body = new Gtk.Label (detail);
        foreach (var label in new Gtk.Label[] { title, body }) {
            label.xalign = 0;
            label.wrap = true;
            label.wrap_mode = Pango.WrapMode.WORD_CHAR;
            label.width_chars = 40;
            label.max_width_chars = 64;
            text.append (label);
        }
        // What went wrong is worth being able to copy.
        body.selectable = true;
        body.can_focus = false;
        body.visible = detail != "";
        row.append (text);
        get_content_area ().append (row);
    }

    /* Something to set along with the answer, under the text. */
    public void add_to_message (Gtk.Widget widget) {
        text.append (widget);
    }
}

/* GTK starts on the first thing that takes the keyboard. A label that can be
 * copied is one, and would come up with its text selected. */
private void leave_label (Gtk.Window window) {
    var focus = window.get_focus ();
    if (focus is Gtk.Label) {
        ((Gtk.Label) focus).select_region (0, 0);
        window.set_focus (null);
    }
}

/* Show a dialog and wait for its answer. */
public int run (Dialog dialog) {
    var loop = new MainLoop ();
    int answer = Answer.NONE;
    var answered = dialog.response.connect ((id) => {
        answer = id;
        loop.quit ();
    });
    var gone = ((Gtk.Widget) dialog).unrealize.connect (() => loop.quit ());
    dialog.modal = true;
    dialog.present ();
    loop.run ();
    dialog.disconnect (answered);
    dialog.disconnect (gone);
    return answer;
}

/* The same for a window with no answers, such as About. */
public void run_window (Gtk.Window window) {
    var loop = new MainLoop ();
    var gone = ((Gtk.Widget) window).unrealize.connect (() => loop.quit ());
    window.modal = true;
    window.present ();
    leave_label (window);
    loop.run ();
    window.disconnect (gone);
}

// -- files -------------------------------------------------------------------

/* The system's file choosers, each waited for. A path, or null if the
 * question was dismissed. */
namespace Files {
    private enum Kind { OPEN, SAVE, FOLDER }

    private async string? ask (Kind kind, Gtk.FileDialog dialog, Gtk.Window? parent) {
        File? file = null;
        try {
            switch (kind) {
            case Kind.OPEN: file = yield dialog.open (parent, null); break;
            case Kind.SAVE: file = yield dialog.save (parent, null); break;
            default: file = yield dialog.select_folder (parent, null); break;
            }
        } catch (Error e) {
            if (!(e is Gtk.DialogError)) {
                warning ("the file chooser failed: %s", e.message);
            }
        }
        return file != null ? file.get_path () : null;
    }

    private string? wait (Kind kind, Gtk.FileDialog dialog, Gtk.Window? parent) {
        var loop = new MainLoop ();
        string? path = null;
        ask.begin (kind, dialog, parent, (obj, result) => {
            path = ask.end (result);
            loop.quit ();
        });
        loop.run ();
        return path;
    }

    private Gtk.FileDialog dialog (string title, string accept, string? folder) {
        var dialog = new Gtk.FileDialog ();
        dialog.title = title;
        dialog.accept_label = accept;
        if (folder != null && FileUtils.test (folder, FileTest.IS_DIR)) {
            dialog.initial_folder = File.new_for_path (folder);
        }
        return dialog;
    }

    public string? open (Gtk.Window? parent, string title, string accept, string? folder = null,
                         Gtk.FileFilter[] filters = {}) {
        var chooser = dialog (title, accept, folder);
        offer (chooser, filters);
        return wait (Kind.OPEN, chooser, parent);
    }

    public string? save (Gtk.Window? parent, string title, string name, string? folder = null,
                         Gtk.FileFilter[] filters = {}) {
        var chooser = dialog (title, "Save", folder);
        chooser.initial_name = name;
        offer (chooser, filters);
        return wait (Kind.SAVE, chooser, parent);
    }

    public string? folder (Gtk.Window? parent, string title, string? current = null) {
        return wait (Kind.FOLDER, dialog (title, "Choose", current), parent);
    }

    private void offer (Gtk.FileDialog chooser, Gtk.FileFilter[] filters) {
        if (filters.length == 0) {
            return;
        }
        var list = new GLib.ListStore (typeof (Gtk.FileFilter));
        foreach (var filter in filters) {
            list.append (filter);
        }
        chooser.filters = list;
        chooser.default_filter = filters[0];
    }
}

/* A button naming a folder, which opens a chooser for another. */
public class FolderButton : Gtk.Button {
    public signal void chosen ();
    public string? path { get; private set; default = null; }

    public FolderButton (string heading) {
        choose (null);
        clicked.connect (() => {
            var picked = Files.folder (window_of (this), heading, path);
            if (picked != null) {
                choose (picked);
                chosen ();
            }
        });
    }

    public void choose (string? folder) {
        path = folder != "" ? folder : null;
        label = path != null ? Path.get_basename (path) : "(None)";
        tooltip_text = path;
    }
}

}
