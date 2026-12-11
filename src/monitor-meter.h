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
    double energy, windows[30], sum[MonitorLoudnessBins];
    uint64_t count[MonitorLoudnessBins];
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
} MonitorMeter;

typedef struct {
    int vuTenths[2],sampleLevelTenths[2],rmsTenths[2],ppmTenths[2];
    int momentaryTenths,shortTermTenths,integratedTenths;
    unsigned peakMask,clipMask,overMask,samplePeakMask;
    bool signal;
} MonitorReading;

#ifdef __cplusplus
extern "C" {
#endif

void monitorResetLoudness(MonitorMeter *meter);

// The audio buffers are read-only, one pointer per channel. Stride is 2 for
// interleaved stereo and 1 for planar or mono input.
MonitorReading monitorMeasure(MonitorMeter *meter,const float *left,const float *right,
                              size_t frames,unsigned stride,double trimDB,int referenceDB,bool truePeak);

#ifdef __cplusplus
}
#endif
