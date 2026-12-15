#pragma once
#include "vu-meter.h"
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

enum { MonitorPeakWindowMS=20 };

enum { MonitorLevelFloor=-1000, MonitorLoudnessBins=1201 };

typedef struct {
    double b0,b1,b2,a1,a2,state[2][2];
} MonitorWeightFilter;

typedef struct {
    MonitorWeightFilter shelf,highPass;
    double energy, windows[30], sum[MonitorLoudnessBins], gatedTotal;
    uint64_t count[MonitorLoudnessBins], gatedBlocks;
    unsigned offset,filled,frames;
    int momentary,shortTerm,integrated;
} MonitorLoudness;

typedef struct {
    VUCalibration calibration;
    VUMeter meters[2];
    unsigned clockHold[2][4];
    double blockPeak[2], completedPeak[2];
    unsigned peakFrames, rmsOffset, rmsFilled, ppmFrames, configuredRate;
    double rmsEnergy[2], rmsWindows[2][15], ppm[2], ppmPeak[2];
    MonitorLoudness loudness;
    unsigned rate;
    size_t signalHoldFrames;
    bool truePeak;
    // Highest sample peak and true peak since the last monitorResetPeaks
    // (linear); the true peak only while it is measured.
    double heldSamplePeak, heldTruePeak;
    // Samples left before the true-peak filter holds only audio from after a
    // peak reset; until then the sample peak stands in.
    unsigned truePeakSettle;
} MonitorMeter;

typedef struct {
    int vuTenths[2],sampleLevelTenths[2],rmsTenths[2],ppmTenths[2];
    int momentaryTenths,shortTermTenths,integratedTenths;
    // Highest sample peak and true peak since the last peak reset, in tenths
    // of dB (MonitorLevelFloor before any).
    int maxSamplePeakTenths,maxTruePeakTenths;
    unsigned peakMask,clipMask,overMask,samplePeakMask;
    bool signal;
} MonitorReading;

#ifdef __cplusplus
extern "C" {
#endif

void monitorResetLoudness(MonitorMeter *meter);
// Adds one 100 ms block of K-weighted mean power (exposed for the tests).
void monitorLoudnessBlock(MonitorLoudness *loudness,double power);
// Clears the highest sample and true peak, and puts out the lamps.
void monitorResetPeaks(MonitorMeter *meter);
// Starts the meters' movement over (needles, windows, lamps) after a pause in
// measuring, keeping what was recorded since the last reset: the integrated
// loudness and the peak maxima.
void monitorRestart(MonitorMeter *meter);

// The audio buffers are read-only, one pointer per channel. Stride is 2 for
// interleaved stereo and 1 for planar or mono input.
MonitorReading monitorMeasure(MonitorMeter *meter,const float *left,const float *right,
                              size_t frames,unsigned stride,double trimDB,int referenceDB,bool truePeak);

#ifdef __cplusplus
}
#endif
