#!/bin/bash
# lab.sh - choose the AMFI bitmask the next boot gets, and measure what it did.
#
# Background. This machine boots with `amfi=0x80 amfi_get_out_of_my_way=0x1`. 0x80 is
# AMFI_ALLOW_EVERYTHING: it disables signature enforcement *and* library validation, which is why the
# patched NVIDIA stack loads - and, per OpenCore Legacy Patcher's reversed bitmask table, why TCC
# prompts die: the kernel then tags every non-Apple binary CS_PLATFORM_BINARY and tccd answers
# "CS_PLATFORM_BINARY set but not AppleSigned; prompt policy is Deny".
#
# The bits that matter here (names from OCLP's datasets/amfi_data.py, reversed from AMFI itself):
#   0x02 AMFI_ALLOW_INVALID_SIGNATURE  reduce signature enforcement (alt amfi_allow_any_signature=0x1)
#   0x04 AMFI_LV_ENFORCE_THIRD_PARTY   do NOT mark external binaries as platform binaries
#   0x80 AMFI_ALLOW_EVERYTHING         disable sig enforcement and LV (alt amfi_get_out_of_my_way=0x1)
#
# So there is a mask nobody has tried on this machine: keep everything 0x80 allows, add 0x04, and the
# CS_PLATFORM_BINARY tag should disappear while the GPU stack keeps loading. If that is true, TCC
# prompts come back with no kernel patching at all. That hypothesis is what this lab exists to test.
#
#   ./lab.sh status                what this boot runs, how it scores, and what the probe says
#   ./lab.sh probe                 build csflags and report this process's code-signing flags
#   ./lab.sh lv                    what the kext published about its LV routes (needs 1.2.0)
#   ./lab.sh diag                  loaded build + what it published, in one screen (read-only)
#   ./lab.sh set <profile>         rewrite the amfi tokens in the repo config (no ESP write)
#   ./lab.sh set <profile> --apply write them to the mounted ESP too, then verify
#   ./lab.sh restore [--apply]     back to the proven baseline
#
# Profiles: baseline | nomark | no-outofway | sig-lite | amfi-on (see profile_args below).
# `amfi-on` needs AMFIPass.kext on: ./lab.sh agents on   (and agents off returns to the gated state).
# Nothing here reboots the machine: after `--apply` the next boot belongs to the chosen profile, and
# `status` after that boot is the measurement. Restore is one command away.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
CONFIG="$HERE/../../efi/oc/config.plist"
SYNC="$HERE/../efi-sync.sh"
bad=0

say() { printf '%s\n' "$*"; }
fail() { printf 'FAIL: %s\n' "$*" >&2; bad=1; }

# --- bitmask decoding -------------------------------------------------------------------------
decode_mask() {   # $1 = 0xNN -> human readable
    python3 - "$1" <<'PY'
import sys
names = {
    0x01: 'ALLOW_TASK_FOR_PID',
    0x02: 'ALLOW_INVALID_SIGNATURE',
    0x04: 'LV_ENFORCE_THIRD_PARTY (documented "do not mark as platform binary"; no effect on 25.6.0)',
    0x08: 'UNKNOWN_1', 0x10: 'UNKNOWN_2', 0x20: 'UNKNOWN_3', 0x40: 'UNKNOWN_4',
    0x80: 'ALLOW_EVERYTHING (breaks TCC prompts)',
}
raw = sys.argv[1].strip()
try:
    mask = int(raw, 0)
except ValueError:
    print(f'   mask {raw!r} is not a number'); sys.exit(0)
print(f'   mask {raw} = 0x{mask:02x}')
for bit in sorted(names):
    if mask & bit:
        print(f'     0x{bit:02x} {names[bit]}')
if mask & 0x80:
    print('   -> 0x80 present: expect CS_PLATFORM_BINARY tagging and no privacy prompts')
PY
}

amfi_tokens() {   # the amfi-related tokens of the live boot-args
    nvram boot-args 2>/dev/null | sed 's/^boot-args[[:space:]]*//' \
        | tr ' ' '\n' | grep -E '^(-?amfipassbeta|amfi_[a-z_]+=|amfi=|amfipresence=)' | tr '\n' ' '
}

profile_args() {
    case "$1" in
        baseline)    printf '%s' 'amfi=0x80 amfi_get_out_of_my_way=0x1' ;;
        nomark)      printf '%s' 'amfi=0x84 amfi_get_out_of_my_way=0x1' ;;
        no-outofway) printf '%s' 'amfi=0x80' ;;
        sig-lite)    printf '%s' 'amfi=0x6' ;;
        amfi-on)     printf '%s' 'amfi=0x2 amfi_unrestricted_local_signing=0x1 pmap_cs_unrestricted_local_signing=0x1' ;;
        lv-safe)     printf '%s' 'amfi=0x84 amfi_get_out_of_my_way=0x1 amfipresence=0x9' ;;
        prompt-on)   printf '%s' 'amfi=0x84 amfi_get_out_of_my_way=0x1 amfipresence=0x1' ;;
        answers)     printf '%s' 'amfi=0x84 amfi_get_out_of_my_way=0x1 amfipresence=0x19' ;;
        report)      printf '%s' 'amfi=0x84 amfi_get_out_of_my_way=0x1 amfipresence=0x4' ;;
        report-diag) printf '%s' 'amfi=0x84 amfi_get_out_of_my_way=0x1 amfipresence=0x4 amfipresence_diag=1' ;;
        lv-on)       printf '%s' 'amfi=0x2 amfi_unrestricted_local_signing=0x1 pmap_cs_unrestricted_local_signing=0x1 amfipresence=0x9' ;;
        *) return 1 ;;
    esac
}

profile_note() {
    case "$1" in
        baseline)
            say "  the proven boot: everything loads, no privacy prompts (CS_PLATFORM_BINARY)" ;;
        nomark)
            say "  keeps 0x80 and adds 0x04 (do not mark external binaries as platform binaries):"
            say "  the smallest possible change, and the one most likely to bring TCC prompts back" ;;
        no-outofway)
            say "  0x80 alone, without amfi_get_out_of_my_way=0x1 (documented as the same switch):"
            say "  tests whether the extra token is what causes the platform-binary tagging" ;;
        sig-lite)
            say "  0x02|0x04 with no 0x80 at all - AMFI stays mostly on. Most likely to break the"
            say "  NVIDIA userland bundles, so try it last" ;;
        amfi-on)
            say "  no 0x80 at all: 0x02 relaxes signature checks, and the two local-signing switches lift"
            say "  the pmap check that refuses ad-hoc bundles ('mapped file is not a platform binary')."
            say "  Requires AMFIPass.kext on (./lab.sh agents on)."
            say "  PROVEN BROKEN 2026-12-06: AMFIPass 1.4.1 loads but its library-validation patch does"
            say "  not take on kernel 25.6.0, so WindowServer aborts at display init. Refused unless --force." ;;
        report)
            say "  report only (amfipresence=0x4): the plugin arms its publisher and reports whether the"
            say "  patcher-load callback fires and resolves _csops/_copyin, and installs no hook at all."
            say "  This is the boot that proves activation without risking a patched kernel." ;;
        report-diag)
            say "  report + the delayed publisher (amfipresence_diag=1). Since 1.5.1 the seven"
            say "  thread_calls (5..120s) are opt-in: 1.5.0 armed them on the first boot whose guard"
            say "  passed and hung before login without a panic. Use this profile only on a boot you are"
            say "  willing to power-cycle; 'report' alone is the safe one." ;;
        lv-safe)
            say "  step 1 of the LV patch: today's working mask (0x84) plus amfipresence=0x9, which only"
            say "  asks the kext to route mac_file_check_library_validation. 0x80 already disables LV, so"
            say "  this boot must behave exactly like the current one - it proves the kernel route does"
            say "  not break anything before the 0x02-only test." ;;
        prompt-on)
            say "  the safe route to prompts: mask stays 0x84 (GPU proven), and amfipresence=0x11 asks the"
            say "  kext to hide CS_PLATFORM_BINARY from csops(), which is where tccd reads the tag behind"
            say "  'prompt policy is Deny'. No 0x02, no library-validation hook, no display risk."
            say "  Judge it with ./lab.sh probe: 'normal third-party' means the tag is gone, then try an app"
            say "  that has no grant yet and watch for the real dialog." ;;
        answers)
            say "  the measurement boot: mask stays 0x84 (GPU proven) and amfipresence=0x19 turns on TCC"
            say "  hardening + the LV routes + the csops route at once, only to read what each one reported."
            say "  0x80 already disables LV, so a working LV hook cannot change behaviour here - this boot"
            say "  is exactly as safe as lv-safe, and it answers 'are the routes installed?' before anyone"
            say "  risks a 0x02 boot." ;;
        lv-on)
            say "  the same 0x02 mask, but AMFIPass is replaced by AMFIPresence's own hook of the kernel's"
            say "  mac_file_check_library_validation(): library validation returns allow for every map,"
            say "  so WindowServer can load the ad-hoc Metal bundle while AMFI stops tagging third-party"
            say "  binaries as platform binaries - which is what kills the TCC prompts."
            say "  amfipresence=0x9 requests TCC hardening + the LV hook explicitly."
            say "  PROVEN BROKEN 2026-12-06 09:25: the kext loaded, the route installed, WindowServer still"
            say "  aborted 5x because the rejecting code is AMFI's own static copy of the check." ;;
    esac
}

# --- probe -------------------------------------------------------------------------------------
cmd_probe() {
    local src="$HERE/csflags.c" bin="/tmp/amfi-csflags"
    [ -f "$src" ] || { fail "csflags.c missing"; return; }
    command -v clang >/dev/null 2>&1 || { fail "clang not found (Command Line Tools required)"; return; }
    clang -O0 -o "$bin" "$src" 2>/dev/null || { fail "could not build csflags"; return; }
    codesign --force --sign - --timestamp=none "$bin" >/dev/null 2>&1
    "$bin"
}

# --- status ------------------------------------------------------------------------------------
cmd_status() {
    local tokens line mask
    say "== this boot"
    tokens=$(amfi_tokens)
    say "amfi tokens: ${tokens:-none}"
    mask=$(printf '%s' "$tokens" | tr ' ' '\n' | sed -n 's/^amfi=//p' | head -1)
    if [ -n "$mask" ]; then
        decode_mask "$mask"
    else
        say "   no amfi= token: AMFI is at its default mask"
    fi

    say ""
    say "== layers"
    case "$(kmutil showloaded --list-only 2>/dev/null)" in
        *com.awesomenull.fakedamfi*) say "ok   AMFIPresence loaded" ;;
        # 2026-12-07: "AMFIPass loaded" is not a failure by itself - the proven boot of this machine is
        # the efi.zip EFI, which carries AMFIPass with amfi=0x80 and reaches the desktop. The panic
        # belongs to AMFIPass *without* the 0x80 bit, and the WindowServer check further down still
        # catches that signature, so the verdict here follows the mask instead of the kext name.
        *com.dhinakg.AMFIPass*)
            if [ -n "${mask:-}" ] && [ $(( mask & 0x80 )) -ne 0 ]; then
                say "ok   AMFIPass loaded with 0x80 (proven boot; WindowServer check below must stay clean)"
            else
                say "FAIL AMFIPass loaded without 0x80 (panicked this machine at display init)"
                bad=1
            fi ;;
        *)                           say "WARN AMFIPresence not loaded" ;;
    esac
    if [ -x "$SYNC" ] && [ -f /Volumes/NO\ NAME/EFI/OC/config.plist ]; then
        say "ok   ESP mounted; ./lab.sh set <profile> --apply is available"
    else
        say "note ESP not mounted (or efi-sync missing): set --apply would fail; mount disk0s1 first"
    fi

    say ""
    say "== probe (does a third-party ad-hoc binary still get tagged?)"
    cmd_probe

    say ""
    say "== display failures since boot"
    local boot now count newest
    # kern.boottime prints `{ sec = 1796518505, usec = 903197 } ...`; note that "usec = " also
    # contains "sec = ", so an `.*sec = ` regex captures the microseconds - take the field instead.
    boot=$(sysctl -n kern.boottime 2>/dev/null | awk '{print $4}' | tr -d ',')
    count=0
    newest=""
    if [ -n "$boot" ] && [ -d /Library/Logs/DiagnosticReports ]; then
        for f in /Library/Logs/DiagnosticReports/WindowServer-*.ips; do
            [ -f "$f" ] || continue
            now=$(stat -f %m "$f" 2>/dev/null || echo 0)
            [ "$now" -ge "${boot:-0}" ] || continue
            count=$((count + 1))
            [ -n "$newest" ] || newest=$(basename "$f")
        done
    fi
    if [ "$count" = 0 ]; then
        say "ok   no WindowServer abort since boot (display init survived this mask)"
    else
        say "FAIL $count WindowServer report(s) since boot, newest: $newest"
        say "     that is the AMFIPass failure signature (CoreDisplay_CreateDisplayForCGXDisplayDevice)"
        bad=1
    fi

    say ""
    say "== grants still honoured?"
    if "$HERE/../glance/glance.sh" preflight >/dev/null 2>&1; then
        say "ok   glance.sh preflight passes under this mask"
    else
        say "WARN preflight not clean: $("$HERE/../glance/glance.sh" preflight 2>&1 | grep -m1 '^FAIL\|^NOT READY\|^TCC')"
    fi

    say ""
    if [ "$bad" = 0 ]; then
        say "Next: if the probe says 'normal third-party' and there are no WindowServer reports, tccd will"
        say "prompt again - open System Settings > Privacy & Security and test a fresh app."
    else
        say "Something above failed; restore the known-good boot with: ./lab.sh restore --apply"
    fi
}

# --- writing the config ------------------------------------------------------------------------
cmd_set() {
    local profile=${1:-} apply=0 force=0
    [ "${2:-}" = "--apply" ] && apply=1
    [ "${3:-}" = "--force" ] && force=1
    local args
    args=$(profile_args "$profile") || { say "unknown profile '${profile:-}'"; say "profiles: baseline nomark no-outofway sig-lite amfi-on report report-diag prompt-on lv-safe lv-on answers"; bad=1; return; }
    [ -f "$CONFIG" ] || { fail "repo config not found: $CONFIG"; return; }
    say "profile: $profile -> $args"
    profile_note "$profile"
    # amfi-on was staged on 2026-12-06 and did not reach the login window. AMFIPass 1.4.1 loaded
    # (kernelmanagerd saw com.dhinakg.AMFIPass), but library validation still rejected the Metal
    # bundle: "mapping process is a platform binary, but mapped file is not". WindowServer aborted 3x
    # in CoreDisplay_CreateDisplayForCGXDisplayDevice. Until a mechanism that really turns LV off is
    # wired in, staging this profile only costs a boot; require an explicit --force.
    if [ "$profile" = "amfi-on" ] && [ "$force" = 0 ]; then
        say ""
        say "STOP: amfi-on is proven broken on this machine (2026-12-06, kernel 25.6.0)."
        say "      AMFIPass loaded, yet /Library/GPUBundles/NVMTLDriver.bundle was still rejected:"
        say "      'mapping process is a platform binary, but mapped file is not'"
        say "      -> 3 WindowServer aborts in CoreDisplay_CreateDisplayForCGXDisplayDevice, no login."
        say "      Evidence: efi/oc/config.plist.amfi-on-crash-20261206,"
        say "                /Library/Logs/DiagnosticReports/WindowServer-2026-12-06-084448.ips"
        say "      A retry with a different LV mechanism: ./lab.sh set amfi-on --apply --force"
        bad=1
        return
    fi

    # lv-on was staged and booted on 2026-12-06 09:25 and never reached the login window: five
    # WindowServer aborts between 09:25 and 09:26, the same signature as amfi-on. The kext did load
    # (com.awesomenull.fakedamfi 1.1.0), so the hook did not stop the rejection. Cause found by symbol
    # address: AMFI carries its own static copy of the check,
    # __Z30_file_check_library_validationP4procP8fileglobxxm @ ffffff8001b7afcc (right next to
    # ConfigurationSettings::enforceTCCEntitlementHardening, which prints the denial), and calls that
    # instead of the exported _mac_file_check_library_validation this kext routes.
    if [ "$profile" = "lv-on" ] && [ "$force" = 0 ]; then
        say ""
        say "STOP: lv-on is proven broken on this machine (2026-12-06 09:25 boot, kernel 25.6.0)."
        say "      AMFIPresence 1.1.0 loaded, yet WindowServer still aborted: 5 reports 09:25-09:26"
        say "      (/Library/Logs/DiagnosticReports/WindowServer-2026-12-06-0925*.ips)."
        say "      Cause: the rejecting code is AMFI's own static file_check_library_validation"
        say "      (__Z30_file_check_library_validationP4procP8fileglobxxm @ ffffff8001b7afcc),"
        say "      not the exported _mac_file_check_library_validation the kext hooks."
        say "      Staging it needs a kext that patches the AMFI-local function: --force to override."
        bad=1
        return
    fi

    # lv-on only works when the installed kext is the build that carries the LV hook: OpenCore loads
    # whatever binary is on the ESP, so a stale 1.0.0 there would silently boot into the same
    # WindowServer abort this profile exists to avoid.
    if [ "$profile" = "lv-on" ]; then
        local lvbin="$HERE/../../efi/oc/Kexts/AMFIPresence.kext/Contents/MacOS/AMFIPresence"
        if [ ! -f "$lvbin" ] || ! strings -a "$lvbin" | grep -q '_mac_file_check_library_validation' \
           || ! strings -a "$lvbin" | grep -q '__Z30_file_check_library_validation'; then
            say ""
            say "STOP: the AMFIPresence.kext in efi/oc/Kexts does not carry the LV hooks."
            say "      1.2.0 adds the private AMFI copies of the check; 1.1.0 (exported symbol only)"
            say "      was proven insufficient on 2026-12-06 09:25. Rebuild and install it:"
            say "      cd driver/fakedamfi && make && rsync -a --delete build/AMFIPresence.kext/ "
            say "        ../../efi/oc/Kexts/AMFIPresence.kext/ && ./driver/efi-sync.sh apply"
            bad=1
            return
        fi
        if ! python3 - "$CONFIG" <<'PY'
import plistlib, sys
cfg = plistlib.load(open(sys.argv[1], 'rb'))
entry = next((k for k in cfg['Kernel']['Add'] if k['BundlePath'] == 'AMFIPass.kext'), None)
# lv-on replaces AMFIPass; with a 0x02 mask the two kexts would fight over the same job.
sys.exit(0 if entry and not entry.get('Enabled') and entry.get('MaxKernel') else 1)
PY
        then
            say ""
            say "STOP: lv-on expects AMFIPass.kext disabled and gated. Run: ./lab.sh agents off"
            bad=1
            return
        fi
    fi

    # amfi-on without AMFIPass would remove the only thing that lets WindowServer map the ad-hoc Metal
    # bundles, so refuse to stage it in that state too.
    if [ "$profile" = "amfi-on" ]; then
        if ! python3 - "$CONFIG" <<'PY'
import plistlib, sys
cfg = plistlib.load(open(sys.argv[1], 'rb'))
entry = next((k for k in cfg['Kernel']['Add'] if k['BundlePath'] == 'AMFIPass.kext'), None)
sys.exit(0 if entry and entry.get('Enabled') and not entry.get('MaxKernel') else 1)
PY
        then
            say ""
            say "STOP: amfi-on needs AMFIPass.kext enabled and ungated. Run: ./lab.sh agents on"
            bad=1
            return
        fi
    fi

    cp -p "$CONFIG" "$CONFIG.pre-lab-$(date +%Y%m%d-%H%M%S)" || { fail "could not back up the config"; return; }
    # Text-level edit on purpose: re-serialising the whole plist with plistlib would reorder keys and
    # reformat every line, turning a one-token change into an unreviewable diff. Only the boot-args
    # <string> changes, the amfi tokens keep their original position in it, and every other boot
    # argument is preserved byte for byte.
    python3 - "$CONFIG" "$args" <<'PY' || { fail "could not rewrite boot-args"; return; }
import re, sys
path, args = sys.argv[1], sys.argv[2].split()
text = open(path, encoding='utf-8').read()
m = re.search(r'(<key>boot-args</key>\s*<string>)(.*?)(</string>)', text, re.S)
if not m:
    print('no boot-args string in the config'); sys.exit(1)
old = m.group(2)
# Everything this lab owns, so a profile switch never leaves a stray switch behind: the mask
# (`amfi=`), the AMFI boot switches (`amfi_*`), the pmap-side local-signing switch, and the beta gate.
# `pmap_cs_*` matters: leaving pmap_cs_unrestricted_local_signing on while going back to baseline
# would quietly change how mapped code is validated.
AMFI_PREFIXES = ('amfi=', 'amfi_', 'pmap_cs_', 'cs_enforcement_disable', 'amfipresence=')
is_amfi = lambda t: t.startswith(AMFI_PREFIXES) or t == '-amfipassbeta'
orig = [t for t in old.split() if is_amfi(t)]
keys = [t.split('=')[0] for t in orig]

# Emit the profile's tokens in the order the original ones appeared, not in the order the profile
# lists them: `set baseline` on a baseline config must round-trip byte for byte, otherwise every
# experiment leaves a gratuitous diff behind.
def rank(t):
    k = t.split('=')[0]
    return keys.index(k) if k in keys else len(keys)

out, placed = [], False
for t in old.split():
    if is_amfi(t):
        if not placed:
            out.extend(sorted(args, key=rank))
            placed = True
        continue
    out.append(t)
if not placed:
    out.extend(sorted(args, key=rank))
new = ' '.join(out)
if new != old:
    open(path, 'w', encoding='utf-8').write(text[:m.start(2)] + new + text[m.end(2):])
print('old amfi part :', ' '.join(t for t in old.split() if is_amfi(t)) or '(none)')
print('new amfi part :', ' '.join(args))
print('other tokens  :', len([t for t in old.split() if not is_amfi(t)]), 'kept untouched')
PY

    if [ "$apply" = 1 ]; then
        say ""
        say "writing to the ESP through efi-sync.sh (needs a mounted ESP and root for the write):"
        "$SYNC" apply || { fail "efi-sync apply failed"; return; }
        "$SYNC" verify || fail "efi-sync verify failed"
        say ""
        say "Next boot runs: $args"
        say "After rebooting: ./lab.sh status"
        say "Back to the proven boot at any time: ./lab.sh restore --apply"
        say ""
        say "If that boot cannot reach the login window, this is the way back:"
        say "  - OpenCore picker -> Windows (disk0s3 is right there), then in the ESP rename"
        esp_bak=$(ls -t "/Volumes/NO NAME/EFI/OC/"config.plist.bak-* 2>/dev/null | head -1)
        if [ -n "$esp_bak" ]; then
            say "    EFI/OC/$(basename "$esp_bak")  ->  EFI/OC/config.plist"
        else
            say "    EFI/OC/config.plist.bak-*  ->  EFI/OC/config.plist   (efi-sync.sh writes one per apply)"
        fi
        say "  - or boot the repository copy: efi-backup-latest/EFI on a FAT32 USB"
    else
        say ""
        say "repo config updated; the ESP still boots the old mask. To use it on the next boot:"
        say "  ./lab.sh set $profile --apply"
        say "To drop the change instead:  ./lab.sh restore   (or copy the .pre-lab-* backup back)"
    fi
}

cmd_restore() {
    cmd_set baseline "${1:-}"
}

# AMFIPass.kext gate. On = the AMFI-on route (mask without 0x80) where its LV patch is what lets
# WindowServer map the ad-hoc Metal bundles. Off = the proven 0x80 route, where it must stay gated by
# MaxKernel so macOS 26 can never inject it by accident.
cmd_agents() {
    local want=${1:-status}
    python3 - "$CONFIG" "$want" <<'PY' || { bad=1; return; }
import re, sys
path, want = sys.argv[1], sys.argv[2]
text = open(path, encoding='utf-8').read()
# Locate the entry by its BundlePath value, then widen to the enclosing <dict>. A Kernel->Add entry
# starts with keys like Arch/Comment, so anchoring the regex on `<dict>` followed by BundlePath misses.
needle = '<string>AMFIPass.kext</string>'
pos = text.find(needle)
if pos < 0:
    print('AMFIPass.kext entry not found in Kernel -> Add'); sys.exit(1)
start = text.rfind('<dict>', 0, pos)
end = text.find('</dict>', pos) + len('</dict>')
if start < 0 or end < len('</dict>'):
    print('could not bound the AMFIPass.kext entry'); sys.exit(1)
entry = text[start:end]
en = re.search(r'<key>Enabled</key>\s*<(true|false)/>', entry)
gate = re.search(r'<key>MaxKernel</key>\s*<string>([^<]*)</string>', entry)
print('AMFIPass.kext: Enabled=%s MaxKernel=%s' % (en.group(1) if en else '?', gate.group(1) if gate else '-'))
if want == 'status':
    sys.exit(0)
if want not in ('on', 'off'):
    print('usage: agents [on|off|status]'); sys.exit(1)
new = entry
if want == 'on':
    new = re.sub(r'(<key>Enabled</key>\s*)<(true|false)/>', r'\1<true/>', new)
    # OpenCore requires MaxKernel on EVERY Kernel -> Add entry. Deleting the key (it used to be
    # removed here) makes ocvalidate report "Missing key MaxKernel, context <Add>" and the entry
    # is no longer schema-valid even though plutil still parses it. "Ungated" means an empty
    # string, not an absent key.
    if gate:
        new = re.sub(r'(<key>MaxKernel</key>\s*)<string>[^<]*</string>', r'\1<string></string>', new)
    else:
        new = new.replace('<key>Enabled</key>', '<key>MaxKernel</key><string></string><key>Enabled</key>', 1)
else:
    new = re.sub(r'(<key>Enabled</key>\s*)<(true|false)/>', r'\1<false/>', new)
    if gate:
        new = re.sub(r'(<key>MaxKernel</key>\s*<string>)[^<]*(</string>)', r'\1' + '24.99.99' + r'\2', new)
    else:
        new = new.replace('<key>Enabled</key>', '<key>MaxKernel</key><string>24.99.99</string><key>Enabled</key>', 1)
open(path, 'w', encoding='utf-8').write(text[:start] + new + text[end:])
print('AMFIPass.kext -> %s' % want)
PY
}

cmd_lv() {
    say "== route status published by the kext (1.3.5 arms a thread_call publisher, so no route has to work first)"
    # 1.2.0 writes these to NVRAM: pluginStart() runs before IOKit probes the personality, so the
    # IORegistry route of 1.2.0-beta was always empty (measured, boot 10:02).
    local dump
    dump=$(nvram -p 2>/dev/null | grep -E '^amfipresence-' | tr '\t' ' ')
    if [ -z "$dump" ]; then
        # Second, independent channel: 1.3.4 publishes the same values on the plugin's IOService from
        # start(), so NVRAM being refused (or emptied) does not hide the route results.
        dump=$(ioreg -n AMFIPresence -r -d 1 2>/dev/null \
               | sed -n 's/.*"\(lv-mode\|lv-kernel\|lv-amfi-30\|lv-amfi-29\|prompt\|csops\)" = \(.*\)/amfipresence-\1 \2/p' \
               | tr -d '"')
        [ -n "$dump" ] && say "   (from ioreg, NVRAM channel was empty)"
    fi
    if [ -z "$dump" ]; then
        say "   nothing published: kext below 1.3.5, publisher could not be armed, or nvram and ioreg both refused"
        bad=1
        return
    fi
    printf '%s\n' "$dump" | sed 's/^/   /'
    say ""
    say "   Expected on kernel 25.6.0: lv-kernel ok, and lv-amfi-30 ok @ 0xffffff8001b7afcc + slide"
    say "   lv-amfi-29 is the copy in another module: ok there is a bonus, not a must."
    printf '%s' "$dump" | grep -q '^amfipresence-lv-amfi-30.*ok ' || { say "   lv-amfi-30 is NOT installed: a 0x02 boot would abort at display init again"; bad=1; }
}

cmd_diag() {
    say "== kext"
    local kv
    kv=$(kmutil showloaded --list-only 2>/dev/null | sed -n 's/.*\(com\.awesomenull\.fakedamfi ([^)]*)\).*/\1/p' | head -1)
    if [ -n "$kv" ]; then
        say "ok   loaded: $kv"
    else
        say "FAIL AMFIPresence is not loaded in this boot; everything below will be empty"
        bad=1
    fi

    # Both channels side by side: the IOService properties are written by the same publisher but need
    # no NVRAM, so together they say *which* of the two failed.
    say ""
    say "== engine properties (ioreg, independent of NVRAM)"
    local props
    props=$(ioreg -n AMFIPresence -r -d 1 2>/dev/null \
            | sed -n 's/^ *"\([A-Za-z0-9-]*\)" = \(.*\)$/\1 = \2/p' \
            | grep -Ev '^(CFBundleIdentifier|CFBundleIdentifierKernel|IOClass|IOMatchCategory|IOProviderClass|IOResourceMatch|IOMatchedAtBoot|IOProbeScore)$')
    if [ -n "$props" ]; then
        printf '%s\n' "$props" | sed 's/^/   /'
    else
        say "   nothing"
    fi

    say ""
    say "== NVRAM (nvram -p)"
    local nv
    nv=$(nvram -p 2>/dev/null | grep -E '^amfipresence-' | tr '\t' ' ')
    if [ -n "$nv" ]; then
        printf '%s\n' "$nv" | sed 's/^/   /'
    else
        say "   empty"
    fi

    say ""
    say "== verdict"
    local probe_ran=no history armed stage
    # The values keep their plist quoting ("yes"), which is why this match includes it: without the
    # quotes the verdict claimed "probe() never ran" while ProbeReached = "yes" was printed above it.
    printf '%s\n' "$props" | grep -q 'ProbeReached = "yes"' && probe_ran=yes
    history=$(printf '%s\n' "$props" | sed -n 's/^History = //p' | tr -d '"' | head -1)
    armed=$(printf '%s\n' "$props" | sed -n 's/^Armed = //p' | tr -d '"' | head -1)
    stage=$(printf '%s\n' "$props" | sed -n 's/^stage = //p' | tr -d '"' | head -1)
    if [ "$probe_ran" = no ]; then
        say "   probe() never ran: the plugin binary is not being probed (Kernel -> Add, or the copy on the ESP)"
        bad=1
    elif [ "$stage" = publisher-off ]; then
        # 1.5.1 and later: the seven thread_calls are opt-in (amfipresence_diag=1), so Armed=0 here is
        # the intended state, not a failure. Stage past "start" and "mode" is what proves the guard.
        say "   publisher off by design (1.5.1 opt-in): Armed=0 is expected, read stage/mode/lv-*/prompt above"
        printf '%s\n' "$props" | grep -q '^diag = ' || say "   note: no 'diag' property, this build predates 1.5.1"
    elif [ "${armed:-0}" = 0 ]; then
        say "   probe() ran but Armed=0: init() returned before arming the publisher (see InitRan and the mode guards)"
        bad=1
    elif [ -z "$history" ]; then
        say "   probe() ran, History empty: the publisher never fired (arming failed or the thread_call did not run)"
        bad=1
    elif [ -z "$nv" ]; then
        say "   publisher fired ($history) but NVRAM is empty: kernel NVRAM writes are refused, read status from ioreg only"
        bad=1
    else
        say "   ok: probe ran, publisher fired ($history), NVRAM accepted the keys"
    fi
}

case "${1:-status}" in
    status)  cmd_status ;;
    probe)   cmd_probe ;;
    set)     shift; cmd_set "${1:-}" "${2:-}" ;;
    restore) shift; cmd_restore "${1:-}" ;;
    agents)  shift; cmd_agents "${1:-status}" ;;
    lv)      cmd_lv ;;
    diag)    cmd_diag ;;
    profiles) say "baseline nomark no-outofway sig-lite amfi-on lv-safe lv-on prompt-on answers report" ;;
    *) say "usage: $0 {status|probe|lv|diag|set <profile> [--apply]|agents [on|off]|restore [--apply]|profiles}"; exit 2 ;;
esac

exit "$bad"
