#pragma once
#import <Foundation/Foundation.h>
#include "playback.h"

int playDSFFile(const char *firmware,NSURL *url);
int playDSFFileWhileRunning(const char *firmware,NSURL *url,DACRunning keepPlaying,
                           DACStarted notify,void *context);

// A stereo DSD64 or DSD128 DSF file (4096-byte blocks), read by its own thread
// into a ring of a few seconds while it plays, so files of any length play and
// the real-time USB thread never waits on the disk.
typedef struct DSFStream DSFStream;
// Checks the file and starts reading it; NULL when it is not such a file.
DSFStream *dsfOpen(NSURL *url);
unsigned dsfRate(const DSFStream *stream);
// Waits until the reader is ahead; NO if reading failed or keepPlaying said stop.
BOOL dsfWaitReady(DSFStream *stream,DACRunning keepPlaying,void *context);
// The DAC words for `frames` frames from `*offset` (bytes per channel), as sent
// over USB; past the end, or where the reader has not arrived, the DSD silence
// pattern 0x69.
void dsfRender(DSFStream *stream,uint64_t *offset,uint32_t *words,unsigned frames);
// Whether audio remains at `offset`.
BOOL dsfPlaying(const DSFStream *stream,uint64_t offset);
void dsfClose(DSFStream *stream);
