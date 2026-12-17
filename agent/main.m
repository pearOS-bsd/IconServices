/* iconservicesagent: the per-user icon renderer of IconServices (Mach service com.apple.iconservices), wire-compatible with macOS 26.7.2.
 * Protocol ISIconCacheServiceProtocol (research/docs/ICONSERVICES-WIRE.md 2.1, 5, 6, 7):
 *   fetchCacheConfigurationWithReply:   where the per-user index is (every client asks once, synchronously, before its first icon)
 *   generateImageWithRequest:reply:     render one icon at one size, store the unit through iconservicesd, add it to the index, reply with the unit
 *   clearAllCachedItemsWithReply:       empty the index
 * Rendering: the recipe of IconServices.framework itself (-[ISGenerationRequest generateImageReturningRecordIdentifiers:], what the real agent calls);
 * where it gives nothing (pearOS without Metal), the icon is drawn here from the bundle's .icns with ImageIO and wrapped in an IFImage unit.
 * Our own code (BSD-2-Clause); the IS / IF classes come from IconServices.framework at run time. */
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <sys/stat.h>
#import <unistd.h>
#import <signal.h>
#import <pthread.h>
#import "../common/store_index.h"

extern bool _set_user_dir_suffix(const char *suffix);
extern unsigned char *CC_MD5(const void *data, uint32_t len, unsigned char *md);

#define MSG(T, ...) ((T (*)(__VA_ARGS__))objc_msgSend)
/* alloc + init through objc_msgSend with ARC (RETAINED_ALLOC / ADOPT): the alloc's +1 leaves ARC (__bridge_retained), the init consumes it and its result comes back under ARC (__bridge_transfer).
 * Passing [X alloc] straight to a cast objc_msgSend let ARC release the receiver once more after the init: for a class cluster whose alloc answers a shared placeholder
 * (+[IFImage allocWithZone:] -> imageFactory) the placeholder was over-released and the second IFImage of the agent crashed in objc_retain (SIGSEGV) */
#define RETAINED_ALLOC(cls) ((__bridge_retained void *)[(cls) alloc])
#define ADOPT(p) ((__bridge_transfer id)(p))

static void Log(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
static void Log(NSString *fmt, ...)
{
	if (!getenv("ISAGENT_LOG") && access("/tmp/iconservicesagent.log-on", F_OK) != 0) return;	/* the file switches the log on for an agent that launchd starts */
	va_list a; va_start(a, fmt); NSString *s = [[NSString alloc] initWithFormat: fmt arguments: a]; va_end(a);
	fprintf(stderr, "iconservicesagent: %s\n", s.UTF8String);
}

/* <DARWIN_USER_CACHE_DIR>/com.apple.iconservicesagent/../com.apple.iconservices/ : the agent sets its own cache suffix, the index lives next to it (the string of the Mac's reply) */
static NSString *IndexDirectory(void)
{
	char buf[1024];
	if (confstr(_CS_DARWIN_USER_CACHE_DIR, buf, sizeof buf) == 0) return [NSTemporaryDirectory() stringByAppendingPathComponent: @"com.apple.iconservices/"];
	NSString *own = @(buf);
	mkdir(own.fileSystemRepresentation, 0700);
	NSString *dir = [own stringByAppendingString: @"/../com.apple.iconservices/"];
	mkdir(dir.fileSystemRepresentation, 0711);
	return dir;
}

static NSString *SandboxExtension(NSString *path)
{
	char *(*issue)(const char *, const char *, uint32_t) = (char *(*)(const char *, const char *, uint32_t))dlsym(RTLD_DEFAULT, "sandbox_extension_issue_file");
	char *t = issue ? issue("com.apple.app-sandbox.read", path.fileSystemRepresentation, 0) : NULL;
	NSString *s = t ? @(t) : @"";
	free(t);
	return s;
}

/* name-based UUID (version 3, MD5) over the given bytes, the kind of the Mac's unit UUIDs */
static NSUUID *NameUUID(NSData *bytes)
{
	unsigned char md[16];
	CC_MD5(bytes.bytes, (uint32_t)bytes.length, md);
	md[6] = (md[6] & 0x0f) | 0x30; md[8] = (md[8] & 0x3f) | 0x80;
	return [[NSUUID alloc] initWithUUIDBytes: md];
}
static void UUIDBytes(NSUUID *u, uint8_t out[16]) { if (u) [u getUUIDBytes: out]; else memset(out, 0, 16); }

/* the fallback renderer: the largest-enough representation of an .icns, scaled into a square bitmap */
static CGImageRef CopyIcnsImage(CGImageSourceRef src, size_t px)
{
	if (!src) return NULL;
	size_t n = CGImageSourceGetCount(src), best = SIZE_MAX, bestW = 0;
	for (size_t i = 0; i < n; i++) {
		NSDictionary *p = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, i, NULL));
		size_t w = [p[(id)kCGImagePropertyPixelWidth] unsignedLongValue];
		if (best == SIZE_MAX || (bestW < px && w > bestW) || (w >= px && w < bestW)) { best = i; bestW = w; }
	}
	if (best == SIZE_MAX) return NULL;
	CGImageRef im = CGImageSourceCreateImageAtIndex(src, best, NULL);
	if (!im) return NULL;
	CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
	CGContextRef c = CGBitmapContextCreate(NULL, px, px, 8, px * 4, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
	CGColorSpaceRelease(cs);
	if (!c) { CGImageRelease(im); return NULL; }
	CGContextSetInterpolationQuality(c, kCGInterpolationHigh);
	CGContextDrawImage(c, CGRectMake(0, 0, px, px), im);
	CGImageRelease(im);
	CGImageRef out = CGBitmapContextCreateImage(c);
	CGContextRelease(c);
	return out;
}

static NSURL *BundleIconFile(NSURL *bundle)
{
	NSDictionary *info = [NSDictionary dictionaryWithContentsOfURL: [bundle URLByAppendingPathComponent: @"Contents/Info.plist"]];
	NSString *name = info[@"CFBundleIconFile"];
	if (!name.length) return nil;
	if (!name.pathExtension.length) name = [name stringByAppendingPathExtension: @"icns"];
	return [bundle URLByAppendingPathComponent: [@"Contents/Resources" stringByAppendingPathComponent: name]];
}

/* what CoreTypes.bundle's Info.plist declares for the types: icon file, parents (UTTypeConformsTo), background image name (UTTypeIcons / UTTypeIconBackgroundName) */
static void TypeTables(NSDictionary **icons, NSDictionary **parents, NSDictionary **backgrounds)
{
	static NSDictionary *ic, *par, *bg; static dispatch_once_t once;
	dispatch_once(&once, ^{
		NSMutableDictionary *m = [NSMutableDictionary dictionary], *p = [NSMutableDictionary dictionary], *b = [NSMutableDictionary dictionary];
		NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile: @"/System/Library/CoreServices/CoreTypes.bundle/Contents/Info.plist"];
		for (NSString *key in @[ @"UTExportedTypeDeclarations", @"UTImportedTypeDeclarations" ]) for (NSDictionary *d in info[key]) {
			NSString *i = d[@"UTTypeIdentifier"], *f = d[@"UTTypeIconFile"];
			NSDictionary *ui = [d[@"UTTypeIcons"] isKindOfClass: [NSDictionary class]] ? d[@"UTTypeIcons"] : nil;
			if (![f isKindOfClass: [NSString class]]) f = ui[@"UTTypeIconFile"];	/* macOS 26: the icon file is in UTTypeIcons */
			if (![i isKindOfClass: [NSString class]]) continue;
			if ([f isKindOfClass: [NSString class]] && !m[i]) m[i] = f;
			if ([ui[@"UTTypeIconBackgroundName"] isKindOfClass: [NSString class]] && !b[i]) b[i] = ui[@"UTTypeIconBackgroundName"];
			id c = d[@"UTTypeConformsTo"]; if ([c isKindOfClass: [NSString class]]) c = @[ c ];
			if ([c isKindOfClass: [NSArray class]] && !p[i]) p[i] = c;
		}
		ic = m; par = p; bg = b;
	});
	if (icons) *icons = ic; if (parents) *parents = par; if (backgrounds) *backgrounds = bg;
}

static CGImageRef FallbackCGImage(id icon, CGFloat points, CGFloat scale)
{
	CGImageSourceRef src = NULL;
	NSString *cls = NSStringFromClass([icon class]);
	if ([cls isEqualToString: @"ISBundleIcon"] && [icon respondsToSelector: @selector(url)]) {
		NSURL *f = BundleIconFile([icon valueForKey: @"url"]);
		if (f) src = CGImageSourceCreateWithURL((__bridge CFURLRef)f, NULL);
	} else if ([cls isEqualToString: @"ISIcnsIcon"]) {	/* the icns of the icon: its data, else its file (ISIcnsIcon initWithContentOfURL: keeps the URL) */
		NSData *d = nil; NSURL *u = nil;
		@try { if ([icon respondsToSelector: @selector(icnsData)]) d = [icon valueForKey: @"icnsData"]; } @catch (id e) { (void)e; }
		@try { if (!d && [icon respondsToSelector: @selector(url)]) u = [icon valueForKey: @"url"]; } @catch (id e) { (void)e; }
		/* else the first NSURL or NSData in its instance variables or in those of its ISIcns (_internalICNS: what an icon that came through XPC keeps) */
		id objs[2] = { icon, nil };
		@try { objs[1] = [icon valueForKey: @"internalICNS"]; } @catch (id e) { (void)e; }
		if (!objs[1]) { Ivar i2 = class_getInstanceVariable([icon class], "_internalICNS"); if (i2) objs[1] = object_getIvar(icon, i2); }
		for (int o = 0; o < 2 && !d && !u; o++) if (objs[o]) {
			for (Class k = [objs[o] class]; k && k != [NSObject class] && !d && !u; k = class_getSuperclass(k)) {
				unsigned n = 0; Ivar *iv = class_copyIvarList(k, &n);
				for (unsigned q = 0; q < n && !d && !u; q++) { const char *t = ivar_getTypeEncoding(iv[q]); if (!t || t[0] != '@') continue; id v = object_getIvar(objs[o], iv[q]);
					if (o == 1) Log(@"  ISIcns.%s %s = %@", ivar_getName(iv[q]), t, [v class]);
					if ([v isKindOfClass: [NSURL class]]) u = v; else if ([v isKindOfClass: [NSData class]] && [(NSData *)v length]) d = v; }
				free(iv);
			}
		}
		if (d) src = CGImageSourceCreateWithData((__bridge CFDataRef)d, NULL);
		else if ([u isKindOfClass: [NSURL class]]) src = CGImageSourceCreateWithURL((__bridge CFURLRef)u, NULL);
		Log(@"icns icon %@: data %lu url %@ source %p", icon, (unsigned long)d.length, u, src);
		if (!src) for (Class k = [icon class]; k && k != [NSObject class]; k = class_getSuperclass(k)) { unsigned n = 0; Ivar *iv = class_copyIvarList(k, &n); for (unsigned q = 0; q < n; q++) Log(@"  %s.%s %s", class_getName(k), ivar_getName(iv[q]), ivar_getTypeEncoding(iv[q])); free(iv); }
	}
	else if ([cls isEqualToString: @"ISTypeIcon"]) {	/* a type: the icon file that CoreTypes declares for it (UTTypeIconFile of its UTExportedTypeDeclarations: what LaunchServices answers on the Mac) */
		NSString *type = nil; @try { type = [icon valueForKey: @"type"]; } @catch (id e) { (void)e; }
		NSString *ct = @"/System/Library/CoreServices/CoreTypes.bundle/Contents/";
		NSDictionary *icons, *parents; TypeTables(&icons, &parents, NULL);
		/* the type's own file, else the first one up the conformance chain (a plain text document: public.data's generic document) */
		NSString *f = nil; NSMutableArray *todo = [NSMutableArray arrayWithObject: [type isKindOfClass: [NSString class]] ? type : @"public.data"]; NSMutableSet *seen = [NSMutableSet set];
		while (todo.count && !f && seen.count < 64) { NSString *t = todo[0]; [todo removeObjectAtIndex: 0]; if ([seen containsObject: t]) continue; [seen addObject: t]; f = icons[t]; if (!f) [todo addObjectsFromArray: parents[t] ?: @[]]; if (!f && !todo.count && ![seen containsObject: @"public.data"]) [todo addObject: @"public.data"]; }
		if (f.length) { if (!f.pathExtension.length) f = [f stringByAppendingPathExtension: @"icns"]; src = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath: [[ct stringByAppendingString: @"Resources/"] stringByAppendingString: f]], NULL); }
		Log(@"type icon %@: %@ (%lu types)", type, f, (unsigned long)icons.count);
	}
	CGImageRef im = CopyIcnsImage(src, (size_t)(points * scale + 0.5));
	if (src) CFRelease(src);
	return im;
}

static id IFImageFromCG(CGImageRef im, CGFloat points, CGFloat scale)
{
	Class IF = NSClassFromString(@"IFImage");
	return IF && im ? ADOPT(MSG(void *, void *, SEL, CGImageRef, double, CGSize, BOOL)(RETAINED_ALLOC(IF), sel_registerName("initWithCGImage:scale:minimumSize:placeholder:"), im, scale, CGSizeMake(points, points), NO)) : nil;
}
static id FallbackImage(id icon, CGFloat points, CGFloat scale)
{
	CGImageRef im = FallbackCGImage(icon, points, scale);
	id out = IFImageFromCG(im, points, scale);
	CGImageRelease(im);
	return out;
}

/* number of distinct colours (6 bits per channel) among the opaque pixels of the image scaled to 64 x 64 */
static size_t DistinctColours(CGImageRef im)
{
	enum { N = 64 };
	CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
	uint8_t *px = calloc(N * N, 4);
	CGContextRef c = px ? CGBitmapContextCreate(px, N, N, 8, N * 4, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast) : NULL;
	CGColorSpaceRelease(cs);
	if (!c) { free(px); return SIZE_MAX; }
	CGContextSetInterpolationQuality(c, kCGInterpolationLow);
	CGContextDrawImage(c, CGRectMake(0, 0, N, N), im);
	uint8_t *seen = calloc(1 << 15, 1);	/* 2^18 bits */
	BOOL ok = seen != NULL;
	size_t n = 0;
	for (size_t i = 0; seen && i < N * N; i++) {
		const uint8_t *p = px + i * 4;
		if (p[3] < 250) continue;	/* the edge of the rounded square is not a colour of the picture */
		uint32_t k = ((uint32_t)(p[0] >> 2) << 12) | ((uint32_t)(p[1] >> 2) << 6) | (uint32_t)(p[2] >> 2);
		if (!(seen[k >> 3] & (1 << (k & 7)))) { seen[k >> 3] |= (uint8_t)(1 << (k & 7)); n++; }
	}
	CGContextRelease(c); free(px); free(seen);
	return ok ? n : SIZE_MAX;
}

/* An application icon that the recipe drew without its layers: the asset catalog's background fill alone, a flat square (Messages, FaceTime, Phone: one or two colours; Maps: a few) where
 * the real icon has hundreds of colours (gradients, glyphs, shading).  Seen on ISO 36 (2026-12-17, one boot of the e2e VM): the glyph layers did not load once, and the Dock and the Finder kept
 * that picture, because the index keeps what the agent stores.  Such an image is not stored as the icon. */
static BOOL ImageIsFlat(id image)
{
	if (!image || ![image respondsToSelector: @selector(CGImage)]) return NO;
	static int forced;	/* test aid: the file makes the first three checks of the process answer "flat" (the first icon takes the whole path: two retries, then the icns) */
	if (forced < 3 && access("/tmp/iconservicesagent.flat-test", F_OK) == 0) { forced++; return YES; }
	CGImageRef cg = MSG(CGImageRef, id, SEL)(image, sel_registerName("CGImage"));
	if (!cg) return NO;
	size_t n = DistinctColours(cg);
	Log(@"image of %zu distinct colours", n);
	return n < 40;
}

/* share of the pixels of an image that are visible (alpha > 8) */
static double VisibleShare(CGImageRef im)
{
	size_t w = CGImageGetWidth(im), h = CGImageGetHeight(im);
	if (!w || !h) return 0;
	CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
	uint8_t *px = calloc(w * h, 4);
	CGContextRef c = px ? CGBitmapContextCreate(px, w, h, 8, w * 4, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast) : NULL;
	CGColorSpaceRelease(cs);
	if (!c) { free(px); return 0; }
	CGContextDrawImage(c, CGRectMake(0, 0, w, h), im);
	size_t vis = 0; for (size_t i = 0; i < w * h; i++) if (px[i * 4 + 3] > 8) vis++;
	CGContextRelease(c); free(px);
	return (double)vis / (double)(w * h);
}

/* the background image CoreTypes' asset catalog has for a type (public.text: txt-fill, the text lines of a document; archives: ArchiveBackground), found up the conformance chain; a
 * CGImage in a gray space, 1120 points square, that covers the page */
static CGImageRef CopyTypeBackground(NSString *type)
{
	NSDictionary *parents, *bgs; TypeTables(NULL, &parents, &bgs);
	NSString *name = nil; NSMutableArray *todo = [NSMutableArray arrayWithObject: type ?: @"public.data"]; NSMutableSet *seen = [NSMutableSet set];
	while (todo.count && !name && seen.count < 64) { NSString *t = todo[0]; [todo removeObjectAtIndex: 0]; if ([seen containsObject: t]) continue; [seen addObject: t]; name = bgs[t]; if (!name) [todo addObjectsFromArray: parents[t] ?: @[]]; }
	if (!name) return NULL;
	static id catalog; static dispatch_once_t once;
	dispatch_once(&once, ^{
		if (!dlopen("/System/Library/PrivateFrameworks/CoreUI.framework/CoreUI", RTLD_NOW)) return;
		catalog = MSG(id, id, SEL, id, NSError **)([NSClassFromString(@"CUICatalog") alloc], sel_registerName("initWithURL:error:"), [NSURL fileURLWithPath: @"/System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/Assets.car"], NULL);
	});
	if (!catalog) return NULL;
	for (NSString *n in @[ [name stringByAppendingString: @"/image_1120"], [name stringByAppendingString: @"_16/image_1120"] ]) {
		NSArray *imgs = MSG(id, id, SEL, id)(catalog, sel_registerName("imagesWithName:"), n);
		for (id ni in imgs) if ([ni respondsToSelector: sel_registerName("image")]) { CGImageRef cg = MSG(CGImageRef, id, SEL)(ni, sel_registerName("image")); if (cg) { Log(@"background %@: %zux%zu", n, CGImageGetWidth(cg), CGImageGetHeight(cg)); return CGImageRetain(cg); } }
	}
	return NULL;
}

/* A document icon of a type: the page of GenericDocumentIcon.icns (CoreTypes declares it for public.data), under it the type's background (txt-fill: the text lines) and the glyph the
 * framework's recipe draws (the symbol of CSV, PDF ...).  On pearOS the recipe draws the glyph but not the page and the fills (they come out empty), so the agent puts the pieces together;
 * a recipe that fills more than 30 % of the square drew its own page: its image is used as it is. */
static id ComposeDocument(id recipeImage, id icon, CGFloat points, CGFloat scale)
{
	CGImageRef glyph = NULL;
	if (recipeImage && [recipeImage respondsToSelector: @selector(CGImage)]) { glyph = MSG(CGImageRef, id, SEL)(recipeImage, sel_registerName("CGImage")); if (glyph && VisibleShare(glyph) > 0.3) return nil; }
	CGImageRef page = FallbackCGImage(icon, points, scale);
	if (!page) return nil;
	NSString *type = nil; @try { type = [icon valueForKey: @"type"]; } @catch (id e) { (void)e; }
	CGImageRef bg = CopyTypeBackground([type isKindOfClass: [NSString class]] ? type : nil);
	size_t px = CGImageGetWidth(page);
	CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
	CGContextRef c = CGBitmapContextCreate(NULL, px, px, 8, px * 4, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
	CGColorSpaceRelease(cs);
	id out = nil;
	if (c) {
		CGContextSetInterpolationQuality(c, kCGInterpolationHigh);
		CGContextDrawImage(c, CGRectMake(0, 0, px, px), page);
		if (bg) CGContextDrawImage(c, CGRectMake(0, 0, px, px), bg);
		if (glyph) CGContextDrawImage(c, CGRectMake(0, 0, px, px), glyph);
		CGImageRef both = CGBitmapContextCreateImage(c);
		out = IFImageFromCG(both, points, scale);
		CGImageRelease(both); CGContextRelease(c);
	}
	CGImageRelease(page); if (bg) CGImageRelease(bg);
	return out;
}

@interface IconCacheService : NSObject <NSXPCListenerDelegate>
@end

@implementation IconCacheService {
	NSString *indexDir;
	dispatch_queue_t queue;
	NSXPCConnection *store;
}
- (instancetype)init
{
	if ((self = [super init])) { indexDir = IndexDirectory(); queue = dispatch_queue_create("com.apple.iconservices.generation", DISPATCH_QUEUE_SERIAL); }
	return self;
}
- (NSString *)indexPath { return [indexDir stringByAppendingPathComponent: @"store.index"]; }

/* the connection to iconservicesd, privileged like the Mac's (XPC_CONNECTION_MACH_SERVICE_PRIVILEGED) */
- (id)storeProxy
{
	if (!store) {
		store = [[NSXPCConnection alloc] initWithMachServiceName: @"com.apple.iconservices.store" options: NSXPCConnectionPrivileged];
		store.remoteObjectInterface = [NSXPCInterface interfaceWithProtocol: NSProtocolFromString(@"ISStoreServiceProtocol")];
		__weak IconCacheService *weak = self;
		store.invalidationHandler = ^{ IconCacheService *s = weak; if (s) dispatch_async(s->queue, ^{ s->store = nil; }); };
		[store resume];
	}
	return [store remoteObjectProxyWithErrorHandler: ^(NSError *e) { Log(@"store: %@", e); }];
}
- (BOOL)storeData:(NSData *)data uuid:(NSUUID *)uuid
{
	dispatch_semaphore_t done = dispatch_semaphore_create(0);
	__block BOOL ok = NO;
	id proxy = [self storeProxy];
	MSG(void, id, SEL, id, id, id, id)(proxy, sel_registerName("addData:withUUID:domain:completion:"), data, uuid, nil, ^(BOOL r) { ok = r; dispatch_semaphore_signal(done); });
	if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC))) { Log(@"store: no answer"); return NO; }
	return ok;
}

- (void)fetchCacheConfigurationWithReply:(void (^)(id))reply
{
	id conf = [NSClassFromString(@"ISIconCacheConfiguration") new];
	[conf setValue: [NSURL fileURLWithPath: indexDir isDirectory: YES] forKey: @"url"];
	[conf setValue: SandboxExtension(indexDir) forKey: @"sandboxExtension"];
	Log(@"configuration: %@", indexDir);
	@try { reply(conf); } @catch (id e) { Log(@"configuration reply: exception %@", e); }
	Log(@"configuration sent");
}

- (void)clearAllCachedItemsWithReply:(void (^)(BOOL, NSError *))reply
{
	dispatch_async(queue, ^{
		BOOL ok = unlink(self.indexPath.fileSystemRepresentation) == 0 || errno == ENOENT;
		reply(ok, ok ? nil : [NSError errorWithDomain: NSPOSIXErrorDomain code: errno userInfo: nil]);
	});
}

- (void)generateImageWithRequest:(id)request reply:(void (^)(id))reply
{
	dispatch_async(queue, ^{ @autoreleasepool { reply([self responseForRequest: request]); } });
}

- (id)responseForRequest:(id)request
{
	Class R = NSClassFromString(@"ISGenerationResponse");
	id icon = [request valueForKey: @"icon"], desc = [request valueForKey: @"imageDescriptor"];
	if (!icon || !desc) return ADOPT(MSG(void *, void *, SEL, id)(RETAINED_ALLOC(R), sel_registerName("initWithError:"), [NSError errorWithDomain: NSPOSIXErrorDomain code: EINVAL userInfo: nil]));
	CGSize size = MSG(CGSize, id, SEL)(desc, sel_registerName("size"));
	double scale = MSG(double, id, SEL)(desc, sel_registerName("scale"));
	if (scale <= 0) scale = 1;
	NSUUID *iconDigest = [icon valueForKey: @"digest"], *descDigest = [desc valueForKey: @"digest"];

	id ids = nil, image = nil;
	NSData *data = nil;
	/* an .icns icon: the file itself (the framework's recipe for it drew an empty image, or crashed in +[IFImage allocWithZone:], on pearOS) */
	/* a type icon: the icon file that CoreTypes declares for the type (folders, the Trash, Downloads: the framework's recipe needs LaunchServices bindings that pearOS
	 * does not have yet and drew a generic "?" document or nothing) */
	NSString *icls = NSStringFromClass([icon class]);
	/* a type icon is drawn by the framework's recipe (ISmacosDocumentRecipe1016 and the others: a document of the type's symbol / text / background, found through
	 * the conformance chain in the Launch Services database, which lsd fills from CoreTypes.bundle); the folders keep the file CoreTypes declares for them */
	BOOL fileFirst = [icls isEqualToString: @"ISIcnsIcon"];
	if ([icls isEqualToString: @"ISTypeIcon"]) { NSString *t = nil; @try { t = [icon valueForKey: @"type"]; } @catch (id e) { (void)e; } fileFirst = [t isEqual: @"public.folder"] || [t isEqual: @"public.directory"] || [t isEqual: @"public.volume"];
		/* a type that declares an icon file of its own (com.apple.trash-empty: TrashIcon.icns, com.apple.downloads-folder: DownloadsFolder.icns ...) shows that file: the framework's recipe would draw the Mac's compiled-in
		 * picture, and the icns files of CoreTypes.bundle are the ones pearOS replaces with its own (pearOS-bsd/glyphs artwork) */
		if (!fileFirst && [t isKindOfClass: [NSString class]]) { NSDictionary *ic; TypeTables(&ic, NULL, NULL); fileFirst = ic[t] != nil && ![ic[t] hasPrefix: @"GenericDocumentIcon"]; } }
	if (fileFirst) { image = FallbackImage(icon, size.width, scale); data = image ? [image valueForKey: @"data"] : nil; }
	if (!data) { image = MSG(id, id, SEL, id *)(request, sel_registerName("generateImageReturningRecordIdentifiers:"), &ids); data = image ? [image valueForKey: @"data"] : nil; }
	if (data && data.length > 48) {	/* an image without one visible pixel (the framework's recipe for an icns on pearOS: the Trash) counts as none */
		const uint8_t *b = data.bytes; size_t nz = 0; for (size_t k = 48; k < data.length && nz < 64; k++) if (b[k]) nz++;
		if (nz < 64) { Log(@"%@: the framework's image is empty", icon); data = nil; }
	}
	if (!fileFirst && data && [icls isEqualToString: @"ISBundleIcon"] && ImageIsFlat(image)) {
		/* the layers did not load: ask the recipe again (twice), then take the picture of the bundle's own icns, which is a whole icon; the flat square is kept only when there is nothing else */
		BOOL flat = YES;
		for (int t = 0; flat && t < 2; t++) {
			Log(@"%@: the recipe's image is a flat colour, asking again (%d)", icon, t + 1);
			usleep(400000);
			id again = MSG(id, id, SEL, id *)(request, sel_registerName("generateImageReturningRecordIdentifiers:"), &ids);
			NSData *d = again ? [again valueForKey: @"data"] : nil;
			if (d.length > 48) { image = again; data = d; flat = ImageIsFlat(again); }
		}
		if (flat) {
			id fb = FallbackImage(icon, size.width, scale);
			NSData *d = fb ? [fb valueForKey: @"data"] : nil;
			Log(@"%@: still flat: %@", icon, d.length > 48 && !ImageIsFlat(fb) ? @"the bundle's icns" : @"no better picture");
			if (d.length > 48 && !ImageIsFlat(fb)) { image = fb; data = d; }
		}
	}
	if (!fileFirst && [icls isEqualToString: @"ISTypeIcon"]) {
		id both = ComposeDocument(data ? image : nil, icon, size.width, scale);
		if (both) { id d2 = [both valueForKey: @"data"]; if (d2) { image = both; data = d2; Log(@"%@: composed document icon", icon); } }
	}
	if (!data) { image = FallbackImage(icon, size.width, scale); data = image ? [image valueForKey: @"data"] : nil; Log(@"fallback renderer for %@: %@", icon, data ? @"ok" : @"nothing"); }
	if (!data) return ADOPT(MSG(void *, void *, SEL, id)(RETAINED_ALLOC(R), sel_registerName("initWithError:"), [NSError errorWithDomain: NSPOSIXErrorDomain code: ENOENT userInfo: nil]));

	/* the unit's name: a name-based UUID of the icon, the descriptor and the size (any stable function works between our components: research U2) */
	uint8_t key[16 + 16 + 16];
	UUIDBytes(iconDigest, key); UUIDBytes(descDigest, key + 16);
	double sz[2] = { size.width, scale }; memcpy(key + 32, sz, 16);
	NSUUID *unit = NameUUID([NSData dataWithBytes: key length: sizeof key]);

	/* validation token: LS database UUID + sequence number of the request, and the RSC UUID of the records the unit came from */
	uint8_t token[40];
	UUIDBytes([request valueForKey: @"lsDatabaseUUID"], token);
	uint64_t seq = MSG(uint64_t, id, SEL)(request, sel_registerName("lsDatabaseSequenceNumber")); memcpy(token + 16, &seq, 8);
	NSMutableData *rsc = [NSMutableData dataWithBytes: key length: 16];
	if (ids) [rsc appendData: [[ids description] dataUsingEncoding: NSUTF8StringEncoding]];
	UUIDBytes(NameUUID(rsc), token + 24);
	NSData *tokenData = [NSData dataWithBytes: token length: sizeof token];

	if (![self storeData: data uuid: unit]) Log(@"unit %@ not stored", unit);
	else {
		is_index_value v; memset(&v, 0, sizeof v);
		UUIDBytes(iconDigest, v.icon_digest); UUIDBytes(descDigest, v.descriptor_digest); UUIDBytes(unit, v.unit_uuid);
		CGSize min = [image respondsToSelector: @selector(minimumSize)] ? MSG(CGSize, id, SEL)(image, sel_registerName("minimumSize")) : size;
		v.size_from = min.width > 0 && min.width <= size.width ? min.width : size.width;
		v.size_to = v.nominal = size.width;
		v.scale = (uint32_t)scale;
		memcpy(v.token, token, sizeof token);
		if (is_index_add(self.indexPath.fileSystemRepresentation, &v) < 0) Log(@"index: %s", strerror(errno));
	}
	Log(@"generated %@ %gpt@%gx -> %@ (%lu bytes)", NSStringFromClass([icon class]), size.width, scale, unit.UUIDString, (unsigned long)data.length);
	return ADOPT(MSG(void *, void *, SEL, id, id, id)(RETAINED_ALLOC(R), sel_registerName("initWithData:uuid:validationToken:"), data, unit, tokenData));
}

- (BOOL)listener:(NSXPCListener *)listener shouldAcceptNewConnection:(NSXPCConnection *)c
{
	NSXPCInterface *i = MSG(id, id, SEL)([NSXPCInterface class], sel_registerName("_IS_iconCacheServiceInterface"));    /* the interface of the framework: the class sets of the Mac exactly */
	if (!i) return NO;
	c.exportedInterface = i;
	c.exportedObject = self;
	[c resume];
	return YES;
}
@end

/* an exception is reported before it is thrown: on pearOS the unwinding of an exception through the frames of the shared cache crashes (SIGBUS in libunwind), so the
 * reason would be lost; the line goes to stderr and to /tmp/iconservicesagent-exceptions.log */
typedef id (*objc_exception_preprocessor)(id);
extern objc_exception_preprocessor objc_setExceptionPreprocessor(objc_exception_preprocessor);
static objc_exception_preprocessor prev_pre;
static id report_exception(id e)
{
	NSString *line = [NSString stringWithFormat: @"iconservicesagent: exception %@: %@\n%@\n", [e name], [e reason], [[e callStackSymbols] componentsJoinedByString: @"\n"]];
	fputs(line.UTF8String, stderr);
	FILE *f = fopen("/tmp/iconservicesagent-exceptions.log", "a"); if (f) { fputs(line.UTF8String, f); fclose(f); }
	return prev_pre ? prev_pre(e) : e;
}

extern int backtrace(void **, int); extern void backtrace_symbols_fd(void *const *, int, int);
static void crashed(int sig)	/* pearOS keeps no crash reports: the backtrace of a fatal signal goes to stderr (the job's StandardErrorPath) */
{
	void *f[64]; int n = backtrace(f, 64); char b[64]; snprintf(b, sizeof b, "iconservicesagent: signal %d, backtrace:\n", sig); write(2, b, strlen(b));
	backtrace_symbols_fd(f, n, 2); signal(sig, SIG_DFL); raise(sig);
}

/* the watchdog: every 3 s the agent asks itself for the cache configuration through its own Mach service, as a client does.  On pearOS a client that dies in the middle of
 * a request (the Dock restarted after a display change) can leave the listener's workloop owned by a parked thread (darwinator workloop emulation, open: see IconServices
 * README): the agent then never answers again and every new client (Dock, ControlCenter, Spotlight) waits for ever in +[ISIconManager sharedInstance].  With no answer
 * in 5 s the agent exits; launchd starts a new one on the next request (the job has no KeepAlive: on demand) */
static void *watchdog(void *arg)
{
	(void)arg;
	sleep(5);
	for (;;) {
		@autoreleasepool {
			NSXPCInterface *i = MSG(id, id, SEL)([NSXPCInterface class], sel_registerName("_IS_iconCacheServiceInterface"));
			NSXPCConnection *c = [[NSXPCConnection alloc] initWithMachServiceName: @"com.apple.iconservices" options: 0];
			c.remoteObjectInterface = i; [c resume];
			dispatch_semaphore_t done = dispatch_semaphore_create(0); __block BOOL answered = NO;
			id proxy = [c remoteObjectProxyWithErrorHandler: ^(NSError *e) { (void)e; dispatch_semaphore_signal(done); }];
			MSG(void, id, SEL, id)(proxy, sel_registerName("fetchCacheConfigurationWithReply:"), ^(id conf) { (void)conf; answered = YES; dispatch_semaphore_signal(done); });
			long late = dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));	/* the configuration is answered inline, on the connection's queue: 5 s is long */
			MSG(void, id, SEL)(c, sel_registerName("invalidate"));
			if (late != 0 || !answered) { fprintf(stderr, "iconservicesagent: watchdog: no answer from our own service in 5 s (wedged listener): exiting, launchd starts a new agent\n"); _exit(1); }
		}
		sleep(3);
	}
	return NULL;
}

int main(void)
{
	@autoreleasepool {
		prev_pre = objc_setExceptionPreprocessor(report_exception);
		signal(SIGILL, crashed); signal(SIGBUS, crashed); signal(SIGSEGV, crashed); signal(SIGABRT, crashed);
		_set_user_dir_suffix("com.apple.iconservicesagent");
		if (!dlopen("/System/Library/PrivateFrameworks/IconServices.framework/IconServices", RTLD_NOW)) { fprintf(stderr, "iconservicesagent: IconServices.framework: %s\n", dlerror()); return 1; }
		IconCacheService *service = [IconCacheService new];
		NSXPCListener *listener = [[NSXPCListener alloc] initWithMachServiceName: @"com.apple.iconservices"];
		listener.delegate = service;
		[listener resume];
		if (!getenv("ISAGENT_NO_WATCHDOG")) { pthread_t t; pthread_create(&t, NULL, watchdog, NULL); pthread_detach(t); }
		[[NSRunLoop currentRunLoop] run];
	}
	return 0;
}
