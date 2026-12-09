// Camera-access probe that reports into a file, so it can run as a bundled .app (own TCC identity).
#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>

static void report(NSString *line) {
	NSString *path = @"/tmp/tcc-result.txt";
	NSString *old = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
	NSString *merged = old ? [old stringByAppendingString:line] : line;
	[merged writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

int main(void) {
	@autoreleasepool {
		unlink("/tmp/tcc-result.txt");
		AVAuthorizationStatus before = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
		char buf[256];
		snprintf(buf, sizeof(buf), "status_before=%ld launched=%s\n", (long)before,
		         [[[NSProcessInfo processInfo] processName] UTF8String]);
		report([NSString stringWithUTF8String:buf]);

		__block BOOL done = NO;
		__block BOOL granted = NO;
		[AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo
		                        completionHandler:^(BOOL ok) {
			                        granted = ok;
			                        done = YES;
		                        }];

		NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:40];
		while (!done && [deadline timeIntervalSinceNow] > 0)
			[[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
			                         beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.2]];

		snprintf(buf, sizeof(buf), "answered=%d granted=%d\n", done, granted);
		report([NSString stringWithUTF8String:buf]);
	}
	return 0;
}
