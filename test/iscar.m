/* Test on pearOS: the named images of an asset catalog through CoreUI (CUICatalog): iscar CAR.car [NAME...].  Without names: the list of names.  Writes /tmp/iscar-<name>.png */
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <objc/runtime.h>
int main(int argc, char **argv)
{
	setvbuf(stdout, NULL, _IOLBF, 0);
	@autoreleasepool {
		if (argc < 2) return 2;
		if (!dlopen("/System/Library/PrivateFrameworks/CoreUI.framework/CoreUI", RTLD_NOW)) { printf("CoreUI: %s\n", dlerror()); return 1; }
		NSError *e = nil;
		id cat = ((id (*)(id, SEL, id, NSError **))objc_msgSend)([NSClassFromString(@"CUICatalog") alloc], sel_registerName("initWithURL:error:"), [NSURL fileURLWithPath: @(argv[1])], &e);
		if (!cat) { printf("catalog: %s\n", e.description.UTF8String); return 1; }
		NSArray *names = ((id (*)(id, SEL))objc_msgSend)(cat, sel_registerName("allImageNames"));
		if (argc == 2) { for (NSString *n in names) printf("%s\n", n.UTF8String); printf("%lu names\n", (unsigned long)names.count); return 0; }
		for (int a = 2; a < argc; a++) {
			NSString *n = @(argv[a]);
			NSArray *imgs = ((id (*)(id, SEL, id))objc_msgSend)(cat, sel_registerName("imagesWithName:"), n);
			printf("%s: %lu images\n", argv[a], (unsigned long)imgs.count);
			int k = 0;
			for (id ni in imgs) {
				printf("  #%d %s\n", k, class_getName([ni class]));
				if (![ni respondsToSelector: sel_registerName("image")]) { k++; continue; }
				CGImageRef cg = ((CGImageRef (*)(id, SEL))objc_msgSend)(ni, sel_registerName("image"));
				double sc = ((double (*)(id, SEL))objc_msgSend)(ni, sel_registerName("scale"));
				printf("  #%d scale %g %s\n", k, sc, cg ? "" : "(no CGImage)");
				if (cg) { NSString *p = [NSString stringWithFormat: @"/tmp/iscar-%s-%d.png", argv[a], k]; CGImageDestinationRef d = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath: p], CFSTR("public.png"), 1, NULL); CGImageDestinationAddImage(d, cg, NULL); CGImageDestinationFinalize(d); CFRelease(d); printf("  %zux%zu -> %s\n", CGImageGetWidth(cg), CGImageGetHeight(cg), p.UTF8String); }
				k++;
			}
		}
	}
	return 0;
}
