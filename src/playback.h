#pragma once
#include <stdint.h>
#include <CoreFoundation/CoreFoundation.h>
#ifdef __cplusplus
extern "C" {
#endif
// Called on the USB worker, never on the HAL render thread.
typedef void (*DACRender)(void *context, float *stereo, unsigned frames);
typedef void (*DACRenderDSD)(void *context, uint32_t *words, unsigned blocks);
typedef int (*DACRunning)(void *context);
typedef void (*DACStarted)(void *context, int success);
int playDAC(const char *firmware, unsigned rate, DACRender render, DACRunning running,
            DACStarted started, void *context);
int playDACWithTransferProfile(const char *firmware,unsigned rate,DACRender render,DACRunning running,
                              DACStarted started,void *context,const char *profile);
int playDACWithSettings(const char *firmware,unsigned rate,DACRender render,DACRunning running,
                        DACStarted started,void *context,CFDictionaryRef settings);
int playDSD(const char *firmware, unsigned rate, DACRenderDSD render, DACRunning running,
            DACStarted started, void *context);
#ifdef __cplusplus
}
#endif
