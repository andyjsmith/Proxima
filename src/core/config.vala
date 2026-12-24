/* Persistent settings.
 *
 * The same settings.json, in the same place, as Proxima 1.x: the two
 * share it while the port is underway, so a setting changed in one is there
 * in the other.
 *
 * Loaded before GTK initialises, because a couple of the values it holds
 * (the Pango backend in particular) only take effect if they are pushed into
 * the environment first. See apply_environment().
 */

namespace Proxima {

/* Bumped when a stored setting needs rewriting rather than merely defaulting. */
public const int CONFIG_VERSION = 1;

/* Every setting and its default. Only keys named here are accepted from the
 * file: a stale config should never smuggle in surprises.
 *
 * What each one is for:
 *
 *   trusted_certs     host:port -> the certificate approved for it. There is
 *                     no "do not check": see api/certs.vala.
 *   save_credentials  the ticket only; never the password.
 *   color_mode        "system" | "light" | "dark", all of them Adwaita.
 *   use_system_theme  hand the interface back to the desktop: its theme, its
 *                     fonts, none of our stylesheet. Off by default because
 *                     the compact stylesheet is what makes a datacenter fit
 *                     down one side of the window.
 *   use_header_bar    draw the titlebar ourselves. Read once at startup; GTK
 *                     will not swap decorations on a window already shown.
 *   font_backend      FreeType ("fontconfig") is the default because it is the
 *                     only backend that honours cairo hint styles. Needs a
 *                     restart.
 *   console_scale     how large a guest pixel is drawn, in percent. On a HiDPI
 *                     screen 200 stops spice-gtk asking the guest for twice
 *                     the pixels the window shows.
 *   prefer_vnc        force VNC even where SPICE is available.
 *   slip_port         the UDP port of the nodes' Slipstream service.
 *   fullscreen_all_monitors
 *                     a guest display on every monitor in full screen. Off:
 *                     it changes the guest's own desktop layout.
 *   spice_session_check
 *                     ask QEMU whether anyone is already watching before
 *                     opening SPICE, which serves one client at a time.
 *   usb_autoprompt    offer a USB device to the guest when it is plugged in.
 *   confirm_*         which power actions stop to ask first.
 *   check_updates     ask GitHub for the latest release after startup.
 *   restore_session   reopen last session's consoles and tree expansion.
 *   templates_last    templates sit together at the foot of each group.
 *   window_*          the unmaximised size, kept apart from the maximised flag.
 *   poll_*            two cadences: idle watching, and waiting on a change
 *                     somebody asked for. poll_active_for is how long the
 *                     faster one outlives an action with nothing left to watch.
 *   guest_prefs       per-guest console settings, "<node>/<kind>/<vmid>".
 *   connections       saved servers. Passwords go through Secrets.encode().
 *   tree_view         "node" | "folder" | "tag".
 */
private const string DEFAULTS_JSON = """{
  "config_version": 1,
  "host": "",
  "username": "root",
  "realm": "pam",
  "trusted_certs": {},
  "save_credentials": false,
  "color_mode": "system",
  "use_system_theme": false,
  "use_header_bar": false,
  "hardware_acceleration": true,
  "font_backend": "fontconfig",
  "font_name": "",
  "antialias": "grayscale",
  "hint_style": "slight",
  "hint_metrics": false,
  "enable_audio": true,
  "sw_decoders": false,
  "auto_resize": true,
  "scale_to_fit": false,
  "console_scale": 100,
  "prefer_vnc": false,
  "slip_port": 47800,
  "fullscreen_all_monitors": false,
  "spice_session_check": true,
  "usb_autoprompt": true,
  "confirm_stop": true,
  "confirm_shutdown": true,
  "confirm_reset": true,
  "confirm_pause": false,
  "check_updates": true,
  "restore_session": true,
  "session_consoles": [],
  "session_expanded": [],
  "tab_title_format": "name",
  "tree_name_format": "name",
  "templates_last": true,
  "window_width": 1280,
  "window_height": 800,
  "window_maximized": false,
  "sidebar_width": 280,
  "sidebar_visible": true,
  "poll_idle_seconds": 6,
  "poll_active_seconds": 2,
  "poll_active_for": 15,
  "task_refresh_seconds": 5,
  "guest_prefs": {},
  "connections": [],
  "tree_view": "node"
}""";

/* Per-guest values that belong to this computer rather than to the guest,
 * stored inside guest_prefs. A shared folder path names a directory on this
 * machine; on another one it is a different directory or nothing at all.
 * Read-only unless somebody says otherwise. */
private const string LOCAL_VALUE_DEFAULTS_JSON = """{
  "shared_folder": "",
  "shared_folder_ro": true
}""";

/* Per-guest switches about hardware you are sitting in front of. The
 * microphone and the smartcard reader default off: this machine listening to
 * the room, or presenting somebody's identity, is not something anybody
 * should get by not having thought about it. "enabled"/"disabled" so they
 * read the same as the server-side settings kept in a guest's notes. */
private const string LOCAL_SWITCH_DEFAULTS_JSON = """{
  "audio": "enabled",
  "microphone": "disabled",
  "smartcard": "disabled"
}""";

public class Config : Object {
    public JsonValue data { get; private set; }

    private static JsonValue? _defaults;

    public static JsonValue defaults () {
        if (_defaults == null) {
            try {
                _defaults = JsonValue.parse (DEFAULTS_JSON);
            } catch (JsonError e) {
                error ("the built-in defaults do not parse: %s", e.message);
            }
        }
        return _defaults;
    }

    public static JsonValue local_value_defaults () {
        try {
            return JsonValue.parse (LOCAL_VALUE_DEFAULTS_JSON);
        } catch (JsonError e) {
            error ("the built-in defaults do not parse: %s", e.message);
        }
    }

    public static JsonValue local_switch_defaults () {
        try {
            return JsonValue.parse (LOCAL_SWITCH_DEFAULTS_JSON);
        } catch (JsonError e) {
            error ("the built-in defaults do not parse: %s", e.message);
        }
    }

    public Config (JsonValue? stored = null) {
        data = defaults ().deep_copy ();
        if (stored == null || !stored.is_object) {
            return;
        }
        // Read the stored version before merging: the defaults already carry
        // the current one, so afterwards every config would look up to date
        // and no migration would ever run.
        int64 version = 0;
        var stored_version = stored.get ("config_version");
        if (stored_version != null) {
            version = stored_version.as_int (0);
        }
        foreach (unowned string key in stored.keys ()) {
            if (data.has (key)) {
                data.set (key, stored.get (key).deep_copy ());
            }
        }
        migrate (version);
    }

    /* Rewrite settings whose default changed after they were saved. */
    private void migrate (int64 version) {
        // FreeType became the default in version 1. A stored "default"
        // predates the choice existing, so it is not a deliberate preference.
        if (version < 1 && get_string ("font_backend") == "default") {
            set_string ("font_backend", "fontconfig");
        }
        data.set ("config_version", JsonValue.from_int (CONFIG_VERSION));
    }

    // -- where -----------------------------------------------------------

    public static string config_dir () {
        // An explicit override keeps tests and portable installs away from
        // the real user settings.
        var override_dir = Environment.get_variable ("PROXIMA_CONFIG_DIR");
        if (override_dir != null && override_dir != "") {
            return override_dir;
        }
#if WINDOWS
        var base_dir = Environment.get_variable ("APPDATA");
        if (base_dir == null || base_dir == "") {
            base_dir = Environment.get_home_dir ();
        }
        return Path.build_filename (base_dir, "Proxima");
#else
        var base_dir = Environment.get_variable ("XDG_CONFIG_HOME");
        if (base_dir == null || base_dir == "") {
            base_dir = Path.build_filename (Environment.get_home_dir (), ".config");
        }
        return Path.build_filename (base_dir, "proxima");
#endif
    }

    public static string config_file () {
        return Path.build_filename (config_dir (), "settings.json");
    }

    // -- load and save ---------------------------------------------------

    public static Config load () {
        try {
            string text;
            FileUtils.get_contents (config_file (), out text);
            return new Config (JsonValue.parse (text));
        } catch (FileError e) {
            return new Config ();
        } catch (JsonError e) {
            warning ("settings.json is not readable JSON (%s); using defaults", e.message);
            return new Config ();
        }
    }

    public bool save () {
        var path = config_file ();
        var tmp = path.substring (0, path.length - ".json".length) + ".tmp";
        try {
            DirUtils.create_with_parents (config_dir (), 0755);
            // 1.x wrote no trailing newline; neither does this.
            FileUtils.set_contents (tmp, data.write (true, 2));
            // Atomic on every platform: a crash mid-save leaves the old file.
            var target = File.new_for_path (path);
            File.new_for_path (tmp).move (target, FileCopyFlags.OVERWRITE);
            return true;
        } catch (Error e) {
            warning ("could not save: %s", e.message);
            return false;
        }
    }

    // -- typed access ----------------------------------------------------

    public new JsonValue? get (string key) {
        return data.get (key);
    }

    public new void set (string key, JsonValue value) {
        data.set (key, value);
    }

    public string get_string (string key) {
        var value = data.get (key);
        return value != null ? value.as_string ("") : "";
    }

    public bool get_bool (string key) {
        var value = data.get (key);
        return value != null && value.truthy ();
    }

    public int64 get_int (string key) {
        var value = data.get (key);
        if (value == null) {
            return defaults ().get_int (key);
        }
        return value.as_int (defaults ().get_int (key));
    }

    public void set_string (string key, string value) {
        data.set (key, JsonValue.from_string (value));
    }

    public void set_bool (string key, bool value) {
        data.set (key, JsonValue.from_bool (value));
    }

    public void set_int (string key, int64 value) {
        data.set (key, JsonValue.from_int (value));
    }

    /* A member that should be an object, made one if a hand-edited file
     * left something else there. */
    public JsonValue get_object (string key) {
        var value = data.get (key);
        if (value == null || !value.is_object) {
            value = JsonValue.new_object ();
            data.set (key, value);
        }
        return value;
    }

    public JsonValue get_array (string key) {
        var value = data.get (key);
        if (value == null || !value.is_array) {
            value = JsonValue.new_array ();
            data.set (key, value);
        }
        return value;
    }
}

/* Push the settings that must exist before GTK and Pango initialise.
 *
 * Pango builds its default fontmap lazily and never rebuilds it, so
 * PANGOCAIRO_BACKEND is read exactly once, very early.
 *
 * Left alone entirely under use_system_theme: picking the backend is picking
 * how text is rasterised, which is what that setting says to stop doing.
 *
 * sw_decoders demotes GStreamer's hardware video decoders. A wedged D3D,
 * NVDEC or Vulkan decode session can break GPU decoding for other processes
 * until a reboot. GStreamer reads the ranks once, when spice-gtk first
 * initialises it on a streamed frame, so this has to be in place first.
 *
 * hardware_acceleration off makes GTK draw without the GPU, for a driver that
 * gets it wrong. GTK picks its renderer with the first window. Not read on
 * Windows, where GTK's GPU drawing leaves black boxes around parts of the
 * window and the GTK that is shipped there has it off. */
public const string[] HARDWARE_DECODERS = {
    "d3d11h264dec", "d3d12h264dec", "nvh264dec", "vulkanh264dec",
    "d3d11h265dec", "d3d12h265dec", "nvh265dec", "vulkanh265dec",
    "d3d11vp9dec", "d3d12vp9dec", "nvvp9dec", "vulkanvp9dec",
    "nvvp8dec", "nvjpegdec", "vtdec_hw"
};

/* GST_PLUGIN_FEATURE_RANK with every hardware decoder ranked NONE, after
 * whatever was already there. */
public string demoted_decoder_ranks (string? existing) {
    string[] ranks = {};
    foreach (var name in HARDWARE_DECODERS) {
        ranks += name + ":NONE";
    }
    var joined = string.joinv (",", ranks);
    return existing != null && existing != "" ? existing + "," + joined : joined;
}

public void apply_environment (Config config) {
    if (config.get_bool ("sw_decoders")) {
        Environment.set_variable ("GST_PLUGIN_FEATURE_RANK",
                                  demoted_decoder_ranks (Environment.get_variable ("GST_PLUGIN_FEATURE_RANK")), true);
        info ("hardware decoders demoted; software decoding only");
    }
#if WINDOWS
    // GTK 4 draws its own titlebars on Windows unless told not to.
    Environment.set_variable ("GTK_CSD", "0", false);
#else
    if (!config.get_bool ("hardware_acceleration")) {
        // Not over a renderer somebody chose by hand.
        Environment.set_variable ("GSK_RENDERER", "cairo", false);
        info ("drawing without the GPU");
    }
#endif
    var backend = config.get_string ("font_backend");
    if (!config.get_bool ("use_system_theme")) {
        if (backend == "fontconfig" || backend == "win32") {
            Environment.set_variable ("PANGOCAIRO_BACKEND", backend, true);
        }
    }
}

}
