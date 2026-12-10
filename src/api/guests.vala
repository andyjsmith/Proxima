/* Building and reading a guest's configuration: what creation, the disks
 * dialog, backups and restore need, kept free of GTK so it can be tested.
 *
 * Proxmox describes a disk as one property string -- "local-lvm:vm-100-disk-0,
 * size=32G,iothread=1" -- under a key whose name is its bus and slot. Creating
 * one uses the same string with "<storage>:<size in GiB>" where the volume
 * goes. Everything here speaks in those strings. */

namespace Proxima.GuestConfig {

// -- sizes -------------------------------------------------------------------

/* "32G", "512M", "1.5T", "2048" (bytes) -> bytes; -1 when unreadable. */
public int64 parse_size (string? text) {
    if (text == null) {
        return -1;
    }
    var value = text.strip ();
    if (value == "") {
        return -1;
    }
    int64 multiplier = 1;
    var last = value[value.length - 1].toupper ();
    switch (last) {
    case 'K': multiplier = 1024; break;
    case 'M': multiplier = 1024 * 1024; break;
    case 'G': multiplier = 1024 * 1024 * 1024; break;
    case 'T': multiplier = (int64) 1024 * 1024 * 1024 * 1024; break;
    }
    if (multiplier != 1) {
        value = value.substring (0, value.length - 1);
    }
    double number;
    if (!double.try_parse (value, out number) || number < 0) {
        return -1;
    }
    return (int64) (number * multiplier);
}

/* A memory amount as typed: a plain number is MiB, as Proxmox counts
 * memory; otherwise K, M, G or T with an optional B or iB ("4G", "4 GB",
 * "1.5GiB", "512m"). Whole MiB, or -1 if it is not a size. */
public int64 parse_mib (string? text) {
    var value = (text ?? "").strip ().down ().replace (" ", "");
    if (value == "") {
        return -1;
    }
    if (value.has_suffix ("ib")) {
        value = value.substring (0, value.length - 2);
    } else if (value.has_suffix ("b")) {
        value = value.substring (0, value.length - 1);
    }
    double scale = 1;   // MiB
    if (value != "") {
        switch (value[value.length - 1]) {
        case 'k': scale = 1.0 / 1024; break;
        case 'm': scale = 1; break;
        case 'g': scale = 1024; break;
        case 't': scale = 1024 * 1024; break;
        default: scale = 0; break;
        }
        if (scale != 0) {
            value = value.substring (0, value.length - 1);
        } else {
            scale = 1;
        }
    }
    if (value == "") {
        return -1;
    }
    double number;
    if (!double.try_parse (value, out number) || number < 0) {
        return -1;
    }
    return (int64) Math.round (number * scale);
}

/* Bytes as Proxmox writes a size: the largest unit that divides evenly. */
public string proxmox_size (int64 bytes) {
    string[] units = { "T", "G", "M", "K" };
    int64[] factors = { (int64) 1 << 40, 1 << 30, 1 << 20, 1 << 10 };
    for (int i = 0; i < units.length; i++) {
        if (bytes >= factors[i] && bytes % factors[i] == 0) {
            return "%lld%s".printf (bytes / factors[i], units[i]);
        }
    }
    return bytes.to_string ();
}

/* For people: one decimal at most, GiB and up. */
public string human_size (int64 bytes) {
    if (bytes < 0) {
        return "?";
    }
    string[] units = { "B", "KiB", "MiB", "GiB", "TiB" };
    double value = bytes;
    int unit = 0;
    while (value >= 1024 && unit < units.length - 1) {
        value /= 1024;
        unit++;
    }
    if (unit == 0 || value >= 100 || value == Math.floor (value)) {
        return "%.0f %s".printf (value, units[unit]);
    }
    return "%.1f %s".printf (value, units[unit]);
}

// -- volumes -----------------------------------------------------------------

/* "local-lvm:vm-100-disk-0" -> "local-lvm"; "" for a path or "none". */
public string storage_of (string? volid) {
    if (volid == null) {
        return "";
    }
    var colon = volid.index_of_char (':');
    if (colon <= 0 || volid.has_prefix ("/")) {
        return "";
    }
    return volid.substring (0, colon);
}

/* "local:iso/debian.iso" -> "debian.iso": the name a list shows. */
public string volume_name (string? volid) {
    if (volid == null) {
        return "";
    }
    var colon = volid.index_of_char (':');
    var rest = colon >= 0 ? volid.substring (colon + 1) : volid;
    var slash = rest.last_index_of_char ('/');
    return slash >= 0 ? rest.substring (slash + 1) : rest;
}

// -- the disks a config holds ------------------------------------------------

public enum DriveKind {
    DISK,
    CDROM,
    EFI,
    TPM,
    CLOUDINIT,
    UNUSED,
    ROOTFS,
    MOUNTPOINT;

    public string label () {
        switch (this) {
        case CDROM: return "CD/DVD drive";
        case EFI: return "EFI disk";
        case TPM: return "TPM state";
        case CLOUDINIT: return "Cloud-Init drive";
        case UNUSED: return "Unused disk";
        case ROOTFS: return "Root disk";
        case MOUNTPOINT: return "Mount point";
        default: return "Hard disk";
        }
    }
}

public class Drive : Object {
    public string key;          // scsi0, ide2, efidisk0, unused0, rootfs, mp1
    public DriveKind kind;
    public string volume;       // the first, keyless part
    public Devices.Pair[] pairs;
    public string raw;

    public Drive (string key, string raw, bool container) {
        this.key = key;
        this.raw = raw;
        pairs = Devices.parse_pairs (raw);
        volume = "";
        foreach (var pair in pairs) {
            if (pair.key == null) {
                volume = pair.value;
                break;
            }
        }
        if (volume == "") {
            // A mount point names its volume volume=..., and some configs
            // spell a disk's file= out too.
            volume = Devices.get_pair (pairs, "volume") ?? Devices.get_pair (pairs, "file") ?? "";
        }
        kind = classify (key, pairs, volume, container);
    }

    private static DriveKind classify (string key, Devices.Pair[] pairs, string volume, bool container) {
        if (key.has_prefix ("unused")) {
            return DriveKind.UNUSED;
        }
        if (container) {
            return key == "rootfs" ? DriveKind.ROOTFS : DriveKind.MOUNTPOINT;
        }
        if (key == "efidisk0") {
            return DriveKind.EFI;
        }
        if (key == "tpmstate0") {
            return DriveKind.TPM;
        }
        if (Devices.get_pair (pairs, "media") == "cdrom") {
            return volume.contains ("cloudinit") ? DriveKind.CLOUDINIT : DriveKind.CDROM;
        }
        return DriveKind.DISK;
    }

    public string storage { owned get { return storage_of (volume); } }
    public string? size { owned get { return Devices.get_pair (pairs, "size"); } }
    public int64 size_bytes { get { return parse_size (size); } }

    public string bus {
        owned get {
            var i = 0;
            while (i < key.length && key[i].isalpha ()) {
                i++;
            }
            return key.substring (0, i);
        }
    }

    /* A disk whose data lives on a storage, as opposed to a passed-through
     * device or an empty drive: only those can be resized or moved. */
    public bool on_storage {
        get {
            return volume != "" && volume != "none" && storage != ""
                && (kind == DriveKind.DISK || kind == DriveKind.ROOTFS || kind == DriveKind.MOUNTPOINT
                    || kind == DriveKind.EFI || kind == DriveKind.TPM || kind == DriveKind.UNUSED);
        }
    }

    public bool resizable {
        get {
            return on_storage && (kind == DriveKind.DISK || kind == DriveKind.ROOTFS || kind == DriveKind.MOUNTPOINT);
        }
    }
}

public const string[] VM_BUSES = { "scsi", "virtio", "sata", "ide" };

/* The highest slot index each bus accepts. */
public int bus_slots (string bus) {
    switch (bus) {
    case "ide": return 4;
    case "sata": return 6;
    case "scsi": return 31;
    case "virtio": return 16;
    case "mp": return 256;
    case "unused": return 256;
    default: return 0;
    }
}

private bool is_drive_key (string key, bool container) {
    if (key.has_prefix ("unused")) {
        return true;
    }
    if (container) {
        return key == "rootfs" || (key.has_prefix ("mp") && key.length > 2 && key[2].isdigit ());
    }
    if (key == "efidisk0" || key == "tpmstate0") {
        return true;
    }
    foreach (var bus in VM_BUSES) {
        if (key.has_prefix (bus) && key.length > bus.length) {
            var rest = key.substring (bus.length);
            int64 n;
            if (int64.try_parse (rest, out n) && n >= 0 && n < bus_slots (bus)) {
                return true;
            }
        }
    }
    return false;
}

/* Every drive in a config, in a stable order: buses as the web UI lists
 * them, slots numerically. */
public Drive[] drives (JsonValue? config, bool container) {
    Drive[] found = {};
    if (config == null || !config.is_object) {
        return found;
    }
    foreach (var key in config.keys ()) {
        if (is_drive_key (key, container)) {
            var value = config.get (key);
            if (value != null && value.is_string) {
                found += new Drive (key, value.as_string (), container);
            }
        }
    }
    // Insertion sort by (rank of bus, slot).
    for (int i = 1; i < found.length; i++) {
        var current = found[i];
        int j = i - 1;
        while (j >= 0 && compare_keys (found[j].key, current.key) > 0) {
            found[j + 1] = found[j];
            j--;
        }
        found[j + 1] = current;
    }
    return found;
}

private int key_rank (string key) {
    string[] order = { "rootfs", "mp", "ide", "sata", "scsi", "virtio", "efidisk", "tpmstate", "unused" };
    for (int i = 0; i < order.length; i++) {
        if (key.has_prefix (order[i])) {
            return i;
        }
    }
    return order.length;
}

private int64 key_slot (string key) {
    var i = 0;
    while (i < key.length && !key[i].isdigit ()) {
        i++;
    }
    return i < key.length ? int64.parse (key.substring (i)) : 0;
}

private int compare_keys (string a, string b) {
    var ra = key_rank (a);
    var rb = key_rank (b);
    if (ra != rb) {
        return ra - rb;
    }
    var sa = key_slot (a);
    var sb = key_slot (b);
    return sa < sb ? -1 : (sa > sb ? 1 : 0);
}

/* The first unused slot on a bus ("scsi1"), or null when the bus is full. */
public string? free_slot (JsonValue? config, string bus) {
    var limit = bus_slots (bus);
    for (int i = 0; i < limit; i++) {
        var key = "%s%d".printf (bus, i);
        if (config == null || !config.has (key)) {
            return key;
        }
    }
    return null;
}

// -- boot order --------------------------------------------------------------

/* The devices in "order=scsi0;ide2;net0". Older configs ("boot=cdn",
 * "bootdisk=scsi0") read as nothing: the dialog then offers every device,
 * and saving writes the new form. */
public string[] boot_order (JsonValue? config) {
    string[] order = {};
    if (config == null) {
        return order;
    }
    var boot = config.get_str ("boot");
    var pairs = Devices.parse_pairs (boot);
    var value = Devices.get_pair (pairs, "order");
    if (value == null) {
        return order;
    }
    foreach (var part in value.split (";")) {
        var item = part.strip ();
        if (item != "") {
            order += item;
        }
    }
    return order;
}

public string render_boot_order (string[] devices) {
    return "order=" + string.joinv (";", devices);
}

/* What can be booted from: disks, CD drives, and network devices. */
public string[] bootable_devices (JsonValue? config) {
    string[] devices = {};
    foreach (var drive in drives (config, false)) {
        if (drive.kind == DriveKind.DISK || drive.kind == DriveKind.CDROM) {
            devices += drive.key;
        }
    }
    foreach (var slot in Devices.nic_slots (config)) {
        devices += slot;
    }
    // Passed-through PCI devices can boot too (an HBA, a NIC with PXE).
    if (config != null) {
        for (int i = 0; i < 16; i++) {
            if (config.has ("hostpci%d".printf (i))) {
                devices += "hostpci%d".printf (i);
            }
        }
    }
    return devices;
}

// -- creating a VM -----------------------------------------------------------

public class Choice {
    public string id;
    public string label;
    public Choice (string id, string label) {
        this.id = id;
        this.label = label;
    }
}

/* Proxmox's ostype values, in the web UI's order. */
public Choice[] os_types () {
    return {
        new Choice ("l26", "Linux 6.x - 2.6 kernel"),
        new Choice ("l24", "Linux 2.4 kernel"),
        new Choice ("win11", "Windows 11/2022/2025"),
        new Choice ("win10", "Windows 10/2016/2019"),
        new Choice ("win8", "Windows 8.x/2012/2012r2"),
        new Choice ("win7", "Windows 7/2008r2"),
        new Choice ("wvista", "Windows Vista/2008"),
        new Choice ("wxp", "Windows XP/2003"),
        new Choice ("w2k", "Windows 2000"),
        new Choice ("solaris", "Solaris"),
        new Choice ("other", "Other"),
    };
}

public bool is_windows (string ostype) {
    return ostype.has_prefix ("w");
}

/* Windows 11 refuses to install without Secure Boot and a TPM. */
public bool wants_uefi_and_tpm (string ostype) {
    return ostype == "win11";
}

/* The web UI's operating system choice: a type, then a version of it. */
public const string[,] OS_FAMILIES = {
    { "linux", "Linux" }, { "windows", "Microsoft Windows" }, { "solaris", "Solaris Kernel" }, { "other", "Other" },
};

public Choice[] os_versions (string family) {
    switch (family) {
    case "linux":
        return { new Choice ("l26", "6.x - 2.6 Kernel"), new Choice ("l24", "2.4 Kernel") };
    case "windows":
        return {
            new Choice ("win11", "11/2022/2025"), new Choice ("win10", "10/2016/2019"),
            new Choice ("win8", "8.x/2012/2012r2"), new Choice ("win7", "7/2008r2"),
            new Choice ("wvista", "Vista/2008"), new Choice ("wxp", "XP/2003"), new Choice ("w2k", "2000"),
        };
    case "solaris":
        return { new Choice ("solaris", "-") };
    default:
        return { new Choice ("other", "-") };
    }
}

public string os_family (string ostype) {
    if (ostype == "l26" || ostype == "l24") {
        return "linux";
    }
    if (is_windows (ostype)) {
        return "windows";
    }
    return ostype == "solaris" ? "solaris" : "other";
}

/* Storage types that keep disks as files, and so offer a choice of format. */
public bool file_storage (string type) {
    return type in new string[] { "dir", "nfs", "cifs", "glusterfs", "cephfs", "btrfs" };
}

/* One disk of a new VM, with the web UI's defaults. */
public class DiskSpec : Object {
    public string bus = "scsi";
    public int index = 0;
    public string storage = "";
    public int gib = 32;
    public string format = "";      // "" = the storage's own; raw, qcow2 or vmdk on file storage
    public string cache = "";       // "" = Proxmox's default (no cache)
    public bool discard = false;
    public bool iothread = true;
    public bool ssd = false;
    public bool read_only = false;
    public bool backup = true;
    public bool replicate = true;
    public string aio = "";         // "" = io_uring; native or threads

    public string key { owned get { return "%s%d".printf (bus, index); } }

    /* The disk string a create call takes: "<storage>:<GiB>,options". */
    public string value (string scsihw) {
        var parts = new StringBuilder ();
        parts.append_printf ("%s:%d", storage, gib);
        if (format != "") {
            parts.append_printf (",format=%s", format);
        }
        if (cache != "") {
            parts.append_printf (",cache=%s", cache);
        }
        if (discard) {
            parts.append (",discard=on");
        }
        // ssd= and iothread= mean nothing on some buses; ro= only on SCSI
        // and VirtIO.
        if (ssd && bus != "virtio") {
            parts.append (",ssd=1");
        }
        if (iothread && (bus == "virtio" || (bus == "scsi" && scsihw == "virtio-scsi-single"))) {
            parts.append (",iothread=1");
        }
        if (read_only && (bus == "scsi" || bus == "virtio")) {
            parts.append (",ro=1");
        }
        if (!backup) {
            parts.append (",backup=0");
        }
        if (!replicate) {
            parts.append (",replicate=0");
        }
        if (aio != "") {
            parts.append_printf (",aio=%s", aio);
        }
        return parts.str;
    }
}

/* One network device: the parts VMs and containers share. */
public class NicSpec : Object {
    public string bridge = "vmbr0";     // "" = no network
    public string model = "virtio";     // VMs only
    public int vlan = -1;
    public bool firewall = true;
    public bool disconnected = false;
    public string mac = "";             // "" = generated
    public int mtu = 0;                 // 0 = the bridge's
    public double rate = 0;             // MB/s, 0 = unlimited
    public int queues = 0;              // VMs only, 0 = off

    /* A VM's net0: "virtio=<mac>,bridge=vmbr0,...". */
    public string vm_value () {
        var value = mac != "" ? "%s=%s,bridge=%s".printf (model, mac, bridge) : "%s,bridge=%s".printf (model, bridge);
        return value + extras (true);
    }

    public string extras (bool vm) {
        var value = new StringBuilder ();
        if (firewall) {
            value.append (",firewall=1");
        }
        if (disconnected) {
            value.append (",link_down=1");
        }
        if (vlan > 0) {
            value.append_printf (",tag=%d", vlan);
        }
        if (mtu > 0) {
            value.append_printf (",mtu=%d", mtu);
        }
        if (rate > 0) {
            value.append_printf (",rate=%s", JsonValue.format_double (rate));
        }
        if (vm && queues > 0) {
            value.append_printf (",queues=%d", queues);
        }
        return value.str;
    }
}

public class VmSpec : Object {
    public int64 vmid;
    public string name = "";
    public string ostype = "l26";
    public string? iso = null;          // volid, or null for no media
    public bool physical_cd = false;   // the host's drive instead of an ISO
    public string? virtio_iso = null;   // the VirtIO drivers ISO, as a second CD
    public string machine = "q35";      // "" for i440fx
    public string bios = "seabios";     // or "ovmf"
    public string? efi_storage = null;
    public bool secure_boot_keys = true;
    public string? tpm_storage = null;
    public string scsihw = "virtio-scsi-single";
    public string vga = "";             // "" = Proxmox's default
    public bool agent = true;
    public GenericArray<DiskSpec> disks = new GenericArray<DiskSpec> ();
    public int sockets = 1;
    public int cores = 2;
    public string cpu = Devices.DEFAULT_CPU_MODEL;
    public int64 memory_mib = 2048;
    public int64 balloon_min_mib = -1;  // -1 = leave ballooning as default
    public NicSpec? nic = new NicSpec ();
    public bool onboot = false;
    public bool start = false;
    public string tags = "";
    public string? pool = null;

    /* The installer CD sits on ide2, where the web UI puts it; the driver
     * CD on the first IDE (or SATA) slot no disk has taken. */
    public string? virtio_slot () {
        string[] taken = { "ide2" };
        foreach (var disk in disks.data) {
            taken += disk.key;
        }
        foreach (var slot in new string[] { "ide0", "ide1", "ide3", "sata0", "sata1", "sata2", "sata3" }) {
            if (!(slot in taken)) {
                return slot;
            }
        }
        return null;
    }

    public FormData to_form () {
        var data = new FormData ();
        data.add_int ("vmid", vmid);
        if (name != "") {
            data.add ("name", name);
        }
        data.add ("ostype", ostype);
        if (machine != "") {
            data.add ("machine", machine);
        }
        data.add ("bios", bios);
        if (bios == "ovmf" && efi_storage != null && efi_storage != "") {
            data.add ("efidisk0", "%s:1,efitype=4m,pre-enrolled-keys=%d".printf (efi_storage,
                                                                                 secure_boot_keys ? 1 : 0));
        }
        if (tpm_storage != null && tpm_storage != "") {
            data.add ("tpmstate0", "%s:1,version=v2.0".printf (tpm_storage));
        }
        data.add ("scsihw", scsihw);
        if (vga != "") {
            data.add ("vga", vga);
        }
        if (agent) {
            data.add ("agent", "1");
        }
        string[] boot = {};
        foreach (var disk in disks.data) {
            if (disk.storage == "") {
                continue;
            }
            data.add (disk.key, disk.value (scsihw));
            if (boot.length == 0) {
                // The first disk boots; the rest are data.
                boot += disk.key;
            }
        }
        if (physical_cd) {
            data.add ("ide2", "cdrom,media=cdrom");
            boot += "ide2";
        } else if (iso != null && iso != "") {
            data.add ("ide2", "%s,media=cdrom".printf (iso));
            boot += "ide2";
        }
        if (virtio_iso != null && virtio_iso != "") {
            var slot = virtio_slot ();
            if (slot != null) {
                data.add (slot, "%s,media=cdrom".printf (virtio_iso));
            }
        }
        data.add_int ("sockets", sockets);
        data.add_int ("cores", cores);
        data.add ("cpu", cpu);
        data.add_int ("memory", memory_mib);
        if (balloon_min_mib >= 0) {
            data.add_int ("balloon", balloon_min_mib);
        }
        if (nic != null && nic.bridge != "") {
            data.add ("net0", nic.vm_value ());
            boot += "net0";
        }
        if (boot.length > 0) {
            data.add ("boot", render_boot_order (boot));
        }
        if (onboot) {
            data.add_int ("onboot", 1);
        }
        if (tags.strip () != "") {
            data.add ("tags", normalise_tags (tags));
        }
        if (pool != null && pool != "") {
            data.add ("pool", pool);
        }
        if (start) {
            data.add_int ("start", 1);
        }
        return data;
    }
}

// -- creating a container ----------------------------------------------------

public class CtSpec : Object {
    public int64 vmid;
    public string hostname = "";
    public string template = "";        // ostemplate volid
    public bool unprivileged = true;
    public bool nesting = true;
    public string password = "";
    public string ssh_keys = "";
    public string storage = "";
    public int disk_gib = 8;
    public int cores = 1;
    public int64 memory_mib = 512;
    public int64 swap_mib = 512;
    public NicSpec? nic = new NicSpec ();
    public string ipv4 = "dhcp";        // "dhcp", "" (none), or CIDR
    public string gateway4 = "";
    public string ipv6 = "";            // "dhcp", "auto", "", or CIDR
    public string gateway6 = "";
    public string dns_domain = "";
    public string dns_servers = "";
    public bool onboot = false;
    public bool start = false;
    public string tags = "";
    public string? pool = null;

    public string nic_value () {
        var value = "name=eth0";
        if (nic.mac != "") {
            value += ",hwaddr=%s".printf (nic.mac);
        }
        value += ",bridge=%s".printf (nic.bridge);
        if (ipv4 != "") {
            value += ",ip=%s".printf (ipv4);
            if (ipv4 != "dhcp" && gateway4 != "") {
                value += ",gw=%s".printf (gateway4);
            }
        }
        if (ipv6 != "") {
            value += ",ip6=%s".printf (ipv6);
            if (ipv6 != "dhcp" && ipv6 != "auto" && gateway6 != "") {
                value += ",gw6=%s".printf (gateway6);
            }
        }
        return value + nic.extras (false);
    }

    public FormData to_form () {
        var data = new FormData ();
        data.add_int ("vmid", vmid);
        data.add ("ostemplate", template);
        if (hostname != "") {
            data.add ("hostname", hostname);
        }
        data.add ("rootfs", "%s:%d".printf (storage, disk_gib));
        data.add_int ("unprivileged", unprivileged ? 1 : 0);
        if (nesting) {
            data.add ("features", "nesting=1");
        }
        if (password != "") {
            data.add ("password", password);
        }
        if (ssh_keys.strip () != "") {
            data.add ("ssh-public-keys", ssh_keys.strip () + "\n");
        }
        data.add_int ("cores", cores);
        data.add_int ("memory", memory_mib);
        data.add_int ("swap", swap_mib);
        if (nic != null && nic.bridge != "") {
            data.add ("net0", nic_value ());
        }
        if (dns_domain.strip () != "") {
            data.add ("searchdomain", dns_domain.strip ());
        }
        if (dns_servers.strip () != "") {
            data.add ("nameserver", dns_servers.strip ());
        }
        if (onboot) {
            data.add_int ("onboot", 1);
        }
        if (tags.strip () != "") {
            data.add ("tags", normalise_tags (tags));
        }
        if (pool != null && pool != "") {
            data.add ("pool", pool);
        }
        if (start) {
            data.add_int ("start", 1);
        }
        return data;
    }
}

// -- validation --------------------------------------------------------------

/* A CIDR address Proxmox will take for ip=: a.b.c.d/n, or IPv6 with /n. */
public bool valid_cidr (string text, bool v6) {
    var slash = text.index_of_char ('/');
    if (slash <= 0) {
        return false;
    }
    int64 bits;
    if (!int64.try_parse (text.substring (slash + 1), out bits)) {
        return false;
    }
    var address = text.substring (0, slash);
    var parsed = new InetAddress.from_string (address);
    if (parsed == null) {
        return false;
    }
    var family_ok = v6 ? parsed.family == SocketFamily.IPV6 : parsed.family == SocketFamily.IPV4;
    return family_ok && bits >= 0 && bits <= (v6 ? 128 : 32);
}

public bool valid_ip (string text, bool v6) {
    var parsed = new InetAddress.from_string (text);
    return parsed != null && (v6 ? parsed.family == SocketFamily.IPV6 : parsed.family == SocketFamily.IPV4);
}

/* Tags as Proxmox stores them: separated by ';', lower-case, no spaces. */
public string normalise_tags (string text) {
    string[] tags = {};
    foreach (var part in text.replace (",", ";").replace (" ", ";").split (";")) {
        var tag = part.strip ().down ();
        if (tag != "" && !(tag in tags)) {
            tags += tag;
        }
    }
    return string.joinv (";", tags);
}

/* Tag names Proxmox accepts: letters, digits and - _ + . , starting with a
 * letter, digit or underscore. */
public bool valid_tag (string tag) {
    if (tag == "") {
        return false;
    }
    for (int i = 0; i < tag.length; i++) {
        var c = tag[i];
        if (!(c.isalnum () || c == '-' || c == '_' || c == '+' || c == '.')) {
            return false;
        }
        if (i == 0 && !(c.isalnum () || c == '_')) {
            return false;
        }
    }
    return true;
}

// -- backups -----------------------------------------------------------------

/* "vzdump-qemu-100-2026_12_08-10_00_00.vma.zst" -> qemu; the content rows
 * carry the vmid but not always the kind. */
public string backup_kind (string volid) {
    var name = volume_name (volid);
    if (name.has_prefix ("vzdump-lxc-") || volid.contains (":backup/ct/")) {
        return "lxc";
    }
    return "qemu";
}

}

/* Storage types and what each can hold, for storage definitions. */
namespace Proxima.StorageTypes {
    public const string[,] KINDS = {
        { "dir", "Directory" },
        { "nfs", "NFS" },
        { "cifs", "SMB/CIFS" },
        { "pbs", "Proxmox Backup Server" },
        { "lvm", "LVM" },
        { "lvmthin", "LVM-Thin" },
        { "zfspool", "ZFS" },
        { "btrfs", "BTRFS" },
        { "iscsi", "iSCSI" },
    };

    public const string[,] CONTENT = {
        { "images", "Disk image" },
        { "rootdir", "Container" },
        { "iso", "ISO image" },
        { "vztmpl", "Container template" },
        { "backup", "VZDump backup file" },
        { "snippets", "Snippets" },
        { "import", "Import" },
    };

    public string label (string kind) {
        for (int i = 0; i < KINDS.length[0]; i++) {
            if (KINDS[i, 0] == kind) {
                return KINDS[i, 1];
            }
        }
        return kind;
    }

    /* What a type can hold. */
    public string[] content_for (string kind) {
        switch (kind) {
        case "dir":
        case "nfs":
        case "cifs":
        case "btrfs":
            return { "images", "rootdir", "iso", "vztmpl", "backup", "snippets", "import" };
        case "pbs":
            return { "backup" };
        case "iscsi":
            return { "images" };
        default:
            return { "images", "rootdir" };
        }
    }

    /* "keep-last=3,keep-daily=7" from the spins' values; "" keeps all. */
    public string prune_value (int64[] values) {
        string[] names = { "keep-last", "keep-hourly", "keep-daily", "keep-weekly", "keep-monthly", "keep-yearly" };
        string[] parts = {};
        for (int i = 0; i < names.length && i < values.length; i++) {
            if (values[i] > 0) {
                parts += "%s=%lld".printf (names[i], values[i]);
            }
        }
        return string.joinv (",", parts);
    }
}
