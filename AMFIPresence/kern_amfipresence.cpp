//
//  kern_amfipresence.cpp
//  AMFIPresence
//
//  Why this kext exists
//  --------------------
//  AppleMobileFileIntegrity starts with TCC entitlement hardening enabled:
//
//      static int tccEntitlementHardening = 1;
//      void configurationSettingsInit() {
//          if (!csr_check(CSR_ALLOW_UNSIGNED_KEXTS) || BootedDevice)
//              tccEntitlementHardening = 0;
//          ...
//      }
//
//  On a hackintosh the kext-signing bit is cleared, so AMFI disables its TCC
//  entitlement hardening.  tccd still asks AMFI for the requesting process's
//  TCC entitlements and for the hardening verdict; when hardening is off that
//  path no longer returns what TCC expects, and the "allow camera / microphone"
//  prompts silently never appear.  AMFI itself is perfectly present, it just
//  reports that it is not enforcing the TCC part.
//
//  This plugin hooks ConfigurationSettings::enforceTCCEntitlementHardening()
//  inside com.apple.driver.AppleMobileFileIntegrity and reports the hardening
//  as present again, i.e. it makes AMFI look to TCC exactly like it does on a
//  real Mac.  Signature enforcement is deliberately left untouched: kexts and
//  binaries accepted because of amfi=0x80 stay accepted.
//
//  It only does anything in the configuration it exists for: both
//  amfi=0x80 and amfi_get_out_of_my_way=0x1 must be on the command line.
//  Without those AMFI is either fully enforcing or was booted differently,
//  and the plugin stays out of the way entirely.
//

#include <Headers/kern_api.hpp>
#include <Headers/kern_nvram.hpp>
#include <Headers/kern_util.hpp>
#include <Headers/plugin_start.hpp>
#include <Headers/kern_version.hpp>

#include <kern/thread_call.h>
#include <mach/mach_time.h>

#include "kern_amfipresence.hpp"

static const char *bootargOff[] {
	"-amfipresenceoff"
};

static const char *bootargDebug[] {
	"-amfipresencedbg"
};

static const char *bootargBeta[] {
	"-amfipresencebeta"
};

enum PluginMode : uint32_t {
	/// Restore AMFI's TCC entitlement hardening (the reason this kext exists).
	ModeTCC    = 1U << 0,
	/// Also restore iCloud entitlement hardening, which is disabled by the same
	/// SIP check and breaks iCloud services on some setups. Off by default
	/// because it makes AMFI stricter than stock macOS for unentitled apps.
	ModeICloud = 1U << 1,
	/// Do not override anything, only log what AMFI reports.
	ModeReport = 1U << 2,
	/// Bypass library validation, the check that refuses the ad-hoc NVIDIA Metal bundle. This is
	/// what AMFIPass 1.4.1 was supposed to do and cannot on kernel 25.6.0. It is the 0x80 mask's
	/// other half without 0x80's platform-binary tagging, so TCC prompts can survive it.
	ModeLV     = 1U << 3,
};

static uint32_t pluginMode = ModeTCC;

/// 1.9.0: the AMFI kext-load callback fires before init() runs, so a mode read only inside init() was
/// too late. Measured on 1.8.6: the TCC half patched (it is unconditional), but the iCloud half never
/// ran with `amfipresence=0x2`, because processKext still saw the default ModeTCC. Both entry points
/// call this, and the boot-arg is read once.
static bool modeApplied;
static void applyRequestedMode() {
	if (modeApplied)
		return;

	uint32_t requested = 0;
	if (!PE_parse_boot_argn("amfipresence", &requested, sizeof(requested))) {
		// 1.9.1: boot-args are not readable this early (measured on 1.9.0: the TCC half patched, the
		// iCloud half never ran). Stay unapplied so init() tries again once the options node exists.
		return;
	}

	modeApplied = true;
	pluginMode = requested;
}

/// NVRAM is opt-in as well (amfipresence_nvram=1). Kernel-side NVRAM writes have never once succeeded
/// on this machine ("nvram=init-failed" on every boot that reached them) and the code paths that did
/// them froze two boots, so the proven default is: registry only, no NVStorage::init, no sync.
static bool nvramEnabled;

/// OpenCore-injected kexts cannot reach the unified log on macOS 26, so the result of every route is
/// published as an NVRAM variable instead (read back with `nvram -p | grep amfipresence-`):
///
/// This exists because of 2026-12-06 09:25: the kext loaded, nobody could tell whether the route had
/// been installed, and WindowServer aborted. A boot that hides the failure is worse than one that
/// shows it, and an inert boot (amfi=0x84, LV already off) is the safe place to read this.
///
/// NVRAM rather than the plugin's IOService: Lilu 1.7.3 calls pluginStart() from kern_start(), i.e.
/// while the kext is loaded and *before* IOKit probes the personality, so ADDPR(selfInstance) is still
/// nullptr at that point and setProperty() silently does nothing (measured on 1.2.0, boot 10:02).
/// Every publish re-flushes all known values, so a write that failed because NVRAM was not up yet is
/// retried by the next one.
static char nvMode[24];
static char nvKernel[160];
static char nvAmfi30[160];
static char nvAmfi29[160];
static char nvChannel[64];
static char nvPatcher[160];
static char nvFlow[96];
static char nvHistory[192];
static char nvArgs[240];
static char nvFlush[32];
static char nvStage[48];
static char nvDiag[64];
/// 1.6.4: verdict of the AMFI configuration-settings hook. Until now that route was silent in the
/// registry, so "prompts still denied" could not be told apart from "the hook never installed".
static char nvTcc[160];
/// 1.8.6: the iCloud half and the image probe used to be dropped on the floor, because publishStatus()
/// only knows the keys listed below. A patch that ran silently looked identical to one that never ran.
static char nvICloud[160];
static char nvImg[160];

/// Facts the publisher has to report about itself, because a silent publisher is indistinguishable from
/// one that never ran: whether init() got past its guards, and how many thread_calls were armed.
static bool initRan;
static uint32_t armedCalls;

/// Delay of the thread_call that is publishing right now, so each history entry can name itself.
static uint32_t publishDelay;

/// One token per publish that actually ran, appended to the IOService property "History". This is the
/// channel that survives a dead NVRAM: if History lists "+5s,+15s,..." the publisher was armed and
/// fired at those delays, and an empty amfipresence-* set then only blames the NVRAM write, not the
/// trigger. Kept short on purpose - the names have to fit in one property string.
static void recordPublish(const char *label) {
	char token[32];
	snprintf(token, sizeof(token), "%s%s", nvHistory[0] != '\0' ? "," : "", label);

	if (strlen(nvHistory) + strlen(token) >= sizeof(nvHistory))
		return;

	strncat(nvHistory, token, sizeof(nvHistory) - strlen(nvHistory) - 1);
}

/// Returns whether the NVRAM channel actually took the writes. The caller publishes that verdict on the
/// IOService channel, so "NVRAM keys are missing" no longer has to mean "nothing ran".
static bool flushStatus() {
	if (!nvramEnabled)
		return false;
	NVStorage nv;
	if (!nv.init()) {
		snprintf(nvFlush, sizeof(nvFlush), "nvram=init-failed");
		return false;
	}

	bool wroteAny = false;
	auto put = [&nv, &wroteAny](const char *key, const char *value) {
		if (value != nullptr && value[0] != '\0')
			wroteAny = nv.write(key, reinterpret_cast<const uint8_t *>(value), static_cast<uint32_t>(strlen(value)),
			                    NVStorage::OptRaw) || wroteAny;
	};

	put("amfipresence-mode", nvMode);
	put("amfipresence-lv-kernel", nvKernel);
	put("amfipresence-lv-amfi-30", nvAmfi30);
	put("amfipresence-lv-amfi-29", nvAmfi29);
	put("amfipresence-channel", nvChannel);
	put("amfipresence-patcher", nvPatcher);
	put("amfipresence-flow", nvFlow);
	put("amfipresence-args", nvArgs);
	put("amfipresence-stage", nvStage);
	put("amfipresence-diag", nvDiag);
	put("amfipresence-tcc", nvTcc);
	put("amfipresence-icloud", nvICloud);

	nv.sync();
	nv.deinit();

	snprintf(nvFlush, sizeof(nvFlush), wroteAny ? "nvram=ok" : "nvram=write-failed");
	return wroteAny;
}

/// Copy a status value into a fixed buffer of its *own* size.
///
/// 1.6.1: this used to be `strncpy(slot, value, 159); slot[159] = '\0';`, i.e. one constant length for
/// buffers of 24 (nvMode), 32 (nvFlush), 48 (nvStage), 64 (nvChannel) and 96 (nvFlow) bytes. The build
/// is fortified, so that call compiles to `___strncpy_chk(dst, src, 159, sizeof dst)`, which checks the
/// length first and calls __chk_fail() -> panic() before copying a single byte. `publishStatus("mode",
/// ...)` is the first thing init() does after its guards, which is exactly where the 2026-12-08 panic
/// died: com.awesomenull.fakedamfi, kernel_task, uptime 1.019 s, no hook installed yet.
/// snprintf() cannot express that mistake: it takes the real capacity and always terminates.
template <size_t N>
static void storeSlot(char (&slot)[N], const char *value) {
	snprintf(slot, N, "%s", value);
}

static void publishStatus(const char *key, const char *value) {
	if (!strcmp(key, "mode"))
		storeSlot(nvMode, value);
	else if (!strcmp(key, "lv-mode"))
		storeSlot(nvMode, value);
	else if (!strcmp(key, "lv-kernel"))
		storeSlot(nvKernel, value);
	else if (!strcmp(key, "lv-amfi-30"))
		storeSlot(nvAmfi30, value);
	else if (!strcmp(key, "lv-amfi-29"))
		storeSlot(nvAmfi29, value);
	else if (!strcmp(key, "channel"))
		storeSlot(nvChannel, value);
	else if (!strcmp(key, "patcher"))
		storeSlot(nvPatcher, value);
	else if (!strcmp(key, "flow"))
		storeSlot(nvFlow, value);
	else if (!strcmp(key, "args"))
		storeSlot(nvArgs, value);
	else if (!strcmp(key, "diag"))
		storeSlot(nvDiag, value);
	else if (!strcmp(key, "stage"))
		storeSlot(nvStage, value);
	else if (!strcmp(key, "tcc"))
		storeSlot(nvTcc, value);
	else if (!strcmp(key, "icloud"))
		storeSlot(nvICloud, value);
	else if (!strcmp(key, "img"))
		storeSlot(nvImg, value);

	// 1.6.2: store only. This used to call flushStatus() here, i.e. NVStorage::init() plus up to eleven
	// variable writes plus sync on whatever context called publishStatus - at boot that is init() about
	// one second in, where this machine has never had a working NVRAM write (published "nvram=init-failed"
	// on every boot that got that far). The registry copy of the same values is published by probe(),
	// which is known to run, so nothing is lost by keeping the early path NVRAM-free; the NVRAM channel
	// is still filled by publishEveryChannel() from start() and by the opt-in amfipresence_diag publisher.
}

/// 1.5.2: no hook touches NVRAM any more. 1.5.1 called NVStorage::init()/flush() from inside the csops
/// and AMFI entitlement hooks, and the 2026-12-07 boot froze at the Apple logo (no progress bar, no
/// panic, no log) with mask 0x19 - a multi-key NVRAM flush from those kernel paths is the only thing
/// this kext does that could block there. Route verdicts are published to the registry from probe().

static void publishRoute(const char *key, const char *symbol, mach_vm_address_t address, bool ok,
                         KernelPatcher::Error error) {
	char value[160];

	if (ok)
		snprintf(value, sizeof(value), "ok %s @ 0x%llx", symbol, static_cast<unsigned long long>(address));
	else
		snprintf(value, sizeof(value), "FAILED %s (addr 0x%llx, err %d)", symbol,
		         static_cast<unsigned long long>(address), static_cast<int>(error));

	publishStatus(key, value);
}

/// The 0x80 bit (with amfi_get_out_of_my_way=0x1) is the proven bypass. A mask that only relaxes
/// signature checks (0x02) is the other supported setup, and then ModeLV is mandatory: without the
/// 0x80 bit nothing else lets WindowServer map the ad-hoc Metal bundle.
static constexpr int requiredAMFIMask   = 0x80;
static constexpr int requiredOutOfMyWay = 0x1;
static constexpr int relaxedSigMask     = 0x02;

static const char *pathAMFI[] {
	"/System/Library/Extensions/AppleMobileFileIntegrity.kext/Contents/MacOS/AppleMobileFileIntegrity"
};

static KernelPatcher::KextInfo kextAMFI {
	"com.apple.driver.AppleMobileFileIntegrity",
	pathAMFI,
	arrsize(pathAMFI),
	{true}, // already loaded: process it as soon as Lilu is up
	{},
	KernelPatcher::KextInfo::Unloaded
};

/// Private C++ singleton inside AppleMobileFileIntegrity.kext. We only ever
/// pass its pointer back to the original implementation.
struct ConfigurationSettings;

static constexpr uint8_t kGetterHead[] = {0x55, 0x48, 0x89, 0xe5, 0x83, 0x3d};
static constexpr uint8_t kGetterTail[] = {0x0f, 0x95, 0xc0, 0x5d, 0xc3};

/// Kernel entry point that dispatches to the AMFI policy for library validation. AMFI logs
/// "Library Validation failed: Rejecting '<bundle>' ... mapping process is a platform binary, but
/// mapped file is not" from inside that policy and returns EPERM; returning 0 here means the policy
/// is never consulted, so the bundle maps. Signature enforcement is untouched.
///
///   int mac_file_check_library_validation(struct proc *proc, struct fileglob *fg,
///       off_t slice_offset, user_long_t error_message, size_t error_message_size);
///
/// AMFI also keeps *private* copies of that check and calls those instead of the exported symbol -
/// __Z30_file_check_library_validationP4procP8fileglobxxm @ ffffff8001b7afcc sits right next to
/// ConfigurationSettings::enforceTCCEntitlementHardening (which prints "Library Validation failed"),
/// and __ZL29_file_check_library_validationP4procP8fileglobxxm lives in another module. Hooking only
/// the exported symbol left the 0x02 boot dying exactly as before (5 WindowServer aborts, 09:25).
struct proc;
struct fileglob;

using tFileCheckLV = int (*)(struct proc *, struct fileglob *, off_t, user_long_t, size_t);

static int (*orgMacFileCheckLV)(struct proc *, struct fileglob *, off_t, user_long_t, size_t) {nullptr};
static tFileCheckLV orgFileCheckLV30 {nullptr};
static tFileCheckLV orgFileCheckLV29 {nullptr};

/// Wrapper for the kernel copy of the check, used by bypassLibraryValidation() (ModeLV).
static int wrapMacFileCheckLV(struct proc *, struct fileglob *, off_t, user_long_t, size_t) {
	return 0;
}

static int wrapFileCheckLV(struct proc *, struct fileglob *, off_t, user_long_t, size_t) {
	return 0;
}

/// Route one private LV check inside a kext, then say whether it worked.
///
/// The kext's own Mach-O may keep its symbol table, or may not (the whole BootKernelExtensions
/// collection carries those symbols in one table). Both lookups are tried before giving up, so a
/// failed first attempt does not cost another reboot.
static void lvRouteKext(KernelPatcher &patcher, size_t index, mach_vm_address_t address, size_t size,
                        const char *symbol, tFileCheckLV wrapper, tFileCheckLV &org, const char *key) {
	auto target = patcher.solveSymbol(index, symbol, address, size);
	size_t where = index;

	if (target == 0) {
		patcher.clearError();
		target = patcher.solveSymbol(KernelPatcher::KernelID, symbol);
		where = KernelPatcher::KernelID;
	}

	if (target == 0) {
		publishRoute(key, symbol, 0, false, patcher.getError());
		patcher.clearError();
		return;
	}

	KernelPatcher::RouteRequest request {symbol, wrapper, org};
	bool routed = where == KernelPatcher::KernelID ? patcher.routeMultiple(where, &request, 1)
	                                              : patcher.routeMultiple(where, &request, 1, address, size);
	publishRoute(key, symbol, target, routed, routed ? KernelPatcher::Error::NoError : patcher.getError());

	if (routed)
		SYSLOG("amfipresence", "library validation bypassed in kext %s", symbol);
	else
		patcher.clearError();
}

/// 1.6.5: the csops hook lived in this file and was deleted. Routing `_csops` through Lilu cannot work
/// on this kernel - the trampoline jumps to a truncated address and the machine panics
/// (Kernel-2026-12-08-074331.panic: `wrapCsops+0x30` -> page fault, non-canonical CR2). What restores
/// the prompts on 25.6.0 is the AMFI hardening data patch in processKext, not a hook.

/**
 *  Check that the machine was booted with AMFI relaxed, which is the only configuration this plugin
 *  is meant for. The verdict is always logged so an inactive plugin is visible in the boot log.
 */
static bool amfiBypassRequested(int &amfiMask) {
	int outOfMyWay = 0;

	bool hasMask = PE_parse_boot_argn("amfi", &amfiMask, sizeof(amfiMask));
	bool hasOutOfMyWay = PE_parse_boot_argn("amfi_get_out_of_my_way", &outOfMyWay, sizeof(outOfMyWay));

	bool bypass = hasMask && (amfiMask & requiredAMFIMask) && hasOutOfMyWay && outOfMyWay == requiredOutOfMyWay;
	bool relaxed = hasMask && (amfiMask & relaxedSigMask);

	// bypass alone is the documented setup (amfi=0x80 amfi_get_out_of_my_way=0x1) and this branch used to
	// require `relaxed` too, so 0x80 without the 0x02 bit - the configuration this machine actually boots
	// - fell through to the "leaving AMFI untouched" log and the plugin never activated once. Measured
	// 2026-12-07 08:43 on 1.4.3: args=amfi=0x84 out=0x1, Stage=start, Armed=0.
	if (bypass) {
		SYSLOG("amfipresence", "AMFI bypass is active (amfi=0x%x get_out_of_my_way=0x%x), restoring its configuration",
			   static_cast<unsigned>(amfiMask), static_cast<unsigned>(outOfMyWay));
		return true;
	}

	if (relaxed) {
		SYSLOG("amfipresence", "AMFI signature enforcement is relaxed (amfi=0x%x), restoring its configuration",
			   static_cast<unsigned>(amfiMask));
		return true;
	}

	SYSLOG("amfipresence", "needs the 0x%x bit with amfi_get_out_of_my_way=0x%x, or a 0x%x mask (got %s0x%x and %s0x%x), leaving AMFI untouched",
		   static_cast<unsigned>(requiredAMFIMask), static_cast<unsigned>(requiredOutOfMyWay),
		   static_cast<unsigned>(relaxedSigMask),
		   hasMask ? "" : "unset/", static_cast<unsigned>(hasMask ? amfiMask : 0),
		   hasOutOfMyWay ? "" : "unset/", static_cast<unsigned>(hasOutOfMyWay ? outOfMyWay : 0));
	return false;
}

static bool forceHardening(mach_vm_address_t variable) {
	if (MachInfo::setKernelWriting(true, KernelPatcher::kernelWriteLock) != KERN_SUCCESS)
		return false;

	*reinterpret_cast<volatile int32_t *>(variable) = 1;

	MachInfo::setKernelWriting(false, KernelPatcher::kernelWriteLock);

	return *reinterpret_cast<const volatile int32_t *>(variable) == 1;
}

/// Layout offsets of AppleMobileFileIntegrity, measured from the start of the image that processKext
/// hands over. Relative offsets keep the KASLR slide out of the arithmetic entirely.
///
/// 1.9.0: one entry per kernel version, because the layout moves when Apple rebuilds the kext. The
/// version is read from the kernel's `version` string, and the first entry is also the fallback when
/// the string cannot be read. Measured on the live BootKernelExtensions 25.6.0: TCC getter at
/// image + 0x7b19 landing on image + 0x3ebe8, iCloud getter at +0x7b29 landing on +0x3ebec. Twelve
/// getters share that shape on 25G342, so every candidate is verified against these numbers.
struct HardeningOffsets {
	const char *kernelVersion;
	size_t getterTCC;
	size_t varOffTCC;
	size_t getterICloud;
	size_t varOffICloud;
};

static constexpr HardeningOffsets kOffsetTable[] {
	{"25.6.0", 0x7b19, 0x3ebe8, 0x7b29, 0x3ebec},
};

/// Read "Darwin Kernel Version 25.6.0: ..." from the kernel's `version` symbol and keep just the
/// version number. Returns nullptr when the symbol or the text is missing, so callers fall back to
/// the first table entry instead of guessing.
static const char *kernelVersionString(KernelPatcher &patcher) {
	static char build[24];
	if (build[0] != '\0')
		return build;

	auto address = patcher.solveSymbol(KernelPatcher::KernelID, "_version");
	if (address == 0) {
		patcher.clearError();
		return nullptr;
	}

	const char *text = reinterpret_cast<const char *>(address);
	const char *marker = "Version ";
	const char *start = nullptr;

	for (const char *p = text; p != nullptr && *p != '\0' && p < text + 512; ++p) {
		if (!strncmp(p, marker, strlen(marker))) {
			start = p + strlen(marker);
			break;
		}
	}

	if (start == nullptr)
		return nullptr;

	size_t used = 0;
	while (*start != '\0' && *start != ':' && *start != ' ' && used + 1 < sizeof(build))
		build[used++] = *start++;
	build[used] = '\0';

	return used != 0 ? build : nullptr;
}

/// Pick the offsets for the running kernel. Unknown versions return the first entry, which is the
/// current layout, so the kext keeps working on the build it was written for.
static const HardeningOffsets &offsetsForKernel(KernelPatcher &patcher) {
	const char *version = kernelVersionString(patcher);

	if (version != nullptr) {
		for (auto &entry : kOffsetTable) {
			if (!strcmp(entry.kernelVersion, version))
				return entry;
		}

		char note[160];
		snprintf(note, sizeof(note), "kernel %s not in table, using %s", version, kOffsetTable[0].kernelVersion);
		SYSLOG("amfipresence", "%s", note);
		publishStatus("img", note);
	}

	return kOffsetTable[0];
}

/// Last resort, and independent of where the image starts: these getters are compiled as a run of
/// five 16-byte functions (variables 0xBdc, 0xBe0, 0xBe8, 0xBEc and one outlier). TCC is the fourth
/// of the run and iCloud the fifth. Belts are required at this point because the base the patcher
/// reports is the only thing that can shift the absolute offsets.
static mach_vm_address_t findRunGetter(mach_vm_address_t imageBase, size_t imageSize, const char *key) {
	auto base = reinterpret_cast<const uint8_t *>(imageBase);
	size_t span = 0x0b + sizeof(kGetterTail);
	if (imageSize <= span)
		return 0;

	size_t hits[64] {};
	size_t count = 0;

	for (size_t off = 0; off + span <= imageSize && count < arrsize(hits); ++off) {
		if (memcmp(base + off, kGetterHead, sizeof(kGetterHead)) != 0)
			continue;
		if (memcmp(base + off + 0x0b, kGetterTail, sizeof(kGetterTail)) != 0)
			continue;
		hits[count++] = off;
	}

	for (size_t first = 0; first < count; ++first) {
		size_t run = 1;
		while (first + run < count && hits[first + run] == hits[first + run - 1] + 16)
			++run;
		if (run < 5)
			continue;

		size_t index = !strcmp(key, "icloud") ? 4 : 3;
		if (index >= run)
			return 0;

		size_t off = hits[first + index];
		int32_t disp = 0;
		memcpy(&disp, base + off + 6, sizeof(disp));

		// The two functions must act on variables four bytes apart; anything else is a different run.
		size_t next = hits[first + (index == 3 ? 4 : index)];
		int32_t nextDisp = 0;
		memcpy(&nextDisp, base + next + 6, sizeof(nextDisp));
		int64_t varOff = static_cast<int64_t>(off) + 0x0b + static_cast<int64_t>(disp);
		int64_t nextVarOff = static_cast<int64_t>(next) + 0x0b + static_cast<int64_t>(nextDisp);
		if (varOff % 4 != 0 || nextVarOff - varOff != 4)
			continue;

		return imageBase + static_cast<mach_vm_address_t>(off);
	}

	return 0;
}

/// Write 1 into one hardening variable, but only after proving the address is the right one.
///
/// 1.8.4 history: 1.8.3 derived the slide from the kernel collection header it found by walking back
/// from &IOLog, and assumed that header sits 0x100000 under the kernel text base. It sits 0xE8000
/// under it, so the getter was read ~96 KB past its real address: shape-mismatch every boot and no
/// patch was ever applied. Nothing here uses a slide. The variable is confirmed three ways before the
/// write: the getter shape, the displacement landing on the documented offset, and the current value
/// being a hardening flag (0 or 1). Any failure logs and writes nothing.
static bool patchHardening(mach_vm_address_t imageBase, size_t imageSize, const char *key,
                           size_t getterOffset, size_t varOffset) {
	char value[192];
	mach_vm_address_t func = imageBase + static_cast<mach_vm_address_t>(getterOffset);
	mach_vm_address_t variable = 0;

	bool shapeOk = getterOffset + 0x0b + sizeof(kGetterTail) <= imageSize;
	if (shapeOk) {
		auto bytes = reinterpret_cast<const uint8_t *>(func);
		shapeOk = memcmp(bytes, kGetterHead, sizeof(kGetterHead)) == 0 &&
		          memcmp(bytes + 0x0b, kGetterTail, sizeof(kGetterTail)) == 0;
		if (shapeOk) {
			int32_t disp = 0;
			memcpy(&disp, bytes + 6, sizeof(disp));
			func = imageBase + static_cast<mach_vm_address_t>(getterOffset);
			variable = func + 0x0b + static_cast<mach_vm_address_t>(static_cast<int64_t>(disp));
			shapeOk = variable == imageBase + static_cast<mach_vm_address_t>(varOffset);
		}
	}

	if (!shapeOk) {
		func = findRunGetter(imageBase, imageSize, key);
		if (func == 0) {
			snprintf(value, sizeof(value), "not-found img=0x%llx size=%zu want=+0x%zx",
			         (unsigned long long)imageBase, imageSize, varOffset);
			SYSLOG("amfipresence", "%s", value);
			publishStatus("img", value);
			return false;
		}

		auto bytes = reinterpret_cast<const uint8_t *>(func);
		int32_t disp = 0;
		memcpy(&disp, bytes + 6, sizeof(disp));
		variable = func + 0x0b + static_cast<mach_vm_address_t>(static_cast<int64_t>(disp));
		SYSLOG("amfipresence", "%s getter found by scan at img+0x%llx", key,
		       (unsigned long long)(func - imageBase));
	}

	int32_t current = *reinterpret_cast<const volatile int32_t *>(variable);
	if (current != 0 && current != 1) {
		snprintf(value, sizeof(value), "refused var=0x%llx value=%d",
		         (unsigned long long)variable, current);
		SYSLOG("amfipresence", "%s", value);
		publishStatus("img", value);
		return false;
	}

	bool ok = forceHardening(variable);

	if (ok)
		snprintf(value, sizeof(value), "ok var=0x%llx (was=%d)", (unsigned long long)variable, current);
	else
		snprintf(value, sizeof(value), "FAILED var=0x%llx", (unsigned long long)variable);
	SYSLOG("amfipresence", "%s", value);
	publishStatus(key, value);
	return ok;
}

/// True once the image that holds the hardening getters was found and patched.
///
/// 1.8.4: processKext runs more than once on this machine, with images that are not the one holding
/// the getters (measured: 0xffffff801b119000, 671744 bytes, while AMFI itself is at
/// 0xffffff8001b72000). The last call used to overwrite the published status with its own
/// "not-found", which hid the result of the real one. The first image that verifies wins, and the
/// rest are ignored.
static bool tccPatched = false;

/// 1.9.1: the image that held the getters, kept so the iCloud half can be finished from init() after
/// the boot-arg is readable. Without this, `amfipresence=0x2` patched TCC only.
static mach_vm_address_t hardeningImage;
static size_t hardeningSize;
static size_t icloudGetterOff;
static size_t icloudVarOff;
static bool icloudPatched;

void AMFIPresencePlugin::processKext(KernelPatcher &patcher, size_t index, mach_vm_address_t address, size_t size) {
	applyRequestedMode();

	if (pluginMode & ModeReport) {
		publishStatus("tcc-report", "n/a");
		patcher.clearError();
		return;
	}

	if (pluginMode & ModeLV) {
		lvRouteKext(patcher, index, address, size,
		            "__Z30_file_check_library_validationP4procP8fileglobxxm",
		            wrapFileCheckLV, orgFileCheckLV30, "lv-kext-30");
		lvRouteKext(patcher, index, address, size,
		            "__ZL29_file_check_library_validationP4procP8fileglobxxm",
		            wrapFileCheckLV, orgFileCheckLV29, "lv-kext-29");
	}

	if (tccPatched)
		return;

	char info[160];
	snprintf(info, sizeof(info), "trying img=0x%llx size=%zu", (unsigned long long)address, size);
	publishStatus("img", info);

	const HardeningOffsets &offsets = offsetsForKernel(patcher);

	if (!patchHardening(address, size, "tcc", offsets.getterTCC, offsets.varOffTCC))
		return;

	tccPatched = true;
	hardeningImage = address;
	hardeningSize = size;
	icloudGetterOff = offsets.getterICloud;
	icloudVarOff = offsets.varOffICloud;

	if (pluginMode & ModeICloud) {
		if (patchHardening(address, size, "icloud", icloudGetterOff, icloudVarOff))
			icloudPatched = true;
	}

	// 1.9.4: no registry write from here. 1.9.3 called publishRegistry() at the end of this callback,
	// and the boot after it never reached login (no panic, no kernel log - the signature of a stall,
	// not a fault). This callback runs on the kext-load thread while IOKit is still matching the
	// service, and setProperty() takes the registry lock from a different thread than the one that
	// holds it. Status stays with probe(), which is the entry point measured to run on 25.6.0.
}

void AMFIPresencePlugin::init() {
	// Recorded before any guard: "init=no" in the published flow means every return below fired, which
	// rules the plugin's own mode parsing out as the reason nothing is published.
	initRan = true;

	// 1.6.3: NVRAM off unless asked for. Set before anything can reach flushStatus().
	int nvramFlag = 0;
	nvramEnabled = PE_parse_boot_argn("amfipresence_nvram", &nvramFlag, sizeof(nvramFlag)) && nvramFlag != 0;

	// How far init() got, one marker per stop. probe() publishes it, and probe() is known to run, so the
	// answer arrives on the next boot without waiting for a thread_call to fire.
	snprintf(nvStage, sizeof(nvStage), "start");

	// Published before the guards, and armed before them too: measured on the 2026-12-07 boot, init()
	// stopped at the very first guard (Armed=0, no lv-mode), which made every later diagnostic
	// unreachable. Diagnostics must survive the guards, otherwise they only describe the boots where
	// nothing was wrong.
	{
		char raw[128] {0};
		boolean_t haveRaw = PE_get_default("boot-args", raw, sizeof(raw));

		int maskProbe = 0, outProbe = 0;
		bool haveMask = PE_parse_boot_argn("amfi", &maskProbe, sizeof(maskProbe));
		bool haveOut = PE_parse_boot_argn("amfi_get_out_of_my_way", &outProbe, sizeof(outProbe));

		snprintf(nvArgs, sizeof(nvArgs), "amfi=%s0x%x out=%s0x%x raw=%s", haveMask ? "" : "unset/",
		         static_cast<unsigned>(haveMask ? maskProbe : 0), haveOut ? "" : "unset/",
		         static_cast<unsigned>(haveOut ? outProbe : 0), haveRaw ? raw : "(unreadable)");
	}

	int amfiMask = 0;
	if (!amfiBypassRequested(amfiMask))
		return;

	snprintf(nvStage, sizeof(nvStage), "guard-pass");

	applyRequestedMode();

	bool reportOnly = (pluginMode & ModeReport) != 0;

	// 1.9.1: finish the iCloud half here when processKext ran before the boot-arg was readable.
	if (!reportOnly && !icloudPatched && (pluginMode & ModeICloud) && hardeningImage != 0) {
		if (patchHardening(hardeningImage, hardeningSize, "icloud", icloudGetterOff, icloudVarOff))
			icloudPatched = true;
		SYSLOG("amfipresence", "iCloud patch finished from init()");

		// 1.9.2: probe() publishes the registry copy and can run before init() (measured on 1.9.1:
		// tcc visible, icloud missing although the slot was filled here). Publish again after the
		// late patch; when init() runs first, selfInstance is still null and probe() covers it later.
		publishRegistry();
	}

	// No 0x80 bit means signature enforcement is still on and WindowServer will refuse the ad-hoc
	// Metal bundle unless library validation is bypassed. Doing it automatically here turns a
	// certain hang at display init into a working boot; ModeReport keeps its hands off.
	if (!(amfiMask & requiredAMFIMask) && !reportOnly)
		pluginMode |= ModeLV;

	// 1.6.0: with 0x80 in the mask (0x80, 0x84, ...) AMFI is already in ALLOW_EVERYTHING, so library
	// validation is off before any hook exists and routing it changes nothing for the GPU. It does
	// cost three code patches - _mac_file_check_library_validation in the kernel plus the two private
	// __Z30/__ZL29 copies inside AMFI - and 0x19 (TCC|LV|Prompt) was the only boot that ever had them
	// and the only boot that panicked (2026-12-07 10:07, after EB|LOG:EXITBS:START). Asking for LV
	// under 0x80 is therefore ignored instead of honoured: same result, no patches.
	if ((amfiMask & requiredAMFIMask) && (pluginMode & ModeLV)) {
		pluginMode &= ~static_cast<uint32_t>(ModeLV);
		SYSLOG("amfipresence", "amfi=0x%x already disables library validation, not routing the LV checks",
		       static_cast<unsigned>(amfiMask));
		publishStatus("lv-mode", "skipped (0x80 already disables library validation)");
	}

	// 1.6.5: the old prompt bit (0x10) is no longer part of the mask. A boot-arg that still carries it
	// keeps working - unknown bits are ignored, so `amfipresence=0x11` is read as a TCC-only request.
	if ((pluginMode & (ModeTCC | ModeICloud | ModeLV | ModeReport)) == 0) {
		SYSLOG("amfipresence", "invalid amfipresence=%u, falling back to TCC only", pluginMode);
		pluginMode = ModeTCC;
	}

	snprintf(nvStage, sizeof(nvStage), "mode");
	SYSLOG("amfipresence", "starting with mode 0x%x", pluginMode);
	{
		char modeText[16];
		snprintf(modeText, sizeof(modeText), "0x%x", pluginMode);
		publishStatus("mode", modeText);
	}

	// Opt-in since 1.5.1. 1.5.0 was the first build whose guard passed, so it was also the first to
	// reach scheduleStatusPublish() - and that boot hung before login with no panic and no kernel log,
	// the same signature as 1.3.8, which armed the same publisher from probe(). Until the timer path is
	// proven, a normal boot has to behave exactly like 1.4.3, which boots: probe() and start() still
	// publish, only the delayed thread_calls are gone.
	int diagFlag = 0;
	bool diagPublisher = PE_parse_boot_argn("amfipresence_diag", &diagFlag, sizeof(diagFlag)) && diagFlag != 0;
	if (diagPublisher) {
		scheduleStatusPublish();
		snprintf(nvStage, sizeof(nvStage), "armed=%u", static_cast<unsigned>(armedCalls));
	} else {
		snprintf(nvStage, sizeof(nvStage), "publisher-off");
		publishStatus("diag", "off (no amfipresence_diag=1)");
	}

	// Records whether the patcher-load callback runs at all - the one fact the publisher cannot see.
	lilu.onPatcherLoadForce([](void *user, KernelPatcher &patcher) {
		static_cast<AMFIPresencePlugin *>(user)->notePatcherLoad(patcher);
	}, this);

	// Kernel symbols can only be routed after Lilu's patcher is initialised, which is exactly what
	// this callback reports. Routing from init() would find no patcher yet.
	if (!reportOnly && (pluginMode & ModeLV)) {
		lilu.onPatcherLoadForce([](void *user, KernelPatcher &patcher) {
			auto self = static_cast<AMFIPresencePlugin *>(user);
			if (pluginMode & ModeLV)
				self->bypassLibraryValidation(patcher);
		}, this);
	}

	// ModeLV needs this callback too: the private copies of the check live inside AMFI.
	if (!(pluginMode & (ModeTCC | ModeICloud | ModeLV)))
		return;
	lilu.onKextLoadForce(&kextAMFI, 1,
		[](void *user, KernelPatcher &patcher, size_t index, mach_vm_address_t address, size_t size) {
			static_cast<AMFIPresencePlugin *>(user)->processKext(patcher, index, address, size);
		}, this);
}

void AMFIPresencePlugin::bypassLibraryValidation(KernelPatcher &patcher) {
	KernelPatcher::RouteRequest request {
		"_mac_file_check_library_validation",
		wrapMacFileCheckLV, orgMacFileCheckLV};

	auto target = patcher.solveSymbol(KernelPatcher::KernelID, "_mac_file_check_library_validation");
	bool routed = patcher.routeMultiple(KernelPatcher::KernelID, &request, 1);
	publishRoute("lv-kernel", "_mac_file_check_library_validation", target, routed,
	             routed ? KernelPatcher::Error::NoError : patcher.getError());

	if (routed)
		SYSLOG("amfipresence", "library validation is bypassed (mac_file_check_library_validation)");
	else {
		SYSLOG("amfipresence", "failed to bypass library validation (%d)", patcher.getError());
		patcher.clearError();
	}
}

/// Resolve one kernel symbol and leave the patcher's error state clean either way, so a missing symbol
/// never looks like a failure of the route that comes after it.
static mach_vm_address_t resolveKernelSymbol(KernelPatcher &patcher, const char *symbol) {
	auto address = patcher.solveSymbol(KernelPatcher::KernelID, symbol);
	if (address == 0)
		patcher.clearError();
	return address;
}

void AMFIPresencePlugin::publishEveryChannel() {
	// How far this plugin got, so an empty publisher is never ambiguous.
	snprintf(nvFlow, sizeof(nvFlow), "init=%s armed=%u", initRan ? "yes" : "no", static_cast<unsigned>(armedCalls));

	// Channel 1: NVRAM (nvram -p | grep amfipresence-). The verdict is published on channel 2 below.
	flushStatus();

	// Channel 2: the plugin's own IOService properties (ioreg -n AMFIPresence). Different storage, so a
	// failure in one of them still leaves the other readable.
	auto service = ADDPR(selfInstance);
	if (service == nullptr)
		return;

	auto put = [service](const char *key, const char *value) {
		if (value == nullptr || value[0] == '\0')
			return;

		auto str = OSString::withCString(value);
		if (str == nullptr)
			return;

		service->setProperty(key, str);
		str->release();
	};

	put("lv-mode", nvMode);
	put("lv-kernel", nvKernel);
	put("lv-amfi-30", nvAmfi30);
	put("lv-amfi-29", nvAmfi29);
	put("patcher", nvPatcher);
	put("flow", nvFlow);
	put("args", nvArgs);
	put("flush", nvFlush);
	put("stage", nvStage);
	put("diag", nvDiag);
	put("tcc", nvTcc);
	put("InitRan", initRan ? "yes" : "no");

	// Last, and only after the values above are in: History names this attempt, so it must be written
	// by an attempt that already ran rather than by the one that is running now.
	char label[24];
	if (publishDelay != 0)
		snprintf(label, sizeof(label), "+%us", static_cast<unsigned>(publishDelay));
	else
		snprintf(label, sizeof(label), "direct");
	recordPublish(label);
	put("History", nvHistory);
}

void AMFIPresencePlugin::publishRegistry() {
	// Registry-only status. probe() is the only entry point observed to run on 25.6.0 and start() never
	// does, so the route verdicts have to reach the registry from here. NVRAM is deliberately not
	// touched: flushing it from these paths is what froze the 2026-12-07 boot at the Apple logo.
	snprintf(nvFlow, sizeof(nvFlow), "init=%s armed=%u", initRan ? "yes" : "no", static_cast<unsigned>(armedCalls));

	auto service = ADDPR(selfInstance);
	if (service == nullptr)
		return;

	auto put = [service](const char *key, const char *value) {
		if (value == nullptr || value[0] == '\0')
			return;

		auto str = OSString::withCString(value);
		if (str == nullptr)
			return;

		service->setProperty(key, str);
		str->release();
	};

	put("lv-mode", nvMode);
	put("lv-kernel", nvKernel);
	put("lv-amfi-30", nvAmfi30);
	put("lv-amfi-29", nvAmfi29);
	put("patcher", nvPatcher);
	put("flow", nvFlow);
	put("args", nvArgs);
	put("flush", nvFlush);
	put("stage", nvStage);
	put("diag", nvDiag);
	put("tcc", nvTcc);
	put("icloud", nvICloud);
	put("img", nvImg);
}

static AMFIPresencePlugin amfiPresence;

/// The two earlier channels are both known not to work on 25.6.0: pluginStart() runs before
/// IODeviceTree:/options exists, and this plugin's IOService never reaches start() (measured on the
/// 2026-12-07 boot: it stays !registered, !matched). A delayed thread_call needs neither - kernel
/// threads exist when it is armed, and the deadline lands well after IOKit published the options node,
/// so route results stay readable even when no hook was installed at all.
///
/// Every symbol is resolved by name and each one is optional: when the publisher cannot be armed the
/// kext behaves exactly like the previous version instead of failing to load.
/// Both functions are linked directly (kern/thread_call.h and mach/mach_time.h) instead of being
/// resolved through the patcher. They are exported kernel symbols - verified with nm -gU on
/// BootKernelExtensions.kc: _thread_call_allocate ffffff80003bed50, _thread_call_enter_delayed
/// ffffff80003bf410, _mach_absolute_time ffffff80004d41b0 - and going through the patcher made the
/// publisher depend on a patcher-load callback that has not been observed to fire here, which is exactly
/// the dependency this channel exists to remove.

/// Static storage on purpose: thread_call hands the pointer back in the callback, so it has to outlive
/// the kext's init and never point at a stack frame.
/// Spread over two minutes: if the NVRAM service only becomes usable late in boot, the early attempts
/// fail and a later one still lands. Armed from init() only - arming from probe() is what made 1.3.8
/// restart the machine before login.
static const uint32_t statusPublishDelays[] {5, 15, 30, 45, 60, 90, 120};

static void publishAllChannels() {
	amfiPresence.publishEveryChannel();
}

static void publishFromThreadCall(void *param0, void *param1) {
	(void)param1;

	// The delay travels with the call itself. A single shared label would make every attempt report the
	// last one armed, so the +5s and +20s publishes would claim to be "+60s" and a stale timestamp would
	// look like a missed write.
	auto seconds = param0 != nullptr ? *static_cast<const uint32_t *>(param0) : 0;
	publishDelay = seconds;

	char channel[64];
	snprintf(channel, sizeof(channel), "threadcall +%us", static_cast<unsigned>(seconds));
	strncpy(nvChannel, channel, sizeof(nvChannel) - 1);
	nvChannel[sizeof(nvChannel) - 1] = '\0';
	if (seconds == 0)
		SYSLOG("amfipresence", "status published without a delay parameter, channel unknown");

	publishAllChannels();
}

void AMFIPresencePlugin::scheduleStatusPublish() {
	// Three attempts, because the first one may still land before NVRAM is usable and every publish is
	// idempotent (same keys, overwritten). Apple's x86_64 timebase is 1:1 with nanoseconds.
	uint32_t armed = 0;

	for (auto &delay : statusPublishDelays) {
		// Each call gets its own delay as the callback parameter, so the label written at +5s says +5s.
		thread_call_t call = thread_call_allocate(publishFromThreadCall, const_cast<uint32_t *>(&delay));
		if (call == nullptr)
			continue;

		// Not freed on purpose: one small allocation for the life of the boot, and freeing a thread
		// call from inside its own callback is the kind of cleanup that turns a diagnostic into a panic.
		thread_call_enter_delayed(call, mach_absolute_time() + static_cast<uint64_t>(delay) * 1000000000ULL);
		armed++;
	}

	armedCalls += armed;

	char summary[80];
	snprintf(summary, sizeof(summary), "armed %u of %u threadcalls (5..120s)", static_cast<unsigned>(armed),
	         static_cast<unsigned>(arrsize(statusPublishDelays)));
	SYSLOG("amfipresence", "%s", summary);
}

void AMFIPresencePlugin::notePatcherLoad(KernelPatcher &patcher) {
	// Independent of any route: this only records that Lilu's patcher-load callback ran for this plugin
	// and whether kernel symbols resolve at all. An empty amfipresence-patcher after a boot means the
	// callback never fired, which the publisher alone cannot distinguish from a failed route.
	// 1.6.5: the csops probe went away with the hook. The LV symbol proves the same thing - that kernel
	// symbols resolve from this callback at all - and it is still a symbol this build may route.
	auto lvSymbol = resolveKernelSymbol(patcher, "_mac_file_check_library_validation");

	char value[160];
	snprintf(value, sizeof(value), "fired lv-symbol=0x%llx", static_cast<unsigned long long>(lvSymbol));
	publishStatus("patcher", value);
}

#ifdef LILU_CUSTOM_IOKIT_INIT

OSDefineMetaClassAndStructors(PRODUCT_NAME, IOService)

PRODUCT_NAME *ADDPR(selfInstance) = nullptr;

IOService *PRODUCT_NAME::probe(IOService *provider, SInt32 *score) {
	ADDPR(selfInstance) = this;
	setProperty("VersionInfo", kextVersion);

	// The only plugin entry point observed to run on 25.6.0, so these properties are the only evidence
	// this plugin is alive at all. Deliberately nothing else happens here: 1.3.8 also armed its
	// thread_calls from probe() and the machine went into a boot loop, so during matching this code
	// does no allocation beyond these strings and touches no other registry node.
	setProperty("ProbeReached", "yes");
	setProperty("InitRan", initRan ? "yes" : "no");

	// How many thread_calls init() managed to arm. Without it, "History is empty" has two very
	// different meanings: init() returned before arming, or the calls were armed and never fired.
	char armed[16];
	snprintf(armed, sizeof(armed), "%u", static_cast<unsigned>(armedCalls));
	setProperty("Armed", armed);
	setProperty("Stage", nvStage[0] != '\0' ? nvStage : "none");

	// The route verdicts land here: probe() always runs on 25.6.0, and publishing them from the registry
	// keeps every hook free of NVRAM work (see publishRegistry).
	amfiPresence.publishRegistry();

	return ADDPR(startSuccess) ? IOService::probe(provider, score) : nullptr;
}

bool PRODUCT_NAME::start(IOService *provider) {
	ADDPR(selfInstance) = this;
	if (!IOService::start(provider)) {
		SYSLOG("init", "failed to start the parent");
		return false;
	}

	amfiPresence.publishEveryChannel();

	return ADDPR(startSuccess);
}

void PRODUCT_NAME::stop(IOService *provider) {
	ADDPR(selfInstance) = nullptr;
	IOService::stop(provider);
}

#endif /* LILU_CUSTOM_IOKIT_INIT */

PluginConfiguration ADDPR(config) {
	xStringify(PRODUCT_NAME),
	parseModuleVersion(xStringify(MODULE_VERSION)),
	LiluAPI::AllowNormal | LiluAPI::AllowInstallerRecovery,
	bootargOff,
	arrsize(bootargOff),
	bootargDebug,
	arrsize(bootargDebug),
	bootargBeta,
	arrsize(bootargBeta),
	KernelVersion::Mojave,
	KernelVersion::Tahoe,
	[]() {
		amfiPresence.init();
	}
};
