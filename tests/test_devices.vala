/* Options from recent Proxmox VE releases, written into existing device
 * lines without disturbing the rest. The expected strings match what the
 * Proxima 1.x wrote. */

using Proxima;

JsonValue parsed (string text) {
    try {
        return JsonValue.parse (text);
    } catch (JsonError e) {
        assert_not_reached ();
    }
}

void test_versions_parse_and_compare () {
    var version = Devices.PveVersion.parse ("9.3.1");
    assert (version.major == 9 && version.minor == 3 && version.patch == 1);
    assert (version.at_least (9, 2) && version.at_least (9, 3) && !version.at_least (9, 4));
    assert (!Devices.PveVersion.parse ("").at_least (1));
    assert (Devices.PveVersion.from_json (parsed ("{\"version\": \"8.4.0\", \"release\": \"8.4\"}")).at_least (8, 4));
}

void test_freeze_fs_uses_the_name_the_server_knows () {
    var new_server = Devices.PveVersion.parse ("9.2.0");
    var old_server = Devices.PveVersion.parse ("9.1.4");
    assert (Devices.set_agent_freeze ("1", false, new_server) == "enabled=1,freeze-fs=0");
    assert (Devices.set_agent_freeze ("1", false, old_server) == "enabled=1,freeze-fs-on-backup=0");
    // A line already using the old alias keeps it, whatever the server.
    assert (Devices.set_agent_freeze ("1,freeze-fs-on-backup=1", false, new_server) == "1,freeze-fs-on-backup=0");
    // Back to the default writes no key, and the line shrinks back.
    assert (Devices.set_agent_freeze ("enabled=1,freeze-fs=0", true, new_server) == "1");
    assert (Devices.set_agent_freeze ("enabled=1,type=isa,freeze-fs=0", true, new_server) == "enabled=1,type=isa");
}

void test_agent_reading () {
    assert (Devices.agent_enabled ("1"));
    assert (Devices.agent_enabled ("enabled=1,fstrim_cloned_disks=1"));
    assert (!Devices.agent_enabled ("enabled=0,type=virtio"));
    assert (!Devices.agent_enabled (null));
    assert (Devices.agent_freeze ("1"));
    assert (!Devices.agent_freeze ("1,freeze-fs-on-backup=0"));
    assert (!Devices.agent_freeze ("enabled=1,freeze-fs=0"));
}

void test_nested_virt_flag_keeps_other_flags () {
    assert (Devices.set_cpu_flag ("host", Devices.NESTED_VIRT_FLAG, 1) == "host,flags=+nested-virt");
    assert (Devices.set_cpu_flag ("host,flags=+aes;+nested-virt", "nested-virt", -1) == "host,flags=+aes");
    assert (Devices.set_cpu_flag ("cputype=EPYC,flags=-pcid", "nested-virt", 0) == "cputype=EPYC,flags=-pcid;-nested-virt");
    assert (Devices.cpu_flag ("host,flags=+aes;+nested-virt", "nested-virt") == 1);
    assert (Devices.cpu_flag ("host", "nested-virt") == -1);
    assert (Devices.cpu_model (null) == Devices.DEFAULT_CPU_MODEL);
    assert (Devices.cpu_model ("cputype=EPYC-v4") == "EPYC-v4");
    assert (Devices.nested_virt_applies ("host"));
    assert (!Devices.nested_virt_applies ("x86-64-v2-AES"));
    assert (!Devices.nested_virt_applies ("kvm64"));
}

void test_nic_link_and_mtu () {
    var pairs = Devices.parse_pairs ("virtio=BC:24:11:00:00:01,bridge=vmbr0,link_down=1");
    assert (!Devices.nic_connected (pairs));
    assert (Devices.render_pairs (Devices.set_nic_connected (pairs, true)) == "virtio=BC:24:11:00:00:01,bridge=vmbr0");
    assert (Devices.render_pairs (Devices.set_nic_connected (Devices.parse_pairs ("e1000,bridge=vmbr1"), false)) == "e1000,bridge=vmbr1,link_down=1");
    assert (Devices.valid_nic_mtu (""));
    assert (Devices.valid_nic_mtu ("1"));
    assert (Devices.valid_nic_mtu ("9000"));
    assert (!Devices.valid_nic_mtu ("100"));
    assert (!Devices.valid_nic_mtu ("70000"));
    assert (!Devices.valid_nic_mtu ("9k"));
}

int main (string[] args) {
    Test.init (ref args);
    Test.add_func ("/devices/versions", test_versions_parse_and_compare);
    Test.add_func ("/devices/freeze-fs-name", test_freeze_fs_uses_the_name_the_server_knows);
    Test.add_func ("/devices/agent-reading", test_agent_reading);
    Test.add_func ("/devices/nested-virt", test_nested_virt_flag_keeps_other_flags);
    Test.add_func ("/devices/nic-link-mtu", test_nic_link_and_mtu);
    return Test.run ();
}
