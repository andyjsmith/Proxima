/* Create a virtual machine, laid out as the web UI's wizard is: General, OS,
 * System, Disks, CPU, Memory, Network, Confirm, walked through with Next
 * and finished from the confirmation page. The defaults are the web UI's:
 * q35, VirtIO SCSI single, one 32 GiB disk with an IO thread, 2 cores,
 * 2 GiB, VirtIO on vmbr0 with the firewall on. Choosing Windows 11 switches
 * on UEFI and a TPM, which its installer will not run without. */

namespace Proxima {

/* A network device's fields, for a VM or a container. */
public class NicForm : Object {
    public BridgePicker bridge;
    public Gtk.ComboBoxText? model;
    public Gtk.SpinButton vlan;
    public Gtk.CheckButton firewall;
    public Gtk.CheckButton disconnect;
    public Gtk.Entry mac;
    public Gtk.SpinButton mtu;
    public Gtk.SpinButton rate;
    public Gtk.SpinButton? queues;
    public signal void changed ();

    public NicForm (ProxmoxApi api, FormGrid grid, bool vm) {
        bridge = new BridgePicker (api);
        bridge.changed.connect (() => changed ());
        grid.add_row ("Bridge", bridge);
        vlan = Forms.spin (0, 4094, 1, 0);
        vlan.tooltip_text = "0 for no VLAN tag";
        grid.add_row ("VLAN tag", vlan, "0 for none");
        if (vm) {
            model = Forms.choices ({
                { "virtio", "VirtIO (paravirtualized)" },
                { "e1000", "Intel E1000" },
                { "e1000e", "Intel E1000E" },
                { "rtl8139", "Realtek RTL8139" },
                { "vmxnet3", "VMware vmxnet3" },
            }, "virtio");
            grid.add_row ("Model", model);
        }
        mac = new Gtk.Entry ();
        mac.placeholder_text = "auto";
        mac.changed.connect (() => changed ());
        grid.add_row ("MAC address", mac);
        firewall = new Gtk.CheckButton.with_label ("Firewall");
        firewall.active = true;
        grid.add_wide (firewall);
        disconnect = new Gtk.CheckButton.with_label ("Disconnect");
        grid.add_wide (disconnect, "Create the device with its link down, as if unplugged");
        mtu = Forms.spin (0, 65520, 1, 0);
        grid.add_row ("MTU", mtu, "0 for the bridge's; 1 (VMs) also means the bridge's");
        rate = Forms.spin (0, 10240, 1, 0);
        rate.digits = 1;
        grid.add_row ("Rate limit (MB/s)", rate, "0 for unlimited");
        if (vm) {
            queues = Forms.spin (0, 64, 1, 0);
            grid.add_row ("Multiqueue", queues, "Packet queues for VirtIO; 0 for off");
        }
    }

    public void set_sensitive (bool on) {
        foreach (var widget in new Gtk.Widget[] { bridge, vlan, firewall, disconnect, mac, mtu, rate }) {
            widget.sensitive = on;
        }
        if (model != null) {
            model.sensitive = on;
        }
        if (queues != null) {
            queues.sensitive = on && model.active_id == "virtio";
        }
    }

    public string? problem () {
        var text = mac.text.strip ();
        if (text != "" && !Devices.valid_mac (text)) {
            return "That is not a MAC address: six pairs of hex digits, such as BC:24:11:12:34:56.";
        }
        if (bridge.bridge == "") {
            return "Choose a bridge.";
        }
        return null;
    }

    public GuestConfig.NicSpec spec () {
        var nic = new GuestConfig.NicSpec ();
        nic.bridge = bridge.bridge;
        nic.model = model != null ? (model.active_id ?? "virtio") : "";
        nic.vlan = (int) vlan.value;
        nic.firewall = firewall.active;
        nic.disconnected = disconnect.active;
        nic.mac = mac.text.strip ().up ();
        nic.mtu = (int) mtu.value;
        nic.rate = rate.value;
        nic.queues = queues != null && queues.sensitive ? (int) queues.value : 0;
        return nic;
    }
}

/* The parameters a wizard will send, as the web UI's Confirm page lists
 * them. */
public class ParameterList : Gtk.ScrolledWindow {
    private Gtk.ListStore store;

    public ParameterList () {
        store = new Gtk.ListStore (2, typeof (string), typeof (string));
        var view = new Gtk.TreeView.with_model (store);
        view.append_column (new Gtk.TreeViewColumn.with_attributes ("Key", new Gtk.CellRendererText (), "text", 0));
        var value = new Gtk.CellRendererText ();
        value.ellipsize = Pango.EllipsizeMode.END;
        var column = new Gtk.TreeViewColumn.with_attributes ("Value", value, "text", 1);
        column.expand = true;
        view.append_column (column);
        view.tooltip_column = 1;
        shadow_type = Gtk.ShadowType.IN;
        vexpand = true;
        height_request = 260;
        add (view);
    }

    public void show_form (FormData form, string[] hidden = {}) {
        store.clear ();
        for (uint i = 0; i < form.length; i++) {
            var name = form.name_at (i);
            Gtk.TreeIter iter;
            store.append (out iter);
            store.set (iter, 0, name, 1, name in hidden ? "********" : form.value_at (i));
        }
    }
}

public class CreateVmDialog : Wizard {
    private ProxmoxApi api;

    private NodePicker node_picker;
    private Gtk.Entry vmid_entry;
    private Gtk.Entry name_entry;
    private Gtk.ComboBoxText pool_combo;
    private Gtk.Entry tags_entry;
    private Gtk.CheckButton onboot_check;

    private Gtk.RadioButton media_iso;
    private Gtk.RadioButton media_cdrom;
    private Gtk.RadioButton media_none;
    private StoragePicker iso_storage;
    private VolumePicker iso_picker;
    private Gtk.ComboBoxText os_family;
    private Gtk.ComboBoxText os_version;
    private Gtk.CheckButton virtio_check;
    private StoragePicker virtio_storage;
    private VolumePicker virtio_picker;
    private Gtk.Widget[] virtio_rows = {};

    private Gtk.ComboBoxText vga_combo;
    private Gtk.ComboBoxText machine_combo;
    private Gtk.ComboBoxText bios_combo;
    private StoragePicker efi_storage;
    private Gtk.CheckButton secure_keys;
    private Gtk.ComboBoxText scsihw_combo;
    private Gtk.CheckButton agent_check;
    private Gtk.CheckButton tpm_check;
    private StoragePicker tpm_storage;

    // Disks: a list on the left, the selected disk's fields on the right.
    private GenericArray<GuestConfig.DiskSpec> disks = new GenericArray<GuestConfig.DiskSpec> ();
    private Gtk.ListStore disk_store;
    private Gtk.TreeView disk_view;
    private Gtk.Box disk_editor;
    private bool binding = false;
    private Gtk.ComboBoxText bus_combo;
    private Gtk.SpinButton index_spin;
    private StoragePicker disk_storage;
    private Gtk.SpinButton size_spin;
    private Gtk.ComboBoxText format_combo;
    private Gtk.ComboBoxText cache_combo;
    private Gtk.CheckButton discard_check;
    private Gtk.CheckButton iothread_check;
    private Gtk.CheckButton ssd_check;
    private Gtk.CheckButton readonly_check;
    private Gtk.CheckButton backup_check;
    private Gtk.CheckButton skip_replication;
    private Gtk.ComboBoxText aio_combo;

    private Gtk.SpinButton sockets_spin;
    private Gtk.SpinButton cores_spin;
    private Gtk.ComboBoxText cpu_combo;
    private Gtk.Label total_cores;

    private Gtk.SpinButton memory_spin;
    private Gtk.CheckButton balloon_check;
    private Gtk.SpinButton balloon_spin;
    // Minimum memory follows Memory, as in the web UI, until it is edited.
    private bool balloon_edited = false;
    private bool balloon_following = false;

    private Gtk.CheckButton no_network;
    private NicForm nic;

    private ParameterList parameters;
    private Gtk.CheckButton start_check;

    public CreateVmDialog (Gtk.Window? parent, ProxmoxApi api, string node) {
        Object (title: "Create: Virtual Machine", transient_for: parent, modal: true, use_header_bar: 0);
        this.api = api;
        build (760, 560);
        node_picker = new NodePicker (api, node);
        add_page ("general", "General", general_page ());
        add_page ("os", "OS", os_page ());
        add_page ("system", "System", system_page ());
        add_page ("disks", "Disks", disks_page ());
        add_page ("cpu", "CPU", cpu_page ());
        add_page ("memory", "Memory", memory_page ());
        add_page ("network", "Network", network_page ());
        add_page ("confirm", "Confirm", confirm_page ());
        node_picker.changed.connect (load_for_node);
        Theme.decorate (this);
        add_disk ();
        start ();
        on_os_changed ();
        load_for_node ();
        load_nextid ();
        load_pools ();
        name_entry.grab_focus ();
    }

    // -- pages -----------------------------------------------------------

    private Gtk.Widget general_page () {
        var grid = new FormGrid ();
        grid.add_row ("Node", node_picker);
        vmid_entry = new Gtk.Entry ();
        vmid_entry.placeholder_text = "next free ID";
        vmid_entry.changed.connect (refresh);
        grid.add_row ("VM ID", vmid_entry);
        name_entry = new Gtk.Entry ();
        name_entry.changed.connect (refresh);
        grid.add_row ("Name", name_entry, "Letters, digits, hyphens and dots");
        pool_combo = new Gtk.ComboBoxText ();
        pool_combo.append ("", "None");
        pool_combo.active_id = "";
        grid.add_row ("Resource pool", pool_combo);
        tags_entry = new Gtk.Entry ();
        tags_entry.placeholder_text = "web, production";
        tags_entry.changed.connect (refresh);
        grid.add_row ("Tags", tags_entry, "Separate tags with commas or spaces");
        onboot_check = new Gtk.CheckButton.with_label ("Start at boot");
        grid.add_wide (onboot_check, "Start this VM when the node boots");
        return grid;
    }

    private Gtk.Widget os_page () {
        var grid = new FormGrid ();
        media_iso = new Gtk.RadioButton.with_label (null, "Use CD/DVD disc image file (iso)");
        media_iso.toggled.connect (sync);
        grid.add_wide (media_iso);
        iso_storage = new StoragePicker (api, "iso");
        iso_storage.changed.connect (() => iso_picker.load (node_picker.node, iso_storage.storage));
        grid.add_row ("Storage", iso_storage);
        iso_picker = new VolumePicker (api, "iso");
        iso_picker.changed.connect (refresh);
        grid.add_row ("ISO image", iso_picker, "Type to search the list");
        media_cdrom = new Gtk.RadioButton.with_label_from_widget (media_iso, "Use physical CD/DVD drive");
        grid.add_wide (media_cdrom);
        media_none = new Gtk.RadioButton.with_label_from_widget (media_iso, "Do not use any media");
        grid.add_wide (media_none);

        grid.add_heading ("Guest OS");
        os_family = Forms.choices (GuestConfig.OS_FAMILIES, "linux");
        os_family.changed.connect (() => {
            os_version.remove_all ();
            foreach (var choice in GuestConfig.os_versions (os_family.active_id ?? "linux")) {
                os_version.append (choice.id, choice.label);
            }
            os_version.active = 0;
        });
        grid.add_row ("Type", os_family);
        os_version = new Gtk.ComboBoxText ();
        foreach (var choice in GuestConfig.os_versions ("linux")) {
            os_version.append (choice.id, choice.label);
        }
        os_version.active_id = "l26";
        os_version.changed.connect (on_os_changed);
        grid.add_row ("Version", os_version, "Proxmox tunes timers, drivers and defaults to this");

        virtio_check = new Gtk.CheckButton.with_label ("Add additional drive for VirtIO drivers");
        virtio_check.toggled.connect (on_virtio_toggled);
        virtio_rows += grid.add_wide (virtio_check, "A second CD with the virtio-win drivers, which Windows "
                                                   + "needs to see VirtIO disks and network devices");
        virtio_storage = new StoragePicker (api, "iso");
        virtio_storage.changed.connect (() => {
            virtio_picker.load (node_picker.node, virtio_storage.storage, null);
        });
        virtio_rows += grid.add_row ("Storage", virtio_storage);
        virtio_picker = new VolumePicker (api, "iso");
        virtio_picker.changed.connect (refresh);
        virtio_rows += grid.add_row ("ISO image", virtio_picker, "virtio-win.iso from fedorapeople.org");
        return grid;
    }

    private Gtk.Widget system_page () {
        var grid = new FormGrid ();
        vga_combo = Forms.choices ({
            { "", "Default" }, { "std", "Standard VGA" }, { "vmware", "VMware compatible" },
            { "qxl", "SPICE" }, { "qxl2", "SPICE dual monitor" }, { "qxl3", "SPICE three monitors" },
            { "qxl4", "SPICE four monitors" }, { "serial0", "Serial terminal 0" },
            { "serial1", "Serial terminal 1" }, { "serial2", "Serial terminal 2" },
            { "serial3", "Serial terminal 3" }, { "virtio", "VirtIO-GPU" }, { "virtio-gl", "VirGL GPU" },
            { "none", "none" },
        }, "");
        grid.add_row ("Graphic card", vga_combo, "SPICE gives Proxima's console clipboard, audio and USB");
        machine_combo = Forms.choices ({ { "q35", "q35" }, { "", "Default (i440fx)" } }, "q35");
        grid.add_row ("Machine", machine_combo, "q35 is PCIe-based and what modern guests expect");
        bios_combo = Forms.choices ({ { "seabios", "Default (SeaBIOS)" }, { "ovmf", "OVMF (UEFI)" } }, "seabios");
        bios_combo.changed.connect (sync);
        grid.add_row ("BIOS", bios_combo);
        efi_storage = new StoragePicker (api, "images");
        grid.add_row ("EFI storage", efi_storage, "Where the UEFI variables are kept");
        secure_keys = new Gtk.CheckButton.with_label ("Pre-Enroll keys");
        secure_keys.active = true;
        grid.add_wide (secure_keys, "Microsoft's and the distributions' keys, so Secure Boot works out of the box");
        scsihw_combo = Forms.choices ({
            { "virtio-scsi-single", "VirtIO SCSI single" },
            { "virtio-scsi-pci", "VirtIO SCSI" },
            { "lsi", "LSI 53C895A" },
            { "lsi53c810", "LSI 53C810" },
            { "megasas", "MegaRAID SAS 8708EM2" },
            { "pvscsi", "VMware PVSCSI" },
        }, "virtio-scsi-single");
        scsihw_combo.changed.connect (() => bind_disk ());
        grid.add_row ("SCSI controller", scsihw_combo);
        agent_check = new Gtk.CheckButton.with_label ("Qemu Agent");
        agent_check.active = true;
        grid.add_wide (agent_check, "Lets Proxima and Proxmox talk to the guest: IP addresses, clean shutdown, "
                                    + "consistent backups. Install qemu-guest-agent in the guest.");
        tpm_check = new Gtk.CheckButton.with_label ("Add TPM");
        tpm_check.toggled.connect (sync);
        grid.add_wide (tpm_check, "A TPM 2.0, which Windows 11 requires");
        tpm_storage = new StoragePicker (api, "images");
        grid.add_row ("TPM storage", tpm_storage);
        return grid;
    }

    private Gtk.Widget disks_page () {
        disk_store = new Gtk.ListStore (1, typeof (string));
        disk_view = new Gtk.TreeView.with_model (disk_store);
        disk_view.headers_visible = false;
        disk_view.append_column (new Gtk.TreeViewColumn.with_attributes ("", new Gtk.CellRendererText (), "text", 0));
        disk_view.get_selection ().changed.connect (() => bind_disk ());
        var list_scroll = new Gtk.ScrolledWindow (null, null);
        list_scroll.shadow_type = Gtk.ShadowType.IN;
        list_scroll.add (disk_view);
        var add = new Gtk.Button.with_label ("Add");
        add.clicked.connect (() => add_disk ());
        var remove = new Gtk.Button.from_icon_name ("user-trash-symbolic", Gtk.IconSize.BUTTON);
        remove.tooltip_text = "Remove this disk";
        remove.clicked.connect (remove_disk);
        var list_buttons = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6);
        list_buttons.pack_start (add, true, true, 0);
        list_buttons.pack_start (remove, false, false, 0);
        var left = new Gtk.Box (Gtk.Orientation.VERTICAL, 6);
        left.width_request = 150;
        left.pack_start (list_scroll, true, true, 0);
        left.pack_start (list_buttons, false, false, 0);

        var grid = new FormGrid ();
        bus_combo = Forms.choices ({
            { "ide", "IDE" }, { "sata", "SATA" }, { "scsi", "SCSI" }, { "virtio", "VirtIO Block" },
        }, "scsi");
        bus_combo.changed.connect (on_bus_changed);
        index_spin = Forms.spin (0, 30, 1, 0);
        index_spin.value_changed.connect (store_disk);
        var bus_row = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6);
        bus_row.pack_start (bus_combo, true, true, 0);
        bus_row.pack_start (index_spin, false, false, 0);
        grid.add_row ("Bus/Device", bus_row, "SCSI on VirtIO SCSI single is fastest. Windows needs the VirtIO "
                                             + "drivers to install onto SCSI or VirtIO Block.");
        disk_storage = new StoragePicker (api, "images");
        disk_storage.changed.connect (() => { store_disk (); sync_format (); });
        disk_storage.loaded.connect (fill_default_storage);
        grid.add_row ("Storage", disk_storage);
        size_spin = Forms.spin (0.001, 131072, 1, 32);
        size_spin.value_changed.connect (store_disk);
        grid.add_row ("Disk size (GiB)", size_spin);
        format_combo = Forms.choices ({
            { "raw", "Raw disk image (raw)" }, { "qcow2", "QEMU image format (qcow2)" },
            { "vmdk", "VMware image format (vmdk)" },
        }, "qcow2");
        format_combo.changed.connect (store_disk);
        grid.add_row ("Format", format_combo, "Only storage that keeps disks as files offers a choice");
        cache_combo = Forms.choices ({
            { "", "Default (No cache)" }, { "directsync", "Direct sync" }, { "writethrough", "Write through" },
            { "writeback", "Write back" }, { "unsafe", "Write back (unsafe)" }, { "none", "No cache" },
        }, "");
        cache_combo.changed.connect (store_disk);
        grid.add_row ("Cache", cache_combo);
        aio_combo = Forms.choices ({
            { "", "Default (io_uring)" }, { "io_uring", "io_uring" }, { "native", "native" }, { "threads", "threads" },
        }, "");
        aio_combo.changed.connect (store_disk);
        grid.add_row ("Async IO", aio_combo);
        discard_check = check (grid, "Discard", "Pass TRIM through, so thin storage gets freed space back");
        iothread_check = check (grid, "IO thread", "A thread of its own for this disk (VirtIO Block, or SCSI on "
                                                   + "VirtIO SCSI single)");
        ssd_check = check (grid, "SSD emulation", "Tell the guest the disk is solid state");
        readonly_check = check (grid, "Read-only", "SCSI and VirtIO Block only");
        backup_check = check (grid, "Backup", "Include this disk in backups");
        skip_replication = check (grid, "Skip replication", "Leave this disk out of storage replication");

        disk_editor = new Gtk.Box (Gtk.Orientation.VERTICAL, 0);
        disk_editor.pack_start (grid, true, true, 0);
        var box = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 12);
        box.border_width = 12;
        box.pack_start (left, false, false, 0);
        box.pack_start (disk_editor, true, true, 0);
        return box;
    }

    private Gtk.CheckButton check (FormGrid grid, string label, string tooltip) {
        var button = new Gtk.CheckButton.with_label (label);
        button.toggled.connect (store_disk);
        grid.add_wide (button, tooltip);
        return button;
    }

    private Gtk.Widget cpu_page () {
        var grid = new FormGrid ();
        sockets_spin = Forms.spin (1, 4, 1, 1);
        sockets_spin.value_changed.connect (sync);
        grid.add_row ("Sockets", sockets_spin);
        cores_spin = Forms.spin (1, 256, 1, 2);
        cores_spin.value_changed.connect (sync);
        grid.add_row ("Cores", cores_spin);
        cpu_combo = new Gtk.ComboBoxText.with_entry ();
        foreach (var model in new string[] { "x86-64-v2-AES", "x86-64-v3", "x86-64-v4", "host", "kvm64",
                                             "qemu64", "x86-64-v2", "max" }) {
            cpu_combo.append (model, model);
        }
        ((Gtk.Entry) cpu_combo.get_child ()).text = Devices.DEFAULT_CPU_MODEL;
        grid.add_row ("Type", cpu_combo, "'host' is fastest but stops live migration between different CPUs");
        total_cores = new Gtk.Label (null);
        total_cores.xalign = 0;
        grid.add_row ("Total cores", total_cores);
        return grid;
    }

    private Gtk.Widget memory_page () {
        var grid = new FormGrid ();
        memory_spin = Forms.memory (Forms.spin (16, 4 * 1024 * 1024, 256, 2048));
        memory_spin.value_changed.connect (sync);
        grid.add_row ("Memory (MiB)", memory_spin);
        balloon_spin = Forms.memory (Forms.spin (0, 4 * 1024 * 1024, 256, 2048));
        balloon_spin.value_changed.connect (() => {
            if (!balloon_following) {
                balloon_edited = true;
            }
            refresh ();
        });
        grid.add_row ("Minimum memory (MiB)", balloon_spin, "Follows Memory until changed. The least the guest "
                                                           + "will be left with. Equal to Memory turns reclaiming "
                                                           + "off but keeps the device.");
        balloon_check = new Gtk.CheckButton.with_label ("Ballooning device");
        balloon_check.active = true;
        balloon_check.toggled.connect (sync);
        grid.add_wide (balloon_check, "Let the host reclaim memory the guest is not using");
        return grid;
    }

    private Gtk.Widget network_page () {
        var grid = new FormGrid ();
        no_network = new Gtk.CheckButton.with_label ("No network device");
        no_network.toggled.connect (sync);
        grid.add_wide (no_network);
        nic = new NicForm (api, grid, true);
        nic.changed.connect (refresh);
        nic.model.changed.connect (sync);
        return grid;
    }

    private Gtk.Widget confirm_page () {
        var box = new Gtk.Box (Gtk.Orientation.VERTICAL, 8);
        box.border_width = 12;
        parameters = new ParameterList ();
        box.pack_start (parameters, true, true, 0);
        start_check = new Gtk.CheckButton.with_label ("Start after created");
        box.pack_start (start_check, false, false, 0);
        return box;
    }

    // -- loading -----------------------------------------------------------

    private void load_for_node () {
        var node = node_picker.node;
        if (node == "") {
            return;
        }
        iso_storage.load (node, "local");
        virtio_storage.load (node, "local");
        efi_storage.load (node);
        tpm_storage.load (node);
        disk_storage.load (node);
        nic.bridge.load (node);
    }

    private void load_nextid () {
        int64 vmid = -1;
        Background.run ("nextid", () => { vmid = api.next_vmid (); }, (problem) => {
            if (vmid > 0 && vmid_entry.text.strip () == "") {
                vmid_entry.text = vmid.to_string ();
            }
        });
    }

    private void load_pools () {
        string[] names = {};
        Background.run ("pools", () => { names = api.pools (); }, (problem) => {
            Forms.sort (names);
            foreach (var name in names) {
                pool_combo.append (name, name);
            }
        });
    }

    // -- the operating system's knock-on defaults ------------------------

    private string ostype { owned get { return os_version.active_id ?? "other"; } }

    private void on_os_changed () {
        var windows = GuestConfig.is_windows (ostype);
        if (GuestConfig.wants_uefi_and_tpm (ostype)) {
            bios_combo.active_id = "ovmf";
            tpm_check.active = true;
            machine_combo.active_id = "q35";
        }
        foreach (var row in virtio_rows) {
            FormGrid.show_row (row, windows);
        }
        if (!windows) {
            virtio_check.active = false;
        }
        apply_driver_defaults ();
        sync ();
    }

    private void on_virtio_toggled () {
        apply_driver_defaults ();
        sync ();
    }

    /* Windows without its VirtIO drivers can only see IDE disks and Intel
     * network cards; with them, everything VirtIO. */
    private void apply_driver_defaults () {
        var bare_windows = GuestConfig.is_windows (ostype) && !virtio_check.active;
        if (disks.length == 1 && disks[0].index == 0) {
            disks[0].bus = bare_windows ? "ide" : "scsi";
            refill_disks ();
        }
        nic.model.active_id = bare_windows ? "e1000e" : "virtio";
    }

    // -- disks -------------------------------------------------------------

    private static int bus_max (string bus) {
        switch (bus) {
        case "ide": return 3;
        case "sata": return 5;
        case "virtio": return 15;
        default: return 30;
        }
    }

    private int free_index (string bus, GuestConfig.DiskSpec? except = null) {
        for (int i = 0; i <= bus_max (bus); i++) {
            if (bus == "ide" && i == 2) {
                continue; // the installer CD's
            }
            var taken = false;
            foreach (var disk in disks.data) {
                if (disk != except && disk.bus == bus && disk.index == i) {
                    taken = true;
                }
            }
            if (!taken) {
                return i;
            }
        }
        return -1;
    }

    private void add_disk () {
        var disk = new GuestConfig.DiskSpec ();
        var selected = selected_disk ();
        if (selected != null) {
            disk.bus = selected.bus;
            disk.storage = selected.storage;
        } else if (disk_storage != null) {
            disk.storage = disk_storage.storage;
        }
        var index = free_index (disk.bus);
        if (index < 0) {
            disk.bus = "scsi";
            index = free_index ("scsi");
        }
        disk.index = int.max (index, 0);
        disks.add (disk);
        refill_disks (disk);
    }

    private void remove_disk () {
        var disk = selected_disk ();
        if (disk == null) {
            return;
        }
        disks.remove (disk);
        refill_disks ();
    }

    private void refill_disks (GuestConfig.DiskSpec? select = null) {
        var keep = select ?? selected_disk ();
        binding = true;
        disk_store.clear ();
        Gtk.TreeIter? chosen = null;
        foreach (var disk in disks.data) {
            Gtk.TreeIter iter;
            disk_store.append (out iter);
            disk_store.set (iter, 0, disk.key);
            if (disk == keep || chosen == null) {
                chosen = iter;
            }
        }
        binding = false;
        if (chosen != null) {
            disk_view.get_selection ().select_iter (chosen);
        }
        bind_disk ();
    }

    private GuestConfig.DiskSpec? selected_disk () {
        if (disk_view == null) {
            return null;
        }
        Gtk.TreeModel model;
        Gtk.TreeIter iter;
        if (!disk_view.get_selection ().get_selected (out model, out iter)) {
            return null;
        }
        var path = model.get_path (iter);
        var index = path.get_indices ()[0];
        return index < disks.length ? disks[index] : null;
    }

    /* Show the selected disk's fields. */
    private void bind_disk () {
        if (binding || disk_editor == null) {
            return;
        }
        var disk = selected_disk ();
        disk_editor.sensitive = disk != null;
        if (disk == null) {
            refresh ();
            return;
        }
        binding = true;
        bus_combo.active_id = disk.bus;
        index_spin.adjustment.upper = bus_max (disk.bus);
        index_spin.value = disk.index;
        if (disk.storage != "") {
            disk_storage.active_id = disk.storage;
        }
        size_spin.value = disk.gib;
        format_combo.active_id = disk.format != "" ? disk.format : "qcow2";
        cache_combo.active_id = disk.cache;
        aio_combo.active_id = disk.aio;
        discard_check.active = disk.discard;
        iothread_check.active = disk.iothread;
        ssd_check.active = disk.ssd;
        readonly_check.active = disk.read_only;
        backup_check.active = disk.backup;
        skip_replication.active = !disk.replicate;
        binding = false;
        sync_disk_fields ();
        refresh ();
    }

    /* Copy the fields into the selected disk. */
    private void store_disk () {
        if (binding) {
            return;
        }
        var disk = selected_disk ();
        if (disk == null) {
            return;
        }
        disk.bus = bus_combo.active_id ?? "scsi";
        disk.index = (int) index_spin.value;
        if (disk_storage.storage != "") {
            disk.storage = disk_storage.storage;
        }
        disk.gib = int.max ((int) size_spin.value, 1);
        disk.format = format_combo.sensitive ? (format_combo.active_id ?? "") : "";
        disk.cache = cache_combo.active_id ?? "";
        disk.aio = aio_combo.active_id ?? "";
        disk.discard = discard_check.active;
        disk.iothread = iothread_check.active;
        disk.ssd = ssd_check.active;
        disk.read_only = readonly_check.active;
        disk.backup = backup_check.active;
        disk.replicate = !skip_replication.active;
        // The list shows the key, which the bus and index make.
        Gtk.TreeModel model;
        Gtk.TreeIter iter;
        if (disk_view.get_selection ().get_selected (out model, out iter)) {
            disk_store.set (iter, 0, disk.key);
        }
        sync_disk_fields ();
        refresh ();
    }

    private void on_bus_changed () {
        if (binding) {
            return;
        }
        var disk = selected_disk ();
        var bus = bus_combo.active_id ?? "scsi";
        index_spin.adjustment.upper = bus_max (bus);
        var index = free_index (bus, disk);
        binding = true;
        index_spin.value = int.max (index, 0);
        binding = false;
        store_disk ();
    }

    private void fill_default_storage () {
        foreach (var disk in disks.data) {
            if (disk.storage == "") {
                disk.storage = disk_storage.storage;
            }
        }
        bind_disk ();
    }

    private void sync_format () {
        if (!binding) {
            sync_disk_fields ();
        }
    }

    private void sync_disk_fields () {
        var bus = bus_combo.active_id ?? "scsi";
        var file = GuestConfig.file_storage (disk_storage.storage_type ());
        format_combo.sensitive = file;
        ssd_check.sensitive = bus != "virtio";
        iothread_check.sensitive = bus == "virtio" || (bus == "scsi" && scsihw_combo.active_id == "virtio-scsi-single");
        readonly_check.sensitive = bus == "scsi" || bus == "virtio";
    }

    // -- state -------------------------------------------------------------

    private void sync () {
        var iso = media_iso.active;
        iso_storage.set_usable (iso);
        iso_picker.sensitive = iso;
        virtio_storage.set_usable (virtio_check.active);
        virtio_picker.sensitive = virtio_check.active;
        var uefi = bios_combo.active_id == "ovmf";
        efi_storage.set_usable (uefi);
        secure_keys.sensitive = uefi;
        tpm_storage.set_usable (tpm_check.active);
        total_cores.label = "%d".printf ((int) (sockets_spin.value * cores_spin.value));
        balloon_spin.sensitive = balloon_check.active;
        balloon_following = true;
        balloon_spin.adjustment.upper = memory_spin.value;
        if (!balloon_edited) {
            balloon_spin.value = memory_spin.value;
        }
        balloon_following = false;
        nic.set_sensitive (!no_network.active);
        refresh ();
    }

    protected override string? page_problem (string page) {
        switch (page) {
        case "general":
            var vmid = vmid_entry.text.strip ();
            var name = name_entry.text.strip ();
            if (vmid == "") {
                return "Enter a VM ID.";
            }
            if (!Forms.digits (vmid)) {
                return "The VM ID must be a number.";
            }
            if (int64.parse (vmid) < 100) {
                return "Proxmox reserves IDs below 100.";
            }
            if (name != "" && !valid_guest_name (name)) {
                return "Names may hold letters, digits, hyphens and dots, and cannot start or end with a hyphen.";
            }
            if (node_picker.node == "") {
                return "Choose a node.";
            }
            foreach (var tag in GuestConfig.normalise_tags (tags_entry.text).split (";")) {
                if (tag != "" && !GuestConfig.valid_tag (tag)) {
                    return "'%s' is not a valid tag.".printf (tag);
                }
            }
            return null;
        case "os":
            if (media_iso.active && iso_picker.volume == "") {
                return "Choose an ISO image, or no media.";
            }
            if (virtio_check.active && virtio_picker.volume == "") {
                return "Choose the VirtIO drivers ISO.";
            }
            return null;
        case "system":
            if (bios_combo.active_id == "ovmf" && efi_storage.storage == "") {
                return "Choose where the EFI disk goes.";
            }
            if (tpm_check.active && tpm_storage.storage == "") {
                return "Choose where the TPM state goes.";
            }
            return null;
        case "disks":
            var keys = new GenericSet<string> (str_hash, str_equal);
            foreach (var disk in disks.data) {
                if (disk.storage == "") {
                    return "Choose a storage for %s.".printf (disk.key);
                }
                if (keys.contains (disk.key)) {
                    return "Two disks are both %s.".printf (disk.key);
                }
                if (disk.key == "ide2" && !media_none.active) {
                    return "ide2 is the CD/DVD drive's. Choose another device number.";
                }
                keys.add (disk.key);
            }
            return null;
        case "network":
            return no_network.active ? null : nic.problem ();
        default:
            return null;
        }
    }

    protected override void entering (string page) {
        if (page == "confirm") {
            parameters.show_form (spec ().to_form ());
        }
    }

    public string node { owned get { return node_picker.node; } }

    public GuestConfig.VmSpec spec () {
        var spec = new GuestConfig.VmSpec ();
        spec.vmid = int64.parse (vmid_entry.text.strip ());
        spec.name = name_entry.text.strip ();
        spec.pool = pool_combo.active_id;
        spec.tags = tags_entry.text;
        spec.onboot = onboot_check.active;
        spec.ostype = ostype;
        spec.physical_cd = media_cdrom.active;
        spec.iso = media_iso.active && iso_picker.volume != "" ? iso_picker.volume : null;
        spec.virtio_iso = virtio_check.active && virtio_picker.volume != "" ? virtio_picker.volume : null;
        spec.vga = vga_combo.active_id ?? "";
        spec.machine = machine_combo.active_id ?? "q35";
        spec.bios = bios_combo.active_id ?? "seabios";
        spec.efi_storage = spec.bios == "ovmf" ? efi_storage.storage : null;
        spec.secure_boot_keys = secure_keys.active;
        spec.tpm_storage = tpm_check.active ? tpm_storage.storage : null;
        spec.scsihw = scsihw_combo.active_id ?? "virtio-scsi-single";
        spec.agent = agent_check.active;
        foreach (var disk in disks.data) {
            spec.disks.add (disk);
        }
        spec.sockets = (int) sockets_spin.value;
        spec.cores = (int) cores_spin.value;
        var cpu = ((Gtk.Entry) cpu_combo.get_child ()).text.strip ();
        spec.cpu = cpu != "" ? cpu : Devices.DEFAULT_CPU_MODEL;
        spec.memory_mib = (int64) memory_spin.value;
        spec.balloon_min_mib = balloon_check.active ? (int64) balloon_spin.value : 0;
        spec.nic = no_network.active ? null : nic.spec ();
        spec.start = start_check.active;
        return spec;
    }
}

}
