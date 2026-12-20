#pragma once
// DSDAC Studio's playback session: the A/B programme processed ahead of time
// (pcm-dsp.c) and the render callback the USB transport calls on its
// real-time thread: crossfade, volume, dither and meters. The UI reads and
// sets it through the atomics.
#import <Foundation/Foundation.h>
#include <stdatomic.h>
#include <stdbool.h>
#include "pcm-dsp.h"
#include "vu-meter.h"

// The longest source decoded, in frames.
enum { maxSourceFrames=16000000 };

// Meter options: after the volume knob, true peak, 0 VU at -20 dBFS.
enum { MeterPostFader=1u, MeterTruePeak=2u, MeterReference20=4u };
// The lamps word: peak, clip and over, a left and a right bit each.
enum { PeakLeft=1u, ClipLeft=4u, OverLeft=16u };

typedef struct {
    PCMResult pcm[2];
    double trim[2];
    unsigned rate;
    size_t cursor;
    double mix;
    bool dither[2];
    uint32_t noiseState;
    atomic_bool stop;
    atomic_uint selected;
    atomic_int started;
    atomic_bool paused;
    atomic_int gainTenths;
    atomic_uint positionPermille;
    atomic_int meterTenths[2];
    atomic_int vuTrimTenths;
    atomic_uint meterOptions, lamps;
    unsigned lastMeterOptions;
    unsigned peakHold[2],clipHold[2],overHold[2];
    PCMReconstruction peakInput[2];
    double gain;
    VUCalibration vu;
    VUMeter meters[2];
} Session;

// The output rate for the rate menu's `choice` (0 follows the source, 1-6
// the fixed rates, 7 the highest multiple, 8 the highest) and the source rate.
unsigned studioOutputRate(NSInteger choice,double inputRate);

// Long conversions stop as soon as playback is stopped or the app quits.
bool sessionContinues(void *context);
// The transport's callbacks (playback.h); `context` is the Session.
int sessionKeepPlaying(void *context);   // native DSD: until stopped
int sessionPlaying(void *context);       // PCM: until stopped or at the end
void sessionStarted(void *context,int ok);
void sessionRender(void *context,float *output,unsigned frames);

// The source as stereo float at its own rate; nil and a message when it cannot be used.
NSData *studioDecodeFile(NSURL *url,double *rate,NSString **message);
// Convolves `pcm` with the correction IR at `url` (none: nothing to do).
BOOL studioApplyImpulse(PCMResult *pcm,NSURL *url,unsigned rate,void *session,NSString **message);
double studioProgrammeRMS(PCMResult result);
