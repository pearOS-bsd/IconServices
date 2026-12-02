/* Test on pearOS: what does the icon path give for a type or a file?  istype [-s SIZE] (UTI | /path/to/file)...
 * For a path: the type Launch Services / the type table gives (NSURLTypeIdentifierKey, the extension's preferred type), the conformance chain, then the icon through IconServices
 * the way the Dock and the Finder ask for it (ISTypeIcon initWithType:, getCGImageForImageDescriptor:completion:), and, for a path, the icon of NSWorkspace iconForFile:.
 * Writes /tmp/istype-<n>.png and prints size and share of visible pixels. */
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#import <objc/message.h>
#import <dlfcn.h>

static void Dump(NSString *what, CGImageRef im, int n)
{
	if (!im) { printf("  %s: NO IMAGE\n", what.UTF8String); return; }
	size_t w = CGImageGetWidth(im), h = CGImageGetHeight(im);
	CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
	uint8_t *px = calloc(w * h, 4);
	CGContextRef c = CGBitmapContextCreate(px, w, h, 8, w * 4, cs, kCGImageAlphaPremultipliedLast);
	CGContextDrawImage(c, CGRectMake(0, 0, w, h), im);
	size_t vis = 0, white = 0; for (size_t i = 0; i < w * h; i++) { if (px[i * 4 + 3] > 8) { vis++; if (px[i * 4] > 240 && px[i * 4 + 1] > 240 && px[i * 4 + 2] > 240) white++; } }
	printf("  %s: %zux%zu, %.1f%% visible, %.1f%% of them white\n", what.UTF8String, w, h, 100.0 * vis / (w * h), vis ? 100.0 * white / vis : 0);
	CGImageRef copy = CGBitmapContextCreateImage(c);
	NSString *p = [NSString stringWithFormat: @"/tmp/istype-%d.png", n];
	CGImageDestinationRef d = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath: p], CFSTR("public.png"), 1, NULL);
	if (d) { CGImageDestinationAddImage(d, copy, NULL); CGImageDestinationFinalize(d); CFRelease(d); printf("  written %s\n", p.UTF8String); }
	CGImageRelease(copy); CGContextRelease(c); CGColorSpaceRelease(cs); free(px);
}

int main(int argc, char **argv)
{
	setvbuf(stdout, NULL, _IOLBF, 0);
	@autoreleasepool {
		double size = 128; int first = 1;
		if (argc > 2 && !strcmp(argv[1], "-s")) { size = atof(argv[2]); first = 3; }
		if (!dlopen("/System/Library/PrivateFrameworks/IconServices.framework/IconServices", RTLD_NOW)) { printf("IconServices: %s\n", dlerror()); return 1; }
		dlopen("/System/Library/Frameworks/AppKit.framework/AppKit", RTLD_NOW);
		CFStringRef (*pref)(CFStringRef, CFStringRef, CFStringRef) = dlsym(RTLD_DEFAULT, "UTTypeCreatePreferredIdentifierForTag");
		Boolean (*conforms)(CFStringRef, CFStringRef) = dlsym(RTLD_DEFAULT, "UTTypeConformsTo");
		CFStringRef (*desc)(CFStringRef) = dlsym(RTLD_DEFAULT, "UTTypeCopyDescription");
		for (int a = first; a < argc; a++) {
			NSString *arg = @(argv[a]), *uti = arg; BOOL path = [arg hasPrefix: @"/"];
			printf("%s\n", argv[a]);
			if (path) {
				NSURL *u = [NSURL fileURLWithPath: arg]; NSString *t = nil; [u getResourceValue: &t forKey: (__bridge NSString *)kCFURLTypeIdentifierKey error: NULL];
				NSString *kind = nil; [u getResourceValue: &kind forKey: (__bridge NSString *)kCFURLLocalizedTypeDescriptionKey error: NULL];
				NSString *byext = arg.pathExtension.length && pref ? CFBridgingRelease(pref(CFSTR("public.filename-extension"), (__bridge CFStringRef)arg.pathExtension, CFSTR("public.data"))) : nil;
				printf("  NSURLTypeIdentifierKey: %s; by extension: %s; kind: %s\n", t.UTF8String ?: "(nil)", byext.UTF8String ?: "(nil)", kind.UTF8String ?: "(nil)");
				uti = t.length ? t : (byext ?: @"public.data");
			}
			if (desc) { NSString *d = CFBridgingRelease(desc((__bridge CFStringRef)uti)); printf("  UTTypeCopyDescription(%s): %s\n", uti.UTF8String, d.UTF8String ?: "(nil)"); }
			if (conforms) for (NSString *p in @[ @"public.data", @"public.text", @"public.plain-text", @"public.image", @"public.archive", @"public.script", @"public.executable", @"public.content" ]) printf("  %s%s", p.UTF8String, conforms((__bridge CFStringRef)uti, (__bridge CFStringRef)p) ? "=yes" : "=no");
			printf("\n");
			id icon = ((id (*)(id, SEL, id))objc_msgSend)([NSClassFromString(@"ISTypeIcon") alloc], sel_registerName("initWithType:"), uti);
			id d = ((id (*)(id, SEL, CGSize, double))objc_msgSend)([NSClassFromString(@"ISImageDescriptor") alloc], sel_registerName("initWithSize:scale:"), CGSizeMake(size, size), 1.0);
			__block CGImageRef got = NULL; __block BOOL done = NO;
			((void (*)(id, SEL, id, id))objc_msgSend)(icon, sel_registerName("getCGImageForImageDescriptor:completion:"), d, ^(CGImageRef im) { if (im) got = CGImageRetain(im); done = YES; });
			for (int i = 0; i < 200 && !done; i++) [[NSRunLoop currentRunLoop] runUntilDate: [NSDate dateWithTimeIntervalSinceNow: 0.1]];
			Dump(done ? @"ISTypeIcon" : @"ISTypeIcon (timeout)", got, a * 2);
			if (path) {
				Class W = NSClassFromString(@"NSWorkspace");
				if (W) {
					id ws = ((id (*)(id, SEL))objc_msgSend)(W, sel_registerName("sharedWorkspace"));
					id img = ((id (*)(id, SEL, id))objc_msgSend)(ws, sel_registerName("iconForFile:"), arg);
					CGImageRef cg = img ? ((CGImageRef (*)(id, SEL, void *, void *, void *))objc_msgSend)(img, sel_registerName("CGImageForProposedRect:context:hints:"), NULL, NULL, NULL) : NULL;
					Dump(@"NSWorkspace iconForFile:", cg, a * 2 + 1);
				}
			}
		}
	}
	return 0;
}
