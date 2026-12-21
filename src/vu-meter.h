#pragma once
#include <stddef.h>

enum { VUReferenceDBFS=-18, VUAlternateReferenceDBFS=-20, VUTrimMinDB=-30, VUTrimMaxDB=12 };

enum { VUIndicatorHoldMS=80 };

enum { VUReconstructionTaps=24, VUReconstructionPhases=4 };

typedef struct {
    unsigned next;
    double history[2*VUReconstructionTaps];
} PCMReconstruction;

typedef struct {
    double position, velocity;
    PCMReconstruction input;
} VUMeter;

typedef struct {
    double a11,a12,a21,a22;
    double referenceDrive;
    double kernel[VUReconstructionPhases-1][VUReconstructionTaps];
} VUCalibration;

#ifdef __cplusplus
extern "C" {
#endif
// The electrical model is a full-wave rectifier followed by a moving coil.
// Position is expressed relative to the deflection at 0 VU.
VUCalibration vuCalibration(double sampleRate);
// The movement's damping ratio and natural frequency (radians a second): a
// 1.25% overshoot, and 99% of a step in 300 ms.
void vuMovement(double *dampingRatio,double *naturalFrequency);
void vuStep(VUMeter *meter,const VUCalibration *calibration,double sample,double trim);
double vuStepPeak(VUMeter *meter,const VUCalibration *calibration,double sample,double trim);
void pushPCMSample(PCMReconstruction *state,double sample);
double reconstructedPeak(PCMReconstruction *state,const VUCalibration *calibration,double sample);
// Block versions of vuStep / vuStepPeak / reconstructedPeak for `count`
// contiguous samples, vectorised with Accelerate. Non-finite samples count as
// silence. `peaks` (optional for vuProcess) receives each sample's peak,
// including the reconstructed points between samples. `points` (optional)
// receives the magnitudes of the reconstructed points themselves, four per
// sample in time order (the sample, then the three points after it; they trail
// the input by the filter delay), for detectors that follow the waveform
// between samples.
void vuProcess(VUMeter *meter,const VUCalibration *calibration,const double *samples,size_t count,double trim,double *peaks,double *points);
void reconstructedPeaks(PCMReconstruction *state,const VUCalibration *calibration,const double *samples,size_t count,double *peaks,double *points);
double vuReading(const VUMeter *meter);
double vuDeflection(double reading);
// The reading of a deflection, the inverse of vuDeflection (as vuReading).
double vuDeflectionReading(double deflection);

#ifdef __cplusplus
}
#endif
