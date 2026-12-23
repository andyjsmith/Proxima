#!/usr/bin/env bash
# Build libslipstream, for the Slipstream consoles, from the pinned commit:
#
#     packaging/libslipstream.sh PREFIX
#
# Leaves the library, slipstream.h and their licenses under PREFIX. Does
# nothing when that commit is there already. To build Proxima with it, copy it
# to where the compiler looks, or set CPATH=PREFIX/include and
# LIBRARY_PATH=PREFIX/lib, and LD_LIBRARY_PATH=PREFIX/lib to run it.
#
# Needs git, cargo and nasm; on Linux also a C compiler, make, curl, pkg-config
# and ALSA's headers. On Windows run it from an MSYS2 UCRT64 shell.

set -euo pipefail

commit=7fa2f608f1dea4a9dc6761a4505260ce62931422
source=https://github.com/andyjsmith/slipstream

mkdir -p "${1:?where to put it}/include" "$1/lib" "$1/share/licenses/slipstream"
prefix="$(cd "$1" && pwd)"
stamp="$prefix/share/licenses/slipstream/COMMIT.txt"
if [ "$(cat "$stamp" 2>/dev/null)" = "$commit" ]; then
    echo "libslipstream $commit is there already"
    exit
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cd "$work"
git init -q .
git fetch -q --depth 1 "$source" "$commit"
git checkout -q FETCH_HEAD

licenses="$prefix/share/licenses/slipstream"
case "$(uname)" in
    MINGW*|MSYS*) ;;  # decodes with Windows itself
    *)
        # A small static FFmpeg with the H.264 decoder, which ends up inside.
        # Without VA-API: libva would have to be on every computer.
        NO_VAAPI=1 docker/ffmpeg.sh "$work/ffmpeg"
        export PKG_CONFIG_PATH="$work/ffmpeg/lib/pkgconfig" SLIP_STATIC_FFMPEG=1
        cp "$work/ffmpeg/COPYING.LGPLv2.1" "$licenses/FFMPEG-LGPL-2.1.txt"
        ;;
esac

export CARGO_TARGET_DIR="$work/target" CARGO_PROFILE_RELEASE_STRIP=true CARGO_PROFILE_RELEASE_DEBUG=false
cargo build --release --locked -p slip-capi

out="$work/target/release"
case "$(uname)" in
    MINGW*|MSYS*)
        mkdir -p "$prefix/bin"
        cp "$out/slipstream.dll" "$prefix/bin/"
        cp "$out/libslipstream.dll.a" "$prefix/lib/"
        ;;
    Darwin)
        cp "$out/libslipstream.dylib" "$prefix/lib/"
        install_name_tool -id @rpath/libslipstream.dylib "$prefix/lib/libslipstream.dylib"
        codesign --force -s - "$prefix/lib/libslipstream.dylib"
        ;;
    *)
        cp "$out/libslipstream.so" "$prefix/lib/"
        ;;
esac
cp crates/capi/include/slipstream.h "$prefix/include/"
cp LICENSE-MIT "$licenses/LICENSE-MIT.txt"
echo "$commit" > "$stamp"
echo "built libslipstream $commit"
