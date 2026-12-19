#!/bin/bash
# verify-amfipresence.sh - fail loudly if the AMFIPresence data patch did not land.
#
# Why: the 1.8.3 build published "shape-mismatch" for weeks while the machine looked fine, and a
# "not-found" in the registry is easy to miss. This reads the status the kext publishes and exits
# non-zero when TCC hardening was not written.
#
#   ./verify-amfipresence.sh          # check only
#   ./verify-amfipresence.sh --verbose
set -uo pipefail
bad=0
verbose=${1:-}

say() { printf '%s\n' "$*"; }
fail() { printf 'FAIL: %s\n' "$*"; bad=1; }

loaded=$(kextstat 2>/dev/null | grep -i fakedamfi)
[ -n "$loaded" ] || fail "com.awesomenull.fakedamfi is not loaded"
[ -n "$loaded" ] && say "kext: $loaded"

args=$(nvram boot-args 2>/dev/null)
for flag in amfi=0x80 amfi_get_out_of_my_way=0x1 amfipresence=0x2; do
    case " $args " in
    *" $flag "*) ;;
    *) fail "boot-args is missing $flag" ;;
    esac
done

status=$(ioreg -rc AMFIPresence -l -w0 2>/dev/null)
tcc=$(printf '%s' "$status" | sed -n 's/.*"tcc" = "\(.*\)"/\1/p')
icloud=$(printf '%s' "$status" | sed -n 's/.*"icloud" = "\(.*\)"/\1/p')
img=$(printf '%s' "$status" | sed -n 's/.*"img" = "\(.*\)"/\1/p')

say "tcc:    ${tcc:-<tidak ada>}"
say "icloud: ${icloud:-<tidak ada>}"

case "$tcc" in
ok*) say "TCC hardening ditulis: $tcc" ;;
*) fail "TCC hardening tidak tertulis (${tcc:-kosong})" ;;
esac

# iCloud: the patch is attempted from init(), but the registry copy is written by probe(), and probe()
# runs before init() on 25.6.0 (1.9.4 cannot publish from processKext - that write stalled the boot).
# So an empty slot is the normal, expected reading unless the opt-in publisher is on. Only then does
# an empty slot mean the patch itself failed.
diag=$(printf '%s' "$status" | sed -n 's/.*"diag" = "\(.*\)"/\1/p')
case "$diag" in
*"no amfipresence_diag"*|*"off"*|"")
    say "icloud: patch dicoba dari init(), hasilnya tidak terlihat di registry (probe() jalan lebih dulu)" ;;
*)
    case "$icloud" in
    ok*) say "iCloud hardening ditulis: $icloud" ;;
    *) fail "iCloud hardening gagal: ${icloud:-kosong} (img: ${img:-kosong})" ;;
    esac
    ;;
esac

if [ "$verbose" = "--verbose" ] && [ -n "$img" ]; then
    say "img:    $img"
fi

if [ "$bad" -eq 0 ]; then
    say "OK: AMFIPresence 1.9.4 menambal TCC (dan iCloud bila publisher menyala)"
fi

exit "$bad"
