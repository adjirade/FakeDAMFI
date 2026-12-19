# FakeDAMFI — AMFIPresence.kext for macOS Hackintosh

<p align="center">
  <img src="assets/icons/fakedamfi-icon-256.png" width="128" alt="FakeDAMFI logo">
</p>

AMFIPresence is a Lilu plugin that restores the TCC entitlement-hardening check and patches the
library-validation path for NVIDIA/GPU and third-party kexts on this Hackintosh. The source is based on
[awesomenull-dev/fakedAMFI](https://github.com/awesomenull-dev/fakedAMFI) at commit
`f9d3aff7d3c3cbe13b46ce31953c53b12944d4e4` (MIT). The source copy is in `AMFIPresence/`; the build
output is `build/AMFIPresence.kext` (`com.awesomenull.fakedamfi`, version **1.9.4**).

## Tested device

| | |
|---|---|
| Laptop | MSI Katana 15 B13VFK (MS-1585) |
| CPU | Intel Core i7-13620H — 6 P-cores + 4 E-cores, 10 cores / 16 threads |
| Memory | 16 GB DDR5-5200 |
| GPU | NVIDIA GeForce RTX 4060 Laptop GPU, 8 GB (AD107) |
| Storage | 1 TB Samsung MZVL41T0HBLB NVMe SSD |
| Display | 1920 × 1080, 144 Hz |
| OS | macOS 26.7.3 (25G342), SMBIOS MacBookPro16,2 |
| Boot-args | `amfi=0x80 amfi_get_out_of_my_way=0x1 amfipresence=0x2` plus the NVIDIA/NVK, Wi-Fi, audio and CPU flags in `EFI/OC/config.plist` |

## Why it is needed

This machine boots with `amfi=0x80 amfi_get_out_of_my_way=0x1` (required for the GPU/kext stack) and
`csr-active-config` with the kext-signing bit cleared. In that state AMFI sets
`tccEntitlementHardening = 0`, so `tccd` **shows no permission dialog at all** for Camera, Microphone
or Screen Recording. It does not deny the request — it stays silent. That is why a fresh app cannot ask
for a TCC permission on this machine.

AMFIPresence hooks `ConfigurationSettings::enforceTCCEntitlementHardening()` so AMFI reports TCC
hardening as active, and it carries a library-validation patch for the NVIDIA driver stack.

### Important measurement (2026-12-05)

The hardening flag is not the only blocker. While `amfi=0x80` is in boot-args, the kernel marks every
non-Apple binary as `CS_PLATFORM_BINARY` without `CS_ADHOC` (an empty ad-hoc binary built with
`clang` + `codesign -s -` also gets `flags=0x26000001`). With that mark, `tccd` logs
`CS_PLATFORM_BINARY set but not AppleSigned; prompt policy is Deny` and closes the request as
`authValue=1 authReason=5`. No dialog appears even when this kext is loaded and reports that TCC
hardening is restored.

What still works is a recorded TCC grant: a row whose `csreq` matches returns `authValue=2` even under
the Deny policy. Apps that were already allowed, or toggled in System Settings, keep working. New apps
need a grant through System Settings or `tccgrant.sh` from the companion TCC tool.

Another route — `AMFIPass.kext` without `amfi=0x80`/`amfi_get_out_of_my_way=0x1` — was tried twice
(2026-12-05 and 2026-12-06) and never reached login. The kext loaded, but library validation rejected
`NVMTLDriver.bundle`. Do not repeat it without another library-validation mechanism.

## Features and implementation

- **TCC hardening hook** — patches `ConfigurationSettings::enforceTCCEntitlementHardening()` and
  publishes the result as `tcc = ok var=<address> (was=<value>)`. `was=0` and a read-back value of 1
  means the variable changed from 0 to 1.
- **Library validation patch** — optional LV path controlled by `lv-mode` (`0x2` on this machine)
  and reported through the `lv` property. It is disabled unless the requested mode is safe for the
  running kernel.
- **Image-relative offsets (1.8.4–1.8.6)** — addresses are calculated from the AMFI kext image supplied
  to `processKext` instead of a KASLR slide:
  - TCC getter `image + 0x7b19`, variable `image + 0x3ebe8`
  - iCloud getter `image + 0x7b29`, variable `image + 0x3ebec`

  Before writing, three checks must match: the getter shape, the displacement that lands on the
  variable, and the current variable value (0 or 1). If any check fails, the kext only logs and writes
  nothing. There is no hook and no jump in this path, so a mismatch cannot panic the machine.
- **Per-kernel offset table (1.9.0)** — `kOffsetTable` keeps one row per kernel version, read from the
  `_version` kernel symbol (`Darwin Kernel Version 25.6.0` → `25.6.0`). An unknown version uses the
  first row and writes `kernel X not in table` to the `img` property so a macOS update is visible in
  the registry instead of silently returning `not-found`.
- **Safe test mode** — `amfipresence=0x4` only reports the verdict without changing anything.
- **Mode selection** — `amfipresence=0x1` enables TCC hardening, `amfipresence=0x2` enables TCC plus
  iCloud handling (used on this laptop), `amfipresence=0x4` is verdict-only.
- **1.9.4 stability fix** — `publishRegistry()` was removed from `processKext`. Version 1.9.3 hung
  before login because that callback ran on the kext-load thread while IOKit was matching; 1.9.4
  publishes the status from `probe()` instead. The `icloud` registry slot can stay empty because
  `probe()` runs before `init()`; `verify-amfipresence.sh` requires `tcc` and only checks `icloud`
  when the opt-in publisher is enabled.
- **No `_csops` route** — the old `_csops`/`_csops_audittoken` trampoline was removed in 1.6.5 after a
  Lilu trampoline landed on a truncated address and panicked the kernel. It is not used.
- **Hook diagnostics** — `InitRan`, `Stage`, `patcher`, `tcc`, `icloud`, `img`, `lv-mode` and
  `ProbeReached` properties are published on the `AMFIPresence` IORegistry service.

## Build

```bash
cd FakeDAMFI
make deps          # once: clone Lilu + MacKernelSDK into deps/
make               # -> build/AMFIPresence.kext (ad-hoc codesigned)
```

Only Command Line Tools are needed; no Xcode. `deps/` is intentionally not stored in the repository.

## Install

1. Copy `build/AMFIPresence.kext` to `EFI/OC/Kexts/`.
2. Add it to `Kernel → Add` after Lilu in `EFI/OC/config.plist` (for example with
   `apply-build.sh` or OpenCore Configurator).
3. Keep `amfi=0x80 amfi_get_out_of_my_way=0x1 amfipresence=0x2` in boot-args.
4. Keep `AMFIPass.kext` disabled (`Enabled=false`, `MaxKernel=24.99.99`). It is not used together
   with `amfi=0x80` on this machine.
5. Reboot and check the registry.

Any ESP change should be checked with `efi-sync.sh` (or the equivalent sync script) before and after
writing: FAT32 ESP changes must be flushed and verified, otherwise a dirty ESP may refuse to mount.
Do not save `config.plist` again from OpenCore Configurator/ProperTree without checking that the kext
order stayed correct.

## Boot-args on this machine

```
amfi_get_out_of_my_way=0x1 amfi=0x80 amfipresence=0x2
alcid=11 -allow3d ctrsmt=off -ibtcompatbeta revpatch=sbvmm
nvfb=1 nvaccel=1 nvfbheads=4 nvfbhidpi=1 nvrmacpibl=1 gfxrst=4
nvrmtgp=1 nvrmgps=1 nvrmnvpcf=1 ipc_control_port_options=0 -btleadv
-itlawdlcoexprobe -itlawdliface -itlawdlnativeup -itlawdlcoexrx
-itlawdlcoextx -itlawdlcoexmulti -itlawdlcoexdata -itlawdlmitx
-itlawdlelicit -itlawdlcaps -itlawdlsvcmerge -itlawdlawsync
itlawdlintcoal=4 -itlawdlcoexbatx -itlawdlcoexpeerpause
-itlawdlcoexbatrace itlawdltxqueue=4096 -tgldmic -hcresolve hcboost=2048
nmhdavol=1 hdauinputs=0 hdaubootargs=1
```

| Flag | Purpose |
|---|---|
| `amfi=0x80 amfi_get_out_of_my_way=0x1` | AMFI bypass required by the GPU/kext stack; AMFIPresence is active under it |
| `amfipresence=0x2` | TCC hardening plus iCloud handling |
| `alcid=11`, `nmhdavol=1`, `hdauinputs=0 hdaubootargs=1` | HDAUniversal audio layout and TGLDmic-only input |
| `-tgldmic` | Intel Smart Sound DMIC microphone driver |
| `-allow3d`, `nvfb*`, `nvaccel`, `nvrm*`, `gfxrst=4` | NVIDIA GPU / NVK / WhateverXe stack |
| `-btleadv` | BTLEAdvFixup Bluetooth LE advertising fix |
| `-itlawdl*` | Intel Wi-Fi driver flags; do not change without testing |
| `-hcresolve`, `hcboost=2048`, `ctrsmt=off`, `revpatch=sbvmm` | IntelHybridCores scheduler and CPU topology |
| `ipc_control_port_options=0` | legacy 32-bit IPC port compatibility |

`amfi=0x84` was also tested and behaves the same for TCC; `0x80` is kept because it is the proven
stable boot configuration on this laptop. The `-itlawdlcoexprobe` and `-itlawdlcoexbatrace` flags are
Wi-Fi diagnostic tools; remove them only when Wi-Fi logs are no longer needed.

## Verification

```bash
cd FakeDAMFI
./verify.sh                  # ESP config, live boot-args, loaded kext, hook symbol in kernel collection
./verify.sh --prompt         # also checks a recorded TCC grant
./verify-amfipresence.sh     # reads the kext, boot-args and IORegistry status
./verify-amfipresence.sh --verbose
./capture-load.sh            # records kext load and registry status
./collect.sh                 # collects logs and diagnostics
./verify-tcc.sh watch 60     # watch tccd while requesting Camera/Microphone access
```

Expected properties after boot with 1.9.4:

```
ioreg -rc AMFIPresence -l -w0 | grep -E '"(tcc|icloud|img|Stage|ProbeReached)"'
tcc     = ok var=0xffffff80043b0be8 (was=0)
stage   = publisher-off   lv-mode = 0x2   ProbeReached = yes
```

`verify.sh` exits 0 only when the ESP config, live boot-args, loaded kext and the hook symbol in
`BootKernelExtensions.kc` match. If a macOS update removes
`__ZN21ConfigurationSettings30enforceTCCEntitlementHardeningEv`, the script fails immediately instead
of waiting for odd TCC behaviour. On macOS 26, `IOLog` from OpenCore-injected kexts does not reach the
unified log; the IORegistry properties and the TCC prompt/grant are the proof that the hook works.

## AMFI lab bitmask (`lab.sh`)

`lab.sh` records and tests alternate AMFI bitmasks. The OCLP table explains the bits:

| Bit | Name | Effect |
|---|---|---|
| `0x02` | AMFI_ALLOW_INVALID_SIGNATURE | relax signature enforcement |
| `0x04` | AMFI_LV_ENFORCE_THIRD_PARTY | do not mark external binaries as platform binary |
| `0x80` | AMFI_ALLOW_EVERYTHING | disable signature enforcement and library validation |

`0x84` (`0x80` + `0x04`) was tested on 2026-12-06 and did not change the platform-binary marking on
macOS 26. The probe stayed `platform-binary-tagged`, so the `0x04` bit has no effect on 25.x and
`0x80` remains the baseline.

```bash
./lab.sh status                  # current mask, csflags probe, WindowServer crash, grant
./lab.sh lv                      # LV hook status published by the kext
./lab.sh set nomark              # write to the repo config only (not ESP)
./lab.sh set nomark --apply      # write to ESP + verify, for the next boot
./lab.sh restore --apply         # restore the proven baseline
./lab.sh probe                   # compile csflags.c and print this process's code-signing flags
```

Result interpretation: `verdict: platform-binary-tagged` means `tccd` will deny the prompt;
`normal third-party` means `tccd` will ask.

## Known limits and current state

- TCC permission dialogs for new apps still do not appear while `amfi=0x80` is active, because the
  kernel marks third-party binaries as platform binaries. Recorded grants through System Settings or
  `tccgrant.sh` are respected and keep working.
- The `icloud` slot in IORegistry can be empty because `probe()` publishes before `init()` patches it.
  Enabling the opt-in publisher (`amfipresence_diag=1`) is not proven safe on this machine.
- `AMFIPass.kext` is kept in `EFI/OC/Kexts` but disabled and locked to `MaxKernel=24.99.99`; it must
  not be injected on macOS 26.
- `MSIFanSMC` may show `!registered, !matched` in `ioreg`; that is cosmetic and its SMC keys and
  sysctls still work.

## Repository layout

| Path | Purpose |
|---|---|
| `AMFIPresence/` | kext source (`kern_amfipresence.cpp`, headers, `Info.plist`, `kern_info.c`) |
| `Makefile` | build rules; `make deps` fetches Lilu and MacKernelSDK |
| `verify.sh`, `verify-amfipresence.sh`, `verify-tcc.sh` | verification scripts |
| `capture-load.sh`, `collect.sh`, `find-kc.sh`, `ship.sh` | diagnostics and build helpers |
| `lab.sh`, `csflags.c` | AMFI bitmask lab and code-signing probe |
| `apply-build.sh` | install a local build into the EFI and refresh config |
| `assets/icons/` | project icon (1024 / 512 / 256 px) |
| `attic-20261211/` | local archive of retired one-off experiments, not tracked |

## License

MIT. Based on [awesomenull-dev/fakedAMFI](https://github.com/awesomenull-dev/fakedAMFI) (MIT); see
[LICENSE](LICENSE).
