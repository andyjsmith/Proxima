/* Guest configuration: sizes, the drives a config holds, boot order, and the
 * forms that create a VM or a container. */

using Proxima;
using Proxima.GuestConfig;

JsonValue config_of (string text) {
    try {
        return JsonValue.parse (text);
    } catch (JsonError e) {
        error ("bad fixture: %s", e.message);
    }
}

void test_sizes_read_and_write_as_proxmox_does () {
    assert (parse_size ("32G") == (int64) 32 << 30);
    assert (parse_size ("512M") == (int64) 512 << 20);
    assert (parse_size ("1.5T") == (int64) 3 << 39);
    assert (parse_size ("4096") == 4096);
    assert (parse_size ("") == -1);
    assert (parse_size ("lots") == -1);
    assert (proxmox_size ((int64) 32 << 30) == "32G");
    assert (proxmox_size ((int64) 1536 << 20) == "1536M");
    assert (proxmox_size (1000) == "1000");
    assert (human_size ((int64) 3 << 29) == "1.5 GiB");
    assert (human_size (512) == "512 B");
    // Memory boxes: plain numbers are MiB, units are converted.
    assert (parse_mib ("2048") == 2048);
    assert (parse_mib ("4G") == 4096);
    assert (parse_mib ("4GB") == 4096);
    assert (parse_mib ("4 GiB") == 4096);
    assert (parse_mib ("1.5g") == 1536);
    assert (parse_mib ("512M") == 512);
    assert (parse_mib ("512mb") == 512);
    assert (parse_mib ("1T") == 1048576);
    assert (parse_mib ("2048K") == 2);
    assert (parse_mib ("") == -1);
    assert (parse_mib ("lots") == -1);
    assert (parse_mib ("G") == -1);
    assert (parse_mib ("-1G") == -1);
}

void test_volumes_split_into_storage_and_name () {
    assert (storage_of ("local-lvm:vm-100-disk-0") == "local-lvm");
    assert (storage_of ("none") == "");
    assert (storage_of ("/dev/sdb") == "");
    assert (volume_name ("local:iso/debian-13.iso") == "debian-13.iso");
    assert (volume_name ("local:vztmpl/alpine.tar.xz") == "alpine.tar.xz");
}

void test_drives_are_found_classified_and_ordered () {
    var config = config_of ("""{
        "scsi1": "local-lvm:vm-100-disk-1,size=8G",
        "ide2": "local:iso/debian.iso,media=cdrom,size=600M",
        "scsi0": "local-lvm:vm-100-disk-0,iothread=1,size=32G",
        "efidisk0": "local-lvm:vm-100-disk-2,efitype=4m,size=4M",
        "ide0": "local-lvm:vm-100-cloudinit,media=cdrom",
        "unused0": "local-lvm:vm-100-disk-3",
        "net0": "virtio=BC:24:11:00:00:01,bridge=vmbr0",
        "scsihw": "virtio-scsi-single",
        "sata9": "local:junk"
    }""");
    var drives = drives (config, false);
    string[] keys = {};
    foreach (var drive in drives) {
        keys += drive.key;
    }
    assert (string.joinv (",", keys) == "ide0,ide2,scsi0,scsi1,efidisk0,unused0");
    assert (drives[0].kind == DriveKind.CLOUDINIT);
    assert (drives[1].kind == DriveKind.CDROM);
    assert (drives[2].kind == DriveKind.DISK);
    assert (drives[2].size_bytes == (int64) 32 << 30);
    assert (drives[2].storage == "local-lvm");
    assert (drives[2].bus == "scsi");
    assert (drives[2].resizable);
    assert (!drives[1].resizable);
    assert (drives[4].kind == DriveKind.EFI);
    assert (drives[5].kind == DriveKind.UNUSED);
    assert (free_slot (config, "scsi") == "scsi2");
    assert (free_slot (config, "ide") == "ide1");
}

void test_container_drives () {
    var config = config_of ("""{
        "rootfs": "local-lvm:vm-200-disk-0,size=8G",
        "mp1": "local-lvm:vm-200-disk-1,mp=/srv,size=16G",
        "mp0": "/mnt/host,mp=/host",
        "net0": "name=eth0,bridge=vmbr0,ip=dhcp"
    }""");
    var drives = drives (config, true);
    assert (drives.length == 3);
    assert (drives[0].kind == DriveKind.ROOTFS);
    assert (drives[1].key == "mp0" && !drives[1].on_storage);
    assert (drives[2].key == "mp1" && drives[2].resizable);
}

void test_boot_order_round_trips () {
    var config = config_of ("""{"boot": "order=scsi0;ide2;net0", "scsi0": "x:1", "ide2": "none,media=cdrom",
                                "net0": "virtio,bridge=vmbr0"}""");
    var order = boot_order (config);
    assert (order.length == 3 && order[0] == "scsi0" && order[2] == "net0");
    assert (render_boot_order (order) == "order=scsi0;ide2;net0");
    assert (boot_order (config_of ("""{"boot": "cdn"}""")).length == 0);
    var devices = bootable_devices (config);
    assert (string.joinv (",", devices) == "ide2,scsi0,net0");
}

void test_vm_form_matches_what_the_web_ui_sends () {
    var spec = new VmSpec ();
    spec.vmid = 123;
    spec.name = "web1";
    spec.ostype = "win11";
    spec.iso = "local:iso/win11.iso";
    spec.bios = "ovmf";
    spec.efi_storage = "local-lvm";
    spec.tpm_storage = "local-lvm";
    var disk = new DiskSpec ();
    disk.storage = "local-lvm";
    disk.gib = 64;
    disk.ssd = true;
    disk.discard = true;
    spec.disks.add (disk);
    var data = new DiskSpec ();
    data.bus = "virtio";
    data.index = 1;
    data.storage = "nas";
    data.gib = 500;
    data.format = "qcow2";
    data.backup = false;
    data.ssd = true;
    spec.disks.add (data);
    spec.virtio_iso = "local:iso/virtio-win.iso";
    spec.vga = "qxl";
    spec.nic.vlan = 20;
    spec.nic.mac = "BC:24:11:00:00:01";
    spec.nic.disconnected = true;
    spec.tags = "Prod, web";
    spec.start = true;
    var form = spec.to_form ().encode ();
    assert ("vmid=123" in form);
    assert ("efidisk0=local-lvm%3A1%2Cefitype%3D4m%2Cpre-enrolled-keys%3D1" in form);
    assert ("tpmstate0=local-lvm%3A1%2Cversion%3Dv2.0" in form);
    assert ("scsi0=local-lvm%3A64%2Cdiscard%3Don%2Cssd%3D1%2Ciothread%3D1" in form);
    // ssd= means nothing on VirtIO Block and is left out.
    assert ("virtio1=nas%3A500%2Cformat%3Dqcow2%2Ciothread%3D1%2Cbackup%3D0" in form);
    // The driver CD takes the first IDE slot the installer CD (ide2) leaves.
    assert ("ide0=local%3Aiso%2Fvirtio-win.iso%2Cmedia%3Dcdrom" in form);
    assert ("vga=qxl" in form);
    assert ("ide2=local%3Aiso%2Fwin11.iso%2Cmedia%3Dcdrom" in form);
    assert ("net0=virtio%3DBC%3A24%3A11%3A00%3A00%3A01%2Cbridge%3Dvmbr0%2Cfirewall%3D1%2Clink_down%3D1%2Ctag%3D20" in form);
    assert ("boot=order%3Dscsi0%3Bide2%3Bnet0" in form);
    assert ("tags=prod%3Bweb" in form);
    assert ("start=1" in form);

    // No disk storage and no network: nothing to boot but the CD.
    var bare = new VmSpec ();
    bare.vmid = 124;
    bare.nic = null;
    bare.iso = "local:iso/x.iso";
    var bare_form = bare.to_form ().encode ();
    assert (!("scsi0" in bare_form));
    assert (!("net0" in bare_form));
    assert ("boot=order%3Dide2" in bare_form);
}

void test_ct_form () {
    var spec = new CtSpec ();
    spec.vmid = 200;
    spec.hostname = "db";
    spec.template = "local:vztmpl/debian-13.tar.zst";
    spec.storage = "local-lvm";
    spec.disk_gib = 16;
    spec.ipv4 = "10.0.0.5/24";
    spec.gateway4 = "10.0.0.1";
    spec.ipv6 = "auto";
    spec.gateway6 = "fe80::1";
    var form = spec.to_form ().encode ();
    assert ("ostemplate=local%3Avztmpl%2Fdebian-13.tar.zst" in form);
    assert ("rootfs=local-lvm%3A16" in form);
    assert ("unprivileged=1" in form);
    assert ("features=nesting%3D1" in form);
    // gw6 is meaningless with SLAAC and is left out.
    assert ("net0=name%3Deth0%2Cbridge%3Dvmbr0%2Cip%3D10.0.0.5%2F24%2Cgw%3D10.0.0.1%2Cip6%3Dauto%2Cfirewall%3D1" in form);
}

void test_validation () {
    assert (valid_cidr ("10.0.0.5/24", false));
    assert (!valid_cidr ("10.0.0.5", false));
    assert (!valid_cidr ("10.0.0.5/33", false));
    assert (valid_cidr ("2001:db8::5/64", true));
    assert (!valid_cidr ("2001:db8::5/64", false));
    assert (valid_ip ("10.0.0.1", false));
    assert (!valid_ip ("10.0.0.256", false));
    assert (normalise_tags ("Prod, web;prod") == "prod;web");
    assert (valid_tag ("web-1"));
    assert (!valid_tag ("-web"));
    assert (!valid_tag ("we b"));
    assert (backup_kind ("local:backup/vzdump-lxc-200-2026_12_08-10_00_00.tar.zst") == "lxc");
    assert (backup_kind ("pbs:backup/vm/100/2026-12-08T10:00:00Z") == "qemu");
    assert (backup_kind ("pbs:backup/ct/200/2026-12-08T10:00:00Z") == "lxc");
}

void test_storage_types () {
    assert (StorageTypes.label ("cifs") == "SMB/CIFS");
    assert (StorageTypes.label ("mystery") == "mystery");
    assert ("backup" in StorageTypes.content_for ("nfs"));
    assert (StorageTypes.content_for ("pbs").length == 1);
    assert (!("iso" in StorageTypes.content_for ("zfspool")));
    assert ("rootdir" in StorageTypes.content_for ("lvmthin"));
    // Only the fields set are written, in Proxmox's order.
    assert (StorageTypes.prune_value ({ 3, 0, 7, 4, 0, 0 }) == "keep-last=3,keep-daily=7,keep-weekly=4");
    assert (StorageTypes.prune_value ({ 0, 0, 0, 0, 0, 0 }) == "");
    assert (StorageTypes.prune_value ({}) == "");
}

void test_option_edits () {
    // Showing the default is not asking for it to be deleted.
    Options.Edit[] untouched = {
        new Options.Edit ("memory", null, "512", "512"),
        new Options.Edit ("tty", null, null, null),
        new Options.Edit ("features", "nesting", null, null),
    };
    assert (Options.merged (untouched, "memory", "512") == "512");
    assert (Options.merged (untouched, "memory", null) == null);
    assert (Options.merged (untouched, "tty", "2") == "2");
    assert (Options.merged (untouched, "features", "nesting=0, keyctl=1") == "nesting=0, keyctl=1");

    Options.Edit[] edited = {
        new Options.Edit ("memory", null, "1024", "512"),
        new Options.Edit ("cores", null, "2", null),
        new Options.Edit ("features", "nesting", "1", null),
        new Options.Edit ("features", "fuse", null, "1"),
        new Options.Edit ("startup", "order", "3", null),
        new Options.Edit ("cpu", "cputype", "host", "max"),
    };
    assert (Options.merged (edited, "memory", "1024") == "512");
    assert (Options.merged (edited, "cores", "2") == null);
    assert (Options.merged (edited, "features", "nesting=1,keyctl=1") == "keyctl=1,fuse=1");
    assert (Options.merged (edited, "startup", "order=3") == null);
    assert (Options.merged (edited, "cpu", "host,flags=+aes") == "max,flags=+aes");
}

int main (string[] args) {
    Test.init (ref args);
    Test.add_func ("/guests/sizes", test_sizes_read_and_write_as_proxmox_does);
    Test.add_func ("/guests/volumes", test_volumes_split_into_storage_and_name);
    Test.add_func ("/guests/drives", test_drives_are_found_classified_and_ordered);
    Test.add_func ("/guests/container-drives", test_container_drives);
    Test.add_func ("/guests/boot-order", test_boot_order_round_trips);
    Test.add_func ("/guests/vm-form", test_vm_form_matches_what_the_web_ui_sends);
    Test.add_func ("/guests/ct-form", test_ct_form);
    Test.add_func ("/guests/validation", test_validation);
    Test.add_func ("/guests/storage-types", test_storage_types);
    Test.add_func ("/guests/option-edits", test_option_edits);
    return Test.run ();
}
