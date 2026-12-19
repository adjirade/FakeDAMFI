#!/bin/bash
# Verify the AMFI/TCC layer of this machine: AMFIPresence loaded on the amfi=0x80 baseline.
#
# History. This box boots with amfi=0x80 + amfi_get_out_of_my_way=0x1 because the patched NVIDIA
# kexts and the ad-hoc-signed nvmtl bundles need it. Those boot-args make the kernel mark every
# non-Apple binary as CS_PLATFORM_BINARY without CS_ADHOC, and tccd then answers
# "CS_PLATFORM_BINARY set but not AppleSigned; prompt policy is Deny" - no Camera/Microphone/
# Screen Recording dialog can ever appear. AMFIPresence.kext (fakedAMFI) puts AMFI's TCC
# entitlement-hardening flag back so that already-recorded grants are honoured.
#
# 2026-12-05: the alternative - AMFIPass 1.4.1 with -amfipassbeta and no amfi boot-args - was tried
# and it panicked the machine: WindowServer aborted five times in a row inside
# CoreDisplay_CreateDisplayForCGXDisplayDevice (display driver init) and then the kernel panicked.
# AMFIPass 1.4.1 predates macOS 26 and its kernel patch does not match this kernel. It is now
# disabled everywhere; do not re-enable it on this machine.
#
#   ./verify.sh            check only (config, live boot-args, loaded kexts, hook target symbol)
#
#   ./verify.sh --prompt    check, then run glance.sh preflight: under amfi=0x80 no dialog can ever
#                           appear, so the proof that TCC works is the recorded grant, not a prompt
set -uo pipefail

for candidate in "${ESP:-}" "/Volumes/NO NAME" "/tmp/esp"; do
    [ -n "$candidate" ] && [ -f "$candidate/EFI/OC/config.plist" ] && { ESP="$candidate"; break; }
done
ESP=${ESP:-"/Volumes/NO NAME"}
CFG="$ESP/EFI/OC/config.plist"
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/../lib/amfi.sh" 2>/dev/null || true
FAKED_ID=com.awesomenull.fakedamfi
AMFIPASS_ID=com.dhinakg.AMFIPass
bad=0

say() { printf '%s\n' "$*"; }
fail() { printf 'FAIL: %s\n' "$*"; bad=1; }

# The ESP is usually unmounted after a normal boot. That is fine: the runtime half of the check still
# proves the layer is active, so only warn about the missing config instead of failing.
ESP_MOUNTED=1
[ -f "$CFG" ] || { ESP_MOUNTED=0; say "note: ESP is not mounted, skipping the config checks (mount it for the full check)"; }

# 1. config: AMFIPresence on, AMFIPass off, and both bypass boot-args back in place.
if [ "$ESP_MOUNTED" = 1 ]; then
python3 - "$CFG" <<'PY' || bad=1
import plistlib, sys
cfg = plistlib.load(open(sys.argv[1], 'rb'))
add = cfg['Kernel']['Add']
state = {k.get('BundlePath', ''): bool(k.get('Enabled')) for k in add}
args = cfg['NVRAM']['Add']['7C436110-AB2A-4BBB-A880-FE41995C9F82'].get('boot-args', '')
bad = 0
def fail(msg):
    global bad
    print('FAIL: ' + msg); bad = 1
if not state.get('AMFIPresence.kext'):
    fail('AMFIPresence.kext is missing or disabled in Kernel -> Add; it is what keeps recorded TCC grants working')
pass_entry = next((k for k in add if k['BundlePath'] == 'AMFIPass.kext'), None)
pass_on = bool(pass_entry and pass_entry.get('Enabled'))
if pass_on and pass_entry.get('MaxKernel'):
    fail('AMFIPass.kext is enabled but MaxKernel=%s gates it out of this kernel; it would silently not load' % pass_entry['MaxKernel'])
if not pass_on and pass_entry is not None and not pass_entry.get('MaxKernel'):
    fail('AMFIPass.kext is disabled without a MaxKernel gate; set 24.99.99 so macOS 26 can never inject it by accident')
mask = None
for t in args.split():
    if t.startswith('amfi='):
        try:
            mask = int(t.split('=', 1)[1], 0)
        except ValueError:
            mask = None
        break
# Bit test, not a literal string: 0x80, 0x84 and 0x86 all disable signature enforcement, and
# 0x84 (which also stops third-party binaries being marked platform binaries) is a legal experiment.
# Two supported routes: the 0x80 bypass, or AMFIPass plus a mask that only relaxes signature checks.
if mask is None or not (mask & (0x80 | 0x02)):
    fail('the config boot-args relax nothing (need the 0x80 bit, or 0x02 together with AMFIPass.kext); the NVIDIA kexts and ad-hoc Metal bundles would be refused')
if mask is not None and not (mask & 0x80) and not pass_on:
    # Two supported ways to map the ad-hoc Metal bundle without the 0x80 bit: AMFIPass (does not work
    # on kernel 25.6.0) or AMFIPresence 1.1.0's own hook of mac_file_check_library_validation. The
    # symbol and the installed binary are audited further down.
    if not state.get('AMFIPresence.kext'):
        fail('the config relies on 0x02 without the 0x80 bit and AMFIPresence is disabled; nothing would let WindowServer map the ad-hoc Metal bundles')
if 'amfipassbeta' in args:
    fail('-amfipassbeta is still in the config boot-args; remove it together with AMFIPass')
sys.exit(1 if bad else 0)
PY
fi

# 2. live boot-args: the baseline must actually be in effect in this boot.
ARGS=$(nvram boot-args 2>/dev/null)
if amfi_gpu_ok "$ARGS"; then
    say "amfi mask: $(amfi_mask_label "$ARGS")"
else
    fail "live boot-args relax nothing the NVIDIA stack can use (need the 0x80 bit, or 0x02 with AMFIPass); WindowServer can abort at display init"
fi
case "$ARGS" in
    *amfipassbeta*) fail "live boot-args still carry -amfipassbeta: reboot with the corrected ESP" ;;
esac

# 3. runtime: AMFIPresence loaded, AMFIPass gone, Lilu present.
# kmutil's list comes from kextd and can lag a fresh boot by a few seconds; retry before reporting a
# missing kext, otherwise a healthy boot looks broken.
LOADED=$(kmutil showloaded --list-only 2>/dev/null)
for _ in 1 2 3; do
    case "$LOADED" in *"$FAKED_ID"*) break ;; esac
    sleep 2
    LOADED=$(kmutil showloaded --list-only 2>/dev/null)
done
# case matching, not printf|grep: with pipefail a grep -q that exits early can be reported as SIGPIPE
# and make a healthy boot look broken.
case "$LOADED" in
    *"$FAKED_ID"*) ;;
    *) fail "AMFIPresence is not loaded yet (reboot with the corrected ESP)" ;;
esac
case "$LOADED" in
    *"$AMFIPASS_ID"*) fail "AMFIPass is loaded in this boot; it does not work on this kernel and panicked on 2026-12-05 - disable it and reboot" ;;
esac
case "$LOADED" in
    *as.vit9696.Lilu*) ;;
    *) fail "Lilu is not loaded; AMFIPresence cannot work without it" ;;
esac

# 4. patch target: 1.6.9 finds ConfigurationSettings::enforceTCCEntitlementHardening() by name (through
#    the AMFI kext index) and then writes the int that getter reads, so the symbol must still exist; and
#    IOLog from an OpenCore-injected kext does not reach the unified log here. So a macOS update that
#    renames or inlines that symbol produces no crash, no log line and a kext that loads fine - the
#    hook just never installs. The kernel collection this boot came from is readable, which turns that
#    silent failure into a check: if the symbol is gone, AMFIPresence would patch nothing.
HOOK_SYM=__ZN21ConfigurationSettings30enforceTCCEntitlementHardeningEv
if command -v nm >/dev/null 2>&1; then
    sym_kc=""
    sym_line=""
    for kc in /System/Library/KernelCollections/BootKernelExtensions.kc \
              /System/Library/KernelCollections/SystemKernelExtensions.kc; do
        [ -f "$kc" ] || continue
        # grep -c on purpose: it reads all of nm's output, so a healthy collection cannot be turned
        # into a SIGPIPE failure by pipefail the way `grep -q`/`grep -m1` would.
        hits=$(nm -arch "$(uname -m)" "$kc" 2>/dev/null | grep -c "$HOOK_SYM")
        if [ "${hits:-0}" -gt 0 ]; then
            sym_kc=$kc
            sym_line=$(nm -arch "$(uname -m)" "$kc" 2>/dev/null | grep -m1 "$HOOK_SYM")
            break
        fi
    done
    if [ -n "$sym_kc" ]; then
        say "hook target: found in $(basename "$sym_kc")"
        say "             $(printf '%s' "$sym_line" | sed 's/^ *//')"
    else
        fail "hook target $HOOK_SYM is GONE from the kernel collection: AMFIPresence would patch nothing (silently), so TCC grants stop being honoured after the next reboot - check for a newer fakedAMFI before rebooting"
    fi
else
    say "note: nm is unavailable; skipped the hook-target symbol audit"
fi

# 5. library-validation hook. It is mandatory whenever the 0x80 bit is absent (that bit is what
#    currently lets the ad-hoc Metal bundle map) and optional-but-harmless when 0x80 is present.
#    Two things can silently go wrong: the kernel symbol is gone after an update, or the ESP still
#    carries the 1.0.0 kext that knows nothing about LV.
LV_SYM=_mac_file_check_library_validation
if amfi_prompts_possible "$ARGS"; then
    if command -v nm >/dev/null 2>&1; then
        lv_hits=$(nm -arch "$(uname -m)" /System/Library/KernelCollections/BootKernelExtensions.kc 2>/dev/null | grep -c " $LV_SYM\$")
        if [ "${lv_hits:-0}" -gt 0 ]; then
            say "lv hook target: $LV_SYM present in BootKernelExtensions.kc"
        else
            fail "lv hook target $LV_SYM is GONE from the kernel collection; this boot has no 0x80 bit, so WindowServer will refuse the ad-hoc Metal bundle"
        fi
    fi
    lv_bin=""
    for c in "$ESP/EFI/OC/Kexts/AMFIPresence.kext/Contents/MacOS/AMFIPresence" \
             "$HERE/../../efi/oc/Kexts/AMFIPresence.kext/Contents/MacOS/AMFIPresence"; do
        [ -f "$c" ] && { lv_bin=$c; break; }
    done
    # 1.1.0 hooked only the exported symbol, which is not the code that rejected the Metal bundle:
    # 0x02 booted to five WindowServer aborts on 2026-12-06 09:25. 1.2.0 also hooks AMFI's private
    # copies, so that is the build a 0x02-only boot must carry.
    LV_PRIVATE=__Z30_file_check_library_validationP4procP8fileglobxxm
    if command -v nm >/dev/null 2>&1; then
        priv_hits=$(nm -arch "$(uname -m)" /System/Library/KernelCollections/BootKernelExtensions.kc 2>/dev/null | grep -c " $LV_PRIVATE\$")
        if [ "${priv_hits:-0}" -gt 0 ]; then
            say "lv hook target: $LV_PRIVATE present (AMFI's own copy of the check)"
        else
            fail "AMFI's private $LV_PRIVATE is gone from the kernel collection; a 1.2.0 hook would patch nothing"
        fi
    fi
    if [ -n "$lv_bin" ]; then
        if strings -a "$lv_bin" | grep -q "$LV_PRIVATE"; then
            say "lv hook: the installed AMFIPresence.kext hooks the exported symbol and AMFI's private copies ($lv_bin)"
        elif strings -a "$lv_bin" | grep -q "$LV_SYM"; then
            fail "the AMFIPresence.kext is 1.1.0 (exported symbol only), which was proven insufficient on 2026-12-06 09:25; install 1.2.0 before a 0x02-only boot"
        else
            fail "the AMFIPresence.kext in the ESP predates the LV hook; rebuild and install 1.2.0 before rebooting with a 0x02-only mask"
        fi
    else
        fail "AMFIPresence.kext binary not found in the ESP or repo; the LV hook cannot be installed"
    fi
fi

if [ "$bad" = 0 ]; then
    say "OK: the AMFI layer the config asks for is active in this boot"
    if amfi_prompts_possible "$ARGS"; then
        say "    no 0x80 tagging bypass: tccd can prompt again, so a new permission should ask normally"
    else
        say "    recorded TCC grants are honoured; NEW prompts stay suppressed under the 0x80 tagging"
        say "    bypass (a mask without 0x80, i.e. the lab's lv-on profile, or a System Settings toggle)"
    fi
else
    say "NOT ACTIVE: fix the FAIL lines above, then reboot"
fi

if [ "${1:-}" = "--prompt" ] && [ "$bad" = 0 ]; then
    say ""
    say "no privacy dialog can appear while amfi=0x80 is set (tccd policy Deny), so the check that"
    say "matters is the recorded grant. Running the Glance permission preflight:"
    say ""
    "$HERE/../glance/glance.sh" preflight
fi

exit "$bad"
