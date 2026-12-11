#pragma once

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
void vuStep(VUMeter *meter,const VUCalibration *calibration,double sample,double trim);
double vuStepPeak(VUMeter *meter,const VUCalibration *calibration,double sample,double trim);
void pushPCMSample(PCMReconstruction *state,double sample);
double reconstructedPeak(PCMReconstruction *state,const VUCalibration *calibration,double sample);
double vuReading(const VUMeter *meter);
double vuDeflection(double reading);

#ifdef __cplusplus
}
#endif
