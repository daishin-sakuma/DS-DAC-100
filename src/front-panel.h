#pragma once
#import <AppKit/AppKit.h>

@interface VolumeKnob : NSControl
@property(nonatomic) double decibels;
@end

@interface VUTrimKnob : VolumeKnob
@end

@interface PanelButton : NSButton
@property(copy) NSString *engraving;
@end

@interface PanelToggle : NSButton
@property(copy) NSString *offLabel,*onLabel;
@end

@interface FrontPanel : NSView
@property(readonly) VolumeKnob *volume;
@property(readonly) VUTrimKnob *trimKnob;
@property(copy) NSString *track;
@property(copy) NSString *notice;
@property(copy) NSString *format;
@property(copy) NSString *transport;
@property double leftVU,rightVU,progress;
@property BOOL nativeDSD,postFader,truePeak;
@property NSInteger referenceDBFS;
@property unsigned peakMask,clipMask,overMask;
@end

enum { MonitorPanelWidth=766, MonitorPanelHeight=217 };

// Read-only rack display. The host supplies analysis results, not audio output.
@interface MonitorPanel : NSView
- (void)resizeToWidth:(CGFloat)width;
@property(readonly) VUTrimKnob *trimKnob;
@property(readonly) PanelToggle *peakMode,*referenceMode;
@property(copy) NSString *status;
@property double leftVU,rightVU,leftLevel,rightLevel;
@property unsigned peakMask,clipMask,overMask;
@end
