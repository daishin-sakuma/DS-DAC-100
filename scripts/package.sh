#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scripts/build-driver.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/root" dist
ditto build/DSDAC.driver "$work/root/DSDAC.driver"
pkgbuild --root "$work/root" --component-plist /dev/stdin --identifier local.dsdac100.driver.pkg \
    --version 0.3.16 --ownership recommended --install-location /Library/Audio/Plug-Ins/HAL \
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
productbuild --product "$work/requirements.plist" --package "$work/driver.pkg" dist/DS-DAC-100.pkg
pkgutil --payload-files dist/DS-DAC-100.pkg
