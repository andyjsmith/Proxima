# Logic tests. GLib's test framework, no window, no
# display: these run in a second and leave the screen and mouse alone.

test_env = environment()
# Never the real settings or logs.
test_env.set('PROXIMA_CONFIG_DIR', meson.current_build_dir() / 'config')
test_env.set('PROXIMA_LOG_DIR', meson.current_build_dir() / 'logs')
test_env.set('PROXIMA_FIXTURES', meson.current_source_dir() / 'fixtures')

# The certificate tests make their own with openssl, and skip without it.
openssl = find_program('openssl', required: false)
if openssl.found()
  test_env.set('OPENSSL', openssl.full_path())
endif

foreach name : ['json', 'config', 'logs', 'secrets', 'models', 'client',
                'des', 'rfb', 'vt', 'websocket', 'termproxy', 'notes', 'update', 'devices', 'bundle', 'guests', 'display']
  exe = executable(
    'test-' + name,
    files('test_' + name + '.vala', 'fake_stream.vala'),
    dependencies: [core_dep],
  )
  test(name, exe, env: test_env, protocol: 'tap', args: ['--tap'])
endforeach
