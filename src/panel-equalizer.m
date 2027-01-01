#import "panel-equalizer.h"
#import "panel-theme.h"
#import "driver-settings.h"
#import "driver-dsp.h"
#include <math.h>

NSString *const eqSection = @"イコライザー";
NSString *eqBandKey(NSInteger band, NSString *parameter) {
    return [NSString stringWithFormat:@"EQ%ld%@", (long)band + 1, parameter];
}

NSDictionary *settingsWithUpdatedEQDefaults(NSDictionary *settings, NSArray<NSDictionary *> *schema) {
    // Move the previous factory layout only if all 25 EQ settings still match it.
    for (NSInteger band = 0; band < DSDACFilterCount; ++band) {
        if (![settings[eqBandKey(band, @"Type")] isEqual:@0] ||
            ![settings[eqBandKey(band, @"Channel")] isEqual:@0] ||
            ![settings[eqBandKey(band, @"Hz")] isEqual:@1000] ||
            ![settings[eqBandKey(band, @"Gain")] isEqual:@0] ||
            ![settings[eqBandKey(band, @"Q")] isEqual:@0.707]) return settings;
    }
    NSDictionary *defaults = DSDACSanitizeSettings(nil, schema);
    NSMutableDictionary *updated = [settings mutableCopy];
    for (NSInteger band = 0; band < DSDACFilterCount; ++band) {
        NSString *key = eqBandKey(band, @"Hz");
        updated[key] = defaults[key];
    }
    return updated;
}

BOOL eqFilterHasGain(NSInteger type) {
    return type >= DSDACFilterPeak && type <= DSDACFilterHighShelf;
}

@implementation EQResponseView {
    NSInteger _draggedBand;
}
- (NSRect)plot {
    return NSMakeRect(42, 28, MAX(1, NSWidth(self.bounds)-55), MAX(1, NSHeight(self.bounds)-43));
}
- (double)xAt:(double)frequency {
    NSRect plot = self.plot;
    return NSMinX(plot) + NSWidth(plot)*log(frequency/20)/log(2000);
}
- (double)yAt:(double)gain {
    return NSMinY(self.plot) + NSHeight(self.plot)*(gain+36)/54;
}
- (NSPoint)position:(NSInteger)band {
    double frequency = [self.settings[eqBandKey(band, @"Hz")] doubleValue];
    NSInteger type = [self.settings[eqBandKey(band, @"Type")] integerValue];
    double gain = eqFilterHasGain(type) ? [self.settings[eqBandKey(band, @"Gain")] doubleValue] : 0;
    return NSMakePoint([self xAt:MAX(20, frequency)], [self yAt:gain]);
}
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    [panelColor(PaletteBackground) setFill];
    NSRectFill(self.bounds);
    NSRect plot = self.plot;
    NSDictionary *axis = @{NSFontAttributeName:panelFont(9, NSFontWeightMedium),
                           NSForegroundColorAttributeName:panelColor(PaletteSecondary)};
    double frequencies[] = {20, 50, 100, 200, 500, 1000, 2000, 5000, 10000, 20000, 40000};
    for (unsigned i = 0; i < sizeof frequencies/sizeof *frequencies; ++i) {
        double hz = frequencies[i], x = [self xAt:hz];
        [panelColor(PaletteMuted) setStroke];
        [NSBezierPath strokeLineFromPoint:NSMakePoint(x, NSMinY(plot)) toPoint:NSMakePoint(x, NSMaxY(plot))];
        NSString *label = hz >= 1000 ? [NSString stringWithFormat:@"%.0fk", hz/1000] : [NSString stringWithFormat:@"%.0f", hz];
        [label drawAtPoint:NSMakePoint(x-[label sizeWithAttributes:axis].width/2, 9) withAttributes:axis];
    }
    for (NSInteger db = -36; db <= 18; db += 9) {
        double y = [self yAt:db];
        [panelColor(db == 0 ? PaletteBorder : PaletteMuted) setStroke];
        [NSBezierPath strokeLineFromPoint:NSMakePoint(NSMinX(plot), y) toPoint:NSMakePoint(NSMaxX(plot), y)];
        NSString *label = db ? [NSString stringWithFormat:@"%+ld", (long)db] : @"0 dB";
        [label drawAtPoint:NSMakePoint(34-[label sizeWithAttributes:axis].width, y-6) withAttributes:axis];
    }
    [NSGraphicsContext saveGraphicsState];
    NSRectClip(plot);
    double limit = [self xAt:fmin(40000, self.rate/2)];
    if (limit < NSMaxX(plot)) {
        [[panelColor(PaletteMuted) colorWithAlphaComponent:.55] setFill];
        NSRectFill(NSMakeRect(limit, NSMinY(plot), NSMaxX(plot)-limit, NSHeight(plot)));
    }
    NSPoint selection = [self position:self.band];
    [panelColor(PaletteBorder) setStroke];
    [NSBezierPath strokeLineFromPoint:NSMakePoint(selection.x, NSMinY(plot))
                             toPoint:NSMakePoint(selection.x, NSMaxY(plot))];
    DriverBiquad filters[DSDACFilterCount];
    BOOL split = NO;
    for (NSInteger i = 0; i < DSDACFilterCount; ++i) {
        unsigned type = [self.settings[eqBandKey(i, @"Type")] unsignedIntValue];
        unsigned channel = [self.settings[eqBandKey(i, @"Channel")] unsignedIntValue];
        filters[i] = driverEQFilter(type, channel, [self.settings[eqBandKey(i, @"Hz")] doubleValue],
            [self.settings[eqBandKey(i, @"Gain")] doubleValue], [self.settings[eqBandKey(i, @"Q")] doubleValue], self.rate);
        split |= type && channel;
    }
    if ([self.settings[eqBandKey(self.band, @"Type")] integerValue]) {
        NSBezierPath *bandResponse = [NSBezierPath bezierPath];
        for (int i = 0; i <= 240; ++i) {
            double hz = 20*pow(fmin(40000, self.rate/2)/20, i/240.0);
            NSPoint point = NSMakePoint([self xAt:hz], [self yAt:driverEQMagnitudeDB(filters[self.band], hz, self.rate)]);
            if (i) [bandResponse lineToPoint:point]; else [bandResponse moveToPoint:point];
        }
        CGFloat dash[] = {3, 4};
        [bandResponse setLineDash:dash count:2 phase:0];
        [panelColor(PaletteSecondary) setStroke];
        [bandResponse stroke];
    }
    for (unsigned channel = 1; channel <= (split ? 2U : 1U); ++channel) {
        NSBezierPath *response = [NSBezierPath bezierPath];
        for (int i = 0; i <= 480; ++i) {
            double hz = 20*pow(fmin(40000, self.rate/2)/20, i/480.0), db[2];
            driverEQResponse(filters, DSDACFilterCount, hz, self.rate, db);
            NSPoint point = NSMakePoint([self xAt:hz], [self yAt:db[channel-1]]);
            if (i) [response lineToPoint:point]; else [response moveToPoint:point];
        }
        [panelColor(channel == 1 ? PaletteLeftCurve : PaletteRightCurve) setStroke];
        response.lineWidth = 1.6;
        [response stroke];
    }
    [NSGraphicsContext restoreGraphicsState];
    for (NSInteger offset = 1; offset <= DSDACFilterCount; ++offset) {
        NSInteger i = (self.band + offset) % DSDACFilterCount;
        NSPoint point = [self position:i];
        BOOL active = [self.settings[eqBandKey(i, @"Type")] integerValue] != 0;
        NSBezierPath *node = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(point.x-9, point.y-9, 18, 18)];
        [panelColor(i == self.band || active ? PaletteForeground : PaletteMuted) setFill];
        [node fill];
        [panelColor(i == self.band ? PaletteLeftCurve : PaletteBorder) setStroke];
        node.lineWidth = i == self.band ? 2 : 1;
        [node stroke];
        NSDictionary *number = @{NSFontAttributeName:panelFont(9, NSFontWeightSemibold),
            NSForegroundColorAttributeName:panelColor(i == self.band || active ? PaletteBackground : PaletteSecondary)};
        NSString *label = [NSString stringWithFormat:@"%ld", (long)i+1];
        [label drawAtPoint:NSMakePoint(point.x-[label sizeWithAttributes:number].width/2, point.y-6) withAttributes:number];
    }
}
- (void)mouseDown:(NSEvent *)event {
    _draggedBand = -1;
    NSPoint click = [self convertPoint:event.locationInWindow fromView:nil];
    double distance = 13;
    for (NSInteger i = 0; i < DSDACFilterCount; ++i) {
        NSPoint node = [self position:i];
        double d = hypot(node.x-click.x, node.y-click.y);
        if (d < distance || (d == distance && i == self.band)) {
            distance = d;
            _draggedBand = i;
        }
    }
    if (_draggedBand < 0 || !self.begin()) { _draggedBand = -1; return; }
    self.band = _draggedBand;
    self.needsDisplay = YES;
}
- (void)mouseDragged:(NSEvent *)event {
    if (_draggedBand < 0) return;
    NSPoint point = [self convertPoint:event.locationInWindow fromView:nil];
    NSRect plot = self.plot;
    double x = fmin(1, fmax(0, (point.x-NSMinX(plot))/NSWidth(plot)));
    double gain = fmin(18, fmax(-18, 54*(point.y-NSMinY(plot))/NSHeight(plot)-36));
    // Not past where the filter can be at this rate (driverEQFilter holds it
    // at 0.475 of the rate): the node would leave the curve's peak behind.
    double highest = self.rate > 0 ? fmin(40000, floor(self.rate*.475)) : 40000;
    self.move(_draggedBand, fmin(highest, round(20*pow(2000,x))), round(gain*10)/10);
}
- (void)mouseUp:(NSEvent *)event {
    (void)event;
    NSInteger band = _draggedBand;
    _draggedBand = -1;
    if (band >= 0) self.finish(band);
}
@end
