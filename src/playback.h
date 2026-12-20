#pragma once
#include <stdint.h>
#include <CoreFoundation/CoreFoundation.h>
#ifdef __cplusplus
extern "C" {
#endif
// The DS-DAC-100 on USB.
enum { DSDACUSBVendorID=0x0944, DSDACUSBProductID=0x0207 };
// Called on the USB worker, never on the HAL render thread.
typedef void (*DACRender)(void *context, float *stereo, unsigned frames);
typedef void (*DACRenderDSD)(void *context, uint32_t *words, unsigned blocks);
typedef int (*DACRunning)(void *context);
typedef void (*DACStarted)(void *context, int success);
// Receives DSDACEvent* and DSDACStat* values from diagnostic-events.h. Called
// on the USB worker, so it must not block. Pass NULL to stop reporting.
typedef void (*DACEventHandler)(void *context, unsigned type, int64_t a, int64_t b, int64_t c);
void dacSetEventHandler(DACEventHandler handler, void *context);
int playDAC(const char *firmware, unsigned rate, DACRender render, DACRunning running,
            DACStarted started, void *context);
int playDACWithTransferProfile(const char *firmware,unsigned rate,DACRender render,DACRunning running,
                              DACStarted started,void *context,const char *profile);
int playDACWithSettings(const char *firmware,unsigned rate,DACRender render,DACRunning running,
                        DACStarted started,void *context,CFDictionaryRef settings);
int playDSD(const char *firmware, unsigned rate, DACRenderDSD render, DACRunning running,
            DACStarted started, void *context);
// Loads the firmware into a DS-DAC that has just been connected, or checks an
// already running one. 0 when ready. Serialised: safe to call from several threads.
int bootDAC(const char *firmware);
#ifdef __cplusplus
}
#endif
