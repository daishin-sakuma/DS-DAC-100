#import "panel-materials.h"
#include <math.h>

// Measured from the original panel photograph (assets/FrontFace.png): the
// aluminium averages sRGB (169, 168, 166) with a per-pixel spread of about 4.5
// levels and 1.4 levels between brushing lines; the dial is (191, 181, 156)
// under the bezel shadow and (196, 186, 163) near the bottom.

static uint64_t mix64(uint64_t x) {
    x += 0x9e3779b97f4a7c15ull;
    x = (x ^ (x >> 30)) * 0xbf58476d1ce4e5b9ull;
    x = (x ^ (x >> 27)) * 0x94d049bb133111ebull;
    return x ^ (x >> 31);
}
// Uniform in [-1, 1).
static double hashUnit(uint64_t seed) { return (mix64(seed) >> 11) * (2.0 / 9007199254740992.0) - 1; }
// Approximately normal, unit variance (sum of three uniforms).
static double hashGauss(uint64_t seed) {
    return (hashUnit(seed) + hashUnit(seed ^ 0x51ed27f1u) + hashUnit(seed ^ 0xa3c59ac3u));
}
static uint8_t clampByte(double v) { return v <= 0 ? 0 : v >= 255 ? 255 : (uint8_t)lround(v); }
static double smoothstep(double a, double b, double x) {
    double t = fmin(1, fmax(0, (x - a) / (b - a)));
    return t * t * (3 - 2 * t);
}

static CGSize devicePixels(NSRect rect) {
    CGContextRef context = NSGraphicsContext.currentContext.CGContext;
    if (!context) return NSSizeToCGSize(rect.size);
    CGRect device = CGContextConvertRectToDeviceSpace(context, NSRectToCGRect(rect));
    return CGSizeMake(fabs(device.size.width), fabs(device.size.height));
}

// RGBA8 premultiplied bitmap; row 0 is the top of the image.
static NSImage *imageFromPixels(uint8_t *pixels, size_t width, size_t height, NSSize size) {
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef bitmap = CGBitmapContextCreate(pixels, width, height, 8, width * 4, space,
                                                kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGImageRef image = bitmap ? CGBitmapContextCreateImage(bitmap) : NULL;
    if (bitmap) CGContextRelease(bitmap);
    CGColorSpaceRelease(space);
    if (!image) return nil;
    NSImage *result = [[NSImage alloc] initWithCGImage:image size:size];
    CGImageRelease(image);
    return result;
}

static void drawImage(NSImage *image, NSRect rect) {
    [image drawInRect:rect fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1
       respectFlipped:YES hints:@{NSImageHintInterpolation:@(NSImageInterpolationHigh)}];
}

#pragma mark - Brushed aluminium

static NSImage *brushedTexture(size_t width, size_t height, double pixelsPerUnit, BOOL black) {
    uint8_t *pixels = calloc(width * height, 4);
    if (!pixels) return nil;
    // Streaks are 18-60 panel units long, as in the photograph, at any resolution.
    const double unitsToPixels = fmax(.5, pixelsPerUnit);
    for (size_t y = 0; y < height; ++y) {
        const uint64_t row = 0x5eed0000ull + y;
        const double vertical = (double)y / (height > 1 ? height - 1 : 1);
        // Bright silver, slightly lighter toward the top where the light falls,
        // with a broad horizontal sheen across the upper third.
        // Black anodised aluminium keeps the same brushing at a lower contrast.
        const double contrast = black ? .42 : 1;
        const double sheen = (black ? 7 : 5) * exp(-pow((vertical - .28) / .22, 2));
        const double base = (black ? 33 - 7 * vertical : 186 - 10 * vertical) + sheen + 1.8 * contrast * hashGauss(row);
        const double spacing = (18 + 42 * (hashUnit(row ^ 0x77) * .5 + .5)) * unitsToPixels;
        const double phase = (hashUnit(row ^ 0x99) * .5 + .5) * spacing;
        uint64_t noise = mix64(row ^ 0x1234567ull) | 1;
        uint8_t *out = pixels + y * width * 4;
        for (size_t x = 0; x < width; ++x) {
            const double position = (x + phase) / spacing;
            const double cell = floor(position), t = position - cell;
            const double a = 2.9 * contrast * hashGauss(row * 131 + (uint64_t)cell);
            const double b = 2.9 * contrast * hashGauss(row * 131 + (uint64_t)cell + 1);
            const double streak = a + (b - a) * t * t * (3 - 2 * t);
            noise ^= noise << 13; noise ^= noise >> 7; noise ^= noise << 17;
            const double grain = ((noise >> 11) * (1.0 / 9007199254740992.0) - .5) * 6.2 * contrast;
            const double v = base + streak + grain;
            out[4 * x] = clampByte(v - .4 * contrast);
            out[4 * x + 1] = clampByte(v);
            out[4 * x + 2] = clampByte(v + 1.2 * contrast);
            out[4 * x + 3] = 255;
        }
    }
    NSImage *image = imageFromPixels(pixels, width, height, NSMakeSize(width, height));
    free(pixels);
    return image;
}

static NSImage *brushedImage;
static CGSize brushedSize;
static CGSize brushedPending;
static BOOL brushedScheduled;
static double brushedPixelsPerUnit;
static BOOL brushedBlack;

void PMDrawBrushedMetal(NSRect rect, NSView *view, BOOL black) {
    CGSize pixels = devicePixels(rect);
    pixels.width = ceil(pixels.width);
    pixels.height = ceil(pixels.height);
    if (pixels.width < 1 || pixels.height < 1) return;
    const double pixelsPerUnit = pixels.width / fmax(1, NSWidth(rect));
    const BOOL matches = brushedImage && brushedBlack == black && fabs(brushedSize.width - pixels.width) < 1 && fabs(brushedSize.height - pixels.height) < 1;
    // Back at the size already drawn: forget any size still waiting, or the
    // pending regeneration would replace this texture with a stale one.
    if (matches) brushedPending = pixels;
    if (!matches && (!brushedImage || brushedBlack != black || pixels.width * pixels.height < 64 * 64)) {
        brushedBlack = black;
        brushedImage = brushedTexture((size_t)pixels.width, (size_t)pixels.height, pixelsPerUnit, black);
        brushedSize = pixels;
        brushedPixelsPerUnit = pixelsPerUnit;
    } else if (!matches) {
        // The size is still changing (live resize or focus mode). Stretch the
        // previous texture for now and generate once the size settles.
        brushedPending = pixels;
        brushedPixelsPerUnit = pixelsPerUnit;
        if (!brushedScheduled) {
            brushedScheduled = YES;
            __weak NSView *target = view;
            __block CGSize requested = pixels;
            __block void (^settle)(void);
            settle = ^{
                if (!CGSizeEqualToSize(requested, brushedPending)) {
                    requested = brushedPending;
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(.12 * NSEC_PER_SEC)),
                                   dispatch_get_main_queue(), settle);
                    return;
                }
                brushedScheduled = NO;
                settle = nil;
                if (fabs(requested.width - brushedSize.width) < 1 && fabs(requested.height - brushedSize.height) < 1) return;
                brushedImage = brushedTexture((size_t)requested.width, (size_t)requested.height, brushedPixelsPerUnit, brushedBlack);
                brushedSize = requested;
                target.needsDisplay = YES;
            };
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(.12 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), settle);
        }
    }
    drawImage(brushedImage, rect);
}

#pragma mark - Lathe-turned discs

// Calibrated against the turned cap in the panel photograph (radius 122 px):
// along the vertical the sheen peaks at 197, across it falls to 139, with a
// narrow lobe; neighbouring pixels across the grooves differ by about 21
// levels, while along a groove they differ by only 2.
static NSImage *spunTexture(size_t diameter, double tone) {
    uint8_t *pixels = calloc(diameter * diameter, 4);
    if (!pixels) return nil;
    const double radius = diameter / 2.0;
    // Grooves one device pixel apart, each with its own depth: finer than
    // that aliases into visible rings. A faint, wider layer of tool marks
    // (about 30 across the radius) varies them like a real lathe finish.
    const size_t coarseRings = 30, fineRings = (size_t)ceil(radius * 1.25) + 2;
    double *coarse = malloc((coarseRings + 2) * sizeof(double));
    double *fine = malloc((fineRings + 2) * sizeof(double));
    if (!coarse || !fine) { free(coarse); free(fine); free(pixels); return nil; }
    for (size_t i = 0; i < coarseRings + 2; ++i) coarse[i] = hashGauss(0xc0a5ull + i) * .58 * .7;
    // Fine radial streaks: the grooves are not perfectly round, so the
    // sheen breaks into rays running out from the centre.
    enum { rays = 720 };
    double ray[rays + 1];
    for (int i = 0; i < rays; ++i) ray[i] = hashGauss(0x7a75ull + i) * .58;
    ray[rays] = ray[0];
    for (size_t i = 0; i < fineRings + 2; ++i) fine[i] = hashGauss(0xf1eull + i) * .58;
    // A few slow harmonics around the circumference: the reflection of the
    // room is never perfectly even.
    double harmonic[8], harmonicPhase[8];
    for (int k = 0; k < 8; ++k) {
        harmonic[k] = .05 * hashGauss(0xa11ull + k) / (1 + k * .35);
        harmonicPhase[k] = M_PI * hashUnit(0xb22ull + k);
    }
    const double chamferWidth = fmax(1.4 / radius, .03);
    for (size_t y = 0; y < diameter; ++y) {
        for (size_t x = 0; x < diameter; ++x) {
            const double dx = (x + .5 - radius) / radius, dy = (radius - (y + .5)) / radius;
            const double r = hypot(dx, dy);
            const double coverage = fmin(1, fmax(0, (1 - r) * radius + .5));
            if (coverage <= 0) continue;
            const double theta = atan2(dy, dx);
            double irregular = 1;
            for (int k = 0; k < 8; ++k) irregular += harmonic[k] * cos((k + 3) * theta + harmonicPhase[k]);
            const double lobe = pow(.5 + .5 * cos(2 * (theta - M_PI / 2)), 1.8) * irregular * (1 + .035 * sin(theta));
            double v = 139 + 58 * lobe;
            // The lobes meet in a small bright point at the turning centre.
            v += (172 - v) * (1 - smoothstep(0, .09, r));
            // Grooves: strongest where the sheen is, as in the photograph.
            const double contrast = 1.2 + 2.6 * lobe;
            const double cp = r * coarseRings, fp = r * radius;
            // The antialiased rim reaches slightly past r = 1: keep the coarse
            // index within the table (it reads ci and ci + 1).
            const size_t ci = cp < coarseRings ? (size_t)cp : coarseRings, fi = (size_t)fp;
            double cf = cp - ci;
            cf = cf * cf * (3 - 2 * cf);
            (void)fi;
            // Average the grooves over 4 x 4 points in the pixel: concentric
            // lines this fine alias into false rings when point-sampled.
            double fineSum = 0;
            for (int sy = 0; sy < 4; ++sy) {
                for (int sx = 0; sx < 4; ++sx) {
                    const double px = (x + (sx + .5) / 4 - radius), py = (y + (sy + .5) / 4 - radius);
                    const double sr = hypot(px, py) * 1.25;   // grooves 0.8 px apart
                    const size_t si = (size_t)sr;
                    fineSum += fine[si < fineRings ? si : fineRings];
                }
            }
            const double rp = (theta + M_PI) / (2 * M_PI) * rays;
            const int ri = (int)rp % rays;
            const double rf = rp - floor(rp);
            const double streak = (ray[ri] * (1 - rf) + ray[ri + 1] * rf) * (1.5 + 6 * lobe);
            const double groove = (coarse[ci] * (1 - cf) + coarse[ci + 1] * cf) + fineSum / 16 * contrast * 1.9 +
                                  streak * smoothstep(.05, .35, r);
            v += groove * smoothstep(.02, .12, r);
            v += 1.1 * hashUnit(0xabcull + y * diameter + x) + tone;
            // Chamfer: a thin bright edge at the upper left, darker at the lower right.
            const double chamfer = smoothstep(1 - 2.2 * chamferWidth, 1 - chamferWidth * .5, r);
            const double edge = 152 + tone + 64 * cos(theta - 3 * M_PI / 4);
            v += (edge - v) * chamfer;
            // Slightly warm shadows and cool highlights, as in the photograph.
            const double warmth = (165 - v) * .02;
            const double alpha = coverage;
            uint8_t *out = pixels + (y * diameter + x) * 4;
            out[0] = clampByte((v + 1 + warmth) * alpha);
            out[1] = clampByte(v * alpha);
            out[2] = clampByte((v - 1.5 - warmth) * alpha);
            out[3] = clampByte(255 * alpha);
        }
    }
    free(coarse);
    free(fine);
    NSImage *image = imageFromPixels(pixels, diameter, diameter, NSMakeSize(diameter, diameter));
    free(pixels);
    return image;
}

void PMDrawSpunDisc(NSRect disc, double tone) {
    static NSCache<NSString *, NSImage *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSCache new]; cache.countLimit = 24; });
    CGSize pixels = devicePixels(disc);
    size_t diameter = (size_t)ceil(fmax(pixels.width, pixels.height));
    if (diameter < 2) return;
    NSString *key = [NSString stringWithFormat:@"%zu/%.1f", diameter, tone];
    NSImage *image = [cache objectForKey:key];
    if (!image) {
        image = spunTexture(diameter, tone);
        if (image) [cache setObject:image forKey:key];
    }
    drawImage(image, disc);
}

#pragma mark - Meter window

static NSColor *srgb(double r, double g, double b, double a) {
    return [NSColor colorWithSRGBRed:r / 255 green:g / 255 blue:b / 255 alpha:a];
}

// Default lamp: a warm ivory dial (HSL 46°, 39%, 85%).
const PMLampColor PMDefaultLampColor = {46, .39, .85};

static NSColor *hsl(double hue, double saturation, double lightness, double alpha) {
    double h = fmod(fmod(hue, 360) + 360, 360) / 60;
    double s = fmin(1, fmax(0, saturation)), l = fmin(1, fmax(0, lightness));
    double chroma = (1 - fabs(2 * l - 1)) * s;
    double x = chroma * (1 - fabs(fmod(h, 2) - 1));
    double r = 0, g = 0, b = 0;
    switch ((int)h) {
        case 0: r = chroma; g = x; break;
        case 1: r = x; g = chroma; break;
        case 2: g = chroma; b = x; break;
        case 3: g = x; b = chroma; break;
        case 4: r = x; b = chroma; break;
        default: r = chroma; b = x; break;
    }
    double m = l - chroma / 2;
    return [NSColor colorWithSRGBRed:r + m green:g + m blue:b + m alpha:alpha];
}

NSColor *PMLampColorValue(PMLampColor lamp) {
    return hsl(lamp.hue, lamp.saturation, lamp.lightness, 1);
}

static NSColor *lampTone(PMLampColor lamp, double lightness) {
    return hsl(lamp.hue, lamp.saturation, lamp.lightness + lightness, 1);
}

// Deep tint of the light, for shadows falling on the dial.
static NSColor *lampShade(PMLampColor lamp, double alpha) {
    return hsl(lamp.hue, fmin(1, lamp.saturation * 2.5), .13, alpha);
}

void PMDrawMeterBezel(NSRect outer, NSRect face, PMLampColor lamp, BOOL black) {
    NSBezierPath *bezel = [NSBezierPath bezierPathWithRoundedRect:outer xRadius:1.4 yRadius:1.4];
    // The lower and right walls of the cut-out catch the light: a soft glint
    // on silver, barely a sheen on black anodising.
    NSBezierPath *catchLight = [NSBezierPath bezierPathWithRoundedRect:NSOffsetRect(outer, black ? .2 : .25, black ? -.3 : -.4) xRadius:1.4 yRadius:1.4];
    [(black ? srgb(92, 92, 90, .55) : srgb(230, 228, 222, .6)) setFill];
    [catchLight fill];
    NSBezierPath *upperShade = [NSBezierPath bezierPathWithRoundedRect:NSOffsetRect(outer, -.25, .3) xRadius:1.4 yRadius:1.4];
    [srgb(98, 96, 92, .55) setFill];
    [upperShade fill];
    [[[NSGradient alloc] initWithColorsAndLocations:srgb(14, 13, 12, 1), 0.0, srgb(34, 33, 31, 1), .55,
                                                     srgb(44, 42, 39, 1), 1.0, nil] drawInBezierPath:bezel angle:-90];
    // A faint raised edge inside the bezel.
    NSBezierPath *ridge = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(outer, .9, .9) xRadius:1 yRadius:1];
    ridge.lineWidth = .3;
    [srgb(70, 68, 64, .7) setStroke];
    [ridge stroke];
    // Thin lip where the dial meets the bezel.
    NSBezierPath *lip = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(face, -.5, -.5) xRadius:.8 yRadius:.8];
    [[[NSGradient alloc] initWithStartingColor:lampTone(lamp, -.07) endingColor:lampTone(lamp, -.16)] drawInBezierPath:lip angle:-90];
    NSBezierPath *dial = [NSBezierPath bezierPathWithRect:face];
    [[[NSGradient alloc] initWithColorsAndLocations:lampTone(lamp, -.027), 0.0, lampTone(lamp, 0), .45,
                                                     lampTone(lamp, .006), 1.0, nil] drawInBezierPath:dial angle:-90];
    // Gentle vignette toward the corners of the printed dial.
    NSGradient *vignette = [[NSGradient alloc] initWithStartingColor:srgb(0, 0, 0, 0) endingColor:lampShade(lamp, .07)];
    [NSGraphicsContext saveGraphicsState];
    [dial addClip];
    [vignette drawInRect:face relativeCenterPosition:NSZeroPoint];
    [NSGraphicsContext restoreGraphicsState];
}

void PMDrawMeterGlass(NSRect face, PMLampColor lamp) {
    [NSGraphicsContext saveGraphicsState];
    NSRectClip(face);
    // The top of the bezel shades the recessed dial (about 9 units deep in the photo).
    NSRect top = NSMakeRect(NSMinX(face), NSMaxY(face) - 10, NSWidth(face), 10);
    [[[NSGradient alloc] initWithColorsAndLocations:lampShade(lamp, .34), 0.0, lampShade(lamp, .12), .35,
                                                     lampShade(lamp, 0), 1.0, nil] drawInRect:top angle:-90];
    NSRect left = NSMakeRect(NSMinX(face), NSMinY(face), 3, NSHeight(face));
    [[[NSGradient alloc] initWithStartingColor:lampShade(lamp, .16) endingColor:lampShade(lamp, 0)] drawInRect:left angle:0];
    NSRect right = NSMakeRect(NSMaxX(face) - 2, NSMinY(face), 2, NSHeight(face));
    [[[NSGradient alloc] initWithStartingColor:lampShade(lamp, 0) endingColor:lampShade(lamp, .1)] drawInRect:right angle:0];
    // Glass: a broad, faint sheen across the upper left.
    NSBezierPath *sheen = [NSBezierPath bezierPath];
    [sheen moveToPoint:NSMakePoint(NSMinX(face), NSMaxY(face))];
    [sheen lineToPoint:NSMakePoint(NSMinX(face) + NSWidth(face) * .62, NSMaxY(face))];
    [sheen lineToPoint:NSMakePoint(NSMinX(face) + NSWidth(face) * .38, NSMinY(face))];
    [sheen lineToPoint:NSMakePoint(NSMinX(face), NSMinY(face))];
    [sheen closePath];
    [[[NSGradient alloc] initWithStartingColor:srgb(255, 255, 255, .07) endingColor:srgb(255, 255, 255, 0)] drawInBezierPath:sheen angle:-30];
    [NSGraphicsContext restoreGraphicsState];
}

#pragma mark - Toggle switch

// Stadium whose round ends are concentric with the lever's round end.
static NSBezierPath *stadium(NSRect rect) {
    CGFloat radius = NSWidth(rect) / 2;
    return [NSBezierPath bezierPathWithRoundedRect:rect xRadius:radius yRadius:radius];
}

static NSBezierPath *ellipse(NSPoint center, CGFloat rx, CGFloat ry) {
    return [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(center.x - rx, center.y - ry, 2 * rx, 2 * ry)];
}

// A metal cylinder seen across its axis: dark edges, bright centre. Symmetric,
// because the switch is seen straight on with the light from above.
static NSGradient *cylinderGradient(double brightness) {
    double b = brightness;
    return [[NSGradient alloc] initWithColorsAndLocations:
        srgb(34 * b, 34 * b, 33 * b, 1), 0.0, srgb(104 * b, 103 * b, 99 * b, 1), .22,
        srgb(196 * b, 195 * b, 190 * b, 1), .5, srgb(104 * b, 103 * b, 99 * b, 1), .78,
        srgb(34 * b, 34 * b, 33 * b, 1), 1.0, nil];
}

static void softShadow(NSBezierPath *shape, CGFloat drop, CGFloat blur, CGFloat alpha) {
    [NSGraphicsContext saveGraphicsState];
    NSShadow *shadow = [NSShadow new];
    shadow.shadowOffset = NSMakeSize(0, -drop);  // base coordinates: negative is down
    shadow.shadowBlurRadius = blur;
    shadow.shadowColor = [NSColor colorWithWhite:0 alpha:alpha];
    [shadow set];
    [[NSColor colorWithWhite:0 alpha:alpha] setFill];
    [shape fill];
    [NSGraphicsContext restoreGraphicsState];
}

void PMDrawToggle(NSRect hardware, BOOL up, BOOL enabled, BOOL black) {
    CGContextRef context = NSGraphicsContext.currentContext.CGContext;
    CGContextSaveGState(context);
    if (!enabled) CGContextSetAlpha(context, .5);
    CGContextBeginTransparencyLayer(context, NULL);

    // The lever's round end fits the upper end of the escutcheon with an even
    // gap all round: escutcheon radius = cap radius + gap + rim.
    const CGFloat cx = NSMidX(hardware);
    const CGFloat capRadius = 6.0, gap = .75, rimWidth = .85;
    const CGFloat width = 2 * (capRadius + gap + rimWidth);
    const NSRect plate = NSMakeRect(cx - width / 2, NSMinY(hardware) + .4, width, 27.2);
    const CGFloat top = NSMinY(plate) + width / 2, bottom = NSMaxY(plate) - width / 2;

    // Cut in the panel (its lower edge catches the light), metal rim, black recess.
    // On black the cut edge and the rim stay dark, so the escutcheon does not read as a white outline.
    if (!black) {
        [srgb(246, 246, 243, .6) setFill];
        [stadium(NSOffsetRect(NSInsetRect(plate, -.4, -.4), 0, .4)) fill];
    }
    NSBezierPath *rim = stadium(plate);
    softShadow(rim, .5, 1.2, .45);
    if (black)
        [[[NSGradient alloc] initWithColorsAndLocations:srgb(78, 78, 76, 1), 0.0, srgb(50, 50, 48, 1), .5,
                                                         srgb(30, 30, 29, 1), 1.0, nil] drawInBezierPath:rim angle:90];
    else
        [[[NSGradient alloc] initWithColorsAndLocations:srgb(156, 154, 149, 1), 0.0, srgb(96, 95, 91, 1), .5,
                                                         srgb(54, 53, 51, 1), 1.0, nil] drawInBezierPath:rim angle:90];
    NSBezierPath *recess = stadium(NSInsetRect(plate, rimWidth, rimWidth));
    [[[NSGradient alloc] initWithStartingColor:srgb(6, 6, 6, 1) endingColor:srgb(26, 26, 25, 1)] drawInBezierPath:recess angle:90];
    [NSGraphicsContext saveGraphicsState];
    [recess addClip];
    [[[NSGradient alloc] initWithStartingColor:srgb(0, 0, 0, .6) endingColor:srgb(0, 0, 0, 0)]
        drawInRect:NSMakeRect(NSMinX(plate), NSMinY(plate), NSWidth(plate), 5) angle:90];
    [NSGraphicsContext restoreGraphicsState];
    // The slot: the lever pivots far behind it, so it reads as a deep, dark opening.
    const NSRect slotRect = NSMakeRect(cx - 2.2, top - 2.2, 4.4, bottom - top + 4.4);
    NSBezierPath *slot = [NSBezierPath bezierPathWithRoundedRect:slotRect xRadius:2.2 yRadius:2.2];
    [srgb(1, 1, 1, 1) setFill];
    [slot fill];
    NSBezierPath *slotLip = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(slotRect, -.2, -.2) xRadius:2.4 yRadius:2.4];
    slotLip.lineWidth = .3;
    [srgb(64, 64, 62, .8) setStroke];
    [slotLip stroke];

    if (up) {
        // Pointing straight at the viewer: only the turned end shows, filling
        // the round end of the escutcheon. Its shadow falls just below.
        const NSRect face = NSMakeRect(cx - capRadius, top - capRadius, 2 * capRadius, 2 * capRadius);
        softShadow([NSBezierPath bezierPathWithOvalInRect:NSOffsetRect(NSInsetRect(face, .3, .3), 0, 1.5)], 1.1, 2.4, .7);
        [srgb(36, 36, 35, 1) setFill];
        [[NSBezierPath bezierPathWithOvalInRect:NSInsetRect(face, -.25, -.25)] fill];
        PMDrawSpunDisc(face, 4);
    } else {
        // Tilted down about a pivot buried deep behind the slot. The stem rises
        // out of the darkness at the top of the slot, thickening and catching
        // more light as it comes toward the viewer, and ends in the cap well
        // clear of the escutcheon, its end face looking down and forward.
        const CGFloat tilt = 35 * M_PI / 180, foreshortening = cos(tilt);
        const NSPoint front = NSMakePoint(cx, NSMaxY(plate) + 1.4);
        const CGFloat ry = capRadius * foreshortening;
        const NSPoint back = NSMakePoint(cx, front.y - 7 * sin(tilt));

        softShadow(ellipse(NSMakePoint(cx, front.y + 2.2), capRadius - .3, ry + .2), .8, 2.9, .45);

        // Stem: a long tapering cylinder from the pivot (at the top of the
        // slot, deep behind it) to the cap. Nearer is thicker.
        const CGFloat farRadius = .9, nearRadius = 1.75;
        NSBezierPath *stem = [NSBezierPath bezierPath];
        [stem moveToPoint:NSMakePoint(cx - farRadius, top - .6)];
        [stem lineToPoint:NSMakePoint(cx + farRadius, top - .6)];
        [stem lineToPoint:NSMakePoint(cx + nearRadius, back.y)];
        [stem lineToPoint:NSMakePoint(cx - nearRadius, back.y)];
        [stem closePath];
        [NSGraphicsContext saveGraphicsState];
        [stem addClip];
        [cylinderGradient(1.0) drawInRect:NSMakeRect(cx - nearRadius, top - .6, 2 * nearRadius, back.y - top + .6) angle:0];
        // Depth: the far end is lost in the shadow inside the slot; the light
        // reaches the stem only as it nears the opening.
        const CGFloat length = back.y - top + .6;
        [[[NSGradient alloc] initWithColorsAndLocations:srgb(0, 0, 0, 1), 0.0, srgb(0, 0, 0, .9), .25,
                                                         srgb(0, 0, 0, .4), .5, srgb(0, 0, 0, .08), .75,
                                                         srgb(0, 0, 0, 0), 1.0, nil]
            drawInRect:NSMakeRect(cx - nearRadius, top - .6, 2 * nearRadius, length) angle:90];
        [NSGraphicsContext restoreGraphicsState];

        // Cap side: silhouette of the tilted cylinder between its two ends.
        NSBezierPath *side = ellipse(back, capRadius, ry);
        [side appendBezierPath:[NSBezierPath bezierPathWithRect:NSMakeRect(cx - capRadius, back.y, 2 * capRadius, front.y - back.y)]];
        [side appendBezierPath:ellipse(front, capRadius, ry)];
        side.windingRule = NSWindingRuleNonZero;
        [cylinderGradient(1.05) drawInBezierPath:side angle:0];
        [NSGraphicsContext saveGraphicsState];
        [side addClip];
        for (int i = 1; i < 5; ++i) {
            CGFloat y = back.y + (front.y - back.y) * i / 5.0;
            NSBezierPath *mark = [NSBezierPath bezierPath];
            // The near half of each cross-section faces the viewer: the upper half on screen.
            [mark appendBezierPathWithArcWithCenter:NSZeroPoint radius:1 startAngle:180 endAngle:360];
            NSAffineTransform *place = [NSAffineTransform transform];
            [place translateXBy:cx yBy:y];
            [place scaleXBy:capRadius yBy:ry];
            [mark transformUsingAffineTransform:place];
            mark.lineWidth = .18;
            [srgb(255, 255, 255, .10) setStroke];
            [mark stroke];
        }
        [NSGraphicsContext restoreGraphicsState];
        // End face, foreshortened, turned away from the top light.
        NSRect face = NSMakeRect(cx - capRadius, front.y - ry, 2 * capRadius, 2 * ry);
        [NSGraphicsContext saveGraphicsState];
        [[NSBezierPath bezierPathWithOvalInRect:face] addClip];
        PMDrawSpunDisc(face, -16);
        [NSGraphicsContext restoreGraphicsState];
        NSBezierPath *rimLight = [NSBezierPath bezierPath];
        [rimLight appendBezierPathWithArcWithCenter:NSZeroPoint radius:1 startAngle:192 endAngle:348];
        NSAffineTransform *place = [NSAffineTransform transform];
        [place translateXBy:front.x yBy:front.y];
        [place scaleXBy:capRadius - .15 yBy:ry - .15];
        [rimLight transformUsingAffineTransform:place];
        rimLight.lineWidth = .35;
        [srgb(244, 243, 238, .75) setStroke];
        [rimLight stroke];
    }
    CGContextEndTransparencyLayer(context);
    CGContextRestoreGState(context);
}

#pragma mark - Windows

void PMDrawGlassWindow(NSRect rect, CGFloat radius, BOOL black) {
    // Cut edge: lit along the bottom, shaded along the top.
    [(black ? srgb(88, 88, 86, .5) : srgb(246, 246, 243, .6)) setFill];
    [[NSBezierPath bezierPathWithRoundedRect:NSOffsetRect(NSInsetRect(rect, -.4, -.4), .1, black ? -.35 : -.45) xRadius:radius + .4 yRadius:radius + .4] fill];
    [srgb(70, 70, 68, .55) setFill];
    [[NSBezierPath bezierPathWithRoundedRect:NSOffsetRect(NSInsetRect(rect, -.45, -.45), -.1, .4) xRadius:radius + .4 yRadius:radius + .4] fill];
    NSBezierPath *glass = [NSBezierPath bezierPathWithRoundedRect:rect xRadius:radius yRadius:radius];
    [[[NSGradient alloc] initWithColorsAndLocations:srgb(8, 9, 8, 1), 0.0, srgb(20, 22, 19, 1), .55,
                                                     srgb(30, 32, 28, 1), 1.0, nil] drawInBezierPath:glass angle:-90];
    [NSGraphicsContext saveGraphicsState];
    [glass addClip];
    // The panel edge shades the top of the window; the glass picks up a band of light.
    [[[NSGradient alloc] initWithStartingColor:srgb(0, 0, 0, .55) endingColor:srgb(0, 0, 0, 0)]
        drawInRect:NSMakeRect(NSMinX(rect), NSMaxY(rect) - 3, NSWidth(rect), 3) angle:-90];
    NSBezierPath *band = [NSBezierPath bezierPath];
    [band moveToPoint:NSMakePoint(NSMinX(rect), NSMaxY(rect))];
    [band lineToPoint:NSMakePoint(NSMinX(rect) + NSWidth(rect) * .5, NSMaxY(rect))];
    [band lineToPoint:NSMakePoint(NSMinX(rect) + NSWidth(rect) * .5 - NSHeight(rect) * 1.2, NSMinY(rect))];
    [band lineToPoint:NSMakePoint(NSMinX(rect), NSMinY(rect))];
    [band closePath];
    [[[NSGradient alloc] initWithStartingColor:srgb(255, 255, 255, .055) endingColor:srgb(255, 255, 255, .0)] drawInBezierPath:band angle:-20];
    [NSGraphicsContext restoreGraphicsState];
    NSBezierPath *inner = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(rect, .3, .3) xRadius:radius yRadius:radius];
    inner.lineWidth = .4;
    [srgb(0, 0, 0, .8) setStroke];
    [inner stroke];
}
