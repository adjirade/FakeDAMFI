//
//  kern_info.c
//  AMFIPresence
//
//  Replaces the <Product>_info.c that Xcode's kernel-extension product type
//  generates, so the kext can be linked without an Xcode project. The kernel
//  looks up the bundle through this kmod_info record, and its start/stop
//  pointers must reach the entry points defined in Lilu's plugin_start.cpp.
//

#include <mach/mach_types.h>

extern kern_return_t AMFIPresence_kern_start(kmod_info_t *ki, void *data);
extern kern_return_t AMFIPresence_kern_stop(kmod_info_t *ki, void *data);

static kern_return_t amfipresence_start(kmod_info_t *ki, void *data) {
	return AMFIPresence_kern_start(ki, data);
}

static kern_return_t amfipresence_stop(kmod_info_t *ki, void *data) {
	return AMFIPresence_kern_stop(ki, data);
}

__attribute__((visibility("default")))
KMOD_EXPLICIT_DECL(com.awesomenull.fakedamfi, MODULE_VERSION, amfipresence_start, amfipresence_stop)

// Legacy kmod entry points, kept for parity with Xcode's generated file.
__private_extern__ kmod_start_func_t *_realmain = amfipresence_start;
__private_extern__ kmod_stop_func_t *_antimain = amfipresence_stop;

__private_extern__ int _kext_apple_cc = __APPLE_CC__;
