/* Proxmox's comma-separated device strings.
 *
 *     net0: virtio=BC:24:11:0A:1B:2C,bridge=vmbr0,tag=100,firewall=1
 *     vga:  qxl,memory=32
 *
 * Anything not understood must survive an edit: a NIC may carry rate
 * limits, queues, an MTU; rewriting the line from only the fields a dialog
 * shows would silently drop them. So a line is parsed into its parts in
 * order, single parts replaced, and the rest rendered back untouched. */

namespace Proxima.Devices {

public const string[] NIC_MODELS = {
    "virtio", "e1000", "e1000e", "rtl8139", "vmxnet3", "pcnet", "i82551", "i82557b", "i82559er",
    "ne2k_isa", "ne2k_pci",
};

// PVE 8 hands out addresses from this prefix; matching it keeps a NIC added
// here indistinguishable from one added in the web UI.
public const uint8[] MAC_PREFIX = { 0xBC, 0x24, 0x11 };

/* One part of a device string. A part with no "=" has a null key, so the
 * positional model token in "qxl,memory=32" round-trips as itself. */
public class Pair {
    public string? key;
    public string value;

    public Pair (string? key, string value) {
        this.key = key;
        this.value = value;
    }
}

public Pair[] parse_pairs (string? text) {
    Pair[] pairs = {};
    foreach (var raw in (text ?? "").split (",")) {
        var part = raw.strip ();
        if (part == "") {
            continue;
        }
        var equals = part.index_of ("=");
        if (equals >= 0) {
            pairs += new Pair (part.substring (0, equals).strip (), part.substring (equals + 1).strip ());
        } else {
            pairs += new Pair (null, part);
        }
    }
    return pairs;
}

public string render_pairs (Pair[] pairs) {
    string[] parts = {};
    foreach (var pair in pairs) {
        parts += pair.key == null ? pair.value : "%s=%s".printf (pair.key, pair.value);
    }
    return string.joinv (",", parts);
}

public string? get_pair (Pair[] pairs, string key, string? fallback = null) {
    foreach (var pair in pairs) {
        if (pair.key == key) {
            return pair.value;
        }
    }
    return fallback;
}

/* Set, replace or remove one field, keeping the order of the rest. A null
 * value removes it; a new field goes at the end, as Proxmox puts them. */
public Pair[] set_pair (Pair[] pairs, string key, string? value) {
    Pair[] result = {};
    var replaced = false;
    foreach (var pair in pairs) {
        if (pair.key != key) {
            result += pair;
            continue;
        }
        if (value != null && !replaced) {
            result += new Pair (key, value);
            replaced = true;
        }
    }
    if (value != null && !replaced) {
        result += new Pair (key, value);
    }
    return result;
}

// -- network interfaces -----------------------------------------------

/* (model, mac) for a NIC line, either spelling: "virtio=<mac>", or
 * "model=virtio" with a separate "macaddr=". */
public void nic_model (Pair[] pairs, out string model, out string mac) {
    foreach (var pair in pairs) {
        if (pair.key != null && pair.key in NIC_MODELS) {
            model = pair.key;
            mac = pair.value;
            return;
        }
        if ((pair.key == null && pair.value in NIC_MODELS) || pair.key == "model") {
            model = pair.value;
            mac = get_pair (pairs, "macaddr", "");
            return;
        }
    }
    model = "";
    mac = "";
}

public bool valid_mac (string? text) {
    return Regex.match_simple ("^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$", (text ?? "").strip ());
}

/* Replace a NIC's MAC in whichever spelling the line already uses. */
public Pair[] set_nic_mac (Pair[] pairs, string mac) {
    string model, old;
    nic_model (pairs, out model, out old);
    for (int i = 0; i < pairs.length; i++) {
        if (pairs[i].key == model && model in NIC_MODELS) {
            Pair[] result = {};
            for (int j = 0; j < pairs.length; j++) {
                result += j == i ? new Pair (model, mac) : pairs[j];
            }
            return result;
        }
    }
    return set_pair (pairs, "macaddr", mac);
}

public string random_mac () {
    return "%02X:%02X:%02X:%02X:%02X:%02X".printf (MAC_PREFIX[0], MAC_PREFIX[1], MAC_PREFIX[2],
                                                   Random.int_range (0, 256), Random.int_range (0, 256),
                                                   Random.int_range (0, 256));
}

/* The MAC is generated here rather than left to Proxmox, so the line is
 * unambiguous whichever version is on the other end. */
public string new_nic (string bridge = "vmbr0", string model = "virtio", bool firewall = true) {
    Pair[] pairs = { new Pair (model, random_mac ()), new Pair ("bridge", bridge) };
    if (firewall) {
        pairs += new Pair ("firewall", "1");
    }
    return render_pairs (pairs);
}

private bool is_nic_slot (string key) {
    if (!key.has_prefix ("net") || key.length == 3) {
        return false;
    }
    for (int i = 3; i < key.length; i++) {
        if (!key[i].isdigit ()) {
            return false;
        }
    }
    return true;
}

/* Every netN key in a guest config, in numeric order. */
public string[] nic_slots (JsonValue? config) {
    var slots = new GenericArray<string> ();
    if (config != null && config.is_object) {
        foreach (var key in config.keys ()) {
            if (is_nic_slot (key)) {
                slots.add (key);
            }
        }
    }
    slots.sort ((a, b) => int.parse (a.substring (3)) - int.parse (b.substring (3)));
    return slots.data;
}

/* The lowest netN not in use; Proxmox allows net0 to net31. */
public string? free_nic_slot (JsonValue? config, string[] taken = {}) {
    var used = nic_slots (config);
    for (int index = 0; index < 32; index++) {
        var name = "net%d".printf (index);
        if (!(name in used) && !(name in taken)) {
            return name;
        }
    }
    return null;
}

/* Whether this guest hot-plugs network changes. One whose 'hotplug' line
 * excludes network would take a bridge change as pending instead. */
public bool network_hotplug (JsonValue? config) {
    var raw = config != null && config.is_object ? config.get ("hotplug") : null;
    if (raw == null || raw.is_null) {
        return true;  // the default set includes network
    }
    var text = (raw.kind == JsonKind.INT ? raw.as_int ().to_string () : raw.as_string ()).strip ().down ();
    if (text == "0" || text == "" || text == "none") {
        return false;
    }
    if (text == "1") {
        return true;
    }
    foreach (var part in text.split (",")) {
        if (part.strip () == "network") {
            return true;
        }
    }
    return false;
}

// -- network interface options ------------------------------------------

/* Proxmox's range for a NIC's mtu=. 1 is special: "use the bridge's MTU".
 * Since PVE 9.0 a VirtIO NIC with no mtu= inherits the bridge's MTU anyway;
 * before that it meant 1500. */
public const int NIC_MTU_MIN = 576;
public const int NIC_MTU_MAX = 65520;

/* Whether text is an mtu= Proxmox accepts; empty means unset. */
public bool valid_nic_mtu (string? text) {
    var trimmed = (text ?? "").strip ();
    if (trimmed == "") {
        return true;
    }
    for (int i = 0; i < trimmed.length; i++) {
        if (!trimmed[i].isdigit ()) {
            return false;
        }
    }
    if (trimmed.length > 6) {
        return false;
    }
    var value = int.parse (trimmed);
    return value == 1 || (value >= NIC_MTU_MIN && value <= NIC_MTU_MAX);
}

/* A NIC is connected unless its line says link_down=1. */
public bool nic_connected (Pair[] pairs) {
    return get_pair (pairs, "link_down", "0").strip () != "1";
}

/* Plug or unplug the virtual cable. Connected drops link_down. */
public Pair[] set_nic_connected (Pair[] pairs, bool connected) {
    return set_pair (pairs, "link_down", connected ? null : "1");
}

// -- Proxmox VE versions ------------------------------------------------

/* A server's version. Unreadable is 0.0.0, which every check treats as too
 * old, so an option a server may not know is never written to it. */
public struct PveVersion {
    public int major;
    public int minor;
    public int patch;

    public PveVersion.parse (string? text) {
        int[] numbers = { 0, 0, 0 };
        int found = 0;
        int i = 0;
        var value = text ?? "";
        while (i < value.length && found < 3) {
            if (!value[i].isdigit ()) {
                i++;
                continue;
            }
            int start = i;
            while (i < value.length && value[i].isdigit ()) {
                i++;
            }
            numbers[found++] = int.parse (value.substring (start, i - start));
        }
        major = numbers[0];
        minor = numbers[1];
        patch = numbers[2];
    }

    public PveVersion.from_json (JsonValue? answer) {
        string? text = null;
        if (answer != null && answer.is_object) {
            text = answer.get_str ("version");
            if (text == "") {
                text = answer.get_str ("release");
            }
        }
        this.parse (text);
    }

    public bool at_least (int want_major, int want_minor = 0) {
        return major > want_major || (major == want_major && minor >= want_minor);
    }
}

// -- guest agent --------------------------------------------------------

/* PVE 9.2 renamed the agent's freeze-fs-on-backup to freeze-fs, which now
 * covers backup, clone, replication and snapshot alike. The old name stays an
 * alias, so a line already using it keeps it; a new one gets whichever name
 * the server understands. */
public const string[] AGENT_FREEZE_KEYS = { "freeze-fs", "freeze-fs-on-backup" };

private bool truthy (string? text) {
    var value = (text ?? "").strip ().down ();
    return value == "1" || value == "on" || value == "yes" || value == "true";
}

public bool agent_enabled (string? value) {
    var pairs = parse_pairs (value);
    var first = get_pair (pairs, "enabled");
    if (first == null) {
        foreach (var pair in pairs) {
            if (pair.key == null) {
                first = pair.value;
                break;
            }
        }
    }
    return truthy (first);
}

/* Whether the agent freezes guest filesystems. Proxmox's default is on. */
public bool agent_freeze (string? value) {
    var pairs = parse_pairs (value);
    foreach (var key in AGENT_FREEZE_KEYS) {
        var found = get_pair (pairs, key);
        if (found != null) {
            return found.strip () != "0";
        }
    }
    return true;
}

/* The agent line with filesystem freezing set, the rest kept. The default
 * (on) is written as no key at all. */
public string set_agent_freeze (string? value, bool freeze, PveVersion version) {
    var pairs = parse_pairs (value);
    if (pairs.length == 0) {
        pairs = { new Pair ("enabled", "0") };
    } else {
        var all_positional = true;
        foreach (var pair in pairs) {
            if (pair.key != null) {
                all_positional = false;
            }
        }
        if (all_positional) {
            Pair[] renamed = { new Pair ("enabled", pairs[0].value) };
            for (int i = 1; i < pairs.length; i++) {
                renamed += pairs[i];
            }
            pairs = renamed;
        }
    }
    string? key = null;
    foreach (var candidate in AGENT_FREEZE_KEYS) {
        if (get_pair (pairs, candidate) != null) {
            key = candidate;
            break;
        }
    }
    if (key == null) {
        key = version.at_least (9, 2) ? "freeze-fs" : "freeze-fs-on-backup";
    }
    foreach (var other in AGENT_FREEZE_KEYS) {
        if (other != key) {
            pairs = set_pair (pairs, other, null);
        }
    }
    pairs = set_pair (pairs, key, freeze ? null : "0");
    if (pairs.length == 1 && pairs[0].key == "enabled") {
        return pairs[0].value;
    }
    return render_pairs (pairs);
}

// -- processor ----------------------------------------------------------

/* What a VM with no cpu line runs as on PVE 8 and later. */
public const string DEFAULT_CPU_MODEL = "x86-64-v2-AES";

/* Models that belong to no vendor. PVE 9.1's nested-virt flag is vendor
 * specific, so it means nothing on these. */
public const string[] GENERIC_CPU_MODELS = { "kvm32", "kvm64", "qemu32", "qemu64" };

public const string NESTED_VIRT_FLAG = "nested-virt";

public string cpu_model (string? value) {
    var pairs = parse_pairs (value);
    var model = get_pair (pairs, "cputype");
    if (model == null) {
        foreach (var pair in pairs) {
            if (pair.key == null) {
                model = pair.value;
                break;
            }
        }
    }
    return model == null || model == "" ? DEFAULT_CPU_MODEL : model;
}

public bool nested_virt_applies (string? model) {
    var name = (model ?? "").strip ();
    return name != "" && !(name in GENERIC_CPU_MODELS) && !name.has_prefix ("x86-64-v");
}

/* The flags= list of a cpu line, as written: "+aes", "-pcid". */
public string[] cpu_flags (string? value) {
    string[] flags = {};
    var raw = get_pair (parse_pairs (value), "flags", "");
    foreach (var part in raw.split (";")) {
        var flag = part.strip ();
        if (flag != "") {
            flags += flag;
        }
    }
    return flags;
}

/* 1 for +name, 0 for -name, -1 when the line leaves it to the model. */
public int cpu_flag (string? value, string name) {
    foreach (var flag in cpu_flags (value)) {
        if (flag.length > 1 && flag.substring (1) == name) {
            if (flag[0] == '+') {
                return 1;
            }
            if (flag[0] == '-') {
                return 0;
            }
        }
    }
    return -1;
}

/* The cpu line with one flag set on (1), off (0) or left to the model (-1). */
public string set_cpu_flag (string? value, string name, int state) {
    var pairs = parse_pairs (value);
    if (pairs.length == 0) {
        pairs = { new Pair (null, DEFAULT_CPU_MODEL) };
    }
    string[] flags = {};
    foreach (var flag in cpu_flags (value)) {
        if (flag.length < 2 || flag.substring (1) != name) {
            flags += flag;
        }
    }
    if (state >= 0) {
        flags += (state == 1 ? "+" : "-") + name;
    }
    pairs = set_pair (pairs, "flags", flags.length > 0 ? string.joinv (";", flags) : null);
    return render_pairs (pairs);
}

}
