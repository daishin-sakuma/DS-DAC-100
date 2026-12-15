#pragma once
#import <Foundation/Foundation.h>
#include "playback.h"

int playDSFFile(const char *firmware,NSURL *url);
int playDSFFileWhileRunning(const char *firmware,NSURL *url,DACRunning keepPlaying,
                           DACStarted notify,void *context);

// A checked DSF file held in memory: stereo, DSD64 or DSD128, 4096-byte blocks.
typedef struct {
    NSData *file;
    unsigned rate;
    uint64_t bits;
    BOOL lsbFirst;
} DSFStream;
// 0 when `url` is such a file (at most 2 GiB); the stream keeps the data.
int dsfLoad(NSURL *url,DSFStream *stream);
// The DAC words for `frames` frames from `*offset` (bytes per channel), as sent
// over USB; past the end, the DSD silence pattern 0x69.
void dsfRender(const DSFStream *stream,uint64_t *offset,uint32_t *words,unsigned frames);
