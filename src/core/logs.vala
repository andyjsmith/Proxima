/* Where Proxima writes down what it did.
 *
 * A packaged Windows build is a GUI-subsystem executable: no stdout and no
 * stderr, so every diagnostic goes nowhere unless it goes into a file. That
 * is what this is for, so it has to hold up under the conditions that make
 * it necessary:
 *
 *   * Nothing here may fail the program. A log directory that cannot be made
 *     is a reason to log to one file fewer, never a reason not to start.
 *   * One file per run, rather than one rotating file. Runs are what a bug
 *     report is about. Old runs are pruned on the way in.
 *   * A run is nonetheless capped: a console left open for a fortnight is a
 *     normal way to use this program. Within a run the file rolls at
 *     MAX_BYTES keeping one previous chunk, and pruning works on whole runs,
 *     chunks and all.
 *
 * There is only one logging system to route: our
 * own code logs through GLib exactly as GTK, GStreamer and spice-gtk do, with
 * the domain "Proxima". One writer function takes all of it.
 */

namespace Proxima.Logs {

/* Runs to keep, this one included. */
public const int KEEP_RUNS = 5;
public const int64 MAX_BYTES = 10 * 1024 * 1024;

private const string PREFIX = "proxima-";
private const string SUFFIX = ".log";
private const string ENV_DIR = "PROXIMA_LOG_DIR";
private const string ENV_LEVEL = "PROXIMA_LOG_LEVEL";

/* Python logging's levels, which is what --log-level and PROXIMA_LOG_LEVEL
 * have always accepted. */
public enum Level {
    DEBUG = 10,
    INFO = 20,
    WARNING = 30,
    ERROR = 40,
    CRITICAL = 50;

    public unowned string label () {
        switch (this) {
        case DEBUG: return "DEBUG";
        case INFO: return "INFO";
        case WARNING: return "WARNING";
        case ERROR: return "ERROR";
        default: return "CRITICAL";
        }
    }

    public static Level parse (string? name, Level fallback = INFO) {
        if (name == null) {
            return fallback;
        }
        switch (name.strip ().up ()) {
        case "DEBUG": return DEBUG;
        case "INFO": return INFO;
        case "WARNING": case "WARN": return WARNING;
        case "ERROR": return ERROR;
        case "CRITICAL": case "FATAL": return CRITICAL;
        default: return fallback;
        }
    }

    public static Level from_glib (LogLevelFlags flags) {
        if ((flags & (LogLevelFlags.LEVEL_ERROR | LogLevelFlags.LEVEL_CRITICAL)) != 0) {
            return CRITICAL;
        }
        if ((flags & LogLevelFlags.LEVEL_WARNING) != 0) {
            return WARNING;
        }
        if ((flags & (LogLevelFlags.LEVEL_MESSAGE | LogLevelFlags.LEVEL_INFO)) != 0) {
            return INFO;
        }
        if ((flags & LogLevelFlags.LEVEL_DEBUG) != 0) {
            return DEBUG;
        }
        return INFO;
    }
}

private Mutex log_mutex;
private bool configured = false;
private bool verbose_run = false;
private Level console_level = Level.INFO;
private bool to_console = true;
private string? log_path = null;
private FileStream? stream = null;
private int64 written = 0;
// Which GLib domains may log below WARNING: null for all of them.
private GenericSet<string>? chatty_domains = null;

/* Whether this run was asked for debug-level detail. */
public bool verbose () {
    return verbose_run;
}

/* The file this run is writing to, or null if none could be opened. */
public unowned string? current_log_file () {
    return log_path;
}

/* Where this platform expects an application to keep its logs. */
public string log_dir () {
    var override_dir = Environment.get_variable (ENV_DIR);
    if (override_dir != null && override_dir != "") {
        return override_dir;
    }
#if WINDOWS
    var base_dir = Environment.get_variable ("LOCALAPPDATA");
    if (base_dir == null || base_dir == "") {
        base_dir = Environment.get_variable ("APPDATA");
    }
    if (base_dir != null && base_dir != "") {
        return Path.build_filename (base_dir, "Proxima", "logs");
    }
    return Path.build_filename (Environment.get_home_dir (), ".proxima", "logs");
#else
    if (is_macos ()) {
        return Path.build_filename (Environment.get_home_dir (), "Library", "Logs", "Proxima");
    }
    var base_dir = Environment.get_variable ("XDG_STATE_HOME");
    if (base_dir == null || base_dir == "") {
        base_dir = Path.build_filename (Environment.get_home_dir (), ".local", "state");
    }
    return Path.build_filename (base_dir, "proxima", "logs");
#endif
}

#if !WINDOWS
private bool is_macos () {
    return FileUtils.test ("/System/Library/CoreServices/SystemVersion.plist", FileTest.EXISTS);
}
#endif

/* The log directory, created, or null if nowhere will take it: the proper
 * place, then next to the settings, then the system temp directory. */
private string? writable_dir () {
    string[] candidates = {
        log_dir (),
        Path.build_filename (Config.config_dir (), "logs"),
        Environment.get_tmp_dir (),
    };
    foreach (unowned string candidate in candidates) {
        if (DirUtils.create_with_parents (candidate, 0755) != 0) {
            continue;
        }
        // Being able to name a directory is not the same as being able to
        // write in it -- an installed-for-everyone one is the usual case.
        var probe = Path.build_filename (candidate, ".write-test");
        try {
            FileUtils.set_contents (probe, "");
            FileUtils.unlink (probe);
            return candidate;
        } catch (FileError e) {
            continue;
        }
    }
    return null;
}

/* The run a file belongs to -- the stamp in proxima-YYYYMMDD-HHMMSS.log, or
 * in the .1 that rolling makes of it -- or null if it is not one of ours. */
public string? run_stamp (string name) {
    if (!name.has_prefix (PREFIX)) {
        return null;
    }
    var rest = name.substring (PREFIX.length);
    // YYYYMMDD-HHMMSS is fifteen characters, fixed width.
    if (rest.length < 15 + SUFFIX.length) {
        return null;
    }
    var stamp = rest.substring (0, 15);
    for (int i = 0; i < 15; i++) {
        bool digit = stamp[i].isdigit ();
        if ((i == 8 && stamp[i] != '-') || (i != 8 && !digit)) {
            return null;
        }
    }
    var tail = rest.substring (15);
    if (tail == SUFFIX) {
        return stamp;
    }
    if (tail.has_prefix (SUFFIX + ".")) {
        var chunk = tail.substring (SUFFIX.length + 1);
        if (chunk.length == 0) {
            return null;
        }
        for (int i = 0; i < chunk.length; i++) {
            if (!chunk[i].isdigit ()) {
                return null;
            }
        }
        return stamp;
    }
    return null;
}

/* Delete all but the newest `keep` runs. Returns how many files went.
 *
 * Runs, not files: a long run's rolled chunks belong to it and age out with
 * it. Ordered by the stamp in the name, which is fixed width, so it sorts as
 * time and does not care what a coarse filesystem clock says. */
public int prune (string directory, int keep = KEEP_RUNS) {
    var runs = new HashTable<string, GenericArray<string>> (str_hash, str_equal);
    try {
        var dir = Dir.open (directory);
        string? name;
        while ((name = dir.read_name ()) != null) {
            var stamp = run_stamp (name);
            var path = Path.build_filename (directory, name);
            if (stamp == null || !FileUtils.test (path, FileTest.IS_REGULAR)) {
                continue;
            }
            var files = runs.lookup (stamp);
            if (files == null) {
                files = new GenericArray<string> ();
                runs.insert (stamp, files);
            }
            files.add (path);
        }
    } catch (FileError e) {
        return 0;
    }

    var stamps = runs.get_keys ();
    stamps.sort ((a, b) => strcmp (b, a)); // newest first
    int removed = 0;
    int index = 0;
    foreach (unowned string stamp in stamps) {
        if (index++ < int.max (keep, 0)) {
            continue;
        }
        foreach (unowned string path in runs.lookup (stamp).data) {
            if (FileUtils.unlink (path) == 0) {
                removed++;
            }
        }
    }
    return removed;
}

/* Configure logging. Safe to call twice; the second does nothing.
 *
 * `level` is what reaches the console. The file always gets everything: the
 * level is about how much is worth watching go by, not about what is worth
 * keeping once something has gone wrong. */
public string? setup (string? level = null, bool console = true) {
    log_mutex.lock ();
    if (configured) {
        log_mutex.unlock ();
        return log_path;
    }
    configured = true;
    console_level = Level.parse (level ?? Environment.get_variable (ENV_LEVEL));
    verbose_run = console_level <= Level.DEBUG;
    to_console = console;
    chatty_domains = verbose_run ? null : debug_domains_from_env ();

    var directory = writable_dir ();
    if (directory != null) {
        prune (directory, KEEP_RUNS - 1); // this run is about to add one
        var stamp = new DateTime.now_local ().format ("%Y%m%d-%H%M%S");
        var path = Path.build_filename (directory, PREFIX + stamp + SUFFIX);
        stream = FileStream.open (path, "ab");
        if (stream != null) {
            log_path = path;
        }
    }
    log_mutex.unlock ();

    // Both doors in. Structured logging (g_log_structured, which GLib and
    // GTK use internally) arrives at the writer. Plain g_log -- every info()
    // and debug() in Vala -- goes through the default handler first, and
    // GLib's own default handler drops INFO and DEBUG before a writer ever
    // sees them, so it is replaced too.
    Log.set_writer_func (writer);
    Log.set_default_handler (handler);
    return log_path;
}

/* G_MESSAGES_DEBUG, which installing a writer function otherwise bypasses.
 * GLib's own filtering is the only thing between the log and every registry
 * key GIO reads at startup -- about a thousand lines on Windows -- so the
 * rule is kept: "all", or a space-separated list of domains. Our own domain
 * is always allowed into the file. */
private GenericSet<string>? debug_domains_from_env () {
    var setting = (Environment.get_variable ("G_MESSAGES_DEBUG") ?? "").strip ();
    if (setting == "all") {
        return null;
    }
    var domains = new GenericSet<string> (str_hash, str_equal);
    foreach (unowned string domain in setting.split (" ")) {
        if (domain != "") {
            domains.add (domain);
        }
    }
    domains.add ("Proxima");
    return domains;
}

private LogWriterOutput writer (LogLevelFlags flags, LogField[] fields) {
    string domain = "GLib";
    string message = "";
    foreach (unowned LogField field in fields) {
        if (field.key == "GLIB_DOMAIN" && field.value != null) {
            domain = field_text (field);
        } else if (field.key == "MESSAGE" && field.value != null) {
            message = field_text (field);
        }
    }
    emit (Level.from_glib (flags), domain, message);
    return LogWriterOutput.HANDLED;
}

private void handler (string? domain, LogLevelFlags flags, string message) {
    emit (Level.from_glib (flags), domain ?? "GLib", message);
}

/* The one filter both doors share: below WARNING, only the domains allowed
 * to be chatty. */
private void emit (Level level, string domain, string message) {
    if (level < Level.WARNING && chatty_domains != null && !chatty_domains.contains (domain)) {
        return;
    }
    write_record (level, domain, message);
}

private string field_text (LogField field) {
    if (field.length < 0) {
        return ((string) field.value).dup ();
    }
    var text = new StringBuilder ();
    text.append_len ((string) field.value, field.length);
    return text.str.make_valid ();
}

/* One line, to the file and, if it is interesting enough, to the console.
 * The format is 1.x's, so old and new logs read the same:
 *   2026-08-05 14:30:00,123 WARNING Proxima: what happened */
public void write_record (Level level, string domain, string message) {
    var now = new DateTime.now_local ();
    var line = "%s,%03d %-7s %s: %s\n".printf (
        now.format ("%Y-%m-%d %H:%M:%S"),
        now.get_microsecond () / 1000,
        level.label (),
        domain,
        message
    );

    log_mutex.lock ();
    if (stream != null) {
        stream.puts (line);
        stream.flush ();
        written += line.length;
        if (written >= MAX_BYTES) {
            roll ();
        }
    }
    log_mutex.unlock ();

    if (to_console && level >= console_level) {
        stderr.printf ("%-7s %s: %s\n", level.label (), domain, message);
    }
}

/* The current file becomes .1, replacing any older chunk, and writing goes
 * on in a fresh file of the same name. Called with the lock held. */
private void roll () {
    stream = null; // closes it
    var chunk = log_path + ".1";
    FileUtils.unlink (chunk);
    FileUtils.rename (log_path, chunk);
    stream = FileStream.open (log_path, "ab");
    written = 0;
}

/* One block at the top of every run, so a report carries its context. */
public void log_environment () {
    info ("Proxima %s starting", BuildConfig.VERSION);
    info ("GLib %u.%u.%u on %s",
          Version.major, Version.minor, Version.micro, platform_name ());
    info ("log file: %s", log_path ?? "none");
}

public string platform_name () {
#if WINDOWS
    return "win32";
#else
    return is_macos () ? "darwin" : "linux";
#endif
}

}
