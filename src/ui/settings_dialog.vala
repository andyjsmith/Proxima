/* Preferences.
 *
 * Everything applies live except the font backend and the decoder ranking,
 * which their libraries read once at startup; those say so. */

namespace Proxima {

public const int[] CONSOLE_SCALES = { 100, 125, 150, 175, 200 };

public class SettingsDialog : Ui.Dialog {
    private const Theme.Choice[] COLOR_MODES = {
        { "system", "Follow system" },
        { "light", "Light" },
        { "dark", "Dark" },
    };
    private const Theme.Choice[] TAB_TITLE_FORMATS = {
        { "name", "Name" },
        { "id", "ID" },
        { "both", "Name and ID" },
    };
    private const Theme.Choice[] TREE_NAME_FORMATS = {
        { "name", "Name first  -  webserver (101)" },
        { "id", "ID first  -  101 (webserver)" },
    };
    // In toolbar order; the wording names the consequence.
    private const Theme.Choice[] CONFIRM_ACTIONS = {
        { "confirm_stop", "Stop" },
        { "confirm_shutdown", "Shutdown" },
        { "confirm_reset", "Reset" },
        { "confirm_pause", "Pause" },
    };

    /* Emitted whenever a setting changes, so the window can apply it live. */
    public signal void setting_changed ();

    private Config config;
    private bool loading = true;
    private GenericArray<Gtk.Widget> theme_widgets = new GenericArray<Gtk.Widget> ();
    private Ui.Choice hint_combo;
    private bool hinting_ok;
    private HashTable<string, string> numeric = new HashTable<string, string> (str_hash, str_equal);

    public SettingsDialog (Gtk.Window? parent, Config config) {
        Object (title: "Preferences", transient_for: parent, modal: true);
        this.config = config;
        add_button ("Close", Ui.Answer.CLOSE);
        set_default_size (520, -1);

        var notebook = new Gtk.Notebook ();
        Ui.border (notebook, 8);
        notebook.append_page (appearance_page (), new Gtk.Label ("Appearance"));
        notebook.append_page (console_page (), new Gtk.Label ("Console"));
        notebook.append_page (behaviour_page (), new Gtk.Label ("Behaviour"));
        notebook.append_page (polling_page (), new Gtk.Label ("Polling"));
        Ui.pack (get_content_area (), notebook, true);

        loading = false;
        Theme.decorate (this);
        present ();
        response.connect (() => {
            config.save ();
            destroy ();
        });
    }

    // -- page builders ---------------------------------------------------

    private static Gtk.Grid page () {
        var grid = new Gtk.Grid ();
        grid.row_spacing = 8;
        grid.column_spacing = 12;
        Ui.border (grid, 12);
        return grid;
    }

    private static Gtk.Label heading (string text) {
        var label = new Gtk.Label (null);
        label.xalign = 0;
        label.set_markup ("<b>%s</b>".printf (Markup.escape_text (text)));
        label.margin_top = 6;
        return label;
    }

    private static Gtk.Label note (string text) {
        var label = new Gtk.Label (text);
        label.xalign = 0;
        label.wrap = true;
        // As narrow as it gets: GTK works out how tall a window must be from
        // its narrowest, and a window opens shorter than that otherwise.
        label.width_chars = int.min (text.char_count (), 60);
        label.add_css_class ("dim");
        return label;
    }

    /* `is_number` keeps a numeric setting numeric: a combo id is always a
     * string, and "150" in the settings file breaks the readers. */
    private Ui.Choice combo (Gtk.Grid grid, int row, string label, Theme.Choice[] choices, string key,
                                    string? tooltip = null, bool is_number = false) {
        grid.attach (Dialogs.key_label (label), 0, row, 1, 1);
        var widget = new Ui.Choice ();
        foreach (var choice in choices) {
            widget.append (choice.key, choice.label);
        }
        widget.active_id = config.get_string (key);
        if (widget.active_id == null) {
            widget.active = 0;
        }
        widget.hexpand = true;
        if (tooltip != null) {
            widget.tooltip_text = tooltip;
        }
        if (is_number) {
            numeric.insert (key, key);
        }
        widget.changed.connect (() => {
            if (loading || widget.active_id == null) {
                return;
            }
            if (numeric.contains (key)) {
                config.set_int (key, int64.parse (widget.active_id, 10));
            } else {
                config.set_string (key, widget.active_id);
            }
            setting_changed ();
        });
        grid.attach (widget, 1, row, 1, 1);
        return widget;
    }

    private Gtk.CheckButton check (Gtk.Grid grid, int row, string label, string key, string? tooltip = null) {
        var widget = new Gtk.CheckButton.with_label (label);
        widget.active = config.get_bool (key);
        if (tooltip != null) {
            widget.tooltip_text = tooltip;
        }
        widget.toggled.connect (() => {
            if (loading) {
                return;
            }
            config.set_bool (key, widget.active);
            if (key == "use_system_theme") {
                sync_theme_sensitivity ();
            }
            setting_changed ();
        });
        grid.attach (widget, 1, row, 1, 1);
        return widget;
    }

    private Gtk.SpinButton spin (Gtk.Grid grid, int row, string label, string key, double lower, double upper,
                                 string? tooltip = null) {
        grid.attach (Dialogs.key_label (label), 0, row, 1, 1);
        var value = config.get (key) != null ? (double) config.get_int (key) : lower;
        var adjustment = new Gtk.Adjustment (value, lower, upper, 1, 5, 0);
        var widget = new Gtk.SpinButton (adjustment, 1, 0);
        widget.hexpand = true;
        if (tooltip != null) {
            widget.tooltip_text = tooltip;
        }
        widget.value_changed.connect (() => {
            if (loading) {
                return;
            }
            config.set_int (key, (int64) widget.value);
            setting_changed ();
        });
        grid.attach (widget, 1, row, 1, 1);
        return widget;
    }

    /* Colours and text on one page: two headings say it without making
     * anybody look in a second place for the font. */
    private Gtk.Widget appearance_page () {
        var grid = page ();
        int row = 0;
        grid.attach (heading ("Window"), 0, row++, 2, 1);
        check (grid, row++, "Use the system theme", "use_system_theme",
               "Drop Proxima's custom GTK theme and use your desktop's theme. On non-linux platforms, "
               + "this will just fallback to the default Adwaita theme.");
        theme_widgets.add (combo (grid, row++, "Colours", COLOR_MODES, "color_mode",
                                  "Tracks the system light/dark setting"));
        check (grid, row++, "Draw the titlebar in the application", "use_header_bar",
               "Replaces the system titlebar with one GTK draws, so it matches the rest of the window. "
               + "Restart required.");
#if !WINDOWS
        check (grid, row++, "Hardware acceleration", "hardware_acceleration",
               "Draw with the GPU. Turn it off if windows or consoles are drawn wrongly. Restart required.");
#endif

        grid.attach (heading ("Text"), 0, row++, 2, 1);
        var backend = Theme.font_backend (out hinting_ok);
        theme_widgets.add (combo (grid, row++, "Font backend", Theme.FONT_BACKEND_CHOICES, "font_backend",
                                  "Restart required"));
        Theme.Choice[] fonts = {};
        foreach (unowned string name in Theme.FONT_CHOICES) {
            fonts += Theme.Choice () { key = name, label = name != "" ? name : "Theme default" };
        }
        theme_widgets.add (combo (grid, row++, "Interface font", fonts, "font_name"));
        theme_widgets.add (combo (grid, row++, "Antialiasing", Theme.ANTIALIAS_CHOICES, "antialias",
                                  "Grayscale avoids colour fringing"));
        hint_combo = combo (grid, row++, "Hinting", Theme.HINT_STYLE_CHOICES, "hint_style");
        theme_widgets.add (hint_combo);
        theme_widgets.add (check (grid, row++, "Hint metrics", "hint_metrics",
                                  "Snap glyph advances to whole pixels"));

        var status = new Gtk.Label (null);
        status.xalign = 0;
        status.wrap = true;
        if (hinting_ok) {
            status.add_css_class ("dim");
            status.label = "Backend: %s. Hinting active.".printf (backend);
        } else {
            status.set_markup ("<span foreground='#e0913a'>Backend: %s. Hinting ignored - select FreeType and restart.</span>"
                               .printf (Markup.escape_text (backend)));
            hint_combo.sensitive = false;
        }
        grid.attach (status, 0, row, 2, 1);
        sync_theme_sensitivity ();
        return grid;
    }

    private Gtk.Widget console_page () {
        var grid = page ();
        check (grid, 0, "Enable audio", "enable_audio", "SPICE audio playback");
        check (grid, 1, "Software video decoding only", "sw_decoders",
               "Demotes D3D/NVDEC/Vulkan decoders. Restart required.");
        check (grid, 2, "Auto-resize guest", "auto_resize", "SPICE only. Requires spice-vdagent.");
        check (grid, 3, "Scale console to fit", "scale_to_fit");
        Theme.Choice[] scales = {};
        foreach (var percent in CONSOLE_SCALES) {
            // Choice holds unowned strings, so these are interned for life.
            scales += Theme.Choice () {
                key = Quark.from_string (percent.to_string ()).to_string (),
                label = Quark.from_string ("%d%%".printf (percent)).to_string ()
            };
        }
        combo (grid, 4, "Display scaling", scales, "console_scale",
               "Draw the guest larger. On SPICE this asks the guest for proportionally fewer pixels, which is "
               + "what makes a console on a high-resolution screen keep up; on VNC it magnifies what the guest "
               + "sends, which the protocol gives no way to change.", true);
        check (grid, 5, "Always use VNC", "prefer_vnc", "Ignore SPICE even when available");
        check (grid, 6, "Ask when a USB device is plugged in", "usb_autoprompt",
               "Offer to hand the new device to the guest whose console is in front. SPICE only, and the VM "
               + "needs a SPICE USB port.");
        check (grid, 7, "Check for other SPICE clients", "spice_session_check",
               "QEMU serves one SPICE client at a time. Ask before opening, so connecting does not disconnect "
               + "somebody else without warning. Needs the VM.Monitor privilege.");
        return grid;
    }

    private Gtk.Widget behaviour_page () {
        var grid = page ();
        int row = 0;
        grid.attach (heading ("Ask before"), 0, row++, 2, 1);
        foreach (var action in CONFIRM_ACTIONS) {
            check (grid, row++, action.label, action.key);
        }
        grid.attach (note ("Acting on more than one guest at once always asks."), 1, row++, 1, 1);

        grid.attach (heading ("Startup"), 0, row++, 2, 1);
        check (grid, row++, "Automatically check for updates", "check_updates");
        check (grid, row++, "Restore the last session", "restore_session");

        grid.attach (heading ("Inventory tree"), 0, row++, 2, 1);
        Theme.Choice[] views = {};
        foreach (unowned string view in SidebarViews.ALL) {
            views += Theme.Choice () { key = view, label = Quark.from_string (SidebarViews.label (view)).to_string () };
        }
        combo (grid, row++, "Group guests by", views, "tree_view",
               "The same three shapes the button beside the search box cycles through.");
        combo (grid, row++, "Names", TREE_NAME_FORMATS, "tree_name_format");

        grid.attach (heading ("Names"), 0, row++, 2, 1);
        combo (grid, row++, "Console tabs", TAB_TITLE_FORMATS, "tab_title_format");
        check (grid, row, "Group templates at the bottom", "templates_last",
               "Templates sort together below the guests, in the same order as the guests themselves");
        return grid;
    }

    private Gtk.Widget polling_page () {
        var grid = page ();
        spin (grid, 0, "Inventory, at rest", "poll_idle_seconds", 1, 300,
              "How often guest status is polled when nothing is expected to change, in seconds");
        spin (grid, 1, "Inventory, while waiting", "poll_active_seconds", 1, 120,
              "How often it is polled while a change this window asked for has not been reported yet");
        spin (grid, 2, "Keep waiting for", "poll_active_for", 0, 300,
              "How long to keep watching closely after an action that leaves nothing else to wait for");
        spin (grid, 3, "Task list", "task_refresh_seconds", 1, 120,
              "How often the task pane refreshes while it is open");
        grid.attach (note ("The window moves between the two by itself. Start a guest, rename one, or reconnect "
                           + "a server and it watches closely until the cluster reports the change; with nothing "
                           + "outstanding it drops back to the resting interval, which is most of the time."),
                     0, 4, 2, 1);
        return grid;
    }

    /* Grey out what the desktop has taken over. The values are kept and come
     * back when the system theme is switched off again. */
    private void sync_theme_sensitivity () {
        var native = config.get_bool ("use_system_theme");
        theme_widgets.foreach ((widget) => widget.sensitive = !native);
        // Hinting the running backend ignores stays grey regardless.
        if (!native && !hinting_ok) {
            hint_combo.sensitive = false;
        }
    }
}

}
