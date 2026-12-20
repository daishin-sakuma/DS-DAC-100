#pragma once
// The settings panel's controls, drawn in the panel's palette (panel-theme.h).
#import <AppKit/AppKit.h>
#import "panel-theme.h"

@interface PanelButton : NSButton
@property NSDictionary *setting;
@property NSInteger step;
@property(nonatomic) BOOL selected;
@property BOOL ghost;
@property BOOL hovered;
@property BOOL tracksHover;
@property NSTrackingArea *hoverArea;
@end

// A borderless button in the panel's font; with an icon from Heroicons (or
// the fallback title) at 32 pt high.
PanelButton *panelButton(NSString *title, id target, SEL action);
PanelButton *panelIconButton(NSString *icon, NSString *fallback, id target, SEL action);

// A row of toggle buttons, one selected; arrow keys move between them.
@interface PanelSegments : NSControl
@property(nonatomic) NSInteger selectedSegment;
@property NSArray<PanelButton *> *buttons;
@property NSStackView *stack;
- (instancetype)initWithLabels:(NSArray<NSString *> *)labels;
@end

@interface PanelSelect : NSPopUpButton
@end

@interface PanelSwitch : NSButton
@end

@interface SettingSliderCell : NSSliderCell
@end

// A slider bound to a text field, on a linear or logarithmic scale, rounding
// to `quantum`.
@interface SettingSlider : NSSlider
@property NSTextField *field;
@property BOOL logarithmic;
@property double lower;
@property double upper;
@property double quantum;
// The slider from the field's value, or the field from the slider's.
- (void)syncFromField;
- (void)syncToField;
@end

// Tab and Shift-Tab leave the editor instead of typing a tab.
@interface CoefficientEditor : NSTextView
@end

// Rows from the top.
@interface SettingsRows : NSStackView
@end
