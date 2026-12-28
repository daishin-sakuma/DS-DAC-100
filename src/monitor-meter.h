#pragma once
#include "vu-meter.h"
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

enum { MonitorPeakWindowMS=20 };
// How far the true-peak reconstruction trails its input, in samples: the
// points it gives for a sample lie between the samples this many before it.
enum { MonitorTruePeakDelay=VUReconstructionTaps/2 };

// Integrated loudness keeps a histogram of gated blocks in 0.01 LU bins from
// -70 to +50 LUFS.
enum { MonitorLevelFloor=-1000, MonitorLoudnessBins=12001 };
// Running totals per group of 100 bins (1 LU), so the gate scan adds whole
// groups instead of every bin.
enum { MonitorLoudnessGroupBins=100,
       MonitorLoudnessGroups=(MonitorLoudnessBins+MonitorLoudnessGroupBins-1)/MonitorLoudnessGroupBins };

typedef struct {
    double b0,b1,b2,a1,a2,state[2][2];
} MonitorWeightFilter;

// The momentary (400 ms) and short-term (3 s) values shown are sliding means of
// 10 ms sub-blocks, so a needle or bar showing them moves in 10 ms steps rather
// than the 100 ms blocks the integrated value is gated on (BS.1770 gives the
// window lengths, not the update rate; Tech 3341 asks for at least 10 per second).
enum { MonitorDisplaySubBlocks=300, MonitorMomentarySubBlocks=40, MonitorSubBlocksPerBlock=10 };

typedef struct {
    MonitorWeightFilter shelf,highPass;
    double energy, windows[MonitorDisplaySubBlocks], sum[MonitorLoudnessBins], gatedTotal;
    uint32_t count[MonitorLoudnessBins];
    double groupSum[MonitorLoudnessGroups];
    uint64_t groupCount[MonitorLoudnessGroups];
    uint64_t gatedBlocks;
    unsigned topBin;
    unsigned offset,filled,frames;
    // The integrated value and the range are measured on their own: K-weighting
    // filters and 100 ms blocks that start empty at each reset, so a reset
    // measures exactly as a new start would, from its first sample, while the
    // momentary and short-term values above carry on through it.
    MonitorWeightFilter measureShelf,measureHighPass;
    double measureEnergy, measureWindows[30];
    unsigned measureOffset,measureFilled,measureFrames;
    // Loudness range (EBU Tech 3342): short-term values (3 s windows, one per
    // 100 ms block) in the same 0.01 LU bins, with their power for the
    // relative gate. Kept and reset with the integrated value.
    uint32_t rangeCount[MonitorLoudnessBins];
    uint64_t rangeGroupCount[MonitorLoudnessGroups];
    double rangeTotal;
    uint64_t rangeBlocks;
    int range;              // tenths of LU, or -1 before there is one
    // Frames measured since the integrated value was last reset.
    uint64_t measuredFrames;
    int momentary,shortTerm,integrated;
} MonitorLoudness;

typedef struct {
    VUCalibration calibration;
    VUMeter meters[2];
    unsigned clockHold[2][4];
    double blockPeak[2], completedPeak[2];
    unsigned peakFrames, configuredRate;
    // Fixed for a sample rate (set when the rate is configured).
    unsigned peakPeriod, lampHold, loudnessPeriod, displayPeriod;
    // PPM (IEC 60268-10 Type II): two integrators charge towards the rectified
    // signal at different rates and fall together; the reading is their mean.
    double ppmSlowCharge, ppmFastCharge, ppmFall;
    // RMS: the squared signal averaged exponentially (99% in 300 ms).
    double rmsCharge;
    // The VU gain for the last trim and reference.
    double gain, gainTrim;
    int gainReference;
    double rmsPower[2], ppmSlow[2], ppmFast[2];
    MonitorLoudness loudness;
    unsigned rate;
    size_t signalHoldFrames;
    bool truePeak;
    // Highest sample peak and true peak since the last monitorResetPeaks
    // (linear). The true peak is tracked only while true peak is on.
    double heldSamplePeak, heldTruePeak;
    // Samples left before the true-peak filter's output lies after a reset or
    // after TP was turned on (it trails the input by MonitorTruePeakDelay);
    // until then the sample itself stands in.
    unsigned truePeakSettle;
    // Level at which the peak lamp lights in true-peak mode (linear; 0 means
    // the standard -1 dBTP). Sample peak keeps -1 dBFS.
    double truePeakWarning;
    // Set by the host while no VU scale is shown, to skip the VU model.
    bool vuOff, vuWasOff;
} MonitorMeter;

typedef struct {
    // VU in hundredths: its scale is stretched near the top, where a tenth of
    // a dB moves the needle almost a degree.
    int vuHundredths[2],sampleLevelTenths[2],rmsTenths[2],ppmTenths[2];
    // The same VU in tenths, for meter apps that read only the tenths (the
    // Audio Meter once in this repository, Ballistics before 0.9.13).
    int vuTenths[2];
    int momentaryTenths,shortTermTenths,integratedTenths;
    // Highest sample peak and true peak since the last reset, in tenths of dB
    // (MonitorLevelFloor before any); the true peak only while it is measured.
    int maxSamplePeakTenths,maxTruePeakTenths;
    // Loudness range in tenths of LU (-1 before there is one) and the time the
    // integrated value has measured since its reset, in seconds.
    int loudnessRangeTenths;
    double measuredSeconds;
    // Lamps lit at any time during this buffer (or still held from before
    // it), so a buffer longer than the 80 ms hold cannot hide a hit.
    unsigned peakMask,clipMask,overMask,samplePeakMask;
    bool signal;
} MonitorReading;

#ifdef __cplusplus
extern "C" {
#endif

// Restarts everything loudness keeps, filters included (for a new sample rate).
void monitorResetLoudness(MonitorMeter *meter);
// Starts a new integrated measurement (and range and time); momentary and
// short-term carry on. It measures from the next sample as a new start would.
void monitorResetIntegrated(MonitorMeter *meter);
// Clears the highest sample peak and true peak, and puts out the lamps.
void monitorResetPeaks(MonitorMeter *meter);
// Starts the meters' movement over (needles, windows, lamps) after a pause in
// measuring, keeping what was recorded since the last reset: the integrated
// loudness, the range, the time measured and the peak maxima.
void monitorRestart(MonitorMeter *meter);
// Adds one 100 ms block of K-weighted mean power to both the momentary and
// short-term values and the integrated measurement (exposed for the tests).
void monitorLoudnessBlock(MonitorLoudness *loudness,double power);

// The audio buffers are read-only, one pointer per channel. Stride is 2 for
// interleaved stereo and 1 for planar or mono input.
MonitorReading monitorMeasure(MonitorMeter *meter,const float *left,const float *right,
                              size_t frames,unsigned stride,double trimDB,int referenceDB,bool truePeak);

#ifdef __cplusplus
}
#endif
