#!/bin/bash
# The driver (build/DSDAC.driver) and its installer (dist/DS-DAC-100.pkg):
# the compiled driver (`make driver`), with KORG's firmware put in and signed.
set -euo pipefail
cd "$(dirname "$0")/.."
scripts/firmware.sh
rm -rf build/DSDAC.driver
ditto build/kit/DSDAC.driver build/DSDAC.driver
scripts/kit.sh finish build/DSDAC.driver build/resources/KORGUA
scripts/kit.sh package build/DSDAC.driver dist/DS-DAC-100.pkg
