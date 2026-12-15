#import <AppKit/AppKit.h>
#import <CoreText/CoreText.h>
#import "driver-settings.h"
#import "driver-dsp.h"
#include <math.h>

static AudioObjectID driverObject(void) {
    CFStringRef bundle = CFSTR("local.dsdac100.driver");
    AudioObjectID object = kAudioObjectUnknown;
    AudioObjectPropertyAddress address = {kAudioHardwarePropertyTranslateBundleIDToPlugIn,
        kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    UInt32 size = sizeof object;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, sizeof bundle, &bundle, &size, &object) ||
        size != sizeof object) return kAudioObjectUnknown;
    return object;
}

static NSDictionary *readProperty(AudioObjectID object, AudioObjectPropertySelector selector) {
    if (object == kAudioObjectUnknown) return nil;
    AudioObjectPropertyAddress address = {selector, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    CFPropertyListRef value = NULL;
    UInt32 size = sizeof value;
    if (AudioObjectGetPropertyData(object, &address, 0, NULL, &size, &value) || !value) return nil;
    id result = CFBridgingRelease(value);
    if (size != sizeof value) return nil;   // not a property list reference
    return [result isKindOfClass:NSDictionary.class] ? result : nil;
}

static void registerPanelFonts(void) {
    NSURL *font = [NSBundle.mainBundle URLForResource:@"NotoSansJP" withExtension:@"ttf" subdirectory:@"NotoSansJP"];
    if (font) CTFontManagerRegisterFontsForURL((__bridge CFURLRef)font, kCTFontManagerScopeProcess, NULL);
}

static NSFont *panelFont(CGFloat size, NSFontWeight weight) {
    NSString *name = weight >= NSFontWeightSemibold ? @"NotoSansJP-Thin_SemiBold" :
        weight >= NSFontWeightMedium ? @"NotoSansJP-Thin_Medium" : @"NotoSansJP-Thin_Regular";
    return [NSFont fontWithName:name size:size] ?: [NSFont systemFontOfSize:size weight:weight];
}

// Semantic zinc palette shared by the workspace and its controls.
static NSColor *panelColor(unsigned rgb) {
    return [NSColor colorWithSRGBRed:((rgb >> 16) & 255)/255.0
                               green:((rgb >> 8) & 255)/255.0 blue:(rgb & 255)/255.0 alpha:1];
}
static const unsigned background = 0x09090b, surface = 0x111113, muted = 0x252528,
    border = 0x3f3f46, foreground = 0xf4f4f5, secondary = 0xa1a1aa, destructive = 0xfca5a5;

static void surfaceStyle(NSView *view, unsigned fill, CGFloat radius, unsigned outline) {
    view.wantsLayer = YES;
    view.layer.backgroundColor = panelColor(fill).CGColor;
    view.layer.cornerRadius = radius;
    view.layer.borderWidth = outline ? 1 : 0;
    view.layer.borderColor = outline ? panelColor(outline).CGColor : NULL;
}

static NSImage *heroIcon(NSString *name, CGFloat size) {
    NSURL *url = [NSBundle.mainBundle URLForResource:name withExtension:@"pdf" subdirectory:@"Heroicons"];
    NSImage *icon = url ? [[NSImage alloc] initWithContentsOfURL:url] : nil;
    icon.size = NSMakeSize(size, size);
    icon.template = YES;
    return icon;
}

@interface PanelButton : NSButton
@property NSDictionary *setting;
@property NSInteger step;
@property(nonatomic) BOOL selected;
@property BOOL ghost;
@property BOOL hovered;
@property BOOL tracksHover;
@property NSTrackingArea *hoverArea;
@end

@implementation PanelButton
- (void)drawRect:(NSRect)dirtyRect {
    NSRect shape = NSInsetRect(self.bounds, .5, .5);
    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:shape xRadius:5 yRadius:5];
    if (!self.ghost || self.hovered || self.highlighted) {
        unsigned fill = self.selected ? background : (self.highlighted ? border : muted);
        [panelColor(fill) setFill];
        [path fill];
    }
    if (self.selected) {
        [panelColor(border) setStroke];
        [path stroke];
    }
    [super drawRect:dirtyRect];
}
- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (self.hoverArea) [self removeTrackingArea:self.hoverArea];
    if (!self.ghost && !self.tracksHover) return;
    self.hoverArea = [[NSTrackingArea alloc] initWithRect:NSZeroRect
        options:NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect
        owner:self userInfo:nil];
    [self addTrackingArea:self.hoverArea];
}
- (void)mouseEntered:(NSEvent *)event {
    (void)event;
    self.hovered = YES;
    self.contentTintColor = panelColor(foreground);
    self.needsDisplay = YES;
}
- (void)mouseExited:(NSEvent *)event {
    (void)event;
    self.hovered = NO;
    self.contentTintColor = panelColor(secondary);
    self.needsDisplay = YES;
}
- (void)setSelected:(BOOL)selected {
    _selected = selected;
    self.state = selected ? NSControlStateValueOn : NSControlStateValueOff;
    self.needsDisplay = YES;
}
- (NSRect)focusRingMaskBounds { return self.bounds; }
- (void)drawFocusRingMask {
    [[NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:5 yRadius:5] fill];
}
@end

static PanelButton *panelButton(NSString *title, id target, SEL action) {
    PanelButton *button = [[PanelButton alloc] initWithFrame:NSZeroRect];
    button.title = title;
    button.target = target;
    button.action = action;
    button.bordered = NO;
    button.font = panelFont(12, NSFontWeightMedium);
    button.alignment = NSTextAlignmentCenter;
    return button;
}

static PanelButton *panelIconButton(NSString *icon, NSString *fallback, id target, SEL action) {
    NSImage *image = heroIcon(icon, 16);
    PanelButton *button = panelButton(image ? @"" : fallback, target, action);
    if (image) {
        button.image = image;
        button.imagePosition = NSImageOnly;
    }
    button.contentTintColor = panelColor(foreground);
    [button.heightAnchor constraintEqualToConstant:32].active = YES;
    return button;
}

@interface PanelSegmentButton : PanelButton
@end

@implementation PanelSegmentButton
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    if (self.selected || self.highlighted) {
        [panelColor(self.highlighted ? border : muted) setFill];
        NSRectFill(self.bounds);
    }
    if (self.tag != 0) {
        [panelColor(muted) setFill];
        NSRectFill(NSMakeRect(NSMinX(self.bounds),NSMinY(self.bounds),1,NSHeight(self.bounds)));
    }
    if (self.window.isKeyWindow && self.window.firstResponder == self) {
        [panelColor(secondary) setStroke];
        [[NSBezierPath bezierPathWithRect:NSInsetRect(self.bounds,2,2)] stroke];
    }
    NSDictionary *style = @{
        NSFontAttributeName:self.font,
        NSForegroundColorAttributeName:panelColor(self.selected || self.hovered ? foreground : secondary)
    };
    NSSize text = [self.title sizeWithAttributes:style];
    [self.title drawAtPoint:NSMakePoint(NSMidX(self.bounds)-text.width/2,
        NSMidY(self.bounds)-text.height/2) withAttributes:style];
}
- (BOOL)becomeFirstResponder {
    BOOL result = [super becomeFirstResponder];
    self.needsDisplay = YES;
    return result;
}
- (BOOL)resignFirstResponder {
    BOOL result = [super resignFirstResponder];
    self.needsDisplay = YES;
    return result;
}
- (void)keyDown:(NSEvent *)event {
    NSString *characters = event.charactersIgnoringModifiers;
    unichar key = characters.length ? [characters characterAtIndex:0] : 0;
    NSArray<PanelButton *> *buttons = [(NSStackView *)self.superview arrangedSubviews];
    NSInteger count = buttons.count;
    NSInteger next = self.tag;
    switch (key) {
        case NSLeftArrowFunctionKey: next = (next + count - 1) % count; break;
        case NSRightArrowFunctionKey: next = (next + 1) % count; break;
        case NSHomeFunctionKey: next = 0; break;
        case NSEndFunctionKey: next = count - 1; break;
        default: [super keyDown:event]; return;
    }
    PanelButton *button = buttons[next];
    [self.window makeFirstResponder:button];
    [button performClick:nil];
}
@end

@interface PanelSegments : NSControl
@property(nonatomic) NSInteger selectedSegment;
@property NSArray<PanelButton *> *buttons;
@property NSStackView *stack;
- (instancetype)initWithLabels:(NSArray<NSString *> *)labels;
@end

@implementation PanelSegments
- (instancetype)initWithLabels:(NSArray<NSString *> *)labels {
    self = [super initWithFrame:NSZeroRect];
    if (!self) return nil;
    NSMutableArray<PanelButton *> *buttons = [NSMutableArray array];
    NSFont *font = panelFont(12, NSFontWeightMedium);
    CGFloat width = 50;
    for (NSString *label in labels)
        width = MAX(width,ceil([label sizeWithAttributes:@{NSFontAttributeName:font}].width)+24);
    for (NSString *label in labels) {
        PanelSegmentButton *button = [[PanelSegmentButton alloc] initWithFrame:NSZeroRect];
        button.title = label;
        button.font = font;
        button.target = self;
        button.action = @selector(selectButton:);
        button.bordered = NO;
        button.tracksHover = YES;
        button.focusRingType = NSFocusRingTypeNone;
        [button setButtonType:NSButtonTypeToggle];
        [button.heightAnchor constraintEqualToConstant:28].active = YES;
        button.tag = buttons.count;
        [button.widthAnchor constraintEqualToConstant:width].active = YES;
        [buttons addObject:button];
    }
    self.buttons = buttons;
    self.stack = [NSStackView stackViewWithViews:buttons];
    self.stack.spacing = 0;
    self.stack.edgeInsets = NSEdgeInsetsMake(1,1,1,1);
    self.stack.translatesAutoresizingMaskIntoConstraints = NO;
    surfaceStyle(self, surface, 4, muted);
    self.layer.masksToBounds = YES;
    [self addSubview:self.stack];
    [NSLayoutConstraint activateConstraints:@[
        [self.stack.topAnchor constraintEqualToAnchor:self.topAnchor],
        [self.stack.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
        [self.stack.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [self.stack.trailingAnchor constraintEqualToAnchor:self.trailingAnchor]
    ]];
    self.selectedSegment = 0;
    return self;
}
- (NSSize)intrinsicContentSize { return self.stack.fittingSize; }
- (void)setSelectedSegment:(NSInteger)selectedSegment {
    _selectedSegment = selectedSegment;
    for (PanelButton *button in self.buttons) button.selected = button.tag == selectedSegment;
}
- (void)selectButton:(PanelButton *)sender {
    self.selectedSegment = sender.tag;
    [self sendAction:self.action to:self.target];
}
@end

@interface PanelSelect : NSPopUpButton
@end

@implementation PanelSelect
- (NSSize)intrinsicContentSize {
    CGFloat width = 85;
    NSDictionary *style = @{NSFontAttributeName:self.font ?: panelFont(13, NSFontWeightMedium)};
    for (NSMenuItem *item in self.itemArray)
        width = MAX(width, ceil([item.title sizeWithAttributes:style].width)+38);
    return NSMakeSize(width, 28);
}
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSRect frame = NSInsetRect(self.bounds, .5, .5);
    NSBezierPath *well = [NSBezierPath bezierPathWithRoundedRect:frame xRadius:6 yRadius:6];
    [panelColor(self.highlighted ? muted : surface) setFill];
    [well fill];
    BOOL focused = self.window.isKeyWindow && self.window.firstResponder == self;
    [panelColor(focused ? secondary : border) setStroke];
    [well stroke];
    NSDictionary *style = @{NSFontAttributeName:self.font ?: panelFont(13, NSFontWeightMedium),
                             NSForegroundColorAttributeName:panelColor(foreground)};
    NSString *title = self.titleOfSelectedItem ?: @"";
    [title drawAtPoint:NSMakePoint(NSMinX(frame)+9, NSMidY(frame)-[title sizeWithAttributes:style].height/2)
        withAttributes:style];
    static NSImage *chevron;
    if (!chevron) {
        NSImage *source = heroIcon(@"chevron-down", 13);
        chevron = [NSImage imageWithSize:NSMakeSize(13, 13) flipped:NO drawingHandler:^BOOL(NSRect rect) {
            [source drawInRect:rect];
            [panelColor(secondary) setFill];
            NSRectFillUsingOperation(rect, NSCompositingOperationSourceIn);
            return YES;
        }];
    }
    [chevron drawInRect:NSMakeRect(NSMaxX(frame)-22, NSMidY(frame)-6.5, 13, 13)
              fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];
}
- (BOOL)becomeFirstResponder {
    BOOL result = [super becomeFirstResponder];
    self.needsDisplay = YES;
    return result;
}
- (BOOL)resignFirstResponder {
    BOOL result = [super resignFirstResponder];
    self.needsDisplay = YES;
    return result;
}
@end

@interface PanelSwitch : NSButton
@end
@implementation PanelSwitch
- (NSSize)intrinsicContentSize { return NSMakeSize(36, 24); }
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    BOOL on = self.state == NSControlStateValueOn;
    NSRect track = NSMakeRect(0, NSMidY(self.bounds)-10, 36, 20);
    NSBezierPath *trackPath = [NSBezierPath bezierPathWithRoundedRect:track xRadius:10 yRadius:10];
    [panelColor(on ? foreground : muted) setFill];
    [trackPath fill];
    if (!on) {
        [panelColor(border) setStroke];
        trackPath.lineWidth = 1;
        [trackPath stroke];
    }
    NSRect thumb = NSMakeRect(on ? 18 : 2, NSMidY(track)-8, 16, 16);
    [panelColor(on ? background : foreground) setFill];
    [[NSBezierPath bezierPathWithOvalInRect:thumb] fill];
}
- (void)setState:(NSControlStateValue)state {
    [super setState:state];
    self.needsDisplay = YES;
}
- (NSRect)focusRingMaskBounds { return self.bounds; }
- (void)drawFocusRingMask {
    [[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, 0, 2) xRadius:10 yRadius:10] fill];
}
@end

@interface SettingSliderCell : NSSliderCell
@end
@implementation SettingSliderCell
- (void)drawBarInside:(NSRect)rect flipped:(BOOL)flipped {
    (void)flipped;
    NSRect track = NSMakeRect(NSMinX(rect), NSMidY(rect)-2, NSWidth(rect), 4);
    [panelColor(border) setFill];
    [[NSBezierPath bezierPathWithRoundedRect:track xRadius:2 yRadius:2] fill];
    track.size.width = MAX(0, MIN(NSWidth(rect), NSMidX([self knobRectFlipped:flipped])-NSMinX(rect)));
    [panelColor(secondary) setFill];
    [[NSBezierPath bezierPathWithRoundedRect:track xRadius:2 yRadius:2] fill];
}
- (void)drawKnob:(NSRect)rect {
    NSRect thumb = NSMakeRect(NSMidX(rect)-6, NSMidY(rect)-6, 12, 12);
    [panelColor(foreground) setFill];
    [[NSBezierPath bezierPathWithOvalInRect:thumb] fill];
}
@end

@interface SettingSlider : NSSlider
@property NSTextField *field;
@property BOOL logarithmic;
@property double lower;
@property double upper;
@property double quantum;
@end
@implementation SettingSlider
- (void)syncFromField {
    double value = self.field.doubleValue;
    if (!isfinite(value)) return;
    value = fmax(self.lower, fmin(value, self.upper));
    self.doubleValue = self.logarithmic ? log(value/self.lower)/log(self.upper/self.lower) : value;
}
- (void)syncToField {
    double value = self.logarithmic ? self.lower*pow(self.upper/self.lower, self.doubleValue) : self.doubleValue;
    value = fmax(self.lower, fmin(self.upper, round(value/self.quantum)*self.quantum));
    int decimals = self.quantum < .1 ? 2 : self.quantum < 1 ? 1 : 0;
    self.field.stringValue = [NSString stringWithFormat:@"%.*f", decimals, value];
}
@end

static NSTextField *textLabel(NSString *value, CGFloat size, NSFontWeight weight) {
    NSTextField *label = [NSTextField wrappingLabelWithString:value];
    label.font = panelFont(size, weight);
    label.textColor = panelColor(foreground);
    return label;
}

@interface CoefficientEditor : NSTextView
@end

@implementation CoefficientEditor
- (void)insertTab:(id)sender { [self.window selectNextKeyView:sender]; }
- (void)insertBacktab:(id)sender { [self.window selectPreviousKeyView:sender]; }
@end

@interface SettingsRows : NSStackView
@end

@implementation SettingsRows
- (BOOL)isFlipped { return YES; }
@end

static NSString *const equalizerGroup = @"イコライザー";
static NSString *bandKey(NSInteger band, NSString *parameter) {
    return [NSString stringWithFormat:@"EQ%ld%@", (long)band + 1, parameter];
}

static NSDictionary *settingsWithUpdatedEQDefaults(NSDictionary *settings, NSArray<NSDictionary *> *schema) {
    // Move the previous factory layout only if all 25 EQ settings still match it.
    for (NSInteger band = 0; band < DSDACFilterCount; ++band) {
        if (![settings[bandKey(band, @"Type")] isEqual:@0] ||
            ![settings[bandKey(band, @"Channel")] isEqual:@0] ||
            ![settings[bandKey(band, @"Hz")] isEqual:@1000] ||
            ![settings[bandKey(band, @"Gain")] isEqual:@0] ||
            ![settings[bandKey(band, @"Q")] isEqual:@0.707]) return settings;
    }
    NSDictionary *defaults = DSDACSanitizeSettings(nil, schema);
    NSMutableDictionary *updated = [settings mutableCopy];
    for (NSInteger band = 0; band < DSDACFilterCount; ++band) {
        NSString *key = bandKey(band, @"Hz");
        updated[key] = defaults[key];
    }
    return updated;
}

static BOOL gainFilter(NSInteger type) {
    return type >= DSDACFilterPeak && type <= DSDACFilterHighShelf;
}

@interface EQResponseView : NSView
@property NSDictionary *settings;
@property double rate;
@property NSInteger band;
@property (copy) BOOL (^begin)(void);
@property (copy) void (^move)(NSInteger band, double frequency, double gain);
@property (copy) void (^finish)(NSInteger band);
@end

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
    double frequency = [self.settings[bandKey(band, @"Hz")] doubleValue];
    NSInteger type = [self.settings[bandKey(band, @"Type")] integerValue];
    double gain = gainFilter(type) ? [self.settings[bandKey(band, @"Gain")] doubleValue] : 0;
    return NSMakePoint([self xAt:MAX(20, frequency)], [self yAt:gain]);
}
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    [panelColor(background) setFill];
    NSRectFill(self.bounds);
    NSRect plot = self.plot;
    NSDictionary *axis = @{NSFontAttributeName:panelFont(9, NSFontWeightMedium),
                           NSForegroundColorAttributeName:panelColor(secondary)};
    double frequencies[] = {20, 50, 100, 200, 500, 1000, 2000, 5000, 10000, 20000, 40000};
    for (unsigned i = 0; i < sizeof frequencies/sizeof *frequencies; ++i) {
        double hz = frequencies[i], x = [self xAt:hz];
        [panelColor(muted) setStroke];
        [NSBezierPath strokeLineFromPoint:NSMakePoint(x, NSMinY(plot)) toPoint:NSMakePoint(x, NSMaxY(plot))];
        NSString *label = hz >= 1000 ? [NSString stringWithFormat:@"%.0fk", hz/1000] : [NSString stringWithFormat:@"%.0f", hz];
        [label drawAtPoint:NSMakePoint(x-[label sizeWithAttributes:axis].width/2, 9) withAttributes:axis];
    }
    for (NSInteger db = -36; db <= 18; db += 9) {
        double y = [self yAt:db];
        [panelColor(db == 0 ? border : muted) setStroke];
        [NSBezierPath strokeLineFromPoint:NSMakePoint(NSMinX(plot), y) toPoint:NSMakePoint(NSMaxX(plot), y)];
        NSString *label = db ? [NSString stringWithFormat:@"%+ld", (long)db] : @"0 dB";
        [label drawAtPoint:NSMakePoint(34-[label sizeWithAttributes:axis].width, y-6) withAttributes:axis];
    }
    [NSGraphicsContext saveGraphicsState];
    NSRectClip(plot);
    double limit = [self xAt:fmin(40000, self.rate/2)];
    if (limit < NSMaxX(plot)) {
        [[panelColor(muted) colorWithAlphaComponent:.55] setFill];
        NSRectFill(NSMakeRect(limit, NSMinY(plot), NSMaxX(plot)-limit, NSHeight(plot)));
    }
    NSPoint selection = [self position:self.band];
    [panelColor(border) setStroke];
    [NSBezierPath strokeLineFromPoint:NSMakePoint(selection.x, NSMinY(plot))
                             toPoint:NSMakePoint(selection.x, NSMaxY(plot))];
    DriverBiquad filters[DSDACFilterCount];
    BOOL split = NO;
    for (NSInteger i = 0; i < DSDACFilterCount; ++i) {
        unsigned type = [self.settings[bandKey(i, @"Type")] unsignedIntValue];
        unsigned channel = [self.settings[bandKey(i, @"Channel")] unsignedIntValue];
        filters[i] = driverEQFilter(type, channel, [self.settings[bandKey(i, @"Hz")] doubleValue],
            [self.settings[bandKey(i, @"Gain")] doubleValue], [self.settings[bandKey(i, @"Q")] doubleValue], self.rate);
        split |= type && channel;
    }
    if ([self.settings[bandKey(self.band, @"Type")] integerValue]) {
        NSBezierPath *bandResponse = [NSBezierPath bezierPath];
        for (int i = 0; i <= 240; ++i) {
            double hz = 20*pow(fmin(40000, self.rate/2)/20, i/240.0);
            NSPoint point = NSMakePoint([self xAt:hz], [self yAt:driverEQMagnitudeDB(filters[self.band], hz, self.rate)]);
            if (i) [bandResponse lineToPoint:point]; else [bandResponse moveToPoint:point];
        }
        CGFloat dash[] = {3, 4};
        [bandResponse setLineDash:dash count:2 phase:0];
        [panelColor(secondary) setStroke];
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
        [panelColor(channel == 1 ? 0x7dd3fc : 0xfbbf83) setStroke];
        response.lineWidth = 1.6;
        [response stroke];
    }
    [NSGraphicsContext restoreGraphicsState];
    for (NSInteger offset = 1; offset <= DSDACFilterCount; ++offset) {
        NSInteger i = (self.band + offset) % DSDACFilterCount;
        NSPoint point = [self position:i];
        BOOL active = [self.settings[bandKey(i, @"Type")] integerValue] != 0;
        NSBezierPath *node = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(point.x-9, point.y-9, 18, 18)];
        [panelColor(i == self.band || active ? foreground : muted) setFill];
        [node fill];
        [panelColor(i == self.band ? 0x7dd3fc : border) setStroke];
        node.lineWidth = i == self.band ? 2 : 1;
        [node stroke];
        NSDictionary *number = @{NSFontAttributeName:panelFont(9, NSFontWeightSemibold),
            NSForegroundColorAttributeName:panelColor(i == self.band || active ? background : secondary)};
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
    self.move(_draggedBand, round(20*pow(2000,x)), round(gain*10)/10);
}
- (void)mouseUp:(NSEvent *)event {
    (void)event;
    NSInteger band = _draggedBand;
    _draggedBand = -1;
    if (band >= 0) self.finish(band);
}
@end

@interface Panel : NSObject <NSApplicationDelegate, NSSearchFieldDelegate, NSTextFieldDelegate, NSTextViewDelegate>
@property NSWindow *window;
@property NSStackView *rows;
@property NSScrollView *scroll;
@property NSSearchField *search;
@property NSTextField *heading;
@property NSTextField *summary;
@property NSButton *applyButton;
@property NSMenu *presetMenu;
@property NSArray<NSString *> *groups;
@property NSMutableArray<NSButton *> *navigation;
@property NSString *group;
@property NSInteger equalizerBand;
@property EQResponseView *equalizerGraph;
@property NSTextField *equalizerReadout;
@property PanelSegments *equalizerTabs;
@property double halRate;
@property NSString *query;
@property NSTextField *status;
@property NSTextField *diagnostics;
@property NSArray<NSDictionary *> *schema;
@property NSMutableDictionary *draft;
@property NSMutableDictionary<NSString *, NSView *> *controls;
@property NSMapTable<NSTextField *, SettingSlider *> *sliders;
@end

@implementation Panel
- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    (void)notification;
    registerPanelFonts();
    self.schema = DSDACSettingsSchema(NSBundle.mainBundle);
    self.draft = [DSDACSanitizeSettings(nil, self.schema) mutableCopy];
    self.controls = [NSMutableDictionary dictionary];
    self.sliders = [NSMapTable strongToStrongObjectsMapTable];
    NSMutableOrderedSet<NSString *> *groups = [NSMutableOrderedSet orderedSet];
    for (NSDictionary *item in self.schema) {
        NSString *group = item[@"group"];
        [groups addObject:[group hasPrefix:@"EQ バンド"] ? equalizerGroup : group];
    }
    self.groups = groups.array;
    self.group = self.groups.firstObject;
    self.query = @"";
    self.navigation = [NSMutableArray array];
    self.window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 970, 730)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable |
                  NSWindowStyleMaskResizable backing:NSBackingStoreBuffered defer:NO];
    self.window.title = @"DS-DAC-100設定パネル";
    self.window.minSize = NSMakeSize(750, 540);
    self.window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    self.window.frameAutosaveName = @"DSDACSettingsWorkspace";
    NSView *content = self.window.contentView;
    surfaceStyle(content, background, 0, 0);

    NSStackView *sidebar = [self stackWithSpacing:3];
    surfaceStyle(sidebar, surface, 0, 0);
    sidebar.edgeInsets = NSEdgeInsetsMake(16, 14, 16, 14);
    self.search = [[NSSearchField alloc] initWithFrame:NSZeroRect];
    self.search.font = panelFont(13, NSFontWeightMedium);
    NSSearchFieldCell *searchCell = (NSSearchFieldCell *)self.search.cell;
    NSImage *searchIcon = heroIcon(@"magnifying-glass", 15);
    NSImage *clearIcon = heroIcon(@"x-mark", 13);
    if (searchIcon) searchCell.searchButtonCell.image = searchIcon;
    if (clearIcon) searchCell.cancelButtonCell.image = clearIcon;
    self.search.placeholderString = @"設定を検索";
    self.search.delegate = self;
    self.search.sendsSearchStringImmediately = YES;
    self.search.target = self;
    self.search.action = @selector(searchChanged:);
    if (@available(macOS 11.0, *)) self.search.controlSize = NSControlSizeLarge;
    self.search.toolTip = @"⌘F で検索";
    [sidebar addArrangedSubview:self.search];
    [self.search.widthAnchor constraintEqualToConstant:180].active = YES;
    [sidebar setCustomSpacing:14 afterView:self.search];
    for (NSString *group in self.groups) {
        NSButton *button = [NSButton buttonWithTitle:group target:self action:@selector(changeSection:)];
        [button setButtonType:NSButtonTypePushOnPushOff];
        button.bordered = NO;
        button.wantsLayer = YES;
        button.layer.cornerRadius = 4;
        button.alignment = NSTextAlignmentLeft;
        button.font = panelFont(12, NSFontWeightMedium);
        NSMutableParagraphStyle *indent = [NSMutableParagraphStyle new];
        indent.firstLineHeadIndent = 9;
        button.attributedTitle = [[NSAttributedString alloc] initWithString:group attributes:@{
            NSFontAttributeName:button.font, NSParagraphStyleAttributeName:indent
        }];
        [sidebar addArrangedSubview:button];
        [button.widthAnchor constraintEqualToAnchor:self.search.widthAnchor].active = YES;
        [button.heightAnchor constraintEqualToConstant:28].active = YES;
        [self.navigation addObject:button];
        if ([group isEqual:@"補正FIR"] || [group isEqual:equalizerGroup] || [group isEqual:@"USB転送・復帰"])
            [sidebar setCustomSpacing:10 afterView:button];
    }
    NSScrollView *navigationScroll = [NSScrollView new];
    navigationScroll.documentView = sidebar;
    navigationScroll.hasVerticalScroller = YES;
    navigationScroll.autohidesScrollers = YES;
    navigationScroll.backgroundColor = panelColor(surface);
    navigationScroll.translatesAutoresizingMaskIntoConstraints = NO;
    [sidebar.topAnchor constraintEqualToAnchor:navigationScroll.contentView.topAnchor].active = YES;
    [sidebar.leadingAnchor constraintEqualToAnchor:navigationScroll.contentView.leadingAnchor].active = YES;
    [sidebar.widthAnchor constraintEqualToConstant:208].active = YES;

    NSView *layout = [NSView new];
    layout.translatesAutoresizingMaskIntoConstraints = NO;
    NSStackView *header = [self stackWithSpacing:5];
    NSStackView *footer = [self stackWithSpacing:7];
    self.heading = textLabel(@"", 24, NSFontWeightSemibold);
    self.summary = textLabel(@"", 11, NSFontWeightMedium);
    self.summary.textColor = panelColor(secondary);
    [header addArrangedSubview:self.heading];
    [header addArrangedSubview:self.summary];
    self.scroll = [NSScrollView new];
    self.scroll.translatesAutoresizingMaskIntoConstraints = NO;
    self.scroll.hasVerticalScroller = YES;
    self.scroll.autohidesScrollers = YES;
    self.scroll.borderType = NSNoBorder;
    self.scroll.backgroundColor = panelColor(surface);
    surfaceStyle(self.scroll, surface, 8, muted);
    self.scroll.layer.masksToBounds = YES;
    [layout addSubview:header];
    [layout addSubview:self.scroll];
    [layout addSubview:footer];
    [NSLayoutConstraint activateConstraints:@[
        [header.topAnchor constraintEqualToAnchor:layout.topAnchor constant:19],
        [header.leadingAnchor constraintEqualToAnchor:layout.leadingAnchor constant:22],
        [self.scroll.topAnchor constraintEqualToAnchor:header.bottomAnchor constant:11],
        [self.scroll.leadingAnchor constraintEqualToAnchor:header.leadingAnchor],
        [self.scroll.trailingAnchor constraintEqualToAnchor:layout.trailingAnchor constant:-22],
        [self.scroll.bottomAnchor constraintEqualToAnchor:footer.topAnchor constant:-10],
        [footer.leadingAnchor constraintEqualToAnchor:self.scroll.leadingAnchor],
        [footer.trailingAnchor constraintEqualToAnchor:self.scroll.trailingAnchor],
        [footer.bottomAnchor constraintEqualToAnchor:layout.bottomAnchor constant:-14]
    ]];
    self.diagnostics = textLabel(@"", 11, NSFontWeightMedium);
    self.diagnostics.textColor = panelColor(secondary);
    self.status = textLabel(@"", 11, NSFontWeightMedium);
    for (NSTextField *line in @[self.diagnostics, self.status]) {
        [footer addArrangedSubview:line];
        [line.widthAnchor constraintEqualToAnchor:self.scroll.widthAnchor].active = YES;
    }
    PanelButton *presets = panelButton(@"設定ファイルと復元", self, @selector(openPresetMenu:));
    presets.image = heroIcon(@"chevron-down", 13);
    presets.imagePosition = NSImageTrailing;
    presets.accessibilityLabel = @"設定ファイルと復元";
    [presets.heightAnchor constraintEqualToConstant:32].active = YES;
    [presets.widthAnchor constraintEqualToConstant:148].active = YES;
    self.presetMenu = [NSMenu new];
    NSArray *commands = @[@"開く…", @"保存…", @"ドライバから再読み込み", @"初期値に戻す"];
    SEL selectors[] = {@selector(importSettings:), @selector(exportSettings:),
                       @selector(loadDriver:), @selector(reset:)};
    for (NSUInteger i = 0; i < commands.count; ++i) {
        NSMenuItem *item = [self.presetMenu addItemWithTitle:commands[i] action:selectors[i] keyEquivalent:@""];
        item.target = self;
    }
    self.applyButton = [NSButton buttonWithTitle:@"次回再生に適用" target:self action:@selector(apply:)];
    self.applyButton.bordered = NO;
    surfaceStyle(self.applyButton, foreground, 6, 0);
    NSMutableParagraphStyle *center = [NSMutableParagraphStyle new];
    center.alignment = NSTextAlignmentCenter;
    self.applyButton.attributedTitle = [[NSAttributedString alloc] initWithString:self.applyButton.title
        attributes:@{NSFontAttributeName:panelFont(13, NSFontWeightSemibold),
                     NSForegroundColorAttributeName:panelColor(background), NSParagraphStyleAttributeName:center}];
    [self.applyButton.widthAnchor constraintEqualToConstant:132].active = YES;
    [self.applyButton.heightAnchor constraintEqualToConstant:32].active = YES;
    self.applyButton.toolTip = @"⌘Return";
    self.applyButton.keyEquivalent = @"\r";
    self.applyButton.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    NSView *spacer = [NSView new];
    NSStackView *actions = [NSStackView stackViewWithViews:@[presets, spacer, self.applyButton]];
    actions.distribution = NSStackViewDistributionFill;
    [spacer setContentHuggingPriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    [footer addArrangedSubview:actions];
    [actions.widthAnchor constraintEqualToAnchor:self.scroll.widthAnchor].active = YES;

    NSBox *divider = [NSBox new];
    divider.boxType = NSBoxSeparator;
    divider.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:navigationScroll];
    [content addSubview:divider];
    [content addSubview:layout];
    [NSLayoutConstraint activateConstraints:@[
        [navigationScroll.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
        [navigationScroll.topAnchor constraintEqualToAnchor:content.topAnchor],
        [navigationScroll.bottomAnchor constraintEqualToAnchor:content.bottomAnchor],
        [navigationScroll.widthAnchor constraintEqualToConstant:208],
        [divider.leadingAnchor constraintEqualToAnchor:navigationScroll.trailingAnchor],
        [divider.widthAnchor constraintEqualToConstant:1],
        [divider.topAnchor constraintEqualToAnchor:content.topAnchor],
        [divider.bottomAnchor constraintEqualToAnchor:content.bottomAnchor],
        [layout.leadingAnchor constraintEqualToAnchor:divider.trailingAnchor],
        [layout.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],
        [layout.topAnchor constraintEqualToAnchor:content.topAnchor],
        [layout.bottomAnchor constraintEqualToAnchor:content.bottomAnchor]
    ]];
    NSMenu *menu = [NSMenu new];
    NSMenuItem *app = [NSMenuItem new], *edit = [NSMenuItem new];
    [menu addItem:app];
    [menu addItem:edit];
    app.submenu = [[NSMenu alloc] initWithTitle:@"DS-DAC-100"];
    [app.submenu addItemWithTitle:@"終了" action:@selector(terminate:) keyEquivalent:@"q"];
    edit.submenu = [[NSMenu alloc] initWithTitle:@"編集"];
    [edit.submenu addItemWithTitle:@"カット" action:@selector(cut:) keyEquivalent:@"x"];
    [edit.submenu addItemWithTitle:@"コピー" action:@selector(copy:) keyEquivalent:@"c"];
    [edit.submenu addItemWithTitle:@"ペースト" action:@selector(paste:) keyEquivalent:@"v"];
    [edit.submenu addItemWithTitle:@"すべてを選択" action:@selector(selectAll:) keyEquivalent:@"a"];
    NSMenuItem *find = [edit.submenu addItemWithTitle:@"設定を検索" action:@selector(focusSearch:) keyEquivalent:@"f"];
    find.target = self;
    NSApp.mainMenu = menu;
    [self loadDriver:nil];
    [self refresh:nil];
    [NSTimer scheduledTimerWithTimeInterval:1 target:self selector:@selector(refresh:) userInfo:nil repeats:YES];
    if (![self.window setFrameUsingName:@"DSDACSettingsWorkspace"]) [self.window center];
    [self.window makeKeyAndOrderFront:nil];
    [self.window makeFirstResponder:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

- (NSStackView *)stackWithSpacing:(CGFloat)spacing {
    NSStackView *stack = [SettingsRows new];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = spacing;
    stack.distribution = NSStackViewDistributionFill;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    return stack;
}

- (BOOL)matches:(NSDictionary *)item {
    if (!self.query.length) {
        if ([self.group isEqual:equalizerGroup])
            return [item[@"key"] hasPrefix:bandKey(self.equalizerBand, @"")];
        return [item[@"group"] isEqual:self.group];
    }
    NSString *category = [item[@"group"] hasPrefix:@"EQ バンド"] ? equalizerGroup : @"";
    NSString *haystack = [NSString stringWithFormat:@"%@ %@ %@ %@ %@ %@", category, item[@"group"], item[@"title"],
        item[@"help"], item[@"key"] ?: @"", [item[@"labels"] componentsJoinedByString:@" "] ?: @""];
    for (NSString *term in [self.query componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet]) {
        if (term.length && [haystack rangeOfString:term options:NSCaseInsensitiveSearch |
            NSDiacriticInsensitiveSearch | NSWidthInsensitiveSearch].location == NSNotFound) return NO;
    }
    return YES;
}

- (void)updateEqualizerGraph {
    if (!self.equalizerGraph) return;
    NSMutableDictionary *values = [self.draft mutableCopy];
    for (NSString *key in self.controls) {
        if (![key hasPrefix:@"EQ"]) continue;
        NSView *view = self.controls[key];
        if ([view isKindOfClass:NSPopUpButton.class]) {
            values[key] = @([(NSPopUpButton *)view indexOfSelectedItem]);
        } else if ([view isKindOfClass:PanelSegments.class]) {
            values[key] = @([(PanelSegments *)view selectedSegment]);
        } else {
            NSTextField *field = (NSTextField *)view;
            NSScanner *scanner = [NSScanner scannerWithString:field.currentEditor ? field.currentEditor.string : field.stringValue];
            double value;
            if ([scanner scanDouble:&value] && scanner.isAtEnd && isfinite(value)) values[key] = @(value);
        }
    }
    self.equalizerGraph.settings = DSDACSanitizeSettings(values, self.schema);
    double rate = self.halRate > 0 ? self.halRate : 48000;
    NSInteger policy = [values[@"RatePolicy"] integerValue];
    if (policy == 1) rate = [values[@"OutputRate"] doubleValue];
    if (policy == 2) {
        const double candidates[] = {44100,48000,88200,96000,176400,192000};
        double input = rate;
        for (unsigned i=0; i<sizeof candidates/sizeof *candidates; ++i)
            if (candidates[i] >= input && fmod(candidates[i], input) == 0) rate = candidates[i];
    }
    if (policy == 3) rate = 192000;
    self.equalizerGraph.rate = rate;
    self.equalizerGraph.needsDisplay = YES;
    NSInteger band = self.equalizerGraph.band;
    NSDictionary *settings = self.equalizerGraph.settings;
    NSInteger type = [settings[bandKey(band, @"Type")] integerValue];
    double hz = [settings[bandKey(band, @"Hz")] doubleValue];
    NSString *readout = [NSString stringWithFormat:@"バンド %ld  ·  %.6g Hz", (long)band+1, hz];
    if (gainFilter(type)) {
        double gain = [settings[bandKey(band, @"Gain")] doubleValue];
        readout = [readout stringByAppendingFormat:@"  ·  %+.4g dB", gain];
    } else if (!type) {
        readout = [readout stringByAppendingString:@"  ·  オフ"];
    }
    self.equalizerReadout.stringValue = readout;
    self.summary.stringValue = [NSString stringWithFormat:@"5 バンド  ·  %.1f kHz  ·  %@", rate/1000,
        [values[@"Bypass"] boolValue] ? @"PCM補正バイパス中（カーブは設定時のプレビュー）" : @"EQ応答プレビュー"];
}

- (void)moveEqualizerBand:(NSInteger)band frequency:(double)frequency gain:(double)gain {
    NSString *typeKey = bandKey(band, @"Type");
    NSInteger type = [self.draft[typeKey] integerValue];
    if (!type) {
        type = DSDACFilterPeak;
        self.draft[typeKey] = @(type);
        [(NSPopUpButton *)self.controls[typeKey] selectItemAtIndex:type];
    }
    NSArray *parameters = gainFilter(type) ? @[@"Hz", @"Gain"] : @[@"Hz"];
    for (NSString *parameter in parameters) {
        NSString *key = bandKey(band, parameter);
        NSNumber *value = @([parameter isEqual:@"Hz"] ? frequency : gain);
        self.draft[key] = value;
        NSTextField *field = (NSTextField *)self.controls[key];
        field.stringValue = value.stringValue;
        [[self.sliders objectForKey:field] syncFromField];
    }
    [self markEdited:self.equalizerGraph];
}

- (void)chooseEqualizerBand:(PanelSegments *)selector {
    if (![self collect]) {
        selector.selectedSegment = self.equalizerBand;
        return;
    }
    self.equalizerBand = selector.selectedSegment;
    BOOL retainFocus = [selector.buttons containsObject:(id)self.window.firstResponder];
    [self render];
    if (retainFocus) [self.window makeFirstResponder:self.equalizerTabs.buttons[self.equalizerBand]];
}

- (void)addEqualizerGraph {
    EQResponseView *graph = [EQResponseView new];
    self.equalizerGraph = graph;
    graph.band = self.equalizerBand;
    graph.rate = 48000;
    graph.settings = self.draft;
    graph.toolTip = @"左右にドラッグで周波数、上下にドラッグでゲイン";
    graph.accessibilityLabel = @"イコライザーの周波数応答。下のバンド選択と数値欄でも調整できます。";
    surfaceStyle(graph, background, 8, muted);
    graph.layer.masksToBounds = YES;
    __weak Panel *panel = self;
    graph.begin = ^BOOL{ return [panel collect] && [panel.window makeFirstResponder:nil]; };
    graph.move = ^(NSInteger band, double frequency, double gain) {
        [panel moveEqualizerBand:band frequency:frequency gain:gain];
    };
    graph.finish = ^(NSInteger band) {
        if (panel.equalizerBand == band) return;
        panel.equalizerBand = band;
        [panel render];
    };
    [self.rows addArrangedSubview:graph];
    [graph.widthAnchor constraintEqualToAnchor:self.rows.widthAnchor constant:-36].active = YES;
    [graph.heightAnchor constraintEqualToConstant:184].active = YES;
    NSTextField *hint = textLabel(@"青：L→L   橙：R→R   破線：バンド単体", 11, NSFontWeightMedium);
    hint.textColor = panelColor(secondary);
    self.equalizerReadout = textLabel(@"", 11, NSFontWeightMedium);
    self.equalizerReadout.textColor = panelColor(foreground);
    PanelSegments *tabs = [[PanelSegments alloc] initWithLabels:@[@"バンド 1", @"バンド 2", @"バンド 3", @"バンド 4", @"バンド 5"]];
    self.equalizerTabs = tabs;
    tabs.target = self;
    tabs.action = @selector(chooseEqualizerBand:);
    tabs.selectedSegment = self.equalizerBand;
    tabs.accessibilityLabel = @"編集するEQバンド";
    [self.rows setCustomSpacing:7 afterView:graph];
    NSView *spacer = [NSView new];
    [spacer setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSStackView *bandBar = [NSStackView stackViewWithViews:@[hint, spacer, self.equalizerReadout]];
    bandBar.alignment = NSLayoutAttributeCenterY;
    bandBar.distribution = NSStackViewDistributionFill;
    [self.rows addArrangedSubview:bandBar];
    [bandBar.widthAnchor constraintEqualToAnchor:self.rows.widthAnchor constant:-36].active = YES;
    [self.rows setCustomSpacing:7 afterView:bandBar];
    [self.rows addArrangedSubview:tabs];
}

- (void)render {
    [self.controls removeAllObjects];
    [self.sliders removeAllObjects];
    self.equalizerGraph = nil;
    self.equalizerReadout = nil;
    self.equalizerTabs = nil;
    for (NSButton *button in self.navigation) {
        BOOL selected = !self.query.length && [button.title isEqual:self.group];
        button.state = selected ? NSControlStateValueOn : NSControlStateValueOff;
        button.layer.backgroundColor = selected ? panelColor(border).CGColor : nil;
    }
    self.heading.stringValue = self.query.length ? @"検索結果" : self.group ?: @"設定";
    self.rows = [self stackWithSpacing:1];
    self.rows.edgeInsets = NSEdgeInsetsMake(3, 18, 3, 18);
    self.scroll.documentView = self.rows;
    NSClipView *clip = self.scroll.contentView;
    [NSLayoutConstraint activateConstraints:@[
        [self.rows.topAnchor constraintEqualToAnchor:clip.topAnchor],
        [self.rows.leadingAnchor constraintEqualToAnchor:clip.leadingAnchor],
        [self.rows.widthAnchor constraintEqualToAnchor:clip.widthAnchor]
    ]];
    if (!self.query.length && [self.group isEqual:equalizerGroup]) [self addEqualizerGraph];
    BOOL compactEQ = self.equalizerGraph != nil;
    NSUInteger shown = 0;
    for (NSDictionary *item in self.schema) {
        if (![self matches:item]) continue;
        if (shown++ && !compactEQ) {
            NSBox *divider = [NSBox new];
            divider.boxType = NSBoxSeparator;
            [self.rows addArrangedSubview:divider];
            [divider.widthAnchor constraintEqualToAnchor:self.rows.widthAnchor constant:-36].active = YES;
        }
        NSString *key = item[@"key"];
        NSView *editor = nil;
        NSView *input = nil;
        NSArray *labels = item[@"labels"];
        BOOL fir = [item[@"kind"] isEqual:@"fir"];
        if ([labels isEqual:@[@"オフ", @"オン"]] && [item[@"values"] isEqual:@[@0, @1]]) {
            PanelSwitch *toggle = [PanelSwitch new];
            [toggle setButtonType:NSButtonTypeSwitch];
            toggle.bordered = NO;
            toggle.state = [self.draft[key] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
            editor = toggle;
        } else if (labels) {
            NSUInteger index = [item[@"values"] indexOfObject:self.draft[key]];
            BOOL groupChoice = labels.count <= 3 || [key isEqual:@"Profile"];
            if (groupChoice) {
                PanelSegments *choice = [[PanelSegments alloc] initWithLabels:labels];
                if (index != NSNotFound) choice.selectedSegment = index;
                editor = choice;
            } else {
                PanelSelect *choice = [[PanelSelect alloc] initWithFrame:NSZeroRect pullsDown:NO];
                choice.focusRingType = NSFocusRingTypeNone;
                [choice addItemsWithTitles:labels];
                choice.font = panelFont(13, NSFontWeightMedium);
                if (index != NSNotFound) [choice selectItemAtIndex:index];
                editor = choice;
            }
        } else if (fir) {
            NSScrollView *box = [CoefficientEditor scrollableTextView];
            box.hasVerticalScroller = YES;
            box.autohidesScrollers = YES;
            surfaceStyle(box, background, 6, border);
            box.layer.masksToBounds = YES;
            NSTextView *text = (NSTextView *)box.documentView;
            text.string = self.draft[key];
            text.richText = NO;
            text.delegate = self;
            text.automaticQuoteSubstitutionEnabled = NO;
            text.automaticDashSubstitutionEnabled = NO;
            text.automaticTextReplacementEnabled = NO;
            text.continuousSpellCheckingEnabled = NO;
            text.textContainerInset = NSMakeSize(8, 7);
            text.font = panelFont(13, NSFontWeightMedium);
            text.backgroundColor = panelColor(background);
            text.textColor = panelColor(foreground);
            [box.heightAnchor constraintEqualToConstant:70].active = YES;
            editor = text;
            input = box;
        } else if (key) {
            NSTextField *field = [NSTextField textFieldWithString:[self.draft[key] description]];
            field.alignment = NSTextAlignmentRight;
            field.font = panelFont(13, NSFontWeightMedium);
            field.backgroundColor = panelColor(background);
            field.textColor = panelColor(foreground);
            field.delegate = self;
            [field.widthAnchor constraintEqualToConstant:82].active = YES;
            editor = field;
            BOOL integer = [item[@"integer"] boolValue];
            double minimum = [item[@"min"] doubleValue], maximum = [item[@"max"] doubleValue];
            if (integer && maximum-minimum <= 32) {
                PanelButton *minus = panelIconButton(@"minus", @"−", self, @selector(stepChanged:));
                PanelButton *plus = panelIconButton(@"plus", @"+", self, @selector(stepChanged:));
                for (PanelButton *button in @[minus, plus]) {
                    button.setting = item;
                    [button.widthAnchor constraintEqualToConstant:27].active = YES;
                }
                minus.step = -1;
                plus.step = 1;
                minus.accessibilityLabel = [NSString stringWithFormat:@"%@を1減らす", item[@"title"]];
                plus.accessibilityLabel = [NSString stringWithFormat:@"%@を1増やす", item[@"title"]];
                input = [NSStackView stackViewWithViews:@[minus, field, plus]];
                ((NSStackView *)input).spacing = 3;
            } else {
                SettingSlider *slider = [SettingSlider new];
                slider.cell = [SettingSliderCell new];
                slider.field = field;
                slider.lower = minimum;
                slider.upper = maximum;
                slider.logarithmic = minimum > 0 && ([key hasSuffix:@"Hz"] || [key hasSuffix:@"Q"] || [key isEqual:@"RingFrames"]);
                slider.quantum = integer || [key hasSuffix:@"Hz"] ? 1 : ([key hasPrefix:@"Matrix"] || [key hasSuffix:@"Q"]) ? .01 : .1;
                slider.minValue = slider.logarithmic ? 0 : minimum;
                slider.maxValue = slider.logarithmic ? 1 : maximum;
                slider.continuous = YES;
                slider.accessibilityLabel = item[@"title"];
                slider.toolTip = [NSString stringWithFormat:@"%@ 〜 %@%@", item[@"min"], item[@"max"],
                    slider.logarithmic ? @" · 対数目盛" : @""];
                [slider syncFromField];
                slider.target = self;
                slider.action = @selector(sliderChanged:);
                [slider.widthAnchor constraintEqualToConstant:120].active = YES;
                [self.sliders setObject:slider forKey:field];
                input = [NSStackView stackViewWithViews:@[slider, field]];
            }
        }
        if (!input) input = editor;
        NSStackView *card = [self stackWithSpacing:5];
        CGFloat inset = compactEQ ? 2 : 9;
        card.edgeInsets = NSEdgeInsetsMake(inset, 0, inset, 0);
        if (self.query.length) {
            NSTextField *category = textLabel(item[@"group"], 11, NSFontWeightMedium);
            category.textColor = panelColor(secondary);
            [card addArrangedSubview:category];
        }
        NSTextField *title = textLabel(item[@"title"], 13, NSFontWeightSemibold);
        title.toolTip = item[@"help"];
        NSView *space = [NSView new];
        NSMutableArray<NSView *> *lineViews = [NSMutableArray arrayWithArray:@[title, space]];
        if (input && !fir) [lineViews addObject:input];
        if (editor) {
            PanelButton *restore = panelIconButton(@"arrow-uturn-left", @"↺", self, @selector(restoreItem:));
            restore.ghost = YES;
            restore.contentTintColor = panelColor(secondary);
            restore.setting = item;
            NSString *label = [NSString stringWithFormat:@"%@を初期値に戻す", item[@"title"]];
            restore.accessibilityLabel = label;
            restore.toolTip = [NSString stringWithFormat:@"%@（%@）", label,
                [item[@"default"] description].length ? item[@"default"] : @"空欄"];
            [restore.widthAnchor constraintEqualToConstant:32].active = YES;
            [lineViews addObject:restore];
        }
        NSStackView *line = [NSStackView stackViewWithViews:lineViews];
        line.alignment = NSLayoutAttributeCenterY;
        line.spacing = 8;
        line.distribution = NSStackViewDistributionFill;
        [space setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
        [card addArrangedSubview:line];
        [line.widthAnchor constraintEqualToAnchor:card.widthAnchor].active = YES;
        if (editor) {
            self.controls[key] = editor;
            if (labels) {
                ((NSControl *)editor).target = self;
                ((NSControl *)editor).action = @selector(markEdited:);
            }
            editor.accessibilityLabel = item[@"title"];
            editor.toolTip = item[@"help"];
            if (fir) {
                [card addArrangedSubview:input];
                [input.widthAnchor constraintEqualToAnchor:card.widthAnchor].active = YES;
            }
        }
        [self.rows addArrangedSubview:card];
        [card.widthAnchor constraintEqualToAnchor:self.rows.widthAnchor constant:-36].active = YES;
        if (compactEQ) continue;
        NSMutableParagraphStyle *paragraph = [NSMutableParagraphStyle new];
        paragraph.lineSpacing = 2;
        paragraph.lineBreakMode = NSLineBreakByWordWrapping;
        NSTextField *description = textLabel(@"", 12, NSFontWeightRegular);
        description.attributedStringValue = [[NSAttributedString alloc] initWithString:item[@"help"] attributes:@{
            NSFontAttributeName:description.font, NSForegroundColorAttributeName:panelColor(secondary),
            NSParagraphStyleAttributeName:paragraph
        }];
        [card addArrangedSubview:description];
        [description.widthAnchor constraintEqualToAnchor:card.widthAnchor].active = YES;
        if (item[@"min"]) {
            NSString *range = [NSString stringWithFormat:@"範囲 %@ 〜 %@   ·   初期値 %@",
                               item[@"min"], item[@"max"], item[@"default"]];
            NSTextField *metadata = textLabel(range, 11, NSFontWeightMedium);
            metadata.textColor = panelColor(secondary);
            [card addArrangedSubview:metadata];
        }
    }
    self.summary.stringValue = shown ? [NSString stringWithFormat:@"%lu 項目", (unsigned long)shown] : @"一致する設定がありません";
    [self updateEqualizerGraph];
    [clip scrollToPoint:NSZeroPoint];
    [self.scroll reflectScrolledClipView:clip];
}

- (void)openPresetMenu:(NSButton *)sender {
    NSRect bounds = sender.bounds;
    CGFloat below = sender.isFlipped ? NSMaxY(bounds) + 4 : NSMinY(bounds) - 4;
    [self.presetMenu popUpMenuPositioningItem:nil atLocation:NSMakePoint(NSMinX(bounds), below) inView:sender];
}

- (void)markEdited:(id)sender {
    (void)sender;
    self.status.textColor = panelColor(secondary);
    self.status.stringValue = @"編集済み · 次回再生に適用できます";
    [self updateEqualizerGraph];
}

- (void)sliderChanged:(SettingSlider *)slider {
    [slider syncToField];
    [self markEdited:slider];
}

- (void)stepChanged:(PanelButton *)button {
    NSTextField *field = (NSTextField *)self.controls[button.setting[@"key"]];
    NSString *text = field.currentEditor ? field.currentEditor.string : field.stringValue;
    NSScanner *scanner = [NSScanner scannerWithString:text];
    NSInteger value;
    if (![scanner scanInteger:&value] || !scanner.isAtEnd) value = [button.setting[@"default"] integerValue];
    NSInteger low = [button.setting[@"min"] integerValue], high = [button.setting[@"max"] integerValue];
    value = MIN(high, MAX(low, value));
    [self.window makeFirstResponder:button];
    field.integerValue = MIN(high, MAX(low, value + button.step));
    [self markEdited:button];
}

- (void)restoreItem:(PanelButton *)button {
    NSDictionary *item = button.setting;
    NSView *editor = self.controls[item[@"key"]];
    id value = item[@"default"];
    NSInteger index = item[@"values"] ? [item[@"values"] indexOfObject:value] : NSNotFound;
    [self.window makeFirstResponder:button];
    if ([editor isKindOfClass:PanelSwitch.class]) {
        [(PanelSwitch *)editor setState:[value boolValue] ? NSControlStateValueOn : NSControlStateValueOff];
    } else if ([editor isKindOfClass:PanelSegments.class]) {
        [(PanelSegments *)editor setSelectedSegment:index];
    } else if ([editor isKindOfClass:NSPopUpButton.class]) {
        [(NSPopUpButton *)editor selectItemAtIndex:index];
    } else if ([editor isKindOfClass:NSTextView.class]) {
        [(NSTextView *)editor setString:value];
    } else if ([editor isKindOfClass:NSTextField.class]) {
        NSTextField *field = (NSTextField *)editor;
        field.stringValue = [value description];
        [[self.sliders objectForKey:field] syncFromField];
    }
    [self markEdited:button];
}

- (BOOL)collect {
    self.status.textColor = panelColor(secondary);
    NSMutableDictionary *updated = [self.draft mutableCopy];
    for (NSDictionary *item in self.schema) {
        NSString *key = item[@"key"];
        NSView *editor = key ? self.controls[key] : nil;
        if (!editor) continue;
        if ([editor isKindOfClass:PanelSwitch.class]) {
            updated[key] = @([(NSSwitch *)editor state] == NSControlStateValueOn ? 1 : 0);
        } else if ([editor isKindOfClass:PanelSegments.class]) {
            NSInteger index = [(PanelSegments *)editor selectedSegment];
            if (index >= 0) updated[key] = item[@"values"][index];
        } else if ([editor isKindOfClass:NSPopUpButton.class]) {
            NSInteger index = [(NSPopUpButton *)editor indexOfSelectedItem];
            if (index >= 0) updated[key] = item[@"values"][index];
        } else if ([item[@"kind"] isEqual:@"fir"]) {
            updated[key] = [(NSTextView *)editor string];
        } else {
            NSTextField *field = (NSTextField *)editor;
            NSScanner *scanner = [NSScanner scannerWithString:field.currentEditor ? field.currentEditor.string : field.stringValue];
            double value;
            if (![scanner scanDouble:&value] || !scanner.isAtEnd || !isfinite(value)) {
                self.status.textColor = panelColor(destructive);
                self.status.stringValue = [NSString stringWithFormat:@"「%@」に数値を入力してください。", item[@"title"]];
                return NO;
            }
            updated[key] = @(value);
        }
    }
    NSDictionary *validated = DSDACSanitizeSettings(updated, self.schema);
    if (![validated isEqualToDictionary:updated]) {
        for (NSDictionary *item in self.schema) {
            NSString *key = item[@"key"];
            if (key && ![validated[key] isEqual:updated[key]]) {
                self.status.textColor = panelColor(destructive);
                self.status.stringValue = [NSString stringWithFormat:@"「%@」の設定範囲または入力形式を確認してください。", item[@"title"]];
                break;
            }
        }
        return NO;
    }
    self.draft = updated;
    return YES;
}

- (void)changeSection:(NSButton *)sender {
    if (![self collect]) {
        sender.state = !self.query.length && [sender.title isEqual:self.group] ? NSControlStateValueOn : NSControlStateValueOff;
        return;
    }
    self.group = sender.title;
    self.query = @"";
    self.search.stringValue = @"";
    self.status.stringValue = @"";
    [self render];
}

- (void)focusSearch:(id)sender {
    (void)sender;
    [self.window makeFirstResponder:self.search];
    [self.search selectText:nil];
}

- (void)searchChanged:(id)sender {
    (void)sender;
    NSString *query = [self.search.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if ([query isEqual:self.query]) return;
    // An invalid value is still in a field (collect shows why). Keep the search
    // box on the filter actually shown, so the two never disagree.
    if (![self collect]) {
        self.search.stringValue = self.query ?: @"";
        return;
    }
    self.query = query;
    self.status.stringValue = @"";
    [self render];
}

- (void)controlTextDidChange:(NSNotification *)notification {
    if (notification.object == self.search) [self searchChanged:self.search];
    else [self markEdited:notification.object];
}

- (void)textDidChange:(NSNotification *)notification {
    [self markEdited:notification.object];
}

- (void)controlTextDidEndEditing:(NSNotification *)notification {
    NSTextField *field = notification.object;
    if (field == self.search) return;
    [[self.sliders objectForKey:field] syncFromField];
}

- (void)loadDriver:(id)sender {
    (void)sender;
    NSDictionary *settings = readProperty(driverObject(), DSDACSettingsProperty);
    if (settings) self.draft = [settingsWithUpdatedEQDefaults(DSDACSanitizeSettings(settings, self.schema), self.schema) mutableCopy];
    self.status.textColor = panelColor(secondary);
    self.status.stringValue = settings ? @"ドライバに保存された設定を読み込みました。" :
        @"設定対応ドライバと通信できません。オフラインで編集や保存ができます。";
    [self render];
}

- (void)reset:(id)sender {
    (void)sender;
    self.draft = [DSDACSanitizeSettings(nil, self.schema) mutableCopy];
    [self render];
    self.status.textColor = panelColor(secondary);
    self.status.stringValue = @"編集内容を初期値に戻しました。反映するには適用してください。";
}

- (void)apply:(id)sender {
    (void)sender;
    if (![self collect]) return;
    AudioObjectID object = driverObject();
    AudioObjectPropertyAddress address = {DSDACSettingsProperty, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    CFPropertyListRef value = (__bridge CFPropertyListRef)self.draft;
    OSStatus status = object ? AudioObjectSetPropertyData(object, &address, 0, NULL, sizeof value, &value) : -1;
    NSDictionary *saved = status ? nil : readProperty(object, DSDACSettingsProperty);
    self.status.textColor = panelColor([saved isEqual:self.draft] ? secondary : destructive);
    self.status.stringValue = [saved isEqual:self.draft] ?
        @"保存しました。反映するには再生アプリが出力ストリームを開き直す必要があります。" :
        [NSString stringWithFormat:@"ドライバへの保存を確認できませんでした（%d）。", (int)status];
}

- (void)refresh:(NSTimer *)timer {
    (void)timer;
    NSDictionary *stats = readProperty(driverObject(), DSDACDiagnosticsProperty);
    if (!stats) {
        self.diagnostics.stringValue = @"ドライバ診断　接続待ち";
        return;
    }
    double rate = [stats[@"InputRate"] doubleValue];
    if (rate && rate != self.halRate) {
        self.halRate = rate;
        [self updateEqualizerGraph];
    }
    double peak = [stats[@"Peak"] doubleValue];
    self.diagnostics.stringValue = [NSString stringWithFormat:@"%@  ·  %@ → %@ Hz  ·  ピーク %@ dBFS\n飽和候補 %@  ·  無音補填 %@  ·  破棄 %@",
        [stats[@"Running"] boolValue] ? @"再生中" : @"待機",
        stats[@"InputRate"], stats[@"OutputRate"], peak > 0 ? [NSString stringWithFormat:@"%.1f", 20*log10(peak)] : @"−∞",
        stats[@"ClipCandidates"], stats[@"SilenceFrames"], stats[@"DiscardedFrames"]];
    if (stats[@"BufferRecoveries"]) {
        self.diagnostics.stringValue = [self.diagnostics.stringValue stringByAppendingFormat:@"  ·  バッファ復帰 %@",stats[@"BufferRecoveries"]];
    }
    if (stats[@"FloorMs"]) {
        unsigned long long hal = [stats[@"HALGapFrames"] unsignedLongLongValue] + [stats[@"HALOverlapFrames"] unsignedLongLongValue];
        self.diagnostics.stringValue = [self.diagnostics.stringValue stringByAppendingFormat:
            @"\n安全余裕 %.0f ms  ·  残量 %.0f ms  ·  HAL欠落・重複 %llu  ·  USB遅延 %@  ·  USBエラー %@",
            [stats[@"FloorMs"] doubleValue], [stats[@"LevelMs"] doubleValue], hal, stats[@"TransportLate"], stats[@"TransportErrors"]];
    }
    if ([stats[@"TruePeakEnabled"] boolValue]) {
        double truePeak = [stats[@"TruePeak"] doubleValue];
        NSString *level = truePeak > 0 ? [NSString stringWithFormat:@"%.1f",20*log10(truePeak)] : @"−∞";
        self.diagnostics.stringValue = [self.diagnostics.stringValue stringByAppendingFormat:@"  ·  %@ dBTP（推定）",level];
    }
}

- (void)importSettings:(id)sender {
    (void)sender;
    NSOpenPanel *dialog = NSOpenPanel.openPanel;
    dialog.allowedFileTypes = @[@"plist"];
    if ([dialog runModal] != NSModalResponseOK) return;
    NSDictionary *values = [NSDictionary dictionaryWithContentsOfURL:dialog.URL];
    NSDictionary *validated = DSDACSanitizeSettings(values, self.schema);
    NSMutableDictionary *known = [values mutableCopy];
    [known removeObjectsForKeys:[[values allKeys] filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(id key, NSDictionary *bindings) {
        (void)bindings;
        return validated[key] == nil;
    }]]];
    for (NSString *key in known) {
        if (![known[key] isEqual:validated[key]]) {
            self.status.stringValue = [NSString stringWithFormat:@"設定ファイルの値が範囲外です（%@）。", key];
            self.status.textColor = panelColor(destructive);
            return;
        }
    }
    if (!known.count) {
        self.status.stringValue = @"設定ファイルを読み込めませんでした。";
        self.status.textColor = panelColor(destructive);
        return;
    }
    self.draft = [settingsWithUpdatedEQDefaults(validated, self.schema) mutableCopy];
    [self render];
    self.status.stringValue = @"設定ファイルを読み込みました。反映するには適用してください。";
    self.status.textColor = panelColor(secondary);
}

- (void)exportSettings:(id)sender {
    (void)sender;
    if (![self collect]) return;
    NSSavePanel *dialog = NSSavePanel.savePanel;
    dialog.nameFieldStringValue = @"DS-DAC-100.plist";
    if ([dialog runModal] != NSModalResponseOK) return;
    const BOOL saved = [self.draft writeToURL:dialog.URL atomically:YES];
    self.status.stringValue = saved ? @"設定ファイルを保存しました。" : @"設定ファイルを保存できませんでした。";
    self.status.textColor = panelColor(saved ? secondary : destructive);
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
    (void)sender;
    return YES;
}
@end

int main(void) {
    @autoreleasepool {
        NSApplication *application = NSApplication.sharedApplication;
        Panel *panel = [Panel new];
        application.delegate = panel;
        [application setActivationPolicy:NSApplicationActivationPolicyRegular];
        [application run];
    }
    return 0;
}
