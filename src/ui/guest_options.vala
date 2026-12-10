/* A guest's options as Proxmox keeps them: name, tags, start-up order,
 * the VM's machine and firmware, a container's resources, features, DNS
 * and network. Only keys that changed are written, with the config's
 * digest, so an edit made elsewhere meanwhile is refused rather than lost.
 *
 * Fields are declared in a table: each knows its config key (and, for
 * property strings such as "startup" or "features", its sub-key), how to
 * show itself, and what it is when nothing is set. */

namespace Proxima {

namespace OptionFields {

    public abstract class Field : Object {
        public string key;
        public string? sub;
        public Gtk.Widget widget;

        /* What to write, or null for "not set". */
        public abstract string? read ();
        public abstract void load (string? current);
    }

    public class Text : Field {
        private Gtk.Entry entry;
        public Text (string key, string? sub, string placeholder) {
            this.key = key;
            this.sub = sub;
            entry = new Gtk.Entry ();
            entry.placeholder_text = placeholder;
            entry.width_chars = 28;
            widget = entry;
        }
        public override string? read () {
            var text = entry.text.strip ();
            return text != "" ? text : null;
        }
        public override void load (string? current) {
            entry.text = current ?? "";
        }
        public Gtk.Entry get_entry () {
            return entry;
        }
    }

    public class Number : Field {
        private Gtk.SpinButton spin;
        private double empty;
        public Number (string key, string? sub, double min, double max, double step, double empty, int digits = 0) {
            this.key = key;
            this.sub = sub;
            this.empty = empty;
            spin = Forms.spin (min, max, step, empty);
            spin.digits = digits;
            widget = spin;
        }
        public Number memory () {
            Forms.memory (spin);
            return this;
        }
        public override string? read () {
            if (spin.value == empty) {
                return null;
            }
            return spin.digits > 0 ? "%g".printf (spin.value) : "%lld".printf ((int64) spin.value);
        }
        public override void load (string? current) {
            spin.value = current != null && current != "" ? double.parse (current) : empty;
        }
    }

    public class Flag : Field {
        private Gtk.CheckButton check;
        private bool default_on;
        public Flag (string key, string? sub, string label, bool default_on = false) {
            this.key = key;
            this.sub = sub;
            this.default_on = default_on;
            check = new Gtk.CheckButton.with_label (label);
            widget = check;
        }
        public override string? read () {
            if (check.active == default_on) {
                return null;
            }
            return check.active ? "1" : "0";
        }
        public override void load (string? current) {
            check.active = current == null || current == "" ? default_on : current != "0";
        }
    }

    public class Pick : Field {
        private Gtk.ComboBoxText combo;
        public Pick (string key, string? sub, string[,] pairs) {
            this.key = key;
            this.sub = sub;
            combo = Forms.choices (pairs, "");
            widget = combo;
        }
        public override string? read () {
            var id = combo.active_id ?? "";
            return id != "" ? id : null;
        }
        public override void load (string? current) {
            var value = current ?? "";
            combo.active_id = value;
            if (combo.active_id == null && value != "") {
                // Something this list does not know: keep it choosable.
                combo.append (value, value);
                combo.active_id = value;
            } else if (combo.active_id == null) {
                combo.active = 0;
            }
        }
    }

    /* A property string's main value may be written bare ("host,flags=")
     * or by name ("cputype=host"); whichever it was stays. */
    public string? get_sub (string? text, string sub) {
        var pairs = Devices.parse_pairs (text);
        var named = Devices.get_pair (pairs, sub);
        if (named == null && sub == "cputype") {
            foreach (var pair in pairs) {
                if (pair.key == null) {
                    return pair.value;
                }
            }
        }
        return named;
    }

    private Devices.Pair[] set_sub (Devices.Pair[] pairs, string sub, string? value) {
        if (sub == "cputype") {
            Devices.Pair[] result = {};
            var done = false;
            foreach (var pair in pairs) {
                if (pair.key == null) {
                    if (value != null && !done) {
                        result += new Devices.Pair (null, value);
                        done = true;
                    }
                    continue;
                }
                result += pair;
            }
            if (done) {
                return Devices.set_pair (result, sub, null);
            }
            return Devices.set_pair (result, sub, value);
        }
        return Devices.set_pair (pairs, sub, value);
    }

    /* The value of 'key' after the fields that write into it have had their
     * say, or null to delete it. */
    public string? merged (Field[] fields, string key, string? original) {
        string? plain = original;
        var pairs = Devices.parse_pairs (original);
        var has_sub = false;
        foreach (var field in fields) {
            if (field.key != key) {
                continue;
            }
            if (field.sub == null) {
                plain = field.read ();
            } else {
                has_sub = true;
                pairs = set_sub (pairs, field.sub, field.read ());
            }
        }
        if (!has_sub) {
            return plain;
        }
        var text = Devices.render_pairs (pairs);
        return text != "" ? text : null;
    }
}

public class GuestOptionsDialog : Gtk.Dialog {
    private Guest guest;
    private ProxmoxApi api;
    private JsonValue config;
    private OptionFields.Field[] fields = {};
    private Gtk.Notebook notebook;
    private Gtk.Label message;
    private string original_tags;
    private Gtk.Entry tags_entry;
    private Gtk.ListStore? nets;     // key, raw value, summary

    public GuestOptionsDialog (Gtk.Window parent, ProxmoxApi api, Guest guest, JsonValue config) {
        Object (title: "Options - %s".printf (guest.label), transient_for: parent, modal: true, use_header_bar: 0);
        this.api = api;
        this.guest = guest;
        this.config = config;
        set_default_size (620, 560);
        add_button ("Cancel", Gtk.ResponseType.CANCEL);
        var ok = add_button ("Save", Gtk.ResponseType.OK);
        ok.get_style_context ().add_class ("suggested-action");

        notebook = new Gtk.Notebook ();
        notebook.append_page (scrolled_page (general_page ()), new Gtk.Label ("General"));
        if (guest.is_container) {
            notebook.append_page (scrolled_page (resources_page ()), new Gtk.Label ("Resources"));
            notebook.append_page (network_page (), new Gtk.Label ("Network"));
            notebook.append_page (scrolled_page (container_page ()), new Gtk.Label ("Features and DNS"));
        } else {
            notebook.append_page (scrolled_page (system_page ()), new Gtk.Label ("System"));
            notebook.append_page (scrolled_page (cpu_page ()), new Gtk.Label ("Processor"));
        }
        foreach (var field in fields) {
            var current = config.has (field.key) ? config.get (field.key).as_string () : null;
            if (field.sub != null) {
                current = OptionFields.get_sub (current, field.sub);
            }
            field.load (current);
        }
        message = new Gtk.Label (null);
        message.xalign = 0;
        message.wrap = true;
        message.margin = 6;
        var box = get_content_area ();
        box.pack_start (notebook, true, true, 0);
        box.pack_start (message, false, false, 0);
        Theme.decorate (this);
        show_all ();
        if (guest.running) {
            Forms.say (message, "Some changes to a running guest wait until it is next restarted.", false);
        }
    }

    private static Gtk.Widget scrolled_page (Gtk.Widget child) {
        var scroll = new Gtk.ScrolledWindow (null, null);
        scroll.hscrollbar_policy = Gtk.PolicyType.NEVER;
        scroll.add (child);
        return scroll;
    }

    private T field<T> (FormGrid grid, string? label, OptionFields.Field field, string? tooltip = null) {
        fields += field;
        if (label == null) {
            grid.add_wide (field.widget, tooltip);
        } else {
            grid.add_row (label, field.widget, tooltip);
        }
        return (T) field;
    }

    private Gtk.Widget general_page () {
        var grid = new FormGrid ();
        if (guest.is_container) {
            field<OptionFields.Text> (grid, "Hostname", new OptionFields.Text ("hostname", null, guest.name));
        } else {
            field<OptionFields.Text> (grid, "Name", new OptionFields.Text ("name", null, ""));
        }
        tags_entry = new Gtk.Entry ();
        original_tags = config.get_str ("tags");
        tags_entry.text = original_tags.replace (";", " ");
        tags_entry.placeholder_text = "web production";
        grid.add_row ("Tags", tags_entry, "Separated by spaces");
        grid.add_heading ("Start-up");
        field<OptionFields.Flag> (grid, null, new OptionFields.Flag ("onboot", null, "Start when the node boots"));
        field<OptionFields.Number> (grid, "Order", new OptionFields.Number ("startup", "order", -1, 10000, 1, -1),
                                  "Lower starts first and stops last. -1 for no particular order.");
        field<OptionFields.Number> (grid, "Delay after start (s)", new OptionFields.Number ("startup", "up", -1, 7200, 1, -1),
                                  "Wait this long before starting the next guest");
        field<OptionFields.Number> (grid, "Shutdown timeout (s)", new OptionFields.Number ("startup", "down", -1, 7200, 1, -1),
                                  "How long a shutdown may take before the guest is stopped");
        grid.add_heading ("Safety");
        field<OptionFields.Flag> (grid, null, new OptionFields.Flag ("protection", null,
                                                                  "Protection: refuse to delete it or its disks"));
        if (!guest.is_container) {
            field<OptionFields.Flag> (grid, null, new OptionFields.Flag ("reboot", null,
                                                                      "Let a reboot inside the guest restart it", true),
                                    "When off, a reboot from inside the VM shuts it down instead");
        }
        return grid;
    }

    private Gtk.Widget system_page () {
        var grid = new FormGrid ();
        string[,] os = new string[GuestConfig.os_types ().length, 2];
        var types = GuestConfig.os_types ();
        for (int i = 0; i < types.length; i++) {
            os[i, 0] = types[i].id;
            os[i, 1] = types[i].label;
        }
        field<OptionFields.Pick> (grid, "Guest OS", new OptionFields.Pick ("ostype", null, os),
                                "Proxmox tunes timers and devices for it");
        field<OptionFields.Pick> (grid, "Firmware", new OptionFields.Pick ("bios", null, {
            { "", "SeaBIOS (legacy BIOS)" }, { "ovmf", "OVMF (UEFI)" },
        }), "UEFI needs an EFI disk, added from Hardware");
        field<OptionFields.Pick> (grid, "Machine", new OptionFields.Pick ("machine", null, {
            { "", "i440fx (default)" }, { "q35", "q35" }, { "pc", "i440fx" },
        }), "q35 offers PCI Express, which passthrough and Windows 11 want");
        field<OptionFields.Pick> (grid, "SCSI controller", new OptionFields.Pick ("scsihw", null, {
            { "", "LSI 53C895A (default)" }, { "virtio-scsi-single", "VirtIO SCSI single" },
            { "virtio-scsi-pci", "VirtIO SCSI" }, { "megasas", "MegaRAID SAS 8708EM2" },
            { "lsi", "LSI 53C895A" }, { "lsi53c810", "LSI 53C810" }, { "pvscsi", "VMware PVSCSI" },
        }), "VirtIO SCSI single gives each disk its own IO thread");
        field<OptionFields.Text> (grid, "Hotplug", new OptionFields.Text ("hotplug", null, "network,disk,usb"),
                                "What can be added while it runs: network, disk, cpu, memory, usb, or 0 for none");
        grid.add_heading ("Behaviour");
        field<OptionFields.Flag> (grid, null, new OptionFields.Flag ("acpi", null, "ACPI", true));
        field<OptionFields.Flag> (grid, null, new OptionFields.Flag ("kvm", null, "Hardware virtualization (KVM)", true),
                                "Off only for nested setups where KVM is unavailable: everything gets very slow");
        field<OptionFields.Flag> (grid, null, new OptionFields.Flag ("tablet", null, "Tablet pointer", true),
                                "Absolute pointer, so the mouse lines up in VNC consoles");
        field<OptionFields.Flag> (grid, null, new OptionFields.Flag ("localtime", null, "Hardware clock in local time"),
                                "Windows expects this; Proxmox turns it on for Windows OS types by itself");
        field<OptionFields.Flag> (grid, null, new OptionFields.Flag ("numa", null, "NUMA"));
        field<OptionFields.Text> (grid, "Start date", new OptionFields.Text ("startdate", null, "now"),
                                "The clock the VM starts with, as 2006-06-17T16:01:21 or now");
        field<OptionFields.Text> (grid, "Hook script", new OptionFields.Text ("hookscript", null, "local:snippets/hook.pl"));
        return grid;
    }

    private Gtk.Widget cpu_page () {
        var grid = new FormGrid ();
        field<OptionFields.Pick> (grid, "CPU type", new OptionFields.Pick ("cpu", "cputype", {
            { "", "Default (kvm64 / x86-64-v2-AES)" }, { "host", "host - everything this CPU has" },
            { "x86-64-v2-AES", "x86-64-v2-AES" }, { "x86-64-v3", "x86-64-v3" }, { "x86-64-v4", "x86-64-v4" },
            { "kvm64", "kvm64" }, { "qemu64", "qemu64" }, { "max", "max" },
        }), "host is fastest but ties live migration to identical CPUs");
        field<OptionFields.Number> (grid, "vCPUs", new OptionFields.Number ("vcpus", null, 0, 1024, 1, 0),
                                  "How many of sockets x cores are plugged in at start; 0 for all");
        field<OptionFields.Number> (grid, "CPU limit", new OptionFields.Number ("cpulimit", null, 0, 128, 0.25, 0, 2),
                                  "At most this many cores' worth of time; 0 for no limit");
        field<OptionFields.Number> (grid, "CPU units", new OptionFields.Number ("cpuunits", null, 0, 10000, 1, 0),
                                  "Relative weight against other guests (100 is the default); 0 to leave it");
        field<OptionFields.Text> (grid, "CPU affinity", new OptionFields.Text ("affinity", null, "0-3,8"),
                                "Host cores the VM may run on");
        return grid;
    }

    private Gtk.Widget resources_page () {
        var grid = new FormGrid ();
        field<OptionFields.Number> (grid, "Cores", new OptionFields.Number ("cores", null, 0, 512, 1, 0),
                                  "0 for every core the host has");
        field<OptionFields.Number> (grid, "CPU limit", new OptionFields.Number ("cpulimit", null, 0, 512, 0.25, 0, 2),
                                  "0 for no limit");
        field<OptionFields.Number> (grid, "CPU units", new OptionFields.Number ("cpuunits", null, 0, 500000, 1, 0),
                                  "Relative weight; 0 to leave it at the default");
        field<OptionFields.Number> (grid, "Memory (MiB)", new OptionFields.Number ("memory", null, 16, 4194304, 64, 512).memory ());
        field<OptionFields.Number> (grid, "Swap (MiB)", new OptionFields.Number ("swap", null, 0, 4194304, 64, 512).memory ());
        grid.add_note ("Containers take memory and CPU changes at once, even while running. Disks and mount "
                       + "points are under Hardware.");
        return grid;
    }

    private Gtk.Widget container_page () {
        var grid = new FormGrid ();
        grid.add_heading ("Features");
        var unprivileged = config.get_str ("unprivileged") == "1";
        field<OptionFields.Flag> (grid, null, new OptionFields.Flag ("features", "nesting", "Nesting"),
                                "Containers or systemd sandboxing inside this container");
        field<OptionFields.Flag> (grid, null, new OptionFields.Flag ("features", "keyctl", "keyctl"),
                                "For Docker inside an unprivileged container");
        field<OptionFields.Flag> (grid, null, new OptionFields.Flag ("features", "fuse", "FUSE"));
        field<OptionFields.Flag> (grid, null, new OptionFields.Flag ("features", "mknod", "Create device nodes (mknod)"));
        if (!unprivileged) {
            field<OptionFields.Text> (grid, "Mount types", new OptionFields.Text ("features", "mount", "nfs;cifs"),
                                    "Filesystems a privileged container may mount itself");
        }
        grid.add_note (unprivileged ? "Unprivileged container: its root is not the host's root."
                                    : "Privileged container: its root is the host's root.");
        grid.add_heading ("DNS");
        field<OptionFields.Text> (grid, "DNS domain", new OptionFields.Text ("searchdomain", null, "the host's"));
        field<OptionFields.Text> (grid, "DNS servers", new OptionFields.Text ("nameserver", null, "the host's"),
                                "Separated by spaces");
        grid.add_heading ("Console");
        field<OptionFields.Pick> (grid, "Console mode", new OptionFields.Pick ("cmode", null, {
            { "", "tty (default)" }, { "console", "/dev/console" }, { "shell", "shell" },
        }));
        field<OptionFields.Number> (grid, "TTYs", new OptionFields.Number ("tty", null, 0, 6, 1, 2));
        return grid;
    }

    private Gtk.Widget network_page () {
        nets = new Gtk.ListStore (3, typeof (string), typeof (string), typeof (string));
        for (int i = 0; i < 32; i++) {
            var key = "net%d".printf (i);
            if (config.has (key)) {
                append_net (key, config.get_str (key));
            }
        }
        var view = new Gtk.TreeView.with_model (nets);
        view.append_column (new Gtk.TreeViewColumn.with_attributes ("Device", new Gtk.CellRendererText (), "text", 0));
        var renderer = new Gtk.CellRendererText ();
        renderer.ellipsize = Pango.EllipsizeMode.END;
        var col = new Gtk.TreeViewColumn.with_attributes ("Configuration", renderer, "text", 2);
        col.expand = true;
        view.append_column (col);
        view.tooltip_column = 1;
        var add = new Gtk.Button.with_label ("Add...");
        add.clicked.connect (() => {
            string? slot = null;
            for (int i = 0; i < 32 && slot == null; i++) {
                var key = "net%d".printf (i);
                if (net_value (key) == null) {
                    slot = key;
                }
            }
            if (slot == null) {
                return;
            }
            var dialog = new ContainerNicDialog (this, api, guest.node, slot, null);
            if (dialog.run () == Gtk.ResponseType.OK) {
                append_net (slot, dialog.value);
            }
            dialog.destroy ();
        });
        var edit = new Gtk.Button.with_label ("Edit...");
        edit.clicked.connect (() => {
            Gtk.TreeModel model;
            Gtk.TreeIter iter;
            if (!view.get_selection ().get_selected (out model, out iter)) {
                return;
            }
            string key, raw;
            model.get (iter, 0, out key, 1, out raw);
            var dialog = new ContainerNicDialog (this, api, guest.node, key, raw);
            if (dialog.run () == Gtk.ResponseType.OK) {
                nets.set (iter, 1, dialog.value, 2, summary (dialog.value));
            }
            dialog.destroy ();
        });
        view.row_activated.connect (() => edit.clicked ());
        var remove = new Gtk.Button.with_label ("Remove");
        remove.clicked.connect (() => {
            Gtk.TreeModel model;
            Gtk.TreeIter iter;
            if (view.get_selection ().get_selected (out model, out iter)) {
                nets.remove (ref iter);
            }
        });
        var buttons = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6);
        buttons.pack_start (add, false, false, 0);
        buttons.pack_start (edit, false, false, 0);
        buttons.pack_end (remove, false, false, 0);
        var scroll = new Gtk.ScrolledWindow (null, null);
        scroll.shadow_type = Gtk.ShadowType.IN;
        scroll.add (view);
        var box = new Gtk.Box (Gtk.Orientation.VERTICAL, 6);
        box.border_width = 12;
        box.pack_start (scroll, true, true, 0);
        box.pack_start (buttons, false, false, 0);
        return box;
    }

    private static string summary (string raw) {
        var pairs = Devices.parse_pairs (raw);
        string[] parts = {};
        parts += "%s on %s".printf (Devices.get_pair (pairs, "name", "?"), Devices.get_pair (pairs, "bridge", "?"));
        var ip = Devices.get_pair (pairs, "ip");
        if (ip != null) {
            parts += ip;
        }
        var ip6 = Devices.get_pair (pairs, "ip6");
        if (ip6 != null) {
            parts += ip6;
        }
        var tag = Devices.get_pair (pairs, "tag");
        if (tag != null) {
            parts += "VLAN %s".printf (tag);
        }
        if (Devices.get_pair (pairs, "link_down") == "1") {
            parts += "disconnected";
        }
        return string.joinv (", ", parts);
    }

    private void append_net (string key, string raw) {
        Gtk.TreeIter iter;
        nets.append (out iter);
        nets.set (iter, 0, key, 1, raw, 2, summary (raw));
    }

    private string? net_value (string key) {
        string? found = null;
        nets.foreach ((model, path, iter) => {
            string k, raw;
            model.get (iter, 0, out k, 1, out raw);
            if (k == key) {
                found = raw;
                return true;
            }
            return false;
        });
        return found;
    }

    /* What Save writes: the changed keys, and the ones to delete. */
    public FormData changes (out string[] deleted) {
        var form = new FormData ();
        string[] gone = {};
        var keys = new GenericSet<string> (str_hash, str_equal);
        string[] ordered = {};
        foreach (var field in fields) {
            if (!keys.contains (field.key)) {
                keys.add (field.key);
                ordered += field.key;
            }
        }
        foreach (var key in ordered) {
            var original = config.has (key) ? config.get (key).as_string () : null;
            var value = OptionFields.merged (fields, key, original);
            if (value == original || (value == null && original == "")) {
                continue;
            }
            if (value == null) {
                if (original != null) {
                    gone += key;
                }
            } else {
                form.add (key, value);
            }
        }
        var tags = GuestConfig.normalise_tags (tags_entry.text);
        if (tags != original_tags) {
            if (tags == "") {
                gone += "tags";
            } else {
                form.add ("tags", tags);
            }
        }
        if (nets != null) {
            for (int i = 0; i < 32; i++) {
                var key = "net%d".printf (i);
                var before = config.has (key) ? config.get_str (key) : null;
                var after = net_value (key);
                if (after == before) {
                    continue;
                }
                if (after == null) {
                    gone += key;
                } else {
                    form.add (key, after);
                }
            }
        }
        deleted = gone;
        return form;
    }

    public string? problem () {
        foreach (var tag in GuestConfig.normalise_tags (tags_entry.text).split (";")) {
            if (tag != "" && !GuestConfig.valid_tag (tag)) {
                return "Tags hold letters, digits and - _ + . only: %s".printf (tag);
            }
        }
        return null;
    }
}

/* One of a container's network interfaces. */
public class ContainerNicDialog : Gtk.Dialog {
    private Devices.Pair[] pairs;
    private Gtk.Entry name_entry;
    private BridgePicker bridge;
    private Gtk.Entry vlan_entry;
    private Gtk.ComboBoxText v4_mode;
    private Gtk.Entry v4_entry;
    private Gtk.Entry gw4_entry;
    private Gtk.ComboBoxText v6_mode;
    private Gtk.Entry v6_entry;
    private Gtk.Entry gw6_entry;
    private Gtk.Entry mac_entry;
    private Gtk.Entry mtu_entry;
    private Gtk.Entry rate_entry;
    private Gtk.CheckButton firewall;
    private Gtk.CheckButton connected;
    private Gtk.Label message;
    private Gtk.Widget ok;

    public ContainerNicDialog (Gtk.Window parent, ProxmoxApi api, string node, string key, string? current) {
        Object (title: "Network Device %s".printf (key), transient_for: parent, modal: true, use_header_bar: 0);
        set_default_size (480, -1);
        add_button ("Cancel", Gtk.ResponseType.CANCEL);
        ok = add_button ("OK", Gtk.ResponseType.OK);
        ok.get_style_context ().add_class ("suggested-action");
        pairs = Devices.parse_pairs (current);
        var grid = new FormGrid ();
        name_entry = entry (grid, "Name in the container", Devices.get_pair (pairs, "name", "eth" + key.substring (3)));
        bridge = new BridgePicker (api);
        bridge.load (node);
        var current_bridge = Devices.get_pair (pairs, "bridge", "vmbr0");
        bridge.bridge = current_bridge;
        grid.add_row ("Bridge", bridge);
        vlan_entry = entry (grid, "VLAN tag", Devices.get_pair (pairs, "tag", ""), "none");

        grid.add_heading ("IPv4");
        var ip = Devices.get_pair (pairs, "ip", "");
        v4_mode = Forms.choices ({ { "none", "None" }, { "dhcp", "DHCP" }, { "static", "Static" } },
                                 ip == "" ? "none" : (ip == "dhcp" ? "dhcp" : "static"));
        grid.add_row ("Mode", v4_mode);
        v4_entry = entry (grid, "Address/CIDR", ip == "dhcp" ? "" : ip, "192.168.1.20/24");
        gw4_entry = entry (grid, "Gateway", Devices.get_pair (pairs, "gw", ""), "192.168.1.1");
        grid.add_heading ("IPv6");
        var ip6 = Devices.get_pair (pairs, "ip6", "");
        v6_mode = Forms.choices ({ { "none", "None" }, { "dhcp", "DHCP" }, { "auto", "SLAAC" }, { "static", "Static" } },
                                 ip6 == "" ? "none" : (ip6 == "dhcp" || ip6 == "auto" ? ip6 : "static"));
        grid.add_row ("Mode", v6_mode);
        v6_entry = entry (grid, "Address/CIDR", ip6 == "dhcp" || ip6 == "auto" ? "" : ip6, "2001:db8::20/64");
        gw6_entry = entry (grid, "Gateway", Devices.get_pair (pairs, "gw6", ""), "");

        grid.add_heading ("Advanced");
        mac_entry = entry (grid, "MAC address", Devices.get_pair (pairs, "hwaddr", ""), "generated");
        mtu_entry = entry (grid, "MTU", Devices.get_pair (pairs, "mtu", ""), "the bridge's");
        rate_entry = entry (grid, "Rate limit (MB/s)", Devices.get_pair (pairs, "rate", ""), "unlimited");
        firewall = new Gtk.CheckButton.with_label ("Firewall");
        firewall.active = current == null || Devices.get_pair (pairs, "firewall") == "1";
        grid.add_wide (firewall);
        connected = new Gtk.CheckButton.with_label ("Connected");
        connected.active = Devices.get_pair (pairs, "link_down") != "1";
        grid.add_wide (connected);
        message = grid.add_note ("");
        foreach (var widget in new Gtk.Widget[] { v4_mode, v6_mode }) {
            ((Gtk.ComboBox) widget).changed.connect (validate);
        }
        get_content_area ().pack_start (grid, true, true, 0);
        Theme.decorate (this);
        show_all ();
        validate ();
    }

    private Gtk.Entry entry (FormGrid grid, string label, string text, string placeholder = "") {
        var e = new Gtk.Entry ();
        e.text = text;
        e.placeholder_text = placeholder;
        e.changed.connect (validate);
        grid.add_row (label, e);
        return e;
    }

    private void validate () {
        v4_entry.sensitive = gw4_entry.sensitive = v4_mode.active_id == "static";
        v6_entry.sensitive = gw6_entry.sensitive = v6_mode.active_id == "static";
        var problem = "";
        if (name_entry.text.strip () == "") {
            problem = "The interface needs a name.";
        } else if (v4_mode.active_id == "static" && !GuestConfig.valid_cidr (v4_entry.text.strip (), false)) {
            problem = "Give the IPv4 address with its prefix, such as 192.168.1.20/24.";
        } else if (v6_mode.active_id == "static" && !GuestConfig.valid_cidr (v6_entry.text.strip (), true)) {
            problem = "Give the IPv6 address with its prefix, such as 2001:db8::20/64.";
        } else if (mac_entry.text.strip () != "" && !Devices.valid_mac (mac_entry.text.strip ())) {
            problem = "That is not a MAC address.";
        } else if (vlan_entry.text.strip () != "" && !Forms.digits (vlan_entry.text.strip ())) {
            problem = "The VLAN tag is a number.";
        }
        Forms.say (message, problem);
        ok.sensitive = problem == "";
    }

    private static string? optional (Gtk.Entry entry) {
        var text = entry.text.strip ();
        return text != "" && entry.sensitive ? text : null;
    }

    public string value {
        owned get {
            var p = pairs;
            p = Devices.set_pair (p, "name", name_entry.text.strip ());
            p = Devices.set_pair (p, "bridge", bridge.bridge);
            p = Devices.set_pair (p, "tag", optional (vlan_entry));
            switch (v4_mode.active_id) {
            case "dhcp": p = Devices.set_pair (p, "ip", "dhcp"); p = Devices.set_pair (p, "gw", null); break;
            case "static": p = Devices.set_pair (p, "ip", optional (v4_entry)); p = Devices.set_pair (p, "gw", optional (gw4_entry)); break;
            default: p = Devices.set_pair (p, "ip", null); p = Devices.set_pair (p, "gw", null); break;
            }
            switch (v6_mode.active_id) {
            case "dhcp":
            case "auto":
                p = Devices.set_pair (p, "ip6", v6_mode.active_id);
                p = Devices.set_pair (p, "gw6", null);
                break;
            case "static":
                p = Devices.set_pair (p, "ip6", optional (v6_entry));
                p = Devices.set_pair (p, "gw6", optional (gw6_entry));
                break;
            default:
                p = Devices.set_pair (p, "ip6", null);
                p = Devices.set_pair (p, "gw6", null);
                break;
            }
            p = Devices.set_pair (p, "hwaddr", optional (mac_entry));
            p = Devices.set_pair (p, "mtu", optional (mtu_entry));
            p = Devices.set_pair (p, "rate", optional (rate_entry));
            p = Devices.set_pair (p, "firewall", firewall.active ? "1" : null);
            p = Devices.set_pair (p, "link_down", connected.active ? null : "1");
            return Devices.render_pairs (p);
        }
    }
}

}
