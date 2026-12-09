/* Theming: the compact stylesheet, light/dark, font rendering, and the
 * native titlebar.
 *
 * The GTK theme itself is not a choice. Adwaita is what the compact
 * stylesheet is written against, what the symbolic icons are drawn for, and
 * the only one a packaged build carries -- so it is pinned rather than
 * inherited from the desktop. Light and dark remain a choice; both are
 * Adwaita. With use_system_theme set, everything here is undone instead and
 * the desktop is left in charge. */

namespace Proxima.Theme {

public const string THEME_NAME = "Adwaita";

// Tree row padding comes from cell renderer padding, not CSS, so it does
// not come back on its own when the stylesheet is dropped.
public const int COMPACT_ROW_YPAD = 1;
public const int NATIVE_ROW_YPAD = 2;

private const string COMPACT_CSS = """
* { font-size: 12px; }

button            { min-height: 0; min-width: 0; padding: 3px 10px; }
entry             { min-height: 0; padding: 3px 6px; }
combobox button   { padding: 2px 6px; }

notebook > header                     { min-height: 0; padding: 0; }
notebook > header > tabs > tab        { min-height: 0; padding: 4px 12px; }

headerbar         { min-height: 34px; padding: 0 4px; }
headerbar button  { min-height: 24px; }

headerbar menubar            { background: none; border: none; padding: 0; }
headerbar menubar > menuitem { padding: 4px 9px; border-radius: 4px; }
headerbar menubar > menuitem:hover {
    background-color: alpha(currentColor, 0.12);
}

toolbar           { padding: 2px; }
statusbar         { min-height: 0; padding: 0; }
menuitem          { min-height: 0; padding: 3px 8px; }

paned > separator { min-width: 1px; min-height: 1px; }
scrollbar slider  { min-width: 9px; min-height: 9px; }

.statusbar-box {
    padding: 1px 6px;
    border-top: 1px solid alpha(currentColor, 0.15);
}
.statusbar-box label  { padding: 0; margin: 0; }
.statusbar-box image  { margin: 0; }

.status-toggle {
    padding: 0 2px;
    margin: 0;
    min-height: 16px;
    min-width: 16px;
    border: none;
    background: none;
    box-shadow: none;
}
.status-toggle:hover {
    background: alpha(currentColor, 0.12);
    border-radius: 3px;
}

.pane-header {
    padding: 1px 2px 1px 8px;
    border-top: 1px solid alpha(currentColor, 0.15);
    border-bottom: 1px solid alpha(currentColor, 0.10);
}
.pane-header button { padding: 0 4px; min-height: 18px; min-width: 18px; }

.console-status {
    background-color: rgba(28, 31, 36, 0.92);
    border: 1px solid rgba(255, 255, 255, 0.14);
    border-radius: 8px;
    padding: 20px 28px;
    color: #ffffff;
}
.console-status label       { color: #ffffff; }
.console-status-title       { font-size: 15px; }
.console-status button      { padding: 4px 14px; }

.fullscreen-bar {
    background-color: rgba(28, 31, 36, 0.94);
    border: 1px solid rgba(255, 255, 255, 0.14);
    border-top: none;
    border-radius: 0 0 6px 6px;
    padding: 2px 6px;
    color: #ffffff;
}
.fullscreen-bar label            { color: #ffffff; }
.fullscreen-bar button           { color: #ffffff; padding: 2px 8px; }
.fullscreen-bar button:disabled,
.fullscreen-bar button:disabled image,
.fullscreen-bar button:disabled label { color: rgba(255, 255, 255, 0.32); }
.fullscreen-bar button:hover     { background-color: rgba(255,255,255,0.16); }
.fullscreen-bar button:checked   { background-color: rgba(255,255,255,0.28); }
.fullscreen-bar separator        { background-color: rgba(255,255,255,0.24); }

.dim             { opacity: 0.7; }
.mono             { font-family: "JetBrains Mono", "Cascadia Mono",
                                 "Consolas", monospace; }
.status-running   { color: #26a269; }
.status-stopped   { opacity: 0.6; }
.status-paused    { color: #c88800; }
.status-error     { color: #e01b24; }

.tab-close        { padding: 0; min-height: 16px; min-width: 16px; }

.toolbar-menus menubar,
.toolbar-menus menubar > menuitem {
    background: transparent;
    border: none;
    box-shadow: none;
}
.toolbar-menus menubar { padding: 0; margin: 0; }

.labelled-icon image { margin-right: 6px; }

.meter trough,
.meter progress { min-height: 9px; border-radius: 4px; }

.summary-key      { opacity: 0.7; }
.summary-value    { font-family: "JetBrains Mono", "Cascadia Mono",
                                 "Consolas", monospace; }
""";

private const string DARK_CSS = """
.status-running { color: #57e389; }
.status-paused  { color: #f8e45c; }
.status-error   { color: #ff7b63; }
""";

public string build_css (bool dark) {
    return COMPACT_CSS + (dark ? DARK_CSS : "");
}

// -- state ---------------------------------------------------------------

private Gtk.CssProvider[] providers = null;
private bool dark_now = false;
private bool system_now = false;
private bool remembered = false;
// What GTK had before anything here touched it, so "use the system theme"
// can put it back rather than guess.
private string original_theme;
private bool original_prefer_dark;

private void remember (Gtk.Settings settings) {
    if (remembered) {
        return;
    }
    remembered = true;
    settings.get ("gtk-theme-name", out original_theme,
                  "gtk-application-prefer-dark-theme", out original_prefer_dark);
}

public int current_row_ypad () {
    return system_now ? NATIVE_ROW_YPAD : COMPACT_ROW_YPAD;
}

public bool system_theme_active () {
    return system_now;
}

public bool current_dark () {
    return dark_now;
}

// -- system dark mode ----------------------------------------------------

/* The portal's org.freedesktop.appearance color-scheme: 1 is prefer dark. */
private int portal_dark () {
#if WINDOWS
    return -1;
#else
    try {
        var bus = Bus.get_sync (BusType.SESSION);
        var reply = bus.call_sync ("org.freedesktop.portal.Desktop", "/org/freedesktop/portal/desktop",
                                   "org.freedesktop.portal.Settings", "Read",
                                   new Variant ("(ss)", "org.freedesktop.appearance", "color-scheme"),
                                   null, DBusCallFlags.NONE, 1000);
        var value = reply.get_child_value (0);
        // Nested variants, depending on the portal version.
        while (value.is_of_type (VariantType.VARIANT)) {
            value = value.get_variant ();
        }
        if (value.is_of_type (VariantType.UINT32)) {
            return value.get_uint32 () == 1 ? 1 : 0;
        }
    } catch (Error e) {
    }
    return -1;
#endif
}

private int gsettings_dark () {
    var source = SettingsSchemaSource.get_default ();
    if (source == null) {
        return -1;
    }
    var schema = source.lookup ("org.gnome.desktop.interface", true);
    if (schema == null) {
        return -1;
    }
    var settings = new GLib.Settings ("org.gnome.desktop.interface");
    if (schema.has_key ("color-scheme")) {
        var scheme = settings.get_string ("color-scheme");
        if (scheme == "prefer-dark") {
            return 1;
        }
        if (scheme == "prefer-light") {
            return 0;
        }
    }
    if (schema.has_key ("gtk-theme")) {
        return settings.get_string ("gtk-theme").down ().has_suffix ("-dark") ? 1 : 0;
    }
    return -1;
}

private int environment_dark () {
    var value = (Environment.get_variable ("GTK_THEME") ?? "").down ();
    return (":dark" in value || value.has_suffix ("-dark")) ? 1 : -1;
}

/* 1, 0, or -1 when the platform will not say. Windows first: the registry
 * value File Explorer reads, which updates the instant it is flipped. */
public int system_prefers_dark () {
    var answer = Platform.windows_prefers_dark ();
    if (answer < 0) {
        answer = portal_dark ();
    }
    if (answer < 0) {
        answer = gsettings_dark ();
    }
    if (answer < 0) {
        answer = environment_dark ();
    }
    return answer;
}

/* The 'system' / 'light' / 'dark' setting as a boolean. */
public bool resolve_dark (string color_mode) {
    if (color_mode == "dark") {
        return true;
    }
    if (color_mode == "light") {
        return false;
    }
    return system_prefers_dark () == 1;
}

/* Calls back whenever the system preference flips. Polled: one registry
 * read every few seconds, and no dependence on a D-Bus main loop that may
 * not exist on Windows. */
public class DarkModeWatcher : Object {
    public signal void changed (bool dark);
    private int state;
    private uint source;

    public DarkModeWatcher (uint interval = 5) {
        state = system_prefers_dark ();
        source = Timeout.add_seconds (interval, () => {
            var current = system_prefers_dark ();
            if (current >= 0 && current != state) {
                state = current;
                changed (current == 1);
            }
            return Source.CONTINUE;
        });
    }

    public void stop () {
        if (source != 0) {
            Source.remove (source);
            source = 0;
        }
    }
}

// -- windows -------------------------------------------------------------

/* Stop a window from washing out when it loses focus.
 *
 * GTK3 sets BACKDROP on an inactive toplevel and propagates it to every
 * child. Clearing the flag, rather than restyling the state, keeps every
 * theme rule keyed on :backdrop from matching -- including the disabled
 * styling of insensitive widgets, which CSS could not have left alone.
 *
 * The clearing waits for an idle: GTK emits state-flags-changed before it
 * has finished walking the children, and clearing from inside the handler
 * leaves the children in backdrop for good. The idle runs above redraw
 * priority so the dimmed frame is never painted. */
private delegate void Thunk ();

public void keep_active (Gtk.Window window) {
    var queued = false;
    var dead = false;

    Thunk check = () => {
        if (queued || dead) {
            return;
        }
        queued = true;
        Idle.add (() => {
            queued = false;
            if (!dead && !system_now && (window.get_state_flags () & Gtk.StateFlags.BACKDROP) != 0) {
                window.unset_state_flags (Gtk.StateFlags.BACKDROP);
            }
            return Source.REMOVE;
        }, Priority.HIGH_IDLE);
    };
    window.state_flags_changed.connect (() => check ());
    window.notify["is-active"].connect (() => check ());
    window.destroy.connect (() => { dead = true; });
    check ();
}

/* Match a window's native titlebar to the theme, and keep it active. Every
 * dialog is its own toplevel, so each one is decorated as it is made. */
public Gtk.Window decorate (Gtk.Window window) {
    keep_active (window);
    if (window.get_realized ()) {
        Platform.dark_titlebar (window, dark_now);
    } else {
        window.realize.connect (() => Platform.dark_titlebar (window, dark_now));
    }
    return window;
}

public void decorate_all () {
    foreach (var window in Gtk.Window.list_toplevels ()) {
        if (window.get_realized ()) {
            Platform.dark_titlebar (window, dark_now);
        }
    }
}

// -- fonts ---------------------------------------------------------------

public struct Choice {
    public unowned string key;
    public unowned string label;
}

public const Choice[] ANTIALIAS_CHOICES = {
    { "grayscale", "Grayscale (fixes colour fringing)" },
    { "subpixel", "Subpixel / ClearType" },
    { "none", "None (aliased)" },
    { "default", "System default" },
};

public const Choice[] HINT_STYLE_CHOICES = {
    { "slight", "Slight (soft, shape-accurate)" },
    { "full", "Full (crisp, Windows-like)" },
    { "medium", "Medium" },
    { "none", "None" },
};

public const Choice[] FONT_BACKEND_CHOICES = {
    { "fontconfig", "FreeType (hinting works)" },
    { "win32", "GDI (Windows, hinting ignored)" },
    { "default", "Platform default" },
};

public const string[] FONT_CHOICES = {
    "", "Segoe UI 9", "Segoe UI 10", "Inter 10", "Noto Sans 10", "Cantarell 11", "DejaVu Sans 10", "Tahoma 9",
};

private Cairo.Antialias cairo_antialias (string name) {
    switch (name) {
    case "subpixel": return Cairo.Antialias.SUBPIXEL;
    case "none": return Cairo.Antialias.NONE;
    case "default": return Cairo.Antialias.DEFAULT;
    default: return Cairo.Antialias.GRAY;
    }
}

private Cairo.HintStyle cairo_hint_style (string name) {
    switch (name) {
    case "full": return Cairo.HintStyle.FULL;
    case "medium": return Cairo.HintStyle.MEDIUM;
    case "none": return Cairo.HintStyle.NONE;
    default: return Cairo.HintStyle.SLIGHT;
    }
}

/* Which cairo font backend Pango is using, and whether hinting works: only
 * FreeType honours cairo's hint styles. */
public string font_backend (out bool hinting_supported) {
    var fontmap = (Pango.CairoFontMap) Pango.CairoFontMap.get_default ();
    string name;
    switch (fontmap.get_font_type ()) {
    case Cairo.FontType.TOY: name = "toy"; break;
    case Cairo.FontType.FT: name = "freetype"; break;
    case Cairo.FontType.WIN32: name = "win32"; break;
    case Cairo.FontType.QUARTZ: name = "quartz"; break;
    case Cairo.FontType.USER: name = "user"; break;
    default: name = "type-%d".printf ((int) fontmap.get_font_type ()); break;
    }
    hinting_supported = name == "freetype";
    return name;
}

private bool fonts_remembered = false;
private int original_antialias;
private string original_rgba;
private int original_hinting;
private string original_hintstyle;
private string original_font;

private void remember_fonts (Gtk.Settings settings) {
    if (fonts_remembered) {
        return;
    }
    fonts_remembered = true;
    settings.get ("gtk-xft-antialias", out original_antialias, "gtk-xft-rgba", out original_rgba,
                  "gtk-xft-hinting", out original_hinting, "gtk-xft-hintstyle", out original_hintstyle,
                  "gtk-font-name", out original_font);
}

/* Push new font options into every widget's PangoContext: existing widgets
 * otherwise keep the old one and nothing visibly changes. */
public void refresh_pango (Gtk.Widget widget, Cairo.FontOptions? options) {
    var context = widget.get_pango_context ();
    if (context != null) {
        Pango.cairo_context_set_font_options (context, options);
        context.changed ();
    }
    if (widget is Gtk.Label) {
        var layout = ((Gtk.Label) widget).get_layout ();
        if (layout != null) {
            layout.context_changed ();
        }
    }
    if (widget is Gtk.Container) {
        foreach (var child in ((Gtk.Container) widget).get_children ()) {
            refresh_pango (child, options);
        }
    }
    widget.queue_resize ();
    widget.queue_draw ();
}

/* Order matters: GTK regenerates the screen's font options whenever a
 * gtk-xft-* property changes, so those go first and the screen's own
 * options last, where nothing overwrites them. On Windows GTK ignores the
 * xft settings and forces subpixel on; the screen options are what work. */
public void apply_font_options (Gdk.Screen screen, Config config, Gtk.Widget? root) {
    var settings = Gtk.Settings.get_default ();
    remember_fonts (settings);
    var antialias = config.get_string ("antialias");
    var hint_style = config.get_string ("hint_style");
    if (antialias == "") {
        antialias = "grayscale";
    }
    if (hint_style == "") {
        hint_style = "slight";
    }

    settings.set ("gtk-xft-antialias", antialias == "none" ? 0 : 1,
                  "gtk-xft-rgba", antialias == "subpixel" ? "rgb" : "none",
                  "gtk-xft-hinting", hint_style == "none" ? 0 : 1,
                  "gtk-xft-hintstyle", "hint" + hint_style);
    var font = config.get_string ("font_name");
    if (font != "") {
        settings.set ("gtk-font-name", font);
    }

    var options = new Cairo.FontOptions ();
    options.set_antialias (cairo_antialias (antialias));
    options.set_hint_style (cairo_hint_style (hint_style));
    options.set_hint_metrics (config.get_bool ("hint_metrics") ? Cairo.HintMetrics.ON : Cairo.HintMetrics.OFF);
    options.set_subpixel_order (Cairo.SubpixelOrder.RGB);
    screen.set_font_options (options);

    settings.set ("gtk-fontconfig-timestamp", (uint) (get_real_time () / 1000000));
    if (root != null) {
        refresh_pango (root, options);
    }
}

/* The mirror of apply_font_options: undone rather than skipped, since the
 * settings are global to the process. */
public void restore_font_options (Gdk.Screen screen, Gtk.Widget? root) {
    var settings = Gtk.Settings.get_default ();
    remember_fonts (settings);
    settings.set ("gtk-xft-antialias", original_antialias, "gtk-xft-rgba", original_rgba,
                  "gtk-xft-hinting", original_hinting, "gtk-xft-hintstyle", original_hintstyle,
                  "gtk-font-name", original_font);
    screen.set_font_options (null);
    settings.set ("gtk-fontconfig-timestamp", (uint) (get_real_time () / 1000000));
    if (root != null) {
        refresh_pango (root, null);
    }
}

// -- apply ---------------------------------------------------------------

/* The stylesheet, font rendering and titlebar in one pass. Returns whether
 * the result is dark, for anything that draws its own colours. Re-run on
 * every settings change, so it undoes as well as does. */
public bool apply (Config config, Gtk.Widget? root = null) {
    var screen = Gdk.Screen.get_default ();
    var settings = Gtk.Settings.get_default ();
    remember (settings);

    system_now = config.get_bool ("use_system_theme");
    if (system_now) {
        dark_now = system_prefers_dark () == 1;
    } else {
        var mode = config.get_string ("color_mode");
        dark_now = resolve_dark (mode == "" ? "system" : mode);
    }

    if (providers != null) {
        foreach (var existing in providers) {
            Gtk.StyleContext.remove_provider_for_screen (screen, existing);
        }
    }
    providers = {};

    if (system_now) {
        settings.set ("gtk-theme-name", original_theme,
                      "gtk-application-prefer-dark-theme", original_prefer_dark);
        restore_font_options (screen, root);
    } else {
        settings.set ("gtk-theme-name", THEME_NAME, "gtk-application-prefer-dark-theme", dark_now);
        var provider = new Gtk.CssProvider ();
        try {
            provider.load_from_data (build_css (dark_now));
            Gtk.StyleContext.add_provider_for_screen (screen, provider, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION);
            providers += provider;
        } catch (Error e) {
            warning ("compact CSS not applied: %s", e.message);
        }
        apply_font_options (screen, config, root);
    }

    decorate_all ();
    return dark_now;
}

}
