// What the settings panel's Apply sends and how it reads the result
// (src/panel-apply.m), with two panels on one driver played through.
#import "../src/panel-apply.h"
#import "../src/driver-settings.h"
#include <assert.h>

// The driver's side of a set, after its load: it keeps the items it knows.
static NSDictionary *driverSet(NSDictionary *proposed) {
    NSMutableDictionary *held=[proposed mutableCopy];
    [held removeObjectForKey:DSDACSettingsReplaceAllKey];
    return held;
}

int main(void) { @autoreleasepool {
    NSDictionary *driver=@{@"Profile":@"Standard",@"LeftDelay":@0,@"OutputGain":@0};

    // Two panels read the same settings and change different items, one after
    // the other: both changes are kept.
    NSDictionary *baselineA=driver, *baselineB=driver;
    NSMutableDictionary *draftA=[driver mutableCopy], *draftB=[driver mutableCopy];
    draftA[@"LeftDelay"]=@2;
    draftB[@"OutputGain"]=@-3;
    NSDictionary *proposed=DSDACApplyProposal(draftA,baselineA,driver);
    assert(!proposed[DSDACSettingsReplaceAllKey]);
    driver=driverSet(proposed);
    assert(DSDACApplyUnconfirmed(draftA,baselineA,driver).count==0);
    proposed=DSDACApplyProposal(draftB,baselineB,driver);
    driver=driverSet(proposed);
    assert(DSDACApplyUnconfirmed(draftB,baselineB,driver).count==0);
    assert([driver isEqual:(@{@"Profile":@"Standard",@"LeftDelay":@2,@"OutputGain":@-3})]);

    // The driver's settings cannot be read for an edit: nothing is sent (the
    // whole draft would put the other panel's item back), and the draft stays
    // for another try, which then keeps both.
    draftA[@"Profile"]=@"Stable";
    assert(DSDACApplyProposal(draftA,baselineA,nil)==nil);
    proposed=DSDACApplyProposal(draftA,baselineA,driver);
    assert([proposed isEqual:(@{@"Profile":@"Stable",@"LeftDelay":@2,@"OutputGain":@-3})]);
    driver=driverSet(proposed);

    // Both panels set the same item: the second set wins, and the first
    // panel, applying an older draft again, is told which item differs only
    // when its own set did not arrive.
    draftB[@"LeftDelay"]=@5;
    driver=driverSet(DSDACApplyProposal(draftB,baselineB,driver));
    assert([driver[@"LeftDelay"] intValue]==5);
    assert([DSDACApplyUnconfirmed(draftA,baselineA,driver) isEqual:@[@"LeftDelay"]]);   // A meant 2, the driver holds 5
    // Applying A's draft again sets it over the other panel's value: the user decides.
    driver=driverSet(DSDACApplyProposal(draftA,baselineA,driver));
    assert([driver[@"LeftDelay"] intValue]==2 && DSDACApplyUnconfirmed(draftA,baselineA,driver).count==0);

    // Reset and Import mean every item: the whole draft, marked, also when
    // the driver's settings cannot be read; and every item is checked.
    NSDictionary *defaults=@{@"Profile":@"Standard",@"LeftDelay":@0,@"OutputGain":@0};
    proposed=DSDACApplyProposal(defaults,nil,nil);
    assert([proposed[DSDACSettingsReplaceAllKey] boolValue] && proposed.count==4);
    assert([driverSet(proposed) isEqual:defaults]);
    assert([DSDACApplyProposal(defaults,nil,driver) isEqual:proposed]);
    assert([DSDACApplyUnconfirmed(defaults,nil,driver) isEqual:(@[@"LeftDelay",@"OutputGain",@"Profile"])]);
    assert(DSDACApplyUnconfirmed(defaults,nil,driverSet(proposed)).count==0);

    // What storage did with generation 4.
    assert(DSDACSaveResultFor(nil,4)==DSDACSaveUnknown);
    assert(DSDACSaveResultFor(@{@"Running":@1},4)==DSDACSaveUnknown);                    // an older driver
    NSDictionary *state=@{@"SettingsGeneration":@4,@"SettingsSaved":@3,@"SettingsSaveFailed":@0,@"SettingsLoaded":@YES};
    assert(DSDACSaveResultFor(state,4)==DSDACSavePending);
    state=@{@"SettingsGeneration":@4,@"SettingsSaved":@0,@"SettingsSaveFailed":@0,@"SettingsLoaded":@NO};
    assert(DSDACSaveResultFor(state,4)==DSDACSaveWaitsLoad);
    state=@{@"SettingsGeneration":@4,@"SettingsSaved":@4,@"SettingsSaveFailed":@2,@"SettingsLoaded":@YES};
    assert(DSDACSaveResultFor(state,4)==DSDACSaveDone);
    state=@{@"SettingsGeneration":@4,@"SettingsSaved":@3,@"SettingsSaveFailed":@4,@"SettingsLoaded":@YES};
    assert(DSDACSaveResultFor(state,4)==DSDACSaveFailed);
    // A newer set, saved, holds this one's items: saved. A newer one that
    // failed after this one was saved: this one is in storage.
    state=@{@"SettingsGeneration":@5,@"SettingsSaved":@5,@"SettingsSaveFailed":@4,@"SettingsLoaded":@YES};
    assert(DSDACSaveResultFor(state,4)==DSDACSaveDone);
    state=@{@"SettingsGeneration":@5,@"SettingsSaved":@4,@"SettingsSaveFailed":@5,@"SettingsLoaded":@YES};
    assert(DSDACSaveResultFor(state,4)==DSDACSaveDone && DSDACSaveResultFor(state,5)==DSDACSaveFailed);
} return 0; }
