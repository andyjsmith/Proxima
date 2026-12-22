---
id: development
title: Developer documentation
sidebar_label: Developer documentation
---

# Developer documentation

Building Proxima, running it from source, the test suite, how packages are
made, and the design decisions that are not guessable from the code.

Proxima is written in Vala on GTK 4, spice-client-glib (the half of
spice-gtk with no GTK in it) and GStreamer, and built with
meson. Versions before 2.0 were Python; `settings.json`, saved passwords and
the metadata block in guest notes are still read and written exactly as 1.x
wrote them, so an upgrade keeps every connection and preference.

## Layout

```
src/
  core/       settings, logs, saved secrets, bundle fixups, update check
  api/        the Proxmox REST client, models, certificate pinning, the
              metadata stored in guest notes, guest config building
  console/    the RFB (VNC) client, websocket, VT emulator, termproxy
  ui/         main window, sidebar, tabs, dialogs, consoles, full screen
  vapi/       bindings for the few C helpers, libslipstream and the build config
  main.vala   the entry point
tests/        GLib logic tests of everything under core, api and console
packaging/    bundle scripts, installer script, icons, plugin list
tools/        the UsbDk fetch for the Windows installer
```

## Building and running from source

```
meson setup build/debug            add -Dspice=enabled to insist on SPICE
meson compile -C build/debug
./build/debug/proxima              normal start
./build/debug/proxima --diagnose   report the GTK, GStreamer and SPICE stack
./build/debug/proxima --debug      log everything, including GLib's own
./build/debug/proxima --logs       print the log directory and exit
./build/debug/proxima --fontconfig force the FreeType font backend
```

Slipstream consoles are built when `slipstream.h` and `libslipstream` are found,
and left out otherwise; `-Dslipstream=enabled` insists. They come from
[Slipstream's releases](https://github.com/andyjsmith/slipstream/releases) or its
`crates/capi`. For a copy that is not installed, set `CPATH` and `LIBRARY_PATH`
while building and `LD_LIBRARY_PATH` while running. The library is
GPL-2.0-or-later, which a build that includes it has to follow as a whole. No
released package does so far.

Point `PROXIMA_CONFIG_DIR` at a scratch directory to keep a test run away from
your real connections, and `PROXIMA_LOG_DIR` to keep its logs apart too.

| | Packages |
| --- | --- |
| Debian/Ubuntu | `apt install build-essential valac meson ninja-build pkg-config libgtk-4-dev libspice-client-glib-2.0-dev libgstreamer1.0-dev gstreamer1.0-plugins-good gstreamer1.0-plugins-bad glib-networking librsvg2-common` |
| Windows (MSYS2 UCRT64) | `pacman -S mingw-w64-ucrt-x86_64-{gcc,vala,meson,ninja,pkgconf,gtk4,spice-gtk,gst-plugins-good,gst-plugins-bad,openh264,glib-networking,adwaita-icon-theme}` |
| macOS (Homebrew) | `brew install meson vala pkgconf gtk4 spice-gtk glib-networking adwaita-icon-theme hicolor-icon-theme librsvg` |

GTK 4.14 or later is needed, which is Ubuntu 24.04, Debian 13 or newer.

On Windows build from an MSYS2 UCRT64 shell, or with `C:\msys64\ucrt64\bin`
first on `PATH`. MSYS2's spice-gtk pkg-config file names an introspection
package that is not installed by default; `meson.build` finds the libraries
directly when that happens.

On macOS `adwaita-icon-theme` and `librsvg` do not arrive for free the way
apt's dependency chain brings them. Without the theme, toolbar and menu
buttons come up blank, and without librsvg's gdk-pixbuf loader nothing can
read the SVGs the symbolic icons are drawn from.

A source checkout never checks for updates.

## Tests

```
meson test -C build/debug                  everything, a few seconds
meson test -C build/debug client           one suite
meson test -C build/debug --print-errorlogs
```

The tests cover everything below the UI: the JSON reader and writer (which
must reproduce 1.x's `settings.json` byte for byte), settings, secrets, the
API client against a local HTTPS server, models, notes metadata, device and
guest config strings, DES, RFB, the VT emulator, the websocket and termproxy
clients, the update check and the bundle fixups. None of them opens a window,
so they leave the screen and mouse alone. The UI itself is checked by running
it.

## Icons

Button and menu icons are not shipped with Proxima. They are freedesktop icon
names, `media-playback-start-symbolic` and the like, looked up in whatever icon
theme is live, which is Adwaita. That is why a packaged build carries
`share/icons/Adwaita`. Without it the buttons come up blank.

```
gtk4-icon-browser        MSYS2: mingw-w64-ucrt-x86_64-gtk4
                         Debian: apt install gtk-4-examples
```

Prefer the `-symbolic` variants. They recolour to match the theme, which is
what the toolbar and status bar rely on.

The application icon is `packaging/proxima.png`, compiled into the program as
a resource. `packaging/proxima.ico` is what Windows uses for the executable,
the installer and the taskbar; rebuild it from the PNG with any icon tool
(ImageMagick: `magick proxima.png -define icon:auto-resize=256,64,48,32,16
proxima.ico`).

## CI

| Workflow | |
| --- | --- |
| `ci.yml` | Builds and runs the tests on Linux, and shellchecks the packaging scripts. |
| `build.yml` | Standalone builds for all three platforms, on every push that touches more than documentation. Download them from the run's page under **Artifacts**. Kept for 14 days. A `build-please` label on a pull request builds it too. |
| `release.yml` | Everything under Releasing. |

## Releasing

A release is cut from a tag, so every artifact traces back to one commit. The
version lives in `VERSION`, which meson compiles into the app.

```
echo 0.2.0 > VERSION
git commit -am "release: v0.2.0"
git tag -a v0.2.0 -m "Proxima 0.2.0"
git push origin main --follow-tags
```

The workflow refuses to publish a tag whose version does not match `VERSION`.
A version with a suffix such as `0.2.0-rc1` is published as a pre-release.
`workflow_dispatch` rebuilds an existing tag and re-uploads the files, for when
a build fails for reasons unrelated to the code.

Pushing the tag builds all three platforms and publishes the installer, zip,
Linux tarball, AppImage, deb, rpm, the macOS disk image and `SHA256SUMS`.

### Trying a package without releasing one

Run the release workflow by hand from **Actions > Release > Run workflow** and
leave the tag box empty. Everything is built and packaged from the branch you
picked and uploaded as a `release-<version>` workflow artifact. Nothing is
published and no tag is touched.

The version on those files comes from `VERSION`, which on a branch is whatever
the last release left behind. They are for testing, not for handing out.

## What is in a package

Everything. No package asks the user to install GTK, spice-gtk or GStreamer.
All three platforms are built from the same sources and gathered into one folder by a
script per platform:

| | Script | Libraries | Found by |
| --- | --- | --- | --- |
| Windows | `packaging/bundle-windows.sh` | DLLs beside `proxima.exe` | Windows' own search order |
| Linux | `packaging/bundle-linux.sh` | `lib/` beside `proxima` | `RUNPATH` of `$ORIGIN/lib`, set with `patchelf` |
| macOS | `packaging/bundle-macos.sh` | `Proxima.app/Contents/Resources/lib` | every load command rewritten to `@rpath`, then signed again ad hoc |

Each script walks the import tables of the executable and of every plugin and
module it copies (`objdump -p`, `ldd`, `otool -L`), so the codecs behind the
GStreamer plugins come along exactly as GTK does. Linux leaves out what has to
come from the host: glibc, the X11, Wayland and GL stack, fontconfig, ALSA and
PulseAudio, the list `bundle-linux.sh` spells out. Build it on the oldest
distribution it should run on; CI uses Ubuntu 24.04, the oldest
with GTK 4.14.

GTK loads most of itself at run time from directories compiled into it on the
build machine. `src/core/bundle.vala` points it at the bundle's own instead,
before GTK or GStreamer start: pixbuf loaders, GIO modules (TLS), GSettings
schemas, icon themes, GStreamer's plugins and scanner, and on Windows and
macOS fontconfig's configuration. A bundle is recognised by the
`proxima-bundle` marker file the scripts write into its root, so a build tree
is never mistaken for one.

The pixbuf loaders' cache names files by absolute path. The scripts write it
with an `@BUNDLE_ROOT@` token, and `bundle.vala` writes the real path into a
copy in the config directory.
The GStreamer registry goes there too. Nothing writes to `Program Files` or
`/opt`, so a registry inside the bundle would mean rescanning every plugin on
every start.

The macOS `.dmg` is made by the macOS build job with `hdiutil`, which exists
only on a Mac, and is handed to the release job already built. It is an LZFSE
compressed HFS+ image holding `Proxima.app` and an `/Applications` symlink,
with no window styling. The release job only renames it, so the version comes
from `VERSION` like every other artifact.

`packaging/gst-plugins.txt` is the list of GStreamer plugins a build carries.
Shipping every plugin costs about 200 MB, nearly all of it encoders a client
never uses.

The Windows installer can also carry the UsbDk driver. `tools/fetch-usbdk.sh`
downloads the latest x64 MSI at package time and the release workflow passes it
to `makensis` as `-DUSBDK=...`. Without that define the installer compiles as
before and simply does not offer the driver.

## Building one locally

Windows, from an MSYS2 UCRT64 shell (or with `C:\msys64\ucrt64\bin` first on
`PATH`), with the packages the Windows job in `build.yml` installs:

```sh
bash packaging/bundle-windows.sh build/dist/proxima
./build/dist/proxima/proxima.exe --diagnose
```

Linux, with the packages the Linux job installs and meson 1.0 or later:

```sh
bash packaging/bundle-linux.sh build/dist/proxima
./build/dist/proxima/proxima --diagnose
```

macOS, with the Homebrew packages the macOS job installs. The script needs
Homebrew's bash; the one macOS ships is too old:

```sh
bash packaging/bundle-macos.sh build/dist
./build/dist/Proxima.app/Contents/MacOS/proxima --diagnose
```

All three build into `build/release` first. Delete that directory to start
from a clean configuration.

Check `--diagnose` output before trusting a local bundle. `[MISSING]` on any
required line, or `SPICE session usable: False`, is the same failure CI would
have caught. Run it with `PATH` cut down to the system's own directories to be
sure the bundle is not borrowing from the build machine.

H.264 is the codec worth checking on macOS. Homebrew ships no `openh264` plugin
at all, only `gst-libav` (left out for its licence and its size) and the x264
encoder, so the bundle's only H.264 decoder is `vtdec` from `applemedia`. That
is why **software decoding only** demotes `vtdec_hw` and leaves `vtdec` alone.
Demoting both would leave the setting with no H.264 at all rather than with a
slower path.

# Design notes

Things that are not guessable from the code, learned the hard way.

## Nothing reparents a live console

A `SpiceDisplay` moved between toplevels has its `GdkWindow` destroyed and
rebuilt underneath a running connection. So full screen hides the window's
chrome rather than moving the console into a new window, and the extra monitors
get display widgets built for the occasion and thrown away afterwards. The
tab's own head keeps the widget it has had since it connected.

`DisplayHolder` exists for a related reason: `SpiceDisplay` reports the guest
resolution as its natural size, which packed into a box makes a feedback loop
that ends with the guest out of video memory.

## Multi monitor SPICE

**A head is asked for, not waited for.** A guest does not offer a second
display until a client says it wants one, so counting the display channels that
have turned up answers "one" for a guest that would happily give you four.
Proxima says what virt-viewer's Displays menu says, that display N is enabled,
and the guest's driver makes the head.

**It is asked for twice.** Going full screen resizes the first head, and the
config spice-glib sends for that resize is built from the displays it knows
about, which does not include a head asked for and not yet created, so on some
guests the first request is dropped. That was "it works if I go full screen
twice". Asking only after the resize is not the answer either, because other
guests make the head on the first ask and lose it when the ask is delayed. So
every window opens at once and any head the guest has not produced by the time
the resize lands is asked for again: off, on, and a new widget, three attempts,
then the window says what it knows. The retry rebuilds the widget rather than
re-enabling the head, because a head's size is reported by its widget and only
when the widget is allocated.

**Where the heads go is the guest's business.** It arranges the displays it has
been given, and it is good at it. A client that sends positions as well argues
with it continuously: every position provokes a resize and every resize changes
the numbers the next position would be computed from. On a guest with two QXL
devices it is worse than useless, because the agent matches monitor-config
entries to devices in the guest's own enumeration order, which need not match
the display channels. Proxima sends no positions and no sizes. Each head's
widget reports its own size through `resize-guest`.

**A head's number is its display id.** The head list stays in channel order and
is never rearranged to put the tab's own head first, because the index into it
is the number spice-glib and the guest's agent both use. The tab attaches to
whichever display channel turns up first, and on a two device guest that can be
channel 1. `set_head_enabled` refuses to touch the head the tab is showing,
whatever number it turns out to be.

Heads are handed back on the way out. A desktop left with a monitor it cannot
see can save that layout and come back to it after a reboot with its session on
a screen that is not there.

## Keyboard grabs

spice-gtk's own display widget exists only for GTK 3, so Proxima has its own:
`src/ui/guest_view.vala` draws the screen and turns keys and pointer motion
into what a guest expects, and `src/ui/spice_display.vala` connects that to
the SPICE channels. VNC uses the same keyboard handling.

The console grabs the keyboard while it has focus, and on Windows that
grab is a low level hook that keeps taking keys after another window is
focused. So the grab is tied to two things together: the pointer being over the
console, and one of this console's windows being active. Without the second,
hovering the console of a background window swallows what you are typing into
your browser.

The same focus behaviour is why the active pane follows clicks rather than
focus. The console takes focus when the pointer merely crosses it, so a window
that followed focus changed which guest the toolbar acted on as the pointer
passed over a pane on the way to a button.

## Two polling speeds, not a timer per action

The inventory poll picks between an idle cadence and a faster one while
something this window asked for has not been reported yet. That replaced a
fixed 2s interval with a second once a second timer laid over it after every
action, which meant an idle window talking to the server thirty times a minute
and an action answered by both timers at once.

## Terminals and framebuffers are ours

`src/console/vt.vala` is the terminal emulator and `src/console/rfb.vala`
the VNC client, for the same reason `src/ui/graphs.vala` draws with cairo
rather than pulling in a charting library: nothing new to install, on either
platform. VTE is the obvious answer on Linux and does not exist on Windows,
since MSYS2 ships no `vte3` for any mingw target.

## SPICE connection parameters

The dict from `POST /nodes/<node>/qemu/<vmid>/spiceproxy` has quirks worth
restating, because none of them are guessable.

- `host` is not a hostname. Proxmox puts an opaque proxy ticket there and the
  real network target is `proxy`. spice-glib passes host through to the proxy
  verbatim.
- `host-subject` means certificate validation should check the subject, not the
  hostname. The hostname is that ticket string and will never match.
- The ticket in `password` is short lived, so connect promptly.

## Metadata in guest notes

Proxmox has no per guest storage for third party settings, so folders and the
server side per guest settings live in a delimited block inside the guest's
description. `src/api/notes.vala` owns the format. Three rules keep it from
destroying somebody's notes: the block is found wherever it happens to be,
writing replaces it in place, and a malformed block is treated as absent rather
than reinterpreted.

Values equal to the default are dropped on save, so a guest nobody has
configured never grows a block at all.

## The header bar is removable on purpose

The in application titlebar is a trial feature behind `use_header_bar`, and
every change made for it is listed in the repository so it can be taken out
cleanly. It reads its setting once at startup because GTK decides between
client side and server side decorations when a window is created and does not
revisit it.
