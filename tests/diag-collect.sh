#!/bin/bash
# `dsdac-diag collect`: a report is named only when it is there and whole.
# No driver and no DAC are needed (the report is then of a Mac without them).
set -euo pipefail
cd "$(dirname "$0")/.."
diag=$PWD/build/dsdac-diag
work=$(mktemp -d)
trap 'chmod -R u+w "$work" 2>/dev/null; rm -rf "$work"' EXIT
fail() { echo "diag-collect: $1" >&2; exit 1; }

# Two collections started together, into one place: two reports, both whole,
# each for the user alone.
mkdir "$work/both"
"$diag" collect --minutes 1 --out "$work/both" > "$work/a.out" 2> "$work/a.err" & first=$!
"$diag" collect --minutes 1 --out "$work/both" > "$work/b.out" 2> "$work/b.err" & second=$!
wait $first || fail "the first of two collections failed: $(tail -3 "$work/a.err")"
wait $second || fail "the second of two collections failed: $(tail -3 "$work/b.err")"
[[ $(sed -n 1p "$work/a.out") != "$(sed -n 1p "$work/b.out")" ]] || fail "two collections share a folder"
for out in "$work/a.out" "$work/b.out"; do
    dir=$(sed -n 1p "$out"); zip=$(sed -n 2p "$out")
    [[ -d $dir && -f $zip ]] || fail "a report that was named is not there"
    [[ $(stat -f %Lp "$dir") == 700 && $(stat -f %Lp "$zip") == 600 ]] || fail "a report is not private"
    unzip -tqq "$zip" || fail "a report's ZIP is not whole"
    for file in diagnostics.json audio-system.json summary.md; do
        zipinfo -1 "$zip" | grep -qx "$(basename "$dir")/$file" || fail "a report's ZIP lacks $file"
    done
done
[[ $(ls "$work/both" | wc -l) -eq 4 ]] || fail "two collections left other than two folders and two ZIPs"

# A place that cannot be written: a failure, and nothing is named.
mkdir "$work/locked"; chmod 500 "$work/locked"
if "$diag" collect --minutes 1 --out "$work/locked" > "$work/c.out" 2> "$work/c.err"; then fail "a report in a read-only folder was reported as made"; fi
[[ ! -s "$work/c.out" ]] || fail "a report that was not made was named"
grep -q -- '--out' "$work/c.err" || fail "the failure does not say what to do"
if "$diag" collect --minutes 1 --out /dev/null/report > "$work/d.out" 2>/dev/null; then fail "a report under a file was reported as made"; fi

# A part that can be missed (a log) cannot be written: the report is made and says what it lacks.
mkdir "$work/part"
DSDAC_DIAG_FAIL_WRITE=usb.txt "$diag" collect --minutes 1 --out "$work/part" > "$work/e.out" 2> "$work/e.err" || fail "a report without usb.txt failed"
grep -q 'Missing from the report.*usb.txt' "$work/e.err" || fail "the missing part is not listed"
zipinfo -1 "$(sed -n 2p "$work/e.out")" | grep -q '/missing.txt$' || fail "the report does not say what it lacks"

# A part a report cannot do without: a failure, no ZIP, and where the rest is.
mkdir "$work/need"
if DSDAC_DIAG_FAIL_WRITE=summary.md "$diag" collect --minutes 1 --out "$work/need" > "$work/f.out" 2> "$work/f.err"; then fail "a report without its summary was reported as made"; fi
[[ ! -s "$work/f.out" ]] || fail "a report without its summary was named"
ls "$work/need" | grep -q '\.zip$' && fail "a report without its summary got a ZIP"
grep -q 'not complete' "$work/f.err" || fail "the failure does not say the report is incomplete"
echo "dsdac-diag collect: two at once, a read-only place, a missing part and a missing summary"
