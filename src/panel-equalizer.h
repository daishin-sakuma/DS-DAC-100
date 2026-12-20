#pragma once
// The settings panel's equalizer: the five bands' settings keys and the
// response graph, whose nodes drag to set a band's frequency and gain.
#import <AppKit/AppKit.h>

// The section the five "EQ バンド" groups of the schema show in.
extern NSString *const eqSection;
// "EQ<band+1><parameter>", e.g. EQ1Hz.
NSString *eqBandKey(NSInteger band, NSString *parameter);
// Settings with the previous factory EQ layout moved to the current one.
NSDictionary *settingsWithUpdatedEQDefaults(NSDictionary *settings, NSArray<NSDictionary *> *schema);
// Filter types that have a gain (peak and shelves).
BOOL eqFilterHasGain(NSInteger type);

@interface EQResponseView : NSView
@property NSDictionary *settings;
@property double rate;
@property NSInteger band;
@property (copy) BOOL (^begin)(void);
@property (copy) void (^move)(NSInteger band, double frequency, double gain);
@property (copy) void (^finish)(NSInteger band);
@end
