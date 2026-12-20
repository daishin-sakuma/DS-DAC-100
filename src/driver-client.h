#pragma once
// The apps' side of the driver's custom properties (driver-settings.h):
// finding the installed plug-in through Core Audio and reading or setting a
// property list property of it. Used by dsdac-diag and the settings panel.
#import <Foundation/Foundation.h>
#include <CoreAudio/CoreAudio.h>

// The driver's plug-in object; kAudioObjectUnknown when it is not loaded.
AudioObjectID DSDACDriverObject(void);
// A property list property of `object`; nil without the driver, or when the
// property is not a property list.
id DSDACCopyDriverProperty(AudioObjectID object,AudioObjectPropertySelector selector);
