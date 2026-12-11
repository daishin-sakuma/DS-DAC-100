#import "front-panel.h"
#import <CoreText/CoreText.h>
#include "vu-meter.h"
#include <math.h>

static NSImage *faceplate(void) {
    static NSImage *image;
    static dispatch_once_t once;
    dispatch_once(&once,^{
        NSURL *url=[[NSBundle mainBundle] URLForResource:@"FrontFace" withExtension:@"png"];
        if (url) image=[[NSImage alloc] initWithContentsOfURL:url];
    });
    return image;
}

static NSImage *switchLevers(void) {
    static NSImage *image;
    static dispatch_once_t once;
    dispatch_once(&once,^{
        NSURL *url=[[NSBundle mainBundle] URLForResource:@"SwitchLevers" withExtension:@"png"];
        if (url) image=[[NSImage alloc] initWithContentsOfURL:url];
    });
    return image;
}

static NSColor *rgb(unsigned hex) {
    return [NSColor colorWithSRGBRed:((hex>>16)&255)/255.0 green:((hex>>8)&255)/255.0
                                blue:(hex&255)/255.0 alpha:1];
}
static void text(NSString *value,NSRect rect,CGFloat size,unsigned color,BOOL mono,NSTextAlignment alignment) {
    NSMutableParagraphStyle *style=[NSMutableParagraphStyle new];
    style.alignment=alignment;
    style.lineBreakMode=NSLineBreakByTruncatingMiddle;
    NSFont *font=mono ? [NSFont monospacedDigitSystemFontOfSize:size weight:NSFontWeightMedium] :
        [NSFont systemFontOfSize:size weight:NSFontWeightMedium];
    [value drawInRect:rect withAttributes:@{NSFontAttributeName:font,
        NSForegroundColorAttributeName:rgb(color),NSParagraphStyleAttributeName:style}];
}
static void line(NSPoint a,NSPoint b,unsigned color,CGFloat width) {
    NSBezierPath *path=[NSBezierPath bezierPath];
    [path moveToPoint:a]; [path lineToPoint:b];
    [path setLineWidth:width];
    [rgb(color) setStroke]; [path stroke];
}
static NSPoint polar(NSPoint center,double radius,double degrees) {
    double angle=degrees*M_PI/180;
    return NSMakePoint(center.x+radius*cos(angle),center.y+radius*sin(angle));
}
@implementation VolumeKnob {
    double _dragY,_dragValue;
}
- (double)minimumDB { return -60; }
- (double)maximumDB { return 0; }
- (double)defaultDB { return -24; }
- (BOOL)resetsOnDoubleClick { return NO; }
- (BOOL)acceptsFirstResponder { return self.enabled; }
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self=[super initWithFrame:frame])) {
        _decibels=self.defaultDB;
        self.enabled=YES;
        [self setAccessibilityElement:YES];
        [self setAccessibilityRole:NSAccessibilitySliderRole];
        [self setAccessibilityLabel:@"PCM 音量"];
        [self setToolTip:@"ドラッグ、スクロール、または矢印キーでPCM音量を調整"];
    }
    return self;
}
- (void)setDecibels:(double)value {
    _decibels=fmax(self.minimumDB,fmin(self.maximumDB,value));
    [self setNeedsDisplay:YES];
    [self.superview setNeedsDisplay:YES];
}
- (id)accessibilityValue { return @(self.decibels); }
- (BOOL)isAccessibilityEnabled { return self.enabled; }
- (void)setAccessibilityValue:(id)value {
    if (self.enabled && [value isKindOfClass:[NSNumber class]]) [self adjust:[value doubleValue]];
}
- (BOOL)accessibilityPerformIncrement { if (!self.enabled) return NO; [self adjust:self.decibels+1]; return YES; }
- (BOOL)accessibilityPerformDecrement { if (!self.enabled) return NO; [self adjust:self.decibels-1]; return YES; }
- (void)adjust:(double)value {
    self.decibels=value;
    [self sendAction:self.action to:self.target];
}
- (void)mouseDown:(NSEvent *)event {
    if (!self.enabled) return;
    [self.window makeFirstResponder:self];
    if (event.clickCount==2 && self.resetsOnDoubleClick) [self adjust:self.defaultDB];
    _dragY=event.locationInWindow.y;
    _dragValue=self.decibels;
}
- (void)mouseDragged:(NSEvent *)event {
    if (self.enabled) [self adjust:_dragValue+(event.locationInWindow.y-_dragY)*0.35];
}
- (void)scrollWheel:(NSEvent *)event {
    if (self.enabled) [self adjust:self.decibels+event.scrollingDeltaY*(event.hasPreciseScrollingDeltas ? .15 : 1)];
}
- (void)keyDown:(NSEvent *)event {
    switch (event.keyCode) {
        case 123: case 125: [self accessibilityPerformDecrement]; break;
        case 124: case 126: [self accessibilityPerformIncrement]; break;
        default: [super keyDown:event];
    }
}
- (BOOL)mouseDownCanMoveWindow { return NO; }
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    NSPoint center=NSMakePoint(NSMidX(self.bounds),NSHeight(self.bounds)*.55);
    double radius=NSWidth(self.bounds)*.405;
    double angle=225-(self.decibels+60)/60*270;
    line(polar(center,radius*.86,angle),polar(center,radius,angle),0x36342e,1.2);
}
@end

@implementation VUTrimKnob
- (double)minimumDB { return VUTrimMinDB; }
- (double)maximumDB { return VUTrimMaxDB; }
- (double)defaultDB { return 0; }
- (BOOL)resetsOnDoubleClick { return YES; }
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self=[super initWithFrame:frame])) {
        self.accessibilityLabel=@"VU入力ゲイン";
        self.toolTip=@"VU表示のみを調整。ドラッグ、スクロール、矢印キー。ダブルクリックで0 dB。";
    }
    return self;
}
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    NSRect cap=NSInsetRect(self.bounds,8,8);
    NSPoint center=NSMakePoint(NSMidX(cap),NSMidY(cap));
    NSBezierPath *rim=[NSBezierPath bezierPathWithOvalInRect:NSInsetRect(cap,-1,-1)];
    [rgb(0x5c5a54) setFill]; [rim fill];
    [NSGraphicsContext saveGraphicsState];
    [[NSBezierPath bezierPathWithOvalInRect:cap] addClip];
    NSImage *image=faceplate();
    NSSize size=image.size;
    NSRect source=NSMakeRect(size.width*1658/2172,size.height*255/724,
                             size.width*220/2172,size.height*220/724);
    [image drawInRect:cap fromRect:source operation:NSCompositingOperationSourceOver
             fraction:1 respectFlipped:YES hints:@{NSImageHintInterpolation:@(NSImageInterpolationHigh)}];
    [NSGraphicsContext restoreGraphicsState];
    double angle=-270*(self.decibels-self.defaultDB)/(self.maximumDB-self.minimumDB);
    double radius=NSWidth(cap)/2;
    for (unsigned i=0;i<2;++i) {
        NSPoint hole=polar(center,radius*.43,angle+i*180);
        NSRect recess=NSMakeRect(hole.x-3.1,hole.y-3.1,6.2,6.2);
        NSBezierPath *lip=[NSBezierPath bezierPathWithOvalInRect:recess];
        [[[NSGradient alloc] initWithStartingColor:rgb(0x383631) endingColor:rgb(0xd0ccc0)]
            drawInBezierPath:lip angle:-90];
        NSBezierPath *bore=[NSBezierPath bezierPathWithOvalInRect:NSInsetRect(recess,.75,.75)];
        [[[NSGradient alloc] initWithStartingColor:rgb(0x151412) endingColor:rgb(0x47443c)]
            drawInBezierPath:bore angle:-90];
    }
}
@end

@implementation PanelButton
- (NSSize)intrinsicContentSize { return NSMakeSize(38,26); }
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    NSRect b=self.bounds;
    NSRect cap=NSMakeRect(NSMidX(b)-9,10,18,14);
    NSBezierPath *socket=[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(cap,-1,-1) xRadius:2 yRadius:2];
    [rgb(0x575750) setFill]; [socket fill];
    NSBezierPath *key=[NSBezierPath bezierPathWithRoundedRect:cap xRadius:1.3 yRadius:1.3];
    BOOL pressed=self.cell.highlighted;
    [[[NSGradient alloc] initWithStartingColor:rgb(pressed ? 0x4c4b46 : 0x676761)
                                   endingColor:rgb(0x35352f)] drawInBezierPath:key angle:90];
    text(self.engraving,NSOffsetRect(cap,0,1),8,self.enabled ? 0xe6e4d8 : 0x92918b,YES,NSTextAlignmentCenter);
    text(self.title,NSMakeRect(0,0,NSWidth(b),10),7,0x31312c,NO,NSTextAlignmentCenter);
}
- (void)setTitle:(NSString *)title {
    [super setTitle:title];
    [self setNeedsDisplay:YES];
}
@end

@implementation PanelToggle {
    BOOL _keyboardFocus;
}
- (NSFocusRingType)focusRingType { return NSFocusRingTypeNone; }
- (BOOL)becomeFirstResponder {
    BOOL accepted=[super becomeFirstResponder];
    _keyboardFocus=accepted && NSApp.currentEvent.type==NSEventTypeKeyDown;
    self.needsDisplay=YES;
    return accepted;
}
- (BOOL)resignFirstResponder {
    BOOL accepted=[super resignFirstResponder];
    if (accepted) {
        _keyboardFocus=NO;
        self.needsDisplay=YES;
    }
    return accepted;
}
- (NSSize)intrinsicContentSize { return NSMakeSize(55,63); }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { (void)event; return self.enabled; }
- (BOOL)mouseDownCanMoveWindow { return NO; }
- (NSRect)clickArea {
    return NSIntersectionRect(self.bounds,NSMakeRect(NSMidX(self.bounds)-15,9,30,53));
}
- (NSView *)hitTest:(NSPoint)point {
    NSPoint local=[self convertPoint:point fromView:self.superview];
    return NSPointInRect(local,self.clickArea) ? [super hitTest:point] : nil;
}
- (void)resetCursorRects {
    [super resetCursorRects];
    if (self.enabled) [self addCursorRect:self.clickArea cursor:NSCursor.pointingHandCursor];
}
- (BOOL)isFlipped { return YES; }
- (void)setState:(NSControlStateValue)state {
    [super setState:state];
    [self setNeedsDisplay:YES];
}
- (void)setEnabled:(BOOL)enabled {
    [super setEnabled:enabled];
    [self.window invalidateCursorRectsForView:self];
    [self setNeedsDisplay:YES];
}
- (void)selectUpperPosition:(BOOL)upper {
    if (!self.enabled) return;
    NSControlStateValue requested=upper ? NSControlStateValueOn : NSControlStateValueOff;
    if (self.state==requested) return;
    self.state=requested;
    [self sendAction:self.action to:self.target];
}
- (void)mouseDown:(NSEvent *)event {
    if (!self.enabled) return;
    CGFloat y=[self convertPoint:event.locationInWindow fromView:nil].y;
    [self.window makeFirstResponder:self];
    _keyboardFocus=NO;
    self.needsDisplay=YES;
    BOOL lever=y>=20 && y<52;
    [self selectUpperPosition:lever ? self.state!=NSControlStateValueOn : y<20];
}
- (void)keyDown:(NSEvent *)event {
    _keyboardFocus=YES;
    self.needsDisplay=YES;
    if (event.keyCode==126 || event.keyCode==125) {
        [self selectUpperPosition:event.keyCode==126];
        return;
    }
    [super keyDown:event];
}
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    double width=NSWidth(self.bounds);
    BOOL on=self.state==NSControlStateValueOn;
    NSImage *photo=switchLevers();
    NSSize original=photo.size;
    // Source crops use the same physical scale; extra pixels retain the soft outer shadow.
    NSRect source=NSMakeRect(original.width*(on ? 264 : 866)/1536,original.height*92/1024,
                             original.width*400/1536,original.height*844/1024);
    NSRect hardware=NSMakeRect(width/2-9.5,19,19,33);
    [photo drawInRect:hardware fromRect:source operation:NSCompositingOperationSourceOver
              fraction:self.enabled ? 1 : .5 respectFlipped:YES
                 hints:@{NSImageHintInterpolation:@(NSImageInterpolationHigh)}];

    unsigned ink=self.enabled ? 0x373630 : 0x716e66;
    if (_keyboardFocus && self.window.firstResponder==self && self.window.keyWindow) {
        NSBezierPath *outline=[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(hardware,1,0)
                                                            xRadius:5 yRadius:5];
        [rgb(0x65615a) setStroke];
        outline.lineWidth=.7;
        [outline stroke];
    }
    text(self.title,NSMakeRect(0,0,width,10),8,ink,YES,NSTextAlignmentCenter);
    text(self.onLabel,NSMakeRect(0,10,width,10),8,ink,YES,NSTextAlignmentCenter);
    text(self.offLabel,NSMakeRect(0,52,width,10),8,ink,YES,NSTextAlignmentCenter);
}
@end

static double meterAngle(double vu) {
    return 145-106*vuDeflection(fmin(3,vu))/vuDeflection(3);
}
static void meter(NSRect face,NSString *channel,double level,BOOL active) {
    [NSGraphicsContext saveGraphicsState];
    NSRectClip(face);
    NSPoint center=NSMakePoint(NSMidX(face),NSMinY(face)+2);
    double radius=fmin(NSWidth(face)*.44,NSHeight(face)*.77);
    NSBezierPath *arc=[NSBezierPath bezierPath];
    [arc appendBezierPathWithArcWithCenter:center radius:radius startAngle:39 endAngle:142];
    [arc setLineWidth:.45]; [rgb(0x443a2b) setStroke]; [arc stroke];
    const int marks[]={-20,-10,-7,-5,-3,0,3};
    for (unsigned i=0;i<sizeof marks/sizeof marks[0];++i) {
        int mark=marks[i];
        double a=meterAngle(mark);
        unsigned color=mark>0 ? 0x75422e : 0x3c382c;
        line(polar(center,radius-4,a),polar(center,radius+1,a),color,.55);
        NSPoint label=polar(center,radius+8,a);
        text([NSString stringWithFormat:mark>0 ? @"+%d" : @"%d",mark],
             NSMakeRect(label.x-9,label.y-4,18,10),7,color,YES,NSTextAlignmentCenter);
    }
    for (int i=-19;i<3;++i) {
        double a=meterAngle(i);
        line(polar(center,radius-2,a),polar(center,radius,a),0x625746,0.45);
    }
    const unsigned percentages[]={20,40,60,80,100};
    for (unsigned i=0;i<sizeof percentages/sizeof percentages[0];++i) {
        double a=meterAngle(20*log10(percentages[i]/100.0));
        NSPoint label=polar(center,radius-15,a);
        text([NSString stringWithFormat:@"%u",percentages[i]],
             NSMakeRect(label.x-7,label.y-3,14,8),5.5,0x6e614d,YES,NSTextAlignmentCenter);
    }
    text(channel,NSMakeRect(NSMinX(face)+5,NSMinY(face)+2,26,12),8,0x4a4132,YES,NSTextAlignmentLeft);
    text(@"VU",NSMakeRect(NSMidX(face)-12,NSMinY(face)+11,24,12),8,0x4a4132,YES,NSTextAlignmentCenter);
    if (active) {
        NSPoint tip=polar(center,radius-1,meterAngle(level));
        line(NSMakePoint(center.x+1,center.y),NSMakePoint(tip.x+1,tip.y),0x887858,.85);
        line(center,tip,0x3a3024,.85);
    }
    [NSGraphicsContext restoreGraphicsState];
}

static void lamp(NSString *name,NSPoint position,unsigned color,BOOL active,BOOL rightCorner) {
    NSRect lens=NSMakeRect(position.x,position.y+3,5,5);
    [rgb(0x5c5850) setFill];
    [[NSBezierPath bezierPathWithOvalInRect:NSInsetRect(lens,-.7,-.7)] fill];
    [rgb(active ? color : 0x665d51) setFill];
    [[NSBezierPath bezierPathWithOvalInRect:lens] fill];
    NSFont *font=[NSFont monospacedDigitSystemFontOfSize:7.5 weight:NSFontWeightMedium];
    NSAttributedString *label=[[NSAttributedString alloc] initWithString:name
        attributes:@{NSFontAttributeName:font,NSForegroundColorAttributeName:rgb(0x3b3831)}];
    CTLineRef letters=CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)label);
    CGRect ink=CTLineGetBoundsWithOptions(letters,kCTLineBoundsUseGlyphPathBounds);
    CGFloat x=rightCorner ? NSMinX(lens)-4-CGRectGetMaxX(ink) : NSMaxX(lens)+4-CGRectGetMinX(ink);
    // Align the visible capital letters with the lens, rather than the font's line box.
    CGFloat y=NSMidY(lens)-CGRectGetMidY(ink);
    CGContextRef context=NSGraphicsContext.currentContext.CGContext;
    CGContextSaveGState(context);
    CGContextSetTextMatrix(context,CGAffineTransformIdentity);
    CGContextSetTextPosition(context,x,y);
    CTLineDraw(letters,context);
    CGContextRestoreGState(context);
    CFRelease(letters);
}

@implementation FrontPanel
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self=[super initWithFrame:frame])) {
        double scale=NSWidth(frame)/820;
        _volume=[[VolumeKnob alloc] initWithFrame:NSMakeRect(615*scale,64*scale,106*scale,105*scale)];
        _trimKnob=[[VUTrimKnob alloc] initWithFrame:NSMakeRect(519*scale,104*scale,46*scale,46*scale)];
        [self addSubview:_volume];
        [self addSubview:_trimKnob];
        _track=@"音源が選択されていません";
        _format=@"DS-DAC-100";
        _transport=@"待機中";
        _leftVU=_rightVU=-60;
        _referenceDBFS=VUReferenceDBFS;
    }
    return self;
}
- (BOOL)mouseDownCanMoveWindow { return YES; }
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    [NSGraphicsContext saveGraphicsState];
    NSAffineTransform *layout=[NSAffineTransform transform];
    [layout scaleXBy:NSWidth(self.bounds)/820 yBy:NSHeight(self.bounds)/213];
    [layout concat];
    NSImage *image=faceplate();
    // Keep the alpha around the case and feet while cropping the spare canvas.
    NSSize size=image.size;
    NSRect source=NSMakeRect(0,size.height*43/724,size.width,size.height*564/724);
    [image drawInRect:NSMakeRect(0,0,820,213) fromRect:source operation:NSCompositingOperationSourceOver
             fraction:1 respectFlipped:YES hints:@{NSImageHintInterpolation:@(NSImageInterpolationHigh)}];
    const NSRect windows[]={{{70,97},{168,73}},{{267,97},{165,73}}};
    for (unsigned c=0;c<2;++c) {
        NSRect window=windows[c];
        meter(window,c ? @"R" : @"L",c ? self.rightVU : self.leftVU,!self.nativeDSD);
        if (self.nativeDSD) continue;
        unsigned bit=1u<<c;
        CGFloat top=NSMaxY(window)-13;
        BOOL over=self.truePeak && (self.overMask&bit);
        lamp(@"CLIP",NSMakePoint(NSMinX(window)+5,top),0xf3584b,(self.clipMask&bit)!=0,NO);
        lamp(self.truePeak ? @"TP" : @"PEAK",NSMakePoint(NSMaxX(window)-10,top),over ? 0xf36b50 : 0xe7aa45,
             over || (self.peakMask&bit),YES);
    }
    text(self.track,NSMakeRect(76,55,351,13),11,0xd0d4c7,NO,NSTextAlignmentLeft);
    text(self.format,NSMakeRect(76,44,155,10),8,0xb1beaf,YES,NSTextAlignmentLeft);
    text(self.transport,NSMakeRect(245,44,181,10),8,0xb1beaf,YES,NSTextAlignmentRight);
    NSRect rail=NSMakeRect(76,43,350,1);
    [rgb(0x444c43) setFill]; NSRectFill(rail);
    rail.size.width*=fmax(0,fmin(1,self.progress));
    [rgb(0xaebdab) setFill]; NSRectFill(rail);
    text(@"DSDAC STUDIO",NSMakeRect(476,180,132,14),10,0x373831,NO,NSTextAlignmentCenter);
    text(@"VOLUME",NSMakeRect(634,179,68,13),8,0x393a33,YES,NSTextAlignmentCenter);
    NSString *level=self.volume.enabled ? [NSString stringWithFormat:@"%+.1f dB",self.volume.decibels] : @"DIRECT";
    text(level,NSMakeRect(621,53,94,13),9,0x34332d,YES,NSTextAlignmentCenter);
    text(@"VU TRIM",NSMakeRect(499,150,86,12),8,0x393a33,YES,NSTextAlignmentCenter);
    double trim=self.trimKnob.decibels;
    NSString *trimLevel=self.trimKnob.enabled ? [NSString stringWithFormat:@"%+.1f dB",trim] : @"DIRECT";
    text(trimLevel,NSMakeRect(499,92,86,12),8,0x393a33,YES,NSTextAlignmentCenter);
    NSString *calibration=[NSString stringWithFormat:@"0 VU = %+.1f dBFS   ·   %@",
        self.referenceDBFS-trim,self.postFader ? @"POST" : @"PRE"];
    NSString *caption=self.notice.length ? self.notice : (self.nativeDSD ? @"DSD DIRECT" : calibration);
    text(caption,NSMakeRect(70,23,365,11),8,0x393a33,NO,NSTextAlignmentLeft);
    [NSGraphicsContext restoreGraphicsState];
}
@end

@interface MonitorResizeHandle : NSView
@end

@implementation MonitorResizeHandle {
    NSPoint _dragStart;
    CGFloat _startingWidth;
}
- (BOOL)acceptsFirstMouse:(NSEvent *)event { (void)event; return YES; }
- (BOOL)mouseDownCanMoveWindow { return NO; }
- (void)resetCursorRects { [self addCursorRect:self.bounds cursor:NSCursor.resizeLeftRightCursor]; }
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    for (CGFloat length=5;length<=13;length+=4) {
        NSPoint top=NSMakePoint(NSWidth(self.bounds)-5,5+length);
        NSPoint bottom=NSMakePoint(NSWidth(self.bounds)-5-length,5);
        line(NSMakePoint(top.x+1,top.y),NSMakePoint(bottom.x+1,bottom.y),0xd3cfc5,.6);
        line(top,bottom,0x76736d,.6);
    }
}
- (void)mouseDown:(NSEvent *)event {
    (void)event;
    _dragStart=NSEvent.mouseLocation;
    _startingWidth=NSWidth(self.window.frame);
}
- (void)mouseDragged:(NSEvent *)event {
    (void)event;
    NSPoint location=NSEvent.mouseLocation;
    CGFloat dx=location.x-_dragStart.x;
    CGFloat dy=(_dragStart.y-location.y)*MonitorPanelWidth/MonitorPanelHeight;
    MonitorPanel *panel=(MonitorPanel *)self.superview;
    [panel resizeToWidth:_startingWidth+(fabs(dx)>=fabs(dy) ? dx : dy)];
}
- (void)mouseUp:(NSEvent *)event {
    (void)event;
    [NSUserDefaults.standardUserDefaults setDouble:NSWidth(self.window.frame) forKey:@"MonitorWidth"];
}
@end

NSString *monitorDisplayModeName(MonitorDisplayMode mode) {
    switch (mode) {
        case MonitorDisplayVU: return @"VU";
        case MonitorDisplayRMS: return @"RMS";
        case MonitorDisplayR128: return @"EBU R128";
        case MonitorDisplayPPM: return @"PPM";
        default: return @"PEAK";
    }
}

@interface MeterSelector : NSControl
@end

@implementation MeterSelector {
    NSInteger _position;
}
- (NSInteger)integerValue { return _position; }
- (void)setIntegerValue:(NSInteger)value {
    _position=MAX(MonitorDisplayVU,MIN(MonitorDisplayPPM,value));
    self.needsDisplay=YES;
}
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { (void)event; return YES; }
- (BOOL)mouseDownCanMoveWindow { return NO; }
- (void)select:(NSInteger)position {
    self.integerValue=position;
    [self sendAction:self.action to:self.target];
}
- (void)mouseDown:(NSEvent *)event {
    [self.window makeFirstResponder:self];
    NSPoint p=[self convertPoint:event.locationInWindow fromView:nil];
    double x=p.x-NSMidX(self.bounds), y=p.y-40;
    if (hypot(x,y)<23) { [self select:(_position+1)%5]; return; }
    double angle=atan2(y,x)*180/M_PI;
    if (angle>=0 && hypot(x,y)<67) [self select:lround((160-angle)/35)];
}
- (void)keyDown:(NSEvent *)event {
    switch (event.keyCode) {
        case 123: case 125: [self select:_position-1]; return;
        case 124: case 126: [self select:_position+1]; return;
        case 49: [self select:(_position+1)%5]; return;
        default: [super keyDown:event]; return;
    }
}
- (void)scrollWheel:(NSEvent *)event {
    if (fabs(event.scrollingDeltaY)>=1) [self select:_position+(event.scrollingDeltaY>0 ? 1 : -1)];
}
- (NSString *)accessibilityValueDescription { return monitorDisplayModeName(_position); }
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    const NSPoint center=NSMakePoint(NSMidX(self.bounds),40);
    NSArray<NSString *> *names=@[@"VU",@"PEAK",@"RMS",@"EBU",@"PPM"];
    for (NSInteger i=0;i<5;++i) {
        double angle=(160-i*35)*M_PI/180;
        NSPoint mark=NSMakePoint(center.x+32*cos(angle),center.y+34*sin(angle));
        NSPoint label=NSMakePoint(center.x+47*cos(angle),center.y+52*sin(angle));
        [rgb(i==_position ? 0x403a2c : 0x76746b) setFill];
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(mark.x-1,mark.y-1,2,2)] fill];
        text(names[i],NSMakeRect(label.x-22,label.y-5,44,12),i==_position ? 8 : 7,
             i==_position ? 0x24231d : 0x59564e,YES,NSTextAlignmentCenter);
    }
    static NSImage *knob;
    static dispatch_once_t once;
    dispatch_once(&once,^{
        NSURL *url=[NSBundle.mainBundle URLForResource:@"MeterSelector" withExtension:@"png"];
        if (url) knob=[[NSImage alloc] initWithContentsOfURL:url];
    });
    [NSGraphicsContext saveGraphicsState];
    NSAffineTransform *turn=[NSAffineTransform transform];
    [turn translateXBy:center.x yBy:center.y];
    [turn rotateByDegrees:70-_position*35];
    [turn concat];
    NSRect disk=NSMakeRect(-28,-28,56,56);
    if (knob) [knob drawInRect:disk];
    else {
        [rgb(0x85847b) setFill];
        [[NSBezierPath bezierPathWithOvalInRect:disk] fill];
        line(NSMakePoint(0,15),NSMakePoint(0,25),0x36332e,2);
    }
    [NSGraphicsContext restoreGraphicsState];
}
@end

static void monitorLevelBar(NSRect rect,NSString *channel,double level,MonitorDisplayMode mode) {
    NSBezierPath *well=[NSBezierPath bezierPathWithRoundedRect:rect xRadius:3 yRadius:3];
    [[[NSGradient alloc] initWithStartingColor:rgb(0x1b1d19) endingColor:rgb(0x30332d)]
        drawInBezierPath:well angle:-90];
    [rgb(0x53544b) setStroke];
    well.lineWidth=.55;
    [well stroke];

    text(channel,NSMakeRect(NSMinX(rect)+6,NSMinY(rect)+9,11,11),8,0xcbcdc0,YES,NSTextAlignmentCenter);
    NSString *unit=mode==MonitorDisplayR128 ? @"LUFS" : mode==MonitorDisplayVU ? @"VU" : @"dBFS";
    text(unit,NSMakeRect(NSMinX(rect)+3,NSMinY(rect)+1,17,10),5.5,0xa0a297,YES,NSTextAlignmentCenter);
    double minimum=mode==MonitorDisplayVU || mode==MonitorDisplayPPM ? -40 : -60;
    double maximum=mode==MonitorDisplayVU || mode==MonitorDisplayRMS ? 3 : 0;
    NSRect track=NSMakeRect(NSMinX(rect)+29,NSMinY(rect)+12,NSWidth(rect)-40,7);
    static const unsigned segments=36;
    double fraction=fmin(1,fmax(0,(level-minimum)/(maximum-minimum)));
    CGFloat pitch=NSWidth(track)/segments;
    for (unsigned index=0;index<segments;++index) {
        double threshold=minimum+(maximum-minimum)*(index+1)/segments;
        BOOL lit=(index+1)<=fraction*segments;
        unsigned color=threshold>=-1 ? (lit ? 0xe47654 : 0x4a3028) :
            threshold>=-6 ? (lit ? 0xe5b961 : 0x49402c) : (lit ? 0xa8be80 : 0x363d2e);
        NSRect segment=NSMakeRect(NSMinX(track)+index*pitch,NSMinY(track),pitch-1.05,NSHeight(track));
        [rgb(color) setFill];
        [[NSBezierPath bezierPathWithRoundedRect:segment xRadius:.6 yRadius:.6] fill];
    }
    const int marks[]={ (int)minimum,-30,mode==MonitorDisplayR128 ? -23 : -20,-10,-6,(int)maximum };
    for (unsigned index=0;index<sizeof marks/sizeof *marks;++index) {
        int mark=marks[index];
        CGFloat x=NSMinX(track)+NSWidth(track)*(mark-minimum)/(maximum-minimum);
        NSString *label=mark>0 ? [NSString stringWithFormat:@"+%d",mark] : [NSString stringWithFormat:@"%d",mark];
        text(label,NSMakeRect(x-8,NSMinY(rect)+1,16,10),6,0xa0a297,YES,NSTextAlignmentCenter);
    }
}

@implementation MonitorPanel
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self=[super initWithFrame:frame])) {
        self.autoresizesSubviews=NO;
        self.bounds=NSMakeRect(0,0,MonitorPanelWidth,MonitorPanelHeight);
        MonitorResizeHandle *resize=[[MonitorResizeHandle alloc] initWithFrame:NSMakeRect(MonitorPanelWidth-28,0,28,27)];
        [self addSubview:resize];
        _leftVU=_rightVU=_leftLevel=_rightLevel=-60;
        _status=@"待機中";
        _displayMode=MonitorDisplayPeak;
        _integratedLevel=-100;
        _meterSelector=[[MeterSelector alloc] initWithFrame:NSMakeRect(760,52,126,114)];
        _meterSelector.integerValue=_displayMode;
        _meterSelector.accessibilityLabel=@"下段メーターの方式";
        _meterSelector.toolTip=@"VU、PEAK、RMS、EBU R128、PPMを切り替える";
        [self addSubview:_meterSelector];
        _trimKnob=[[VUTrimKnob alloc] initWithFrame:NSMakeRect(665,112,52,52)];
        [self addSubview:_trimKnob];
        _peakMode=[[PanelToggle alloc] initWithFrame:NSMakeRect(635,31,55,63)];
        _referenceMode=[[PanelToggle alloc] initWithFrame:NSMakeRect(692,31,55,63)];
        for (PanelToggle *toggle in @[_peakMode,_referenceMode]) {
            [toggle setButtonType:NSButtonTypeSwitch];
            toggle.bordered=NO;
            [self addSubview:toggle];
        }
        _peakMode.title=@"TP";
        _peakMode.onLabel=@"ON";
        _peakMode.offLabel=@"OFF";
        _peakMode.accessibilityLabel=@"True Peak推定";
        _referenceMode.title=@"0 VU";
        _referenceMode.onLabel=@"−20";
        _referenceMode.offLabel=@"−18";
        _referenceMode.accessibilityLabel=@"校正 −18／−20 dBFS";
    }
    return self;
}
- (void)setFrameSize:(NSSize)size {
    [super setFrameSize:size];
    [self setBoundsSize:NSMakeSize(MonitorPanelWidth,MonitorPanelHeight)];
    self.needsDisplay=YES;
}
- (void)resizeToWidth:(CGFloat)width {
    NSWindow *window=self.window;
    if (!window || !isfinite(width)) return;
    NSScreen *screen=window.screen ?: NSScreen.mainScreen;
    NSRect visible=screen.visibleFrame;
    CGFloat ratio=(CGFloat)MonitorPanelWidth/MonitorPanelHeight;
    CGFloat maximum=MIN(NSWidth(visible),NSHeight(visible)*ratio);
    if (maximum<=0) return;
    width=MIN(maximum,MAX(MonitorPanelWidth*.6,width));
    NSRect frame=window.frame;
    frame.origin.y=NSMaxY(frame)-width/ratio;
    frame.size=NSMakeSize(width,width/ratio);
    frame.origin.x=MIN(NSMaxX(visible)-NSWidth(frame),MAX(NSMinX(visible),NSMinX(frame)));
    frame.origin.y=MIN(NSMaxY(visible)-NSHeight(frame),MAX(NSMinY(visible),NSMinY(frame)));
    [window setFrame:frame display:YES];
}
- (void)setDisplayMode:(MonitorDisplayMode)mode {
    _displayMode=mode;
    self.meterSelector.integerValue=mode;
    self.needsDisplay=YES;
}
- (NSString *)accessibilityLabel { return @"Audio Meter"; }
- (NSString *)accessibilityHelp { return self.status; }
- (BOOL)mouseDownCanMoveWindow { return YES; }
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    NSRect bounds=self.bounds;
    NSImage *image=faceplate();
    NSSize size=image.size;
    // Reuse the same photographed material and glass from the Studio panel.
    NSRect body=NSMakeRect(size.width*445/820,size.height*(43+16*564/213.0)/724,
                           size.width*151/820,size.height*(191*564/213.0)/724);
    NSBezierPath *caseEdge=[NSBezierPath bezierPathWithRoundedRect:bounds xRadius:7 yRadius:7];
    [NSGraphicsContext saveGraphicsState];
    [caseEdge addClip];
    [rgb(0xa6a29a) setFill]; [caseEdge fill];
    [image drawInRect:bounds fromRect:body operation:NSCompositingOperationSourceOver
             fraction:1 respectFlipped:YES hints:nil];
    line(NSMakePoint(4,NSMaxY(bounds)-2),NSMakePoint(NSMaxX(bounds)-4,NSMaxY(bounds)-2),0xddd9d0,1.2);
    line(NSMakePoint(4,2),NSMakePoint(NSMaxX(bounds)-4,2),0x68655f,1.1);
    for (unsigned c=0;c<2;++c) {
        CGFloat windowX=21+c*298;
        [NSGraphicsContext saveGraphicsState];
        NSAffineTransform *transform=[NSAffineTransform transform];
        [transform translateXBy:windowX yBy:59];
        [transform scaleBy:1.6];
        [transform translateXBy:-(c ? 261 : 64) yBy:-90];
        [transform concat];
        NSRect glass=c ? NSMakeRect(261,90,177,86) : NSMakeRect(64,90,180,86);
        NSRect source=NSMakeRect(glass.origin.x*size.width/820,(43+glass.origin.y*564/213.0)*size.height/724,
                                NSWidth(glass)*size.width/820,(NSHeight(glass)*564/213.0)*size.height/724);
        [image drawInRect:glass fromRect:source operation:NSCompositingOperationSourceOver
                 fraction:1 respectFlipped:YES hints:@{NSImageHintInterpolation:@(NSImageInterpolationHigh)}];
        NSRect instrument=c ? NSMakeRect(267,97,165,73) : NSMakeRect(70,97,168,73);
        meter(instrument,c ? @"R" : @"L",c ? self.rightVU : self.leftVU,YES);
        unsigned bit=1u<<c;
        BOOL tp=self.peakMode.state==NSControlStateValueOn;
        BOOL over=tp && (self.overMask&bit);
        lamp(@"CLIP",NSMakePoint(NSMinX(instrument)+5,157),0xf3584b,(self.clipMask&bit)!=0,NO);
        lamp(tp ? @"TP" : @"PEAK",NSMakePoint(NSMaxX(instrument)-10,157),
             over ? 0xf36b50 : 0xe7aa45,over || (self.peakMask&bit),YES);
        [NSGraphicsContext restoreGraphicsState];
        // The photo crops include different amounts of aluminum around the two bezels.
        const CGFloat bezelInsetLeft[]={2.1,1.2}, bezelInsetRight[]={3.1,1.65};
        CGFloat barX=windowX+bezelInsetLeft[c];
        CGFloat barWidth=NSWidth(glass)*1.6-bezelInsetLeft[c]-bezelInsetRight[c];
        monitorLevelBar(NSMakeRect(barX,21,barWidth,25),self.displayMode==MonitorDisplayR128 ? (c ? @"S" : @"M") : (c ? @"R" : @"L"),
            c ? self.rightLevel : self.leftLevel,self.displayMode);
    }
    text(@"AUDIO METER",NSMakeRect(624,181,134,20),14,0x383831,YES,NSTextAlignmentCenter);
    text(@"METER SELECT",NSMakeRect(760,181,126,20),11,0x383831,YES,NSTextAlignmentCenter);
    NSString *modeLabel=monitorDisplayModeName(self.displayMode);
    if (self.displayMode==MonitorDisplayR128)
        modeLabel=self.integratedLevel<=-100 ? @"I  — LUFS" :
            [NSString stringWithFormat:@"I  %.1f LUFS",self.integratedLevel];
    text(modeLabel,NSMakeRect(760,36,126,16),9,0x383831,YES,NSTextAlignmentCenter);
    text(@"INPUT TRIM",NSMakeRect(630,164,122,13),8,0x393a33,YES,NSTextAlignmentCenter);
    text([NSString stringWithFormat:@"%+.1f dB",self.trimKnob.decibels],NSMakeRect(630,100,122,14),
         10,0x393a33,YES,NSTextAlignmentCenter);
    double reference=self.referenceMode.state==NSControlStateValueOn ? VUAlternateReferenceDBFS : VUReferenceDBFS;
    text([NSString stringWithFormat:@"0 VU = %+.1f dBFS",reference-self.trimKnob.decibels],
         NSMakeRect(621,20,140,13),9,0x393a33,YES,NSTextAlignmentCenter);
    [NSGraphicsContext restoreGraphicsState];
}
@end
