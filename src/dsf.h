#pragma once
#import <Foundation/Foundation.h>
#include "playback.h"

int playDSFFile(const char *firmware,NSURL *url);
int playDSFFileWhileRunning(const char *firmware,NSURL *url,DACRunning keepPlaying,
                           DACStarted notify,void *context);
