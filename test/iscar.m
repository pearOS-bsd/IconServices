/* Test on pearOS: the named images of an asset catalog through CoreUI (CUICatalog): iscar CAR.car [NAME...].  Without names: the list of names.  Writes /tmp/iscar-<name>.png */
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <objc/runtime.h>
CFStringRef CGColorSpaceCopyName(CGColorSpaceRef);
int CGColorSpaceGetModel(CGColorSpaceRef);
size_t CGImageGetBitsPerPixel(CGImageRef);
size_t CGImageGetBitsPerComponent(CGImageRef);
CGColorSpaceRef CGImageGetColorSpace(CGImageRef);
#include <signal.h>
#include <unistd.h>
extern int backtrace(void **, int); extern void backtrace_symbols_fd(void *const *, int, int);
static void crashed(int sig) { void *f[48]; int n = backtrace(f, 48); char b[64]; snprintf(b, sizeof b, "iscar: signal %d, backtrace:\n", sig); write(2, b, strlen(b)); backtrace_symbols_fd(f, n, 2); _exit(1); }
int main(int argc, char **argv)
{
	signal(SIGILL, crashed); signal(SIGSEGV, crashed); signal(SIGBUS, crashed); signal(SIGTRAP, crashed);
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
				{ id r = nil; @try { r = [ni valueForKey: @"_rendition"]; } @catch (id x) { (void)x; } printf("  rendition %s\n", [[r description] UTF8String] ?: "(none)"); if (r && getenv("ISCAR_INFO")) for (Class c = [r class]; c && c != [NSObject class]; c = class_getSuperclass(c)) { unsigned n = 0; Ivar *iv = class_copyIvarList(c, &n); for (unsigned q = 0; q < n; q++) { const char *t = ivar_getTypeEncoding(iv[q]); const char *nm = ivar_getName(iv[q]); char *base = (char *)(__bridge void *)r + ivar_getOffset(iv[q]); (void)nm; if (!strcmp(t, "I") || !strcmp(t, "i")) printf("    %s.%s = %d\n", class_getName(c), nm, *(int *)base); else if (!strcmp(t, "Q") || !strcmp(t, "q")) printf("    %s.%s = %lld\n", class_getName(c), nm, *(long long *)base); else if (!strcmp(t, "B") || !strcmp(t, "c") || !strcmp(t, "C")) printf("    %s.%s = %d\n", class_getName(c), nm, *(char *)base); else if (!strcmp(t, "S") || !strcmp(t, "s")) printf("    %s.%s = %d\n", class_getName(c), nm, *(short *)base); else if (t[0] == (char)64) { id v = object_getIvar(r, iv[q]); if ([v isKindOfClass: [NSString class]] || [v isKindOfClass: [NSNumber class]]) printf("    %s.%s = %s\n", class_getName(c), nm, [[v description] UTF8String]); } } free(iv); } if ([ni respondsToSelector: sel_registerName("size")]) { CGSize z = ((CGSize (*)(id, SEL))objc_msgSend)(ni, sel_registerName("size")); printf("  size %gx%g\n", z.width, z.height); } }
				if (getenv("ISCAR_INFO") || ![ni respondsToSelector: sel_registerName("image")]) { k++; continue; }
				CGImageRef cg = ((CGImageRef (*)(id, SEL))objc_msgSend)(ni, sel_registerName("image"));
				double sc = ((double (*)(id, SEL))objc_msgSend)(ni, sel_registerName("scale"));
				printf("  #%d scale %g %s\n", k, sc, cg ? "" : "(no CGImage)");
				if (cg) { CGColorSpaceRef cs = CGImageGetColorSpace(cg); CFStringRef nm = cs ? CGColorSpaceCopyName(cs) : NULL; printf("  bpc %zu bpp %zu alpha %u space %s model %d\n", CGImageGetBitsPerComponent(cg), CGImageGetBitsPerPixel(cg), (unsigned)CGImageGetAlphaInfo(cg), nm ? [(__bridge NSString *)nm UTF8String] : "(none)", cs ? (int)CGColorSpaceGetModel(cs) : -1); if (getenv("ISCAR_RGBA")) { size_t w = CGImageGetWidth(cg), h = CGImageGetHeight(cg); CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB(); CGContextRef cx = CGBitmapContextCreate(NULL, w, h, 8, w * 4, rgb, (CGBitmapInfo)kCGImageAlphaPremultipliedLast); CGContextDrawImage(cx, CGRectMake(0, 0, w, h), cg); CGImageRef c2 = CGBitmapContextCreateImage(cx); CGContextRelease(cx); CGColorSpaceRelease(rgb); NSString *p = [NSString stringWithFormat: @"/tmp/iscar-%d-%d.png", a, k]; CGImageDestinationRef d = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath: p], CFSTR("public.png"), 1, NULL); CGImageDestinationAddImage(d, c2, NULL); CGImageDestinationFinalize(d); CFRelease(d); printf("  RGBA copy %s\n", p.UTF8String); k++; continue; } if (getenv("ISCAR_DRAW")) { CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB(); CGContextRef cx = CGBitmapContextCreate(NULL, 64, 64, 8, 256, rgb, (CGBitmapInfo)kCGImageAlphaPremultipliedLast); printf("  drawing...\n"); CGContextDrawImage(cx, CGRectMake(0, 0, 64, 64), cg); printf("  drawn\n"); CGContextRelease(cx); CGColorSpaceRelease(rgb); continue; } } if (cg && getenv("ISCAR_PAUSE")) sleep(8); if (cg) { NSString *p = [NSString stringWithFormat: @"/tmp/iscar-%s-%d.png", argv[a], k]; CGImageDestinationRef d = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath: p], CFSTR("public.png"), 1, NULL); CGImageDestinationAddImage(d, cg, NULL); CGImageDestinationFinalize(d); CFRelease(d); printf("  %zux%zu -> %s\n", CGImageGetWidth(cg), CGImageGetHeight(cg), p.UTF8String); }
				k++;
			}
		}
	}
	return 0;
}
