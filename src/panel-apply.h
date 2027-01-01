#pragma once
// What the settings panel's Apply sends to the driver and how it reads the
// answer, apart from the windows so that it can be tested (tests/panel-apply.m).
#import <Foundation/Foundation.h>

// The settings to set on the driver, or nil when nothing must be sent.
//   draft     what the panel shows
//   baseline  the driver's settings the draft was made from; nil when every
//             item of the draft is meant (Reset, Import)
//   current   the driver's settings read just now; nil when they could not be read
// An edit sends what was changed since `baseline`, over `current`: another
// panel's changes to other items stay. Without `current` that cannot be done,
// and the whole draft would put old values back over them: nil, the caller
// keeps the draft and the user tries again. A draft of which every item is
// meant is sent whole, marked so (DSDACSettingsReplaceAllKey).
NSDictionary *DSDACApplyProposal(NSDictionary *draft,NSDictionary *baseline,NSDictionary *current);

// The items meant by the draft that the driver does not hold after the set
// (`held`, read back): another panel set the same item meanwhile, or the set
// did not arrive. Sorted keys; empty when all of them arrived.
NSArray<NSString *> *DSDACApplyUnconfirmed(NSDictionary *draft,NSDictionary *baseline,NSDictionary *held);

// What Core Audio's storage did with the settings of `generation` (the
// driver's SettingsGeneration read after the set), from its diagnostics.
typedef NS_ENUM(NSInteger,DSDACSaveResult) {
    DSDACSaveUnknown,    // a driver that does not report it (before 0.3.30), or no diagnostics
    DSDACSavePending,    // not written yet
    DSDACSaveWaitsLoad,  // not written yet: the driver has not loaded its stored settings
    DSDACSaveDone,       // in storage
    DSDACSaveFailed,     // storage refused: in use, but gone after a restart
};
DSDACSaveResult DSDACSaveResultFor(NSDictionary *diagnostics,uint64_t generation);
