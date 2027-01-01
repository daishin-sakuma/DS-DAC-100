#!/bin/bash
# KORG's firmware, taken once from KORG's installer in the project folder.
set -euo pipefail
cd "$(dirname "$0")/.."
scripts/kit.sh verify build/resources/KORGUA && exit 0
scripts/kit.sh firmware AudioGate4_and_USBAudioDevice_Setup_r4.dmg build/resources/KORGUA
