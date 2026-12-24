/* Plain data holders for what /cluster/resources and /nodes return, and the
 * small parsers that read Proxmox's config strings. */

namespace Proxima {

// -- formatting ----------------------------------------------------------

/* Both halves of a guest's identity are worth showing: the name says what it
 * is, the VMID is what every Proxmox error and CLI command uses. The style
 * only picks which leads. "both" is for tab titles and means "name" here. */
public const string[] NAME_STYLES = { "name", "id", "both" };

public string format_guest_name (Guest guest, string style = "name") {
    if (style == "id") {
        return "%lld (%s)".printf (guest.vmid, guest.name);
    }
    return "%s (%lld)".printf (guest.name, guest.vmid);
}

/* Proxmox validates a QEMU 'name' and an LXC 'hostname' as a DNS name. Saying
 * no here saves a round trip that comes back as "parameter verification
 * failed". */
public bool valid_guest_name (string? name) {
    var text = (name ?? "").strip ();
    if (text == "" || text.length > 253) {
        return false;
    }
    foreach (unowned string label in text.split (".")) {
        if (label == "" || label[0] == '-' || label[label.length - 1] == '-') {
            return false;
        }
        for (int i = 0; i < label.length; i++) {
            char c = label[i];
            if (!(c.isalnum () && c < 0x80) && c != '-') {
                return false;
            }
        }
    }
    return true;
}

/* Whether one typed character can appear in a guest name. */
public bool guest_name_char (unichar c) {
    return (c < 0x80 && ((char) c).isalnum ()) || c == '.' || c == '-';
}

public string human_bytes (double value) {
    if (value == 0) {
        return "-";
    }
    string[] units = { "B", "KiB", "MiB", "GiB", "TiB" };
    double size = value;
    for (int i = 0; i < units.length; i++) {
        if (size < 1024 || i == units.length - 1) {
            if (i == 0) {
                return "%.0f %s".printf (size, units[i]);
            }
            return "%.1f %s".printf (size, units[i]);
        }
        size /= 1024;
    }
    return "%.1f TiB".printf (size);
}

/* A rough "how long ago", for tooltips. Deliberately coarse. */
public string human_age (int64 timestamp, int64 now = -1) {
    if (timestamp == 0) {
        return "";
    }
    if (now < 0) {
        now = get_real_time () / 1000000;
    }
    int64 seconds = now - timestamp;
    if (seconds < 0) {
        return "in the future";
    }
    if (seconds < 60) {
        return "just now";
    }
    int64[] limits = { 3600, 86400, 604800, 2592000, 31536000 };
    int64[] sizes = { 60, 3600, 86400, 604800, 2592000 };
    string[] names = { "minute", "hour", "day", "week", "month" };
    for (int i = 0; i < limits.length; i++) {
        if (seconds < limits[i]) {
            int64 count = seconds / sizes[i];
            return "%lld %s%s ago".printf (count, names[i], count != 1 ? "s" : "");
        }
    }
    int64 years = seconds / 31536000;
    return "%lld year%s ago".printf (years, years != 1 ? "s" : "");
}

public string human_uptime (int64 seconds) {
    if (seconds == 0) {
        return "-";
    }
    int64 days = seconds / 86400;
    int64 rest = seconds % 86400;
    int64 hours = rest / 3600;
    int64 minutes = (rest % 3600) / 60;
    if (days > 0) {
        return "%lldd %02lld:%02lld".printf (days, hours, minutes);
    }
    return "%02lld:%02lld".printf (hours, minutes);
}

/* used/total clamped to 0..1, and 0 when there is no total. */
public double fraction (double used, double total) {
    if (total <= 0) {
        return 0.0;
    }
    return (used / total).clamp (0.0, 1.0);
}

// -- nodes -------------------------------------------------------------

public class Node : Object {
    public string name { get; set; default = "?"; }
    public string status { get; set; default = "unknown"; }
    public int64 uptime { get; set; }
    public double cpu { get; set; }
    public int64 maxcpu { get; set; }
    public int64 mem { get; set; }
    public int64 maxmem { get; set; }
    public int64 disk { get; set; }
    public int64 maxdisk { get; set; }
    public string level { get; set; default = ""; }
    /* Which server this came from. Part of the key, exactly as for a guest:
     * two clusters both with a node called "pve" stay distinct. */
    public string connection { get; set; default = ""; }

    public static Node from_api (JsonValue row) {
        var node = new Node ();
        node.name = row.get_str ("node", row.get_str ("name", "?"));
        node.status = row.get_str ("status", "unknown");
        node.uptime = row.get_int ("uptime");
        node.cpu = row.get_double ("cpu");
        node.maxcpu = row.get_int ("maxcpu");
        node.mem = row.get_int ("mem");
        node.maxmem = row.get_int ("maxmem");
        node.disk = row.get_int ("disk");
        node.maxdisk = row.get_int ("maxdisk");
        node.level = row.get_str ("level");
        return node;
    }

    /* "<server>/<node>": shorter than any guest key, so the two can never
     * collide and can share one notebook of tabs. */
    public string key { owned get { return "%s/%s".printf (connection, name); } }
    public string label { owned get { return name; } }
    public bool online { get { return status == "online"; } }

    /* Copy the volatile figures from a freshly polled copy. */
    public void merge_live (Node other) {
        status = other.status;
        uptime = other.uptime;
        cpu = other.cpu;
        maxcpu = other.maxcpu;
        mem = other.mem;
        maxmem = other.maxmem;
        disk = other.disk;
        maxdisk = other.maxdisk;
        level = other.level;
        connection = other.connection;
    }

    public string uptime_text () {
        return online ? human_uptime (uptime) : "-";
    }

    public string cpu_text () {
        if (!online) {
            return "-";
        }
        return "%.1f%% of %s".printf (cpu * 100, maxcpu != 0 ? maxcpu.to_string () : "?");
    }

    public string memory_text () {
        if (maxmem == 0) {
            return "-";
        }
        return "%s / %s".printf (human_bytes (mem), human_bytes (maxmem));
    }

    public string disk_text () {
        if (maxdisk == 0) {
            return "-";
        }
        return "%s / %s".printf (human_bytes (disk), human_bytes (maxdisk));
    }
}

/* What /nodes/<node>/status says, in the shape the summary draws. The
 * endpoint nests, and has respelled things across releases, so the parsing
 * lives here and the page reads plain numbers. */
public class NodeStatus : Object {
    public int64 uptime;
    public double cpu;          // 0..1
    public int64 cpus;
    /* "IO delay": the share of CPU time spent waiting on storage. */
    public double wait;
    public double loadavg[3];
    public int64 mem_used;
    public int64 mem_total;
    public int64 swap_used;
    public int64 swap_total;
    public int64 disk_used;
    public int64 disk_total;
    public string cpu_model = "";
    public int64 sockets;
    public string mhz = "";
    public string kernel = "";
    public string pve_version = "";

    public static NodeStatus from_api (JsonValue? row) {
        var status = new NodeStatus ();
        if (row == null || !row.is_object) {
            return status;
        }
        var cpuinfo = row.get_object ("cpuinfo");
        var memory = row.get_object ("memory");
        var swap = row.get_object ("swap");
        var rootfs = row.get_object ("rootfs");
        if (rootfs.length == 0) {
            rootfs = row.get_object ("root");
        }

        var load = row.get_array ("loadavg").items ();
        for (int i = 0; i < 3; i++) {
            status.loadavg[i] = i < load.length ? load[i].as_double (0.0) : 0.0;
        }

        status.uptime = row.get_int ("uptime");
        status.cpu = row.get_double ("cpu");
        status.cpus = cpuinfo.get_int ("cpus");
        status.wait = row.get_double ("wait");
        status.mem_used = memory.get_int ("used");
        status.mem_total = memory.get_int ("total");
        status.swap_used = swap.get_int ("used");
        status.swap_total = swap.get_int ("total");
        status.disk_used = rootfs.get_int ("used");
        status.disk_total = rootfs.get_int ("total");
        status.cpu_model = cpuinfo.get_str ("model");
        status.sockets = cpuinfo.get_int ("sockets");
        status.mhz = cpuinfo.get_str ("mhz");
        // 'kversion' is the running kernel; newer servers also carry
        // 'current-kernel', which says the same thing in pieces.
        status.kernel = row.get_str ("kversion");
        status.pve_version = row.get_str ("pveversion");
        return status;
    }

    public double memory_fraction { get { return fraction (mem_used, mem_total); } }
    public double swap_fraction { get { return fraction (swap_used, swap_total); } }
    public double disk_fraction { get { return fraction (disk_used, disk_total); } }

    /* The one-minute load against the processor count: full when there is
     * no idle capacity left, and topped out rather than lying beyond it. */
    public double load_fraction { get { return fraction (loadavg[0], cpus); } }

    public string load_text () {
        return "%.2f, %.2f, %.2f".printf (loadavg[0], loadavg[1], loadavg[2]);
    }

    public string memory_text () {
        return "%s of %s".printf (human_bytes (mem_used), human_bytes (mem_total));
    }

    public string swap_text () {
        if (swap_total == 0) {
            return "none configured";
        }
        return "%s of %s".printf (human_bytes (swap_used), human_bytes (swap_total));
    }

    public string disk_text () {
        return "%s of %s".printf (human_bytes (disk_used), human_bytes (disk_total));
    }

    public string cpu_text () {
        if (cpus == 0) {
            return "%.1f%%".printf (cpu * 100);
        }
        return "%.1f%% of %lld CPU(s)".printf (cpu * 100, cpus);
    }

    /* The line Proxmox writes as "8 x AMD Ryzen ... (1 Socket)". */
    public string processors_text () {
        string[] parts = {};
        if (cpus != 0) {
            parts += cpu_model != "" ? "%lld x %s".printf (cpus, cpu_model) : "%lld CPU(s)".printf (cpus);
        } else if (cpu_model != "") {
            parts += cpu_model;
        }
        if (sockets != 0) {
            parts += "(%lld socket%s)".printf (sockets, sockets != 1 ? "s" : "");
        }
        var text = string.joinv ("  ", parts);
        return text != "" ? text : "-";
    }

    public string uptime_text () {
        return human_uptime (uptime);
    }
}

// -- operating systems ---------------------------------------------------

/* Proxmox's ostype codes, as the web UI writes them. A guest with no agent,
 * or one switched off, can still say what it was set up to run. */
public string os_type_name (string? code) {
    var text = (code ?? "").strip ();
    if (text == "") {
        return "";
    }
    switch (text.down ()) {
    case "other": return "Other";
    case "wxp": return "Windows XP";
    case "w2k": return "Windows 2000";
    case "w2k3": return "Windows Server 2003";
    case "w2k8": return "Windows Server 2008";
    case "wvista": return "Windows Vista";
    case "win7": return "Windows 7";
    case "win8": return "Windows 8";
    case "win10": return "Windows 10";
    case "win11": return "Windows 11";
    case "l24": return "Linux (2.4 kernel)";
    case "l26": return "Linux";
    case "solaris": return "Solaris";
    case "debian": return "Debian";
    case "ubuntu": return "Ubuntu";
    case "centos": return "CentOS";
    case "fedora": return "Fedora";
    case "opensuse": return "openSUSE";
    case "archlinux": return "Arch Linux";
    case "alpine": return "Alpine Linux";
    case "gentoo": return "Gentoo";
    case "nixos": return "NixOS";
    default: return text;
    }
}

// -- guests --------------------------------------------------------------

/* Statuses in which QEMU is up and serving a console, whether or not the
 * guest is executing: "io-error" is a VM stopped because its storage went
 * away, still showing the frame it froze on; "prelaunch" has its display
 * ready and its vCPUs not yet released. */
public const string[] LIVE_STATUSES = { "running", "prelaunch", "io-error" };

/* Three answers: yes, no, and not said. */
public enum Tristate {
    UNKNOWN,
    YES,
    NO;

    public static Tristate of (bool value) {
        return value ? YES : NO;
    }
}

public class Guest : Object {
    public int64 vmid { get; set; }
    public string name { get; set; default = ""; }
    public string node { get; set; default = "?"; }
    public string kind { get; set; default = "qemu"; }  // "qemu" or "lxc"
    public string status { get; set; default = "unknown"; }
    public bool template { get; set; }
    public int64 uptime { get; set; }
    public double cpu { get; set; }
    public int64 maxcpu { get; set; }
    public int64 mem { get; set; }
    public int64 maxmem { get; set; }
    public int64 maxdisk { get; set; }
    public string tags { get; set; default = ""; }
    public string @lock { get; set; default = ""; }
    /* What the guest costs the host in memory, which differs from what the
     * guest reports once ballooning or KSM are involved. Proxmox VE 9.0 and
     * later send it; 0 means the server did not. */
    public int64 memhost { get; set; }
    /* Proxmox VE 9.3's unique guest identity: kept across migration, backup
     * and restore, new on create or clone. Empty from older servers. */
    public string uid { get; set; default = ""; }
    /* Which server this came from; part of the key. */
    public string connection { get; set; default = ""; }

    // Filled in lazily, once the guest's config has been read.
    public JsonValue config { get; set; default = JsonValue.new_object (); }
    public string display { get; set; default = ""; }  // the 'vga' setting
    /* UNKNOWN means "unknown display type, worth trying SPICE", as
     * vga_is_spice() gives it. Whether the config was read at all is
     * config_loaded's job. */
    public Tristate spice_capable { get; set; default = Tristate.UNKNOWN; }
    /* The node shares this VM's screen over Slipstream. */
    public bool slip_capable { get; set; }
    public bool config_loaded { get; set; }
    /* Proxmox's delete guard. UNKNOWN until the config has been read. */
    public Tristate @protected { get; set; default = Tristate.UNKNOWN; }
    public string console_note { get; set; default = ""; }
    /* Newest snapshot, or null; snapshots_loaded tells "none" from "not
     * looked yet", which the Revert button has to. */
    public JsonValue? latest_snapshot { get; set; default = null; }
    public bool snapshots_loaded { get; set; }
    /* Folder path from the guest's notes, e.g. {"Production", "Customer A"}. */
    public string[] folder { get; set; default = {}; }
    public bool notes_loaded { get; set; }
    /* Proxima's settings, also from the notes. */
    public HashTable<string, string> settings { get; set; default = new HashTable<string, string> (str_hash, str_equal); }
    public bool settings_loaded { get; set; }

    public static Guest from_api (JsonValue row) {
        var guest = new Guest ();
        guest.vmid = row.get_int ("vmid");
        var vmid_text = row.has ("vmid") ? row.get ("vmid").as_string ("None") : "None";
        guest.name = row.get_str ("name", "VM " + vmid_text);
        guest.node = row.get_str ("node", "?");
        guest.kind = row.get_str ("type", "qemu");
        guest.status = row.get_str ("status", "unknown");
        guest.template = row.get_bool ("template");
        guest.uptime = row.get_int ("uptime");
        guest.cpu = row.get_double ("cpu");
        guest.maxcpu = row.get_int ("maxcpu");
        guest.mem = row.get_int ("mem");
        guest.maxmem = row.get_int ("maxmem");
        guest.maxdisk = row.get_int ("maxdisk");
        guest.tags = row.get_str ("tags");
        guest.@lock = row.get_str ("lock");
        guest.memhost = row.get_int ("memhost");
        guest.uid = row.has ("uid") ? row.get ("uid").as_string ("") : "";
        return guest;
    }

    public string key {
        owned get { return "%s/%s/%s/%lld".printf (connection, node, kind, vmid); }
    }

    public string label { owned get { return format_guest_name (this, "name"); } }

    public string display_name (string style = "name") {
        return format_guest_name (this, style);
    }

    public bool running { get { return status == "running"; } }

    /* Whether QEMU is up, so there is a screen to look at -- not the same
     * question as `running`; see LIVE_STATUSES. */
    public bool has_console { get { return status in LIVE_STATUSES; } }

    public bool is_container { get { return kind == "lxc"; } }

    public string uptime_text () {
        return running ? human_uptime (uptime) : "-";
    }

    public string memory_text () {
        if (maxmem == 0) {
            return "-";
        }
        if (!running) {
            return human_bytes (maxmem);
        }
        return "%s / %s".printf (human_bytes (mem), human_bytes (maxmem));
    }

    /* memory_text, plus what the host spends when the server says. */
    public string memory_detail_text () {
        var text = memory_text ();
        if (running && memhost > 0) {
            text += "  (%s on the host)".printf (human_bytes (memhost));
        }
        return text;
    }

    public string cpu_text () {
        if (!running) {
            return "-";
        }
        return "%.0f%% of %lld".printf (cpu * 100, maxcpu);
    }

    public string disk_text () {
        return human_bytes (maxdisk);
    }

    /* Copy volatile fields from a freshly polled copy, keeping the config. */
    public void merge_live (Guest other) {
        name = other.name;
        status = other.status;
        uptime = other.uptime;
        cpu = other.cpu;
        maxcpu = other.maxcpu;
        mem = other.mem;
        maxmem = other.maxmem;
        maxdisk = other.maxdisk;
        memhost = other.memhost;
        uid = other.uid;
        tags = other.tags;
        @lock = other.@lock;
        template = other.template;
        node = other.node;
        connection = other.connection;
    }
}

// -- config strings -------------------------------------------------------

/* Whether an 'audio0' line routes sound over SPICE. Proxmox adds no audio
 * device by default, so a silent SPICE console is almost always this. */
public bool audio_is_spice (string? audio_value) {
    if (audio_value == null || audio_value == "") {
        return false;
    }
    return "driver=spice" in audio_value.replace (" ", "").down ();
}

/* A guest's tags, in order, without duplicates or empties. Current releases
 * separate them with ';', older ones with ',', and upgraded configs have
 * both. */
public string[] guest_tags (string? value) {
    string[] tags = {};
    foreach (unowned string part in (value ?? "").replace (",", ";").split (";")) {
        var tag = part.strip ();
        if (tag != "" && !(tag in tags)) {
            tags += tag;
        }
    }
    return tags;
}

/* The 'usbN' keys that are SPICE redirection ports ('usb0: spice'). Host
 * passthrough ('usb0: host=1234:5678') shares the key and is a different
 * feature, so it does not count. */
public string[] spice_usb_ports (JsonValue? config) {
    string[] ports = {};
    if (config == null) {
        return ports;
    }
    foreach (unowned string key in config.keys ()) {
        if (!key.has_prefix ("usb") || key.length == 3) {
            continue;
        }
        bool digits = true;
        for (int i = 3; i < key.length; i++) {
            digits = digits && key[i].isdigit ();
        }
        if (!digits) {
            continue;
        }
        var value = config.get (key).as_string ("");
        if (value.strip ().split (",")[0].strip ().down () == "spice") {
            ports += key;
        }
    }
    // sorted(), as strings
    for (int i = 1; i < ports.length; i++) {
        var current = ports[i];
        int j = i - 1;
        while (j >= 0 && strcmp (ports[j], current) > 0) {
            ports[j + 1] = ports[j];
            j--;
        }
        ports[j + 1] = current;
    }
    return ports;
}

/* QEMU's 'info spice', read as (client count, addresses). Returns false when
 * the text does not look like 'info spice' output at all.
 *
 * Two spellings are in the wild. An idle server says "Channels: none"; a busy
 * one repeats a "Channel:" block per channel, each with its own source port
 * and all of one viewer's sharing a session. So sessions are counted, not
 * addresses -- one viewer opens four to six channels.
 *
 * Output with no channel section at all is "cannot tell", never zero: the
 * difference decides whether somebody is thrown off their session. */
public bool parse_spice_clients (string? text, out int count, out string[] addresses) {
    count = 0;
    addresses = {};
    string[] sessions = {};
    string[] found = {};
    bool in_channels = false;
    bool seen_channels = false;

    foreach (unowned string line in (text ?? "").split ("\n")) {
        var stripped = line.strip ();
        if (stripped == "") {
            continue;
        }
        int colon = stripped.index_of_char (':');
        string key, value;
        if (colon >= 0) {
            key = stripped.substring (0, colon).strip ().down ();
            value = stripped.substring (colon + 1).strip ();
        } else {
            key = stripped.down ();
            value = "";
        }

        // "Channels:" heads a list; "Channel:" heads one block and repeats.
        // Only with nothing after the colon: "channel: 1:0" inside a block
        // is an ordinary field that shares the word.
        if ((key == "channel" || key == "channels") && value == "") {
            seen_channels = true;
            in_channels = true;
            continue;
        }
        if (key == "channels") {
            seen_channels = true;
            var lowered = value.down ();
            if (lowered == "none" || lowered == "no" || lowered == "0") {
                return true;
            }
            in_channels = true;
            continue;
        }
        if (key == "server") {
            in_channels = false;
            continue;
        }
        if (!in_channels) {
            continue;
        }
        if (key == "session" || key == "session-id") {
            if (!(value in sessions)) {
                sessions += value;
            }
        } else if (key == "address") {
            // "127.0.0.1:42220 [tls]" -- the flag is not part of the address.
            found += value != "" ? value.split (" ")[0] : value;
        }
    }

    if (sessions.length > 0) {
        count = sessions.length;
        addresses = found;
        return true;
    }
    if (found.length > 0) {
        // Channels with no session line: an older QEMU. One client is the
        // smallest claim consistent with what is there.
        count = 1;
        addresses = found;
        return true;
    }
    return seen_channels;
}

/* Adapters Proxmox serves over SPICE: the qxl family and the virtio family,
 * plain 'virtio' (VirtIO-GPU) and 'virtio-gl' (VirGL) included. */
private const string[] SPICE_VGA_PREFIXES = { "qxl", "virtio" };
private const string[] NON_SPICE_VGA_PREFIXES = { "std", "cirrus", "vmware", "none", "serial" };

private string vga_type (string vga_value) {
    return vga_value.split (",")[0].strip ().down ();
}

/* Where the Slipstream service of a node shows a VM. An IPv6 address needs
 * brackets, or its end would be taken for a port. */
public string slip_address (string node, int64 port, int64 vmid) {
    var host = node.contains (":") && !node.has_prefix ("[") ? "[%s]".printf (node) : node;
    return "%s:%lld/%lld".printf (host, port >= 1 && port <= 65535 ? port : 47800, vmid);
}

/* Whether a VM's own arguments give QEMU the display that Slipstream reads,
 * which is what "slip-proxmox on" puts there. */
public bool args_have_slipstream (string? args) {
    string[] words = {};
    foreach (var word in (args ?? "").split (" ")) {
        if (word != "") {
            words += word;
        }
    }
    for (int i = 0; i + 1 < words.length; i++) {
        if (words[i] == "-display" && (words[i + 1] == "dbus" || words[i + 1].has_prefix ("dbus,"))) {
            return true;
        }
    }
    return false;
}

/* Whether a 'vga' setting implies a SPICE display. UNKNOWN is an adapter this
 * client has never heard of, and means "ask the server": a wrong guess
 * towards SPICE costs one failed call, a wrong guess away from it silently
 * downgrades the guest forever. Unset means std, which is VNC only. */
public Tristate vga_is_spice (string? vga_value) {
    if (vga_value == null || vga_value == "") {
        return Tristate.NO;
    }
    var kind = vga_type (vga_value);
    foreach (unowned string prefix in SPICE_VGA_PREFIXES) {
        if (kind.has_prefix (prefix)) {
            return Tristate.YES;
        }
    }
    foreach (unowned string prefix in NON_SPICE_VGA_PREFIXES) {
        if (kind.has_prefix (prefix)) {
            return Tristate.NO;
        }
    }
    return Tristate.UNKNOWN;
}

/* QXL's own ceiling, and what SPICE clients offer a QXL guest. */
public const int QXL_MAX_HEADS = 4;

/* What Proxmox gives a QXL display when the config does not say -- small
 * enough that two full-screen monitors do not fit. */
public const int DEFAULT_VGA_MEMORY_MIB = 16;

/* The 'memory=' on a vga line in MiB, or the Proxmox default. */
public int vga_memory_mib (string? vga_value) {
    if (vga_value != null) {
        MatchInfo match;
        try {
            if (new Regex ("\\bmemory=(\\d+)").match (vga_value, 0, out match)) {
                int64 mib;
                if (int64.try_parse (match.fetch (1), out mib, null, 10)) {
                    return (int) mib;
                }
            }
        } catch (RegexError e) {
        }
    }
    return DEFAULT_VGA_MEMORY_MIB;
}

/* How many displays a client may ask this adapter for. 'vga: qxl' already
 * carries four heads; VirtIO-GPU is one as Proxmox configures it. */
public int vga_head_limit (string? vga_value) {
    if (vga_value == null || vga_value == "") {
        return 1;
    }
    return vga_type (vga_value).has_prefix ("qxl") ? QXL_MAX_HEADS : 1;
}

}
