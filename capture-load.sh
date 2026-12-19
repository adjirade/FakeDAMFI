#!/bin/bash
# capture-load.sh - collect what the firmware and the kernel said about AMFIPresence at the last boot.
#
# Run it after the debug boot:  bash driver/fakedamfi/capture-load.sh
#
# What it reads:
#   - the OpenCore log on the ESP (Misc>Debug>Target=67 writes opencore-*.txt to the ESP root)
#   - the kext list, verify.sh, and the unified log for this boot
#   - the kernel debug lines, if the unified log kept any (macOS 26 has no dmesg)
# Everything goes to driver/fakedamfi/logs/load-<date>.txt and to the screen.
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
OUT="$HERE/logs/load-$(date +%Y%m%d-%H%M).txt"
mkdir -p "$HERE/logs"

say() { printf '%s\n' "$*"; }

{
    say "== capture $(date) =="
    say "boot args : $(nvram boot-args 2>/dev/null | sed 's/^boot-args[[:space:]]*//')"
    say "boot time : $(sysctl -n kern.boottime)"
    say

    say "== loaded now =="
    kmutil showloaded 2>/dev/null | grep -i -E "amfi|fakedamfi|vit9696.Lilu" || say "  (no AMFI/Lilu line)"
    say

    say "== verify.sh =="
    bash "$HERE/verify.sh" 2>&1 | sed 's/^/  /'
    say

    say "== unified log, this boot (info+debug) =="
    log show --last boot --info --debug --style compact \
        --predicate 'eventMessage CONTAINS[c] "amfipresence" OR eventMessage CONTAINS[c] "fakedamfi"' \
        2>/dev/null | tail -20 | sed 's/^/  /' || say "  (nothing)"
    say
    say "== kernel lines about kexts, this boot =="
    log show --last boot --info --debug --style compact \
        --predicate 'processImagePath == "kernel" AND eventMessage CONTAINS[c] "kext"' \
        2>/dev/null | tail -20 | sed 's/^/  /' || say "  (nothing)"
    say

    say "== OpenCore log =="
    found=0
    for esp in "/Volumes/NO NAME" /tmp/esp; do
        [ -d "$esp" ] || continue
        for f in "$esp"/opencore-*.txt; do
            [ -f "$f" ] || continue
            found=1
            say "  -- $f"
            # The injection and dependency lines are what decide this: they name the kext and the reason.
            grep -i -E "amfipresence|fakedamfi|kext|inject|depend" "$f" | tail -80 | sed 's/^/     /'
        done
    done
    [ "$found" = 1 ] || say "  (no opencore-*.txt on the ESP: Target was not applied, or the ESP was not mounted)"
    say

    say "== screen =="
    say "  If the kernel refused the kext, the reason is only on the -v screen at boot."
    say "  Photograph that screen, or read it back with:  nvram -p | grep -i panic"
} | tee "$OUT"

say
say "saved: $OUT"
