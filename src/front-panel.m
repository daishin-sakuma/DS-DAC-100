#import "front-panel.h"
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

@implementation PanelToggle
- (NSSize)intrinsicContentSize { return NSMakeSize(45,55); }
- (BOOL)isFlipped { return YES; }
- (void)setState:(NSControlStateValue)state {
    [super setState:state];
    [self setNeedsDisplay:YES];
}
- (void)setEnabled:(BOOL)enabled {
    [super setEnabled:enabled];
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
    if (y>=21 && y<=43) { [super mouseDown:event]; return; }
    [self.window makeFirstResponder:self];
    [self selectUpperPosition:y<21];
}
- (void)keyDown:(NSEvent *)event {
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
    NSPoint center=NSMakePoint(width/2,32);
    NSRect collarBounds=NSMakeRect(center.x-8.5,center.y-8.5,17,17);
    NSBezierPath *gasket=[NSBezierPath bezierPathWithOvalInRect:NSInsetRect(collarBounds,-.8,-.8)];
    [rgb(0x3b3a36) setFill]; [gasket fill];

    // A shallow knurled retaining nut, with a separate cup and pivot underneath the lever.
    NSBezierPath *collar=[NSBezierPath bezierPath];
    for (unsigned i=0;i<48;++i) {
        NSPoint p=polar(center,i%2 ? 7.8 : 8.5,i*360.0/48);
        if (i) [collar lineToPoint:p]; else [collar moveToPoint:p];
    }
    [collar closePath];
    [[[NSGradient alloc] initWithStartingColor:rgb(0xe4e0d6) endingColor:rgb(0x77756e)]
         drawInBezierPath:collar angle:90];
    NSBezierPath *seat=[NSBezierPath bezierPathWithOvalInRect:NSInsetRect(collarBounds,2.1,2.1)];
    [[[NSGradient alloc] initWithStartingColor:rgb(0x504f48) endingColor:rgb(0xd9d4c8)]
         drawInBezierPath:seat angle:90];
    NSBezierPath *cup=[NSBezierPath bezierPathWithOvalInRect:NSInsetRect(collarBounds,3.5,3.5)];
    [rgb(0x35342f) setFill]; [cup fill];

    // Flipped view: the positive/front-panel ON position points toward the top.
    CGFloat direction=on ? -1 : 1;
    NSRect leverBounds=NSMakeRect(center.x-3.25,center.y+(on ? -11 : -2),6.5,13);
    NSBezierPath *lever=[NSBezierPath bezierPathWithRoundedRect:leverBounds xRadius:3.2 yRadius:3.2];
    [NSGraphicsContext saveGraphicsState];
    NSShadow *shadow=[NSShadow new];
    shadow.shadowColor=[NSColor colorWithWhite:0 alpha:.5];
    shadow.shadowBlurRadius=2;
    shadow.shadowOffset=NSMakeSize(.7,-1.2);
    [shadow set];
    [rgb(0x66645c) setFill]; [lever fill];
    [NSGraphicsContext restoreGraphicsState];
    [[[NSGradient alloc] initWithStartingColor:rgb(self.enabled ? 0xe8e5dc : 0xc3bfb5)
                                   endingColor:rgb(0x89867d)] drawInBezierPath:lever angle:90];
    NSRect tip=NSMakeRect(center.x-2.8,center.y+direction*8.2-2.8,5.6,5.6);
    [[[NSGradient alloc] initWithStartingColor:rgb(0xf0ede3) endingColor:rgb(0xa9a69a)]
         drawInBezierPath:[NSBezierPath bezierPathWithOvalInRect:tip] angle:65];

    unsigned ink=self.enabled ? 0x373630 : 0x716e66;
    if (self.window.firstResponder==self && self.window.keyWindow) {
        [NSGraphicsContext saveGraphicsState];
        NSSetFocusRingStyle(NSFocusRingOnly);
        [gasket fill];
        [NSGraphicsContext restoreGraphicsState];
    }
    text(self.title,NSMakeRect(0,0,width,10),8,ink,YES,NSTextAlignmentCenter);
    text(self.onLabel,NSMakeRect(0,10,width,10),8,ink,YES,NSTextAlignmentCenter);
    text(self.offLabel,NSMakeRect(0,44,width,10),8,ink,YES,NSTextAlignmentCenter);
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

static void lamp(NSString *name,NSPoint position,unsigned color,BOOL active) {
    NSRect lens=NSMakeRect(position.x,position.y+3,5,5);
    [rgb(0x5c5850) setFill];
    [[NSBezierPath bezierPathWithOvalInRect:NSInsetRect(lens,-.7,-.7)] fill];
    [rgb(active ? color : 0x665d51) setFill];
    [[NSBezierPath bezierPathWithOvalInRect:lens] fill];
    text(name,NSMakeRect(position.x+9,position.y,31,11),7.5,0x3b3831,YES,NSTextAlignmentLeft);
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
    meter(NSMakeRect(70,97,168,73),@"L",self.leftVU,!self.nativeDSD);
    meter(NSMakeRect(267,97,165,73),@"R",self.rightVU,!self.nativeDSD);
    if (!self.nativeDSD) for (unsigned c=0;c<2;++c) {
        unsigned bit=1u<<c;
        CGFloat x=c ? 272 : 75;
        BOOL over=self.truePeak && (self.overMask&bit);
        lamp(self.truePeak ? @"TP" : @"PEAK",NSMakePoint(x,81),over ? 0xf36b50 : 0xe7aa45,
             over || (self.peakMask&bit));
        lamp(@"CLIP",NSMakePoint(x+48,81),0xf3584b,(self.clipMask&bit)!=0);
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
