#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scripts/build-driver.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/root" dist
ditto build/DSDAC.driver "$work/root/DSDAC.driver"
# The copies carry extended attributes again (macOS marks the files a build
# makes with com.apple.provenance), and pkgbuild would store each as a ._ file
# in the payload: on a Mac that does not take the attribute back, those would
# be left in the bundle as files its signature does not cover. Cleared on the
# copies (the signature does not include them), and checked in the payload.
xattr -cr "$work/root"
codesign --verify --strict --all-architectures "$work/root/DSDAC.driver"
# The package's version is the driver's.
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' src/Info.plist)
[[ $version =~ ^[0-9]+(\.[0-9]+)+$ ]] || { echo "src/Info.plist: no version" >&2; exit 1; }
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
cat > "$work/requirements.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>arch</key><array><string>arm64</string><string>x86_64</string></array><key>os</key><array><string>10.15</string></array></dict></plist>
PLIST
productbuild --product "$work/requirements.plist" --package "$work/driver.pkg" "$work/DS-DAC-100.pkg"
payload=$(pkgutil --payload-files "$work/DS-DAC-100.pkg")
if grep -q '/\._' <<<"$payload"; then
    echo "The installer's payload holds ._ files (extended attributes on the driver's files):" >&2
    grep '/\._' <<<"$payload" >&2
    exit 1
fi
# In place only once it has passed: a failed build leaves no installer behind.
mv -f "$work/DS-DAC-100.pkg" dist/DS-DAC-100.pkg
echo "$payload"
