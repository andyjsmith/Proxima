/* Create a virtual machine: the web UI's wizard as one dialog with a page
 * per step, so any step can be revisited without walking through the rest.
 * The defaults are the web UI's: q35, VirtIO SCSI single, a 32 GiB disk with
 * discard and an IO thread, 2 cores, 2 GiB, VirtIO on vmbr0 with the
 * firewall on. Choosing Windows 11 switches on UEFI and a TPM, which its
 * installer will not run without. */

namespace Proxima {

public class CreateVmDialog : Gtk.Dialog {
    private ProxmoxApi api;
    private Gtk.Widget create_button;
    private Gtk.Label message;

    private NodePicker node_picker;
    private Gtk.Entry vmid_entry;
    private Gtk.Entry name_entry;
    private Gtk.ComboBoxText pool_combo;
    private Gtk.Entry tags_entry;
    private Gtk.CheckButton onboot_check;

    private Gtk.ComboBoxText media_combo;
    private StoragePicker iso_storage;
    private VolumePicker iso_picker;
    private Gtk.ComboBoxText ostype_combo;

    private Gtk.ComboBoxText machine_combo;
    private Gtk.ComboBoxText bios_combo;
    private StoragePicker efi_storage;
    private Gtk.CheckButton secure_keys;
    private Gtk.CheckButton tpm_check;
    private StoragePicker tpm_storage;
    private Gtk.ComboBoxText scsihw_combo;
    private Gtk.CheckButton agent_check;

    private Gtk.CheckButton no_disk;
    private Gtk.ComboBoxText bus_combo;
    private StoragePicker disk_storage;
    private Gtk.SpinButton disk_size;
    private Gtk.ComboBoxText cache_combo;
    private Gtk.CheckButton discard_check;
    private Gtk.CheckButton ssd_check;
    private Gtk.CheckButton iothread_check;

    private Gtk.SpinButton sockets_spin;
    private Gtk.SpinButton cores_spin;
    private Gtk.ComboBoxText cpu_combo;

    private Gtk.SpinButton memory_spin;
    private Gtk.CheckButton balloon_check;
    private Gtk.SpinButton balloon_spin;

    private Gtk.CheckButton no_network;
    private BridgePicker bridge_picker;
    private Gtk.ComboBoxText model_combo;
    private Gtk.SpinButton vlan_spin;
    private Gtk.CheckButton firewall_check;

    private Gtk.Label summary;
    private Gtk.CheckButton start_check;
    private Gtk.Stack stack;

    public CreateVmDialog (Gtk.Window? parent, ProxmoxApi api, string node) {
        Object (title: "Create Virtual Machine", transient_for: parent, modal: true, use_header_bar: 0);
        this.api = api;
        set_default_size (680, 500);
        add_button ("Cancel", Gtk.ResponseType.CANCEL);
        create_button = add_button ("Create", Gtk.ResponseType.OK);
        create_button.get_style_context ().add_class ("suggested-action");

        stack = new Gtk.Stack ();
        stack.transition_type = Gtk.StackTransitionType.NONE;
        var sidebar = new Gtk.StackSidebar ();
        sidebar.stack = stack;
        sidebar.width_request = 130;
        var box = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 0);
        box.pack_start (sidebar, false, false, 0);
        box.pack_start (new Gtk.Separator (Gtk.Orientation.VERTICAL), false, false, 0);
        box.pack_start (stack, true, true, 0);

        node_picker = new NodePicker (api, node);
        stack.add_titled (general_page (), "general", "General");
        stack.add_titled (os_page (), "os", "OS");
        stack.add_titled (system_page (), "system", "System");
        stack.add_titled (disk_page (), "disk", "Disk");
        stack.add_titled (cpu_page (), "cpu", "CPU");
        stack.add_titled (memory_page (), "memory", "Memory");
        stack.add_titled (network_page (), "network", "Network");
        stack.add_titled (confirm_page (), "confirm", "Confirm");
        stack.notify["visible-child-name"].connect (() => {
            if (stack.visible_child_name == "confirm") {
                summary.label = describe ();
            }
        });

        var content = get_content_area ();
        content.pack_start (box, true, true, 0);
        message = new Gtk.Label (null);
        message.xalign = 0;
        message.wrap = true;
        message.margin = 8;
        content.pack_start (message, false, false, 0);

        node_picker.changed.connect (load_for_node);
        Theme.decorate (this);
        show_all ();
        sync ();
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
        vmid_entry.changed.connect (sync);
        grid.add_row ("VM ID", vmid_entry);
        name_entry = new Gtk.Entry ();
        name_entry.changed.connect (sync);
        grid.add_row ("Name", name_entry, "Letters, digits, hyphens and dots");
        pool_combo = new Gtk.ComboBoxText ();
        pool_combo.append ("", "None");
        pool_combo.active_id = "";
        grid.add_row ("Resource pool", pool_combo);
        tags_entry = new Gtk.Entry ();
        tags_entry.placeholder_text = "web, production";
        tags_entry.changed.connect (sync);
        grid.add_row ("Tags", tags_entry, "Separate tags with commas or spaces");
        onboot_check = new Gtk.CheckButton.with_label ("Start at boot");
        grid.add_wide (onboot_check, "Start this VM when the node boots");
        return grid;
    }

    private Gtk.Widget os_page () {
        var grid = new FormGrid ();
        media_combo = Forms.choices ({
            { "iso", "Use an ISO image" },
            { "cdrom", "Use the host's CD/DVD drive" },
            { "none", "No media" },
        }, "iso");
        media_combo.changed.connect (sync);
        grid.add_row ("Installation media", media_combo);
        iso_storage = new StoragePicker (api, "iso");
        iso_storage.changed.connect (() => iso_picker.load (node_picker.node, iso_storage.storage));
        grid.add_row ("Storage", iso_storage);
        iso_picker = new VolumePicker (api, "iso");
        iso_picker.changed.connect (sync);
        grid.add_row ("ISO image", iso_picker);
        grid.add_note ("Upload or download ISO images from a node's Storage window.");
        grid.add_heading ("Guest OS");
        ostype_combo = new Gtk.ComboBoxText ();
        foreach (var choice in GuestConfig.os_types ()) {
            ostype_combo.append (choice.id, choice.label);
        }
        ostype_combo.active_id = "l26";
        ostype_combo.changed.connect (on_ostype_changed);
        grid.add_row ("Type", ostype_combo, "Proxmox tunes timers, drivers and defaults to this");
        return grid;
    }

    private Gtk.Widget system_page () {
        var grid = new FormGrid ();
        machine_combo = Forms.choices ({ { "q35", "q35" }, { "", "i440fx (Default)" } }, "q35");
        grid.add_row ("Machine", machine_combo, "q35 is PCIe-based and what modern guests expect");
        bios_combo = Forms.choices ({ { "seabios", "SeaBIOS (legacy)" }, { "ovmf", "OVMF (UEFI)" } }, "seabios");
        bios_combo.changed.connect (sync);
        grid.add_row ("Firmware", bios_combo);
        efi_storage = new StoragePicker (api, "images");
        grid.add_row ("EFI storage", efi_storage, "Where the UEFI variables are kept");
        secure_keys = new Gtk.CheckButton.with_label ("Pre-enroll Secure Boot keys");
        secure_keys.active = true;
        grid.add_wide (secure_keys, "Microsoft's and the distributions' keys, so Secure Boot works out of the box");
        tpm_check = new Gtk.CheckButton.with_label ("Add a TPM 2.0");
        tpm_check.toggled.connect (sync);
        grid.add_wide (tpm_check);
        tpm_storage = new StoragePicker (api, "images");
        grid.add_row ("TPM storage", tpm_storage);
        scsihw_combo = Forms.choices ({
            { "virtio-scsi-single", "VirtIO SCSI single" },
            { "virtio-scsi-pci", "VirtIO SCSI" },
            { "lsi", "LSI 53C895A" },
            { "megasas", "MegaRAID SAS 8708EM2" },
            { "pvscsi", "VMware PVSCSI" },
        }, "virtio-scsi-single");
        scsihw_combo.changed.connect (sync);
        grid.add_row ("SCSI controller", scsihw_combo);
        agent_check = new Gtk.CheckButton.with_label ("QEMU Guest Agent");
        agent_check.active = true;
        grid.add_wide (agent_check, "Lets Proxima and Proxmox talk to the guest: IP addresses, clean shutdown, "
                                    + "consistent backups. Install qemu-guest-agent in the guest.");
        return grid;
    }

    private Gtk.Widget disk_page () {
        var grid = new FormGrid ();
        no_disk = new Gtk.CheckButton.with_label ("No hard disk");
        no_disk.toggled.connect (sync);
        grid.add_wide (no_disk);
        bus_combo = Forms.choices ({
            { "scsi", "SCSI" }, { "virtio", "VirtIO Block" }, { "sata", "SATA" }, { "ide", "IDE" },
        }, "scsi");
        bus_combo.changed.connect (sync);
        grid.add_row ("Bus", bus_combo, "SCSI with the VirtIO controller is fastest; Windows needs the VirtIO "
                                        + "drivers ISO during install for it");
        disk_storage = new StoragePicker (api, "images");
        disk_storage.changed.connect (sync);
        grid.add_row ("Storage", disk_storage);
        disk_size = Forms.spin (1, 65536, 1, 32);
        grid.add_row ("Size (GiB)", disk_size);
        cache_combo = Forms.choices ({
            { "", "Default (no cache)" },
            { "directsync", "Direct sync" },
            { "writethrough", "Write through" },
            { "writeback", "Write back" },
            { "unsafe", "Write back (unsafe)" },
            { "none", "No cache" },
        }, "");
        grid.add_row ("Cache", cache_combo);
        discard_check = new Gtk.CheckButton.with_label ("Discard");
        discard_check.active = true;
        grid.add_wide (discard_check, "Pass TRIM through, so thin storage gets freed space back");
        ssd_check = new Gtk.CheckButton.with_label ("SSD emulation");
        grid.add_wide (ssd_check, "Tell the guest the disk is solid state");
        iothread_check = new Gtk.CheckButton.with_label ("IO thread");
        iothread_check.active = true;
        grid.add_wide (iothread_check, "A thread of its own for this disk's IO (VirtIO Block, or SCSI on VirtIO "
                                       + "SCSI single)");
        grid.add_note ("More disks can be added afterwards from Hardware.");
        return grid;
    }

    private Gtk.Widget cpu_page () {
        var grid = new FormGrid ();
        sockets_spin = Forms.spin (1, 4, 1, 1);
        grid.add_row ("Sockets", sockets_spin);
        cores_spin = Forms.spin (1, 256, 1, 2);
        grid.add_row ("Cores", cores_spin);
        cpu_combo = new Gtk.ComboBoxText.with_entry ();
        foreach (var model in new string[] { "x86-64-v2-AES", "x86-64-v3", "x86-64-v4", "host", "kvm64",
                                             "qemu64", "x86-64-v2" }) {
            cpu_combo.append (model, model);
        }
        ((Gtk.Entry) cpu_combo.get_child ()).text = Devices.DEFAULT_CPU_MODEL;
        grid.add_row ("Type", cpu_combo, "'host' is fastest but stops live migration between different CPUs");
        return grid;
    }

    private Gtk.Widget memory_page () {
        var grid = new FormGrid ();
        memory_spin = Forms.spin (16, 4 * 1024 * 1024, 256, 2048);
        memory_spin.changed.connect (sync);
        grid.add_row ("Memory (MiB)", memory_spin);
        balloon_check = new Gtk.CheckButton.with_label ("Ballooning");
        balloon_check.active = true;
        balloon_check.toggled.connect (sync);
        grid.add_wide (balloon_check, "Let the host reclaim memory the guest is not using");
        balloon_spin = Forms.spin (0, 4 * 1024 * 1024, 256, 2048);
        balloon_spin.changed.connect (sync);
        grid.add_row ("Minimum (MiB)", balloon_spin, "The least the guest will be left with. Equal to Memory "
                                                    + "turns reclaiming off but keeps the balloon device.");
        return grid;
    }

    private Gtk.Widget network_page () {
        var grid = new FormGrid ();
        no_network = new Gtk.CheckButton.with_label ("No network device");
        no_network.toggled.connect (sync);
        grid.add_wide (no_network);
        bridge_picker = new BridgePicker (api);
        grid.add_row ("Bridge", bridge_picker);
        model_combo = Forms.choices ({
            { "virtio", "VirtIO (paravirtualized)" },
            { "e1000", "Intel E1000" },
            { "e1000e", "Intel E1000E" },
            { "rtl8139", "Realtek RTL8139" },
            { "vmxnet3", "VMware vmxnet3" },
        }, "virtio");
        grid.add_row ("Model", model_combo);
        vlan_spin = Forms.spin (0, 4094, 1, 0);
        grid.add_row ("VLAN tag", vlan_spin, "0 for none");
        firewall_check = new Gtk.CheckButton.with_label ("Firewall");
        firewall_check.active = true;
        grid.add_wide (firewall_check);
        return grid;
    }

    private Gtk.Widget confirm_page () {
        var grid = new FormGrid ();
        summary = new Gtk.Label (null);
        summary.xalign = 0;
        summary.yalign = 0;
        summary.selectable = true;
        summary.get_style_context ().add_class ("monospace");
        grid.add_wide (summary);
        start_check = new Gtk.CheckButton.with_label ("Start after it is created");
        grid.add_wide (start_check);
        return grid;
    }

    // -- loading -----------------------------------------------------------

    private void load_for_node () {
        var node = node_picker.node;
        iso_storage.load (node, "local");
        efi_storage.load (node);
        tpm_storage.load (node);
        disk_storage.load (node);
        bridge_picker.load (node);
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

    // -- state -------------------------------------------------------------

    private void on_ostype_changed () {
        var ostype = ostype_combo.active_id ?? "l26";
        if (GuestConfig.wants_uefi_and_tpm (ostype)) {
            bios_combo.active_id = "ovmf";
            tpm_check.active = true;
            machine_combo.active_id = "q35";
        }
        if (GuestConfig.is_windows (ostype)) {
            // Windows has no VirtIO drivers until they are loaded from the
            // driver ISO; e1000e works from the first boot.
            model_combo.active_id = "e1000e";
        } else {
            model_combo.active_id = "virtio";
        }
        sync ();
    }

    private void sync () {
        var iso = media_combo.active_id == "iso";
        iso_storage.sensitive = iso;
        iso_picker.sensitive = iso;
        var uefi = bios_combo.active_id == "ovmf";
        efi_storage.sensitive = uefi;
        secure_keys.sensitive = uefi;
        tpm_storage.sensitive = tpm_check.active;
        var disk = !no_disk.active;
        foreach (var widget in new Gtk.Widget[] { bus_combo, disk_storage, disk_size, cache_combo, discard_check,
                                                  ssd_check, iothread_check }) {
            widget.sensitive = disk;
        }
        ssd_check.sensitive = disk && bus_combo.active_id != "virtio";
        var bus = bus_combo.active_id ?? "scsi";
        iothread_check.sensitive = disk && (bus == "virtio"
                                            || (bus == "scsi" && scsihw_combo.active_id == "virtio-scsi-single"));
        balloon_spin.sensitive = balloon_check.active;
        if (balloon_spin.value > memory_spin.value) {
            balloon_spin.value = memory_spin.value;
        }
        var network = !no_network.active;
        bridge_picker.sensitive = network;
        model_combo.sensitive = network;
        vlan_spin.sensitive = network;
        firewall_check.sensitive = network;
        validate ();
    }

    private bool validate () {
        var problem = "";
        var vmid = vmid_entry.text.strip ();
        var name = name_entry.text.strip ();
        if (vmid != "" && !Forms.digits (vmid)) {
            problem = "The VM ID must be a number.";
        } else if (vmid != "" && int64.parse (vmid) < 100) {
            problem = "Proxmox reserves IDs below 100.";
        } else if (name != "" && !valid_guest_name (name)) {
            problem = "Names may hold letters, digits, hyphens and dots, and cannot start or end with a hyphen.";
        } else {
            foreach (var tag in GuestConfig.normalise_tags (tags_entry.text).split (";")) {
                if (tag != "" && !GuestConfig.valid_tag (tag)) {
                    problem = "'%s' is not a valid tag.".printf (tag);
                    break;
                }
            }
        }
        Forms.say (message, problem);
        create_button.sensitive = problem == "" && vmid != "";
        return problem == "";
    }

    public string node { owned get { return node_picker.node; } }

    public GuestConfig.VmSpec spec () {
        var spec = new GuestConfig.VmSpec ();
        spec.vmid = int64.parse (vmid_entry.text.strip ());
        spec.name = name_entry.text.strip ();
        spec.pool = pool_combo.active_id;
        spec.tags = tags_entry.text;
        spec.onboot = onboot_check.active;
        spec.ostype = ostype_combo.active_id ?? "l26";
        spec.physical_cd = media_combo.active_id == "cdrom";
        spec.iso = media_combo.active_id == "iso" && iso_picker.volume != "" ? iso_picker.volume : null;
        spec.machine = machine_combo.active_id ?? "q35";
        spec.bios = bios_combo.active_id ?? "seabios";
        spec.efi_storage = spec.bios == "ovmf" ? efi_storage.storage : null;
        spec.secure_boot_keys = secure_keys.active;
        spec.tpm_storage = tpm_check.active ? tpm_storage.storage : null;
        spec.scsihw = scsihw_combo.active_id ?? "virtio-scsi-single";
        spec.agent = agent_check.active;
        spec.disk_storage = no_disk.active ? "" : disk_storage.storage;
        spec.disk_bus = bus_combo.active_id ?? "scsi";
        spec.disk_gib = (int) disk_size.value;
        spec.disk_cache = cache_combo.active_id ?? "";
        spec.disk_discard = discard_check.active;
        spec.disk_ssd = ssd_check.active && ssd_check.sensitive;
        spec.disk_iothread = iothread_check.active && iothread_check.sensitive;
        spec.sockets = (int) sockets_spin.value;
        spec.cores = (int) cores_spin.value;
        var cpu = ((Gtk.Entry) cpu_combo.get_child ()).text.strip ();
        spec.cpu = cpu != "" ? cpu : Devices.DEFAULT_CPU_MODEL;
        spec.memory_mib = (int64) memory_spin.value;
        spec.balloon_min_mib = balloon_check.active ? (int64) balloon_spin.value : 0;
        spec.bridge = no_network.active ? "" : bridge_picker.bridge;
        spec.nic_model = model_combo.active_id ?? "virtio";
        spec.vlan = (int) vlan_spin.value;
        spec.firewall = firewall_check.active;
        spec.start = start_check.active;
        return spec;
    }

    private string describe () {
        var spec = spec ();
        var lines = new StringBuilder ();
        lines.append_printf ("Node        %s\n", node);
        lines.append_printf ("VM ID       %lld\n", spec.vmid);
        lines.append_printf ("Name        %s\n", spec.name != "" ? spec.name : "(none)");
        lines.append_printf ("OS          %s\n", ostype_combo.get_active_text () ?? spec.ostype);
        lines.append_printf ("Media       %s\n", spec.physical_cd ? "host CD/DVD drive"
                                                 : (spec.iso != null ? GuestConfig.volume_name (spec.iso) : "none"));
        lines.append_printf ("Firmware    %s%s\n", spec.bios == "ovmf" ? "UEFI" : "BIOS",
                             spec.tpm_storage != null ? " + TPM 2.0" : "");
        lines.append_printf ("Disk        %s\n", spec.disk_storage != ""
                             ? "%s, %d GiB on %s".printf (spec.disk_key, spec.disk_gib, spec.disk_storage) : "none");
        lines.append_printf ("CPU         %d x %d, %s\n", spec.sockets, spec.cores, spec.cpu);
        lines.append_printf ("Memory      %lld MiB\n", spec.memory_mib);
        lines.append_printf ("Network     %s\n", spec.bridge != "" ? spec.nic_value () : "none");
        return lines.str;
    }
}

}
