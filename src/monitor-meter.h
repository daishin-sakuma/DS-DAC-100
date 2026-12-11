#pragma once
#include "vu-meter.h"
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct {
    VUCalibration calibration;
    VUMeter meters[2];
    unsigned clockHold[2][3];
    unsigned rate;
    size_t signalHoldFrames;
    bool truePeak;
} MonitorMeter;

typedef struct {
    int vuTenths[2];
    unsigned peakMask,clipMask,overMask;
    bool signal;
} MonitorReading;

// The audio buffers are read-only, one pointer per channel. Stride is 2 for
// interleaved stereo and 1 for planar or mono input.
MonitorReading monitorMeasure(MonitorMeter *meter,const float *left,const float *right,
                              size_t frames,unsigned stride,double trimDB,int referenceDB,bool truePeak);
