#pragma once
#import <Foundation/Foundation.h>
#include <CoreAudio/CoreAudio.h>

// Use four-character selectors understood by the HAL property-list bridge.
enum { DSDACSettingsProperty=0x64637374, DSDACDiagnosticsProperty=0x64636467, DSDACMonitorProperty=0x64637675 };
#ifdef __cplusplus
extern "C" {
#endif
NSDictionary *DSDACSanitizeSettings(id proposed, NSArray<NSDictionary *> *schema);
NSArray<NSDictionary *> *DSDACSettingsSchema(NSBundle *bundle);
#ifdef __cplusplus
}
#endif
