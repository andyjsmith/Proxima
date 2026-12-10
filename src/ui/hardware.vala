/* A guest's hardware beyond processors, memory, display and network (which
 * the Settings dialog edits): disks and CD drives, mount points, USB and PCI
 * passthrough, serial ports, EFI and TPM state, the Cloud-Init drive, boot
 * order. Every change is applied at once, as in the web UI, because most of
 * them -- resizing, moving a disk -- are tasks on the server rather than
 * values to save. */

namespace Proxima {

public class HardwareDialog : Gtk.Dialog {
    private Busy busy;
    private MainWindow main;
    private ProxmoxApi api;
    private Guest guest;
    private JsonValue config = JsonValue.new_object ();
    private Gtk.ListStore store;   // key, device label, description, kind (int, -1 for non-drive)
    private Gtk.TreeView view;
    private Gtk.Label status;
    private Gtk.Button edit_button;
    private Gtk.Button resize_button;
    private Gtk.Button move_button;
    private Gtk.Button detach_button;
    private Gtk.Button remove_button;
    private string kind;

    public HardwareDialog (MainWindow main, ProxmoxApi api, Guest guest) {
        Object (title: "Hardware - %s".printf (guest.label), transient_for: main, modal: true, use_header_bar: 0);
        this.main = main;
        this.api = api;
        this.guest = guest;
        this.kind = guest.kind;
        set_default_size (760, 460);
        add_button ("Close", Gtk.ResponseType.CLOSE);

        store = new Gtk.ListStore (4, typeof (string), typeof (string), typeof (string), typeof (int));
        view = new Gtk.TreeView.with_model (store);
        var device = new Gtk.TreeViewColumn.with_attributes ("Device", new Gtk.CellRendererText (), "text", 1);
        device.min_width = 170;
        view.append_column (device);
        var renderer = new Gtk.CellRendererText ();
        renderer.ellipsize = Pango.EllipsizeMode.END;
        var detail = new Gtk.TreeViewColumn.with_attributes ("Configuration", renderer, "text", 2);
        detail.expand = true;
        view.append_column (detail);
        view.tooltip_column = 2;
        view.get_selection ().changed.connect (sync_buttons);
        view.row_activated.connect (() => {
            if (edit_button.sensitive) {
                edit_selected ();
            }
        });

        var add = new Gtk.MenuButton ();
        add.label = "Add";
        add.popup = add_menu ();
        edit_button = new Gtk.Button.with_label ("Edit...");
        edit_button.clicked.connect (edit_selected);
        resize_button = new Gtk.Button.with_label ("Resize...");
        resize_button.clicked.connect (resize_selected);
        move_button = new Gtk.Button.with_label ("Move Storage...");
        move_button.clicked.connect (move_selected);
        detach_button = new Gtk.Button.with_label ("Detach");
        detach_button.tooltip_text = "Unplug the disk. It stays on the storage as an unused disk.";
        detach_button.clicked.connect (detach_selected);
        remove_button = new Gtk.Button.with_label ("Remove");
        remove_button.get_style_context ().add_class ("destructive-action");
        remove_button.clicked.connect (remove_selected);
        var actions = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6);
        foreach (var button in new Gtk.Widget[] { add, edit_button, resize_button, move_button }) {
            actions.pack_start (button, false, false, 0);
        }
        actions.pack_end (remove_button, false, false, 0);
        actions.pack_end (detach_button, false, false, 0);

        var extras = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6);
        if (!guest.is_container) {
            var boot = new Gtk.Button.with_label ("Boot Order...");
            boot.clicked.connect (edit_boot_order);
            extras.pack_start (boot, false, false, 0);
            var cloud = new Gtk.Button.with_label ("Cloud-Init...");
            cloud.tooltip_text = "User, password, SSH keys and network for a cloud image's first boot";
            cloud.clicked.connect (edit_cloudinit);
            extras.pack_start (cloud, false, false, 0);
        }
        var refresh = new Gtk.Button.from_icon_name ("view-refresh-symbolic", Gtk.IconSize.BUTTON);
        refresh.clicked.connect (() => reload ());
        extras.pack_end (refresh, false, false, 0);

        status = new Gtk.Label (null);
        status.xalign = 0;
        status.wrap = true;
        var scroll = new Gtk.ScrolledWindow (null, null);
        scroll.shadow_type = Gtk.ShadowType.IN;
        scroll.add (view);
        var box = get_content_area ();
        box.spacing = 6;
        box.border_width = 8;
        busy = new Busy (scroll);
        box.pack_start (busy, true, true, 0);
        box.pack_start (actions, false, false, 0);
        box.pack_start (extras, false, false, 0);
        box.pack_start (status, false, false, 0);
        Theme.decorate (this);
        show_all ();
        sync_buttons ();
        reload ();
    }

    private Gtk.Menu add_menu () {
        var menu = new Gtk.Menu ();
        string[] items;
        if (guest.is_container) {
            items = { "Mount point" };
        } else {
            items = { "Hard disk", "CD/DVD drive", "USB device", "PCI device", "Serial port", "EFI disk",
                      "TPM state", "Cloud-Init drive" };
        }
        foreach (var label in items) {
            var item = new Gtk.MenuItem.with_label (label);
            item.activate.connect (() => add_device (label));
            menu.append (item);
        }
        menu.show_all ();
        return menu;
    }

    private void say (string text, bool problem = false) {
        Forms.say (status, text, problem);
    }

    // -- the list ------------------------------------------------------------

    private void reload (owned Background.Done? then = null) {
        JsonValue? fresh = null;
        busy.fetch ("hardware", () => { fresh = api.guest_config (guest.node, guest.vmid, kind); }, (problem) => {
            if (problem != null) {
                say (problem, true);
                return;
            }
            config = fresh;
            fill ();
            if (then != null) {
                then (null);
            }
        });
    }

    private void fill () {
        var keep = selected_key ();
        store.clear ();
        foreach (var drive in GuestConfig.drives (config, guest.is_container)) {
            var label = "%s (%s)".printf (drive.kind.label (), drive.key);
            add_row (drive.key, label, drive.raw, (int) drive.kind);
        }
        if (!guest.is_container) {
            string[,] extras = { { "usb", "USB device" }, { "hostpci", "PCI device" }, { "serial", "Serial port" },
                                 { "parallel", "Parallel port" } };
            for (int e = 0; e < extras.length[0]; e++) {
                for (int i = 0; i < 32; i++) {
                    var key = "%s%d".printf (extras[e, 0], i);
                    if (config.has (key)) {
                        add_row (key, "%s (%s)".printf (extras[e, 1], key), config.get_str (key), -1);
                    }
                }
            }
            foreach (var key in new string[] { "audio0", "rng0", "watchdog" }) {
                if (config.has (key)) {
                    add_row (key, key, config.get_str (key), -1);
                }
            }
            add_row ("boot", "Boot order", config.get_str ("boot", "(default)"), -2);
        }
        if (keep != null) {
            store.foreach ((model, path, iter) => {
                string key;
                model.get (iter, 0, out key);
                if (key == keep) {
                    view.get_selection ().select_iter (iter);
                    return true;
                }
                return false;
            });
        }
        sync_buttons ();
    }

    private void add_row (string key, string label, string detail, int drive_kind) {
        Gtk.TreeIter iter;
        store.append (out iter);
        store.set (iter, 0, key, 1, label, 2, detail, 3, drive_kind);
    }

    private string? selected_key () {
        Gtk.TreeModel model;
        Gtk.TreeIter iter;
        if (!view.get_selection ().get_selected (out model, out iter)) {
            return null;
        }
        string key;
        model.get (iter, 0, out key);
        return key;
    }

    private GuestConfig.Drive? selected_drive () {
        var key = selected_key ();
        if (key == null) {
            return null;
        }
        foreach (var drive in GuestConfig.drives (config, guest.is_container)) {
            if (drive.key == key) {
                return drive;
            }
        }
        return null;
    }

    private void sync_buttons () {
        var key = selected_key ();
        var drive = selected_drive ();
        var running = guest.running;
        edit_button.sensitive = key != null && key != "boot" && (drive == null || drive.kind != GuestConfig.DriveKind.UNUSED);
        resize_button.sensitive = drive != null && drive.resizable;
        move_button.sensitive = drive != null && drive.on_storage && drive.kind != GuestConfig.DriveKind.UNUSED
                                && !(guest.is_container && running);
        detach_button.sensitive = drive != null && drive.on_storage
                                  && (drive.kind == GuestConfig.DriveKind.DISK
                                      || drive.kind == GuestConfig.DriveKind.MOUNTPOINT);
        remove_button.sensitive = key != null && key != "boot" && key != "rootfs";
    }

    // -- applying ------------------------------------------------------------

    /* Write config keys and reload. Errors are shown, not thrown. */
    private void apply (FormData? changes, string[]? delete_keys, string what) {
        JsonValue? reply = null;
        say ("%s...".printf (what));
        Background.run ("hardware-set", () => {
            reply = api.set_guest_config (guest.node, guest.vmid, changes, delete_keys, kind);
        }, (problem) => {
            if (problem != null) {
                say ("%s failed: %s".printf (what, problem), true);
                return;
            }
            // A disk being allocated comes back as a task.
            if (task_upid (reply) != null) {
                main.watch_node_task (api, guest.node, what, reply, (failure) => {
                    reload ();
                    say (failure == null ? "%s: done".printf (what) : "%s failed".printf (what), failure != null);
                });
            } else {
                say ("%s: done%s".printf (what, guest.running ? " (some changes wait for the next reboot)" : ""));
                reload ();
            }
        });
    }

    private void run_task (string what, owned Background.Job job_with_reply, owned Background.Done? then = null) {
        say ("%s...".printf (what));
        Background.run ("hardware-task", (owned) job_with_reply, (problem) => {
            if (problem != null) {
                say ("%s failed: %s".printf (what, problem), true);
                return;
            }
            if (then != null) {
                then (null);
            }
        });
    }

    // -- adding --------------------------------------------------------------

    private void add_device (string what) {
        switch (what) {
        case "Hard disk":
        case "Mount point":
            add_disk ();
            break;
        case "CD/DVD drive":
            var dialog = new CdDialog (this, api, guest.node, null, config);
            if (dialog.run () == Gtk.ResponseType.OK) {
                apply (new FormData ().add (dialog.slot, dialog.value), null, "Add CD/DVD drive");
            }
            dialog.destroy ();
            break;
        case "USB device":
            var dialog = new UsbPassthroughDialog (this, api, guest.node, null);
            if (dialog.run () == Gtk.ResponseType.OK) {
                var slot = first_free ("usb", 14);
                if (slot != null) {
                    apply (new FormData ().add (slot, dialog.value), null, "Add USB device");
                }
            }
            dialog.destroy ();
            break;
        case "PCI device":
            var dialog = new PciPassthroughDialog (this, api, guest.node, null, config.get_str ("machine"));
            if (dialog.run () == Gtk.ResponseType.OK) {
                var slot = first_free ("hostpci", 16);
                if (slot != null) {
                    apply (new FormData ().add (slot, dialog.value), null, "Add PCI device");
                }
            }
            dialog.destroy ();
            break;
        case "Serial port":
            var slot = first_free ("serial", 4);
            if (slot != null) {
                apply (new FormData ().add (slot, "socket"), null, "Add serial port");
            }
            break;
        case "EFI disk":
            add_state_disk ("efidisk0", "EFI disk", "%s:1,efitype=4m,pre-enrolled-keys=1");
            break;
        case "TPM state":
            add_state_disk ("tpmstate0", "TPM state", "%s:1,version=v2.0");
            break;
        case "Cloud-Init drive":
            var slot = first_free ("ide", 4) ?? first_free ("sata", 6);
            if (slot != null) {
                add_state_disk (slot, "Cloud-Init drive", "%s:cloudinit");
            }
            break;
        }
    }

    private string? first_free (string prefix, int count) {
        for (int i = 0; i < count; i++) {
            var key = "%s%d".printf (prefix, i);
            if (!config.has (key)) {
                return key;
            }
        }
        say ("Every %s slot is taken.".printf (prefix), true);
        return null;
    }

    private void add_state_disk (string key, string label, string format) {
        if (config.has (key)) {
            say ("This VM already has one.", true);
            return;
        }
        var dialog = new Gtk.Dialog.with_buttons ("Add %s".printf (label), this, Gtk.DialogFlags.MODAL,
                                                  "Cancel", Gtk.ResponseType.CANCEL, "Add", Gtk.ResponseType.OK);
        var grid = new FormGrid ();
        var picker = new StoragePicker (api, "images");
        picker.load (guest.node);
        grid.add_row ("Storage", picker);
        dialog.get_content_area ().pack_start (grid, true, true, 0);
        Theme.decorate (dialog);
        dialog.show_all ();
        if (dialog.run () == Gtk.ResponseType.OK && picker.storage != "") {
            apply (new FormData ().add (key, format.printf (picker.storage)), null, "Add %s".printf (label));
        }
        dialog.destroy ();
    }

    private void add_disk () {
        var dialog = new DiskDialog (this, api, guest, config, null);
        if (dialog.run () == Gtk.ResponseType.OK) {
            apply (new FormData ().add (dialog.slot, dialog.value), null,
                   "Add %s".printf (guest.is_container ? "mount point" : "disk"));
        }
        dialog.destroy ();
    }

    // -- editing -------------------------------------------------------------

    private void edit_selected () {
        var key = selected_key ();
        if (key == null) {
            return;
        }
        var drive = selected_drive ();
        if (drive != null && drive.kind == GuestConfig.DriveKind.CDROM) {
            var dialog = new CdDialog (this, api, guest.node, drive, config);
            if (dialog.run () == Gtk.ResponseType.OK) {
                apply (new FormData ().add (key, dialog.value), null, "Change %s".printf (key));
            }
            dialog.destroy ();
        } else if (drive != null && (drive.kind == GuestConfig.DriveKind.DISK
                                     || drive.kind == GuestConfig.DriveKind.MOUNTPOINT
                                     || drive.kind == GuestConfig.DriveKind.ROOTFS)) {
            var dialog = new DiskDialog (this, api, guest, config, drive);
            if (dialog.run () == Gtk.ResponseType.OK) {
                apply (new FormData ().add (key, dialog.value), null, "Change %s".printf (key));
            }
            dialog.destroy ();
        } else if (key.has_prefix ("usb")) {
            var dialog = new UsbPassthroughDialog (this, api, guest.node, config.get_str (key));
            if (dialog.run () == Gtk.ResponseType.OK) {
                apply (new FormData ().add (key, dialog.value), null, "Change %s".printf (key));
            }
            dialog.destroy ();
        } else if (key.has_prefix ("hostpci")) {
            var dialog = new PciPassthroughDialog (this, api, guest.node, config.get_str (key),
                                                   config.get_str ("machine"));
            if (dialog.run () == Gtk.ResponseType.OK) {
                apply (new FormData ().add (key, dialog.value), null, "Change %s".printf (key));
            }
            dialog.destroy ();
        } else {
            // Anything else as its raw property string.
            var dialog = new Gtk.Dialog.with_buttons ("Edit %s".printf (key), this, Gtk.DialogFlags.MODAL,
                                                      "Cancel", Gtk.ResponseType.CANCEL, "Save", Gtk.ResponseType.OK);
            var grid = new FormGrid ();
            var entry = new Gtk.Entry ();
            entry.text = config.get_str (key);
            entry.width_chars = 50;
            grid.add_row (key, entry);
            grid.add_note ("As Proxmox writes it in the guest's configuration file.");
            dialog.get_content_area ().pack_start (grid, true, true, 0);
            Theme.decorate (dialog);
            dialog.show_all ();
            if (dialog.run () == Gtk.ResponseType.OK && entry.text.strip () != "") {
                apply (new FormData ().add (key, entry.text.strip ()), null, "Change %s".printf (key));
            }
            dialog.destroy ();
        }
    }

    private void resize_selected () {
        var drive = selected_drive ();
        if (drive == null || !drive.resizable) {
            return;
        }
        var current = drive.size_bytes;
        var dialog = new Gtk.Dialog.with_buttons ("Resize %s".printf (drive.key), this, Gtk.DialogFlags.MODAL,
                                                  "Cancel", Gtk.ResponseType.CANCEL, "Resize", Gtk.ResponseType.OK);
        var grid = new FormGrid ();
        grid.add_row ("Current size", new Gtk.Label (current > 0 ? GuestConfig.human_size (current) : "unknown") { xalign = 0 });
        var spin = Forms.spin (1, 65536, 1, 8);
        grid.add_row ("Grow by (GiB)", spin);
        grid.add_note ("Disks can only grow. The guest's partition and filesystem still have to be extended "
                       + "inside it afterwards.");
        dialog.get_content_area ().pack_start (grid, true, true, 0);
        Theme.decorate (dialog);
        dialog.show_all ();
        if (dialog.run () == Gtk.ResponseType.OK) {
            var size = "+%dG".printf ((int) spin.value);
            var key = drive.key;
            JsonValue? reply = null;
            run_task ("Resize %s".printf (key), () => {
                reply = api.resize_disk (guest.node, guest.vmid, key, size, kind);
            }, (problem) => {
                main.watch_node_task (api, guest.node, "Resize %s".printf (key), reply, (failure) => reload ());
            });
        }
        dialog.destroy ();
    }

    private void move_selected () {
        var drive = selected_drive ();
        if (drive == null) {
            return;
        }
        var dialog = new Gtk.Dialog.with_buttons ("Move %s".printf (drive.key), this, Gtk.DialogFlags.MODAL,
                                                  "Cancel", Gtk.ResponseType.CANCEL, "Move", Gtk.ResponseType.OK);
        var grid = new FormGrid ();
        grid.add_row ("Now on", new Gtk.Label (drive.storage) { xalign = 0 });
        var picker = new StoragePicker (api, guest.is_container ? "rootdir" : "images");
        picker.load (guest.node);
        grid.add_row ("Move to", picker);
        Gtk.ComboBoxText? format = null;
        if (!guest.is_container) {
            format = Forms.choices ({ { "", "Keep" }, { "raw", "Raw" }, { "qcow2", "QEMU image (qcow2)" },
                                      { "vmdk", "VMware image (vmdk)" } }, "");
            grid.add_row ("Format", format, "Only file-based storage offers a choice");
        }
        var delete_check = new Gtk.CheckButton.with_label ("Delete the source afterwards");
        delete_check.active = true;
        grid.add_wide (delete_check, "Otherwise it is kept as an unused disk");
        if (guest.running && !guest.is_container) {
            grid.add_note ("The VM keeps running while the disk is copied.");
        }
        dialog.get_content_area ().pack_start (grid, true, true, 0);
        Theme.decorate (dialog);
        dialog.show_all ();
        if (dialog.run () == Gtk.ResponseType.OK && picker.storage != "" && picker.storage != drive.storage) {
            var key = drive.key;
            var target = picker.storage;
            var remove = delete_check.active;
            var fmt = format != null ? format.active_id : null;
            JsonValue? reply = null;
            run_task ("Move %s".printf (key), () => {
                reply = api.move_disk (guest.node, guest.vmid, key, target, remove, fmt, kind);
            }, (problem) => {
                main.watch_node_task (api, guest.node, "Move %s to %s".printf (key, target), reply,
                                      (failure) => reload ());
            });
        }
        dialog.destroy ();
    }

    private void detach_selected () {
        var drive = selected_drive ();
        if (drive == null) {
            return;
        }
        if (!Dialogs.confirm (this, "Detach", "Detach %s?\n\nIt stays on %s as an unused disk and can be attached "
                              .printf (drive.key, drive.storage) + "again.")) {
            return;
        }
        apply (null, { drive.key }, "Detach %s".printf (drive.key));
    }

    private void remove_selected () {
        var key = selected_key ();
        if (key == null) {
            return;
        }
        var drive = selected_drive ();
        if (drive != null && drive.on_storage && drive.kind != GuestConfig.DriveKind.CDROM) {
            if (!Dialogs.confirm (this, "Remove", "Permanently delete %s and its data on %s?\n\nThis cannot be undone."
                                  .printf (key, drive.storage))) {
                return;
            }
            if (guest.is_container || drive.kind == GuestConfig.DriveKind.UNUSED) {
                // Deleting an unused disk's key destroys the volume.
                if (drive.kind == GuestConfig.DriveKind.MOUNTPOINT) {
                    // A mount point detaches to unused first; then that goes.
                    apply (null, { key }, "Detach %s".printf (key));
                    say ("Detached. Remove the unused disk it left to delete the data.");
                    return;
                }
                apply (null, { key }, "Remove %s".printf (key));
            } else {
                run_task ("Remove %s".printf (key), () => {
                    api.unlink_disks (guest.node, guest.vmid, { key }, true);
                }, (problem) => reload ());
            }
            return;
        }
        if (!Dialogs.confirm (this, "Remove", "Remove %s from %s?".printf (key, guest.label))) {
            return;
        }
        apply (null, { key }, "Remove %s".printf (key));
    }

    // -- boot order and cloud-init ---------------------------------------------

    private void edit_boot_order () {
        var dialog = new BootOrderDialog (this, config);
        if (dialog.run () == Gtk.ResponseType.OK) {
            var order = dialog.order ();
            apply (new FormData ().add ("boot", GuestConfig.render_boot_order (order)), null, "Boot order");
        }
        dialog.destroy ();
    }

    private void edit_cloudinit () {
        var has_drive = false;
        foreach (var drive in GuestConfig.drives (config, false)) {
            if (drive.kind == GuestConfig.DriveKind.CLOUDINIT) {
                has_drive = true;
            }
        }
        var dialog = new CloudInitDialog (this, config, has_drive);
        if (dialog.run () == Gtk.ResponseType.OK) {
            string[] cleared;
            var form = dialog.form (out cleared);
            var regenerate = has_drive;
            JsonValue? reply = null;
            run_task ("Cloud-Init", () => {
                reply = api.set_guest_config (guest.node, guest.vmid, form, cleared, "qemu");
                if (regenerate) {
                    api.regenerate_cloudinit (guest.node, guest.vmid);
                }
            }, (problem) => {
                say ("Cloud-Init settings saved%s.".printf (regenerate ? " and the drive regenerated" : ""));
                reload ();
            });
        }
        dialog.destroy ();
    }
}

/* Add a disk (or a container mount point), or edit one's options. */
public class DiskDialog : Gtk.Dialog {
    private Guest guest;
    private JsonValue config;
    private GuestConfig.Drive? drive;
    private Gtk.ComboBoxText? bus_combo;
    private StoragePicker? storage;
    private Gtk.SpinButton? size_spin;
    private Gtk.Entry? path_entry;
    private Gtk.ComboBoxText? cache_combo;
    private Gtk.CheckButton? discard_check;
    private Gtk.CheckButton? ssd_check;
    private Gtk.CheckButton? iothread_check;
    private Gtk.CheckButton backup_check;
    private Gtk.CheckButton replicate_check;
    private Gtk.CheckButton? readonly_check;
    private Gtk.Label message;
    private Gtk.Widget ok;

    public DiskDialog (Gtk.Window parent, ProxmoxApi api, Guest guest, JsonValue config, GuestConfig.Drive? drive) {
        var noun = guest.is_container ? (drive != null && drive.key == "rootfs" ? "Root Disk" : "Mount Point") : "Disk";
        Object (title: (drive == null ? "Add %s" : "Edit %s").printf (noun), transient_for: parent, modal: true,
                use_header_bar: 0);
        this.guest = guest;
        this.config = config;
        this.drive = drive;
        set_default_size (460, -1);
        add_button ("Cancel", Gtk.ResponseType.CANCEL);
        ok = add_button (drive == null ? "Add" : "Save", Gtk.ResponseType.OK);
        ok.get_style_context ().add_class ("suggested-action");
        var grid = new FormGrid ();
        Devices.Pair[] pairs = drive != null ? drive.pairs : new Devices.Pair[0];

        if (drive == null) {
            if (!guest.is_container) {
                bus_combo = Forms.choices ({
                    { "scsi", "SCSI" }, { "virtio", "VirtIO Block" }, { "sata", "SATA" }, { "ide", "IDE" },
                }, "scsi");
                bus_combo.changed.connect (validate);
                grid.add_row ("Bus", bus_combo);
            }
            storage = new StoragePicker (api, guest.is_container ? "rootdir" : "images");
            storage.load (guest.node);
            grid.add_row ("Storage", storage);
            size_spin = Forms.spin (1, 65536, 1, guest.is_container ? 8 : 32);
            grid.add_row ("Size (GiB)", size_spin);
        } else {
            grid.add_row ("Volume", new Gtk.Label (drive.volume) { xalign = 0, selectable = true });
        }
        if (guest.is_container) {
            if (drive == null || drive.key != "rootfs") {
                path_entry = new Gtk.Entry ();
                path_entry.text = Devices.get_pair (pairs, "mp") ?? "";
                path_entry.placeholder_text = "/srv/data";
                path_entry.changed.connect (validate);
                grid.add_row ("Path", path_entry, "Where it appears inside the container");
            }
            readonly_check = new Gtk.CheckButton.with_label ("Read-only");
            readonly_check.active = Devices.get_pair (pairs, "ro") == "1";
            grid.add_wide (readonly_check);
        } else {
            cache_combo = Forms.choices ({
                { "", "Default (no cache)" }, { "directsync", "Direct sync" }, { "writethrough", "Write through" },
                { "writeback", "Write back" }, { "unsafe", "Write back (unsafe)" }, { "none", "No cache" },
            }, Devices.get_pair (pairs, "cache") ?? "");
            grid.add_row ("Cache", cache_combo);
            discard_check = new Gtk.CheckButton.with_label ("Discard");
            discard_check.active = drive == null || Devices.get_pair (pairs, "discard") == "on";
            grid.add_wide (discard_check);
            ssd_check = new Gtk.CheckButton.with_label ("SSD emulation");
            ssd_check.active = Devices.get_pair (pairs, "ssd") == "1";
            grid.add_wide (ssd_check);
            iothread_check = new Gtk.CheckButton.with_label ("IO thread");
            iothread_check.active = drive == null || Devices.get_pair (pairs, "iothread") == "1";
            grid.add_wide (iothread_check);
        }
        backup_check = new Gtk.CheckButton.with_label ("Include in backups");
        var backup_value = Devices.get_pair (pairs, "backup");
        backup_check.active = guest.is_container && (drive == null || drive.key != "rootfs")
                              ? backup_value == "1" : backup_value != "0";
        grid.add_wide (backup_check);
        replicate_check = new Gtk.CheckButton.with_label ("Replicate");
        replicate_check.active = Devices.get_pair (pairs, "replicate") != "0";
        grid.add_wide (replicate_check, "Include in storage replication jobs");
        if (drive != null && guest.running) {
            grid.add_note ("Some of these only take effect once the guest is restarted.");
        }
        message = grid.add_note ("");
        get_content_area ().pack_start (grid, true, true, 0);
        Theme.decorate (this);
        show_all ();
        validate ();
    }

    private void validate () {
        var problem = "";
        if (path_entry != null) {
            var path = path_entry.text.strip ();
            if (path == "" || !path.has_prefix ("/") || path == "/") {
                problem = "The path must be absolute, such as /srv/data.";
            }
        }
        if (drive == null && slot == "") {
            problem = "Every slot on this bus is taken.";
        }
        Forms.say (message, problem);
        ok.sensitive = problem == "";
    }

    public string slot {
        owned get {
            if (drive != null) {
                return drive.key;
            }
            if (guest.is_container) {
                return GuestConfig.free_slot (config, "mp") ?? "";
            }
            return GuestConfig.free_slot (config, bus_combo.active_id ?? "scsi") ?? "";
        }
    }

    public string value {
        owned get {
            Devices.Pair[] pairs;
            if (drive != null) {
                pairs = drive.pairs;
            } else {
                pairs = { new Devices.Pair (null, "%s:%d".printf (storage.storage, (int) size_spin.value)) };
            }
            if (path_entry != null) {
                pairs = Devices.set_pair (pairs, "mp", path_entry.text.strip ());
            }
            if (readonly_check != null) {
                pairs = Devices.set_pair (pairs, "ro", readonly_check.active ? "1" : null);
            }
            if (cache_combo != null) {
                var cache = cache_combo.active_id ?? "";
                pairs = Devices.set_pair (pairs, "cache", cache != "" ? cache : null);
                pairs = Devices.set_pair (pairs, "discard", discard_check.active ? "on" : null);
                var bus = drive != null ? drive.bus : (bus_combo.active_id ?? "scsi");
                pairs = Devices.set_pair (pairs, "ssd", ssd_check.active && bus != "virtio" ? "1" : null);
                var scsihw = config.get_str ("scsihw");
                var iothread_ok = bus == "virtio" || (bus == "scsi" && scsihw == "virtio-scsi-single");
                pairs = Devices.set_pair (pairs, "iothread", iothread_check.active && iothread_ok ? "1" : null);
            }
            var mountpoint = guest.is_container && (drive == null || drive.key != "rootfs");
            if (mountpoint) {
                pairs = Devices.set_pair (pairs, "backup", backup_check.active ? "1" : null);
            } else {
                pairs = Devices.set_pair (pairs, "backup", backup_check.active ? null : "0");
            }
            pairs = Devices.set_pair (pairs, "replicate", replicate_check.active ? null : "0");
            return Devices.render_pairs (pairs);
        }
    }
}

/* Put an ISO in a CD drive, take it out, or add a new drive. */
public class CdDialog : Gtk.Dialog {
    private JsonValue config;
    private GuestConfig.Drive? drive;
    private Gtk.ComboBoxText bus_combo;
    private Gtk.ComboBoxText media_combo;
    private StoragePicker storage;
    private VolumePicker iso;
    private string node;

    public CdDialog (Gtk.Window parent, ProxmoxApi api, string node, GuestConfig.Drive? drive, JsonValue config) {
        Object (title: drive == null ? "Add CD/DVD Drive" : "CD/DVD Drive %s".printf (drive.key),
                transient_for: parent, modal: true, use_header_bar: 0);
        this.drive = drive;
        this.config = config;
        this.node = node;
        set_default_size (460, -1);
        add_button ("Cancel", Gtk.ResponseType.CANCEL);
        var ok = add_button (drive == null ? "Add" : "Apply", Gtk.ResponseType.OK);
        ok.get_style_context ().add_class ("suggested-action");
        var grid = new FormGrid ();
        bus_combo = Forms.choices ({ { "ide", "IDE" }, { "sata", "SATA" }, { "scsi", "SCSI" } }, "ide");
        if (drive == null) {
            grid.add_row ("Bus", bus_combo);
        }
        var current = drive != null ? drive.volume : "none";
        media_combo = Forms.choices ({
            { "iso", "ISO image" }, { "cdrom", "Host's CD/DVD drive" }, { "none", "Empty" },
        }, current == "none" ? "none" : (current == "cdrom" ? "cdrom" : "iso"));
        media_combo.changed.connect (sync);
        grid.add_row ("Media", media_combo);
        storage = new StoragePicker (api, "iso");
        iso = new VolumePicker (api, "iso");
        var current_storage = GuestConfig.storage_of (current);
        storage.changed.connect (() => iso.load (node, storage.storage, current));
        storage.load (node, current_storage != "" ? current_storage : "local");
        grid.add_row ("Storage", storage);
        grid.add_row ("ISO image", iso);
        get_content_area ().pack_start (grid, true, true, 0);
        Theme.decorate (this);
        show_all ();
        sync ();
    }

    private void sync () {
        var on = media_combo.active_id == "iso";
        storage.sensitive = on;
        iso.sensitive = on;
    }

    public string slot {
        owned get {
            return drive != null ? drive.key : (GuestConfig.free_slot (config, bus_combo.active_id ?? "ide") ?? "ide3");
        }
    }

    public string value {
        owned get {
            string media;
            switch (media_combo.active_id) {
            case "iso": media = iso.volume != "" ? iso.volume : "none"; break;
            case "cdrom": media = "cdrom"; break;
            default: media = "none"; break;
            }
            return "%s,media=cdrom".printf (media);
        }
    }
}

/* Hand a USB device on the host to the VM. */
public class UsbPassthroughDialog : Gtk.Dialog {
    private Gtk.ComboBoxText mode;
    private Gtk.ComboBoxText device;
    private Gtk.CheckButton usb3;

    public UsbPassthroughDialog (Gtk.Window parent, ProxmoxApi api, string node, string? current) {
        Object (title: "USB Device", transient_for: parent, modal: true, use_header_bar: 0);
        set_default_size (520, -1);
        add_button ("Cancel", Gtk.ResponseType.CANCEL);
        var ok = add_button ("Apply", Gtk.ResponseType.OK);
        ok.get_style_context ().add_class ("suggested-action");
        var pairs = Devices.parse_pairs (current);
        var grid = new FormGrid ();
        mode = Forms.choices ({
            { "device", "A device on the host (by vendor and product)" },
            { "port", "Whatever is plugged into a host port" },
            { "mapping", "A cluster resource mapping" },
            { "spice", "A SPICE USB redirection port" },
        }, Devices.get_pair (pairs, "mapping") != null ? "mapping"
           : (Devices.get_pair (pairs, "host") == "spice" ? "spice" : "device"));
        mode.changed.connect (() => fill (api, node, Devices.get_pair (pairs, "host")));
        grid.add_row ("Pass through", mode);
        device = new Gtk.ComboBoxText.with_entry ();
        grid.add_row ("Device", device);
        usb3 = new Gtk.CheckButton.with_label ("USB 3");
        usb3.active = Devices.get_pair (pairs, "usb3") == "1";
        grid.add_wide (usb3);
        grid.add_note ("The VM sees the device as if it were plugged into it, and the host loses it while the "
                       + "VM runs. For a one-off, the console's USB menu redirects a device from this computer "
                       + "instead.");
        get_content_area ().pack_start (grid, true, true, 0);
        Theme.decorate (this);
        show_all ();
        var existing = Devices.get_pair (pairs, "mapping") ?? Devices.get_pair (pairs, "host");
        fill (api, node, existing);
    }

    private void fill (ProxmoxApi api, string node, string? current) {
        device.remove_all ();
        var entry = (Gtk.Entry) device.get_child ();
        var which = mode.active_id;
        device.sensitive = which != "spice";
        if (which == "spice") {
            return;
        }
        entry.text = current != null && current != "spice" ? current : "";
        JsonValue[] rows = {};
        Background.run ("usb-devices", () => {
            rows = which == "mapping" ? api.hardware_mappings ("usb") : api.node_usb_devices (node);
        }, (problem) => {
            if (which != mode.active_id) {
                return;
            }
            foreach (var row in rows) {
                if (which == "mapping") {
                    var id = row.get_str ("id");
                    device.append (id, id);
                } else if (which == "device") {
                    if (row.get_str ("class") == "9") {
                        continue; // hubs
                    }
                    var id = "%s:%s".printf (row.get_str ("vendid").replace ("0x", ""),
                                             row.get_str ("prodid").replace ("0x", ""));
                    device.append (id, "%s  %s %s".printf (id, row.get_str ("manufacturer"), row.get_str ("product")));
                } else {
                    var port = row.get_str ("usbpath");
                    if (port == "") {
                        continue;
                    }
                    var id = "%lld-%s".printf (row.get_int ("busnum"), port);
                    device.append (id, "%s  (%s)".printf (id, row.get_str ("product")));
                }
            }
        });
    }

    public string value {
        owned get {
            var text = device.active_id ?? ((Gtk.Entry) device.get_child ()).text.strip ();
            // The combo's text is the label; the id is what is written.
            var chosen = device.active_id != null ? device.active_id : text.split (" ")[0];
            string base_value;
            switch (mode.active_id) {
            case "spice": base_value = "spice"; break;
            case "mapping": base_value = "mapping=%s".printf (chosen); break;
            default: base_value = "host=%s".printf (chosen); break;
            }
            return usb3.active ? base_value + ",usb3=1" : base_value;
        }
    }
}

/* Hand a PCI(e) device on the host to the VM. */
public class PciPassthroughDialog : Gtk.Dialog {
    private Gtk.ComboBoxText device;
    private Gtk.CheckButton mapping_check;
    private Gtk.CheckButton all_functions;
    private Gtk.CheckButton pcie;
    private Gtk.CheckButton primary_gpu;
    private Gtk.CheckButton rombar;

    public PciPassthroughDialog (Gtk.Window parent, ProxmoxApi api, string node, string? current, string machine) {
        Object (title: "PCI Device", transient_for: parent, modal: true, use_header_bar: 0);
        set_default_size (600, -1);
        add_button ("Cancel", Gtk.ResponseType.CANCEL);
        var ok = add_button ("Apply", Gtk.ResponseType.OK);
        ok.get_style_context ().add_class ("suggested-action");
        var pairs = Devices.parse_pairs (current);
        var grid = new FormGrid ();
        mapping_check = new Gtk.CheckButton.with_label ("Use a cluster resource mapping");
        mapping_check.active = Devices.get_pair (pairs, "mapping") != null;
        grid.add_wide (mapping_check, "A mapping follows the VM to whichever node has the device");
        device = new Gtk.ComboBoxText.with_entry ();
        grid.add_row ("Device", device);
        all_functions = new Gtk.CheckButton.with_label ("All functions");
        grid.add_wide (all_functions, "Pass every function of a multi-function card, such as a GPU and its audio");
        pcie = new Gtk.CheckButton.with_label ("PCI-Express");
        pcie.active = Devices.get_pair (pairs, "pcie") == "1" || (current == null && machine.contains ("q35"));
        pcie.sensitive = machine.contains ("q35");
        grid.add_wide (pcie, "Needs the q35 machine type");
        primary_gpu = new Gtk.CheckButton.with_label ("Primary GPU");
        primary_gpu.active = Devices.get_pair (pairs, "x-vga") == "1";
        grid.add_wide (primary_gpu, "The VM's display becomes this card's output; the console shows nothing");
        rombar = new Gtk.CheckButton.with_label ("ROM-Bar");
        rombar.active = Devices.get_pair (pairs, "rombar") != "0";
        grid.add_wide (rombar);
        grid.add_note ("Passthrough needs IOMMU turned on in the host's firmware and kernel. A VM with a "
                       + "passed-through device cannot be live-migrated or snapshotted with RAM.");
        get_content_area ().pack_start (grid, true, true, 0);
        Theme.decorate (this);
        show_all ();
        string? first = null;
        foreach (var pair in pairs) {
            if (pair.key == null || pair.key == "host") {
                first = pair.value;
                break;
            }
        }
        var existing = Devices.get_pair (pairs, "mapping") ?? first;
        ((Gtk.Entry) device.get_child ()).text = existing ?? "";
        all_functions.active = existing != null && !existing.contains (".");
        mapping_check.toggled.connect (() => fill (api, node));
        fill (api, node);
    }

    private void fill (ProxmoxApi api, string node) {
        device.remove_all ();
        var mapping = mapping_check.active;
        JsonValue[] rows = {};
        Background.run ("pci-devices", () => {
            rows = mapping ? api.hardware_mappings ("pci") : api.node_pci_devices (node);
        }, (problem) => {
            foreach (var row in rows) {
                if (mapping) {
                    device.append (row.get_str ("id"), row.get_str ("id"));
                } else {
                    var id = row.get_str ("id");
                    device.append (id, "%s  %s %s (IOMMU group %lld)".printf (id, row.get_str ("vendor_name"),
                                                                              row.get_str ("device_name"),
                                                                              row.get_int ("iommugroup", -1)));
                }
            }
        });
    }

    public string value {
        owned get {
            var chosen = device.active_id ?? ((Gtk.Entry) device.get_child ()).text.strip ().split (" ")[0];
            if (all_functions.active && chosen.contains (".") && !mapping_check.active) {
                chosen = chosen.substring (0, chosen.last_index_of_char ('.'));
            }
            var value = mapping_check.active ? "mapping=%s".printf (chosen) : chosen;
            if (pcie.active && pcie.sensitive) {
                value += ",pcie=1";
            }
            if (primary_gpu.active) {
                value += ",x-vga=1";
            }
            if (!rombar.active) {
                value += ",rombar=0";
            }
            return value;
        }
    }
}

/* What the VM tries to boot from, in order. */
public class BootOrderDialog : Gtk.Dialog {
    private Gtk.ListStore store;   // enabled, device, description
    private Gtk.TreeView view;

    public BootOrderDialog (Gtk.Window parent, JsonValue config) {
        Object (title: "Boot Order", transient_for: parent, modal: true, use_header_bar: 0);
        set_default_size (480, 340);
        add_button ("Cancel", Gtk.ResponseType.CANCEL);
        var ok = add_button ("Save", Gtk.ResponseType.OK);
        ok.get_style_context ().add_class ("suggested-action");
        store = new Gtk.ListStore (3, typeof (bool), typeof (string), typeof (string));
        var order = GuestConfig.boot_order (config);
        var devices = GuestConfig.bootable_devices (config);
        foreach (var dev in order) {
            if (dev in devices) {
                append (true, dev, config.get_str (dev));
            }
        }
        foreach (var dev in devices) {
            if (!(dev in order)) {
                // A config still on the old boot=cdn form has no list:
                // everything starts switched on.
                append (order.length == 0, dev, config.get_str (dev));
            }
        }
        view = new Gtk.TreeView.with_model (store);
        view.reorderable = true;
        var toggle = new Gtk.CellRendererToggle ();
        toggle.toggled.connect ((path) => {
            Gtk.TreeIter iter;
            if (store.get_iter_from_string (out iter, path)) {
                bool on;
                store.get (iter, 0, out on);
                store.set (iter, 0, !on);
            }
        });
        view.append_column (new Gtk.TreeViewColumn.with_attributes ("Boot", toggle, "active", 0));
        view.append_column (new Gtk.TreeViewColumn.with_attributes ("Device", new Gtk.CellRendererText (), "text", 1));
        var renderer = new Gtk.CellRendererText ();
        renderer.ellipsize = Pango.EllipsizeMode.END;
        var desc = new Gtk.TreeViewColumn.with_attributes ("", renderer, "text", 2);
        desc.expand = true;
        view.append_column (desc);
        var up = new Gtk.Button.from_icon_name ("go-up-symbolic", Gtk.IconSize.BUTTON);
        up.clicked.connect (() => shift (-1));
        var down = new Gtk.Button.from_icon_name ("go-down-symbolic", Gtk.IconSize.BUTTON);
        down.clicked.connect (() => shift (1));
        var buttons = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6);
        buttons.pack_start (up, false, false, 0);
        buttons.pack_start (down, false, false, 0);
        var note = new Gtk.Label ("Drag or use the arrows to reorder. The first device that boots wins.");
        note.xalign = 0;
        note.get_style_context ().add_class ("dim-label");
        buttons.pack_start (note, false, false, 6);
        var scroll = new Gtk.ScrolledWindow (null, null);
        scroll.shadow_type = Gtk.ShadowType.IN;
        scroll.add (view);
        var box = get_content_area ();
        box.spacing = 6;
        box.border_width = 8;
        box.pack_start (scroll, true, true, 0);
        box.pack_start (buttons, false, false, 0);
        Theme.decorate (this);
        show_all ();
    }

    private void append (bool on, string dev, string detail) {
        Gtk.TreeIter iter;
        store.append (out iter);
        store.set (iter, 0, on, 1, dev, 2, detail);
    }

    private void shift (int direction) {
        Gtk.TreeModel model;
        Gtk.TreeIter iter;
        if (!view.get_selection ().get_selected (out model, out iter)) {
            return;
        }
        var other = iter;
        var moved = direction < 0 ? store.iter_previous (ref other) : store.iter_next (ref other);
        if (moved) {
            store.swap (iter, other);
        }
    }

    public string[] order () {
        string[] devices = {};
        store.foreach ((model, path, iter) => {
            bool on;
            string dev;
            model.get (iter, 0, out on, 1, out dev);
            if (on) {
                devices += dev;
            }
            return false;
        });
        return devices;
    }
}

/* What a cloud image is told on first boot. */
public class CloudInitDialog : Gtk.Dialog {
    private JsonValue config;
    private Gtk.Entry user_entry;
    private Gtk.Entry password_entry;
    private Gtk.TextView keys_view;
    private Gtk.Entry domain_entry;
    private Gtk.Entry dns_entry;
    private Gtk.Entry ip_entry;
    private Gtk.CheckButton upgrade_check;
    private Gtk.ComboBoxText type_combo;

    public CloudInitDialog (Gtk.Window parent, JsonValue config, bool has_drive) {
        Object (title: "Cloud-Init", transient_for: parent, modal: true, use_header_bar: 0);
        this.config = config;
        set_default_size (560, -1);
        add_button ("Cancel", Gtk.ResponseType.CANCEL);
        var ok = add_button ("Save", Gtk.ResponseType.OK);
        ok.get_style_context ().add_class ("suggested-action");
        var grid = new FormGrid ();
        if (!has_drive) {
            grid.add_note ("This VM has no Cloud-Init drive yet: add one from Add > Cloud-Init drive, or these "
                           + "settings will not reach the guest.");
        }
        user_entry = new Gtk.Entry ();
        user_entry.text = config.get_str ("ciuser");
        user_entry.placeholder_text = "the image's default";
        grid.add_row ("User", user_entry);
        password_entry = new Gtk.Entry ();
        password_entry.visibility = false;
        password_entry.placeholder_text = config.has ("cipassword") ? "unchanged" : "none";
        grid.add_row ("Password", password_entry);
        keys_view = new Gtk.TextView ();
        keys_view.monospace = true;
        keys_view.wrap_mode = Gtk.WrapMode.CHAR;
        keys_view.buffer.text = Uri.unescape_string (config.get_str ("sshkeys")) ?? "";
        var scroll = new Gtk.ScrolledWindow (null, null);
        scroll.shadow_type = Gtk.ShadowType.IN;
        scroll.height_request = 80;
        scroll.add (keys_view);
        grid.add_row ("SSH public keys", scroll);
        ip_entry = new Gtk.Entry ();
        ip_entry.text = config.get_str ("ipconfig0");
        ip_entry.placeholder_text = "ip=dhcp   or   ip=10.0.0.5/24,gw=10.0.0.1";
        grid.add_row ("net0 addressing", ip_entry, "ip= and gw= for IPv4, ip6= and gw6= for IPv6; dhcp and auto work");
        domain_entry = new Gtk.Entry ();
        domain_entry.text = config.get_str ("searchdomain");
        domain_entry.placeholder_text = "the host's";
        grid.add_row ("DNS domain", domain_entry);
        dns_entry = new Gtk.Entry ();
        dns_entry.text = config.get_str ("nameserver");
        dns_entry.placeholder_text = "the host's";
        grid.add_row ("DNS servers", dns_entry);
        upgrade_check = new Gtk.CheckButton.with_label ("Upgrade packages on first boot");
        upgrade_check.active = config.get_str ("ciupgrade", "1") != "0";
        grid.add_wide (upgrade_check);
        type_combo = Forms.choices ({
            { "", "Default (NoCloud, or ConfigDrive for Windows)" }, { "nocloud", "NoCloud" },
            { "configdrive2", "ConfigDrive v2" }, { "opennebula", "OpenNebula" },
        }, config.get_str ("citype"));
        grid.add_row ("Format", type_combo);
        get_content_area ().pack_start (grid, true, true, 0);
        Theme.decorate (this);
        show_all ();
    }

    private GenericArray<string> gone = new GenericArray<string> ();

    private void set_or_clear (FormData form, string key, string value) {
        if (value != "") {
            form.add (key, value);
        } else if (config.has (key)) {
            gone.add (key);
        }
    }

    public FormData form (out string[] cleared) {
        var form = new FormData ();
        gone = new GenericArray<string> ();
        set_or_clear (form, "ciuser", user_entry.text.strip ());
        if (password_entry.text != "") {
            form.add ("cipassword", password_entry.text);
        }
        // Proxmox wants the keys URL-encoded inside the value as well.
        var keys = keys_view.buffer.text.strip ();
        set_or_clear (form, "sshkeys", keys != "" ? Uri.escape_string (keys + "\n", null) : "");
        set_or_clear (form, "ipconfig0", ip_entry.text.strip ());
        set_or_clear (form, "searchdomain", domain_entry.text.strip ());
        set_or_clear (form, "nameserver", dns_entry.text.strip ());
        form.add_int ("ciupgrade", upgrade_check.active ? 1 : 0);
        set_or_clear (form, "citype", type_combo.active_id ?? "");
        cleared = Forms.strings (gone);
        return form;
    }
}

}
