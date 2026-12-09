// Minimal TCC trigger: asks for camera access so tccd has to decide a prompt policy.
// Build: clang -fobjc-arc -framework Foundation -framework AVFoundation -o /tmp/tccprobe tccprobe.m
#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>

int main(void) {
	@autoreleasepool {
		AVAuthorizationStatus before = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
		printf("camera status before: %ld (3=denied/restricted, 2=authorized, 0=notDetermined)\n", (long)before);

		__block BOOL done = NO;
		__block BOOL granted = NO;
		[AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo
		                        completionHandler:^(BOOL ok) {
			                        granted = ok;
			                        done = YES;
		                        }];

		NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:10];
		while (!done && [deadline timeIntervalSinceNow] > 0)
			[[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
			                         beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.2]];

		printf("request: answered=%d granted=%d\n", done, granted);
	}
	return 0;
}
