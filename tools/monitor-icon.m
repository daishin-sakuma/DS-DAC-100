// Draws the Audio Meter app icon and writes a 1024 px PNG; `make monitor-icon`
// turns it into assets/MonitorIcon.icns.
//
// The icon is a "photograph" of the app's own meter: the panel is rendered at
// high resolution by the real drawing code, then shot as a macro close-up from
// an angle, the way a studio VU meter is photographed: perspective, a shallow
// depth of field focused on the scale, bloom from the backlit dial, lens
// vignetting and fine grain. Full bleed, like the Settings icon.
#import <AppKit/AppKit.h>
#import <CoreImage/CoreImage.h>
#include <math.h>
#include "front-panel.h"
#include "panel-materials.h"

static const double renderScale = 6;

// The panel as studio gear: black case, needle just into the red, peak lamp lit.
static CIImage *renderPanel(void) {
    MonitorPanel *panel = [[MonitorPanel alloc] initWithFrame:NSMakeRect(0, 0, MonitorPanelWidth, MonitorPanelHeight)];
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, MonitorPanelWidth, MonitorPanelHeight)
                                                   styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    window.contentView = panel;
    panel.displayFontName = @"CourierNewPSMT";
    panel.caseFinish = MonitorCaseBlack;
    panel.needleMode = MonitorDisplayVU;
    panel.displayMode = MonitorDisplayVU;
    panel.leftVU = .6;
    panel.rightVU = -1.5;
    panel.leftLevel = 1;
    panel.rightLevel = -2;
    panel.peakMode.state = NSControlStateValueOff;
    panel.peakMask = 1;
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL
        pixelsWide:(NSInteger)lround(MonitorPanelWidth * renderScale) pixelsHigh:(NSInteger)lround(MonitorPanelHeight * renderScale)
        bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSCalibratedRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    rep.size = panel.bounds.size;
    [panel cacheDisplayInRect:panel.bounds toBitmapImageRep:rep];
    return [CIImage imageWithCGImage:rep.CGImage];
}

static CIImage *filter(NSString *name, NSDictionary *parameters) {
    CIFilter *f = [CIFilter filterWithName:name];
    [f setValuesForKeysWithDictionary:parameters];
    return f.outputImage;
}
static CIVector *point(CGFloat x, CGFloat y) { return [CIVector vectorWithX:x Y:y]; }

static CGImageRef photograph(void) {
    CIImage *panel = renderPanel();
    // The left meter and the metal around it (panel units, origin bottom left).
    CGRect scene = CGRectMake(4 * renderScale, 2 * renderScale, 318 * renderScale, 213 * renderScale);
    CIImage *image = [[panel imageByCroppingToRect:scene] imageByApplyingTransform:
        CGAffineTransformMakeTranslation(-scene.origin.x, -scene.origin.y)];
    CGFloat w = scene.size.width, h = scene.size.height;

    // Camera below and to the right, close to the panel: the left and the top
    // of the meter recede, the red zone and the needle come forward.
    image = filter(@"CIPerspectiveTransform", @{kCIInputImageKey: image,
        @"inputBottomLeft": point(w * .08, h * .12), @"inputBottomRight": point(w, 0),
        @"inputTopRight": point(w * .96, h * .98), @"inputTopLeft": point(w * .15, h * .80)});
    // Rotate slightly, as a hand-held shot would be.
    image = [image imageByApplyingTransform:CGAffineTransformMakeRotation(.05)];

    // Frame a square on the scale and the needle.
    CGRect extent = image.extent;
    CGFloat side = extent.size.height * .80;
    CGPoint focus = CGPointMake(CGRectGetMinX(extent) + extent.size.width * .55, CGRectGetMinY(extent) + extent.size.height * .60);
    CGRect frame = CGRectMake(focus.x - side * .5, focus.y - side * .5, side, side);
    image = [[image imageByCroppingToRect:frame] imageByApplyingTransform:
        CGAffineTransformMakeTranslation(-frame.origin.x, -frame.origin.y)];
    // Fill any corner the perspective left empty with the dark case.
    CIImage *backdrop = [[CIImage imageWithColor:[CIColor colorWithRed:.08 green:.08 blue:.085]] imageByCroppingToRect:CGRectMake(0, 0, side, side)];
    image = [image imageByCompositingOverImage:backdrop];

    // Bloom: the backlit dial glows into the bezel, as it does on camera.
    image = [filter(@"CIBloom", @{kCIInputImageKey: image, kCIInputRadiusKey: @(side * .014), kCIInputIntensityKey: @.18})
        imageByCroppingToRect:CGRectMake(0, 0, side, side)];

    // Shallow depth of field: sharp along the scale, softer toward the edges.
    CIImage *mask = filter(@"CIRadialGradient", @{@"inputCenter": point(side * .56, side * .58),
        @"inputRadius0": @(side * .26), @"inputRadius1": @(side * .75),
        @"inputColor0": [CIColor colorWithRed:0 green:0 blue:0], @"inputColor1": [CIColor colorWithRed:1 green:1 blue:1]});
    image = [[filter(@"CIMaskedVariableBlur", @{kCIInputImageKey: [image imageByClampingToExtent],
        @"inputMask": [mask imageByCroppingToRect:CGRectMake(0, 0, side, side)], kCIInputRadiusKey: @(side * .012)})
        imageByCroppingToRect:CGRectMake(0, 0, side, side)] imageByCroppingToRect:CGRectMake(0, 0, side, side)];

    // Exposure and colour of a warm studio room.
    image = filter(@"CIColorControls", @{kCIInputImageKey: image, kCIInputSaturationKey: @1.05,
        kCIInputContrastKey: @1.06, kCIInputBrightnessKey: @0.0});
    image = filter(@"CITemperatureAndTint", @{kCIInputImageKey: image,
        @"inputNeutral": point(6500, 0), @"inputTargetNeutral": point(6200, 0)});
    // Lens vignetting.
    image = filter(@"CIVignette", @{kCIInputImageKey: image, kCIInputIntensityKey: @.55, kCIInputRadiusKey: @1.4});
    // Fine sensor grain.
    CIImage *noise = [filter(@"CIRandomGenerator", @{}) imageByCroppingToRect:CGRectMake(0, 0, side, side)];
    noise = filter(@"CIColorMatrix", @{kCIInputImageKey: noise,
        @"inputRVector": point(0, 0), @"inputGVector": [CIVector vectorWithX:0 Y:0 Z:0 W:0],
        @"inputBVector": [CIVector vectorWithX:0 Y:0 Z:0 W:0], @"inputAVector": [CIVector vectorWithX:0 Y:.035 Z:0 W:0],
        @"inputBiasVector": [CIVector vectorWithX:.5 Y:.5 Z:.5 W:0]});
    noise = filter(@"CIColorMatrix", @{kCIInputImageKey: [filter(@"CIRandomGenerator", @{}) imageByCroppingToRect:CGRectMake(0, 0, side, side)],
        @"inputRVector": [CIVector vectorWithX:1 Y:0 Z:0 W:0], @"inputGVector": [CIVector vectorWithX:1 Y:0 Z:0 W:0],
        @"inputBVector": [CIVector vectorWithX:1 Y:0 Z:0 W:0], @"inputAVector": [CIVector vectorWithX:0 Y:0 Z:0 W:.05],
        @"inputBiasVector": [CIVector vectorWithX:0 Y:0 Z:0 W:0]});
    image = [filter(@"CISoftLightBlendMode", @{kCIInputImageKey: noise, kCIInputBackgroundImageKey: image})
        imageByCroppingToRect:CGRectMake(0, 0, side, side)];

    CIContext *context = [CIContext contextWithOptions:@{kCIContextWorkingColorSpace: (__bridge id)CGColorSpaceCreateWithName(kCGColorSpaceSRGB)}];
    return [context createCGImage:image fromRect:CGRectMake(0, 0, side, side)];
}

static void drawIcon(void) {
    // macOS icon grid: an 824 px rounded square centred on the 1024 px canvas.
    NSRect body = NSMakeRect(100, 100, 824, 824);
    NSBezierPath *shape = [NSBezierPath bezierPathWithRoundedRect:body xRadius:186 yRadius:186];
    [NSGraphicsContext saveGraphicsState];
    NSShadow *drop = [NSShadow new];
    drop.shadowOffset = NSMakeSize(0, -12);
    drop.shadowBlurRadius = 28;
    drop.shadowColor = [NSColor colorWithWhite:0 alpha:.4];
    [drop set];
    [[NSColor colorWithWhite:.1 alpha:1] setFill];
    [shape fill];
    [NSGraphicsContext restoreGraphicsState];

    CGImageRef photo = photograph();
    [NSGraphicsContext saveGraphicsState];
    [shape addClip];
    CGContextRef context = NSGraphicsContext.currentContext.CGContext;
    CGContextSetInterpolationQuality(context, kCGInterpolationHigh);
    CGContextDrawImage(context, NSRectToCGRect(body), photo);
    [NSGraphicsContext restoreGraphicsState];
    CGImageRelease(photo);
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc < 2) { fprintf(stderr, "usage: monitor-icon OUT.png\n"); return 1; }
        [NSApplication sharedApplication];
        NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:1024 pixelsHigh:1024
            bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSCalibratedRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
        rep.size = NSMakeSize(1024, 1024);
        NSGraphicsContext *context = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
        [NSGraphicsContext saveGraphicsState];
        NSGraphicsContext.currentContext = context;
        drawIcon();
        [context flushGraphics];
        [NSGraphicsContext restoreGraphicsState];
        NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        if (![png writeToFile:@(argv[1]) atomically:YES]) return 1;
    }
    return 0;
}
