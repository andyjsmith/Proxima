/* One guest, one tab, two views.
 *
 * A tab belongs to a guest rather than to a console: it holds the console
 * and a summary, and flips between them. That is what lets a tab survive
 * the guest powering off. A node's tab is the same arrangement -- summary
 * and shell -- so the stack machinery is shared in ViewTab. */

namespace Proxima {

namespace TabView {
    public const string CONSOLE = "console";
    public const string SUMMARY = "summary";
}

public class ViewTab : Gtk.Box {
    private Gtk.Stack sides = new Gtk.Stack ();
    // What the page is about. Both exist on both kinds of tab, so nothing
    // has to ask which kind it holds before reading one.
    public string? guest_key = null;
    public string? node_key = null;

    public Gtk.Widget summary;
    public ConsoleView? console = null;
    // The console side is a permanent child, and consoles are swapped inside
    // it. Swapping stack children instead took the visible child away on
    // every swap, and a stack with none falls back to the summary -- a
    // crossfade out and back each time a console replaced its placeholder.
    private Gtk.Box console_side = new Gtk.Box (Gtk.Orientation.VERTICAL, 0);

    // Set when the view was chosen by hand. A power state change clears it:
    // the choice was about the guest as it was.
    public bool chosen = false;

    public ViewTab (Gtk.Widget summary, string initial = TabView.SUMMARY) {
        sides.hexpand = true;
        sides.vexpand = true;
        append (sides);
        sides.transition_type = Gtk.StackTransitionType.CROSSFADE;
        sides.transition_duration = 100;
        this.summary = summary;
        // The wanted side first: a stack shows the first child it is given.
        if (initial == TabView.CONSOLE) {
            sides.add_named (console_side, TabView.CONSOLE);
            sides.add_named (summary, TabView.SUMMARY);
        } else {
            sides.add_named (summary, TabView.SUMMARY);
            sides.add_named (console_side, TabView.CONSOLE);
        }
        sides.visible_child_name = initial;
    }

    public string view {
        owned get { return sides.visible_child_name ?? TabView.SUMMARY; }
    }

    public void show_view (string name, bool by_user = false) {
        var wanted = name;
        if (wanted == TabView.CONSOLE && console == null && view != TabView.CONSOLE) {
            // Nothing to show yet -- unless the tab is already on the console
            // side and its console is one line from being put in.
            wanted = TabView.SUMMARY;
        }
        if (by_user) {
            chosen = true;
        }
        if (view == wanted) {
            return;
        }
        if (wanted == TabView.SUMMARY) {
            leaving_console ();
        }
        sides.visible_child_name = wanted;
        if (wanted == TabView.CONSOLE) {
            focus_console ();
        }
    }

    protected virtual void leaving_console () {
    }

    public void toggle (bool by_user = true) {
        show_view (view == TabView.CONSOLE ? TabView.SUMMARY : TabView.CONSOLE, by_user);
    }

    /* Put a console in, replacing what was there. The view is untouched. */
    public ConsoleView? set_console (ConsoleView? next) {
        var old = console;
        if (old != null && old.get_parent () == console_side) {
            console_side.remove (old);
        }
        console = next;
        if (next != null) {
            Ui.pack (console_side, next, true);
        }
        return old;
    }

    /* Hand the console out -- to a pop-out window -- and keep the tab. */
    public ConsoleView? take_console () {
        var taken = console;
        if (taken != null && taken.get_parent () == console_side) {
            console_side.remove (taken);
        }
        console = null;
        // With the console gone there is genuinely nothing on that side.
        sides.visible_child_name = TabView.SUMMARY;
        return taken;
    }

    public void focus_console () {
        if (console != null) {
            console.grab_focus_display ();
        }
    }

    public void release_console () {
        if (console != null) {
            console.release_input ();
        }
    }
}

public class GuestTab : ViewTab {
    private int last_running = -1;

    public GuestTab (string key, GuestSummary summary, string initial = TabView.SUMMARY) {
        base (summary, initial);
        guest_key = key;
    }

    public GuestSummary guest_summary {
        get { return (GuestSummary) summary; }
    }

    /* Powering off shows the summary; coming back shows the console. A
     * power state change overrides a view picked for how it used to be.
     * has_console, not running: a guest stopped on an I/O error still has
     * its screen, and that is what the user needs to see. */
    public void follow_guest_state (Guest? guest) {
        if (guest == null) {
            return;
        }
        var running = guest.has_console && !guest.template ? 1 : 0;
        if (last_running >= 0 && last_running == running) {
            if (chosen) {
                return;
            }
        } else {
            chosen = false;
        }
        last_running = running;
        show_view (running == 1 ? TabView.CONSOLE : TabView.SUMMARY);
    }

    protected override void leaving_console () {
        // The last frame, so the summary has something better than a
        // placeholder to show.
        capture_preview ();
    }

    /* Best effort: a console never realised has no picture to give. */
    public Gdk.Texture? capture_preview () {
        if (console == null || !console.get_mapped () || console.is_placeholder) {
            return null;
        }
        var screen = console.picture ();
        if (screen != null) {
            guest_summary.set_preview (screen);
            return screen;
        }
        // A terminal has no picture but the one on screen.
        var width = console.get_width ();
        var height = console.get_height ();
        if (width < 16 || height < 16) {
            return null;
        }
        var snapshot = new Gtk.Snapshot ();
        new Gtk.WidgetPaintable (console).snapshot (snapshot, width, height);
        var node = snapshot.to_node ();
        var native = console.get_native ();
        var renderer = native != null ? native.get_renderer () : null;
        if (node == null || renderer == null) {
            return null;
        }
        var bounds = Graphene.Rect ();
        bounds.init (0, 0, width, height);
        var texture = renderer.render_texture (node, bounds);
        guest_summary.set_preview (texture);
        return texture;
    }
}

/* A node's summary and shell. A node coming back does not pull the shell
 * forward: the shell is not what a node's tab is for, and the session that
 * dropped when the node went is dead anyway. */
public class NodeTab : ViewTab {
    public NodeTab (string key, Gtk.Widget summary, string initial = TabView.SUMMARY) {
        base (summary, initial);
        node_key = key;
    }

    public void follow_node_state (Node? node) {
        if (node == null || node.online) {
            return;
        }
        if (view == TabView.CONSOLE) {
            show_view (TabView.SUMMARY);
        }
    }
}

public ConsoleView? console_of (Gtk.Widget? page) {
    if (page is ViewTab) {
        return ((ViewTab) page).console;
    }
    return page as ConsoleView;
}

public ViewTab? tab_of (Gtk.Widget? page) {
    return page as ViewTab;
}

}
