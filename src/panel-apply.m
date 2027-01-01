#import "panel-apply.h"
#import "driver-settings.h"

// The keys of `draft` the user means: all of them without a baseline,
// otherwise those that differ from it.
static NSArray<NSString *> *meantKeys(NSDictionary *draft,NSDictionary *baseline) {
    NSMutableArray *keys=[NSMutableArray array];
    for (NSString *key in draft)
        if (!baseline || ![draft[key] isEqual:baseline[key]]) [keys addObject:key];
    return [keys sortedArrayUsingSelector:@selector(compare:)];
}

NSDictionary *DSDACApplyProposal(NSDictionary *draft,NSDictionary *baseline,NSDictionary *current) {
    if (!draft) return nil;
    if (!baseline) {
        NSMutableDictionary *all=[draft mutableCopy];
        all[DSDACSettingsReplaceAllKey]=@YES;
        return all;
    }
    if (!current) return nil;
    NSMutableDictionary *proposed=[current mutableCopy];
    for (NSString *key in meantKeys(draft,baseline)) proposed[key]=draft[key];
    return proposed;
}

NSArray<NSString *> *DSDACApplyUnconfirmed(NSDictionary *draft,NSDictionary *baseline,NSDictionary *held) {
    NSMutableArray *missing=[NSMutableArray array];
    for (NSString *key in meantKeys(draft,baseline))
        if (![draft[key] isEqual:held[key]]) [missing addObject:key];
    return missing;
}

DSDACSaveResult DSDACSaveResultFor(NSDictionary *diagnostics,uint64_t generation) {
    if (![diagnostics[@"SettingsGeneration"] isKindOfClass:NSNumber.class]) return DSDACSaveUnknown;
    // The writes are made in the order of the generations: the storage holds
    // this one, or a newer one that was made from it, once `saved` has
    // reached it. A failure that has reached it first is this one's, or a
    // newer one's after it.
    if ([diagnostics[@"SettingsSaved"] unsignedLongLongValue]>=generation) return DSDACSaveDone;
    if ([diagnostics[@"SettingsSaveFailed"] unsignedLongLongValue]>=generation) return DSDACSaveFailed;
    return [diagnostics[@"SettingsLoaded"] boolValue] ? DSDACSavePending : DSDACSaveWaitsLoad;
}
