/* A node's storage: what each storage holds, the node's physical disks, and
 * the pools made from them.
 *
 *   Content  ISO images, container templates, backups, guest disks:
 *            upload, download from a URL, fetch Proxmox's own templates,
 *            restore and delete.
 *   Disks    the node's physical disks with SMART, GPT and wiping.
 *   Pools    ZFS pools, LVM volume groups, LVM-thin pools and directory
 *            mounts, created from unused disks.
 *
 * The datacenter-wide storage definitions (what NFS share or PBS datastore
 * a storage ID means) are in StorageConfigDialog, opened from here. */

namespace Proxima {

public class StorageWindow : Gtk.Window {
    private MainWindow main;
    private ProxmoxApi api;
    private string node;
    private Gtk.Label status;
    private Busy storage_busy;
    private Busy volume_busy;
    private Busy disk_busy;
    private Busy pool_busy;

    // -- content
    private Gtk.ListStore storages;          // id, type, usage text, fraction, content, active, tooltip
    private Gtk.TreeView storage_view;
    private Gtk.ComboBoxText content_combo;
    private Gtk.ListStore volumes;           // volid, name, size text, date text, detail, size, vmid, protected
    private Gtk.TreeView volume_view;
    private Gtk.Button upload_button;
    private Gtk.Button download_button;
    private Gtk.Button templates_button;
    private Gtk.Button restore_button;
    private Gtk.Button notes_button;
    private Gtk.Button delete_button;
    private Gtk.ProgressBar progress;
    private Cancellable? upload_cancel;
    private string[] storage_content_types = {};

    // -- disks
    private Gtk.ListStore disks;             // devpath, type, size, model, serial, used, health, wearout, gpt
    private Gtk.TreeView disk_view;

    // -- pools
    private Gtk.ComboBoxText pool_kind;
    private Gtk.ListStore pools;             // name, size, detail, raw-vg
    private Gtk.TreeView pool_view;

    private const string[,] CONTENT_TYPES = {
        { "iso", "ISO images" },
        { "vztmpl", "Container templates" },
        { "backup", "Backups" },
        { "images", "VM disks" },
        { "rootdir", "Container volumes" },
        { "import", "Import" },
        { "snippets", "Snippets" },
    };

    public StorageWindow (MainWindow main, ProxmoxApi api, string node) {
        Object (title: "Storage - %s".printf (node), transient_for: main, type: Gtk.WindowType.TOPLEVEL);
        this.main = main;
        this.api = api;
        this.node = node;
        set_default_size (980, 600);
        destroy_with_parent = true;

        var notebook = new Gtk.Notebook ();
        notebook.append_page (content_page (), new Gtk.Label ("Content"));
        notebook.append_page (disks_page (), new Gtk.Label ("Disks"));
        notebook.append_page (pools_page (), new Gtk.Label ("Pools"));

        var definitions = new Gtk.Button.with_label ("Datacenter Storage...");
        definitions.tooltip_text = "Add, edit or remove the storages the datacenter defines: NFS, SMB, PBS, "
                                   + "directories, LVM, ZFS and more";
        definitions.clicked.connect (() => {
            var dialog = new StorageConfigDialog (this, api, node);
            dialog.run ();
            dialog.destroy ();
            load_storages ();
        });
        definitions.margin = 4;
        notebook.set_action_widget (definitions, Gtk.PackType.END);
        definitions.show ();

        status = new Gtk.Label (null);
        status.xalign = 0;
        status.ellipsize = Pango.EllipsizeMode.END;
        status.margin = 6;
        var box = new Gtk.Box (Gtk.Orientation.VERTICAL, 0);
        box.pack_start (notebook, true, true, 0);
        box.pack_start (status, false, false, 0);
        add (box);

        Theme.decorate (this);
        show_all ();
        progress.hide ();
        load_storages ();
        load_disks ();
        load_pools ();
    }

    private void say (string text) {
        status.label = text;
    }

    private static Gtk.TreeViewColumn text_column (Gtk.TreeView view, string title, int column, bool expand = false) {
        var renderer = new Gtk.CellRendererText ();
        renderer.ellipsize = expand ? Pango.EllipsizeMode.END : Pango.EllipsizeMode.NONE;
        var col = new Gtk.TreeViewColumn.with_attributes (title, renderer, "text", column);
        col.resizable = true;
        col.expand = expand;
        col.sort_column_id = column;
        view.append_column (col);
        return col;
    }

    private static Gtk.ScrolledWindow scrolled (Gtk.Widget child) {
        var scroll = new Gtk.ScrolledWindow (null, null);
        scroll.shadow_type = Gtk.ShadowType.IN;
        scroll.add (child);
        return scroll;
    }

    private static Gtk.Box button_row () {
        var row = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6);
        row.margin_top = 6;
        return row;
    }

    // -- content -------------------------------------------------------------

    private Gtk.Widget content_page () {
        storages = new Gtk.ListStore (7, typeof (string), typeof (string), typeof (string), typeof (int),
                                      typeof (string), typeof (bool), typeof (string));
        storage_view = new Gtk.TreeView.with_model (storages);
        storage_view.tooltip_column = 6;
        text_column (storage_view, "Storage", 0, true);
        text_column (storage_view, "Type", 1);
        var bar = new Gtk.CellRendererProgress ();
        var usage = new Gtk.TreeViewColumn.with_attributes ("Usage", bar, "value", 3, "text", 2);
        usage.min_width = 140;
        storage_view.append_column (usage);
        storage_view.get_selection ().changed.connect (on_storage_selected);

        content_combo = new Gtk.ComboBoxText ();
        content_combo.changed.connect (() => load_volumes ());

        volumes = new Gtk.ListStore (8, typeof (string), typeof (string), typeof (string), typeof (string),
                                     typeof (string), typeof (int64), typeof (int64), typeof (bool));
        volume_view = new Gtk.TreeView.with_model (volumes);
        text_column (volume_view, "Name", 1, true);
        text_column (volume_view, "Size", 2).sort_column_id = 5;
        text_column (volume_view, "Date", 3);
        text_column (volume_view, "Details", 4, true);
        volume_view.get_selection ().mode = Gtk.SelectionMode.MULTIPLE;
        volume_view.get_selection ().changed.connect (sync_buttons);
        volume_view.row_activated.connect (() => {
            if (restore_button.sensitive) {
                restore_selected ();
            }
        });

        upload_button = new Gtk.Button.with_label ("Upload...");
        upload_button.clicked.connect (upload);
        download_button = new Gtk.Button.with_label ("Download from URL...");
        download_button.clicked.connect (download);
        templates_button = new Gtk.Button.with_label ("Templates...");
        templates_button.tooltip_text = "Container templates Proxmox publishes, ready to download";
        templates_button.clicked.connect (show_templates);
        restore_button = new Gtk.Button.with_label ("Restore...");
        restore_button.clicked.connect (restore_selected);
        notes_button = new Gtk.Button.with_label ("Notes and Protection...");
        notes_button.clicked.connect (edit_backup);
        delete_button = new Gtk.Button.with_label ("Delete");
        delete_button.get_style_context ().add_class ("destructive-action");
        delete_button.clicked.connect (delete_selected);
        var refresh = new Gtk.Button.from_icon_name ("view-refresh-symbolic", Gtk.IconSize.BUTTON);
        refresh.tooltip_text = "Refresh";
        refresh.clicked.connect (() => load_storages ());

        var actions = button_row ();
        foreach (var button in new Gtk.Widget[] { upload_button, download_button, templates_button,
                                                  restore_button, notes_button }) {
            actions.pack_start (button, false, false, 0);
        }
        actions.pack_end (refresh, false, false, 0);
        actions.pack_end (delete_button, false, false, 0);

        progress = new Gtk.ProgressBar ();
        progress.show_text = true;
        var cancel = new Gtk.Button.with_label ("Cancel");
        cancel.clicked.connect (() => {
            if (upload_cancel != null) {
                upload_cancel.cancel ();
            }
        });
        var progress_row = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6);
        progress_row.pack_start (progress, true, true, 0);
        progress_row.pack_start (cancel, false, false, 0);
        progress_row.no_show_all = true;
        progress.notify["visible"].connect (() => progress_row.visible = progress.visible);
        progress_row.show ();
        cancel.show ();

        var right = new Gtk.Box (Gtk.Orientation.VERTICAL, 6);
        var top = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6);
        top.pack_start (Dialogs.key_label ("Show"), false, false, 0);
        top.pack_start (content_combo, false, false, 0);
        right.pack_start (top, false, false, 0);
        volume_busy = new Busy (scrolled (volume_view));
        right.pack_start (volume_busy, true, true, 0);
        right.pack_start (progress_row, false, false, 0);
        right.pack_start (actions, false, false, 0);

        var paned = new Gtk.Paned (Gtk.Orientation.HORIZONTAL);
        storage_busy = new Busy (scrolled (storage_view));
        var left = storage_busy;
        left.width_request = 300;
        paned.pack1 (left, false, false);
        paned.pack2 (right, true, false);
        paned.border_width = 8;
        return paned;
    }

    private string? selected_storage () {
        Gtk.TreeModel model;
        Gtk.TreeIter iter;
        if (!storage_view.get_selection ().get_selected (out model, out iter)) {
            return null;
        }
        string id;
        model.get (iter, 0, out id);
        return id;
    }

    private void load_storages () {
        var keep = selected_storage ();
        JsonValue[] rows = {};
        storage_busy.fetch ("storage-status", () => { rows = api.node_storage_status (node); }, (problem) => {
            if (problem != null) {
                say ("Could not list storage: %s".printf (problem));
                return;
            }
            storages.clear ();
            var sorted = rows;
            for (int i = 1; i < sorted.length; i++) {
                var current = sorted[i];
                int j = i - 1;
                while (j >= 0 && strcmp (sorted[j].get_str ("storage"), current.get_str ("storage")) > 0) {
                    sorted[j + 1] = sorted[j];
                    j--;
                }
                sorted[j + 1] = current;
            }
            Gtk.TreeIter? select = null;
            foreach (var row in sorted) {
                var id = row.get_str ("storage");
                var total = row.get_int ("total");
                var used = row.get_int ("used");
                var active = row.get ("active") == null || row.get ("active").truthy ();
                var enabled = row.get ("enabled") == null || row.get ("enabled").truthy ();
                string text;
                if (!enabled) {
                    text = "disabled";
                } else if (!active) {
                    text = "not available";
                } else if (total > 0) {
                    text = "%s of %s".printf (GuestConfig.human_size (used), GuestConfig.human_size (total));
                } else {
                    text = "";
                }
                var fraction = total > 0 ? (int) (used * 100 / total) : 0;
                var tip = "%s storage%s\nContent: %s".printf (row.get_str ("type"),
                                                               row.get ("shared") != null
                                                               && row.get ("shared").truthy () ? ", shared" : "",
                                                               row.get_str ("content"));
                Gtk.TreeIter iter;
                storages.append (out iter);
                storages.set (iter, 0, id, 1, row.get_str ("type"), 2, text, 3, fraction, 4,
                              row.get_str ("content"), 5, active && enabled, 6, tip);
                if (id == keep || (keep == null && select == null)) {
                    select = iter;
                }
            }
            if (select != null) {
                storage_view.get_selection ().select_iter (select);
            }
            say ("%d storage%s on %s".printf (rows.length, rows.length == 1 ? "" : "s", node));
        });
    }

    private void on_storage_selected () {
        Gtk.TreeModel model;
        Gtk.TreeIter iter;
        if (!storage_view.get_selection ().get_selected (out model, out iter)) {
            return;
        }
        string content;
        model.get (iter, 4, out content);
        storage_content_types = content.split (",");
        var current = content_combo.active_id;
        content_combo.remove_all ();
        for (int i = 0; i < CONTENT_TYPES.length[0]; i++) {
            if (CONTENT_TYPES[i, 0] in storage_content_types) {
                content_combo.append (CONTENT_TYPES[i, 0], CONTENT_TYPES[i, 1]);
            }
        }
        content_combo.active_id = current;
        if (content_combo.active_id == null) {
            content_combo.active = 0;
        }
        load_volumes ();
    }

    private string content_type { owned get { return content_combo.active_id ?? ""; } }

    private void load_volumes () {
        var storage = selected_storage ();
        var content = content_type;
        volumes.clear ();
        sync_buttons ();
        if (storage == null || content == "") {
            return;
        }
        JsonValue[] rows = {};
        volume_busy.fetch ("content", () => { rows = api.storage_content (node, storage, content); }, (problem) => {
            if (storage != selected_storage () || content != content_type) {
                return;
            }
            volumes.clear ();
            if (problem != null) {
                say ("%s: %s".printf (storage, problem));
                return;
            }
            foreach (var row in rows) {
                var volid = row.get_str ("volid");
                var size = row.get_int ("size");
                var ctime = row.get_int ("ctime");
                string[] details = {};
                if (row.get_int ("vmid") > 0) {
                    details += "guest %lld".printf (row.get_int ("vmid"));
                }
                if (row.get_str ("format") != "") {
                    details += row.get_str ("format");
                }
                if (row.get ("protected") != null && row.get ("protected").truthy ()) {
                    details += "protected";
                }
                var verification = row.get_object ("verification").get_str ("state");
                if (verification != "") {
                    details += "verify %s".printf (verification);
                }
                if (row.get_str ("notes") != "") {
                    details += row.get_str ("notes").split ("\n")[0];
                }
                Gtk.TreeIter iter;
                volumes.append (out iter);
                volumes.set (iter, 0, volid, 1, GuestConfig.volume_name (volid), 2, GuestConfig.human_size (size),
                             3, ctime > 0 ? Dialogs.timestamp (ctime) : "", 4, string.joinv (", ", details),
                             5, size, 6, row.get_int ("vmid"),
                             7, row.get ("protected") != null && row.get ("protected").truthy ());
            }
            volumes.set_sort_column_id (content == "backup" ? 3 : 1,
                                        content == "backup" ? Gtk.SortType.DESCENDING : Gtk.SortType.ASCENDING);
            say ("%s: %d item%s".printf (storage, rows.length, rows.length == 1 ? "" : "s"));
        });
    }

    private string[] selected_volumes () {
        string[] ids = {};
        foreach (var path in volume_view.get_selection ().get_selected_rows (null)) {
            Gtk.TreeIter iter;
            if (volumes.get_iter (out iter, path)) {
                string id;
                volumes.get (iter, 0, out id);
                ids += id;
            }
        }
        return ids;
    }

    private void sync_buttons () {
        var content = content_type;
        var count = volume_view.get_selection ().count_selected_rows ();
        var busy = upload_cancel != null;
        upload_button.sensitive = !busy && (content == "iso" || content == "vztmpl" || content == "import");
        download_button.sensitive = !busy && (content == "iso" || content == "vztmpl" || content == "import");
        templates_button.sensitive = "vztmpl" in storage_content_types;
        restore_button.sensitive = content == "backup" && count == 1;
        notes_button.sensitive = content == "backup" && count == 1;
        // Guest disks are deleted with their guest, or from its hardware.
        delete_button.sensitive = count > 0 && content != "images" && content != "rootdir";
    }

    private void upload () {
        var storage = selected_storage ();
        var content = content_type;
        if (storage == null) {
            return;
        }
        var chooser = new Gtk.FileChooserNative ("Upload to %s".printf (storage), this,
                                                 Gtk.FileChooserAction.OPEN, "Upload", "Cancel");
        var filter = new Gtk.FileFilter ();
        if (content == "iso") {
            filter.set_filter_name ("Disc images");
            filter.add_pattern ("*.iso");
            filter.add_pattern ("*.img");
        } else if (content == "vztmpl") {
            filter.set_filter_name ("Container templates");
            foreach (var pattern in new string[] { "*.tar.gz", "*.tar.xz", "*.tar.zst", "*.tgz", "*.tar" }) {
                filter.add_pattern (pattern);
            }
        } else {
            filter.set_filter_name ("Disk images and appliances");
            foreach (var pattern in new string[] { "*.ova", "*.ovf", "*.qcow2", "*.vmdk", "*.raw", "*.img" }) {
                filter.add_pattern (pattern);
            }
        }
        chooser.add_filter (filter);
        var all = new Gtk.FileFilter ();
        all.set_filter_name ("All files");
        all.add_pattern ("*");
        chooser.add_filter (all);
        var accepted = chooser.run () == Gtk.ResponseType.ACCEPT;
        var file = chooser.get_file ();
        chooser.destroy ();
        if (!accepted || file == null) {
            return;
        }
        var cancel = new Cancellable ();
        upload_cancel = cancel;
        sync_buttons ();
        progress.fraction = 0;
        progress.text = "Uploading %s...".printf (file.get_basename ());
        progress.show ();
        int64 last_update = 0;
        JsonValue? reply = null;
        var name = file.get_basename ();
        Background.run ("upload", () => {
            reply = api.upload_file (node, storage, content, file, (sent, total) => {
                var now = get_monotonic_time ();
                if (now - last_update > 200000 || sent == total) {
                    last_update = now;
                    Idle.add (() => {
                        progress.fraction = total > 0 ? (double) sent / total : 0;
                        progress.text = "Uploading %s: %s of %s".printf (name, GuestConfig.human_size (sent),
                                                                         GuestConfig.human_size (total));
                        return false;
                    });
                }
                return !cancel.is_cancelled ();
            });
        }, (problem) => {
            upload_cancel = null;
            progress.hide ();
            sync_buttons ();
            if (problem != null) {
                say ("Upload failed: %s".printf (problem));
                if (!cancel.is_cancelled ()) {
                    Dialogs.error (this, "Upload failed", problem);
                }
                return;
            }
            say ("%s uploaded; the node is moving it into place".printf (name));
            main.watch_node_task (api, node, "Upload %s".printf (name), reply, (failure) => load_volumes ());
        });
    }

    private void download () {
        var storage = selected_storage ();
        if (storage == null) {
            return;
        }
        var dialog = new DownloadUrlDialog (this, api, node, content_type);
        if (dialog.run () == Gtk.ResponseType.OK) {
            var url = dialog.url;
            var filename = dialog.filename;
            var checksum = dialog.checksum;
            var algorithm = dialog.algorithm;
            var verify = dialog.verify;
            var content = content_type;
            JsonValue? reply = null;
            Background.run ("download", () => {
                reply = api.download_url (node, storage, content, url, filename, checksum, algorithm, verify);
            }, (problem) => {
                if (problem != null) {
                    Dialogs.error (this, "Download failed", problem);
                    return;
                }
                say ("Downloading %s to %s...".printf (filename, storage));
                main.watch_node_task (api, node, "Download %s".printf (filename), reply, (failure) => load_volumes ());
            });
        }
        dialog.destroy ();
    }

    private void show_templates () {
        var storage = selected_storage ();
        if (storage == null || !("vztmpl" in storage_content_types)) {
            return;
        }
        var dialog = new ApplianceDialog (this, api, node);
        if (dialog.run () == Gtk.ResponseType.OK && dialog.template != null) {
            var template = dialog.template;
            JsonValue? reply = null;
            Background.run ("aplinfo", () => { reply = api.download_appliance (node, storage, template); },
                            (problem) => {
                if (problem != null) {
                    Dialogs.error (this, "Download failed", problem);
                    return;
                }
                say ("Downloading %s to %s...".printf (template, storage));
                content_combo.active_id = "vztmpl";
                main.watch_node_task (api, node, "Download %s".printf (template), reply,
                                      (failure) => load_volumes ());
            });
        }
        dialog.destroy ();
    }

    private void restore_selected () {
        var ids = selected_volumes ();
        if (ids.length != 1) {
            return;
        }
        Gtk.TreeIter iter;
        int64 vmid = 0;
        var path = volume_view.get_selection ().get_selected_rows (null).data;
        if (volumes.get_iter (out iter, path)) {
            volumes.get (iter, 6, out vmid);
        }
        main.restore_backup (api, node, ids[0], vmid, () => load_volumes ());
    }

    private void edit_backup () {
        var ids = selected_volumes ();
        var storage = selected_storage ();
        if (ids.length != 1 || storage == null) {
            return;
        }
        var volid = ids[0];
        JsonValue[] rows = {};
        Background.run ("backup-attrs", () => { rows = api.storage_content (node, storage, "backup"); },
                        (problem) => {
            string notes = "";
            bool protect = false;
            foreach (var row in rows) {
                if (row.get_str ("volid") == volid) {
                    notes = row.get_str ("notes");
                    protect = row.get ("protected") != null && row.get ("protected").truthy ();
                }
            }
            var dialog = new Gtk.Dialog.with_buttons ("Backup - %s".printf (GuestConfig.volume_name (volid)), this,
                                                      Gtk.DialogFlags.MODAL, "Cancel", Gtk.ResponseType.CANCEL,
                                                      "Save", Gtk.ResponseType.OK);
            var grid = new FormGrid ();
            var view = new Gtk.TextView ();
            view.buffer.text = notes;
            view.wrap_mode = Gtk.WrapMode.WORD_CHAR;
            var scroll = scrolled (view);
            scroll.height_request = 120;
            scroll.width_request = 380;
            grid.add_row ("Notes", scroll);
            var check = new Gtk.CheckButton.with_label ("Protected");
            check.active = protect;
            grid.add_wide (check, "A protected backup is never pruned and cannot be deleted until this is cleared");
            dialog.get_content_area ().pack_start (grid, true, true, 0);
            Theme.decorate (dialog);
            dialog.show_all ();
            if (dialog.run () == Gtk.ResponseType.OK) {
                var new_notes = view.buffer.text;
                var new_protect = check.active ? 1 : 0;
                Background.run ("backup-update", () => {
                    api.update_volume (node, storage, volid, new_notes, new_protect);
                }, (failure) => {
                    if (failure != null) {
                        Dialogs.error (this, "Could not save", failure);
                    }
                    load_volumes ();
                });
            }
            dialog.destroy ();
        });
    }

    private void delete_selected () {
        var storage = selected_storage ();
        var ids = selected_volumes ();
        if (storage == null || ids.length == 0) {
            return;
        }
        var what = ids.length == 1 ? GuestConfig.volume_name (ids[0]) : "%d items".printf (ids.length);
        if (!Dialogs.confirm (this, "Delete", "Permanently delete %s from %s?\n\nThis cannot be undone."
                              .printf (what, storage))) {
            return;
        }
        foreach (var volid in ids) {
            JsonValue? reply = null;
            Background.run ("delete-volume", () => { reply = api.delete_volume (node, storage, volid); },
                            (problem) => {
                if (problem != null) {
                    Dialogs.error (this, "Could not delete %s".printf (GuestConfig.volume_name (volid)), problem);
                    return;
                }
                main.watch_node_task (api, node, "Delete %s".printf (GuestConfig.volume_name (volid)), reply,
                                      (failure) => load_volumes ());
            });
        }
    }

    // -- disks ---------------------------------------------------------------

    private Gtk.Widget disks_page () {
        disks = new Gtk.ListStore (9, typeof (string), typeof (string), typeof (string), typeof (string),
                                   typeof (string), typeof (string), typeof (string), typeof (string),
                                   typeof (string));
        disk_view = new Gtk.TreeView.with_model (disks);
        text_column (disk_view, "Device", 0);
        text_column (disk_view, "Type", 1);
        text_column (disk_view, "Size", 2);
        text_column (disk_view, "Model", 3, true);
        text_column (disk_view, "Serial", 4);
        text_column (disk_view, "Usage", 5);
        text_column (disk_view, "Health", 6);
        text_column (disk_view, "Wearout", 7);
        text_column (disk_view, "GPT", 8);

        var smart = new Gtk.Button.with_label ("SMART Values...");
        smart.clicked.connect (show_smart);
        var gpt = new Gtk.Button.with_label ("Initialize with GPT");
        gpt.tooltip_text = "Write an empty GPT partition table to an unused disk";
        gpt.clicked.connect (() => disk_action ("initgpt"));
        var wipe = new Gtk.Button.with_label ("Wipe Disk");
        wipe.get_style_context ().add_class ("destructive-action");
        wipe.tooltip_text = "Erase the partition table and signatures of an unused disk";
        wipe.clicked.connect (() => disk_action ("wipe"));
        var refresh = new Gtk.Button.from_icon_name ("view-refresh-symbolic", Gtk.IconSize.BUTTON);
        refresh.clicked.connect (load_disks);
        var actions = button_row ();
        actions.pack_start (smart, false, false, 0);
        actions.pack_start (gpt, false, false, 0);
        actions.pack_end (refresh, false, false, 0);
        actions.pack_end (wipe, false, false, 0);

        var box = new Gtk.Box (Gtk.Orientation.VERTICAL, 0);
        box.border_width = 8;
        disk_busy = new Busy (scrolled (disk_view));
        box.pack_start (disk_busy, true, true, 0);
        box.pack_start (actions, false, false, 0);
        return box;
    }

    private void load_disks () {
        JsonValue[] rows = {};
        disk_busy.fetch ("disks", () => { rows = api.node_disks (node); }, (problem) => {
            disks.clear ();
            if (problem != null) {
                say ("Could not list disks: %s".printf (problem));
                return;
            }
            foreach (var row in rows) {
                var wearout = row.get ("wearout");
                var wear = wearout != null && wearout.is_number ? "%lld%%".printf (wearout.as_int ()) : "";
                Gtk.TreeIter iter;
                disks.append (out iter);
                disks.set (iter, 0, row.get_str ("devpath"), 1, row.get_str ("type"),
                           2, GuestConfig.human_size (row.get_int ("size")), 3, row.get_str ("model"),
                           4, row.get_str ("serial"), 5, row.get_str ("used", "unused"),
                           6, row.get_str ("health"), 7, wear,
                           8, row.get ("gpt") != null && row.get ("gpt").truthy () ? "yes" : "no");
            }
        });
    }

    private string? selected_disk (out string usage) {
        usage = "";
        Gtk.TreeModel model;
        Gtk.TreeIter iter;
        if (!disk_view.get_selection ().get_selected (out model, out iter)) {
            return null;
        }
        string path;
        model.get (iter, 0, out path, 5, out usage);
        return path;
    }

    private void show_smart () {
        string usage;
        var disk = selected_disk (out usage);
        if (disk == null) {
            return;
        }
        JsonValue? smart = null;
        Background.run ("smart", () => { smart = api.disk_smart (node, disk); }, (problem) => {
            if (problem != null) {
                Dialogs.error (this, "SMART", problem);
                return;
            }
            var text = new StringBuilder ();
            text.append_printf ("Health: %s\n\n", smart.get_str ("health", "unknown"));
            if (smart.get_str ("text") != "") {
                text.append (smart.get_str ("text"));
            }
            foreach (var attr in smart.get_array ("attributes").items ()) {
                text.append_printf ("%-4s %-28s %6s %6s %6s  %s\n", attr.get_str ("id"), attr.get_str ("name"),
                                    attr.get ("value") != null ? attr.get ("value").as_string () : "",
                                    attr.get ("worst") != null ? attr.get ("worst").as_string () : "",
                                    attr.get ("threshold") != null ? attr.get ("threshold").as_string () : "",
                                    attr.get_str ("raw"));
            }
            var dialog = new Gtk.Dialog.with_buttons ("SMART - %s".printf (disk), this, Gtk.DialogFlags.MODAL,
                                                      "Close", Gtk.ResponseType.CLOSE);
            var view = new Gtk.TextView ();
            view.editable = false;
            view.monospace = true;
            view.buffer.text = text.str;
            var scroll = scrolled (view);
            scroll.set_size_request (720, 440);
            dialog.get_content_area ().pack_start (scroll, true, true, 0);
            Theme.decorate (dialog);
            dialog.show_all ();
            dialog.run ();
            dialog.destroy ();
        });
    }

    private void disk_action (string action) {
        string usage;
        var disk = selected_disk (out usage);
        if (disk == null) {
            return;
        }
        if (usage != "" && usage != "unused" && action == "initgpt") {
            Dialogs.error (this, "Disk in use", "%s is in use (%s).".printf (disk, usage));
            return;
        }
        var question = action == "wipe"
            ? "Erase every partition and filesystem signature on %s?\n\nEverything on it is lost. A disk that is "
              .printf (disk) + "in use by a pool or mounted cannot be wiped."
            : "Write an empty GPT partition table to %s?".printf (disk);
        if (!Dialogs.confirm (this, action == "wipe" ? "Wipe Disk" : "Initialize", question)) {
            return;
        }
        JsonValue? reply = null;
        Background.run ("disk-action", () => {
            reply = action == "wipe" ? api.wipe_disk (node, disk) : api.init_gpt (node, disk);
        }, (problem) => {
            if (problem != null) {
                Dialogs.error (this, "Could not change %s".printf (disk), problem);
                return;
            }
            main.watch_node_task (api, node, "%s %s".printf (action == "wipe" ? "Wipe" : "Initialize", disk), reply,
                                  (failure) => load_disks ());
        });
    }

    // -- pools ---------------------------------------------------------------

    private Gtk.Widget pools_page () {
        pool_kind = Forms.choices ({
            { "zfs", "ZFS pools" }, { "lvm", "LVM volume groups" }, { "lvmthin", "LVM-thin pools" },
            { "directory", "Directories" },
        }, "zfs");
        pool_kind.changed.connect (load_pools);
        pools = new Gtk.ListStore (4, typeof (string), typeof (string), typeof (string), typeof (string));
        pool_view = new Gtk.TreeView.with_model (pools);
        text_column (pool_view, "Name", 0, true);
        text_column (pool_view, "Size", 1);
        text_column (pool_view, "Details", 2, true);

        var create = new Gtk.Button.with_label ("Create...");
        create.clicked.connect (create_pool);
        var remove = new Gtk.Button.with_label ("Remove...");
        remove.get_style_context ().add_class ("destructive-action");
        remove.clicked.connect (remove_pool);
        var refresh = new Gtk.Button.from_icon_name ("view-refresh-symbolic", Gtk.IconSize.BUTTON);
        refresh.clicked.connect (load_pools);
        var actions = button_row ();
        actions.pack_start (create, false, false, 0);
        actions.pack_end (refresh, false, false, 0);
        actions.pack_end (remove, false, false, 0);

        var top = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6);
        top.pack_start (Dialogs.key_label ("Show"), false, false, 0);
        top.pack_start (pool_kind, false, false, 0);
        var box = new Gtk.Box (Gtk.Orientation.VERTICAL, 6);
        box.border_width = 8;
        box.pack_start (top, false, false, 0);
        pool_busy = new Busy (scrolled (pool_view));
        box.pack_start (pool_busy, true, true, 0);
        box.pack_start (actions, false, false, 0);
        return box;
    }

    private void load_pools () {
        var kind = pool_kind.active_id ?? "zfs";
        JsonValue[] rows = {};
        pool_busy.fetch ("pools", () => { rows = api.node_disk_pools (node, kind); }, (problem) => {
            if (kind != pool_kind.active_id) {
                return;
            }
            pools.clear ();
            if (problem != null) {
                say ("Could not list %s: %s".printf (kind, problem));
                return;
            }
            foreach (var row in rows) {
                string name, detail, vg = "";
                int64 size;
                switch (kind) {
                case "zfs":
                    name = row.get_str ("name");
                    size = row.get_int ("size");
                    detail = "%s, %s free, dedup %.2f".printf (row.get_str ("health"),
                                                               GuestConfig.human_size (row.get_int ("free")),
                                                               row.get_double ("dedup", 1.0));
                    break;
                case "lvm":
                    name = row.get_str ("name");
                    size = row.get_int ("size");
                    detail = "%s free".printf (GuestConfig.human_size (row.get_int ("free")));
                    break;
                case "lvmthin":
                    name = row.get_str ("lv");
                    vg = row.get_str ("vg");
                    size = row.get_int ("lv_size");
                    detail = "volume group %s, %s used for data".printf (vg, GuestConfig.human_size (row.get_int ("used")));
                    break;
                default:
                    name = row.get_str ("path");
                    size = -1;
                    detail = "%s on %s".printf (row.get_str ("type"), row.get_str ("device"));
                    break;
                }
                Gtk.TreeIter iter;
                pools.append (out iter);
                pools.set (iter, 0, name, 1, size >= 0 ? GuestConfig.human_size (size) : "", 2, detail, 3, vg);
            }
        });
    }

    private void create_pool () {
        var kind = pool_kind.active_id ?? "zfs";
        var dialog = new CreatePoolDialog (this, api, node, kind);
        if (dialog.run () == Gtk.ResponseType.OK) {
            var form = dialog.form ();
            var label = "Create %s %s".printf (kind, dialog.pool_name);
            JsonValue? reply = null;
            Background.run ("create-pool", () => { reply = api.create_disk_pool (node, kind, form); }, (problem) => {
                if (problem != null) {
                    Dialogs.error (this, "%s failed".printf (label), problem);
                    return;
                }
                main.watch_node_task (api, node, label, reply, (failure) => {
                    load_pools ();
                    load_disks ();
                    load_storages ();
                });
            });
        }
        dialog.destroy ();
    }

    private void remove_pool () {
        var kind = pool_kind.active_id ?? "zfs";
        Gtk.TreeModel model;
        Gtk.TreeIter iter;
        if (!pool_view.get_selection ().get_selected (out model, out iter)) {
            return;
        }
        string name, vg;
        model.get (iter, 0, out name, 3, out vg);
        if (kind == "directory") {
            // The API names a directory mount by its last component.
            name = Path.get_basename (name);
        }
        var dialog = new Gtk.MessageDialog (this, Gtk.DialogFlags.MODAL, Gtk.MessageType.WARNING,
                                            Gtk.ButtonsType.NONE, "Remove %s?", name);
        dialog.secondary_text = "Everything stored on it is destroyed. This cannot be undone.";
        var config = new Gtk.CheckButton.with_label ("Also remove the storage definition that uses it");
        config.active = true;
        var wipe = new Gtk.CheckButton.with_label ("Wipe the disks it was made of");
        wipe.active = true;
        var area = dialog.get_message_area () as Gtk.Box;
        area.pack_start (config, false, false, 0);
        area.pack_start (wipe, false, false, 0);
        dialog.add_button ("Cancel", Gtk.ResponseType.CANCEL);
        var ok = dialog.add_button ("Remove", Gtk.ResponseType.OK);
        ok.get_style_context ().add_class ("destructive-action");
        dialog.show_all ();
        var answer = dialog.run ();
        var cleanup_config = config.active;
        var cleanup_disks = wipe.active;
        dialog.destroy ();
        if (answer != Gtk.ResponseType.OK) {
            return;
        }
        JsonValue? reply = null;
        string? group = kind == "lvmthin" ? vg : null;
        Background.run ("remove-pool", () => {
            reply = api.delete_disk_pool (node, kind, name, cleanup_config, cleanup_disks, group);
        }, (problem) => {
            if (problem != null) {
                Dialogs.error (this, "Could not remove %s".printf (name), problem);
                return;
            }
            main.watch_node_task (api, node, "Remove %s".printf (name), reply, (failure) => {
                load_pools ();
                load_disks ();
                load_storages ();
            });
        });
    }
}

/* Have the node fetch a file itself: no round trip through this machine. */
public class DownloadUrlDialog : Gtk.Dialog {
    private ProxmoxApi api;
    private string node;
    private Gtk.Entry url_entry;
    private Gtk.Entry name_entry;
    private Gtk.ComboBoxText algorithm_combo;
    private Gtk.Entry checksum_entry;
    private Gtk.CheckButton verify_check;
    private Gtk.Label info;
    private Gtk.Widget ok;

    public DownloadUrlDialog (Gtk.Window parent, ProxmoxApi api, string node, string content) {
        Object (title: "Download from URL", transient_for: parent, modal: true, use_header_bar: 0);
        this.api = api;
        this.node = node;
        set_default_size (560, -1);
        add_button ("Cancel", Gtk.ResponseType.CANCEL);
        ok = add_button ("Download", Gtk.ResponseType.OK);
        ok.get_style_context ().add_class ("suggested-action");
        var grid = new FormGrid ();
        url_entry = new Gtk.Entry ();
        url_entry.placeholder_text = "https://";
        url_entry.changed.connect (validate);
        var query = new Gtk.Button.with_label ("Query URL");
        query.clicked.connect (query_url);
        var url_row = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6);
        url_row.pack_start (url_entry, true, true, 0);
        url_row.pack_start (query, false, false, 0);
        grid.add_row ("URL", url_row);
        name_entry = new Gtk.Entry ();
        name_entry.changed.connect (validate);
        grid.add_row ("File name", name_entry);
        info = grid.add_note (content == "iso" ? "The node downloads the image straight from the URL."
                                               : "The node downloads the file straight from the URL.");
        grid.add_heading ("Checksum");
        algorithm_combo = Forms.choices ({
            { "", "None" }, { "sha256", "SHA-256" }, { "sha512", "SHA-512" }, { "sha1", "SHA-1" }, { "md5", "MD5" },
        }, "");
        algorithm_combo.changed.connect (validate);
        grid.add_row ("Algorithm", algorithm_combo);
        checksum_entry = new Gtk.Entry ();
        checksum_entry.changed.connect (validate);
        grid.add_row ("Checksum", checksum_entry);
        verify_check = new Gtk.CheckButton.with_label ("Verify the server's certificate");
        verify_check.active = true;
        grid.add_wide (verify_check);
        get_content_area ().pack_start (grid, true, true, 0);
        Theme.decorate (this);
        show_all ();
        validate ();
    }

    private void query_url () {
        var url = this.url;
        info.label = "Asking the server about the URL...";
        JsonValue? meta = null;
        var check = verify;
        Background.run ("query-url", () => { meta = api.query_url_metadata (node, url, check); }, (problem) => {
            if (problem != null) {
                info.label = problem;
                return;
            }
            var filename = meta.get_str ("filename");
            if (filename != "" && name_entry.text.strip () == "") {
                name_entry.text = filename;
            }
            var size = meta.get_int ("size", -1);
            info.label = "%s%s".printf (meta.get_str ("mimetype"),
                                        size > 0 ? ", %s".printf (GuestConfig.human_size (size)) : "");
        });
    }

    private void validate () {
        var good = (url.has_prefix ("https://") || url.has_prefix ("http://") || url.has_prefix ("ftp://"))
                   && filename != "" && !filename.contains ("/");
        if (name_entry.text.strip () == "" && url.contains ("/")) {
            var guess = url.substring (url.last_index_of_char ('/') + 1).split ("?")[0];
            if (guess != "") {
                name_entry.placeholder_text = guess;
            }
        }
        checksum_entry.sensitive = algorithm_combo.active_id != "";
        ok.sensitive = good || (name_entry.text.strip () == "" && name_entry.placeholder_text != null
                                && name_entry.placeholder_text != "" && url.contains ("://"));
    }

    public string url { owned get { return url_entry.text.strip (); } }

    public string filename {
        owned get {
            var text = name_entry.text.strip ();
            return text != "" ? text : (name_entry.placeholder_text ?? "");
        }
    }

    public string? checksum { owned get { return algorithm_combo.active_id != "" ? checksum_entry.text.strip () : null; } }
    public string? algorithm { owned get { return algorithm_combo.active_id != "" ? algorithm_combo.active_id : null; } }
    public bool verify { get { return verify_check.active; } }
}

/* The templates Proxmox publishes (pveam's index). */
public class ApplianceDialog : Gtk.Dialog {
    private Busy busy;
    private Gtk.ListStore store;          // template, section, os, version, description
    private Gtk.TreeModelFilter filter;
    private Gtk.TreeView view;
    private Gtk.SearchEntry search;

    public ApplianceDialog (Gtk.Window parent, ProxmoxApi api, string node) {
        Object (title: "Container Templates", transient_for: parent, modal: true, use_header_bar: 0);
        set_default_size (820, 520);
        add_button ("Cancel", Gtk.ResponseType.CANCEL);
        var ok = add_button ("Download", Gtk.ResponseType.OK);
        ok.get_style_context ().add_class ("suggested-action");
        ok.sensitive = false;

        store = new Gtk.ListStore (5, typeof (string), typeof (string), typeof (string), typeof (string),
                                   typeof (string));
        filter = new Gtk.TreeModelFilter (store, null);
        filter.set_visible_func ((model, iter) => {
            var needle = search.text.strip ().down ();
            if (needle == "") {
                return true;
            }
            string template, description;
            model.get (iter, 0, out template, 4, out description);
            return template.down ().contains (needle) || (description ?? "").down ().contains (needle);
        });
        view = new Gtk.TreeView.with_model (filter);
        string[] titles = { "Template", "Section", "OS", "Version", "Description" };
        for (int i = 0; i < titles.length; i++) {
            var renderer = new Gtk.CellRendererText ();
            renderer.ellipsize = i == 4 ? Pango.EllipsizeMode.END : Pango.EllipsizeMode.NONE;
            var column = new Gtk.TreeViewColumn.with_attributes (titles[i], renderer, "text", i);
            column.resizable = true;
            column.expand = i == 4;
            view.append_column (column);
        }
        view.tooltip_column = 4;
        view.get_selection ().changed.connect (() => ok.sensitive = view.get_selection ().count_selected_rows () == 1);
        view.row_activated.connect (() => response (Gtk.ResponseType.OK));
        search = new Gtk.SearchEntry ();
        search.placeholder_text = "Filter";
        search.search_changed.connect (() => filter.refilter ());

        var scroll = new Gtk.ScrolledWindow (null, null);
        scroll.shadow_type = Gtk.ShadowType.IN;
        scroll.add (view);
        var box = get_content_area ();
        box.spacing = 6;
        box.border_width = 8;
        box.pack_start (search, false, false, 0);
        busy = new Busy (scroll);
        box.pack_start (busy, true, true, 0);
        Theme.decorate (this);
        show_all ();

        JsonValue[] rows = {};
        busy.fetch ("aplinfo", () => { rows = api.appliance_templates (node); }, (problem) => {
            if (problem != null) {
                Dialogs.error (this, "Could not list templates", problem);
                return;
            }
            foreach (var row in rows) {
                Gtk.TreeIter iter;
                store.append (out iter);
                store.set (iter, 0, row.get_str ("template"), 1, row.get_str ("section"), 2, row.get_str ("os"),
                           3, row.get_str ("version"), 4, row.get_str ("headline", row.get_str ("description")));
            }
            store.set_sort_column_id (0, Gtk.SortType.ASCENDING);
        });
    }

    public string? template {
        owned get {
            Gtk.TreeModel model;
            Gtk.TreeIter iter;
            if (!view.get_selection ().get_selected (out model, out iter)) {
                return null;
            }
            string value;
            model.get (iter, 0, out value);
            return value;
        }
    }
}

/* A new ZFS pool, LVM volume group, LVM-thin pool or directory, made from
 * unused disks. */
public class CreatePoolDialog : Gtk.Dialog {
    private string kind;
    private Gtk.Entry name_entry;
    private Gtk.ListStore disk_store;      // selected, devpath, description
    private Gtk.ComboBoxText raid_combo;
    private Gtk.ComboBoxText compression_combo;
    private Gtk.SpinButton ashift_spin;
    private Gtk.ComboBoxText fs_combo;
    private Gtk.CheckButton add_storage;
    private Gtk.Label message;
    private Gtk.Widget ok;

    public CreatePoolDialog (Gtk.Window parent, ProxmoxApi api, string node, string kind) {
        var titles = new HashTable<string, string> (str_hash, str_equal);
        titles.insert ("zfs", "Create ZFS Pool");
        titles.insert ("lvm", "Create LVM Volume Group");
        titles.insert ("lvmthin", "Create LVM-Thin Pool");
        titles.insert ("directory", "Create Directory");
        Object (title: titles.lookup (kind) ?? "Create", transient_for: parent, modal: true, use_header_bar: 0);
        this.kind = kind;
        set_default_size (560, 460);
        add_button ("Cancel", Gtk.ResponseType.CANCEL);
        ok = add_button ("Create", Gtk.ResponseType.OK);
        ok.get_style_context ().add_class ("suggested-action");

        var grid = new FormGrid ();
        name_entry = new Gtk.Entry ();
        name_entry.changed.connect (validate);
        grid.add_row ("Name", name_entry, "Also the storage ID, if one is added");

        disk_store = new Gtk.ListStore (3, typeof (bool), typeof (string), typeof (string));
        var disk_view = new Gtk.TreeView.with_model (disk_store);
        var toggle = new Gtk.CellRendererToggle ();
        toggle.radio = kind != "zfs";
        toggle.toggled.connect ((path) => {
            Gtk.TreeIter iter;
            if (!disk_store.get_iter_from_string (out iter, path)) {
                return;
            }
            bool current;
            disk_store.get (iter, 0, out current);
            if (kind != "zfs") {
                disk_store.foreach ((model, p, i) => {
                    disk_store.set (i, 0, false);
                    return false;
                });
            }
            disk_store.set (iter, 0, !current);
            validate ();
        });
        disk_view.append_column (new Gtk.TreeViewColumn.with_attributes ("", toggle, "active", 0));
        disk_view.append_column (new Gtk.TreeViewColumn.with_attributes ("Disk", new Gtk.CellRendererText (),
                                                                         "text", 1));
        var desc = new Gtk.TreeViewColumn.with_attributes ("", new Gtk.CellRendererText (), "text", 2);
        desc.expand = true;
        disk_view.append_column (desc);
        var scroll = new Gtk.ScrolledWindow (null, null);
        scroll.shadow_type = Gtk.ShadowType.IN;
        scroll.height_request = 140;
        scroll.add (disk_view);
        grid.add_row (kind == "zfs" ? "Disks" : "Disk", scroll, "Only disks with nothing on them are listed");

        if (kind == "zfs") {
            raid_combo = Forms.choices ({
                { "single", "Single disk" }, { "mirror", "Mirror" }, { "raid10", "RAID10" },
                { "raidz", "RAIDZ" }, { "raidz2", "RAIDZ2" }, { "raidz3", "RAIDZ3" },
                { "draid", "dRAID" }, { "draid2", "dRAID2" }, { "draid3", "dRAID3" },
            }, "mirror");
            raid_combo.changed.connect (validate);
            grid.add_row ("RAID level", raid_combo);
            compression_combo = Forms.choices ({
                { "on", "on" }, { "lz4", "lz4" }, { "zstd", "zstd" }, { "gzip", "gzip" }, { "off", "off" },
            }, "on");
            grid.add_row ("Compression", compression_combo);
            ashift_spin = Forms.spin (9, 16, 1, 12);
            grid.add_row ("ashift", ashift_spin, "12 (4 KiB sectors) suits nearly every modern disk");
        } else if (kind == "directory") {
            fs_combo = Forms.choices ({ { "ext4", "ext4" }, { "xfs", "xfs" } }, "ext4");
            grid.add_row ("Filesystem", fs_combo);
        }
        add_storage = new Gtk.CheckButton.with_label ("Add as storage");
        add_storage.active = true;
        grid.add_wide (add_storage, "Define a storage with the same name, so guests can use it at once");
        message = grid.add_note ("");
        get_content_area ().pack_start (grid, true, true, 0);
        Theme.decorate (this);
        show_all ();
        validate ();

        JsonValue[] rows = {};
        Background.run ("free-disks", () => { rows = api.node_disks (node); }, (problem) => {
            foreach (var row in rows) {
                var used = row.get_str ("used");
                if (used != "" && used != "unused") {
                    continue;
                }
                Gtk.TreeIter iter;
                disk_store.append (out iter);
                disk_store.set (iter, 0, false, 1, row.get_str ("devpath"),
                                2, "%s  %s  %s".printf (GuestConfig.human_size (row.get_int ("size")),
                                                        row.get_str ("type"), row.get_str ("model")));
            }
            if (rows.length > 0 && disk_store.iter_n_children (null) == 0) {
                Forms.say (message, "There are no unused disks. Wipe one on the Disks page first.");
            }
        });
    }

    public string pool_name { owned get { return name_entry.text.strip (); } }

    private string[] chosen () {
        string[] picked = {};
        disk_store.foreach ((model, path, iter) => {
            bool on;
            string dev;
            model.get (iter, 0, out on, 1, out dev);
            if (on) {
                picked += dev;
            }
            return false;
        });
        return picked;
    }

    private void validate () {
        var name = pool_name;
        var count = chosen ().length;
        var problem = "";
        if (name != "" && !Regex.match_simple ("^[a-zA-Z][a-zA-Z0-9_.-]*$", name)) {
            problem = "Names start with a letter and hold letters, digits, - _ and .";
        } else if (kind == "zfs" && raid_combo != null) {
            var level = raid_combo.active_id ?? "single";
            int need = 1;
            switch (level) {
            case "mirror": need = 2; break;
            case "raid10": need = 4; break;
            case "raidz": need = 3; break;
            case "raidz2": need = 4; break;
            case "raidz3": need = 5; break;
            default: need = 1; break;
            }
            if (count > 0 && count < need) {
                problem = "%s needs at least %d disks.".printf (raid_combo.get_active_text (), need);
            } else if (level == "single" && count > 1) {
                problem = "A single-disk pool takes one disk.";
            }
        }
        Forms.say (message, problem);
        ok.sensitive = problem == "" && name != "" && count > 0;
    }

    public FormData form () {
        var data = new FormData ().add ("name", pool_name);
        var picked = chosen ();
        if (kind == "zfs") {
            data.add ("devices", string.joinv (",", picked));
            data.add ("raidlevel", raid_combo.active_id ?? "single");
            data.add ("compression", compression_combo.active_id ?? "on");
            data.add_int ("ashift", (int) ashift_spin.value);
        } else {
            data.add ("device", picked.length > 0 ? picked[0] : "");
            if (kind == "directory") {
                data.add ("filesystem", fs_combo.active_id ?? "ext4");
            }
        }
        data.add_int ("add_storage", add_storage.active ? 1 : 0);
        return data;
    }
}

}
