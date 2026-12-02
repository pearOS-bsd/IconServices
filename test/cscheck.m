/* Test on pearOS: which named colour spaces CoreGraphics can make (CoreUI's wide-gamut renditions use some of them). */
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <dlfcn.h>
CGColorSpaceRef CGColorSpaceCreateWithName(CFStringRef name);
int main(void)
{
	setvbuf(stdout, NULL, _IOLBF, 0);
	const char *names[] = { "kCGColorSpaceSRGB", "kCGColorSpaceDisplayP3", "kCGColorSpaceExtendedSRGB", "kCGColorSpaceExtendedLinearSRGB", "kCGColorSpaceExtendedDisplayP3", "kCGColorSpaceLinearSRGB", "kCGColorSpaceGenericRGB", "kCGColorSpaceAdobeRGB1998", "kCGColorSpaceDisplayP3_PQ", "kCGColorSpaceExtendedLinearDisplayP3", "kCGColorSpaceGenericGrayGamma2_2", "kCGColorSpaceITUR_2020", "kCGColorSpaceLinearGray", "kCGColorSpaceExtendedGray" };
	for (unsigned i = 0; i < sizeof names / sizeof names[0]; i++) {
		CFStringRef *p = dlsym(RTLD_DEFAULT, names[i]);
		CGColorSpaceRef cs = p && *p ? CGColorSpaceCreateWithName(*p) : NULL;
		printf("%s: symbol %s, space %s\n", names[i], p ? "yes" : "NO", cs ? "yes" : "NO");
		if (cs) CFRelease(cs);
	}
	return 0;
}
