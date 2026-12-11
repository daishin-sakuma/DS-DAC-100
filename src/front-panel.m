#import "front-panel.h"
#include <math.h>

static NSImage *material(NSString *name) {
    static NSMutableDictionary<NSString *,id> *images;
    if (!images) images=[NSMutableDictionary dictionary];
    id cached=images[name];
    if (!cached) {
        NSURL *url=[[NSBundle mainBundle] URLForResource:name withExtension:@"png"];
        cached=url ? [[NSImage alloc] initWithContentsOfURL:url] : nil;
        images[name]=cached ?: NSNull.null;
    }
    return cached==NSNull.null ? nil : cached;
}

typedef enum { ChassisMetal, VolumeMetal, MeterGlass, SwitchMetal } Material;

static BOOL drawMaterial(Material part,NSRect rect,CGFloat opacity) {
    NSImage *image=material(part==ChassisMetal ? @"Chassis" : @"Hardware");
    if (!image) return NO;
    // Sprite rectangles are measured in pixels from the top left of each plate.
    static const NSRect pixels[]={
        {{0,102},{1731,721}},
        {{4,4},{706,737}},
        {{734,143},{999,472}},
        {{1793,224},{299,310}},
    };
    NSRect source=pixels[part];
    double width=part==ChassisMetal ? 1731 : 2095;
    double height=part==ChassisMetal ? 909 : 751;
    double sx=image.size.width/width,sy=image.size.height/height;
    source.origin.y=(height-NSMaxY(source))*sy;
    source.origin.x*=sx;
    source.size.width*=sx;
    source.size.height*=sy;
    [image drawInRect:rect fromRect:source operation:NSCompositingOperationSourceOver fraction:opacity
       respectFlipped:YES hints:@{NSImageHintInterpolation:@(NSImageInterpolationHigh)}];
    return YES;
}

static NSColor *rgb(unsigned hex) {
    return [NSColor colorWithSRGBRed:((hex>>16)&255)/255.0 green:((hex>>8)&255)/255.0
                                blue:(hex&255)/255.0 alpha:1];
}
static NSBezierPath *rounded(NSRect rect,CGFloat radius) {
    return [NSBezierPath bezierPathWithRoundedRect:rect xRadius:radius yRadius:radius];
}
static void gradient(NSBezierPath *path,unsigned top,unsigned bottom) {
    [[[NSGradient alloc] initWithStartingColor:rgb(top) endingColor:rgb(bottom)] drawInBezierPath:path angle:-90];
}
static void text(NSString *value,NSRect rect,CGFloat size,unsigned color,BOOL mono,NSTextAlignment alignment) {
    NSMutableParagraphStyle *style=[NSMutableParagraphStyle new];
    style.alignment=alignment;
    style.lineBreakMode=NSLineBreakByTruncatingMiddle;
    NSFont *font=mono ? [NSFont monospacedDigitSystemFontOfSize:size weight:NSFontWeightMedium] :
        [NSFont systemFontOfSize:size weight:NSFontWeightSemibold];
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
static void screw(NSPoint p) {
    gradient([NSBezierPath bezierPathWithOvalInRect:NSMakeRect(p.x-5,p.y-5,10,10)],0x707780,0x202328);
    line(NSMakePoint(p.x-2,p.y-2),NSMakePoint(p.x+2,p.y+2),0x191b20,1);
}

@implementation VolumeKnob {
    double _dragY,_dragValue;
}
- (BOOL)acceptsFirstResponder { return self.enabled; }
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self=[super initWithFrame:frame])) {
        _decibels=-24;
        self.enabled=YES;
        [self setAccessibilityElement:YES];
        [self setAccessibilityRole:NSAccessibilitySliderRole];
        [self setAccessibilityLabel:@"PCM 音量"];
        [self setToolTip:@"ドラッグ、スクロール、または矢印キーでPCM音量を調整"];
    }
    return self;
}
- (void)setDecibels:(double)value {
    _decibels=fmax(-60,fmin(0,value));
    [self setNeedsDisplay:YES];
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
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    NSPoint center=NSMakePoint(NSMidX(self.bounds),91);
    for (unsigned i=0;i<=30;++i) {
        double angle=225+i*(-270.0/30);
        line(polar(center,i%5 ? 55 : 52,angle),polar(center,59,angle),i%5 ? 0x626972 : 0xa4aeb9,1);
    }
    NSRect bezel=NSMakeRect(center.x-48,center.y-48,96,96);
    [NSGraphicsContext saveGraphicsState];
    NSShadow *shadow=[NSShadow new];
    shadow.shadowBlurRadius=7;
    shadow.shadowOffset=NSMakeSize(1,-4);
    shadow.shadowColor=[NSColor colorWithWhite:0 alpha:.85];
    [shadow set];
    [rgb(0x090b0e) setFill];
    [[NSBezierPath bezierPathWithOvalInRect:bezel] fill];
    [NSGraphicsContext restoreGraphicsState];
    if (!drawMaterial(VolumeMetal,NSInsetRect(bezel,-1,-1),self.enabled ? 1 : .6)) {
        gradient([NSBezierPath bezierPathWithOvalInRect:bezel],0xacb5bf,0x262c34);
        gradient([NSBezierPath bezierPathWithOvalInRect:NSInsetRect(bezel,2,2)],0x252a31,0x090b0d);
        for (unsigned i=0;i<160;++i) {
            double a=i*360.0/160;
            line(polar(center,38,a),polar(center,44,a),i%2 ? 0x2b3037 : 0x3a4149,0.65);
        }
        gradient([NSBezierPath bezierPathWithOvalInRect:NSInsetRect(bezel,10,10)],0x555e69,0x12161b);
        gradient([NSBezierPath bezierPathWithOvalInRect:NSInsetRect(bezel,12,12)],0x303741,0x151a20);
    }
    double angle=225-(self.decibels+60)/60*270;
    unsigned tint=self.enabled ? 0xb5e8ff : 0x69727b;
    line(polar(center,27,angle),polar(center,38,angle),tint,2.6);
    text(self.enabled ? [NSString stringWithFormat:@"%+.1f dB",self.decibels] : @"DIRECT",
         NSMakeRect(0,8,NSWidth(self.bounds),18),13,tint,YES,NSTextAlignmentCenter);
}
@end

@implementation PanelButton
- (NSSize)intrinsicContentSize { return NSMakeSize(54,38); }
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    NSRect b=self.bounds;
    NSRect cap=NSMakeRect(NSMidX(b)-13,7,26,26);
    BOOL pressed=self.cell.highlighted;
    if (!drawMaterial(SwitchMetal,cap,self.enabled ? (pressed ? .72 : 1) : .5)) {
        gradient([NSBezierPath bezierPathWithOvalInRect:cap],0x667179,0x0b0e10);
    }
    text(self.engraving,NSOffsetRect(cap,0,1),10,self.enabled ? 0xe3edf4 : 0x757d83,
         YES,NSTextAlignmentCenter);
    text(self.title,NSMakeRect(0,0,NSWidth(b),10),8,self.enabled ? 0xbac2c8 : 0x737b82,
         NO,NSTextAlignmentCenter);
}
- (void)setTitle:(NSString *)title {
    [super setTitle:title];
    [self setNeedsDisplay:YES];
}
@end

static double meterAngle(double vu) {
    return 145-(fmax(-20,fmin(3,vu))+20)/23*110;
}
static void meter(NSRect frame,NSString *channel,double level,BOOL active) {
    NSBezierPath *shell=rounded(frame,9);
    BOOL photo=drawMaterial(MeterGlass,frame,1);
    if (!photo) gradient(shell,0x4c5762,0x131b24);
    NSRect face=NSInsetRect(frame,photo ? 19 : 3,photo ? 17 : 3);
    NSBezierPath *glass=rounded(face,7);
    if (!photo) gradient(glass,0x142a41,0x244a68);
    [NSGraphicsContext saveGraphicsState];
    [rounded(NSInsetRect(frame,photo ? 13 : 3,photo ? 12 : 3),7) addClip];
    NSPoint center=NSMakePoint(NSMidX(face),NSMinY(face)+16);
    double radius=NSWidth(face)*(photo ? .36 : .41);
    NSBezierPath *arc=[NSBezierPath bezierPath];
    [arc appendBezierPathWithArcWithCenter:center radius:radius startAngle:35 endAngle:145];
    [rgb(0x658da8) setStroke]; [arc stroke];
    const int marks[]={-20,-10,-7,-5,-3,0,3};
    for (unsigned i=0;i<sizeof marks/sizeof marks[0];++i) {
        int mark=marks[i];
        double a=meterAngle(mark);
        unsigned color=mark>0 ? 0xff9f88 : 0xc1e8fa;
        line(polar(center,radius-7,a),polar(center,radius+2,a),color,1);
        NSPoint position=polar(center,radius+11,a);
        text([NSString stringWithFormat:@"%d",mark],NSMakeRect(position.x-12,position.y-6,24,12),
             8,color,YES,NSTextAlignmentCenter);
    }
    for (int i=-19;i<3;++i) {
        double a=meterAngle(i);
        line(polar(center,radius-3,a),polar(center,radius,a),0x8bbbd4,0.5);
    }
    text(channel,NSMakeRect(NSMinX(face)+10,NSMinY(face)+6,48,15),10,0xb6d5e5,YES,NSTextAlignmentLeft);
    text(@"VU",NSMakeRect(NSMidX(face)-15,NSMinY(face)+35,30,18),12,0xa4d1e7,YES,NSTextAlignmentCenter);
    if (active) {
        NSPoint end=polar(center,radius-3,meterAngle(level));
        line(NSMakePoint(center.x+1,center.y-1),NSMakePoint(end.x+1,end.y-1),0x0d1920,2.1);
        line(center,end,0xf4e9d1,1.25);
    }
    gradient([NSBezierPath bezierPathWithOvalInRect:NSMakeRect(center.x-6,center.y-6,12,12)],0x768b98,0x121f29);
    [NSGraphicsContext restoreGraphicsState];
}

@implementation FrontPanel
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self=[super initWithFrame:frame])) {
        _volume=[[VolumeKnob alloc] initWithFrame:NSMakeRect(536,88,132,164)];
        [self addSubview:_volume];
        _track=@"音源が選択されていません";
        _format=@"DS-DAC-100";
        _transport=@"待機中";
        _leftVU=_rightVU=-20;
    }
    return self;
}
- (BOOL)mouseDownCanMoveWindow { return YES; }
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    NSRect b=self.bounds;
    BOOL photo=drawMaterial(ChassisMetal,b,1);
    if (!photo) {
        for (unsigned i=0;i<2;++i) {
            CGFloat x=i ? NSWidth(b)-151 : 69;
            gradient(rounded(NSMakeRect(x,0,82,19),5),0x333943,0x111418);
        }
    }
    b.origin.y+=14;
    b.size.height-=14;
    [NSGraphicsContext saveGraphicsState];
    [rounded(b,14) addClip];
    NSAffineTransform *feetOffset=[NSAffineTransform transform];
    [feetOffset translateXBy:0 yBy:14];
    [feetOffset concat];
    b.origin.y-=14;
    if (!photo) {
        gradient(rounded(b,14),0x535a62,0x15191d);
        gradient(rounded(NSInsetRect(b,2,2),13),0x292f36,0x0c0f13);
    }
    gradient(rounded(NSMakeRect(14,12,660,45),5),0x1a1d21,0x0d1013);
    [NSGraphicsContext saveGraphicsState];
    NSAffineTransform *offset=[NSAffineTransform transform];
    [offset translateXBy:0 yBy:44];
    [offset concat];
    gradient(rounded(NSMakeRect(15,17,505,272),9),0x424951,0x07090b);
    gradient(rounded(NSMakeRect(17,19,501,268),8),0x0a0d11,0x14191e);
    NSRect display=NSMakeRect(28,206,478,67);
    gradient(rounded(display,4),0x080f12,0x131e24);
    line(NSMakePoint(32,272),NSMakePoint(502,272),0x37444a,0.65);
    text(self.track,NSMakeRect(43,239,448,23),16,0xc8ecfb,NO,NSTextAlignmentLeft);
    text(self.format,NSMakeRect(43,219,270,16),10,0x91bdcf,YES,NSTextAlignmentLeft);
    text(self.transport,NSMakeRect(325,219,166,16),10,0x91bdcf,YES,NSTextAlignmentRight);
    NSRect rail=NSMakeRect(43,212,448,2);
    [rgb(0x2c4755) setFill]; NSRectFill(rail);
    rail.size.width*=fmax(0,fmin(1,self.progress));
    [rgb(0x8cdaed) setFill]; NSRectFill(rail);
    meter(NSMakeRect(28,59,232,132),@"LEFT",self.leftVU,!self.nativeDSD);
    meter(NSMakeRect(274,59,232,132),@"RIGHT",self.rightVU,!self.nativeDSD);
    NSString *caption=self.notice.length ? self.notice :
        (self.nativeDSD ? @"ネイティブ DSD ／ PCMメーターと音量は停止" : @"−18 dBFS（正弦波ピーク） = 0 VU");
    text(caption,
         NSMakeRect(28,30,478,17),10,0x7893a3,YES,NSTextAlignmentCenter);
    text(@"DSDAC STUDIO",NSMakeRect(529,251,145,20),13,0xb7c4ce,NO,NSTextAlignmentCenter);
    text(@"PCM LEVEL",NSMakeRect(536,204,132,18),10,0xaab7c1,YES,NSTextAlignmentCenter);
    if (!photo) { screw(NSMakePoint(13,295)); screw(NSMakePoint(674,295)); }
    [NSGraphicsContext restoreGraphicsState];
    [NSGraphicsContext restoreGraphicsState];
}
@end
