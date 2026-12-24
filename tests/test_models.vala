/* The rules that decide what a guest can do -- the cases from
 * the 1.x model tests, plus the parsing 1.x tested through
 * its UI. */

using Proxima;

void test_vga_is_spice () {
    // VirtIO-GPU is plain 'virtio' in the config, exactly the value that must
    // not be mistaken for a VNC-only adapter.
    assert (vga_is_spice ("qxl") == Tristate.YES);
    assert (vga_is_spice ("qxl2,memory=32") == Tristate.YES);
    assert (vga_is_spice ("virtio") == Tristate.YES);
    assert (vga_is_spice ("virtio-gl") == Tristate.YES);
    assert (vga_is_spice ("VirtIO") == Tristate.YES);
    assert (vga_is_spice (" virtio , memory=64 ") == Tristate.YES);
    assert (vga_is_spice ("std") == Tristate.NO);
    assert (vga_is_spice ("cirrus") == Tristate.NO);
    assert (vga_is_spice ("vmware") == Tristate.NO);
    assert (vga_is_spice ("serial0") == Tristate.NO);
    assert (vga_is_spice ("none") == Tristate.NO);
    assert (vga_is_spice ("") == Tristate.NO);
    assert (vga_is_spice (null) == Tristate.NO);
    assert (vga_is_spice ("some-future-gpu") == Tristate.UNKNOWN);
}

void test_slip_address () {
    assert_cmpstr (slip_address ("node1", 47800, 101), CompareOperator.EQ, "node1:47800/101");
    assert_cmpstr (slip_address ("10.0.0.2", 5000, 101), CompareOperator.EQ, "10.0.0.2:5000/101");
    assert_cmpstr (slip_address ("fd00::2", 5000, 101), CompareOperator.EQ, "[fd00::2]:5000/101");
    assert_cmpstr (slip_address ("[fd00::2]", 5000, 101), CompareOperator.EQ, "[fd00::2]:5000/101");
    // A settings file somebody edited.
    assert_cmpstr (slip_address ("node1", 0, 101), CompareOperator.EQ, "node1:47800/101");
}

void test_args_have_slipstream () {
    // What "slip-proxmox on" writes, alone and beside somebody's own.
    assert (args_have_slipstream ("-display dbus,p2p=yes,audiodev=slipaudio -audiodev dbus,id=slipaudio"));
    assert (args_have_slipstream ("-cpu host  -display dbus,p2p=yes"));
    assert (args_have_slipstream ("-display dbus"));
    assert (!args_have_slipstream ("-display none"));
    assert (!args_have_slipstream ("-audiodev dbus,id=x"));
    assert (!args_have_slipstream ("-name dbus,x -display"));
    assert (!args_have_slipstream (""));
    assert (!args_have_slipstream (null));
}

void test_vga_head_limit () {
    // Plain 'qxl' is already four heads.
    assert (vga_head_limit ("qxl") == 4);
    assert (vga_head_limit ("qxl2") == 4);
    assert (vga_head_limit ("qxl,memory=64") == 4);
    assert (vga_head_limit (" QXL ") == 4);
    assert (vga_head_limit ("virtio") == 1);
    assert (vga_head_limit ("virtio-gl") == 1);
    assert (vga_head_limit ("std") == 1);
    assert (vga_head_limit ("") == 1);
    assert (vga_head_limit (null) == 1);
    assert (vga_memory_mib ("qxl,memory=64") == 64);
    assert (vga_memory_mib ("qxl") == DEFAULT_VGA_MEMORY_MIB);
}

string ports_of (string json) {
    try {
        return string.joinv (",", spice_usb_ports (json != "" ? JsonValue.parse (json) : null));
    } catch (JsonError e) {
        assert_not_reached ();
    }
}

void test_spice_usb_ports () {
    // A passthrough entry shares the key and is not a redirection port.
    assert_cmpstr (ports_of ("{\"usb0\": \"spice\"}"), CompareOperator.EQ, "usb0");
    assert_cmpstr (ports_of ("{\"usb2\": \" SPICE \"}"), CompareOperator.EQ, "usb2");
    assert_cmpstr (ports_of ("{\"usb0\": \"host=1234:5678\"}"), CompareOperator.EQ, "");
    assert_cmpstr (ports_of ("{\"usb0\": \"host=1-4,usb3=1\"}"), CompareOperator.EQ, "");
    assert_cmpstr (ports_of ("{\"usb1\": \"spice\", \"usb0\": \"spice\"}"), CompareOperator.EQ, "usb0,usb1");
    assert_cmpstr (ports_of ("{\"usbx\": \"spice\"}"), CompareOperator.EQ, "");
    assert_cmpstr (ports_of ("{\"vga\": \"qxl\", \"net0\": \"virtio\"}"), CompareOperator.EQ, "");
    assert_cmpstr (ports_of ("{}"), CompareOperator.EQ, "");
    assert_cmpstr (ports_of (""), CompareOperator.EQ, "");
}

void test_guest_names () {
    foreach (unowned string bad in new string[] { "web 01", "web/01", "-web01", "web01-", "", "a..b" }) {
        assert (!valid_guest_name (bad));
    }
    foreach (unowned string good in new string[] { "web01", "web-01", "a.b.c", "1" }) {
        assert (valid_guest_name (good));
    }
}

// Verbatim from Proxmox with QEMU/SPICE 0.15.2. This exact text was once read
// as "nobody is connected", which silently threw people off their consoles.
const string REAL_BUSY = "Server:\n     address: 127.0.0.1:61000 [tls]\n    migrated: false\n        auth: spice\n    compiled: 0.15.2\n  mouse-mode: client\nChannel:\n     address: 127.0.0.1:42220 [tls]\n     session: 1938609120\n     channel: 1:0\n     channel name: main\nChannel:\n     address: 127.0.0.1:42234 [tls]\n     session: 1938609120\n     channel: 3:0\n     channel name: inputs\nChannel:\n     address: 127.0.0.1:42242 [tls]\n     session: 1938609120\n     channel: 2:0\n     channel name: display\nChannel:\n     address: 127.0.0.1:42232 [tls]\n     session: 1938609120\n     channel: 4:0\n     channel name: cursor\n";
const string REAL_IDLE = "Server:\n     address: 127.0.0.1:61002 [tls]\n    migrated: false\n        auth: spice\n    compiled: 0.15.2\n  mouse-mode: client\nChannels: none";

void test_parse_real_info_spice () {
    int count;
    string[] addresses;

    assert (parse_spice_clients (REAL_BUSY, out count, out addresses));
    assert (count == 1);
    assert (addresses.length == 4);
    foreach (unowned string address in addresses) {
        assert (!address.has_suffix ("[tls]"));
    }

    assert (parse_spice_clients (REAL_IDLE, out count, out addresses));
    assert (count == 0);
    assert (addresses.length == 0);

    // Two viewers differ only by their session number.
    assert (parse_spice_clients (REAL_BUSY + REAL_BUSY.replace ("1938609120", "999999"), out count, out addresses));
    assert (count == 2);
    assert (addresses.length == 8);
}

void test_unrecognised_replies_mean_cannot_tell () {
    // Never "empty": a monitor that would not answer is not evidence that
    // nobody is on the console.
    int count;
    string[] addresses;
    foreach (unowned string text in new string[] { "", "who knows", "Permission denied" }) {
        assert (!parse_spice_clients (text, out count, out addresses));
    }
}

void test_guest_from_api () {
    try {
        var guest = Guest.from_api (JsonValue.parse (
            """{"vmid": 101, "name": "web", "node": "pve1", "type": "qemu", "status": "running",""" +
            """ "template": 0, "cpu": 0.25, "maxcpu": 4, "mem": 1073741824, "maxmem": 4294967296,""" +
            """ "uptime": 90061, "tags": "prod;web,prod"}"""));
        guest.connection = "pve.example";
        assert_cmpstr (guest.key, CompareOperator.EQ, "pve.example/pve1/qemu/101");
        assert_cmpstr (guest.label, CompareOperator.EQ, "web (101)");
        assert_cmpstr (guest.display_name ("id"), CompareOperator.EQ, "101 (web)");
        assert_cmpstr (guest.cpu_text (), CompareOperator.EQ, "25% of 4");
        assert_cmpstr (guest.memory_text (), CompareOperator.EQ, "1.0 GiB / 4.0 GiB");
        assert_cmpstr (guest.uptime_text (), CompareOperator.EQ, "1d 01:01");
        assert_cmpstr (string.joinv ("|", guest_tags (guest.tags)), CompareOperator.EQ, "prod|web");
        assert (guest.has_console);

        var unnamed = Guest.from_api (JsonValue.parse ("{\"vmid\": 7, \"status\": \"io-error\"}"));
        assert_cmpstr (unnamed.name, CompareOperator.EQ, "VM 7");
        assert (unnamed.has_console && !unnamed.running);
        assert_cmpstr (unnamed.uid, CompareOperator.EQ, "");

        // Proxmox VE 9's host memory and 9.3's unique ID, when sent.
        var newer = Guest.from_api (JsonValue.parse (
            """{"vmid": 5, "status": "running", "mem": 1073741824, "maxmem": 4294967296,""" +
            """ "memhost": 2147483648, "uid": "3f2a"}"""));
        assert_cmpstr (newer.memory_detail_text (), CompareOperator.EQ, "1.0 GiB / 4.0 GiB  (2.0 GiB on the host)");
        assert_cmpstr (newer.uid, CompareOperator.EQ, "3f2a");
        assert_cmpstr (guest.memory_detail_text (), CompareOperator.EQ, guest.memory_text ());
    } catch (JsonError e) {
        assert_not_reached ();
    }
}

void test_node_status () {
    try {
        var status = NodeStatus.from_api (JsonValue.parse (
            """{"uptime": 3600, "cpu": 0.5, "wait": 0.01, "loadavg": ["1.50", "0.75"],""" +
            """ "cpuinfo": {"cpus": 8, "model": "AMD Ryzen", "sockets": 1, "mhz": "3400.000"},""" +
            """ "memory": {"used": 1073741824, "total": 4294967296}, "swap": {"total": 0},""" +
            """ "rootfs": {"used": 50, "total": 100}, "kversion": "Linux 6.8", "pveversion": "pve-manager/8.2"}"""));
        assert_cmpstr (status.load_text (), CompareOperator.EQ, "1.50, 0.75, 0.00");
        assert (status.memory_fraction == 0.25);
        assert (status.disk_fraction == 0.5);
        assert_cmpstr (status.swap_text (), CompareOperator.EQ, "none configured");
        assert_cmpstr (status.cpu_text (), CompareOperator.EQ, "50.0% of 8 CPU(s)");
        assert_cmpstr (status.processors_text (), CompareOperator.EQ, "8 x AMD Ryzen  (1 socket)");
        assert_cmpstr (status.uptime_text (), CompareOperator.EQ, "01:00");
    } catch (JsonError e) {
        assert_not_reached ();
    }
}

void test_human_age () {
    int64 now = 1000000000;
    assert_cmpstr (human_age (now - 30, now), CompareOperator.EQ, "just now");
    assert_cmpstr (human_age (now - 60, now), CompareOperator.EQ, "1 minute ago");
    assert_cmpstr (human_age (now - 7200, now), CompareOperator.EQ, "2 hours ago");
    assert_cmpstr (human_age (now - 86400 * 400, now), CompareOperator.EQ, "1 year ago");
    assert_cmpstr (human_age (now + 10, now), CompareOperator.EQ, "in the future");
    assert_cmpstr (human_age (0, now), CompareOperator.EQ, "");
}

void test_split_host () {
    string host;
    uint16 port;
    split_host ("pve.example", out host, out port);
    assert (host == "pve.example" && port == 8006);
    split_host ("pve.example:9006", out host, out port);
    assert (host == "pve.example" && port == 9006);
    split_host ("https://pve.example:8007/#v1:0:18:4", out host, out port);
    assert (host == "pve.example" && port == 8007);
    split_host ("[fd00::1]:9000", out host, out port);
    assert (host == "fd00::1" && port == 9000);
    split_host ("fd00::1", out host, out port);
    assert (host == "fd00::1" && port == 8006);
    split_host ("  pve:abc ", out host, out port);
    assert (host == "pve" && port == 8006);
}

int main (string[] args) {
    Test.init (ref args);
    Test.add_func ("/models/vga-is-spice", test_vga_is_spice);
    Test.add_func ("/models/vga-head-limit", test_vga_head_limit);
    Test.add_func ("/models/spice-usb-ports", test_spice_usb_ports);
    Test.add_func ("/models/guest-names", test_guest_names);
    Test.add_func ("/models/parse-real-info-spice", test_parse_real_info_spice);
    Test.add_func ("/models/unrecognised-replies-mean-cannot-tell", test_unrecognised_replies_mean_cannot_tell);
    Test.add_func ("/models/guest-from-api", test_guest_from_api);
    Test.add_func ("/models/slip-address", test_slip_address);
    Test.add_func ("/models/args-have-slipstream", test_args_have_slipstream);
    Test.add_func ("/models/node-status", test_node_status);
    Test.add_func ("/models/human-age", test_human_age);
    Test.add_func ("/models/split-host", test_split_host);
    return Test.run ();
}
