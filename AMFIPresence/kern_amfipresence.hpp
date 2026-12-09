//
//  kern_amfipresence.hpp
//  AMFIPresence
//
//  Restores the parts of AppleMobileFileIntegrity's configuration that
//  Transparency, Consent and Control (TCC) relies on when SIP's kext-signing
//  bit is disabled (i.e. on a hackintosh).
//

#ifndef kern_amfipresence_hpp
#define kern_amfipresence_hpp

#include <Headers/kern_api.hpp>

#ifdef LILU_CUSTOM_IOKIT_INIT
/// Lilu skips its IOService implementation when LILU_CUSTOM_IOKIT_INIT is defined, so it is provided
/// here. probe() is used as a second arming point: it is the only entry point observed to run on
/// 25.6.0 (start() never does), so the publisher must not depend on init() having got past its guards.
class EXPORT PRODUCT_NAME : public IOService {
	OSDeclareDefaultStructors(PRODUCT_NAME)
public:
	IOService *probe(IOService *provider, SInt32 *score) override;
	bool start(IOService *provider) override;
	void stop(IOService *provider) override;
};

extern PRODUCT_NAME *ADDPR(selfInstance);
#endif /* LILU_CUSTOM_IOKIT_INIT */

class AMFIPresencePlugin {
public:
	/**
	 *  Register the AMFI kext load callback.
	 */
	void init();

	/**
	 *  Route mac_file_check_library_validation() once Lilu's kernel patcher is live.
	 */
	void bypassLibraryValidation(KernelPatcher &patcher);

	/// Publish every known status value on both independent channels: NVRAM and the plugin's own
	/// IOService properties (readable with ioreg).
	void publishEveryChannel();

	/// Publish the same values to the registry only. Called from probe(), which unlike start() runs on
	/// 25.6.0; it never writes NVRAM, so it is safe on the early-boot path.
	void publishRegistry();

	/// Arm the delayed thread_call publisher that makes those values readable without any route.
	void scheduleStatusPublish();

	/// Record from Lilu's patcher-load callback that it fired and whether kernel symbols resolve.
	void notePatcherLoad(KernelPatcher &patcher);

	/**
	 *  Patch AppleMobileFileIntegrity once Lilu hands it to us.
	 */
	void processKext(KernelPatcher &patcher, size_t index, mach_vm_address_t address, size_t size);
};

#endif /* kern_amfipresence_hpp */
