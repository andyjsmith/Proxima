# Proxima: Vala on GTK 4, spice-client-glib and GStreamer.
#
#   meson setup build/debug
#   meson compile -C build/debug
#   meson test -C build/debug  # logic only: no window opens
#
# On Windows run those from an MSYS2 UCRT64 shell, or with
# C:\msys64\ucrt64\bin first on PATH.

project(
  'proxima',
  ['vala', 'c'],
  # One place for the version: the release workflow checks the tag against
  # this file too.
  version: files('VERSION'),
  license: 'MIT',
  meson_version: '>= 1.0',
  default_options: ['warning_level=1', 'buildtype=debugoptimized'],
)

cc = meson.get_compiler('c')
is_windows = host_machine.system() == 'windows'

glib = dependency('glib-2.0', version: '>= 2.72')
gobject = dependency('gobject-2.0')
gio = dependency('gio-2.0')
gtk = dependency('gtk4', version: '>= 4.14')

# Vala's generated C is noisy under -Wall, and none of that noise is ours.
add_project_arguments(
  '-w',
  '-DG_LOG_DOMAIN="Proxima"',
  '-DPROXIMA_VERSION="@0@"'.format(meson.project_version()),
  language: 'c',
)
add_project_arguments(
  '--vapidir', meson.current_source_dir() / 'src' / 'vapi',
  '--pkg', 'build-config',
  '--pkg', 'threads',
  language: 'vala',
)
if is_windows
  add_project_arguments('--define=WINDOWS', language: 'vala')
endif

# The maths library is separate on Linux, and the core rounds sizes.
platform_deps = [cc.find_library('m', required: false)]
if is_windows
  # DPAPI, for saved passwords. Part of Windows itself.
  platform_deps += cc.find_library('crypt32')
endif

# Everything below the UI: settings, logging, the API client, the protocols.
# Built once as a static library so the tests link exactly what ships.
core_sources = files(
  'src/core/json.vala',
  'src/core/config.vala',
  'src/core/logs.vala',
  'src/core/secrets.vala',
  'src/core/secrets_platform.c',
  'src/core/bundle.vala',
  'src/api/errors.vala',
  'src/api/certs.vala',
  'src/api/http.vala',
  'src/api/models.vala',
  'src/api/client.vala',
  'src/api/connection.vala',
  'src/api/notes.vala',
  'src/api/devices.vala',
  'src/api/guests.vala',
  'src/api/options.vala',
  'src/core/update.vala',
  'src/console/stream.vala',
  'src/console/websocket.vala',
  'src/console/des.vala',
  'src/console/rfb.vala',
  'src/console/keys.vala',
  'src/console/vtkeys.vala',
  'src/console/scancodes.vala',
  'src/console/viewport.vala',
  'src/console/vt.vala',
  'src/console/termproxy.vala',
)

core = static_library(
  'proxima-core',
  core_sources,
  dependencies: [glib, gobject, gio, platform_deps],
  vala_header: 'proxima-core.h',
  vala_vapi: 'proxima-core.vapi',
)
core_dep = declare_dependency(
  link_with: core,
  dependencies: [glib, gobject, gio, platform_deps],
  include_directories: include_directories('.'),
)

gnome = import('gnome')
pangocairo = dependency('pangocairo')
cairo = dependency('cairo')

ui_deps = [gtk, pangocairo, cairo]
ui_vala_args = ['--pkg', 'platform', '--pkg', 'input_platform']

# SPICE, the console every VM with a QXL or VirtIO-GPU display opens on: the
# half of spice-gtk that has no GTK in it. Optional only so a machine without
# it can still build the rest: VMs then open on VNC.
spice = dependency('spice-client-glib-2.0', version: '>= 0.38', required: false)
if not spice.found() and not get_option('spice').disabled()
  # MSYS2's spice-client-glib-2.0.pc lists gobject-introspection-1.0 in
  # Requires.private, a file only the introspection *devel* package installs,
  # so pkg-config refuses even though nothing here needs it. The headers and
  # import libraries are all present: find them directly.
  pkgconfig = find_program('pkg-config', required: false)
  if pkgconfig.found()
    probe = run_command(pkgconfig, '--variable=includedir', 'spice-client-glib-2.0', check: false)
    spice_inc = probe.stdout().strip()
    spice_lib = cc.find_library('spice-client-glib-2.0', required: false)
    cacard_lib = cc.find_library('cacard', required: false)
    if probe.returncode() == 0 and spice_lib.found()
      spice = declare_dependency(
        dependencies: [spice_lib, cacard_lib],
        compile_args: [
          '-I' + spice_inc / 'spice-client-glib-2.0',
          '-I' + spice_inc / 'spice-1',
          # Smartcard reader names come from libcacard's own header.
          '-I' + spice_inc / 'cacard',
        ],
      )
      # A declared dependency carries no --pkg for valac.
      ui_vala_args += ['--pkg', 'spice-client-glib-2.0']
      message('spice-client-glib-2.0 found directly (pkg-config could not resolve it)')
    endif
  endif
  if not spice.found() and get_option('spice').enabled()
    error('spice-client-glib-2.0 was required and not found')
  endif
endif

if spice.found()
  ui_deps += spice
  ui_vala_args += ['--define=HAVE_SPICE', '--pkg', 'spice-frames']
  # Smartcard reader names come from libcacard, which spice-glib only links
  # privately: an executable calling it has to link it itself. Without it
  # (a spice-glib built with no smartcard support) readers go unnamed.
  cacard = dependency('libcacard', required: false)
  if not cacard.found()
    cacard = cc.find_library('cacard', required: false)
  endif
  if cacard.found() and cc.has_header('vreader.h', dependencies: [cacard, spice])
    ui_deps += cacard
    ui_vala_args += ['--define=HAVE_CACARD']
  endif
  # spice-glib decodes through GStreamer already; linked directly only so
  # --diagnose can say which decoders it will find.
  gst = dependency('gstreamer-1.0', required: false)
  if gst.found()
    ui_deps += gst
    ui_vala_args += ['--define=HAVE_GST']
  endif
endif
# Slipstream, for VMs whose node shares them that way.
slip = cc.find_library('slipstream', has_headers: 'slipstream.h', required: get_option('slipstream'))
if slip.found()
  ui_deps += slip
  ui_vala_args += ['--define=HAVE_SLIPSTREAM', '--pkg', 'slipstream']
endif
if is_windows
  # Dark titlebars, and ShellExecute for opening folders.
  ui_deps += [cc.find_library('dwmapi'), cc.find_library('shell32')]
endif
capture_sources = []
capture_args = []
capture_deps = []
if host_machine.system() == 'darwin'
  ui_vala_args += ['--define=DARWIN']
  # Holding the pointer in a console. Part of macOS itself.
  capture_deps += dependency('appleframeworks', modules: ['ApplicationServices'])
elif not is_windows
  # The same on Wayland and X11, with the libraries GTK itself is built on.
  # Whichever of the two this GTK has is what a console will need.
  gtk_wayland = dependency('gtk4-wayland', required: false)
  if gtk_wayland.found()
    scanner = find_program(
      dependency('wayland-scanner', native: true).get_variable('wayland_scanner'), native: true)
    protocols = dependency('wayland-protocols').get_variable('pkgdatadir')
    foreach name : ['pointer-constraints', 'relative-pointer']
      xml = protocols / 'unstable' / name / name + '-unstable-v1.xml'
      foreach kind, suffix : {'client-header': '-client-protocol.h', 'private-code': '-protocol.c'}
        capture_sources += custom_target(
          input: xml,
          output: name + '-unstable-v1' + suffix,
          command: [scanner, kind, '@INPUT@', '@OUTPUT@'],
        )
      endforeach
    endforeach
    capture_deps += [gtk_wayland, dependency('wayland-client')]
    capture_args += '-DHAVE_WAYLAND_CAPTURE'
  endif
  gtk_x11 = dependency('gtk4-x11', required: false)
  if gtk_x11.found()
    capture_deps += [gtk_x11, dependency('x11'), dependency('xfixes')]
    capture_args += '-DHAVE_X11_CAPTURE'
  endif
endif

# Apart from the Vala, which would want a binding for each of its libraries.
ui_deps += declare_dependency(
  link_with: static_library(
    'proxima-input',
    'src/ui/input_platform.c',
    capture_sources,
    c_args: capture_args,
    dependencies: [gtk, capture_deps],
  ),
)

# The window icon, compiled in so there is no file to go looking for.
ui_resources = gnome.compile_resources(
  'proxima-resources',
  'src/ui/proxima.gresource.xml',
  source_dir: 'src/ui',
  c_name: 'proxima_resources',
)

ui_sources = files(
  'src/ui/theme_platform.c',
  'src/ui/widgets.vala',
  'src/ui/dialog.vala',
  'src/ui/choice.vala',
  'src/ui/table.vala',
  'src/ui/guest_picture.vala',
  'src/ui/guest_view.vala',
  'src/ui/theme.vala',
  'src/ui/icons.vala',
  'src/ui/indicators.vala',
  'src/ui/actions.vala',
  'src/ui/toolbar.vala',
  'src/ui/sidebar_row.vala',
  'src/ui/sidebar.vala',
  'src/ui/login_dialog.vala',
  'src/ui/console_base.vala',
  'src/ui/guest_tab.vala',
  'src/ui/summary.vala',
  'src/ui/graphs.vala',
  'src/ui/node_summary.vala',
  'src/ui/task_feed.vala',
  'src/ui/snapshots.vala',
  'src/ui/forms.vala',
  'src/ui/clone.vala',
  'src/ui/create_vm.vala',
  'src/ui/create_ct.vala',
  'src/ui/storage_window.vala',
  'src/ui/storage_config.vala',
  'src/ui/guest_ops.vala',
  'src/ui/hardware.vala',
  'src/ui/guest_options.vala',
  'src/ui/firewall.vala',
  'src/ui/node_window.vala',
  'src/ui/datacenter_window.vala',
  'src/ui/settings_dialog.vala',
  'src/ui/update_dialog.vala',
  'src/ui/console_tab.vala',
  'src/ui/serial_console.vala',
  'src/ui/vnc_console.vala',
  'src/ui/usb_dialog.vala',
  'src/ui/fullscreen.vala',
  'src/ui/console_window.vala',
  'src/ui/split.vala',
  'src/ui/vm_settings.vala',
  'src/ui/main_window.vala',
  'src/ui/diagnose.vala',
)

if spice.found()
  ui_sources += files(
    'src/ui/spice_usb.vala',
    'src/ui/spice_clipboard.vala',
    'src/ui/spice_display.vala',
    'src/ui/spice_console.vala',
  )
endif

if slip.found()
  ui_sources += files('src/ui/slip_console.vala')
endif

if is_windows
  # The executable's icon and VERSIONINFO; the numeric fields take the
  # version without any pre-release suffix.
  numeric = meson.project_version().split('-')[0].split('.')
  rc = configure_file(
    input: 'packaging/proxima.rc.in',
    output: 'proxima.rc',
    configuration: {
      'ICON': meson.current_source_dir() / 'packaging' / 'proxima.ico',
      'VERSION': meson.project_version(),
      'V1': numeric[0],
      'V2': numeric.length() > 1 ? numeric[1] : '0',
      'V3': numeric.length() > 2 ? numeric[2] : '0',
    },
  )
  ui_resources += import('windows').compile_resources(rc)
endif

executable(
  'proxima',
  files('src/main.vala', 'src/check.vala'),
  ui_sources,
  ui_resources,
  dependencies: [core_dep, ui_deps],
  vala_args: ui_vala_args,
  win_subsystem: get_option('buildtype') == 'release' ? 'windows' : 'console',
  install: true,
)

subdir('tests')
