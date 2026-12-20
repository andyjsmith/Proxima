/* Create a container, with the web UI's defaults: unprivileged with nesting
 * on, an 8 GiB root disk, one core, 512 MiB and as much swap, DHCP on
 * vmbr0 with the firewall on. The root password or an SSH key is the only
 * thing a template cannot be logged into without. */

namespace Proxima {

public class CreateCtDialog : Wizard {
    private ProxmoxApi api;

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

    private NicForm nic;
    private Gtk.ComboBoxText ipv4_mode;
    private Gtk.Entry ipv4_entry;
    private Gtk.Entry gw4_entry;
    private Gtk.ComboBoxText ipv6_mode;
    private Gtk.Entry ipv6_entry;
    private Gtk.Entry gw6_entry;
    private Gtk.Entry domain_entry;
    private Gtk.Entry dns_entry;

    private ParameterList parameters;
    private Gtk.CheckButton start_check;

    public CreateCtDialog (Gtk.Window? parent, ProxmoxApi api, string node) {
        Object (title: "Create: LXC Container", transient_for: parent, modal: true, use_header_bar: 0);
        this.api = api;
        build (720, 540);
        node_picker = new NodePicker (api, node);
        add_page ("general", "General", general_page ());
        add_page ("template", "Template", template_page ());
        add_page ("disks", "Disks", disk_page ());
        add_page ("cpu", "CPU", cpu_page ());
        add_page ("memory", "Memory", memory_page ());
        add_page ("network", "Network", network_page ());
        add_page ("dns", "DNS", dns_page ());
        add_page ("confirm", "Confirm", confirm_page ());
        node_picker.changed.connect (load_for_node);
        Theme.decorate (this);
        start ();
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
        keys_view.add_css_class ("monospace");
        keys_view.buffer.changed.connect (sync);
        var scroll = new Gtk.ScrolledWindow ();
        scroll.has_frame = true;
        scroll.height_request = 70;
        scroll.child = keys_view;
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

    private Gtk.Widget cpu_page () {
        var grid = new FormGrid ();
        cores_spin = Forms.spin (1, 512, 1, 1);
        grid.add_row ("Cores", cores_spin);
        grid.add_note ("CPU limit and units can be set afterwards from Options.");
        return grid;
    }

    private Gtk.Widget memory_page () {
        var grid = new FormGrid ();
        memory_spin = Forms.memory (Forms.spin (16, 4 * 1024 * 1024, 256, 512));
        grid.add_row ("Memory (MiB)", memory_spin);
        swap_spin = Forms.memory (Forms.spin (0, 4 * 1024 * 1024, 256, 512));
        grid.add_row ("Swap (MiB)", swap_spin);
        return grid;
    }

    private Gtk.Widget network_page () {
        var grid = new FormGrid ();
        nic = new NicForm (api, grid, false);
        nic.changed.connect (refresh);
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
        var box = new Gtk.Box (Gtk.Orientation.VERTICAL, 8);
        Ui.border (box, 12);
        parameters = new ParameterList ();
        Ui.pack (box, parameters, true);
        start_check = new Gtk.CheckButton.with_label ("Start after created");
        Ui.pack (box, start_check);
        return box;
    }

    private void load_key_file () {
        var chooser = new Gtk.FileChooserNative ("SSH Public Key", this, Gtk.FileChooserAction.OPEN, "Load", "Cancel");
        var ssh = Path.build_filename (Environment.get_home_dir (), ".ssh");
        if (FileUtils.test (ssh, FileTest.IS_DIR)) {
            try {
                chooser.set_current_folder (File.new_for_path (ssh));
            } catch (Error e) {
                debug ("folder not preselected: %s", e.message);
            }
        }
        if (Ui.run_native (chooser) == Gtk.ResponseType.ACCEPT) {
            try {
                string text;
                FileUtils.get_contents (Ui.chosen_path (chooser), out text);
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
        if (node == "") {
            return;
        }
        template_storage.load (node, "local");
        root_storage.load (node);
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

    private void sync () {
        var v4 = ipv4_mode.active_id == "static";
        ipv4_entry.sensitive = v4;
        gw4_entry.sensitive = v4;
        var v6 = ipv6_mode.active_id == "static";
        ipv6_entry.sensitive = v6;
        gw6_entry.sensitive = v6;
        refresh ();
    }

    protected override string? page_problem (string page) {
        switch (page) {
        case "general":
            var vmid = vmid_entry.text.strip ();
            var hostname = hostname_entry.text.strip ();
            if (vmid == "") {
                return "Enter a CT ID.";
            }
            if (!Forms.digits (vmid)) {
                return "The CT ID must be a number.";
            }
            if (int64.parse (vmid) < 100) {
                return "Proxmox reserves IDs below 100.";
            }
            if (hostname != "" && !valid_guest_name (hostname)) {
                return "Hostnames may hold letters, digits, hyphens and dots.";
            }
            if (password_entry.text != confirm_entry.text) {
                return "The passwords do not match.";
            }
            if (password_entry.text != "" && password_entry.text.length < 5) {
                return "Proxmox wants a password of at least 5 characters.";
            }
            if (password_entry.text == "" && keys_view.buffer.text.strip () == "") {
                return "Set a root password or an SSH key, or there is no way to log in.";
            }
            foreach (var tag in GuestConfig.normalise_tags (tags_entry.text).split (";")) {
                if (tag != "" && !GuestConfig.valid_tag (tag)) {
                    return "'%s' is not a valid tag.".printf (tag);
                }
            }
            return null;
        case "template":
            return template_picker.volume == "" ? "Choose a template. A storage with none needs one downloaded first." : null;
        case "disks":
            return root_storage.storage == "" ? "Choose a storage for the root disk." : null;
        case "network":
            if (ipv4_mode.active_id == "static" && !GuestConfig.valid_cidr (ipv4_entry.text.strip (), false)) {
                return "The IPv4 address needs a prefix length, such as 192.168.1.20/24.";
            }
            if (ipv4_mode.active_id == "static" && gw4_entry.text.strip () != ""
                && !GuestConfig.valid_ip (gw4_entry.text.strip (), false)) {
                return "The IPv4 gateway is not an address.";
            }
            if (ipv6_mode.active_id == "static" && !GuestConfig.valid_cidr (ipv6_entry.text.strip (), true)) {
                return "The IPv6 address needs a prefix length, such as 2001:db8::20/64.";
            }
            return nic.problem ();
        default:
            return null;
        }
    }

    protected override void entering (string page) {
        if (page == "confirm") {
            parameters.show_form (spec ().to_form (), { "password" });
        }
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
        spec.nic = nic.spec ();
        var v4 = ipv4_mode.active_id ?? "";
        spec.ipv4 = v4 == "static" ? ipv4_entry.text.strip () : v4;
        spec.gateway4 = gw4_entry.text.strip ();
        var v6 = ipv6_mode.active_id ?? "";
        spec.ipv6 = v6 == "static" ? ipv6_entry.text.strip () : v6;
        spec.gateway6 = gw6_entry.text.strip ();
        spec.dns_domain = domain_entry.text;
        spec.dns_servers = dns_entry.text;
        spec.start = start_check.active;
        return spec;
    }
}

}
