#pragma once
#import <Foundation/Foundation.h>
#include <CoreAudio/CoreAudio.h>

// Use four-character selectors understood by the HAL property-list bridge.
// DiagnosticsProperty: counters, cheap enough to poll. DiagnosticsDetailProperty
// adds the event journal, per-second history and clients (dsdac-diag).
enum { DSDACSettingsProperty=0x64637374, DSDACDiagnosticsProperty=0x64636467,
       DSDACDiagnosticsDetailProperty=0x64636478 };
// In a settings dictionary set on the driver, with a true value: every item
// is meant, also those equal to the defaults (Reset and Import in the
// panel). It is not a setting and is never stored. It matters before the
// driver has loaded its stored settings: without it only the items that
// differ from the defaults count then, over what is stored.
#define DSDACSettingsReplaceAllKey @"ReplaceAll"
#ifdef __cplusplus
extern "C" {
#endif
NSDictionary *DSDACSanitizeSettings(id proposed, NSArray<NSDictionary *> *schema);
NSArray<NSDictionary *> *DSDACSettingsSchema(NSBundle *bundle);
#ifdef __cplusplus
}
#endif
