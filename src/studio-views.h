#pragma once
// DSDAC Studio's views besides the front panel (front-panel.h): the A/B
// profile form and response graphs of the settings window, the borderless
// player window and the control builders.
#import <AppKit/AppKit.h>
#import "front-panel.h"
#include "pcm-dsp.h"

// A line through `response`: values 0-1 over the width.
@interface ResponseView : NSView
@property(nonatomic,copy) NSData *response;
@end

// One A/B profile: the filter, EQ and processing fields and the correction IR.
@interface ProfileForm : NSObject
@property NSPopUpButton *phase;
@property NSButton *dither,*mono,*swap,*invert,*impulseButton;
@property NSURL *impulse;
@property NSArray<NSTextField *> *fields;
@property NSView *view;
- (PCMProfile)profile;
- (NSDictionary *)preferences;
- (void)restore:(NSDictionary *)preferences;
@end

// Borderless, but key and main like a document window.
@interface PlayerWindow : NSWindow
@end

// Control builders.
static inline NSTextField *label(NSString *text) {
    NSTextField *field=[NSTextField wrappingLabelWithString:text];
    field.selectable=YES;
    return field;
}
static inline NSStackView *stack(NSArray<NSView *> *views,NSUserInterfaceLayoutOrientation axis,CGFloat gap) {
    NSStackView *view=[NSStackView stackViewWithViews:views];
    view.orientation=axis;
    view.spacing=gap;
    view.alignment=axis==NSUserInterfaceLayoutOrientationVertical ? NSLayoutAttributeLeading : NSLayoutAttributeCenterY;
    return view;
}
static inline NSButton *button(NSString *title,id target,SEL action) {
    return [NSButton buttonWithTitle:title target:target action:action];
}

// The front panel's engraved buttons and lever toggles.
static inline PanelButton *panelButton(NSString *title,NSString *engraving,id target,SEL action) {
    PanelButton *control=[PanelButton new];
    control.title=title;
    control.engraving=engraving;
    control.bordered=NO;
    control.target=target;
    control.action=action;
    return control;
}

static inline PanelToggle *panelToggle(NSString *title,NSString *off,NSString *on,
                                NSString *description,id target,SEL action) {
    PanelToggle *control=[PanelToggle new];
    [control setButtonType:NSButtonTypeSwitch];
    control.title=title;
    control.offLabel=off;
    control.onLabel=on;
    control.toolTip=description;
    control.accessibilityLabel=description;
    control.bordered=NO;
    control.target=target;
    control.action=action;
    return control;
}
