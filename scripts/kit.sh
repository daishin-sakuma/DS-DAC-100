#!/bin/bash
# From a compiled driver to an installer, with the tools every Mac has (no
# Xcode, no Command Line Tools): `make package` uses this file, and so does
# the installer app (src/installer.m), which carries a copy in its Resources
# and a compiled driver without KORG's firmware.
#
#   kit.sh verify    <firmware>                          is it the firmware this driver was made for?
#   kit.sh firmware  <KORG's DMG> <firmware>             take the firmware out of KORG's installer
#   kit.sh finish    <DSDAC.driver> <firmware>           put the firmware in, sign, verify (in place)
#   kit.sh package   <DSDAC.driver> <installer.pkg>      the installer of a finished driver
#   kit.sh installer <KORG's DMG> <DSDAC.driver without firmware> <installer.pkg>
#                                                        all of it, on a copy of the driver
#
# Exit status: 10 the DMG could not be opened, 11 it does not hold the
# firmware (another version of KORG's installer, or another file), 12 the
# installer package could not be made or did not pass its checks, 1 anything
# else. What went wrong is on standard error.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
# Tests (tests/kit.sh): a folder of stand-ins for the system's tools, found
# first, to play a Mac where an extended attribute cannot be cleared or a
# disk image cannot be ejected.
[[ -z ${DSDAC_KIT_TOOLS:-} ]] || PATH=$DSDAC_KIT_TOOLS:$PATH

expected=c5abee0ed510745c300d1f6bab50cf8bd50371c0a08bd13d442c2d16a855c9a1
work=
mounted=
stage=
# Ejects KORG's image: by force when something still reads it (Spotlight
# looks into an image just mounted). The one place that does it. When it
# cannot be ejected it stays recorded as mounted, and that is said.
detach() {
    [[ -n $mounted ]] || return 0
    local said
    if said=$(hdiutil detach "$mounted" 2>&1) || said=$(hdiutil detach -force "$mounted" 2>&1); then
        mounted=
        return 0
    fi
    echo "KORG's disk image could not be ejected from $mounted" >&2
    echo "$said" >&2
    return 1
}
# At the end, however it comes: the image is ejected (another try, if the
# first failed) and the work folder removed. Never while the image is still
# mounted inside it: the folder stays then, and where it is is said.
cleanup() {
    local status=$?
    if detach; then
        [[ -z $work ]] || rm -rf "$work"
    else
        echo "It is still mounted (read-only). Eject it in Finder or restart the Mac; after that the folder $work can be deleted." >&2
    fi
    # A package that could not be made has a status of its own.
    [[ $status -eq 1 && $stage == package ]] && status=12
    exit "$status"
}
trap cleanup EXIT

verify() { [[ -f "$1" && $(shasum -a 256 "$1" | cut -d' ' -f1) == "$expected" ]]; }

firmware() {
    local dmg=$1 out=$2 pkg dst k
    [[ -f $dmg ]] || { echo "No such file: $dmg" >&2; return 10; }
    mkdir "$work/image"
    hdiutil attach -readonly -nobrowse -mountpoint "$work/image" "$dmg" >/dev/null ||
        { echo "The disk image could not be opened: $dmg" >&2; return 10; }
    mounted=$work/image
    for pkg in "$work/image"/KORG_DSDAC_DRIVER*/*/*.pkg; do
        [[ -e $pkg ]] || continue
        dst="$work/$(basename "$pkg").expanded"
        pkgutil --expand-full "$pkg" "$dst"
        k="$dst/korgua.pkg/Payload/KORGUA.kext/Contents/MacOS/KORGUA"
        if verify "$k"; then
            mkdir -p "$(dirname "$out")"
            cp "$k" "$out"
            # The firmware is out: the image is not needed any more. If it
            # cannot be ejected now, the end tries again (cleanup).
            detach || true
            return 0
        fi
    done
    echo 'Required firmware image missing in DMG' >&2
    return 11
}

finish() {
    local driver=$1 korgua=$2
    verify "$korgua" || { echo "Not the firmware this driver was made for: $korgua" >&2; return 11; }
    cp "$korgua" "$driver/Contents/Resources/KORGUA"
    # Files from a downloaded ZIP or app carry quarantine and other extended
    # attributes; keep them out of the bundle and the installer payload.
    xattr -cr "$driver"
    codesign --force --sign - "$driver"
    codesign --verify --strict --all-architectures "$driver"
}

# pkgbuild stores a file's extended attributes as a second file beside it in
# the payload (._name, AppleDouble). They are cleared before (package), but
# not every Mac lets them go: com.apple.provenance, which macOS puts on what
# an app from the internet writes, stays on some systems whatever xattr is
# told. Those ._ files are then taken out of the component package itself:
# out of its payload (a cpio archive, rewritten entry by entry, the files
# themselves untouched), its bill of materials and its file count. The result
# lists the same files as a package made where the attributes could be
# cleared. Nothing is done when the payload has no ._ file.
without_appledouble() {
    local pkg=$1 count listed
    listed=$(pkgutil --payload-files "$pkg")
    grep -q '/\._' <<<"$listed" || return 0
    echo "Extended attributes that could not be cleared from the driver's files:" >&2
    xattr -r "$work/root" 2>/dev/null | sed 's/.*: //' | sort | uniq -c >&2 || true
    echo "Their ._ files are taken out of the package." >&2
    pkgutil --expand "$pkg" "$work/expanded"
    tar -c --format odc --exclude '._*' -f - "@$work/expanded/Payload" | gzip -n > "$work/Payload"
    mv -f "$work/Payload" "$work/expanded/Payload"
    lsbom "$work/expanded/Bom" | grep -v -E $'/\\._[^/\t]*(\t|$)' > "$work/bom.txt"
    mkbom -i "$work/bom.txt" "$work/expanded/Bom"
    count=$(tar -tf "$work/expanded/Payload" | wc -l | tr -d ' ')
    sed -i '' "s/numberOfFiles=\"[0-9]*\"/numberOfFiles=\"$count\"/" "$work/expanded/PackageInfo"
    rm -f "$pkg"
    pkgutil --flatten "$work/expanded" "$pkg"
}

package() {
    local driver=$1 out=$2 version payload
    stage=package
    mkdir "$work/root"
    ditto "$driver" "$work/root/DSDAC.driver"
    # The copies carry extended attributes again (macOS marks the files a build
    # makes with com.apple.provenance), and pkgbuild would store each as a ._ file
    # in the payload: on a Mac that does not take the attribute back, those would
    # be left in the bundle as files its signature does not cover. Cleared on the
    # copies (the signature does not include them), and checked in the payload.
    # Where they cannot be cleared, the ._ files are taken out below.
    xattr -cr "$work/root" || true
    codesign --verify --strict --all-architectures "$work/root/DSDAC.driver"
    [[ -f "$work/root/DSDAC.driver/Contents/Resources/KORGUA" ]] || { echo "The driver has no firmware: $driver" >&2; return 1; }
    # The package's version is the driver's.
    version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$work/root/DSDAC.driver/Contents/Info.plist")
    [[ $version =~ ^[0-9]+(\.[0-9]+)+$ ]] || { echo "The driver's Info.plist has no version" >&2; return 1; }
    pkgbuild --root "$work/root" --component-plist /dev/stdin --identifier local.dsdac100.driver.pkg \
        --version "$version" --ownership recommended --install-location /Library/Audio/Plug-Ins/HAL \
        "$work/driver.pkg" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><array><dict>
<key>RootRelativeBundlePath</key><string>DSDAC.driver</string>
<key>BundleIsRelocatable</key><false/>
<key>BundleIsVersionChecked</key><true/>
<key>BundleOverwriteAction</key><string>upgrade</string>
</dict></array></plist>
PLIST
    without_appledouble "$work/driver.pkg"
    cat > "$work/requirements.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>arch</key><array><string>arm64</string><string>x86_64</string></array><key>os</key><array><string>10.15</string></array></dict></plist>
PLIST
    # The installer's window names what it installs ("Welcome to the ... Installer").
    productbuild --synthesize --product "$work/requirements.plist" --package "$work/driver.pkg" "$work/synthesized.xml"
    sed 's|<installer-gui-script[^>]*>|&<title>DS-DAC-100 Driver (unofficial)</title>|' "$work/synthesized.xml" > "$work/distribution.xml"
    [[ $(grep -c '<title>' "$work/distribution.xml") == 1 ]] || { echo "The installer's title could not be set" >&2; return 1; }
    productbuild --distribution "$work/distribution.xml" --package-path "$work" "$work/DS-DAC-100.pkg"
    payload=$(pkgutil --payload-files "$work/DS-DAC-100.pkg")
    if grep -q '/\._' <<<"$payload"; then
        echo "The installer's payload holds ._ files (extended attributes on the driver's files):" >&2
        grep '/\._' <<<"$payload" >&2
        return 1
    fi
    # What the package will install, unpacked: the very files of the signed
    # driver, nothing beside them, and the signature still good.
    pkgutil --expand-full "$work/DS-DAC-100.pkg" "$work/unpacked"
    if ! diff -r "$work/root/DSDAC.driver" "$work/unpacked/driver.pkg/Payload/DSDAC.driver" >&2 ||
       [[ $(ls -A "$work/unpacked/driver.pkg/Payload") != DSDAC.driver ]]; then
        echo "The installer does not hold the driver as it was signed" >&2
        return 1
    fi
    codesign --verify --strict --all-architectures "$work/unpacked/driver.pkg/Payload/DSDAC.driver"
    # In place only once it has passed: a failed build leaves no installer behind.
    mkdir -p "$(dirname "$out")"
    mv -f "$work/DS-DAC-100.pkg" "$out"
    stage=
    echo "$payload"
}

usage() { sed -n 's/^#   \(kit\.sh \)/usage: \1/p; s/^#       /      /p' "$0" >&2; exit 2; }

[[ $# -ge 1 ]] || usage
command=$1
shift
work=$(mktemp -d)
case $command in
verify)    [[ $# -eq 1 ]] || usage; verify "$1" ;;
firmware)  [[ $# -eq 2 ]] || usage; firmware "$1" "$2" ;;
finish)    [[ $# -eq 2 ]] || usage; finish "$1" "$2" ;;
package)   [[ $# -eq 2 ]] || usage; package "$1" "$2" ;;
installer)
    [[ $# -eq 3 ]] || usage
    firmware "$1" "$work/KORGUA"
    mkdir "$work/driver"
    ditto "$2" "$work/driver/DSDAC.driver"
    finish "$work/driver/DSDAC.driver" "$work/KORGUA"
    package "$work/driver/DSDAC.driver" "$3" ;;
*) usage ;;
esac
