// DSDACSanitizeSettings against the driver's own schema (config/DriverSettings.plist).
#import "../src/driver-settings.h"
#include <assert.h>

static BOOL isBoolean(id value) { return CFGetTypeID((__bridge CFTypeRef)value)==CFBooleanGetTypeID(); }

int main(void) { @autoreleasepool {
    NSArray<NSDictionary *> *schema=[NSArray arrayWithContentsOfFile:@"config/DriverSettings.plist"];
    assert(schema.count>0);

    // Nothing proposed, or something that is not a dictionary: the defaults,
    // one value for every setting of the schema (its other items are notes
    // for the panel, without a key).
    NSDictionary *defaults=DSDACSanitizeSettings(nil,schema);
    NSUInteger settings=0;
    for (NSDictionary *item in schema) {
        if (!item[@"key"]) continue;
        ++settings;
        assert(item[@"default"] && [defaults[item[@"key"]] isEqual:item[@"default"]]);
    }
    assert(settings>0 && defaults.count==settings && [DSDACSanitizeSettings(@"settings",schema) isEqual:defaults]);
    assert([defaults[@"Bypass"] isEqual:@1] && [defaults[@"Profile"] isEqual:@"Standard"]);
    // Without a schema there are no settings at all (the driver then plays
    // with its defaults, see Output::streamSettings).
    assert(DSDACSanitizeSettings(defaults,@[]).count==0);

    // A choice is stored as the schema's own value, whatever equal value was
    // proposed: a plist <true/> equals 1 and was once stored as a boolean,
    // and a mutable string was stored as it was.
    NSMutableString *profile=[@"Stable" mutableCopy];
    NSDictionary *chosen=DSDACSanitizeSettings(@{@"Bypass":@NO,@"Reconnect":@YES,@"RatePolicy":@2.0,@"Profile":profile},schema);
    assert([chosen[@"Bypass"] isEqual:@0] && !isBoolean(chosen[@"Bypass"]));
    assert([chosen[@"Reconnect"] isEqual:@1] && !isBoolean(chosen[@"Reconnect"]));
    assert([chosen[@"RatePolicy"] isEqual:@2] && !CFNumberIsFloatType((__bridge CFNumberRef)chosen[@"RatePolicy"]));
    [profile setString:@"Custom"];
    assert([chosen[@"Profile"] isEqual:@"Stable"]);
    // What is not among the choices falls back to the default.
    NSDictionary *refused=DSDACSanitizeSettings(@{@"Bypass":@2,@"RatePolicy":@"1",@"Profile":@"Fastest",@"EQ1Type":NSNull.null},schema);
    assert([refused[@"Bypass"] isEqual:@1] && [refused[@"RatePolicy"] isEqual:@0] &&
           [refused[@"Profile"] isEqual:@"Standard"] && [refused[@"EQ1Type"] isEqual:@0]);

    // Numbers: within the range, whole where the item says so, finite.
    NSDictionary *numbers=DSDACSanitizeSettings(@{@"RingFrames":@2048,@"TimeoutMs":@2001,@"InputGain":@-6.5,@"PrefillMs":@(NAN)},schema);
    assert([numbers[@"RingFrames"] isEqual:@2048] && [numbers[@"TimeoutMs"] isEqual:@1000] &&
           [numbers[@"InputGain"] isEqual:@-6.5] && [numbers[@"PrefillMs"] isEqual:defaults[@"PrefillMs"]]);
    assert([DSDACSanitizeSettings(@{@"RingFrames":@1024.5},schema)[@"RingFrames"] isEqual:@65536]);
    assert([DSDACSanitizeSettings(@{@"RingFrames":@"4096"},schema)[@"RingFrames"] isEqual:@65536]);

    // FIR coefficients: up to 128 finite numbers of at most 8, kept as an
    // immutable copy of the text.
    NSMutableString *taps=[@"1, 0.5; -0.25\n0" mutableCopy];
    NSDictionary *fir=DSDACSanitizeSettings(@{@"FIRLeft":taps,@"FIRRight":@"1 2 x",@"FIRRightToLeft":@"9",@"FIRLeftToRight":@7},schema);
    [taps setString:@"8 8 8"];
    assert([fir[@"FIRLeft"] isEqual:@"1, 0.5; -0.25\n0"] && [fir[@"FIRRight"] isEqual:@""] &&
           [fir[@"FIRRightToLeft"] isEqual:@""] && [fir[@"FIRLeftToRight"] isEqual:@""]);
    NSMutableArray *many=[NSMutableArray array];
    for (unsigned i=0;i<129;++i) [many addObject:@"0.01"];
    assert([DSDACSanitizeSettings(@{@"FIRLeft":[many componentsJoinedByString:@" "]},schema)[@"FIRLeft"] isEqual:@""]);
    [many removeLastObject];
    assert([DSDACSanitizeSettings(@{@"FIRLeft":[many componentsJoinedByString:@" "]},schema)[@"FIRLeft"] length]>0);

    // Sanitized settings come back unchanged, and unknown keys are dropped.
    NSMutableDictionary *again=[chosen mutableCopy];
    again[@"NoSuchSetting"]=@1;
    assert([DSDACSanitizeSettings(again,schema) isEqual:chosen]);
} return 0; }
