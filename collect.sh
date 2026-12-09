#!/bin/bash
# collect.sh - one command, one dump: everything needed to judge a lab boot.
#
# Every test boot here costs a manual power cycle, so one boot must never be spent on a single
# question. This gathers the whole picture into ../../logs/collect-<timestamp>/ and prints the lines
# that decide the next step. Read-only: it writes nothing to the ESP and changes no config.
#
#   ./collect.sh            capture everything
#   ./collect.sh --quick    skip the slow unified-log queries (still captures everything else)
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
OUT="$HERE/../../logs/collect-$(date +%Y%m%d-%H%M%S)"
ESP="/Volumes/NO NAME"
QUICK=0
[ "${1:-}" = "--quick" ] && QUICK=1

mkdir -p "$OUT" || { echo "cannot create $OUT"; exit 1; }
say() { printf '%s\n' "$*"; }
sec() { printf '%s\n' "$*" >>"$OUT/$1"; }

say "collecting into $OUT"

# --- 1. this boot ------------------------------------------------------------------------------
{
    date
    uptime
    say "boottime: $(sysctl -n kern.boottime)"
    say "boot-args: $(nvram boot-args 2>/dev/null | sed 's/^boot-args[[:space:]]*//')"
    say "csr-active-config: $(nvram csr-active-config 2>/dev/null | sed 's/^csr-active-config[[:space:]]*//')"
    say "SIP: $(csrutil status 2>&1 | head -1)"
    say ""
    say "previous shutdown cause:"
    log show --start "$(sysctl -n kern.boottime | awk '{print $4}' | tr -d ',')" 2>/dev/null \
        | grep -m3 "shutdown cause" | sed 's/^/  /'
} >"$OUT/boot.txt" 2>&1

# --- 2. what actually loaded -------------------------------------------------------------------
{
    say "== AMFI / Lilu"
    kmutil showloaded --list-only 2>/dev/null | grep -iE "amfi|lilu" | sed 's/^/  /'
    say ""
    say "== AMFIPresence on the ESP and in the build"
    for p in "$ESP/EFI/OC/Kexts/AMFIPresence.kext" "$HERE/build/AMFIPresence.kext" \
             "$HERE/../../efi/oc/Kexts/AMFIPresence.kext"; do
        [ -d "$p" ] || { say "  $p MISSING"; continue; }
        say "  $p"
        say "    version: $(plutil -p "$p/Contents/Info.plist" 2>/dev/null | awk -F'"' '/CFBundleShortVersionString/{print $4}')"
        say "    sha256:  $(shasum -a 256 "$p/Contents/MacOS/AMFIPresence" 2>/dev/null | cut -c1-16)"
    done
} >"$OUT/kext.txt" 2>&1

# --- 3. the plugin's own report (the whole point) ----------------------------------------------
{
    say "== ioreg properties"
    ioreg -n AMFIPresence -r -d 1 -l 2>/dev/null | sed -n 's/^ *"\([A-Za-z0-9-]*\)" = \(.*\)$/  \1 = \2/p'
    say ""
    say "== NVRAM channel"
    nvram -p 2>/dev/null | grep -E '^amfipresence-' | tr '\t' ' ' | sed 's/^/  /'
    [ -n "$(nvram -p 2>/dev/null | grep -E '^amfipresence-')" ] || say "  (empty)"
} >"$OUT/plugin.txt" 2>&1

# --- 4. the lab's own verdicts -----------------------------------------------------------------
{
    say "===== lab.sh diag"
    "$HERE/lab.sh" diag 2>&1
    say ""
    say "===== lab.sh probe"
    "$HERE/lab.sh" probe 2>&1
    say ""
    say "===== lab.sh status"
    "$HERE/lab.sh" status 2>&1
} >"$OUT/lab.txt" 2>&1

# --- 5. ESP state, config, OpenCore log --------------------------------------------------------
{
    say "== mount"
    mount | grep -i "disk0s1" || say "  ESP not mounted"
    df -h "$ESP" 2>/dev/null | tail -1 | sed 's/^/  /'
    say ""
    say "== efi-sync"
    "$HERE/../efi-sync.sh" check 2>&1 | head -4 | sed 's/^/  /'
    "$HERE/../efi-sync.sh" verify 2>&1 | sed 's/^/  /'
    say ""
    say "== boot-args + debug on the ESP config"
    if [ -f "$ESP/EFI/OC/config.plist" ]; then
        say "  boot-args: $(/usr/libexec/PlistBuddy -c 'Print :NVRAM:Add:7C436110-AB2A-4BBB-A880-FE41995C9F82:boot-args' "$ESP/EFI/OC/config.plist" 2>/dev/null)"
        say "  debug Target=$(/usr/libexec/PlistBuddy -c 'Print :Misc:Debug:Target' "$ESP/EFI/OC/config.plist" 2>/dev/null) LogPath=$(/usr/libexec/PlistBuddy -c 'Print :Misc:Debug:LogPath' "$ESP/EFI/OC/config.plist" 2>/dev/null)"
        say "  AMFI entries:"
        python3 - "$ESP/EFI/OC/config.plist" <<'PY' 2>&1 | sed 's/^/    /'
import plistlib, sys
c = plistlib.load(open(sys.argv[1], 'rb'))
for k in c['Kernel']['Add']:
    if 'AMFI' in k['BundlePath']:
        print(k['BundlePath'], 'enabled=%s' % k['Enabled'], 'MaxKernel=%r' % k.get('MaxKernel'))
PY
    else
        say "  missing: $ESP/EFI/OC/config.plist"
    fi
    say ""
    say "== OpenCore log"
    for f in "$ESP/EFI/OC"/opencore-*.txt; do
        [ -f "$f" ] || continue
        say "  found $f ($(wc -l <"$f" | tr -d ' ') lines)"
        cp "$f" "$OUT/OpenCore-$(basename "$f")"
    done
    [ -n "$(ls "$ESP/EFI/OC"/opencore-*.txt 2>/dev/null)" ] || say "  none (OC never wrote one: either it was not told to, or the failure was before it)"
} >"$OUT/esp.txt" 2>&1

# --- 6. crashes and reports since this boot ----------------------------------------------------
BOOT_TS=$(sysctl -n kern.boottime | awk '{print $4}' | tr -d ',')
{
    say "== panic / WindowServer reports newer than this boot ($BOOT_TS)"
    for f in /Library/Logs/DiagnosticReports/*; do
        [ -f "$f" ] || continue
        m=$(stat -f %m "$f" 2>/dev/null || echo 0)
        [ "$m" -ge "${BOOT_TS:-0}" ] || continue
        say "  $(date -r "$m" '+%H:%M:%S') $(basename "$f")"
    done
    say ""
    say "== any panic files at all"
    ls -lat /Library/Logs/DiagnosticReports/*.panic* 2>/dev/null | head -5 | sed 's/^/  /' || say "  none"
} >"$OUT/crashes.txt" 2>&1

# --- 7. unified log slices (slow; skipped by --quick) ------------------------------------------
if [ "$QUICK" = 0 ]; then
    {
        say "== tccd (prompt policy / grants)"
        log show --last 30m --predicate 'process == "tccd"' --style compact 2>/dev/null \
            | grep -iE "prompt|denied|grant|platform|authValue|policy" | tail -80 | sed 's/^/  /'
    } >"$OUT/tccd.txt" 2>&1

    {
        say "== kernel AMFI / amfipresence messages"
        log show --last 30m --predicate 'process == "kernel" AND (eventMessage CONTAINS[c] "amfi" OR eventMessage CONTAINS[c] "AMFIPresence")' --style compact 2>/dev/null \
            | tail -60 | sed 's/^/  /'
    } >"$OUT/amfi-log.txt" 2>&1
fi

# --- 8. GPU sanity (the thing a bad route would break) -----------------------------------------
{
    say "== loaded GPU stack"
    kmutil showloaded --list-only 2>/dev/null | grep -iE "nvrm|nvaccel|nvda|whatever|smcnvidia" | sed 's/^/  /'
    say ""
    say "== display / WindowServer state"
    ioreg -l 2>/dev/null | grep -c "NVDisplayPipe" | sed 's/^/  NVDisplayPipe nodes: /'
    say "  WindowServer running: $(pgrep -x WindowServer >/dev/null && echo yes || echo no)"
} >"$OUT/gpu.txt" 2>&1

# --- 9. summary ---------------------------------------------------------------------------------
{
    say "collect: $OUT"
    say ""
    say "plugin alive : $(kmutil showloaded --list-only 2>/dev/null | grep -c 'com.awesomenull.fakedamfi')"
    ioreg -n AMFIPresence -r -d 1 2>/dev/null \
        | sed -n 's/^ *"\(VersionInfo\|ProbeReached\|InitRan\|Stage\|stage\|args\|mode\|diag\|prompt\|csops\|patcher\|lv-kernel\|lv-amfi-30\|lv-amfi-29\|History\|flush\)" = \(.*\)$/  \1 = \2/p'
    say ""
    say "files: $(ls "$OUT" | tr '\n' ' ')"
} >"$OUT/summary.txt" 2>&1

cat "$OUT/summary.txt"
