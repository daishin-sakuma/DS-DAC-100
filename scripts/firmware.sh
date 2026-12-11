#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
expected=c5abee0ed510745c300d1f6bab50cf8bd50371c0a08bd13d442c2d16a855c9a1
verify() { [[ -f "$1" && $(shasum -a 256 "$1" | cut -d' ' -f1) == "$expected" ]]; }
verify build/resources/KORGUA && exit 0
work=$(mktemp -d)
mkdir "$work/image"
hdiutil attach -readonly -nobrowse -mountpoint "$work/image" AudioGate4_and_USBAudioDevice_Setup_r4.dmg >/dev/null
trap 'hdiutil detach "$work/image" >/dev/null && rm -rf "$work"' EXIT
for pkg in "$work/image"/KORG_DSDAC_DRIVER*/*/*.pkg; do
    dst="$work/$(basename "$pkg").expanded"
    pkgutil --expand-full "$pkg" "$dst"
    k="$dst/korgua.pkg/Payload/KORGUA.kext/Contents/MacOS/KORGUA"
    if verify "$k"; then
        mkdir -p build/resources
        cp "$k" build/resources/KORGUA
        exit 0
    fi
done
echo 'Required firmware image missing in DMG' >&2
exit 1
