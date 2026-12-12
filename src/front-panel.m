#import "front-panel.h"
#import "panel-materials.h"
#import "app-language.h"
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

static NSColor *rgb(unsigned hex) {
    return [NSColor colorWithSRGBRed:((hex>>16)&255)/255.0 green:((hex>>8)&255)/255.0
                                blue:(hex&255)/255.0 alpha:1];
}
static NSString *monitorFontName(NSView *view) {
    NSView *parent=view.superview;
    return [parent isKindOfClass:MonitorPanel.class] ? ((MonitorPanel *)parent).displayFontName : nil;
}

static BOOL onBlackCase(NSView *view) {
    for (NSView *v=view;v;v=v.superview)
        if ([v isKindOfClass:MonitorPanel.class]) return ((MonitorPanel *)v).caseFinish==MonitorCaseBlack;
    return NO;
}

// Engraving on the case: dark paint on silver, light paint on black, keeping
// the relative emphasis of each colour.
static unsigned engraved(NSView *view,unsigned color) {
    if (!onBlackCase(view)) return color;
    unsigned result=0;
    for (unsigned shift=0;shift<24;shift+=8) {
        unsigned c=(color>>shift)&255;
        result|=(unsigned)lround(250-c*.82)<<shift;
    }
    return result;
}

static NSFont *panelFont(NSString *name,CGFloat size,BOOL mono) {
    NSFont *font=name.length ? [NSFont fontWithName:name size:size] : nil;
    if (font) return font;
    return mono ? [NSFont monospacedDigitSystemFontOfSize:size weight:NSFontWeightMedium] :
        [NSFont systemFontOfSize:size weight:NSFontWeightMedium];
}

static void text(NSString *fontName,NSString *value,NSRect rect,CGFloat size,unsigned color,BOOL mono,NSTextAlignment alignment) {
    NSMutableParagraphStyle *style=[NSMutableParagraphStyle new];
    style.alignment=alignment;
    style.lineBreakMode=NSLineBreakByTruncatingMiddle;
    NSFont *font=panelFont(fontName,size,mono);
    if (fontName.length && value.length) {
        CGFloat width=[value sizeWithAttributes:@{NSFontAttributeName:font}].width;
        CGFloat height=font.ascender-font.descender+MAX(0,font.leading);
        CGFloat scale=MIN(1,MIN(NSWidth(rect)/MAX(1,width),NSHeight(rect)/MAX(1,height)));
        if (scale<1) font=panelFont(fontName,size*scale,mono);
    }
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
- (double)pointerSensitivity { return 1; }
- (double)scrollDirection { return 1; }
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
    if (self.enabled) [self adjust:_dragValue+(event.locationInWindow.y-_dragY)*0.35*self.pointerSensitivity];
}
- (void)scrollWheel:(NSEvent *)event {
    if (!self.enabled) return;
    double sensitivity=(event.hasPreciseScrollingDeltas ? .15 : 1)*self.pointerSensitivity;
    [self adjust:self.decibels+event.scrollingDeltaY*sensitivity*self.scrollDirection];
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


static double trimDialAngle(double decibels) {
    return 225-270*(decibels-VUTrimMinDB)/(VUTrimMaxDB-VUTrimMinDB);
}

@implementation VUTrimKnob
- (double)scrollDirection {
    return [self.superview isKindOfClass:MonitorPanel.class] ? -1 : [super scrollDirection];
}
- (double)pointerSensitivity {
    return [self.superview isKindOfClass:MonitorPanel.class] ? .7 : [super pointerSensitivity];
}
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
    PMDrawSpunDisc(cap,0);
    BOOL hasDial=[self.superview isKindOfClass:MonitorPanel.class];
    double indexAngle=trimDialAngle(self.decibels);
    double holeAngle=hasDial ? indexAngle-90 :
        -270*(self.decibels-self.defaultDB)/(self.maximumDB-self.minimumDB);
    double radius=NSWidth(cap)/2;
    for (unsigned i=0;i<2;++i) {
        NSPoint hole=polar(center,radius*.43,holeAngle+i*180);
        NSRect recess=NSMakeRect(hole.x-3.1,hole.y-3.1,6.2,6.2);
        NSBezierPath *lip=[NSBezierPath bezierPathWithOvalInRect:recess];
        [[[NSGradient alloc] initWithStartingColor:rgb(0x383631) endingColor:rgb(0xd0ccc0)]
            drawInBezierPath:lip angle:-90];
        NSBezierPath *bore=[NSBezierPath bezierPathWithOvalInRect:NSInsetRect(recess,.75,.75)];
        [[[NSGradient alloc] initWithStartingColor:rgb(0x151412) endingColor:rgb(0x47443c)]
            drawInBezierPath:bore angle:-90];
    }
    if (hasDial) {
        line(polar(center,radius-4,indexAngle),polar(center,radius-1.5,indexAngle),0x38342b,1.15);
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
    text(nil,self.engraving,NSOffsetRect(cap,0,1),8,self.enabled ? 0xe6e4d8 : 0x92918b,YES,NSTextAlignmentCenter);
    text(nil,self.title,NSMakeRect(0,0,NSWidth(b),10),7,0x31312c,NO,NSTextAlignmentCenter);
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
    NSRect hardware=NSMakeRect(width/2-9.5,19,19,33);
    PMDrawToggle(hardware,on,self.enabled,onBlackCase(self));

    unsigned ink=engraved(self,self.enabled ? 0x373630 : 0x716e66);
    if (_keyboardFocus && self.window.firstResponder==self && self.window.keyWindow) {
        NSBezierPath *outline=[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(hardware,1,0)
                                                            xRadius:5 yRadius:5];
        [rgb(engraved(self,0x65615a)) setStroke];
        outline.lineWidth=.7;
        [outline stroke];
    }
    text(monitorFontName(self),self.title,NSMakeRect(0,0,width,10),8,ink,YES,NSTextAlignmentCenter);
    text(monitorFontName(self),self.onLabel,NSMakeRect(0,10,width,10),8,ink,YES,NSTextAlignmentCenter);
    // Below the lever's reach when it is down.
    text(monitorFontName(self),self.offLabel,NSMakeRect(0,54,width,9),8,ink,YES,NSTextAlignmentCenter);
}
@end

// Printing on the meter dial: the factory colours, or the colours chosen in the
// settings, drawn exactly as chosen whatever the lamp colour.
typedef enum { MeterInkScale, MeterInkRed, MeterInkNeedle } MeterInkRole;
static int meterCustomInk[3]={-1,-1,-1};
static const unsigned meterDefaultInk[3]={0x1c1c1c,0xd52d1a,0x0d0d0d};

static unsigned meterInk(unsigned original,MeterInkRole role) {
    return meterCustomInk[role]>=0 ? (unsigned)meterCustomInk[role] : original;
}
static unsigned dialInk(unsigned color) { return meterInk(color,MeterInkScale); }

// Ends of the scale arc, in degrees. A filled meter widens the arc instead of
// lowering the pivot (see meter()).
static double dialLeftAngle=133,dialRightAngle=47;

static double dialAngle(double value,MonitorDisplayMode mode) {
    double travel;
    if (mode==MonitorDisplayVU) {
        travel=vuDeflection(fmin(3,value))/vuDeflection(3);
    } else {
        double low=mode==MonitorDisplayPPM ? -40 : -60;
        double high=mode==MonitorDisplayRMS ? 3 : 0;
        travel=fmin(1,fmax(0,(value-low)/(high-low)));
    }
    return dialLeftAngle-(dialLeftAngle-dialRightAngle)*travel;
}

// `fill` makes the scale as large as the window allows while the pivot stays
// where a real movement would sit: just below the window, inside the meter body
// and clear of the bar window under it. With the pivot fixed, the radius is set by
// the top labels and the arc widens until the end labels reach the sides (up to
// 112 degrees, like a wide-scale VU meter), keeping room for the legend below.
static void meter(NSString *fontName,NSRect face,NSString *channel,double level,BOOL active,MonitorDisplayMode mode,BOOL fill) {
    [NSGraphicsContext saveGraphicsState];
    NSRectClip(face);
    // Place the pivot behind the lower frame. The face clip hides the
    // part of the pointer between the pivot and the bottom of the window.
    double pivotDepth=NSHeight(face)*(fill ? .16 : .17);
    NSPoint center=NSMakePoint(NSMidX(face),NSMinY(face)-pivotDepth);
    double radius=fmin(NSWidth(face)*.46,NSHeight(face)*.77+pivotDepth);
    double k=1;
    dialLeftAngle=133;
    dialRightAngle=47;
    if (fill) {
        // Radius: the arc and its labels reach the top edge.
        double reach=NSMaxY(face)-2.5-center.y;
        k=fmin(1.25,fmax(1,reach/(radius+13)));
        radius=reach-13*k;
        double half=43;
        for (double h=43;h<=56;h+=.25) {
            double a=h*M_PI/180;
            double endHalfWidth=(radius+8*k)*sin(a)+6.5*k;
            double arcEnd=center.y+radius*cos(a);
            if (endHalfWidth>NSWidth(face)/2-3 || arcEnd<NSMinY(face)+18*k) break;
            half=h;
        }
        dialLeftAngle=90+half;
        dialRightAngle=90-half;
    }
    const int vuMarks[]={-20,-10,-7,-5,-3,0,3};
    const int peakMarks[]={-60,-50,-40,-30,-20,-10,0};
    const int rmsMarks[]={-60,-50,-40,-30,-20,-10,3};
    const int loudnessMarks[]={-60,-50,-40,-30,-23,-10,0};
    const int ppmMarks[]={-40,-30,-20,-15,-10,-5,0};
    const int *marks=mode==MonitorDisplayVU ? vuMarks : mode==MonitorDisplayR128 ? loudnessMarks :
        mode==MonitorDisplayRMS ? rmsMarks : mode==MonitorDisplayPPM ? ppmMarks : peakMarks;
    // Red zone for every scale, printed as a heavier band along the arc with its
    // ticks and figures in the same red: over 0 VU on VU and RMS, the top 6 dB on
    // PEAK and PPM, and the -23 LUFS target on EBU R128.
    double zoneLow=0,zoneHigh=3;
    if (mode==MonitorDisplayPeak || mode==MonitorDisplayPPM) { zoneLow=-6; zoneHigh=0; }
    else if (mode==MonitorDisplayR128) { zoneLow=-24; zoneHigh=-22; }
    BOOL (^inZone)(double)=^BOOL(double value) { return value>zoneLow+1e-6 && value<=zoneHigh+1e-6; };
    BOOL (^atEdge)(double)=^BOOL(double value) { return fabs(value-zoneLow)<1e-6 || fabs(value-zoneHigh)<1e-6; };
    unsigned red=meterInk(meterDefaultInk[MeterInkRed],MeterInkRed);
    // The scale line stops where the red band begins, so no dark line shows
    // beside or under it. The band sits on the line's inner edge and grows outward.
    const double lineWidth=.45*k,bandWidth=1.8*k;
    const double zoneLeft=dialAngle(zoneLow,mode),zoneRight=dialAngle(zoneHigh,mode);
    NSBezierPath *arc=[NSBezierPath bezierPath];
    [arc appendBezierPathWithArcWithCenter:center radius:radius startAngle:zoneLeft endAngle:dialLeftAngle];
    if (zoneRight>dialRightAngle+1e-6) {
        [arc moveToPoint:polar(center,radius,dialRightAngle)];
        [arc appendBezierPathWithArcWithCenter:center radius:radius startAngle:dialRightAngle endAngle:zoneRight];
    }
    arc.lineWidth=lineWidth;
    [rgb(dialInk(0x443a2b)) setStroke];
    [arc stroke];
    // Ticks: red inside the zone; at the zone's edge a tick stops at the scale line
    // instead of crossing the band.
    void (^tick)(double,double,double,unsigned,CGFloat)=^(double value,double inner,double outer,unsigned color,CGFloat width) {
        double a=dialAngle(value,mode);
        line(polar(center,radius-inner,a),polar(center,atEdge(value) ? radius : radius+outer,a),color,width);
    };
    for (unsigned i=0;i<7;++i) {
        int mark=marks[i];
        unsigned color=inZone(mark) ? red : dialInk(0x3c382c);
        tick(mark,4*k,k,color,.55*k);
        NSPoint label=polar(center,radius+8*k,dialAngle(mark,mode));
        text(fontName,[NSString stringWithFormat:mark>0 ? @"+%d" : @"%d",mark],
             NSMakeRect(label.x-9*k,label.y-4*k,18*k,10*k),7*k,color,YES,NSTextAlignmentCenter);
    }
    if (mode==MonitorDisplayVU) {
        for (int i=-19;i<3;++i) tick(i,2*k,0,inZone(i) ? red : dialInk(0x625746),.45*k);
        const unsigned percentages[]={20,40,60,80,100};
        for (unsigned i=0;i<5;++i) {
            double a=dialAngle(20*log10(percentages[i]/100.0),mode);
            NSPoint label=polar(center,radius-15*k,a);
            text(fontName,[NSString stringWithFormat:@"%u",percentages[i]],
                 NSMakeRect(label.x-7*k,label.y-3*k,14*k,8*k),5.5*k,dialInk(0x6e614d),YES,NSTextAlignmentCenter);
        }
    } else {
        for (unsigned i=1;i<7;++i) {
            double value=(marks[i-1]+marks[i])*.5;
            tick(value,2*k,0,inZone(value) ? red : dialInk(0x625746),.45*k);
        }
    }
    if (mode==MonitorDisplayRMS) tick(0,4*k,k,dialInk(0x3c382c),.55*k);
    NSBezierPath *zone=[NSBezierPath bezierPath];
    // Run the band half a tick width past its upper end, so the tick there sits
    // fully under it instead of showing a notch beside the band's square end.
    const double overrun=.55*k/2/radius*180/M_PI;
    [zone appendBezierPathWithArcWithCenter:center radius:radius-lineWidth/2+bandWidth/2 startAngle:zoneRight-overrun endAngle:zoneLeft];
    zone.lineWidth=bandWidth;
    zone.lineCapStyle=NSLineCapStyleButt;
    [rgb(red) setStroke];
    [zone stroke];
    text(fontName,channel,NSMakeRect(NSMinX(face)+5,NSMinY(face)+2,26*k,12*k),8*k,dialInk(0x4a4132),YES,NSTextAlignmentLeft);
    NSString *unit=mode==MonitorDisplayVU ? @"VU" : mode==MonitorDisplayR128 ? @"LUFS" : @"dBFS";
    NSString *label=mode==MonitorDisplayVU ? unit : [NSString stringWithFormat:@"%@  ·  %@",monitorDisplayModeName(mode),unit];
    text(fontName,label,NSMakeRect(NSMidX(face)-50*k,NSMinY(face)+11*k,100*k,12*k),8*k,dialInk(0x4a4132),YES,NSTextAlignmentCenter);
    if (active) {
        NSPoint tip=polar(center,radius-1,dialAngle(level,mode));
        line(center,tip,meterInk(meterDefaultInk[MeterInkNeedle],MeterInkNeedle),.85*fmin(1.15,k));
    }
    [NSGraphicsContext restoreGraphicsState];
}

static void drawPanelLine(CTLineRef letters,NSPoint origin) {
    CGContextRef context=NSGraphicsContext.currentContext.CGContext;
    CGContextSaveGState(context);
    CGContextSetTextMatrix(context,CGAffineTransformIdentity);
    CGContextSetTextPosition(context,origin.x,origin.y);
    CTLineDraw(letters,context);
    CGContextRestoreGState(context);
}

static void lamp(NSString *fontName,NSString *name,NSPoint position,unsigned color,BOOL active,BOOL rightCorner) {
    NSRect lens=NSInsetRect(NSMakeRect(position.x,position.y+3,5,5),.4,.4);
    NSPoint middle=NSMakePoint(NSMidX(lens),NSMidY(lens));
    CGFloat radius=NSWidth(lens)/2;
    NSColor *hue=rgb(color);
    NSBezierPath *dome=[NSBezierPath bezierPathWithOvalInRect:lens];
    if (active) {
        // Light falling on the dial: a wide, faint tint around the lamp.
        [[[NSGradient alloc] initWithColorsAndLocations:[hue colorWithAlphaComponent:.14],0.0,
            [hue colorWithAlphaComponent:.05],.45,[hue colorWithAlphaComponent:0],1.0,nil]
            drawFromCenter:middle radius:0 toCenter:middle radius:radius*3.2 options:0];
    }
    // The lamp opening in the dial, as before.
    // When lit, light from inside catches the edge of the opening too.
    [(active ? [rgb(dialInk(0x5c5850)) blendedColorWithFraction:.35 ofColor:hue] : rgb(dialInk(0x5c5850))) setFill];
    [[NSBezierPath bezierPathWithOvalInRect:NSInsetRect(lens,-.5,-.5)] fill];
    if (!active) {
        [rgb(dialInk(0x665d51)) setFill];
        [dome fill];
    } else {
        // A lit lamp is brightest at its centre, where the light saturates
        // toward white, and keeps its full colour toward the edge.
        [NSGraphicsContext saveGraphicsState];
        [dome addClip];
        [[[NSGradient alloc] initWithColorsAndLocations:[hue blendedColorWithFraction:.38 ofColor:NSColor.whiteColor],0.0,
            [hue blendedColorWithFraction:.12 ofColor:NSColor.whiteColor],.5,hue,.85,hue,1.0,nil]
            drawFromCenter:middle radius:0 toCenter:middle radius:radius options:NSGradientDrawsAfterEndingLocation];
        [NSGraphicsContext restoreGraphicsState];
        // Halation: the light bleeds over the edge of the opening.
        [[[NSGradient alloc] initWithColorsAndLocations:[hue colorWithAlphaComponent:.28],0.0,
            [hue colorWithAlphaComponent:.08],.5,[hue colorWithAlphaComponent:0],1.0,nil]
            drawFromCenter:middle radius:radius*.9 toCenter:middle radius:radius*1.6 options:0];
    }
    NSFont *font=panelFont(fontName,5,YES);
    NSAttributedString *label=[[NSAttributedString alloc] initWithString:name
        attributes:@{NSFontAttributeName:font,NSForegroundColorAttributeName:rgb(dialInk(0x3b3831))}];
    CTLineRef letters=CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)label);
    CGRect ink=CTLineGetBoundsWithOptions(letters,kCTLineBoundsUseGlyphPathBounds);
    CGFloat x=rightCorner ? NSMinX(lens)-3.5-CGRectGetMaxX(ink) : NSMaxX(lens)+3.5-CGRectGetMinX(ink);
    // Align the visible capital letters with the lens, rather than the font's line box.
    CGFloat y=NSMidY(lens)-CGRectGetMidY(ink);
    drawPanelLine(letters,NSMakePoint(x,y));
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
        meter(nil,window,c ? @"R" : @"L",c ? self.rightVU : self.leftVU,!self.nativeDSD,MonitorDisplayVU,NO);
        if (self.nativeDSD) continue;
        unsigned bit=1u<<c;
        CGFloat top=NSMaxY(window)-13;
        BOOL over=self.truePeak && (self.overMask&bit);
        lamp(nil,@"CLIP",NSMakePoint(NSMinX(window)+5,top),0xf3584b,(self.clipMask&bit)!=0,NO);
        lamp(nil,self.truePeak ? @"TRUE PEAK" : @"PEAK",NSMakePoint(NSMaxX(window)-10,top),over ? 0xf36b50 : 0xe7aa45,
             over || (self.peakMask&bit),YES);
    }
    text(nil,self.track,NSMakeRect(76,55,351,13),11,0xd0d4c7,NO,NSTextAlignmentLeft);
    text(nil,self.format,NSMakeRect(76,44,155,10),8,0xb1beaf,YES,NSTextAlignmentLeft);
    text(nil,self.transport,NSMakeRect(245,44,181,10),8,0xb1beaf,YES,NSTextAlignmentRight);
    NSRect rail=NSMakeRect(76,43,350,1);
    [rgb(0x444c43) setFill]; NSRectFill(rail);
    rail.size.width*=fmax(0,fmin(1,self.progress));
    [rgb(0xaebdab) setFill]; NSRectFill(rail);
    text(nil,@"DSDAC STUDIO",NSMakeRect(476,180,132,14),10,0x373831,NO,NSTextAlignmentCenter);
    text(nil,@"VOLUME",NSMakeRect(634,179,68,13),8,0x393a33,YES,NSTextAlignmentCenter);
    NSString *level=self.volume.enabled ? [NSString stringWithFormat:@"%+.1f dB",self.volume.decibels] : @"DIRECT";
    text(nil,level,NSMakeRect(621,53,94,13),9,0x34332d,YES,NSTextAlignmentCenter);
    text(nil,@"VU TRIM",NSMakeRect(499,150,86,12),8,0x393a33,YES,NSTextAlignmentCenter);
    double trim=self.trimKnob.decibels;
    NSString *trimLevel=self.trimKnob.enabled ? [NSString stringWithFormat:@"%+.1f dB",trim] : @"DIRECT";
    text(nil,trimLevel,NSMakeRect(499,92,86,12),8,0x393a33,YES,NSTextAlignmentCenter);
    NSString *calibration=[NSString stringWithFormat:@"0 VU = %+.1f dBFS   ·   %@",
        self.referenceDBFS-trim,self.postFader ? @"POST" : @"PRE"];
    NSString *caption=self.notice.length ? self.notice : (self.nativeDSD ? @"DSD DIRECT" : calibration);
    text(nil,caption,NSMakeRect(70,23,365,11),8,0x393a33,NO,NSTextAlignmentLeft);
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
        BOOL black=onBlackCase(self);
        line(NSMakePoint(top.x+1,top.y),NSMakePoint(bottom.x+1,bottom.y),black ? 0x4a4a4a : 0xd3cfc5,.6);
        line(top,bottom,black ? 0x080808 : 0x76736d,.6);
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

static void drawMeterSelectorCap(NSPoint center,NSInteger position) {
    const CGFloat radius=25.5;
    NSRect cap=NSMakeRect(center.x-radius,center.y-radius,2*radius,2*radius);
    // Seen straight on, the side of the knob is hidden behind its face; only a
    // thin bevel ring, concentric with the face, and the shadow on the panel show.
    NSBezierPath *body=[NSBezierPath bezierPathWithOvalInRect:NSInsetRect(cap,-1.1,-1.1)];
    [NSGraphicsContext saveGraphicsState];
    NSShadow *shadow=[NSShadow new];
    shadow.shadowOffset=NSMakeSize(0,-.9);
    shadow.shadowBlurRadius=2.2;
    shadow.shadowColor=[NSColor colorWithWhite:0 alpha:.3];
    [shadow set];
    [rgb(0x5c5a54) setFill];
    [body fill];
    [NSGraphicsContext restoreGraphicsState];
    [[[NSGradient alloc] initWithStartingColor:rgb(0xa9a69d) endingColor:rgb(0x55534c)]
        drawInBezierPath:body angle:-90];
    NSBezierPath *rim=[NSBezierPath bezierPathWithOvalInRect:NSInsetRect(cap,-.35,-.35)];
    [rgb(0x5c5a54) setFill];
    [rim fill];
    PMDrawSpunDisc(cap,0);
    double angle=160-position*35;
    line(polar(center,radius-6,angle),polar(center,radius-2,angle),0x38342b,1.25);
}

// Small trimmer for one component of the meter lamp colour.
@interface LampKnob : VolumeKnob
@property double minimum,maximum,resetValue;
@end

@implementation LampKnob
- (double)minimumDB { return self.minimum; }
- (double)maximumDB { return self.maximum; }
- (double)defaultDB { return self.resetValue; }
- (BOOL)resetsOnDoubleClick { return YES; }
- (double)pointerSensitivity { return (self.maximum-self.minimum)/90; }
- (double)scrollDirection { return -1; }
- (id)accessibilityValue { return @(lround(self.decibels)); }
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    NSRect cap=NSInsetRect(self.bounds,4,4);
    NSPoint center=NSMakePoint(NSMidX(cap),NSMidY(cap));
    NSBezierPath *shadow=[NSBezierPath bezierPathWithOvalInRect:NSOffsetRect(NSInsetRect(cap,-.9,-.9),0,-.6)];
    [[NSColor colorWithWhite:0 alpha:.18] setFill]; [shadow fill];
    NSBezierPath *rim=[NSBezierPath bezierPathWithOvalInRect:NSInsetRect(cap,-.8,-.8)];
    [rgb(0x5c5a54) setFill]; [rim fill];
    PMDrawSpunDisc(cap,0);
    double angle=225-270*(self.decibels-self.minimum)/MAX(1,self.maximum-self.minimum);
    double radius=NSWidth(cap)/2;
    line(polar(center,radius*.3,angle),polar(center,radius-1.1,angle),0x38342b,1);
}
@end

@interface MeterSelector : NSControl
@end

@implementation MeterSelector {
    NSInteger _position;
    NSPoint _pressPoint;
    CGFloat _dragAnchorY,_scrollTravel;
    NSTimeInterval _lastScrollTime;
    BOOL _dragging;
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
    NSInteger bounded=MAX(MonitorDisplayVU,MIN(MonitorDisplayPPM,position));
    if (bounded==_position) return;
    self.integerValue=bounded;
    [self sendAction:self.action to:self.target];
}
- (void)mouseDown:(NSEvent *)event {
    [self.window makeFirstResponder:self];
    _pressPoint=[self convertPoint:event.locationInWindow fromView:nil];
    _dragAnchorY=_pressPoint.y;
    _dragging=NO;
}
- (void)mouseDragged:(NSEvent *)event {
    NSPoint point=[self convertPoint:event.locationInWindow fromView:nil];
    if (hypot(point.x-_pressPoint.x,point.y-_pressPoint.y)>=5) _dragging=YES;
    if (!_dragging) return;

    const CGFloat pointsPerStep=24;
    NSInteger steps=(NSInteger)((point.y-_dragAnchorY)/pointsPerStep);
    if (!steps) return;
    _dragAnchorY+=steps*pointsPerStep;
    [self select:_position+steps];
}
- (void)mouseUp:(NSEvent *)event {
    (void)event;
    if (_dragging) return;
    double x=_pressPoint.x-NSMidX(self.bounds),y=_pressPoint.y-40;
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
    if (event.momentumPhase!=NSEventPhaseNone) return;
    if (event.phase==NSEventPhaseCancelled || event.phase==NSEventPhaseEnded) {
        _scrollTravel=0;
        return;
    }
    CGFloat delta=-event.scrollingDeltaY;
    if (!delta) return;
    if (event.phase==NSEventPhaseBegan || event.timestamp-_lastScrollTime>.35 || delta*_scrollTravel<0)
        _scrollTravel=0;
    _lastScrollTime=event.timestamp;
    _scrollTravel+=event.hasPreciseScrollingDeltas ? delta : copysign(13,delta);
    const CGFloat pointsPerStep=26;
    if (fabs(_scrollTravel)>=pointsPerStep) {
        [self select:_position+(_scrollTravel>0 ? 1 : -1)];
        _scrollTravel=0;
    }
}
- (NSString *)accessibilityValueDescription { return monitorDisplayModeName(_position); }
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    const NSPoint center=NSMakePoint(NSMidX(self.bounds),40);
    NSArray<NSString *> *names=@[@"VU",@"PEAK",@"RMS",@"EBU",@"PPM"];
    // Dots on a circle just outside the knob; each legend sits a fixed small
    // distance beyond its dot, measured to the legend's nearest edge.
    NSFont *font=panelFont(monitorFontName(self),7,YES);
    for (NSInteger i=0;i<5;++i) {
        double angle=(160-i*35)*M_PI/180,dx=cos(angle),dy=sin(angle);
        NSPoint mark=NSMakePoint(center.x+32*dx,center.y+32*dy);
        CGFloat width=[names[i] sizeWithAttributes:@{NSFontAttributeName:font}].width,cap=font.capHeight;
        NSPoint label=NSMakePoint(center.x+38.5*dx+dx*width/2,center.y+38.5*dy+dy*cap/2);
        // Printed on the panel: every position looks the same; only the
        // knob's index line shows the selection.
        [rgb(engraved(self,0x5f5d55)) setFill];
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(mark.x-1,mark.y-1,2,2)] fill];
        // Centre the capitals on `label`: the rect's top lies above the
        // baseline by the ascender.
        CGFloat lineHeight=font.ascender-font.descender;
        CGFloat baseline=label.y-cap/2;
        text(monitorFontName(self),names[i],NSMakeRect(label.x-24,baseline+font.ascender-lineHeight,48,lineHeight),7,
             engraved(self,0x45443d),YES,NSTextAlignmentCenter);
    }
    drawMeterSelectorCap(center,_position);
}
@end

static NSRect monitorDisplayRect(CGFloat x,CGFloat width) {
    return NSMakeRect(x,21,width,25);
}

static const CGFloat monitorMeterScale=1.6;
// The LAMP legend and the three trimmers form one group, centred under the
// selectors and inside the width of the display window below.
static const CGFloat monitorLampY=73.2,monitorLampPitch=44,monitorLampOffset=12;
static const CGFloat monitorMeterX[]={21,319};
static const NSRect monitorMeterGlass[]={{{64,90},{180,86}},{{261,90},{177,86}}};

// Bezel edges inside each glass area, in panel units after scaling. The bar
// windows below share these edges.
static const CGFloat monitorBezelInsetLeft[]={2.1,1.2},monitorBezelInsetRight[]={3.1,1.65};

static NSRect monitorBarRect(unsigned channel) {
    const CGFloat *insetLeft=monitorBezelInsetLeft,*insetRight=monitorBezelInsetRight;
    return monitorDisplayRect(monitorMeterX[channel]+insetLeft[channel],
        NSWidth(monitorMeterGlass[channel])*monitorMeterScale-insetLeft[channel]-insetRight[channel]);
}

// The calibration readout is only as wide as its controls need; the format
// readout keeps the width its two rows of text need. The case ends one window
// gap past the format readout, mirroring the margin on the left.
static const CGFloat monitorCalibrationWidth=130;
static NSRect monitorReadoutRect(unsigned index) {
    NSRect left=monitorBarRect(0),right=monitorBarRect(1);
    CGFloat gap=NSMinX(right)-NSMaxX(left);
    CGFloat nearEdge=NSMaxX(right)+gap;
    if (index==0) return monitorDisplayRect(nearEdge,monitorCalibrationWidth);
    CGFloat x=nearEdge+monitorCalibrationWidth+gap;
    return monitorDisplayRect(x,MonitorPanelWidth-NSMinX(left)-x);
}

// Readouts sit behind black glass in windows cut into the panel, like a tuner dial.
static void monitorDisplayWell(NSRect rect,BOOL black) {
    PMDrawGlassWindow(rect,2.6,black);
}

static void monitorReadoutText(NSString *fontName,NSString *value,NSRect rect,CGFloat fontSize) {
    if (!value.length) return;

    NSFont *font=panelFont(fontName,fontSize,YES);
    NSMutableAttributedString *label=[[NSMutableAttributedString alloc] initWithString:value
        attributes:@{NSFontAttributeName:font,NSForegroundColorAttributeName:rgb(0xd3dbc7)}];
    CTLineRef letters=CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)label);
    CGRect ink=CTLineGetBoundsWithOptions(letters,kCTLineBoundsUseGlyphPathBounds);
    NSRect content=NSInsetRect(rect,4,1);
    CGFloat scale=MIN(NSWidth(content)/MAX(1,CGRectGetWidth(ink)),NSHeight(content)/MAX(1,CGRectGetHeight(ink)));
    if (scale<1) {
        CFRelease(letters);
        [label addAttribute:NSFontAttributeName value:panelFont(fontName,fontSize*scale,YES)
                      range:NSMakeRange(0,label.length)];
        letters=CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)label);
        ink=CTLineGetBoundsWithOptions(letters,kCTLineBoundsUseGlyphPathBounds);
    }
    drawPanelLine(letters,NSMakePoint(NSMidX(rect)-CGRectGetMidX(ink),NSMidY(rect)-CGRectGetMidY(ink)));
    CFRelease(letters);
}

static NSString *monitorFormat(unsigned rate,unsigned bits,BOOL floating) {
    if (!rate) return @"—";
    NSString *frequency=[NSString stringWithFormat:@"%.6g kHz",rate/1000.0];
    if (!bits) return [frequency stringByAppendingString:@" / — bit"];
    return [frequency stringByAppendingFormat:@" / %u-bit%@",bits,floating ? @" float" : @""];
}

static void monitorLevelBar(NSString *fontName,NSRect rect,NSString *channel,double level,MonitorDisplayMode mode,BOOL black) {
    monitorDisplayWell(rect,black);
    text(fontName,channel,NSMakeRect(NSMinX(rect)+6,NSMinY(rect)+9,11,11),8,0xcbcdc0,YES,NSTextAlignmentCenter);
    NSString *unit=mode==MonitorDisplayR128 ? @"LUFS" : mode==MonitorDisplayVU ? @"VU" : @"dBFS";
    text(fontName,unit,NSMakeRect(NSMinX(rect)+3,NSMinY(rect)+1,17,10),5.5,0xa0a297,YES,NSTextAlignmentCenter);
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
        text(fontName,label,NSMakeRect(x-8,NSMinY(rect)+1,16,10),6,0xa0a297,YES,NSTextAlignmentCenter);
    }
}

NSNotificationName const MonitorPanelSettingsDidChangeNotification=@"MonitorPanelSettingsDidChange";

static NSString *const lampDefaultsKeys[]={@"MeterLampHue",@"MeterLampSaturation",@"MeterLampLightness"};

@implementation MonitorPanel {
    MonitorResizeHandle *_resizeHandle;
    LampKnob *_lampKnobs[3];
}
- (PMLampColor)lampColor {
    return (PMLampColor){_lampKnobs[0].decibels,_lampKnobs[1].decibels/100,_lampKnobs[2].decibels/100};
}
- (void)setLampColor:(PMLampColor)color {
    const double values[]={color.hue,color.saturation*100,color.lightness*100};
    for (unsigned i=0;i<3;++i) {
        _lampKnobs[i].decibels=values[i];
        [NSUserDefaults.standardUserDefaults setDouble:_lampKnobs[i].decibels forKey:lampDefaultsKeys[i]];
    }
    self.needsDisplay=YES;
}
- (void)lampChanged:(LampKnob *)sender {
    for (unsigned i=0;i<3;++i)
        if (sender==_lampKnobs[i]) [NSUserDefaults.standardUserDefaults setDouble:sender.decibels forKey:lampDefaultsKeys[i]];
    self.needsDisplay=YES;
    [NSNotificationCenter.defaultCenter postNotificationName:MonitorPanelSettingsDidChangeNotification object:self];
}
- (void)updateLanguage {
    _needleSelector.accessibilityLabel=L(@"Upper needle meter mode",@"上段の針メーターの方式");
    _barSelector.accessibilityLabel=L(@"Lower bar meter mode",@"下段のバーメーターの方式");
    _trimKnob.accessibilityLabel=L(@"VU input gain",@"VU入力ゲイン");
    _trimKnob.accessibilityHelp=L(@"Adjusts the VU display only. Double-click to return to 0 dB.",
                                  @"VU表示のみ調整します。ダブルクリックで0 dBに戻ります。");
    _peakMode.accessibilityLabel=L(@"True Peak estimation",@"True Peak推定");
    _referenceMode.accessibilityLabel=L(@"Calibration −18/−20 dBFS",@"校正 −18／−20 dBFS");
    NSString *const names[]={L(@"Meter lamp hue",@"メーター照明の色相"),L(@"Meter lamp saturation",@"メーター照明の彩度"),
                             L(@"Meter lamp lightness",@"メーター照明の明度")};
    for (unsigned i=0;i<3;++i) {
        _lampKnobs[i].accessibilityLabel=names[i];
        _lampKnobs[i].accessibilityHelp=L(@"Drag, scroll or use the arrow keys. Double-click to reset.",
                                          @"ドラッグ、スクロール、矢印キーで調整。ダブルクリックで初期値。");
    }
    if ([_status isEqualToString:@"待機中"] || [_status isEqualToString:@"Standby"]) _status=L(@"Standby",@"待機中");
}
+ (NSColor *)defaultInkForRole:(NSInteger)role {
    return rgb(meterDefaultInk[MAX(0,MIN(2,role))]);
}
- (void)setScaleInk:(NSColor *)ink { _scaleInk=ink; self.needsDisplay=YES; }
- (void)setRedInk:(NSColor *)ink { _redInk=ink; self.needsDisplay=YES; }
- (void)setNeedleInk:(NSColor *)ink { _needleInk=ink; self.needsDisplay=YES; }
- (void)setCaseFinish:(MonitorCaseFinish)finish {
    _caseFinish=finish;
    self.needsDisplay=YES;
    for (NSView *view in self.subviews) view.needsDisplay=YES;
}
- (void)setDisplayFontName:(NSString *)name {
    _displayFontName=[name copy];
    self.needsDisplay=YES;
    for (NSView *view in self.subviews) view.needsDisplay=YES;
}
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self=[super initWithFrame:frame])) {
        self.autoresizesSubviews=NO;
        self.bounds=NSMakeRect(0,0,MonitorPanelWidth,MonitorPanelHeight);
        _resizeHandle=[[MonitorResizeHandle alloc] initWithFrame:NSMakeRect(MonitorPanelWidth-28,0,28,27)];
        [self addSubview:_resizeHandle];
        _leftVU=_rightVU=_leftLevel=_rightLevel=-60;
        _status=L(@"Standby",@"待機中");
        _displayMode=MonitorDisplayPeak;
        _needleMode=MonitorDisplayVU;
        _leftNeedle=_rightNeedle=-100;
        _integratedLevel=-100;
        CGFloat selectorCenter=NSMidX(monitorReadoutRect(1));
        // Between the top of the display window (46) and the foot of the headings
        // (191.5), the selector group (72 high: knob centre -28 to +44) and the
        // lamp row (16 high) leave three equal gaps of about 19 units.
        NSRect selectorFrame=NSMakeRect(selectorCenter-110,88.4,110,108);
        _needleSelector=[[MeterSelector alloc] initWithFrame:selectorFrame];
        _barSelector=[[MeterSelector alloc] initWithFrame:NSOffsetRect(selectorFrame,NSWidth(selectorFrame),0)];
        _needleSelector.integerValue=_needleMode;
        _barSelector.integerValue=_displayMode;
        [self addSubview:_needleSelector];
        [self addSubview:_barSelector];
        CGFloat calibrationCenter=NSMidX(monitorReadoutRect(0));
        _trimKnob=[[VUTrimKnob alloc] initWithFrame:NSMakeRect(calibrationCenter-26,124,52,52)];
        _trimKnob.toolTip=nil;
        [self addSubview:_trimKnob];
        _peakMode=[[PanelToggle alloc] initWithFrame:NSMakeRect(calibrationCenter-52,55,55,63)];
        _referenceMode=[[PanelToggle alloc] initWithFrame:NSMakeRect(calibrationCenter-3,55,55,63)];
        for (PanelToggle *toggle in @[_peakMode,_referenceMode]) {
            [toggle setButtonType:NSButtonTypeSwitch];
            toggle.bordered=NO;
            [self addSubview:toggle];
        }
        _peakMode.title=@"TP";
        _peakMode.onLabel=@"ON";
        _peakMode.offLabel=@"OFF";
        _referenceMode.title=@"0 VU";
        _referenceMode.onLabel=@"−20";
        _referenceMode.offLabel=@"−18";

        // Lamp colour trimmers, in the free strip under the NEEDLE and BAR selectors.
        NSUserDefaults *defaults=NSUserDefaults.standardUserDefaults;
        const double minimum[]={0,0,25},maximum[]={360,100,90};
        const double reset[]={PMDefaultLampColor.hue,PMDefaultLampColor.saturation*100,PMDefaultLampColor.lightness*100};
        for (unsigned i=0;i<3;++i) {
            LampKnob *knob=[[LampKnob alloc] initWithFrame:NSMakeRect(selectorCenter+monitorLampOffset-11+(i-1.0)*monitorLampPitch,
                                                                      monitorLampY-11,22,22)];
            knob.minimum=minimum[i];
            knob.maximum=maximum[i];
            knob.resetValue=reset[i];
            knob.decibels=[defaults objectForKey:lampDefaultsKeys[i]] ? [defaults doubleForKey:lampDefaultsKeys[i]] : reset[i];
            knob.target=self;
            knob.action=@selector(lampChanged:);
            _lampKnobs[i]=knob;
            [self addSubview:knob];
        }
        [self updateLanguage];
        // The panel imitates hardware: no tooltips pop up over its controls.
        for (NSView *view in self.subviews) view.toolTip=nil;
    }
    return self;
}
- (void)setFrameSize:(NSSize)size {
    [super setFrameSize:size];
    [self setBoundsSize:NSMakeSize(MonitorPanelWidth,MonitorPanelHeight)];
    self.needsDisplay=YES;
}
- (void)setResizeHandleVisible:(BOOL)visible { _resizeHandle.hidden=!visible; }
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
- (void)setNeedleMode:(MonitorDisplayMode)mode {
    _needleMode=mode;
    self.needleSelector.integerValue=mode;
    self.needsDisplay=YES;
}
- (void)setDisplayMode:(MonitorDisplayMode)mode {
    _displayMode=mode;
    self.barSelector.integerValue=mode;
    self.needsDisplay=YES;
}
- (NSString *)accessibilityLabel { return @"Audio Meter"; }
- (NSString *)accessibilityHelp { return self.status; }
- (BOOL)mouseDownCanMoveWindow { return YES; }
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    NSRect bounds=self.bounds;
    NSBezierPath *caseEdge=[NSBezierPath bezierPathWithRoundedRect:bounds xRadius:7 yRadius:7];
    [NSGraphicsContext saveGraphicsState];
    [caseEdge addClip];
    BOOL black=self.caseFinish==MonitorCaseBlack;
    [rgb(black ? 0x1c1c1d : 0xa6a29a) setFill]; [caseEdge fill];
    PMDrawBrushedMetal(bounds,self,black);
    line(NSMakePoint(4,NSMaxY(bounds)-2),NSMakePoint(NSMaxX(bounds)-4,NSMaxY(bounds)-2),black ? 0x3c3c3d : 0xddd9d0,1.2);
    line(NSMakePoint(4,2),NSMakePoint(NSMaxX(bounds)-4,2),black ? 0x050505 : 0x68655f,1.1);
    for (unsigned c=0;c<2;++c) {
        NSRect glass=monitorMeterGlass[c];
        [NSGraphicsContext saveGraphicsState];
        NSAffineTransform *transform=[NSAffineTransform transform];
        [transform translateXBy:monitorMeterX[c] yBy:59];
        [transform scaleBy:monitorMeterScale];
        [transform translateXBy:-NSMinX(glass) yBy:-NSMinY(glass)];
        [transform concat];
        // Measured from the panel photograph: a 4-unit bezel around the dial,
        // 93-176 units high, with the outer edges shared by the bar windows.
        CGFloat outerLeft=NSMinX(glass)+monitorBezelInsetLeft[c]/monitorMeterScale;
        CGFloat outerRight=NSMaxX(glass)-monitorBezelInsetRight[c]/monitorMeterScale;
        NSRect outer=NSMakeRect(outerLeft,93.1,outerRight-outerLeft,82.9);
        NSRect dial=NSMakeRect(outerLeft+4,96.7,outerRight-outerLeft-8.4,75.3);
        PMDrawMeterBezel(outer,dial,[self lampColor],black);
        NSColor *const inks[3]={self.scaleInk,self.redInk,self.needleInk};
        for (unsigned i=0;i<3;++i) {
            NSColor *ink=[inks[i] colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
            meterCustomInk[i]=ink ? (int)((lround(ink.redComponent*255)<<16)|(lround(ink.greenComponent*255)<<8)|lround(ink.blueComponent*255)) : -1;
        }
        NSRect instrument=c ? NSMakeRect(267,97,165,73) : NSMakeRect(70,97,168,73);
        NSString *needleChannel=self.needleMode==MonitorDisplayR128 ? (c ? @"S" : @"M") : (c ? @"R" : @"L");
        double needle=self.needleMode==MonitorDisplayVU ? (c ? self.rightVU : self.leftVU) : (c ? self.rightNeedle : self.leftNeedle);
        meter(self.displayFontName,instrument,needleChannel,needle,YES,self.needleMode,YES);
        unsigned bit=1u<<c;
        BOOL tp=self.peakMode.state==NSControlStateValueOn;
        BOOL over=tp && (self.overMask&bit);
        // Lamps sit in the top corners of the dial window, as far from the top
        // edge as from the side (measured to the outer edge of the lamp rim).
        // lamp() places its 5.2-unit rim at (x-.1, y+2.5).
        const CGFloat lampInset=5.6,lampRim=5.2;
        CGFloat lampY=NSMaxY(dial)-lampInset-lampRim-2.5;
        lamp(self.displayFontName,@"CLIP",NSMakePoint(NSMinX(dial)+lampInset+.1,lampY),0xf3584b,(self.clipMask&bit)!=0,NO);
        lamp(self.displayFontName,tp ? @"TRUE PEAK" : @"PEAK",NSMakePoint(NSMaxX(dial)-lampInset-lampRim+.1,lampY),
             over ? 0xf36b50 : 0xe7aa45,over || (self.peakMask&bit),YES);
        PMDrawMeterGlass(dial,[self lampColor]);
        for (unsigned i=0;i<3;++i) meterCustomInk[i]=-1;
        [NSGraphicsContext restoreGraphicsState];
        monitorLevelBar(self.displayFontName,monitorBarRect(c),self.displayMode==MonitorDisplayR128 ? (c ? @"S" : @"M") : (c ? @"R" : @"L"),
            c ? self.rightLevel : self.leftLevel,self.displayMode,black);
    }
    // Section headings: the tops of their capitals line up with the top of the
    // meter windows' black bezel (93.1 + 82.9 glass units, mapped to the panel).
    const CGFloat windowTop=59+(93.1+82.9-NSMinY(monitorMeterGlass[0]))*monitorMeterScale;
    void (^heading)(NSString *,CGFloat)=^(NSString *title,CGFloat centerX) {
        NSFont *font=panelFont(self.displayFontName,9,YES);
        NSAttributedString *string=[[NSAttributedString alloc] initWithString:title attributes:@{
            NSFontAttributeName:font,NSForegroundColorAttributeName:rgb(engraved(self,0x383831))}];
        CTLineRef letters=CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)string);
        CGRect ink=CTLineGetBoundsWithOptions(letters,kCTLineBoundsUseGlyphPathBounds);
        drawPanelLine(letters,NSMakePoint(centerX-CGRectGetMidX(ink),windowTop-font.capHeight));
        CFRelease(letters);
    };
    heading(@"NEEDLE",NSMidX(self.needleSelector.frame));
    heading(@"BAR",NSMidX(self.barSelector.frame));
    // Lamp legends: capitals centred on the knob's middle, right edge a fixed
    // gap from the knob. LAMP stays within the display window below.
    void (^legend)(NSString *,CGFloat,CGFloat)=^(NSString *title,CGFloat right,CGFloat middle) {
        NSFont *font=panelFont(self.displayFontName,6.5,YES);
        NSAttributedString *string=[[NSAttributedString alloc] initWithString:title attributes:@{
            NSFontAttributeName:font,NSForegroundColorAttributeName:rgb(engraved(self,0x45443d))}];
        CTLineRef letters=CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)string);
        CGRect ink=CTLineGetBoundsWithOptions(letters,kCTLineBoundsUseGlyphPathBounds);
        drawPanelLine(letters,NSMakePoint(right-CGRectGetMaxX(ink),middle-font.capHeight/2));
        CFRelease(letters);
    };
    NSString *const lampLetters[]={@"H",@"S",@"L"};
    for (unsigned i=0;i<3;++i) {
        NSRect knob=_lampKnobs[i].frame;
        legend(lampLetters[i],NSMinX(knob)-1.5,NSMidY(knob));
    }
    NSRect firstKnob=_lampKnobs[0].frame;
    legend(@"LAMP",NSMinX(firstKnob)-11,NSMidY(firstKnob));
    NSRect formatWindow=monitorReadoutRect(1);
    monitorDisplayWell(formatWindow,black);
    NSString *device=[@"DEVICE  " stringByAppendingString:monitorFormat(self.deviceRate,self.deviceBits,self.deviceFloat)];
    NSString *stream=[self.measuresUSB ? @"USB     " : @"CAPTURE "
        stringByAppendingString:self.sampleRate ? monitorFormat(self.sampleRate,self.sampleBits,!self.measuresUSB) : @"STANDBY"];
    const CGFloat rowHeight=9,fontSize=7.5;
    CGFloat top=NSMidY(formatWindow)+rowHeight;
    NSRect row=NSMakeRect(NSMinX(formatWindow),top-rowHeight,NSWidth(formatWindow),rowHeight);
    monitorReadoutText(self.displayFontName,device,row,fontSize);
    row.origin.y-=rowHeight;
    monitorReadoutText(self.displayFontName,stream,row,fontSize);
    heading(@"INPUT TRIM / dB",NSMidX(self.trimKnob.frame));
    NSPoint trimCenter=NSMakePoint(NSMidX(self.trimKnob.frame),NSMidY(self.trimKnob.frame));
    for (int db=VUTrimMinDB;db<=VUTrimMaxDB;db+=3) {
        double angle=trimDialAngle(db);
        BOOL major=db%6==0;
        line(polar(trimCenter,21,angle),polar(trimCenter,major ? 25 : 23,angle),
             engraved(self,0x555247),major ? .70 : .45);
        if (major) {
            NSPoint label=polar(trimCenter,31,angle);
            NSString *value=[NSString stringWithFormat:db>0 ? @"+%d" : @"%d",db];
            text(self.displayFontName,value,NSMakeRect(label.x-9,label.y-4,18,8),
                 6.5,engraved(self,0x393a33),YES,NSTextAlignmentCenter);
        }
    }
    double reference=self.referenceMode.state==NSControlStateValueOn ? VUAlternateReferenceDBFS : VUReferenceDBFS;
    NSString *calibration=[NSString stringWithFormat:@"0 VU = %+.1f dBFS",reference-self.trimKnob.decibels];
    NSRect calibrationWindow=monitorReadoutRect(0);
    monitorDisplayWell(calibrationWindow,black);
    // With EBU R128 on the needles or the bars, the integrated loudness takes a
    // second row here, matching the two rows of the format window.
    if (self.needleMode==MonitorDisplayR128 || self.displayMode==MonitorDisplayR128) {
        NSString *integrated=self.integratedLevel<=-100 ? @"I  —  LUFS" :
            [NSString stringWithFormat:@"I  %.1f LUFS",self.integratedLevel];
        const CGFloat calibrationRow=9;
        NSRect upper=NSMakeRect(NSMinX(calibrationWindow),NSMidY(calibrationWindow),NSWidth(calibrationWindow),calibrationRow);
        NSRect lower=NSOffsetRect(upper,0,-calibrationRow);
        monitorReadoutText(self.displayFontName,calibration,upper,7.5);
        monitorReadoutText(self.displayFontName,integrated,lower,7.5);
    } else {
        monitorReadoutText(self.displayFontName,calibration,calibrationWindow,9);
    }
    [NSGraphicsContext restoreGraphicsState];
}
@end
