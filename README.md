# fakedAMFI — AMFIPresence.kext on this machine

<p align="center">
  <img src="assets/icons/fakedamfi-icon-256.png" width="128" alt="FakeDAMFI logo">
</p>

Source: https://github.com/awesomenull-dev/fakedAMFI @ `f9d3aff7d3c3cbe13b46ce31953c53b12944d4e4`
License: MIT. Source copy is in `AMFIPresence/`, build output in `build/AMFIPresence.kext`
(`com.awesomenull.fakedamfi` 1.0.0).

## Why needed

This machine boots with `amfi=0x80 amfi_get_out_of_my_way=0x1` (required for the GPU/kext
stack) and `csr-active-config` with the kext-signing bit cleared. In that state AMFI sets
`tccEntitlementHardening = 0`, so `tccd` **shows no permission dialog at all** (Camera,
Microphone, Screen Recording) — it does not deny, it stays silent. That is why Glance
enrollment fails without a message.

AMFIPresence hooks `ConfigurationSettings::enforceTCCEntitlementHardening()` so AMFI reports
TCC hardening as active again.

**Important correction (measured 2026-12-05).** That hardening flag is not the only blocker.
While `amfi=0x80` is in boot-args, every non-Apple binary is marked by the kernel as
`CS_PLATFORM_BINARY` without `CS_ADHOC` (proven: an empty ad-hoc binary built with
`clang` + `codesign -s -` also gets `flags=0x26000001`). With that mark, tccd writes
`CS_PLATFORM_BINARY set but not AppleSigned; prompt policy is Deny` and closes the request as
`authValue=1 authReason=5` — **no dialog appears** even though this kext loads and claims
"hardening restored". This also affects other apps (e.g. `1401.app` for Screen Recording).

What still works is a recorded TCC grant: a row whose csreq matches returns `authValue=2`
even under the Deny policy. In practice: apps already allowed (or toggled in System Settings)
work normally; new apps never get a dialog.

Another route — `AMFIPass.kext` **without** `amfi=0x80`/`amfi_get_out_of_my_way=0x1` — was
tried twice (2026-12-05 and 2026-12-06) and **never reached login**. The 2026-12-06 test
proved the mechanism: the kext loaded, but library validation still rejected
`NVMTLDriver.bundle`. Do not repeat without another LV mechanism; see the two incident sections
below.

## Build

```bash
cd driver/fakedamfi
make deps          # once: clone Lilu + MacKernelSDK into deps/
make               # -> build/AMFIPresence.kext (ad-hoc codesigned)
```

Only Command Line Tools are needed; no Xcode. `deps/` is intentionally not stored in the repo.

## Installed state

| | |
|---|---|
| Active baseline (2026-12-06) | `amfi=0x84 amfi_get_out_of_my_way=0x1` + `AMFIPresence.kext` `Enabled=true`; boot at 08:57 passed `checkup.sh` (GPU, Glance, 0 WindowServer reports). `0x04` does not change the marking, so TCC behavior is the same as `0x80` |
| `AMFIPass.kext` | file still in `EFI/OC/Kexts/`, `Enabled=false`, **locked with `MaxKernel=24.99.99`** so OpenCore will not inject it on macOS 26 (kernel 25.x) even if the entry is enabled by accident |
| boot-args | no `-amfipassbeta`; the rest (nvaccel, nvrm*, itlawdl*, alcid, ...) unchanged |
| ESP | `/Volumes/NO NAME` (disk0s1) |
| audit copy | `efi/oc/config.plist` identical to `EFI modifikasi/OC/config.plist` |

## AMFI lab bitmask (`lab.sh`) — untried path

AMFIPass cannot be copied: its binary is obfuscated with Hikari (`HikariFunctionWrapper`,
`EncryptedString`) and its source repo is gone (404), so only its **idea** can be reused.
That idea, per the OCLP bitmask table (`datasets/amfi_data.py`):

| Bit | Name | Effect |
|---|---|---|
| `0x02` | AMFI_ALLOW_INVALID_SIGNATURE | relax signature enforcement |
| `0x04` | AMFI_LV_ENFORCE_THIRD_PARTY | **do not** mark external binaries as platform binary |
| `0x80` | AMFI_ALLOW_EVERYTHING | disable sig enforcement + library validation (alias of `amfi_get_out_of_my_way=0x1`) |

OCLP note: `0x80` "breaks TCC support in OS (ex. Camera, Microphone, etc prompts)". That is exactly
the symptom on this machine — and it means there is a mask never tried: **keep `0x80`, add `0x04`**
(`amfi=0x84`). If that bit controls platform-binary marking, TCC prompts return without any kernel patch.

```bash
./lab.sh status                  # this boot's mask, csflags probe, WindowServer crash, grant
./lab.sh lv                      # LV hook status published by the kext (1.2.0) to IORegistry
./lab.sh set nomark              # write to repo config only (not ESP)
./lab.sh set nomark --apply      # write to ESP + verify, for next boot
./lab.sh set lv-on --apply --force   # ONLY after ./lab.sh lv reports lv-amfi-30 ok
./lab.sh restore --apply         # back to the proven baseline
```

`lab.sh probe` compiles `csflags.c` and prints the code-signing flags of that process itself.
The result is objective: `verdict: platform-binary-tagged` = tccd will deny the prompt;
`normal third-party` = tccd will ask. Run `status` after every reboot; full protocol in
`driver/BATASAN.md`.

Result on 2026-12-06: `nomark` (`0x84`) booted clean but the probe stayed `PLATFORM_BINARY` →
`0x04` has no effect on 25.6.0; `amfi-on` (`0x2` + two local-signing switches + AMFIPass)
**failed** and never reached login (evidence in the incident sections below). Remaining unmeasured:
`no-outofway` and `sig-lite`, both still at `0x80`-or-looser and therefore will not restore TCC prompts.

## Incident 2026-12-05 (why `driver/efi-sync.sh` exists)

After the first edit, the ESP config changed **5 minutes later** (08:19 vs 08:14):
`AMFIPresence` was moved to last and `AMFIPass` re-enabled, so at boot the kext loaded but
**had no effect** because AMFIPass won. The FAT32 ESP also stayed in a *dirty* state, so macOS
refused to mount it and the old write could not be verified.

Now every ESP change goes through `driver/efi-sync.sh` (`check` / `apply` / `verify`), which
compares the repo copy with the ESP, flushes caches (`sync`), and re-verifies ESP contents after
writing. Overall status: `driver/checkup.sh` (config vs loaded kext, AMFI, GPU, Glance).

If you use OpenCore Configurator/ProperTree, do not save the config again after `efi-sync.sh
apply` without running `./efi-sync.sh check` first — those tools can reorder the kext list.

## Verification

```bash
./verify.sh             # check ESP config, boot-args, loaded kext
./verify.sh --prompt    # + glance.sh preflight: under amfi=0x80 no dialog can appear, so
                        #   proof is the recorded TCC grant (new permission via System Settings)
```

`verify.sh` exits 0 only when all five layers match: ESP config, live boot-args, loaded kext,
**hook symbols present in the kernel collection**, and with `--prompt` also the TCC grant.

That symbol audit replaces runtime logging: `nm` reads the `BootKernelExtensions.kc` used by this
boot (~2 seconds, no root). If an macOS update removes the symbol
`__ZN21ConfigurationSettings30enforceTCCEntitlementHardeningEv`, `verify.sh` fails immediately —
no need to wait for odd TCC behavior.

Full map of limits → mechanisms: `driver/BATASAN.md`. After `install`, it still reports `not loaded`
until reboot — that is correct, the new kext loads at boot.

Note: on macOS 26.x, `IOLog` from kexts injected by OpenCore does not reach the unified log, so
the only proof the hook works is **the permission dialog appearing**. `amfipresence=0x4` makes the
plugin report verdict only, without changing anything (safe test mode).

## AMFIPass attempt 2026-12-05: FAILED — machine panicked

Tried: `AMFIPass.kext` (v1.4.1) `Enabled=true`, `AMFIPresence.kext` `Enabled=false`, boot-arg
`amfi=0x80 amfi_get_out_of_my_way=0x1` removed, `-amfipassbeta` added. Result: panic on first boot.

Evidence from that boot:

| | |
|---|---|
| `/Library/Logs/DiagnosticReports` | 5 × `WindowServer-2026-12-05-10*.ips`, all `EXC_CRASH / SIGABRT`, top frame `__assert_rtn` → `CoreDisplay_CreateDisplayForCGXDisplayDevice` → `CGXDisplayDriverInitialize` → `WS::Displays::CoreDisplayManager::initialize()`. **No** such reports on previous boots |
| `loginwindow` | `previousStartupWasAPanicOrHardRestart` = 1 on recovery boot |
| `DumpPanic` | did not write a panic file (x86 + OCLP), so no kernel stack available |

Cause: AMFIPass 1.4.1 was released before macOS 26 and patches AMFI in the kernel by matching
symbols that do not match kernel 25.6.0; `-amfipassbeta` only bypasses the version check, not the risk.
As a result the display driver fails to init (WindowServer aborts repeatedly), then kernel panic.

Conclusion: on this machine the only proven stable AMFI configuration is
`amfi=0x80 amfi_get_out_of_my_way=0x1` + `AMFIPresence.kext`. Recorded TCC grants
(Camera, Microphone, Glance Accessibility) are still honored under that configuration, so Glance runs
without a dialog.

The panicking config is saved as `config.plist.amfipass-panic-20261205` (in the repo and in
`EFI modifikasi/OC`) for reference; do not use it to boot.

## AMFI-on attempt 2026-12-06: FAILED — WindowServer abort, no login

Tried: `amfi=0x2 amfi_unrestricted_local_signing=0x1 pmap_cs_unrestricted_local_signing=0x1`,
`AMFIPass.kext` `Enabled=true` without `MaxKernel`, `AMFIPresence.kext` still active (33 kexts).

| Evidence | Content |
|---|---|
| `kernelmanagerd` 08:44:23 | `Received kext load notification: com.dhinakg.AMFIPass` → kext **did load** |
| kernel 08:44:31 | `Library Validation failed: Rejecting '/Library/GPUBundles/NVMTLDriver.bundle/...' ... reason: mapping process is a platform binary, but mapped file is not` |
| WindowServer | `WindowServer-2026-12-06-084448.ips` (+`.0002`), `085055.ips` (+`.000`), `085100.ips`: `SIGABRT` in `__assert_rtn` → `CoreDisplay_CreateDisplayForCGXDisplayDevice` |
| boot | 08:44 → 08:50 → 08:51 stopped before login; recovered at 08:57 after restoring `0x84` config |

Conclusion: the cause is not "AMFIPass too old for Tahoe" (the kext loaded), but its library-validation
patch does not hit kernel 25.6.0. `pmap_cs_unrestricted_local_signing` also does not close the
`mac_vnode_check_signature` path used by LV. The GPU on this machine only works with bit `0x80`, and
that bit is also what marks third-party binaries as platform binary.

The trial config is saved as `efi/oc/config.plist.amfi-on-crash-20261206` (also
`EFI/OC/configamfipasson.plist` on the ESP). `lab.sh set amfi-on` now refuses without `--force`.

## Library validation patch (AMFIPresence 1.1.0, 2026-12-06)

AMFIPass is dropped; the replacement is our own hook on one kernel entry point:

```c
int mac_file_check_library_validation(struct proc *proc, struct fileglob *fg,
    off_t slice_offset, user_long_t error_message, size_t error_message_size);
```

That function dispatches the AMFI policy; the policy prints
`Library Validation failed: Rejecting '/Library/GPUBundles/NVMTLDriver.bundle/...'` and returns EPERM.
AMFIPresence routes the symbol `_mac_file_check_library_validation` (via
`KernelPatcher::KernelID`) and returns 0, so the policy is never called and WindowServer may map
the ad-hoc bundle. Signature enforcement still runs (`0x02` only relaxes), and because bit `0x80`
is not used, the kernel **does not** mark third-party binaries as `CS_PLATFORM_BINARY` — which is
what should restore TCC dialogs.

| Boot-arg | Meaning |
|---|---|
| `amfipresence=0x1` | TCC hardening only (default, state before 1.1.0) |
| `amfipresence=0x8` | library validation hook only |
| `amfipresence=0x10` | hide `CS_PLATFORM_BINARY` from `csops`/`csops_audittoken` **only for non-Apple binaries** (the tag that makes tccd deny prompts). Apple binaries — those with `CS_PLATFORM_PATH` or `CS_RESTRICT` — are left alone, and this route is *fail closed*: if `copyin`/`copyout` cannot be resolved, nothing is patched. Can be combined with `0x84` — no `0x02` needed, so the GPU stays safe. `0x11` = TCC hardening + this route |
| `amfipresence=0x9` | TCC + library validation hook (used by the `lv-on` profile) |
| `amfipresence=0x4` | report-only: installs nothing |

Without bit `0x80`, the plugin adds its own LV mode: without that bit nothing makes WindowServer
able to map the Metal bundle, so boot stops at display init.
