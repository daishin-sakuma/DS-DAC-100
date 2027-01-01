#import "driver-settings.h"
#include <math.h>

NSArray<NSDictionary *> *DSDACSettingsSchema(NSBundle *bundle) {
    NSURL *url=[bundle URLForResource:@"DriverSettings" withExtension:@"plist"];
    return url ? [NSArray arrayWithContentsOfURL:url] : @[];
}

NSDictionary *DSDACSanitizeSettings(id proposed, NSArray<NSDictionary *> *schema) {
    NSDictionary *input=[proposed isKindOfClass:[NSDictionary class]] ? proposed : @{};
    NSMutableDictionary *result=[NSMutableDictionary dictionary];
    for (NSDictionary *item in schema) {
        NSString *key=item[@"key"];
        id fallback=item[@"default"];
        if (!key || !fallback) continue;
        id value=input[key], choices=item[@"values"];
        if ([item[@"kind"] isEqual:@"fir"]) {
            if (![value isKindOfClass:[NSString class]] || [value length]>4096) value=fallback;
            NSScanner *scanner=[NSScanner scannerWithString:value];
            scanner.charactersToBeSkipped=[NSCharacterSet characterSetWithCharactersInString:@" ,;\n\r\t"];
            unsigned count=0;
            double coefficient;
            BOOL valid=YES;
            while ([scanner scanDouble:&coefficient]) {
                if (!isfinite(coefficient) || fabs(coefficient)>8 || ++count>128) {valid=NO; break;}
            }
            // A copy: the caller's string may be mutable.
            result[key]=valid && scanner.isAtEnd ? [value copy] : fallback;
        } else if (choices) {
            // The schema's own value, not the caller's equal one: a plist
            // <true/> equals 1, and would otherwise be stored as a boolean.
            const NSUInteger index=[choices indexOfObject:value ?: NSNull.null];
            result[key]=index!=NSNotFound ? choices[index] : fallback;
        } else if ([value isKindOfClass:[NSNumber class]]) {
            // A plist <true/> or <false/> is stored as the number 1 or 0, the
            // way the panel writes switches; the USB settings reader accepts
            // numbers only, so a boolean would otherwise fall back to default.
            if (CFGetTypeID((__bridge CFTypeRef)value)==CFBooleanGetTypeID()) value=@([value boolValue] ? 1 : 0);
            double n=[value doubleValue];
            if (!isfinite(n) || n<[item[@"min"] doubleValue] || n>[item[@"max"] doubleValue] ||
                ([item[@"integer"] boolValue] && floor(n)!=n)) value=fallback;
            result[key]=value;
        } else {
            result[key]=fallback;
        }
    }
    return [result copy];
}
