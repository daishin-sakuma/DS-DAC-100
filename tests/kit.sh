#!/bin/bash
# scripts/kit.sh on a Mac that does not cooperate: extended attributes that
# cannot be cleared (as com.apple.provenance on some systems), a disk image
# that cannot be ejected, a driver that cannot be packaged. KORG's firmware
# is not needed: a stand-in file takes its place in the driver. With KORG's
# image in the project folder (a developer's Mac), the whole way from the
# image to the installer is run too.
set -euo pipefail
cd "$(dirname "$0")/.."
kit=$PWD/scripts/kit.sh
image=$PWD/AudioGate4_and_USBAudioDevice_Setup_r4.dmg
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail() { echo "tests/kit.sh: $1" >&2; exit 1; }
# The entries of an expanded package's payload without their times: mode, owner, group, size, path.
entries() { tar -tvf "$1/driver.pkg/Payload" | awk '{print $1,$3,$4,$5,$NF}'; }

# A finished driver's stand-in: the compiled driver with a file in the
# firmware's place, signed ad hoc as kit.sh finish does.
ditto build/kit/DSDAC.driver "$work/DSDAC.driver"
echo "a stand-in for KORG's firmware, for the tests" > "$work/DSDAC.driver/Contents/Resources/KORGUA"
xattr -cr "$work/DSDAC.driver"
codesign --force --sign - "$work/DSDAC.driver" 2>/dev/null

# The package as made where attributes can be cleared.
"$kit" package "$work/DSDAC.driver" "$work/plain.pkg" > /dev/null 2> "$work/plain.err" || fail "package failed: $(tail -3 "$work/plain.err")"
grep -q 'taken out' "$work/plain.err" && fail "a payload without ._ files was rewritten"

# Attributes that stay: every file of the driver has one, and xattr clears nothing.
mkdir "$work/stuck-tools"
cat > "$work/stuck-tools/xattr" <<'TOOL'
#!/bin/bash
# An xattr that cannot clear: it lists as the real one and leaves the rest undone.
for argument; do [[ $argument == -*c* ]] && exit 0; done
exec /usr/bin/xattr "$@"
TOOL
chmod +x "$work/stuck-tools/xattr"
find "$work/DSDAC.driver" -exec /usr/bin/xattr -w local.dsdac100.test stays {} +
DSDAC_KIT_TOOLS="$work/stuck-tools" "$kit" package "$work/DSDAC.driver" "$work/stuck.pkg" > /dev/null 2> "$work/stuck.err" ||
    fail "package failed where attributes cannot be cleared: $(tail -5 "$work/stuck.err")"
grep -q 'taken out' "$work/stuck.err" || fail "the attributes did not stay: the test tests nothing"
grep -q 'local.dsdac100.test' "$work/stuck.err" || fail "the attributes that stayed are not named"
pkgutil --payload-files "$work/stuck.pkg" | grep -q '/\._' && fail "the package holds ._ files"
# The same package as where they could be cleared: the same entries, bill of
# materials and package description, and the same files once installed.
pkgutil --expand "$work/plain.pkg" "$work/plain" && pkgutil --expand "$work/stuck.pkg" "$work/stuck"
entries "$work/plain" > "$work/plain.entries" && entries "$work/stuck" > "$work/stuck.entries"
grep -q 'DSDAC.driver/Contents/Resources/KORGUA$' "$work/plain.entries" || fail "the payload's entries could not be listed"
diff "$work/plain.entries" "$work/stuck.entries" || fail "the payload's entries differ"
lsbom "$work/plain/driver.pkg/Bom" > "$work/plain.bom" && lsbom "$work/stuck/driver.pkg/Bom" > "$work/stuck.bom"
[[ -s "$work/plain.bom" ]] && diff "$work/plain.bom" "$work/stuck.bom" || fail "the bill of materials differs"
diff "$work/plain/driver.pkg/PackageInfo" "$work/stuck/driver.pkg/PackageInfo" || fail "the package description differs"
diff "$work/plain/Distribution" "$work/stuck/Distribution" || fail "the distribution differs"
pkgutil --expand-full "$work/stuck.pkg" "$work/installed"
diff -r "$work/DSDAC.driver" "$work/installed/driver.pkg/Payload/DSDAC.driver" || fail "the installed files differ from the driver"
codesign --verify --strict --all-architectures "$work/installed/driver.pkg/Payload/DSDAC.driver" || fail "the installed driver's signature"
/usr/bin/xattr -r "$work/installed" | grep -q local.dsdac100.test && fail "the attribute came through the package"

# A driver that cannot be packaged (no firmware, not signed): status 12, no package.
status=0
"$kit" package build/kit/DSDAC.driver "$work/none.pkg" > /dev/null 2> "$work/none.err" || status=$?
[[ $status -eq 12 && ! -e "$work/none.pkg" ]] || fail "a driver that cannot be packaged: status $status"

# An image that cannot be ejected: said, with the place, and the folder it is
# mounted in stays. (The stand-in image holds no firmware: status 11.)
mkdir "$work/busy-tools"
cat > "$work/busy-tools/hdiutil" <<'TOOL'
#!/bin/bash
# An hdiutil whose images mount (as an empty folder) and never eject.
if [[ $1 == attach ]]; then exit 0; fi
echo "hdiutil: couldn't unmount: Resource busy" >&2
exit 16
TOOL
chmod +x "$work/busy-tools/hdiutil"
echo "not a disk image" > "$work/other.dmg"
status=0
DSDAC_KIT_TOOLS="$work/busy-tools" "$kit" firmware "$work/other.dmg" "$work/KORGUA" > /dev/null 2> "$work/busy.err" || status=$?
[[ $status -eq 11 && ! -e "$work/KORGUA" ]] || fail "an image without the firmware: status $status"
grep -q 'could not be ejected' "$work/busy.err" && grep -q 'Resource busy' "$work/busy.err" || fail "the failed eject is not reported"
left=$(sed -n 's/.*after that the folder \(.*\) can be deleted\.$/\1/p' "$work/busy.err")
[[ -n $left && -d "$left/image" ]] || fail "the folder of an image still mounted was removed"
rm -rf "$left"

# With KORG's image: from the image to the installer, as the installer app
# does, where the image cannot be ejected either. The installer is made all
# the same, the failure is said, and the image is left mounted (and ejected here).
if [[ -f $image ]]; then
    mkdir "$work/real-tools"
    cat > "$work/real-tools/hdiutil" <<'TOOL'
#!/bin/bash
# The real hdiutil, but its images never eject.
if [[ $1 == detach ]]; then echo "hdiutil: couldn't unmount: Resource busy" >&2; exit 16; fi
exec /usr/bin/hdiutil "$@"
TOOL
    chmod +x "$work/real-tools/hdiutil"
    ln -s "$work/stuck-tools/xattr" "$work/real-tools/xattr"
    status=0
    DSDAC_KIT_TOOLS="$work/real-tools" "$kit" installer "$image" build/kit/DSDAC.driver "$work/real.pkg" > /dev/null 2> "$work/real.err" || status=$?
    left=$(sed -n 's/.*after that the folder \(.*\) can be deleted\.$/\1/p' "$work/real.err")
    if [[ -n $left ]]; then /usr/bin/hdiutil detach -force "$left/image" > /dev/null 2>&1 || true; rm -rf "$left"; fi
    [[ $status -eq 0 && -f "$work/real.pkg" ]] || fail "from KORG's image: status $status: $(tail -5 "$work/real.err")"
    [[ -n $left ]] && grep -q 'could not be ejected' "$work/real.err" || fail "from KORG's image: the failed eject is not reported"
    pkgutil --payload-files "$work/real.pkg" | grep -q '/\._' && fail "from KORG's image: the package holds ._ files"
    pkgutil --expand-full "$work/real.pkg" "$work/real"
    codesign --verify --strict --all-architectures "$work/real/driver.pkg/Payload/DSDAC.driver" || fail "from KORG's image: the signature"
    "$kit" verify "$work/real/driver.pkg/Payload/DSDAC.driver/Contents/Resources/KORGUA" || fail "from KORG's image: the firmware"
    echo "kit.sh: attributes that stay, a driver that cannot be packaged, an image that cannot be ejected; and from KORG's image to the installer"
else
    echo "kit.sh: attributes that stay, a driver that cannot be packaged, an image that cannot be ejected (KORG's image is not here: the whole way was not run)"
fi
