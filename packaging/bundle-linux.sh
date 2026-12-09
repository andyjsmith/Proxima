#!/usr/bin/env bash
# Build Proxima for Linux and gather it into a standalone folder:
#
#     packaging/bundle-linux.sh [dist-dir]
#
# Leaves dist-dir (default build/dist/proxima) holding the proxima binary,
# lib/ with every shared library it reaches that a desktop cannot be relied
# on to have, and the GTK and GStreamer data those libraries look for -- the
# layout packaging/AppRun, the deb, the rpm and the release job expect.
# src/core/bundle.vala points the libraries at that data when it starts.
#
# Build on the oldest distribution the bundle should run on: it carries no
# glibc, and runs on nothing older than the one it was built against.
#
# Needs meson, valac, the -dev packages the build uses, and patchelf.

set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/.." && pwd)"
dist="${1:-$root/build/dist/proxima}"
build="$root/build/release"
multiarch="$(gcc -print-multiarch 2>/dev/null || echo x86_64-linux-gnu)"
syslib="/usr/lib/$multiarch"

echo "dist:   $dist"
echo "libdir: $syslib"

# -- build -------------------------------------------------------------------

if [ ! -f "$build/build.ninja" ]; then
    meson setup "$build" "$root" --buildtype=release -Dspice=enabled
fi
meson compile -C "$build"

rm -rf "$dist"
mkdir -p "$dist/lib"
cp "$build/proxima" "$dist/"
strip "$dist/proxima"

# -- shared libraries ----------------------------------------------------------

# What every Linux desktop already has, and what must come from the host
# because it talks to the host's kernel, display server or GPU driver. The
# same reasoning as AppImage's excludelist, trimmed to what this stack uses.
excluded() {
    case "$1" in
        ld-linux*|libc.so*|libm.so*|libdl.so*|libpthread.so*|librt.so*|\
        libresolv.so*|libutil.so*|libnsl.so*|libanl.so*|libBrokenLocale.so*|\
        libstdc++.so*|libgcc_s.so*|\
        libGL.so*|libGLX*|libGLdispatch.so*|libEGL.so*|libGLES*|libOpenGL.so*|\
        libdrm.so*|libgbm.so*|libva*.so*|libvdpau.so*|libcuda*|libnvidia*|\
        libX11.so*|libX11-xcb.so*|libxcb.so*|libxcb-*.so*|libXau.so*|libXdmcp.so*|\
        libwayland-*.so*|\
        libfontconfig.so*|libfreetype.so*|libexpat.so*|libz.so*|\
        libasound.so*|libpulse.so*|libpulse-simple.so*|libpipewire*|libjack.so*|\
        libdbus-1.so*|libsystemd.so*|libudev.so*|libusb-1.0.so*|libselinux.so*|\
        libcom_err.so*|libgpg-error.so*|libkeyutils.so*)
            return 0 ;;
    esac
    return 1
}

declare -A seen=()

# Copy every library a binary links that is not on the list above into lib/,
# following each into its own dependencies. ldd resolves the whole tree in one
# go, so one pass per file is enough.
collect() {
    local file="$1" name path
    while read -r name path; do
        [ -n "${seen[$name]:-}" ] && continue
        seen[$name]=1
        excluded "$name" && continue
        [ -f "$path" ] || continue
        cp -L "$path" "$dist/lib/$name"
    done < <(ldd "$file" | awk '/=> \// { print $1, $3 }')
}

collect "$dist/proxima"

# -- GStreamer -------------------------------------------------------------------

plugins="$(pkg-config --variable=pluginsdir gstreamer-1.0)"
scanner_dir="$(pkg-config --variable=pluginscannerdir gstreamer-1.0)"
mkdir -p "$dist/lib/gstreamer-1.0" "$dist/libexec/gstreamer-1.0"
while read -r line; do
    plugin="${line%%#*}"
    plugin="$(echo "$plugin" | tr -d '[:space:]')"
    [ -z "$plugin" ] && continue
    file="$plugins/libgst$plugin.so"
    if [ -f "$file" ]; then
        cp "$file" "$dist/lib/gstreamer-1.0/"
        collect "$file"
    fi
done < "$here/gst-plugins.txt"
cp "$scanner_dir/gst-plugin-scanner" "$dist/libexec/gstreamer-1.0/"
collect "$scanner_dir/gst-plugin-scanner"

# -- GTK's run-time data ------------------------------------------------------------

# Pixbuf loaders. The cache names each one by absolute path; the path is
# written as a token and made real by bundle.vala on the user's machine.
pixbuf="$syslib/gdk-pixbuf-2.0/2.10.0"
mkdir -p "$dist/lib/gdk-pixbuf-2.0/2.10.0/loaders"
for so in "$pixbuf/loaders/"*.so; do
    cp "$so" "$dist/lib/gdk-pixbuf-2.0/2.10.0/loaders/"
    collect "$so"
done
sed "s|$pixbuf/loaders|@BUNDLE_ROOT@/lib/gdk-pixbuf-2.0/2.10.0/loaders|g" \
    "$pixbuf/loaders.cache" > "$dist/lib/gdk-pixbuf-2.0/2.10.0/loaders.cache"

# Input-method modules, the same way: without a cache of its own GTK reads
# the host's and loads modules built against the host's GTK.
immodules="$syslib/gtk-3.0/3.0.0"
if [ -f "$immodules/immodules.cache" ]; then
    mkdir -p "$dist/lib/gtk-3.0/3.0.0/immodules"
    for so in "$immodules/immodules/"*.so; do
        [ -f "$so" ] || continue
        cp "$so" "$dist/lib/gtk-3.0/3.0.0/immodules/"
        collect "$so"
    done
    sed "s|$immodules/immodules|@BUNDLE_ROOT@/lib/gtk-3.0/3.0.0/immodules|g" \
        "$immodules/immodules.cache" > "$dist/lib/gtk-3.0/3.0.0/immodules.cache"
fi

# TLS for the API and console connections comes from a GIO module.
mkdir -p "$dist/lib/gio/modules"
for module in libgiognutls.so libgioopenssl.so; do
    if [ -f "$syslib/gio/modules/$module" ]; then
        cp "$syslib/gio/modules/$module" "$dist/lib/gio/modules/"
        collect "$syslib/gio/modules/$module"
    fi
done

mkdir -p "$dist/share/glib-2.0/schemas"
cp /usr/share/glib-2.0/schemas/*.xml "$dist/share/glib-2.0/schemas/" 2>/dev/null || true
glib-compile-schemas "$dist/share/glib-2.0/schemas"

mkdir -p "$dist/share/icons"
for theme in Adwaita hicolor; do
    cp -r "/usr/share/icons/$theme" "$dist/share/icons/"
done
mkdir -p "$dist/share/icons/hicolor/256x256/apps"
cp "$here/proxima.png" "$dist/share/icons/hicolor/256x256/apps/proxima.png"
gtk-update-icon-cache -q -f "$dist/share/icons/Adwaita" 2>/dev/null || true
gtk-update-icon-cache -q -f "$dist/share/icons/hicolor" 2>/dev/null || true

# -- making it find its own libraries -----------------------------------------------

# RUNPATH relative to each file, so the bundle works from wherever it lands
# and nothing has to set LD_LIBRARY_PATH (which the host's own programs,
# started from the app, would then inherit).
patchelf --set-rpath '$ORIGIN/lib' "$dist/proxima"
for so in "$dist"/lib/*.so*; do
    patchelf --set-rpath '$ORIGIN' "$so" 2>/dev/null || true
done
for so in "$dist"/lib/gstreamer-1.0/*.so "$dist"/lib/gio/modules/*.so; do
    [ -f "$so" ] && patchelf --set-rpath '$ORIGIN/../..' "$so"
done
patchelf --set-rpath '$ORIGIN/../../lib' "$dist/libexec/gstreamer-1.0/gst-plugin-scanner"
for so in "$dist"/lib/gdk-pixbuf-2.0/2.10.0/loaders/*.so "$dist"/lib/gtk-3.0/3.0.0/immodules/*.so; do
    [ -f "$so" ] && patchelf --set-rpath '$ORIGIN/../../..' "$so"
done

# -- the marker ----------------------------------------------------------------------

cp "$here/NOTICE.md" "$dist/NOTICE.md"
echo "Proxima $(cat "$root/VERSION")" > "$dist/proxima-bundle"

echo "bundled $(ls "$dist"/lib/*.so* | wc -l) libraries, $(ls "$dist/lib/gstreamer-1.0" | wc -l) GStreamer plugins"
du -sh "$dist" | cut -f1
