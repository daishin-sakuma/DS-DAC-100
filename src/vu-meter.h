#pragma once

enum { VUReferenceDBFS=-18, VUTrimMinDB=-30, VUTrimMaxDB=12 };

enum { VUReconstructionTaps=24, VUReconstructionPhases=4 };

typedef struct {
    double position, velocity;
    unsigned next;
    double history[2*VUReconstructionTaps];
} VUMeter;

typedef struct {
    double a11,a12,a21,a22;
    double referenceDrive;
    double kernel[VUReconstructionPhases-1][VUReconstructionTaps];
} VUCalibration;

// The electrical model is a full-wave rectifier followed by a moving coil.
// Position is expressed relative to the deflection at 0 VU.
VUCalibration vuCalibration(double sampleRate);
void vuStep(VUMeter *meter,const VUCalibration *calibration,double sample,double trim);
double vuReading(const VUMeter *meter);
double vuDeflection(double reading);
