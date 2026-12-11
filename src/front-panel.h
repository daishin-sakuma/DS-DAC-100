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
