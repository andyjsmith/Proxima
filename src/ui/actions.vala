/* Guest power actions, shared by the toolbar, the menu bar and the sidebar
 * context menu. Actions that do not apply to the
 * selected guest are disabled rather than hidden. */

namespace Proxima.Actions {

public class Action : Object {
    public string name { get; construct; }
    public string label { get; construct; }
    public string icon { get; construct; }
    public string tooltip { get; construct; }
    public string? confirm { get; construct; }
    public string[] states;
    public string[] kinds;

    public Action (string name, string label, string icon, string tooltip, string? confirm,
                   string[] states, string[] kinds) {
        Object (name: name, label: label, icon: icon, tooltip: tooltip, confirm: confirm);
        this.states = states;
        this.kinds = kinds;
    }
}

/* "io-error" is a guest QEMU stopped because its storage failed: its
 * process is still up, so everything that acts on a live guest applies,
 * except start and resume. "prelaunch" is QEMU up with its vCPUs never yet
 * released; resume is what sets it running. A suspended guest is resumed
 * with start: resume is for one paused in memory. */
private Action[]? all = null;

public unowned Action[] power_actions () {
    if (all == null) {
        all = {
            new Action ("start", "Start", "media-playback-start-symbolic", "Start", null,
                        { "stopped", "suspended" }, { "qemu", "lxc" }),
            new Action ("shutdown", "Shutdown", "system-shutdown-symbolic", "Shutdown", "Shut down {name}?",
                        { "running", "paused", "prelaunch", "io-error" }, { "qemu", "lxc" }),
            new Action ("stop", "Stop", "media-playback-stop-symbolic", "Stop",
                        "Stop {name}? The guest OS will not shut down cleanly.",
                        { "running", "paused", "suspended", "prelaunch", "io-error" }, { "qemu", "lxc" }),
            new Action ("reset", "Reset", "view-refresh-symbolic", "Reset",
                        "Reset {name}? The guest OS will not shut down cleanly.",
                        { "running", "prelaunch", "io-error" }, { "qemu" }),
            new Action ("reboot", "Reboot", "system-reboot-symbolic", "ACPI reboot", null,
                        { "running", "prelaunch", "io-error" }, { "qemu", "lxc" }),
            new Action ("suspend", "Suspend", "media-playback-pause-symbolic", "Pause",
                        "Pause {name}? The guest stops running until it is resumed.",
                        { "running", "prelaunch", "io-error" }, { "qemu", "lxc" }),
            new Action ("resume", "Resume", "media-playback-start-symbolic", "Resume", null,
                        { "paused", "prelaunch" }, { "qemu", "lxc" }),
        };
    }
    return all;
}

/* On the toolbar, in order. "start" is the combined Start/Resume control. */
public const string[] TOOLBAR_ACTIONS = { "start", "shutdown", "stop", "reset", "suspend" };

public Action? by_name (string name) {
    foreach (var action in power_actions ()) {
        if (action.name == name) {
            return action;
        }
    }
    return null;
}

/* Shown over a console while an action is still taking effect. */
public string? in_progress (string name) {
    switch (name) {
    case "start": return "Starting";
    case "shutdown": return "Shutting down";
    case "stop": return "Stopping";
    case "reset": return "Resetting";
    case "reboot": return "Rebooting";
    case "suspend": return "Suspending";
    case "resume": return "Resuming";
    default: return null;
    }
}

/* Takes effect the moment Proxmox accepts it: the guest is back at its
 * firmware splash before a "Resetting..." panel could be drawn. */
public bool is_instant (string name) {
    return name == "reset";
}

/* The status an action is trying to reach, where there is one. reboot and
 * reset end where they began, so they have none. */
public string? expected_status (string name) {
    switch (name) {
    case "start":
    case "resume":
        return "running";
    case "shutdown":
    case "stop":
        return "stopped";
    case "suspend":
        return "paused";
    default:
        return null;
    }
}

public bool resumable (string status) {
    return status == "paused" || status == "prelaunch";
}

/* Start and Resume never apply at the same time, so they share a button
 * that relabels itself. */
public Action start_action_for (Guest? guest) {
    return by_name (guest != null && resumable (guest.status) ? "resume" : "start");
}

public Action[] visible_actions (Guest? guest) {
    Action[] result = {};
    foreach (var action in power_actions ()) {
        if (action.name == "resume") {
            continue;
        }
        result += action.name == "start" ? start_action_for (guest) : action;
    }
    return result;
}

public Action? resolve (string name, Guest? guest) {
    return name == "start" ? start_action_for (guest) : by_name (name);
}

public bool enabled_for (Action? action, Guest? guest) {
    if (action == null || guest == null || guest.template) {
        return false;
    }
    if (!(guest.kind in action.kinds)) {
        return false;
    }
    if (guest.@lock != "") {
        return false;  // a task is already running on it
    }
    return guest.status in action.states;
}

/* Which actions can be told not to ask, and the setting that says so. */
public string? confirm_setting (string name) {
    switch (name) {
    case "stop": return "confirm_stop";
    case "shutdown": return "confirm_shutdown";
    case "reset": return "confirm_reset";
    case "suspend": return "confirm_pause";
    default: return null;
    }
}

public bool confirms (string name, Config? config) {
    var key = confirm_setting (name);
    if (key == null || config == null) {
        return true;
    }
    var stored = config.get (key);
    if (stored == null || stored.kind == JsonKind.NULL) {
        return key != "confirm_pause";
    }
    return stored.truthy ();
}

public string? confirmation_text (Action action, Guest guest, Config? config) {
    if (action.confirm == null || !confirms (action.name, config)) {
        return null;
    }
    return action.confirm.replace ("{name}", guest.label);
}

}
