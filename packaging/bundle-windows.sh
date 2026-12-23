#!/usr/bin/env bash
# Build Proxima for Windows and gather it into a standalone folder, from an
# MSYS2 UCRT64 shell (or with C:\msys64\ucrt64\bin first on PATH):
#
#     packaging/bundle-windows.sh [dist-dir]
#
# Leaves dist-dir (default build/dist/proxima) holding proxima.exe, every DLL
# it reaches, and the GTK, GStreamer and fontconfig data those DLLs look for
# at run time -- the layout packaging/proxima.nsi and the release job expect.
# src/core/bundle.vala points the libraries at that data when it starts.
#
# DLLs are found by walking import tables with objdump, so a GStreamer plugin
# brings its own codec libraries along exactly as the executable does.

set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/.." && pwd)"
prefix="${MSYSTEM_PREFIX:-/ucrt64}"
if [ ! -d "$prefix/bin" ]; then
    prefix=/c/msys64/ucrt64
fi
dist="${1:-$root/build/dist/proxima}"
build="$root/build/release"

echo "prefix: $prefix"
echo "dist:   $dist"

# -- build -------------------------------------------------------------------

if [ ! -f "$build/build.ninja" ]; then
    meson setup "$build" "$root" --buildtype=release -Dspice=enabled -Dslipstream=enabled
fi
meson compile -C "$build"

rm -rf "$dist"
mkdir -p "$dist"
cp "$build/proxima.exe" "$dist/"

# -- DLLs ----------------------------------------------------------------------

declare -A seen=()

# Copy every DLL a binary imports from the MSYS2 prefix, recursively, into
# the bundle's root. Windows' own DLLs are not in the prefix and are skipped.
collect() {
    local file="$1" name
    while read -r name; do
        local lower="${name,,}"
        [ -n "${seen[$lower]:-}" ] && continue
        seen[$lower]=1
        if [ -f "$prefix/bin/$name" ]; then
            cp "$prefix/bin/$name" "$dist/"
            collect "$prefix/bin/$name"
        fi
    done < <(objdump -p "$file" | sed -n 's/^\s*DLL Name: //p' | tr -d '\r')
}

collect "$dist/proxima.exe"

# -- GStreamer -------------------------------------------------------------------

mkdir -p "$dist/lib/gstreamer-1.0" "$dist/libexec/gstreamer-1.0"
while read -r line; do
    plugin="${line%%#*}"
    plugin="$(echo "$plugin" | tr -d '[:space:]')"
    [ -z "$plugin" ] && continue
    file="$prefix/lib/gstreamer-1.0/libgst$plugin.dll"
    # One list for three platforms: a plugin that does not exist here is
    # simply not built for Windows.
    if [ -f "$file" ]; then
        cp "$file" "$dist/lib/gstreamer-1.0/"
        collect "$file"
    fi
done < "$here/gst-plugins.txt"
cp "$prefix/libexec/gstreamer-1.0/gst-plugin-scanner.exe" "$dist/libexec/gstreamer-1.0/"
collect "$prefix/libexec/gstreamer-1.0/gst-plugin-scanner.exe"
# The scanner loads plugins in its own process and needs the same DLLs; it
# looks beside itself, not in the bundle root.
for dll in "$dist"/*.dll; do
    cp "$dll" "$dist/libexec/gstreamer-1.0/"
done

# -- GTK's run-time data ------------------------------------------------------------

# Pixbuf loaders. MSYS2 writes their cache with paths relative to the prefix,
# so it is relocatable as it stands.
loaders="lib/gdk-pixbuf-2.0/2.10.0"
mkdir -p "$dist/$loaders/loaders"
for dll in "$prefix/$loaders/loaders/"*.dll; do
    cp "$dll" "$dist/$loaders/loaders/"
    collect "$dll"
done
cp "$prefix/$loaders/loaders.cache" "$dist/$loaders/"

# TLS for the API and console connections comes from a GIO module.
mkdir -p "$dist/lib/gio/modules"
for module in libgiognutls.dll libgioopenssl.dll; do
    if [ -f "$prefix/lib/gio/modules/$module" ]; then
        cp "$prefix/lib/gio/modules/$module" "$dist/lib/gio/modules/"
        collect "$prefix/lib/gio/modules/$module"
    fi
done

mkdir -p "$dist/share/glib-2.0/schemas"
cp "$prefix/share/glib-2.0/schemas/"*.xml "$dist/share/glib-2.0/schemas/" 2>/dev/null || true
glib-compile-schemas "$dist/share/glib-2.0/schemas"

mkdir -p "$dist/share/icons"
for theme in Adwaita hicolor; do
    cp -r "$prefix/share/icons/$theme" "$dist/share/icons/"
done
mkdir -p "$dist/share/icons/hicolor/256x256/apps"
cp "$here/proxima.png" "$dist/share/icons/hicolor/256x256/apps/proxima.png"
gtk4-update-icon-cache -q -f "$dist/share/icons/Adwaita" 2>/dev/null || true
gtk4-update-icon-cache -q -f "$dist/share/icons/hicolor" 2>/dev/null || true

# Fontconfig looks beside the DLL that loaded it, which here is nothing.
mkdir -p "$dist/etc"
cp -r "$prefix/etc/fonts" "$dist/etc/"

# GTK's settings for this platform, if MSYS2 ships any.
if [ -d "$prefix/etc/gtk-4.0" ]; then
    cp -r "$prefix/etc/gtk-4.0" "$dist/etc/"
fi

# -- licences and the marker ----------------------------------------------------------

cp "$here/NOTICE.md" "$dist/NOTICE.md"
echo "Proxima $(cat "$root/VERSION")" > "$dist/proxima-bundle"

echo "bundled $(ls "$dist"/*.dll | wc -l) DLLs, $(ls "$dist/lib/gstreamer-1.0" | wc -l) GStreamer plugins"
du -sh "$dist" | cut -f1
