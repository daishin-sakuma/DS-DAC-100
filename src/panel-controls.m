#import "panel-controls.h"

@implementation PanelButton
- (void)drawRect:(NSRect)dirtyRect {
    NSRect shape = NSInsetRect(self.bounds, .5, .5);
    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:shape xRadius:5 yRadius:5];
    if (!self.ghost || self.hovered || self.highlighted) {
        unsigned fill = self.selected ? PaletteBackground : (self.highlighted ? PaletteBorder : PaletteMuted);
        [panelColor(fill) setFill];
        [path fill];
    }
    if (self.selected) {
        [panelColor(PaletteBorder) setStroke];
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
    self.contentTintColor = panelColor(PaletteForeground);
    self.needsDisplay = YES;
}
- (void)mouseExited:(NSEvent *)event {
    (void)event;
    self.hovered = NO;
    self.contentTintColor = panelColor(PaletteSecondary);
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

PanelButton *panelButton(NSString *title, id target, SEL action) {
    PanelButton *button = [[PanelButton alloc] initWithFrame:NSZeroRect];
    button.title = title;
    button.target = target;
    button.action = action;
    button.bordered = NO;
    button.font = panelFont(12, NSFontWeightMedium);
    button.alignment = NSTextAlignmentCenter;
    return button;
}

PanelButton *panelIconButton(NSString *icon, NSString *fallback, id target, SEL action) {
    NSImage *image = panelHeroIcon(icon, 16);
    PanelButton *button = panelButton(image ? @"" : fallback, target, action);
    if (image) {
        button.image = image;
        button.imagePosition = NSImageOnly;
    }
    button.contentTintColor = panelColor(PaletteForeground);
    [button.heightAnchor constraintEqualToConstant:32].active = YES;
    return button;
}

@interface PanelSegmentButton : PanelButton
@end

@implementation PanelSegmentButton
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    if (self.selected || self.highlighted) {
        [panelColor(self.highlighted ? PaletteBorder : PaletteMuted) setFill];
        NSRectFill(self.bounds);
    }
    if (self.tag != 0) {
        [panelColor(PaletteMuted) setFill];
        NSRectFill(NSMakeRect(NSMinX(self.bounds),NSMinY(self.bounds),1,NSHeight(self.bounds)));
    }
    if (self.window.isKeyWindow && self.window.firstResponder == self) {
        [panelColor(PaletteSecondary) setStroke];
        [[NSBezierPath bezierPathWithRect:NSInsetRect(self.bounds,2,2)] stroke];
    }
    NSDictionary *style = @{
        NSFontAttributeName:self.font,
        NSForegroundColorAttributeName:panelColor(self.selected || self.hovered ? PaletteForeground : PaletteSecondary)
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
    panelSurfaceStyle(self, PaletteSurface, 4, PaletteMuted);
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
    [panelColor(self.highlighted ? PaletteMuted : PaletteSurface) setFill];
    [well fill];
    BOOL focused = self.window.isKeyWindow && self.window.firstResponder == self;
    [panelColor(focused ? PaletteSecondary : PaletteBorder) setStroke];
    [well stroke];
    NSDictionary *style = @{NSFontAttributeName:self.font ?: panelFont(13, NSFontWeightMedium),
                             NSForegroundColorAttributeName:panelColor(PaletteForeground)};
    NSString *title = self.titleOfSelectedItem ?: @"";
    [title drawAtPoint:NSMakePoint(NSMinX(frame)+9, NSMidY(frame)-[title sizeWithAttributes:style].height/2)
        withAttributes:style];
    static NSImage *chevron;
    if (!chevron) {
        NSImage *source = panelHeroIcon(@"chevron-down", 13);
        chevron = [NSImage imageWithSize:NSMakeSize(13, 13) flipped:NO drawingHandler:^BOOL(NSRect rect) {
            [source drawInRect:rect];
            [panelColor(PaletteSecondary) setFill];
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

@implementation PanelSwitch
- (NSSize)intrinsicContentSize { return NSMakeSize(36, 24); }
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    BOOL on = self.state == NSControlStateValueOn;
    NSRect track = NSMakeRect(0, NSMidY(self.bounds)-10, 36, 20);
    NSBezierPath *trackPath = [NSBezierPath bezierPathWithRoundedRect:track xRadius:10 yRadius:10];
    [panelColor(on ? PaletteForeground : PaletteMuted) setFill];
    [trackPath fill];
    if (!on) {
        [panelColor(PaletteBorder) setStroke];
        trackPath.lineWidth = 1;
        [trackPath stroke];
    }
    NSRect thumb = NSMakeRect(on ? 18 : 2, NSMidY(track)-8, 16, 16);
    [panelColor(on ? PaletteBackground : PaletteForeground) setFill];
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

@implementation SettingSliderCell
- (void)drawBarInside:(NSRect)rect flipped:(BOOL)flipped {
    (void)flipped;
    NSRect track = NSMakeRect(NSMinX(rect), NSMidY(rect)-2, NSWidth(rect), 4);
    [panelColor(PaletteBorder) setFill];
    [[NSBezierPath bezierPathWithRoundedRect:track xRadius:2 yRadius:2] fill];
    track.size.width = MAX(0, MIN(NSWidth(rect), NSMidX([self knobRectFlipped:flipped])-NSMinX(rect)));
    [panelColor(PaletteSecondary) setFill];
    [[NSBezierPath bezierPathWithRoundedRect:track xRadius:2 yRadius:2] fill];
}
- (void)drawKnob:(NSRect)rect {
    NSRect thumb = NSMakeRect(NSMidX(rect)-6, NSMidY(rect)-6, 12, 12);
    [panelColor(PaletteForeground) setFill];
    [[NSBezierPath bezierPathWithOvalInRect:thumb] fill];
}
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

@implementation CoefficientEditor
- (void)insertTab:(id)sender { [self.window selectNextKeyView:sender]; }
- (void)insertBacktab:(id)sender { [self.window selectPreviousKeyView:sender]; }
@end

@implementation SettingsRows
- (BOOL)isFlipped { return YES; }
@end
