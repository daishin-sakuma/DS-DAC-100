#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scripts/firmware.sh
lib=build/libASPL
revision=633e0f70203edd87d320fc5a3cae901e1363aac5
if [[ ! -d "$lib/.git" ]]; then
    # Cloned beside its place and moved there when complete: a clone that was
    # interrupted must not leave a build/libASPL that looks finished.
    if [[ -e "$lib" ]]; then
        echo "$lib is not a clone of libASPL: remove it and build again" >&2
        exit 1
    fi
    rm -rf "$lib.partial"
    git clone https://github.com/gavv/libASPL.git "$lib.partial"
    git -C "$lib.partial" checkout --detach "$revision"
    mv "$lib.partial" "$lib"
fi
# The pinned revision, and nothing changed in it.
[[ $(git -C "$lib" rev-parse HEAD) == "$revision" ]] ||
    { echo "$lib is not at libASPL $revision: remove it and build again" >&2; exit 1; }
git -C "$lib" diff --quiet HEAD -- ||
    { echo "$lib has local changes: remove it and build again" >&2; exit 1; }
d=build/DSDAC.driver/Contents
mkdir -p "$d/MacOS" "$d/Resources" build/obj
arch=(-Werror=unguarded-availability -arch arm64 -arch x86_64 -Xarch_arm64 -mmacosx-version-min=11.0 -Xarch_x86_64 -mmacosx-version-min=10.15)
# Our sources build with all warnings as errors; libASPL's headers are system
# headers here, so their own warnings do not stop the build.
warn=(-Wall -Wextra -Werror)
objects=()
newest_header=$(ls -t "$lib"/include/aspl/*.hpp | head -1)
for f in "$lib"/src/*.cpp; do
    o=build/obj/$(basename "$f" .cpp).o
    objects+=("$o")
    if [[ ! -f "$o" || "$f" -nt "$o" || "$newest_header" -nt "$o" || scripts/build-driver.sh -nt "$o" ]]; then
        xcrun clang++ -O2 -std=c++17 "${arch[@]}" -I"$lib/include" -c "$f" -o "$o"
    fi
done
# The source lists, shared with the Makefile: one line each, `NAME = names`.
# A list that is missing, empty or not plain names stops the build.
sources() {
    local list
    list=$(awk -v name="$1" '$1==name && $2=="=" { found++; $1=$2=""; print } END { exit found!=1 }' scripts/driver-sources.mk) &&
        [[ $list =~ ^[[:space:]]*[A-Za-z0-9_-]+([[:space:]]+[A-Za-z0-9_-]+)*[[:space:]]*$ ]] ||
        { echo "scripts/driver-sources.mk: $1 must be one line of source names" >&2; return 1; }
    echo $list
}
transport=$(sources DRIVER_TRANSPORT)
objc=$(sources DRIVER_OBJC)
c=$(sources DRIVER_C)
for f in $transport $objc; do
    xcrun clang -O2 -fobjc-arc "${warn[@]}" "${arch[@]}" -c "src/$f.m" -o "build/obj/$f.o"
    objects+=("build/obj/$f.o")
done
for f in $c; do
    xcrun clang -O3 "${warn[@]}" "${arch[@]}" -c "src/$f.c" -o "build/obj/$f.o"
    objects+=("build/obj/$f.o")
done
# src/driver.mm and its driver-*.h parts: one translation unit.
# Newer SDKs' libc++ warns (#warning) that the macOS 10.15 target is no
# longer supported; the driver still supports it, so that one stays a warning.
xcrun clang++ -O2 -std=c++17 -fobjc-arc "${warn[@]}" -Wno-error=#warnings "${arch[@]}" -isystem "$lib/include" -c src/driver.mm -o build/obj/dac_entry.o
objects+=(build/obj/dac_entry.o)
xcrun clang++ -bundle "${arch[@]}" "${objects[@]}" -framework Foundation -framework IOKit -framework IOUSBHost -framework CoreAudio -o "$d/MacOS/DSDAC"
cp src/Info.plist "$d/"
cp config/DriverSettings.plist "$d/Resources/"
cp build/resources/KORGUA "$d/Resources/"
if [[ -n ${DSDAC_TRANSFER_SETTINGS:-} ]]; then
    plutil -lint "$DSDAC_TRANSFER_SETTINGS"
    cp "$DSDAC_TRANSFER_SETTINGS" "$d/Resources/Transfer.plist"
elif [[ -f "$d/Resources/Transfer.plist" ]]; then
    unlink "$d/Resources/Transfer.plist"
fi
# The licences that go with the binary: this project's and libASPL's (linked in).
rm -rf "$d/Resources/Licenses"
rm -f "$d/Resources"/LICENSE*
mkdir "$d/Resources/Licenses"
cp LICENSE "$d/Resources/Licenses/DS-DAC-100.txt"
for f in "$lib"/LICENSE*; do cp "$f" "$d/Resources/Licenses/libASPL-${f##*/}.txt"; done
# Sources from a downloaded ZIP carry quarantine and other attributes; keep
# them out of the bundle and the installer payload.
xattr -cr build/DSDAC.driver
codesign --force --sign - build/DSDAC.driver
codesign --verify --strict --all-architectures build/DSDAC.driver
