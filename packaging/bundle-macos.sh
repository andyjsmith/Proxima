#!/usr/bin/env bash
# Build Proxima for macOS and gather it into a standalone Proxima.app, from
# a Homebrew install of the GTK stack:
#
#     packaging/bundle-macos.sh [dist-dir]
#
# Leaves dist-dir/Proxima.app (default build/dist/Proxima.app):
#
#   Contents/MacOS/proxima             the executable
#   Contents/Resources/lib/            every dylib it reaches outside /usr/lib
#                                      and /System, plus the GStreamer, pixbuf
#                                      and GIO modules
#   Contents/Resources/share, etc, libexec
#   Contents/Resources/proxima-bundle  the marker bundle.vala looks for
#
# Every reference into Homebrew is rewritten to @rpath, each file is given an
# rpath that reaches Resources/lib from where it sits, and everything is
# signed again ad hoc: install_name_tool breaks the signature, and arm64 will
# not run a binary without a valid one.

set -Eeuo pipefail
# Says where it stopped, as an annotation GitHub shows beside the run.
trap 'echo "::error file=packaging/bundle-macos.sh,line=$LINENO::stopped at: $BASH_COMMAND"' ERR

# The bash macOS ships is 3.2, which has no associative arrays.
if [ "${BASH_VERSINFO[0]}" -lt 4 ]; then
    echo "needs bash 4 or later: brew install bash" >&2
    exit 1
fi

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/.." && pwd)"
out="${1:-$root/build/dist}"
build="$root/build/release"
brew="$(brew --prefix)"
version="$(cat "$root/VERSION")"

app="$out/Proxima.app"
contents="$app/Contents"
res="$contents/Resources"
lib="$res/lib"

echo "brew: $brew"
echo "app:  $app"

# -- build -------------------------------------------------------------------

if [ ! -f "$build/build.ninja" ]; then
    meson setup "$build" "$root" --buildtype=release -Dspice=enabled -Dslipstream=enabled
fi
meson compile -C "$build"

rm -rf "$app"
mkdir -p "$contents/MacOS" "$lib"
cp "$build/proxima" "$contents/MacOS/proxima"

# -- dylibs --------------------------------------------------------------------

declare -A seen=()
# Every Mach-O file put into the bundle, so it can be patched afterwards, and
# where it came from, so its @loader_path references can be resolved.
declare -A origin=()

# Where a load command in $1 (originally at $2) actually points, or nothing
# if it is a system library.
resolve() {
    local ref="$1" from_dir="$2" name
    name="$(basename "$ref")"
    case "$ref" in
        /usr/lib/*|/System/*) return ;;
        @loader_path/*|@executable_path/*)
            local rel="${ref#*/}"
            [ -f "$from_dir/$rel" ] && { echo "$from_dir/$rel"; return; } ;;
        @rpath/*)
            for dir in "$from_dir" "$from_dir/../lib" "$brew/lib"; do
                [ -f "$dir/$name" ] && { echo "$dir/$name"; return; }
            done ;;
        /*)
            [ -f "$ref" ] && { echo "$ref"; return; } ;;
    esac
    # Last resort: Homebrew links every keg's libraries into its own lib.
    if [ -f "$brew/lib/$name" ]; then
        echo "$brew/lib/$name"
    else
        # Not the end of it: the smoke test says whether it was needed.
        echo "not found: $ref, for something in $from_dir" >&2
    fi
}

# The libraries a Mach-O file loads, one per line: otool's first line is the
# file itself, and a dylib's second is its own install name.
references() {
    otool -L "$1" | tail -n +2 | awk '{ print $1 }'
}

collect() {
    local file="$1" source="$2" ref path name
    origin[$file]="$source"
    while read -r ref; do
        path="$(resolve "$ref" "$(dirname "$source")")"
        [ -n "$path" ] || continue
        name="$(basename "$ref")"
        [ -n "${seen[$name]:-}" ] && continue
        seen[$name]=1
        cp -L "$path" "$lib/$name"
        chmod u+w "$lib/$name"
        collect "$lib/$name" "$(cd "$(dirname "$path")" && pwd -P)/$(basename "$path")"
    done < <(references "$file")
}

collect "$contents/MacOS/proxima" "$build/proxima"

# -- GStreamer -------------------------------------------------------------------

plugins="$(pkg-config --variable=pluginsdir gstreamer-1.0)"
scanner_dir="$(pkg-config --variable=pluginscannerdir gstreamer-1.0)"
mkdir -p "$lib/gstreamer-1.0" "$res/libexec/gstreamer-1.0"
while read -r line; do
    plugin="${line%%#*}"
    plugin="$(echo "$plugin" | tr -d '[:space:]')"
    [ -z "$plugin" ] && continue
    file="$plugins/libgst$plugin.dylib"
    if [ -f "$file" ]; then
        cp -L "$file" "$lib/gstreamer-1.0/"
        chmod u+w "$lib/gstreamer-1.0/libgst$plugin.dylib"
        collect "$lib/gstreamer-1.0/libgst$plugin.dylib" "$file"
    fi
done < "$here/gst-plugins.txt"
cp -L "$scanner_dir/gst-plugin-scanner" "$res/libexec/gstreamer-1.0/"
chmod u+w "$res/libexec/gstreamer-1.0/gst-plugin-scanner"
collect "$res/libexec/gstreamer-1.0/gst-plugin-scanner" "$scanner_dir/gst-plugin-scanner"

# -- GTK's run-time data ------------------------------------------------------------

# Pixbuf loaders, with a cache whose absolute paths become a token that
# bundle.vala makes real on the user's machine.
loader_dir="$(pkg-config --variable=gdk_pixbuf_moduledir gdk-pixbuf-2.0)"
loader_cache="$(pkg-config --variable=gdk_pixbuf_cache_file gdk-pixbuf-2.0)"
mkdir -p "$lib/gdk-pixbuf-2.0/2.10.0/loaders"
for so in "$loader_dir"/*.so; do
    [ -f "$so" ] || continue
    cp -L "$so" "$lib/gdk-pixbuf-2.0/2.10.0/loaders/"
    chmod u+w "$lib/gdk-pixbuf-2.0/2.10.0/loaders/$(basename "$so")"
    collect "$lib/gdk-pixbuf-2.0/2.10.0/loaders/$(basename "$so")" "$so"
done
# librsvg installs its SVG loader into its own keg and registers it in the
# shared cache, so loaders can live outside loader_dir: copy whatever the
# cache names, and point every entry at the bundle.
while read -r so; do
    [ -f "$so" ] || continue
    name="$(basename "$so")"
    [ -f "$lib/gdk-pixbuf-2.0/2.10.0/loaders/$name" ] && continue
    cp -L "$so" "$lib/gdk-pixbuf-2.0/2.10.0/loaders/"
    chmod u+w "$lib/gdk-pixbuf-2.0/2.10.0/loaders/$name"
    collect "$lib/gdk-pixbuf-2.0/2.10.0/loaders/$name" "$so"
done < <(sed -n 's|^"\(/[^"]*\.so\)"$|\1|p' "$loader_cache")
sed -E 's|^"/[^"]*/([^/"]+\.so)"$|"@BUNDLE_ROOT@/lib/gdk-pixbuf-2.0/2.10.0/loaders/\1"|' \
    "$loader_cache" > "$lib/gdk-pixbuf-2.0/2.10.0/loaders.cache"

mkdir -p "$lib/gio/modules"
for module in libgiognutls.so libgioopenssl.so; do
    if [ -f "$brew/lib/gio/modules/$module" ]; then
        cp -L "$brew/lib/gio/modules/$module" "$lib/gio/modules/"
        chmod u+w "$lib/gio/modules/$module"
        collect "$lib/gio/modules/$module" "$brew/lib/gio/modules/$module"
    fi
done

mkdir -p "$res/share/glib-2.0/schemas"
cp "$brew/share/glib-2.0/schemas/"*.xml "$res/share/glib-2.0/schemas/" 2>/dev/null || true
glib-compile-schemas "$res/share/glib-2.0/schemas"

mkdir -p "$res/share/icons"
for theme in Adwaita hicolor; do
    cp -RL "$brew/share/icons/$theme" "$res/share/icons/"
done
mkdir -p "$res/share/icons/hicolor/256x256/apps"
cp "$here/proxima.png" "$res/share/icons/hicolor/256x256/apps/proxima.png"
gtk4-update-icon-cache -q -f "$res/share/icons/Adwaita" 2>/dev/null || true
gtk4-update-icon-cache -q -f "$res/share/icons/hicolor" 2>/dev/null || true

# Homebrew's fontconfig reads its configuration from the Homebrew prefix,
# which a user's Mac does not have; without one it finds no fonts at all.
mkdir -p "$res/etc"
cp -RL "$brew/etc/fonts" "$res/etc/"

# -- pointing everything at Resources/lib ----------------------------------------

# The rpath each kind of file needs to reach Resources/lib from where it sits.
rpath_for() {
    case "$1" in
        "$contents/MacOS/"*) echo "@executable_path/../Resources/lib" ;;
        "$lib/gstreamer-1.0/"*|"$lib/gio/modules/"*) echo "@loader_path/../.." ;;
        "$lib/gdk-pixbuf-2.0/"*) echo "@loader_path/../../.." ;;
        "$res/libexec/gstreamer-1.0/"*) echo "@executable_path/../../lib" ;;
        *) echo "@loader_path" ;;
    esac
}

for file in "${!origin[@]}"; do
    args=()
    while read -r ref; do
        case "$ref" in
            /usr/lib/*|/System/*) continue ;;
        esac
        args+=(-change "$ref" "@rpath/$(basename "$ref")")
    done < <(references "$file")
    case "$file" in
        "$lib/"*.dylib) args+=(-id "@rpath/$(basename "$file")") ;;
    esac
    # Drop the rpaths Homebrew built in, so nothing is ever found there by
    # accident on a Mac that happens to have Homebrew too.
    while read -r old; do
        args+=(-delete_rpath "$old")
    done < <(otool -l "$file" | awk '/cmd LC_RPATH/ { getline; getline; print $2 }' | sort -u)
    # On its own: one run will not delete an rpath and add the same one back.
    # It warns every time that the signature is broken, which is seen to below.
    for step in change add; do
        if [ "$step" = add ]; then
            args=(-add_rpath "$(rpath_for "$file")")
        fi
        [ "${#args[@]}" -gt 0 ] || continue
        if ! said="$(install_name_tool "${args[@]}" "$file" 2>&1)"; then
            echo "::error::install_name_tool, $(basename "$file"): $said"
            exit 1
        fi
    done
done

# -- Info.plist, icon and marker ------------------------------------------------------

cp "$here/proxima.icns" "$res/proxima.icns"
cp "$here/NOTICE.md" "$res/NOTICE.md"
mkdir -p "$res/licenses"
cp -R "$brew/share/licenses/slipstream" "$res/licenses/"
echo "Proxima $version" > "$res/proxima-bundle"
cat > "$contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>proxima</string>
    <key>CFBundleIdentifier</key><string>org.ajsmith.proxima</string>
    <key>CFBundleName</key><string>Proxima</string>
    <key>CFBundleDisplayName</key><string>Proxima</string>
    <key>CFBundleIconFile</key><string>proxima.icns</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$version</string>
    <key>CFBundleVersion</key><string>$version</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
    <key>LSMinimumSystemVersion</key><string>12.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSMicrophoneUsageDescription</key><string>Proxima passes your microphone to a virtual machine when you turn on microphone sharing.</string>
</dict>
</plist>
PLIST

# -- signing --------------------------------------------------------------------------

# Inside out: every library and module, then the helper, then the app.
find "$res" -type f \( -name '*.dylib' -o -name '*.so' \) -exec codesign --force --sign - {} +
codesign --force --sign - "$res/libexec/gstreamer-1.0/gst-plugin-scanner"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"

echo "bundled $(ls "$lib"/*.dylib | wc -l | tr -d ' ') dylibs, $(ls "$lib/gstreamer-1.0" | wc -l | tr -d ' ') GStreamer plugins"
du -sh "$app" | cut -f1
