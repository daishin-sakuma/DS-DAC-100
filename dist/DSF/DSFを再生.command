#!/bin/bash
set -eu
cd "$(dirname "$0")"
f=$(osascript -e 'POSIX path of (choose file with prompt "DS-DAC-100で再生するステレオDSFファイルを選択")') || exit 0
exec ./play-file "/Library/Audio/Plug-Ins/HAL/DSDAC.driver/Contents/Resources/KORGUA" "$f"
