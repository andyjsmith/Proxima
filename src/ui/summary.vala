/* The summary side of a guest's tab.
 *
 * Settings on the left, a picture of the guest on the right. Detail beyond
 * what /cluster/resources carries (display adapter, guest agent, addresses)
 * is fetched lazily on a worker thread: those are per-guest calls the poll
 * deliberately does not make. */

namespace Proxima {

/* Holds the preview without letting it set the layout's floor. An image's
 * minimum size is its pixbuf's, so a large frame made the page wider than
 * the window and the picture could only ever ratchet larger. A small
 * minimum and the picture's natural size fixes that. */
public class PreviewHolder : Gtk.Bin {
    public const int MIN_HEIGHT = 180;

    public override void get_preferred_width (out int minimum, out int natural) {
        var child = get_child ();
        int child_min = 0, child_natural = 1;
        if (child != null) {
            child.get_preferred_width (out child_min, out child_natural);
        }
        minimum = 1;
        natural = int.max (1, child_natural);
    }

    public override void get_preferred_height (out int minimum, out int natural) {
        var child = get_child ();
        int child_min = 0, child_natural = 0;
        if (child != null) {
            child.get_preferred_height (out child_min, out child_natural);
        }
        minimum = 1;
        natural = int.max (MIN_HEIGHT, child_natural);
    }

    public override void get_preferred_width_for_height (int height, out int minimum, out int natural) {
        get_preferred_width (out minimum, out natural);
    }

    public override void get_preferred_height_for_width (int width, out int minimum, out int natural) {
        get_preferred_height (out minimum, out natural);
    }

    public override void size_allocate (Gtk.Allocation allocation) {
        set_allocation (allocation);
        var child = get_child ();
        if (child != null && child.visible) {
            child.size_allocate (allocation);
        }
    }
}

public class GuestSummary : Gtk.ScrolledWindow {
    public const int PREVIEW_WIDTH = 320;
    public const int HEADING_ICON = 24;

    // Name, VMID, node and type are absent on purpose: the heading already
    // says "Virtual machine 108 on pve1". IP address is last because the
    // network device rows follow it.
    private const string[] FIELD_KEYS = {
        "status", "uptime", "cpu", "memory", "disk", "os", "agent", "console", "display", "audio", "tags", "address",
    };
    private const string[] FIELD_LABELS = {
        "Status", "Uptime", "Processors", "Memory", "Disk", "Operating system", "Guest agent", "Console", "Display",
        "Audio", "Tags", "IP address",
    };

    public signal void open_console ();
    // Clicking the picture goes to the console already open.
    public signal void show_console ();
    public signal void save_notes_requested (string text);
    public signal void power_action (string action);
    public signal void edit_settings ();

    public Guest? guest = null;
    private string? power_action_name = null;
    private uint detail_generation = 0;
    private string? detailed_key = null;
    private Gdk.Pixbuf? preview = null;
    private int preview_width = 0;
    private int preview_budget = 0;
    private string? notes_key = null;
    private bool notes_dirty = false;
    private string notes_original = "";
    private Gtk.Widget[] net_widgets = {};

    private Gtk.Box outer;
    private Gtk.Image status_icon;
    private Gtk.Label title;
    private Gtk.Label subtitle;
    private Gtk.Button console_button;
    private Gtk.Button settings_button;
    private Gtk.Grid details_grid;
    private HashTable<string, Gtk.Label> values = new HashTable<string, Gtk.Label> (str_hash, str_equal);
    private Gtk.Box preview_box;
    private Gtk.Image preview_image;
    private Gtk.Label preview_note;
    private Gtk.Box notes_header;
    private Gtk.Label notes_status;
    private Gtk.Button notes_save;
    private Gtk.Button notes_revert;
    private Gtk.TextView notes_view;
    private Gtk.TextBuffer notes_buffer;

    public GuestSummary () {
        set_policy (Gtk.PolicyType.AUTOMATIC, Gtk.PolicyType.AUTOMATIC);

        outer = new Gtk.Box (Gtk.Orientation.VERTICAL, 10);
        outer.border_width = 14;

        // Two columns and nothing above them: a full-width heading pushed
        // the picture down, wasting the tallest part of its space.
        var columns = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 20);
        outer.pack_start (columns, true, true, 0);

        var left = new Gtk.Box (Gtk.Orientation.VERTICAL, 10);
        columns.pack_start (left, false, false, 0);

        var heading = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 8);
        status_icon = new Gtk.Image ();
        heading.pack_start (status_icon, false, false, 0);
        title = new Gtk.Label (null);
        title.xalign = 0;
        title.set_markup ("<b>No guest selected</b>");
        heading.pack_start (title, false, false, 0);
        left.pack_start (heading, false, false, 0);

        subtitle = new Gtk.Label ("Select a guest in the sidebar.");
        subtitle.xalign = 0;
        subtitle.get_style_context ().add_class ("dim");
        left.pack_start (subtitle, false, false, 0);

        // What you came to do, directly under the name.
        var actions = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 8);
        actions.halign = Gtk.Align.START;
        console_button = new Gtk.Button ();
        console_button.always_show_image = true;
        console_button.get_style_context ().add_class ("labelled-icon");
        console_button.sensitive = false;
        console_button.clicked.connect (() => {
            if (power_action_name == null) {
                open_console ();
            } else {
                // The toolbar's own Start, so it brings the console forward.
                power_action (power_action_name);
            }
        });
        actions.pack_start (console_button, false, false, 0);

        settings_button = new Gtk.Button.with_label ("Edit settings");
        settings_button.always_show_image = true;
        settings_button.get_style_context ().add_class ("labelled-icon");
        settings_button.image = new Gtk.Image.from_icon_name ("emblem-system-symbolic", Gtk.IconSize.BUTTON);
        settings_button.sensitive = false;
        settings_button.clicked.connect (() => edit_settings ());
        actions.pack_start (settings_button, false, false, 0);
        left.pack_start (actions, false, false, 0);

        details_grid = new Gtk.Grid ();
        details_grid.row_spacing = 3;
        details_grid.column_spacing = 20;
        for (int row = 0; row < FIELD_KEYS.length; row++) {
            var name = new Gtk.Label (FIELD_LABELS[row]);
            name.xalign = 0;
            name.get_style_context ().add_class ("summary-key");
            var value = new Gtk.Label ("-");
            value.xalign = 0;
            value.get_style_context ().add_class ("summary-value");
            value.selectable = true;
            value.wrap = true;
            details_grid.attach (name, 0, row, 1, 1);
            details_grid.attach (value, 1, row, 1, 1);
            values.insert (FIELD_KEYS[row], value);
        }
        left.pack_start (details_grid, false, false, 0);
        // Under the details rather than along the bottom, where they pushed
        // the page taller than the window.
        left.pack_start (build_notes (), true, true, 0);

        preview_box = build_preview ();
        columns.pack_start (preview_box, true, true, 0);
        add (outer);
    }

    /* The guest's notes as Proxmox shows them. Proxima's own block is taken
     * off what is loaded and put back on what is saved, never shown or
     * typed here, so editing notes cannot lose a folder or a setting. */
    private Gtk.Box build_notes () {
        var box = new Gtk.Box (Gtk.Orientation.VERTICAL, 6);
        box.margin_top = 6;

        notes_header = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 8);
        var label = new Gtk.Label ("Notes");
        label.xalign = 0;
        label.get_style_context ().add_class ("summary-key");
        notes_header.pack_start (label, false, false, 0);

        notes_status = new Gtk.Label (null);
        notes_status.xalign = 0;
        notes_status.get_style_context ().add_class ("dim");
        notes_header.pack_start (notes_status, false, false, 0);

        // Hidden, not greyed, with nothing to save; no-show-all so the tab's
        // show_all() does not bring them back.
        notes_save = new Gtk.Button.with_label ("Save");
        notes_save.no_show_all = true;
        notes_save.clicked.connect (save_notes);
        notes_header.pack_end (notes_save, false, false, 0);

        notes_revert = new Gtk.Button.with_label ("Revert");
        notes_revert.no_show_all = true;
        notes_revert.clicked.connect (() => notes_buffer.text = notes_original);
        notes_header.pack_end (notes_revert, false, false, 0);

        // The row keeps the height it has with the buttons in it, so the
        // box below is not nudged down when an edit begins.
        int min, natural;
        notes_save.get_preferred_height (out min, out natural);
        notes_header.set_size_request (-1, natural);
        box.pack_start (notes_header, false, false, 0);

        var scroller = new Gtk.ScrolledWindow (null, null);
        scroller.set_policy (Gtk.PolicyType.AUTOMATIC, Gtk.PolicyType.AUTOMATIC);
        scroller.set_size_request (-1, 110);
        scroller.shadow_type = Gtk.ShadowType.IN;
        notes_view = new Gtk.TextView ();
        notes_view.wrap_mode = Gtk.WrapMode.WORD_CHAR;
        notes_view.left_margin = 6;
        notes_view.right_margin = 6;
        notes_view.sensitive = false;
        notes_buffer = notes_view.buffer;
        notes_buffer.changed.connect (() => {
            if (notes_key == null) {
                return;
            }
            notes_dirty = notes_text () != notes_original;
            show_notes_buttons (notes_dirty);
            notes_status.label = "";
        });
        scroller.add (notes_view);
        box.pack_start (scroller, true, true, 0);
        return box;
    }

    // -- notes -------------------------------------------------------------

    private void show_notes_buttons (bool showing) {
        notes_save.visible = showing;
        notes_revert.visible = showing;
        if (showing) {
            // Only ever grows, so hiding them cannot shrink the row back.
            int min, natural, width, height;
            notes_save.get_preferred_height (out min, out natural);
            notes_header.get_size_request (out width, out height);
            if (natural > height) {
                notes_header.set_size_request (-1, natural);
            }
        }
    }

    public string notes_text () {
        Gtk.TextIter start, end;
        notes_buffer.get_bounds (out start, out end);
        return notes_buffer.get_text (start, end, false);
    }

    /* The user's half of the notes. Ignored while there are unsaved edits:
     * a poll landing mid-sentence must not take the sentence away. */
    public void set_notes (string key, string? raw) {
        if (notes_dirty && notes_key == key) {
            return;
        }
        string text;
        Notes.parse (raw, out text);
        notes_key = key;
        notes_original = text;
        notes_view.sensitive = true;
        notes_buffer.text = text;
        notes_dirty = false;
        show_notes_buttons (false);
        notes_status.label = "";
    }

    public void save_notes () {
        if (notes_key == null) {
            return;
        }
        var text = notes_text ();
        notes_original = text;
        notes_dirty = false;
        show_notes_buttons (false);
        notes_status.label = "saving...";
        save_notes_requested (text);
    }

    public void notes_saved (bool ok = true, string message = "") {
        notes_status.label = message != "" ? message : (ok ? "saved" : "could not save");
        if (!ok) {
            notes_dirty = true;
            show_notes_buttons (true);
        }
    }

    // -- the picture -------------------------------------------------------

    private Gtk.Box build_preview () {
        var box = new Gtk.Box (Gtk.Orientation.VERTICAL, 8);
        box.valign = Gtk.Align.START;

        // Clicking the guest is the shortest way back to it.
        var clickable = new Gtk.EventBox ();
        clickable.visible_window = false;
        clickable.add_events (Gdk.EventMask.BUTTON_PRESS_MASK);
        clickable.button_press_event.connect ((event) => {
            if (event.button != 1 || guest == null || !guest.has_console || guest.template) {
                return false;
            }
            show_console ();
            return true;
        });

        var frame = new Gtk.Frame (null);
        frame.get_style_context ().add_class ("summary-preview");
        var holder = new PreviewHolder ();
        preview_image = new Gtk.Image ();
        holder.add (preview_image);
        frame.add (holder);
        clickable.add (frame);
        box.pack_start (clickable, false, false, 0);
        frame.size_allocate.connect ((allocation) => {
            if (preview == null) {
                return;
            }
            // Only on a real change: setting an image inside size-allocate
            // asks for another allocation.
            var budget = height_budget ();
            if ((allocation.width - preview_width).abs () < 8 && (budget - preview_budget).abs () < 8) {
                return;
            }
            var width = allocation.width;
            Idle.add (() => { rescale_preview (width); return false; });
        });

        preview_note = new Gtk.Label (null);
        preview_note.xalign = 0.5f;
        preview_note.get_style_context ().add_class ("dim");
        box.pack_start (preview_note, false, false, 0);
        show_placeholder ();
        return box;
    }

    private void show_placeholder (string note = "No picture yet") {
        preview = null;
        preview_width = 0;
        preview_image.set_from_icon_name ("video-display-symbolic", Gtk.IconSize.DIALOG);
        preview_note.label = note;
    }

    public void set_preview (Gdk.Pixbuf? pixbuf) {
        if (pixbuf == null || pixbuf.width <= 0 || pixbuf.height <= 0) {
            show_placeholder ();
            return;
        }
        preview = pixbuf;
        preview_width = 0;
        preview_note.label = "";
        var width = preview_image.get_allocated_width ();
        rescale_preview (width > 1 ? width : PREVIEW_WIDTH);
    }

    /* The tallest the picture may be and still fit the visible page,
     * measured against the scroller's own height -- the content's is free
     * to grow, which is the runaway this stops. */
    private int height_budget () {
        var visible = get_allocated_height ();
        if (visible <= 1) {
            return 0;
        }
        var chrome = 2 * (int) outer.border_width;
        if (preview_note.visible) {
            int min, natural;
            preview_note.get_preferred_height (out min, out natural);
            chrome += natural + preview_box.spacing;
        }
        return int.max (PreviewHolder.MIN_HEIGHT, visible - chrome);
    }

    private void rescale_preview (int width) {
        if (preview == null || width < 16) {
            return;
        }
        preview_width = width;
        var budget = preview_budget = height_budget ();
        var height = int.max (1, (int) (preview.height * (double) width / preview.width));
        if (budget > 0 && height > budget) {
            // Fit the height and let the picture be narrower than the column.
            height = budget;
            width = int.max (16, (int) (preview.width * (double) height / preview.height));
        }
        preview_image.set_from_pixbuf (preview.scale_simple (width, height, Gdk.InterpType.BILINEAR));
    }

    // -- the buttons under the heading -------------------------------------

    /* One button: open the console, or turn the guest on to get one. */
    private void update_buttons (Guest? shown) {
        settings_button.sensitive = shown != null;
        if (shown == null) {
            power_action_name = null;
            console_button.sensitive = false;
            set_button ("Open Console", "video-display-symbolic");
            return;
        }
        if (shown.has_console && !shown.template) {
            power_action_name = null;
            console_button.sensitive = true;
            set_button ("Open Console", "video-display-symbolic");
            return;
        }
        var action = Actions.start_action_for (shown);
        var applies = shown.status in action.states && shown.kind in action.kinds;
        power_action_name = applies ? action.name : null;
        console_button.sensitive = applies && !shown.template;
        set_button (action.name == "resume" ? "Resume" : "Power on", "media-playback-start-symbolic", true);
    }

    private void set_button (string label, string icon_name, bool green = false) {
        var image = new Gtk.Image.from_icon_name (icon_name, Gtk.IconSize.BUTTON);
        if (green) {
            image.get_style_context ().add_class ("status-running");
        }
        console_button.image = image;
        console_button.label = label;
    }

    // -- what the guest is configured as -----------------------------------

    /* Live usage while running, the configured size when not: a powered-off
     * guest still has a processor count. */
    private string processors_text (Guest shown) {
        if (shown.running) {
            return shown.cpu_text ();
        }
        var cores = shown.config.get_int ("cores");
        var sockets = shown.config.get_int ("sockets", 1);
        if (sockets <= 0) {
            sockets = 1;
        }
        var total = cores * sockets;
        if (total == 0) {
            total = shown.maxcpu;
        }
        if (total == 0) {
            return "-";
        }
        if (cores > 0 && sockets > 1) {
            return "%lld vCPU (%lld sockets x %lld cores)".printf (total, sockets, cores);
        }
        return "%lld vCPU".printf (total);
    }

    /* What the agent says, or what the guest is set up as. */
    private string os_text (Guest shown, string pretty = "") {
        if (pretty != "") {
            return pretty;
        }
        var configured = os_type_name (shown.config.get_str ("ostype"));
        return configured != "" ? "%s  (configured)".printf (configured) : "-";
    }

    /* One description per NIC, in slot order, under IP address. */
    private void set_networks (Guest shown) {
        foreach (var widget in net_widgets) {
            details_grid.remove (widget);
        }
        net_widgets = {};
        var slots = Devices.nic_slots (shown.config);
        for (int offset = 0; offset < slots.length; offset++) {
            var slot = slots[offset];
            var pairs = Devices.parse_pairs (shown.config.get_str (slot));
            string model, mac;
            Devices.nic_model (pairs, out model, out mac);
            var bridge = Devices.get_pair (pairs, "bridge", "");
            var tag = Devices.get_pair (pairs, "tag", "");
            var text = model != "" ? model : "nic";
            if (bridge != "") {
                text += " on %s".printf (bridge);
            }
            if (tag != "") {
                text += ", VLAN %s".printf (tag);
            }
            if (mac != "") {
                text += "  (%s)".printf (mac);
            }
            if (Devices.get_pair (pairs, "link_down", "") == "1") {
                text += "  [disconnected]";
            }
            var row = FIELD_KEYS.length + offset;
            var name = new Gtk.Label (slots.length == 1 ? "Network device" : "Network device (%s)".printf (slot));
            name.xalign = 0;
            name.get_style_context ().add_class ("summary-key");
            var value = new Gtk.Label (text);
            value.xalign = 0;
            value.get_style_context ().add_class ("summary-value");
            value.selectable = true;
            value.wrap = true;
            details_grid.attach (name, 0, row, 1, 1);
            details_grid.attach (value, 1, row, 1, 1);
            net_widgets += name;
            net_widgets += value;
        }
        details_grid.show_all ();
    }

    // -- population --------------------------------------------------------

    public void clear () {
        guest = null;
        detailed_key = null;
        detail_generation++;
        title.set_markup ("<b>No guest selected</b>");
        set_status_icon (null);
        subtitle.label = "Select a guest in the sidebar.";
        values.foreach ((key, value) => value.label = "-");
        update_buttons (null);
        show_placeholder ();
        notes_key = null;
        notes_dirty = false;
        notes_view.sensitive = false;
        notes_buffer.text = "";
    }

    /* Re-entered on every poll. Only a genuine change of guest invalidates
     * an in-flight detail fetch. */
    public void show_guest (Guest shown, ProxmoxApi? api = null) {
        var changed = detailed_key != shown.key;
        guest = shown;
        if (changed) {
            detail_generation++;
        }
        var generation = detail_generation;

        title.set_markup ("<b>%s</b>".printf (Markup.escape_text (shown.name)));
        set_status_icon (shown);
        subtitle.label = "%s %lld on %s".printf (shown.is_container ? "Container" : "Virtual machine", shown.vmid,
                                                 shown.node);
        subtitle.tooltip_text = shown.uid != "" ? "Unique guest ID: %s".printf (shown.uid) : null;
        set_value ("status", shown.template ? "template" : shown.status);
        set_value ("cpu", processors_text (shown));
        set_value ("memory", shown.memory_detail_text ());
        set_value ("disk", shown.disk_text ());
        set_value ("uptime", shown.uptime_text ());
        set_value ("tags", shown.tags);

        update_buttons (shown);
        if (!shown.has_console && preview == null) {
            show_placeholder ("Guest is %s".printf (shown.status));
        }

        if (shown.is_container) {
            // A note is set only when opening a console actually fell back,
            // so it beats the prediction.
            set_value ("console", shown.console_note != "" ? "VNC  (%s)".printf (shown.console_note)
                                                           : "Serial (containers have no SPICE)");
            set_value ("display", "-");
            set_value ("agent", "-");
        } else if (!shown.config_loaded) {
            set_value ("console", "checking...");
            set_value ("display", "checking...");
        } else {
            describe_console (shown);
        }

        // The per-guest calls are not cheap, so only on a change of guest.
        if (!changed) {
            return;
        }
        set_value ("os", os_text (shown));
        set_value ("address", "-");
        set_networks (shown);
        if (api != null && !shown.is_container) {
            detailed_key = shown.key;
            load_details (shown, api, generation);
        }
    }

    /* Read the details again now: the settings dialog saving changes the
     * config out from under an open summary. */
    public void reload_guest (Guest? shown = null, ProxmoxApi? api = null) {
        var target = shown ?? guest;
        if (target == null) {
            return;
        }
        detailed_key = null;
        show_guest (target, api);
    }

    private void set_status_icon (Guest? shown) {
        var pixbuf = shown != null ? Icons.guest_icon (shown, Theme.current_dark (), HEADING_ICON) : null;
        if (pixbuf == null) {
            status_icon.clear ();
        } else {
            status_icon.set_from_pixbuf (pixbuf);
        }
    }

    private void set_value (string key, string? text) {
        var widget = values.lookup (key);
        if (widget != null) {
            widget.label = text != null && text != "" ? text : "-";
        }
    }

    private void describe_console (Guest shown) {
        string text;
        if (shown.spice_capable == Tristate.YES) {
            text = "SPICE";
        } else if (shown.spice_capable == Tristate.UNKNOWN) {
            text = "SPICE (unrecognised display type)";
        } else {
            text = "VNC (no SPICE display)";
        }
        if (shown.console_note != "") {
            text = "VNC  (%s)".printf (shown.console_note);
        }
        set_value ("console", text);
        set_value ("display", shown.display != "" ? shown.display : "std (default)");
        var audio = shown.config.get_str ("audio0");
        if (audio_is_spice (audio)) {
            set_value ("audio", audio);
        } else if (audio != "") {
            set_value ("audio", "%s  (not routed over SPICE)".printf (audio));
        } else {
            set_value ("audio", "none configured");
        }
    }

    // -- lazy detail -------------------------------------------------------

    private void load_details (Guest shown, ProxmoxApi api, uint generation) {
        var node = shown.node;
        var vmid = shown.vmid;
        var kind = shown.kind;
        var running = shown.running;
        new Thread<bool> ("summary-%lld".printf (vmid), () => {
            JsonValue? config = null;
            JsonValue? osinfo = null;
            var address = "";
            try {
                config = api.guest_config (node, vmid, kind);
            } catch (ApiError e) {
            }
            if (running) {
                osinfo = api.guest_agent_info (node, vmid);
                address = first_address (api.guest_interfaces (node, vmid));
            }
            Idle.add (() => {
                apply_details (shown, generation, config, osinfo, address);
                return false;
            });
            return true;
        });
    }

    /* The first non-loopback IPv4 the guest agent reports. */
    public static string first_address (JsonValue[] interfaces) {
        foreach (var iface in interfaces) {
            if (iface.get_str ("name").has_prefix ("lo")) {
                continue;
            }
            foreach (var address in iface.get_array ("ip-addresses").items ()) {
                if (address.get_str ("ip-address-type") != "ipv4") {
                    continue;
                }
                var value = address.get_str ("ip-address");
                if (value != "" && !value.has_prefix ("127.")) {
                    return value;
                }
            }
        }
        return "";
    }

    private void apply_details (Guest shown, uint generation, JsonValue? config, JsonValue? osinfo,
                                string address) {
        // Keys, not identity, so a rebuilt Guest still counts.
        if (generation != detail_generation || guest == null || guest.key != shown.key) {
            return;
        }
        if (config == null || !config.is_object || config.length == 0) {
            // Let the next poll try again rather than sit on "checking...".
            detailed_key = null;
            set_value ("console", "unknown (config unreadable)");
            set_value ("display", "unknown");
            return;
        }
        shown.config = config;
        shown.display = config.get_str ("vga");
        shown.spice_capable = vga_is_spice (shown.display);
        shown.config_loaded = true;
        describe_console (shown);
        set_value ("cpu", processors_text (shown));
        set_networks (shown);

        if (osinfo != null && osinfo.is_object) {
            var result = osinfo.has ("result") ? osinfo.get_object ("result") : osinfo;
            var pretty = result.get_str ("pretty-name");
            if (pretty == "") {
                pretty = result.get_str ("name");
            }
            set_value ("os", os_text (shown, pretty));
            set_value ("agent", "running");
        } else if (shown.running && config.get ("agent") != null && config.get ("agent").truthy ()) {
            set_value ("os", os_text (shown));
            set_value ("agent", "enabled, not responding");
        } else {
            set_value ("os", os_text (shown));
            set_value ("agent", shown.running ? "not enabled" : "-");
        }
        set_value ("address", address != "" ? address : "-");
    }
}

}
