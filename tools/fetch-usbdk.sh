#!/usr/bin/env bash
# Download the UsbDk installer for the Windows package to carry.
#
# USB redirection needs a kernel driver on Windows, and telling somebody who
# has just installed a VM client to go and install a second thing before the
# feature works is a poor way to ship it. So the installer offers to put it
# on, which means the MSI has to be in the installer, which means fetching it
# at package time:
#
#     tools/fetch-usbdk.sh build/usbdk/UsbDk_x64.msi
#
# Prints the path it wrote. Exits non-zero if it could not get a plausible
# MSI, so a release either carries a working driver or fails loudly rather
# than shipping a checkbox that installs nothing.

set -euo pipefail

output="${1:?usage: fetch-usbdk.sh OUTPUT.msi}"
repo="daynix/UsbDk"
agent="proxima-packaging"

release="$(curl -fsSL -H "Accept: application/vnd.github+json" -A "$agent" \
    "https://api.github.com/repos/$repo/releases/latest")"
tag="$(printf '%s' "$release" | sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p' | head -1)"
url="$(printf '%s' "$release" \
    | sed -n 's/.*"browser_download_url": *"\([^"]*_x64\.msi\)".*/\1/p' | head -1)"
if [ -z "$url" ]; then
    echo "no *_x64.msi asset in $repo ${tag:-?}" >&2
    exit 1
fi
echo "UsbDk ${tag:-?}: $(basename "$url")" >&2

mkdir -p "$(dirname "$output")"
curl -fsSL -A "$agent" -o "$output.part" "$url"

# An MSI is an OLE compound file, and a real one is megabytes.
size="$(wc -c < "$output.part" | tr -d ' ')"
magic="$(head -c 8 "$output.part" | od -An -tx1 | tr -d ' \n')"
if [ "$size" -lt 1000000 ] || [ "$magic" != "d0cf11e0a1b11ae1" ]; then
    echo "what came back from $url is not an MSI ($size bytes, starts $magic)" >&2
    rm -f "$output.part"
    exit 1
fi
mv "$output.part" "$output"
echo "$output"
