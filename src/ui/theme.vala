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

// What GTK 4 calls its own theme, which is Adwaita.
public const string THEME_NAME = "Default";

private const string COMPACT_CSS = """
* { font-size: 12px; }

button            { min-height: 0; min-width: 0; padding: 3px 10px; }
/* GTK's dark theme marks these with a shade nobody can see. Laid over the
 * background, so one that is pressed in still looks it. */
button.flat:hover { background-image: image(alpha(currentColor, 0.12)); }
entry             { min-height: 0; padding: 3px 6px; }
dropdown > button { padding: 3px 8px; }
dropdown > popover.menu listview > row { min-height: 0; padding: 4px 8px; }
popover.menu listview { background: none; }
popover.menu listview > row { min-height: 0; padding: 4px 8px; border-radius: 4px; }
spinbutton        { min-height: 0; }
spinbutton > text { min-height: 0; padding: 3px 6px; }
spinbutton > button { min-height: 0; padding: 2px 8px; }

notebook > header                     { min-height: 0; padding: 0; }
notebook > header > tabs              { min-height: 4px; }
notebook > header > tabs > tab        { min-height: 0; padding: 4px 12px; }

.dialog-buttons                       { padding: 4px 8px 8px 8px; }
.dialog-buttons > button              { min-width: 60px; }
.message-heading                      { font-size: 14px; font-weight: bold; }
.notice                               { padding: 6px 10px; margin-bottom: 6px; border-radius: 6px;
                                        background-color: alpha(@theme_selected_bg_color, 0.25); }

columnview > header > button          { min-height: 0; padding: 3px 8px; }
columnview.data-table > listview > row > cell { min-height: 0; padding: 3px 8px; }
columnview.data-table checkbutton     { min-height: 0; padding: 0; }
.sidebar-tree > row                   { min-height: 0; padding: 1px 4px; }
.sidebar-tree > row:selected,
columnview.data-table > listview > row:selected { background-color: @theme_selected_bg_color;
                                        color: @theme_selected_fg_color; }
columnview.data-table > listview > row:selected progressbar { color: inherit; }
columnview.data-table > listview > row:selected progressbar > trough { background-color: alpha(currentColor, 0.3); }
columnview.data-table > listview > row:selected progressbar > trough > progress { background-color: currentColor;
                                        border-color: currentColor; }
treeexpander > indent                 { min-width: 16px; }
.sidebar-tree entry.rename            { min-height: 0; padding: 0 4px; }

.table-bar                            { min-width: 130px; }
.table-bar > text                     { font-size: 11px; }

headerbar         { min-height: 34px; padding: 0 4px; }
headerbar button  { min-height: 24px; }

menubar           { background: none; border: none; padding: 0; box-shadow: none; }
menubar > item    { min-height: 0; padding: 4px 9px; border-radius: 4px; }
menubar > item:selected { background-color: alpha(currentColor, 0.12); color: inherit; }

popover.menu > contents            { padding: 4px; }
popover.menu modelbutton           { min-height: 0; min-width: 0; padding: 4px 8px; border-radius: 4px;
                                     font-weight: normal; }
popover.menu modelbutton:disabled  { opacity: 0.5; }
popover.menu separator             { margin: 3px 0; }

.proxima-toolbar                   { padding: 2px; }
.proxima-toolbar button            { padding: 4px 7px; }
.proxima-toolbar menubutton.narrow > button { padding: 4px 1px; min-width: 14px; }
.proxima-toolbar > separator       { margin: 3px 4px; }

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
.console-status button label { color: inherit; }

/* Full screen is the whole screen, or the guest is asked for 2 pixels less. */
window.fullscreen notebook.frame { border: none; }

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

.labelled-icon image { margin-right: 6px; }

.meter trough,
.meter progress { min-height: 9px; border-radius: 4px; }

.summary-key      { opacity: 0.7; }
.summary-value    { font-family: "JetBrains Mono", "Cascadia Mono",
                                 "Consolas", monospace; }
""";

/* What a theme has no word for, so it is there whichever is in charge. */
private const string OWN_CSS = """
.drag-label { padding: 3px 8px; color: @theme_selected_fg_color; background-color: @theme_selected_bg_color; }
.sidebar-tree > row.drop-here { background-color: alpha(@theme_selected_bg_color, 0.45); }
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
 * GTK sets BACKDROP on an inactive window and passes it on to every child.
 * Clearing the flag, rather than restyling the state, keeps every theme
 * rule keyed on :backdrop from matching -- including the disabled styling
 * of insensitive widgets, which CSS could not have left alone.
 *
 * The clearing waits for an idle above redraw priority: GTK may still be
 * walking the children when it says the state changed, and the dimmed frame
 * must never be painted. */
private delegate void Thunk ();

public void keep_active (Gtk.Window window) {
    Platform.follow_maximized (window);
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
    Ui.on_closed (window, () => { dead = true; });
    check ();
}

/* Match a window's native titlebar to the theme, and keep it active. Every
 * dialog is its own toplevel, so each one is decorated as it is made. */
public Gtk.Window decorate (Gtk.Window window) {
    keep_active (window);
    if (window.get_realized ()) {
        Platform.dark_titlebar (window, dark_now);
    } else {
        ((Gtk.Widget) window).realize.connect (() => Platform.dark_titlebar (window, dark_now));
    }
    return window;
}

public void decorate_all () {
    var all = Gtk.Window.get_toplevels ();
    for (uint i = 0; i < all.get_n_items (); i++) {
        var window = (Gtk.Window) all.get_item (i);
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
    { "win32", "DirectWrite (Windows, hinting ignored)" },
    { "default", "Platform default" },
};

public const string[] FONT_CHOICES = {
    "", "Segoe UI 9", "Segoe UI 10", "Inter 10", "Noto Sans 10", "Cantarell 11", "DejaVu Sans 10", "Tahoma 9",
};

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

/* How text is drawn, through GTK's own settings. MANUAL is what makes it
 * look at them: left to itself it decides from the screen's resolution.
 * Subpixel (ClearType) rendering is gone from GTK 4, so a stored wish for it
 * means grayscale. */
public void apply_font_options (Config config) {
    var settings = Gtk.Settings.get_default ();
    remember_fonts (settings);
    var hint_style = config.get_string ("hint_style");
    if (hint_style == "") {
        hint_style = "slight";
    }
    if (settings.get_class ().find_property ("gtk-font-rendering") != null) {
        settings.set ("gtk-font-rendering", 1);
    }
    settings.set ("gtk-xft-antialias", config.get_string ("antialias") == "none" ? 0 : 1,
                  "gtk-xft-rgba", "none",
                  "gtk-xft-hinting", hint_style == "none" ? 0 : 1,
                  "gtk-xft-hintstyle", "hint" + hint_style,
                  "gtk-hint-font-metrics", config.get_bool ("hint_metrics"));
    var font = config.get_string ("font_name");
    settings.set ("gtk-font-name", font != "" ? font : original_font);
}

/* The mirror of apply_font_options: undone rather than skipped, since the
 * settings are global to the process. */
public void restore_font_options () {
    var settings = Gtk.Settings.get_default ();
    remember_fonts (settings);
    if (settings.get_class ().find_property ("gtk-font-rendering") != null) {
        settings.set ("gtk-font-rendering", 0);
    }
    settings.set ("gtk-xft-antialias", original_antialias, "gtk-xft-rgba", original_rgba,
                  "gtk-xft-hinting", original_hinting, "gtk-xft-hintstyle", original_hintstyle,
                  "gtk-hint-font-metrics", false, "gtk-font-name", original_font);
}

// -- apply ---------------------------------------------------------------

/* The stylesheet, font rendering and titlebar in one pass. Returns whether
 * the result is dark, for anything that draws its own colours. Re-run on
 * every settings change, so it undoes as well as does. */
public bool apply (Config config) {
    var display = Gdk.Display.get_default ();
    var settings = Gtk.Settings.get_default ();
    remember (settings);

    system_now = config.get_bool ("use_system_theme");
    if (system_now) {
        dark_now = system_prefers_dark () == 1 || original_prefer_dark;
    } else {
        var mode = config.get_string ("color_mode");
        dark_now = resolve_dark (mode == "" ? "system" : mode);
    }

    if (providers != null) {
        foreach (var existing in providers) {
            Platform.remove_style (display, existing);
        }
    }
    providers = {};

    if (system_now) {
        settings.set ("gtk-theme-name", original_theme,
                      "gtk-application-prefer-dark-theme", dark_now);
        restore_font_options ();
    } else {
        settings.set ("gtk-theme-name", THEME_NAME, "gtk-application-prefer-dark-theme", dark_now);
        var provider = new Gtk.CssProvider ();
        provider.load_from_string (build_css (dark_now));
        Platform.add_style (display, provider, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION);
        providers += provider;
        apply_font_options (config);
    }
    var own = new Gtk.CssProvider ();
    own.load_from_string (OWN_CSS + Icons.build_css (dark_now));
    Platform.add_style (display, own, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION);
    providers += own;

    decorate_all ();
    return dark_now;
}

}
