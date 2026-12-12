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
static NSString *monitorFontName(NSView *view) {
    NSView *parent=view.superview;
    return [parent isKindOfClass:MonitorPanel.class] ? ((MonitorPanel *)parent).displayFontName : nil;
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

static void drawMachinedCap(NSRect cap) {
    [NSGraphicsContext saveGraphicsState];
    [[NSBezierPath bezierPathWithOvalInRect:cap] addClip];
    NSImage *image=faceplate();
    NSSize size=image.size;
    // Fit the luminance gradients around the turning marks to their shared center.
    // The measured point is (1775.55, 357.70) from the top of the source image.
    NSPoint textureCenter=NSMakePoint(size.width*1775.55/2172,size.height*(724-357.70)/724);
    NSSize crop=NSMakeSize(size.width*216/2172,size.height*216/724);
    NSRect source=NSMakeRect(textureCenter.x-crop.width/2,textureCenter.y-crop.height/2,
                             crop.width,crop.height);
    [image drawInRect:cap fromRect:source operation:NSCompositingOperationSourceOver
             fraction:1 respectFlipped:YES hints:@{NSImageHintInterpolation:@(NSImageInterpolationHigh)}];
    [NSGraphicsContext restoreGraphicsState];
}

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
    drawMachinedCap(cap);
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
    text(monitorFontName(self),self.title,NSMakeRect(0,0,width,10),8,ink,YES,NSTextAlignmentCenter);
    text(monitorFontName(self),self.onLabel,NSMakeRect(0,10,width,10),8,ink,YES,NSTextAlignmentCenter);
    text(monitorFontName(self),self.offLabel,NSMakeRect(0,52,width,10),8,ink,YES,NSTextAlignmentCenter);
}
@end

static const double dialLeftAngle=133,dialRightAngle=47;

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

static void meter(NSString *fontName,NSRect face,NSString *channel,double level,BOOL active,MonitorDisplayMode mode) {
    [NSGraphicsContext saveGraphicsState];
    NSRectClip(face);
    // Place the pivot behind the lower frame. The face clip hides the
    // part of the pointer between the pivot and the bottom of the window.
    double pivotDepth=NSHeight(face)*.17;
    NSPoint center=NSMakePoint(NSMidX(face),NSMinY(face)-pivotDepth);
    double radius=fmin(NSWidth(face)*.46,NSHeight(face)*.77+pivotDepth);
    NSBezierPath *arc=[NSBezierPath bezierPath];
    [arc appendBezierPathWithArcWithCenter:center radius:radius startAngle:dialRightAngle endAngle:dialLeftAngle];
    [arc setLineWidth:.45]; [rgb(0x443a2b) setStroke]; [arc stroke];
    const int vuMarks[]={-20,-10,-7,-5,-3,0,3};
    const int peakMarks[]={-60,-50,-40,-30,-20,-10,0};
    const int rmsMarks[]={-60,-50,-40,-30,-20,-10,3};
    const int loudnessMarks[]={-60,-50,-40,-30,-23,-10,0};
    const int ppmMarks[]={-40,-30,-20,-15,-10,-5,0};
    const int *marks=mode==MonitorDisplayVU ? vuMarks : mode==MonitorDisplayR128 ? loudnessMarks :
        mode==MonitorDisplayRMS ? rmsMarks : mode==MonitorDisplayPPM ? ppmMarks : peakMarks;
    for (unsigned i=0;i<7;++i) {
        int mark=marks[i];
        double a=dialAngle(mark,mode);
        unsigned color=(mark>0 || (mode==MonitorDisplayR128 && mark==-23)) ? 0x75422e : 0x3c382c;
        line(polar(center,radius-4,a),polar(center,radius+1,a),color,.55);
        NSPoint label=polar(center,radius+8,a);
        text(fontName,[NSString stringWithFormat:mark>0 ? @"+%d" : @"%d",mark],
             NSMakeRect(label.x-9,label.y-4,18,10),7,color,YES,NSTextAlignmentCenter);
    }
    if (mode==MonitorDisplayVU) {
        for (int i=-19;i<3;++i) {
            double a=dialAngle(i,mode);
            line(polar(center,radius-2,a),polar(center,radius,a),0x625746,.45);
        }
        const unsigned percentages[]={20,40,60,80,100};
        for (unsigned i=0;i<5;++i) {
            double a=dialAngle(20*log10(percentages[i]/100.0),mode);
            NSPoint label=polar(center,radius-15,a);
            text(fontName,[NSString stringWithFormat:@"%u",percentages[i]],
                 NSMakeRect(label.x-7,label.y-3,14,8),5.5,0x6e614d,YES,NSTextAlignmentCenter);
        }
    } else {
        for (unsigned i=1;i<7;++i) {
            double a=dialAngle((marks[i-1]+marks[i])*.5,mode);
            line(polar(center,radius-2,a),polar(center,radius,a),0x625746,.45);
        }
    }
    if (mode==MonitorDisplayRMS) {
        double a=dialAngle(0,mode);
        line(polar(center,radius-4,a),polar(center,radius+1,a),0x3c382c,.55);
    }
    text(fontName,channel,NSMakeRect(NSMinX(face)+5,NSMinY(face)+2,26,12),8,0x4a4132,YES,NSTextAlignmentLeft);
    NSString *unit=mode==MonitorDisplayVU ? @"VU" : mode==MonitorDisplayR128 ? @"LUFS" : @"dBFS";
    NSString *label=mode==MonitorDisplayVU ? unit : [NSString stringWithFormat:@"%@  ·  %@",monitorDisplayModeName(mode),unit];
    text(fontName,label,NSMakeRect(NSMidX(face)-50,NSMinY(face)+11,100,12),8,0x4a4132,YES,NSTextAlignmentCenter);
    if (active) {
        NSPoint tip=polar(center,radius-1,dialAngle(level,mode));
        line(center,tip,0x3a3024,.85);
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
    [rgb(0x5c5850) setFill];
    [[NSBezierPath bezierPathWithOvalInRect:NSInsetRect(lens,-.5,-.5)] fill];
    [rgb(active ? color : 0x665d51) setFill];
    [[NSBezierPath bezierPathWithOvalInRect:lens] fill];
    NSFont *font=panelFont(fontName,5,YES);
    NSAttributedString *label=[[NSAttributedString alloc] initWithString:name
        attributes:@{NSFontAttributeName:font,NSForegroundColorAttributeName:rgb(0x3b3831)}];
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
        meter(nil,window,c ? @"R" : @"L",c ? self.rightVU : self.leftVU,!self.nativeDSD,MonitorDisplayVU);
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

static void drawMeterSelectorCap(NSPoint center,NSInteger position) {
    const CGFloat radius=25.5;
    NSRect cap=NSMakeRect(center.x-radius,center.y-radius,2*radius,2*radius);
    NSRect sidewall=NSInsetRect(NSOffsetRect(cap,0,-1.15),-1.25,-1.25);
    NSBezierPath *body=[NSBezierPath bezierPathWithOvalInRect:sidewall];
    [NSGraphicsContext saveGraphicsState];
    NSShadow *shadow=[NSShadow new];
    shadow.shadowOffset=NSMakeSize(.55,-1.1);
    shadow.shadowBlurRadius=1.7;
    shadow.shadowColor=[NSColor colorWithWhite:0 alpha:.32];
    [shadow set];
    [rgb(0x5c5a54) setFill];
    [body fill];
    [NSGraphicsContext restoreGraphicsState];

    [[[NSGradient alloc] initWithStartingColor:rgb(0xbcb9af) endingColor:rgb(0x5d5a52)]
        drawInBezierPath:body angle:-65];
    NSBezierPath *rim=[NSBezierPath bezierPathWithOvalInRect:NSInsetRect(cap,-.65,-.65)];
    [rgb(0x5c5a54) setFill];
    [rim fill];
    drawMachinedCap(cap);
    double angle=160-position*35;
    line(polar(center,radius-6,angle),polar(center,radius-2,angle),0x38342b,1.25);
}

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
    for (NSInteger i=0;i<5;++i) {
        double angle=(160-i*35)*M_PI/180;
        NSPoint mark=NSMakePoint(center.x+32*cos(angle),center.y+34*sin(angle));
        NSPoint label=NSMakePoint(center.x+47*cos(angle),center.y+52*sin(angle));
        [rgb(i==_position ? 0x403a2c : 0x76746b) setFill];
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(mark.x-1,mark.y-1,2,2)] fill];
        text(monitorFontName(self),names[i],NSMakeRect(label.x-22,label.y-5,44,12),i==_position ? 8 : 7,
             i==_position ? 0x24231d : 0x59564e,YES,NSTextAlignmentCenter);
    }
    drawMeterSelectorCap(center,_position);
}
@end

static NSRect monitorDisplayRect(CGFloat x,CGFloat width) {
    return NSMakeRect(x,21,width,25);
}

static const CGFloat monitorMeterScale=1.6;
static const CGFloat monitorMeterX[]={21,319};
static const NSRect monitorMeterGlass[]={{{64,90},{180,86}},{{261,90},{177,86}}};

static NSRect monitorBarRect(unsigned channel) {
    // The two photo crops have different amounts of aluminum outside the bezel.
    const CGFloat insetLeft[]={2.1,1.2},insetRight[]={3.1,1.65};
    return monitorDisplayRect(monitorMeterX[channel]+insetLeft[channel],
        NSWidth(monitorMeterGlass[channel])*monitorMeterScale-insetLeft[channel]-insetRight[channel]);
}

static NSRect monitorReadoutRect(unsigned index) {
    NSRect left=monitorBarRect(0),right=monitorBarRect(1);
    CGFloat gap=NSMinX(right)-NSMaxX(left);
    CGFloat nearEdge=NSMaxX(right)+gap;
    CGFloat farEdge=MonitorPanelWidth-NSMinX(left);
    CGFloat width=(farEdge-nearEdge-gap)/2;
    return monitorDisplayRect(nearEdge+index*(width+gap),width);
}

static void monitorDisplayWell(NSRect rect) {
    NSBezierPath *well=[NSBezierPath bezierPathWithRoundedRect:rect xRadius:3 yRadius:3];
    [[[NSGradient alloc] initWithStartingColor:rgb(0x1b1d19) endingColor:rgb(0x30332d)]
        drawInBezierPath:well angle:-90];
    [rgb(0x53544b) setStroke];
    well.lineWidth=.55;
    [well stroke];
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

static void monitorLevelBar(NSString *fontName,NSRect rect,NSString *channel,double level,MonitorDisplayMode mode) {
    monitorDisplayWell(rect);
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

@implementation MonitorPanel {
    MonitorResizeHandle *_resizeHandle;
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
        _status=@"待機中";
        _displayMode=MonitorDisplayPeak;
        _needleMode=MonitorDisplayVU;
        _leftNeedle=_rightNeedle=-100;
        _integratedLevel=-100;
        CGFloat selectorCenter=NSMidX(monitorReadoutRect(1));
        NSRect selectorFrame=NSMakeRect(selectorCenter-110,68,110,108);
        _needleSelector=[[MeterSelector alloc] initWithFrame:selectorFrame];
        _barSelector=[[MeterSelector alloc] initWithFrame:NSOffsetRect(selectorFrame,NSWidth(selectorFrame),0)];
        _needleSelector.integerValue=_needleMode;
        _barSelector.integerValue=_displayMode;
        _needleSelector.accessibilityLabel=@"上段の針メーターの方式";
        _barSelector.accessibilityLabel=@"下段のバーメーターの方式";
        [self addSubview:_needleSelector];
        [self addSubview:_barSelector];
        CGFloat calibrationCenter=NSMidX(monitorReadoutRect(0));
        _trimKnob=[[VUTrimKnob alloc] initWithFrame:NSMakeRect(calibrationCenter-26,117,52,52)];
        _trimKnob.toolTip=nil;
        _trimKnob.accessibilityHelp=@"VU表示のみ調整します。ダブルクリックで0 dBに戻ります。";
        [self addSubview:_trimKnob];
        _peakMode=[[PanelToggle alloc] initWithFrame:NSMakeRect(calibrationCenter-56,50,55,63)];
        _referenceMode=[[PanelToggle alloc] initWithFrame:NSMakeRect(calibrationCenter+1,50,55,63)];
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
        NSRect glass=monitorMeterGlass[c];
        [NSGraphicsContext saveGraphicsState];
        NSAffineTransform *transform=[NSAffineTransform transform];
        [transform translateXBy:monitorMeterX[c] yBy:59];
        [transform scaleBy:monitorMeterScale];
        [transform translateXBy:-NSMinX(glass) yBy:-NSMinY(glass)];
        [transform concat];
        NSRect source=NSMakeRect(glass.origin.x*size.width/820,(43+glass.origin.y*564/213.0)*size.height/724,
                                NSWidth(glass)*size.width/820,(NSHeight(glass)*564/213.0)*size.height/724);
        [image drawInRect:glass fromRect:source operation:NSCompositingOperationSourceOver
                 fraction:1 respectFlipped:YES hints:@{NSImageHintInterpolation:@(NSImageInterpolationHigh)}];
        NSRect instrument=c ? NSMakeRect(267,97,165,73) : NSMakeRect(70,97,168,73);
        NSString *needleChannel=self.needleMode==MonitorDisplayR128 ? (c ? @"S" : @"M") : (c ? @"R" : @"L");
        double needle=self.needleMode==MonitorDisplayVU ? (c ? self.rightVU : self.leftVU) : (c ? self.rightNeedle : self.leftNeedle);
        meter(self.displayFontName,instrument,needleChannel,needle,YES,self.needleMode);
        unsigned bit=1u<<c;
        BOOL tp=self.peakMode.state==NSControlStateValueOn;
        BOOL over=tp && (self.overMask&bit);
        lamp(self.displayFontName,@"CLIP",NSMakePoint(NSMinX(instrument)+5,157),0xf3584b,(self.clipMask&bit)!=0,NO);
        lamp(self.displayFontName,tp ? @"TRUE PEAK" : @"PEAK",NSMakePoint(NSMaxX(instrument)-10,157),
             over ? 0xf36b50 : 0xe7aa45,over || (self.peakMask&bit),YES);
        [NSGraphicsContext restoreGraphicsState];
        monitorLevelBar(self.displayFontName,monitorBarRect(c),self.displayMode==MonitorDisplayR128 ? (c ? @"S" : @"M") : (c ? @"R" : @"L"),
            c ? self.rightLevel : self.leftLevel,self.displayMode);
    }
    const CGFloat headingY=178,headingHeight=15;
    text(self.displayFontName,@"NEEDLE",NSMakeRect(NSMinX(self.needleSelector.frame),headingY,
        NSWidth(self.needleSelector.frame),headingHeight),9,0x383831,YES,NSTextAlignmentCenter);
    text(self.displayFontName,@"BAR",NSMakeRect(NSMinX(self.barSelector.frame),headingY,
        NSWidth(self.barSelector.frame),headingHeight),9,0x383831,YES,NSTextAlignmentCenter);
    NSRect formatWindow=monitorReadoutRect(1);
    monitorDisplayWell(formatWindow);
    NSString *device=[@"DEVICE  " stringByAppendingString:monitorFormat(self.deviceRate,self.deviceBits,self.deviceFloat)];
    NSString *stream=[self.measuresUSB ? @"USB     " : @"CAPTURE "
        stringByAppendingString:self.sampleRate ? monitorFormat(self.sampleRate,self.sampleBits,!self.measuresUSB) : @"STANDBY"];
    BOOL showsLoudness=self.needleMode==MonitorDisplayR128 || self.displayMode==MonitorDisplayR128;
    CGFloat rowHeight=showsLoudness ? 7 : 9;
    CGFloat fontSize=showsLoudness ? 6.5 : 7.5;
    NSUInteger rowCount=showsLoudness ? 3 : 2;
    CGFloat top=NSMidY(formatWindow)+rowCount*rowHeight/2;
    NSRect row=NSMakeRect(NSMinX(formatWindow),top-rowHeight,NSWidth(formatWindow),rowHeight);
    monitorReadoutText(self.displayFontName,device,row,fontSize);
    row.origin.y-=rowHeight;
    monitorReadoutText(self.displayFontName,stream,row,fontSize);
    if (showsLoudness) {
        NSString *integrated=self.integratedLevel<=-100 ? @"I  — LUFS" :
            [NSString stringWithFormat:@"I  %.1f LUFS",self.integratedLevel];
        row.origin.y-=rowHeight;
        monitorReadoutText(self.displayFontName,integrated,row,fontSize);
    }
    text(self.displayFontName,@"INPUT TRIM / dB",NSMakeRect(NSMidX(self.trimKnob.frame)-61,headingY,
        122,headingHeight),9,0x383831,YES,NSTextAlignmentCenter);
    NSPoint trimCenter=NSMakePoint(NSMidX(self.trimKnob.frame),NSMidY(self.trimKnob.frame));
    for (int db=VUTrimMinDB;db<=VUTrimMaxDB;db+=3) {
        double angle=trimDialAngle(db);
        BOOL major=db%6==0;
        line(polar(trimCenter,21,angle),polar(trimCenter,major ? 25 : 23,angle),
             0x555247,major ? .70 : .45);
        if (major) {
            NSPoint label=polar(trimCenter,31,angle);
            NSString *value=[NSString stringWithFormat:db>0 ? @"+%d" : @"%d",db];
            text(self.displayFontName,value,NSMakeRect(label.x-9,label.y-4,18,8),
                 6.5,0x393a33,YES,NSTextAlignmentCenter);
        }
    }
    double reference=self.referenceMode.state==NSControlStateValueOn ? VUAlternateReferenceDBFS : VUReferenceDBFS;
    NSString *calibration=[NSString stringWithFormat:@"0 VU = %+.1f dBFS",reference-self.trimKnob.decibels];
    NSRect calibrationWindow=monitorReadoutRect(0);
    monitorDisplayWell(calibrationWindow);
    monitorReadoutText(self.displayFontName,calibration,calibrationWindow,9);
    [NSGraphicsContext restoreGraphicsState];
}
@end
