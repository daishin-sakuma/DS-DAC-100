#pragma once
#import <Foundation/Foundation.h>

// Interface language of Audio Meter: English by default, Japanese when the
// "AppLanguage" user default is "ja". Chosen in the settings window.
static NSString *const AppLanguageDefaultsKey = @"AppLanguage";

static inline BOOL AppUsesJapanese(void) {
    return [[NSUserDefaults.standardUserDefaults stringForKey:AppLanguageDefaultsKey] isEqualToString:@"ja"];
}

// The string for the current language.
static inline NSString *L(NSString *english, NSString *japanese) {
    return AppUsesJapanese() ? japanese : english;
}
