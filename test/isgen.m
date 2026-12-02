/* Test on pearOS: the framework's recipe in this process (what the agent calls: -[ISGenerationRequest generateImageReturningRecordIdentifiers:]) for a type: isgen UTI...
 * Prints the size of the image's data and the share of non-zero bytes; writes /tmp/isgen-<n>.png. */
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#import <objc/message.h>
#import <dlfcn.h>
int main(int argc, char **argv)
{
	setvbuf(stdout, NULL, _IOLBF, 0);
	@autoreleasepool {
		if (!dlopen("/System/Library/PrivateFrameworks/IconServices.framework/IconServices", RTLD_NOW)) { printf("IconServices: %s\n", dlerror()); return 1; }
		for (int a = 1; a < argc; a++) {
			id icon = ((id (*)(id, SEL, id))objc_msgSend)([NSClassFromString(@"ISTypeIcon") alloc], sel_registerName("initWithType:"), @(argv[a]));
			id d = ((id (*)(id, SEL, CGSize, double))objc_msgSend)([NSClassFromString(@"ISImageDescriptor") alloc], sel_registerName("initWithSize:scale:"), CGSizeMake(128, 128), 1.0);
			id req = [NSClassFromString(@"ISGenerationRequest") new];
			((void (*)(id, SEL, id))objc_msgSend)(req, sel_registerName("setIcon:"), icon);
			((void (*)(id, SEL, id))objc_msgSend)(req, sel_registerName("setImageDescriptor:"), d);
			id ids = nil;
			id img = ((id (*)(id, SEL, id *))objc_msgSend)(req, sel_registerName("generateImageReturningRecordIdentifiers:"), &ids);
			NSData *data = img ? [img valueForKey: @"data"] : nil;
			size_t nz = 0; const uint8_t *b = data.bytes; for (size_t i = 0; i < data.length; i++) if (b[i]) nz++;
			printf("%s: image %s, data %lu bytes, %zu non-zero, records %s\n", argv[a], img ? "yes" : "NO", (unsigned long)data.length, nz, [[ids description] UTF8String] ?: "(nil)");
			if (img && [img respondsToSelector: sel_registerName("CGImage")]) {
				CGImageRef cg = ((CGImageRef (*)(id, SEL))objc_msgSend)(img, sel_registerName("CGImage"));
				if (cg) { NSString *p = [NSString stringWithFormat: @"/tmp/isgen-%d.png", a]; CGImageDestinationRef dd = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath: p], CFSTR("public.png"), 1, NULL); CGImageDestinationAddImage(dd, cg, NULL); CGImageDestinationFinalize(dd); CFRelease(dd); printf("  %zux%zu written %s\n", CGImageGetWidth(cg), CGImageGetHeight(cg), p.UTF8String); }
			}
		}
	}
	return 0;
}
