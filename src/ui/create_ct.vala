/* Create a container, with the web UI's defaults: unprivileged with nesting
 * on, an 8 GiB root disk, one core, 512 MiB and as much swap, DHCP on
 * vmbr0 with the firewall on. The root password or an SSH key is the only
 * thing a template cannot be logged into without. */

namespace Proxima {

public class CreateCtDialog : Gtk.Dialog {
    private ProxmoxApi api;
    private Gtk.Widget create_button;
    private Gtk.Label message;
    private Gtk.Stack stack;

    private NodePicker node_picker;
    private Gtk.Entry vmid_entry;
    private Gtk.Entry hostname_entry;
    private Gtk.ComboBoxText pool_combo;
    private Gtk.Entry tags_entry;
    private Gtk.CheckButton unprivileged_check;
    private Gtk.CheckButton nesting_check;
    private Gtk.CheckButton onboot_check;
    private Gtk.Entry password_entry;
    private Gtk.Entry confirm_entry;
    private Gtk.TextView keys_view;

    private StoragePicker template_storage;
    private VolumePicker template_picker;

    private StoragePicker root_storage;
    private Gtk.SpinButton disk_size;

    private Gtk.SpinButton cores_spin;
    private Gtk.SpinButton memory_spin;
    private Gtk.SpinButton swap_spin;

    private BridgePicker bridge_picker;
    private Gtk.ComboBoxText ipv4_mode;
    private Gtk.Entry ipv4_entry;
    private Gtk.Entry gw4_entry;
    private Gtk.ComboBoxText ipv6_mode;
    private Gtk.Entry ipv6_entry;
    private Gtk.Entry gw6_entry;
    private Gtk.SpinButton vlan_spin;
    private Gtk.CheckButton firewall_check;
    private Gtk.Entry domain_entry;
    private Gtk.Entry dns_entry;

    private Gtk.Label summary;
    private Gtk.CheckButton start_check;

    public CreateCtDialog (Gtk.Window? parent, ProxmoxApi api, string node) {
        Object (title: "Create Container", transient_for: parent, modal: true, use_header_bar: 0);
        this.api = api;
        set_default_size (680, 520);
        add_button ("Cancel", Gtk.ResponseType.CANCEL);
        create_button = add_button ("Create", Gtk.ResponseType.OK);
        create_button.get_style_context ().add_class ("suggested-action");

        stack = new Gtk.Stack ();
        var sidebar = new Gtk.StackSidebar ();
        sidebar.stack = stack;
        sidebar.width_request = 130;
        var box = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 0);
        box.pack_start (sidebar, false, false, 0);
        box.pack_start (new Gtk.Separator (Gtk.Orientation.VERTICAL), false, false, 0);
        box.pack_start (stack, true, true, 0);

        node_picker = new NodePicker (api, node);
        stack.add_titled (general_page (), "general", "General");
        stack.add_titled (template_page (), "template", "Template");
        stack.add_titled (disk_page (), "disk", "Disk");
        stack.add_titled (resources_page (), "resources", "CPU and Memory");
        stack.add_titled (network_page (), "network", "Network");
        stack.add_titled (dns_page (), "dns", "DNS");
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
        hostname_entry.grab_focus ();
    }

    private Gtk.Widget general_page () {
        var grid = new FormGrid ();
        grid.add_row ("Node", node_picker);
        vmid_entry = new Gtk.Entry ();
        vmid_entry.placeholder_text = "next free ID";
        vmid_entry.changed.connect (sync);
        grid.add_row ("CT ID", vmid_entry);
        hostname_entry = new Gtk.Entry ();
        hostname_entry.changed.connect (sync);
        grid.add_row ("Hostname", hostname_entry);
        pool_combo = new Gtk.ComboBoxText ();
        pool_combo.append ("", "None");
        pool_combo.active_id = "";
        grid.add_row ("Resource pool", pool_combo);
        tags_entry = new Gtk.Entry ();
        tags_entry.changed.connect (sync);
        grid.add_row ("Tags", tags_entry, "Separate tags with commas or spaces");
        unprivileged_check = new Gtk.CheckButton.with_label ("Unprivileged container");
        unprivileged_check.active = true;
        grid.add_wide (unprivileged_check, "Root in the container is not root on the host. Leave this on unless "
                                           + "something in the container needs otherwise.");
        nesting_check = new Gtk.CheckButton.with_label ("Nesting");
        nesting_check.active = true;
        grid.add_wide (nesting_check, "Needed by systemd in current distributions, and by Docker");
        onboot_check = new Gtk.CheckButton.with_label ("Start at boot");
        grid.add_wide (onboot_check);
        grid.add_heading ("Login");
        password_entry = new Gtk.Entry ();
        password_entry.visibility = false;
        password_entry.input_purpose = Gtk.InputPurpose.PASSWORD;
        password_entry.changed.connect (sync);
        grid.add_row ("Root password", password_entry);
        confirm_entry = new Gtk.Entry ();
        confirm_entry.visibility = false;
        confirm_entry.input_purpose = Gtk.InputPurpose.PASSWORD;
        confirm_entry.changed.connect (sync);
        grid.add_row ("Confirm", confirm_entry);
        keys_view = new Gtk.TextView ();
        keys_view.wrap_mode = Gtk.WrapMode.CHAR;
        keys_view.get_style_context ().add_class ("monospace");
        keys_view.buffer.changed.connect (sync);
        var scroll = new Gtk.ScrolledWindow (null, null);
        scroll.shadow_type = Gtk.ShadowType.IN;
        scroll.height_request = 70;
        scroll.add (keys_view);
        grid.add_row ("SSH public keys", scroll, "One key per line, as in authorized_keys");
        var load_keys = new Gtk.Button.with_label ("Load from file...");
        load_keys.halign = Gtk.Align.START;
        load_keys.clicked.connect (load_key_file);
        grid.add_row ("", load_keys);
        return grid;
    }

    private Gtk.Widget template_page () {
        var grid = new FormGrid ();
        template_storage = new StoragePicker (api, "vztmpl");
        template_storage.changed.connect (() => template_picker.load (node_picker.node, template_storage.storage));
        grid.add_row ("Storage", template_storage);
        template_picker = new VolumePicker (api, "vztmpl");
        template_picker.changed.connect (sync);
        grid.add_row ("Template", template_picker);
        grid.add_note ("Download templates from a node's Storage window: Templates lists every one Proxmox "
                       + "publishes.");
        return grid;
    }

    private Gtk.Widget disk_page () {
        var grid = new FormGrid ();
        root_storage = new StoragePicker (api, "rootdir");
        grid.add_row ("Storage", root_storage);
        disk_size = Forms.spin (1, 65536, 1, 8);
        grid.add_row ("Size (GiB)", disk_size);
        grid.add_note ("Mount points can be added afterwards from Hardware.");
        return grid;
    }

    private Gtk.Widget resources_page () {
        var grid = new FormGrid ();
        cores_spin = Forms.spin (1, 512, 1, 1);
        grid.add_row ("Cores", cores_spin);
        memory_spin = Forms.spin (16, 4 * 1024 * 1024, 256, 512);
        grid.add_row ("Memory (MiB)", memory_spin);
        swap_spin = Forms.spin (0, 4 * 1024 * 1024, 256, 512);
        grid.add_row ("Swap (MiB)", swap_spin);
        return grid;
    }

    private Gtk.Widget network_page () {
        var grid = new FormGrid ();
        bridge_picker = new BridgePicker (api);
        grid.add_row ("Bridge", bridge_picker, "Empty for no network device");
        vlan_spin = Forms.spin (0, 4094, 1, 0);
        grid.add_row ("VLAN tag", vlan_spin, "0 for none");
        firewall_check = new Gtk.CheckButton.with_label ("Firewall");
        firewall_check.active = true;
        grid.add_wide (firewall_check);
        grid.add_heading ("IPv4");
        ipv4_mode = Forms.choices ({ { "dhcp", "DHCP" }, { "static", "Static" }, { "", "None" } }, "dhcp");
        ipv4_mode.changed.connect (sync);
        grid.add_row ("Mode", ipv4_mode);
        ipv4_entry = new Gtk.Entry ();
        ipv4_entry.placeholder_text = "192.168.1.20/24";
        ipv4_entry.changed.connect (sync);
        grid.add_row ("Address", ipv4_entry);
        gw4_entry = new Gtk.Entry ();
        gw4_entry.placeholder_text = "192.168.1.1";
        gw4_entry.changed.connect (sync);
        grid.add_row ("Gateway", gw4_entry);
        grid.add_heading ("IPv6");
        ipv6_mode = Forms.choices ({
            { "", "None" }, { "auto", "SLAAC" }, { "dhcp", "DHCPv6" }, { "static", "Static" },
        }, "");
        ipv6_mode.changed.connect (sync);
        grid.add_row ("Mode", ipv6_mode);
        ipv6_entry = new Gtk.Entry ();
        ipv6_entry.placeholder_text = "2001:db8::20/64";
        ipv6_entry.changed.connect (sync);
        grid.add_row ("Address", ipv6_entry);
        gw6_entry = new Gtk.Entry ();
        gw6_entry.changed.connect (sync);
        grid.add_row ("Gateway", gw6_entry);
        return grid;
    }

    private Gtk.Widget dns_page () {
        var grid = new FormGrid ();
        domain_entry = new Gtk.Entry ();
        domain_entry.placeholder_text = "use the host's";
        grid.add_row ("DNS domain", domain_entry);
        dns_entry = new Gtk.Entry ();
        dns_entry.placeholder_text = "use the host's";
        grid.add_row ("DNS servers", dns_entry, "Separate several with spaces");
        return grid;
    }

    private Gtk.Widget confirm_page () {
        var grid = new FormGrid ();
        summary = new Gtk.Label (null);
        summary.xalign = 0;
        summary.selectable = true;
        summary.get_style_context ().add_class ("monospace");
        grid.add_wide (summary);
        start_check = new Gtk.CheckButton.with_label ("Start after it is created");
        grid.add_wide (start_check);
        return grid;
    }

    private void load_key_file () {
        var chooser = new Gtk.FileChooserNative ("SSH Public Key", this, Gtk.FileChooserAction.OPEN, "Load", "Cancel");
        var ssh = Path.build_filename (Environment.get_home_dir (), ".ssh");
        if (FileUtils.test (ssh, FileTest.IS_DIR)) {
            chooser.set_current_folder (ssh);
        }
        if (chooser.run () == Gtk.ResponseType.ACCEPT) {
            try {
                string text;
                FileUtils.get_contents (chooser.get_filename (), out text);
                var existing = keys_view.buffer.text.strip ();
                keys_view.buffer.text = existing != "" ? existing + "\n" + text.strip () : text.strip ();
            } catch (FileError e) {
                Forms.say (message, e.message);
            }
        }
        chooser.destroy ();
    }

    private void load_for_node () {
        var node = node_picker.node;
        template_storage.load (node, "local");
        root_storage.load (node);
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

    private void sync () {
        var v4 = ipv4_mode.active_id == "static";
        ipv4_entry.sensitive = v4;
        gw4_entry.sensitive = v4;
        var v6 = ipv6_mode.active_id == "static";
        ipv6_entry.sensitive = v6;
        gw6_entry.sensitive = v6;
        validate ();
    }

    private bool validate () {
        var problem = "";
        var vmid = vmid_entry.text.strip ();
        var hostname = hostname_entry.text.strip ();
        if (vmid != "" && !Forms.digits (vmid)) {
            problem = "The CT ID must be a number.";
        } else if (vmid != "" && int64.parse (vmid) < 100) {
            problem = "Proxmox reserves IDs below 100.";
        } else if (hostname != "" && !valid_guest_name (hostname)) {
            problem = "Hostnames may hold letters, digits, hyphens and dots.";
        } else if (password_entry.text != confirm_entry.text) {
            problem = "The passwords do not match.";
        } else if (password_entry.text != "" && password_entry.text.length < 5) {
            problem = "Proxmox wants a password of at least 5 characters.";
        } else if (ipv4_mode.active_id == "static" && !GuestConfig.valid_cidr (ipv4_entry.text.strip (), false)) {
            problem = "The IPv4 address needs a prefix length, such as 192.168.1.20/24.";
        } else if (ipv4_mode.active_id == "static" && gw4_entry.text.strip () != ""
                   && !GuestConfig.valid_ip (gw4_entry.text.strip (), false)) {
            problem = "The IPv4 gateway is not an address.";
        } else if (ipv6_mode.active_id == "static" && !GuestConfig.valid_cidr (ipv6_entry.text.strip (), true)) {
            problem = "The IPv6 address needs a prefix length, such as 2001:db8::20/64.";
        } else if (template_picker.volume == "") {
            problem = "Choose a template. A storage with none needs one downloaded first.";
        } else if (password_entry.text == "" && keys_view.buffer.text.strip () == "") {
            problem = "Set a root password or an SSH key, or there is no way to log in.";
        }
        Forms.say (message, problem);
        create_button.sensitive = problem == "" && vmid != "";
        return problem == "";
    }

    public string node { owned get { return node_picker.node; } }

    public GuestConfig.CtSpec spec () {
        var spec = new GuestConfig.CtSpec ();
        spec.vmid = int64.parse (vmid_entry.text.strip ());
        spec.hostname = hostname_entry.text.strip ();
        spec.pool = pool_combo.active_id;
        spec.tags = tags_entry.text;
        spec.template = template_picker.volume;
        spec.unprivileged = unprivileged_check.active;
        spec.nesting = nesting_check.active;
        spec.onboot = onboot_check.active;
        spec.password = password_entry.text;
        spec.ssh_keys = keys_view.buffer.text;
        spec.storage = root_storage.storage;
        spec.disk_gib = (int) disk_size.value;
        spec.cores = (int) cores_spin.value;
        spec.memory_mib = (int64) memory_spin.value;
        spec.swap_mib = (int64) swap_spin.value;
        spec.bridge = bridge_picker.bridge;
        var v4 = ipv4_mode.active_id ?? "";
        spec.ipv4 = v4 == "static" ? ipv4_entry.text.strip () : v4;
        spec.gateway4 = gw4_entry.text.strip ();
        var v6 = ipv6_mode.active_id ?? "";
        spec.ipv6 = v6 == "static" ? ipv6_entry.text.strip () : v6;
        spec.gateway6 = gw6_entry.text.strip ();
        spec.vlan = (int) vlan_spin.value;
        spec.firewall = firewall_check.active;
        spec.dns_domain = domain_entry.text;
        spec.dns_servers = dns_entry.text;
        spec.start = start_check.active;
        return spec;
    }

    private string describe () {
        var spec = spec ();
        var lines = new StringBuilder ();
        lines.append_printf ("Node        %s\n", node);
        lines.append_printf ("CT ID       %lld\n", spec.vmid);
        lines.append_printf ("Hostname    %s\n", spec.hostname != "" ? spec.hostname : "(none)");
        lines.append_printf ("Template    %s\n", GuestConfig.volume_name (spec.template));
        lines.append_printf ("Type        %s%s\n", spec.unprivileged ? "unprivileged" : "privileged",
                             spec.nesting ? ", nesting" : "");
        lines.append_printf ("Root disk   %d GiB on %s\n", spec.disk_gib, spec.storage);
        lines.append_printf ("CPU         %d core%s\n", spec.cores, spec.cores == 1 ? "" : "s");
        lines.append_printf ("Memory      %lld MiB, swap %lld MiB\n", spec.memory_mib, spec.swap_mib);
        lines.append_printf ("Network     %s\n", spec.bridge != "" ? spec.nic_value () : "none");
        return lines.str;
    }
}

}
