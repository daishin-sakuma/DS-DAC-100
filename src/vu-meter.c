#include "vu-meter.h"
#include <math.h>

static const double exponent=1.20;

VUCalibration vuCalibration(double sampleRate) {
    // For a second-order movement, M_p = exp(-pi*zeta/sqrt(1-zeta^2)).
    // Use the middle of the 1.0–1.5% permitted overshoot band.
    const double overshootLog=log(.0125);
    const double damping=-overshootLog/hypot(M_PI,overshootLog);
    const double damped=sqrt(1-damping*damping);
    double lo=0,hi=M_PI/damped;
    for (unsigned i=0;i<45;++i) {
        double t=(lo+hi)*.5;
        double remaining=exp(-damping*t)*(cos(damped*t)+damping/damped*sin(damped*t));
        if (remaining>.01) lo=t; else hi=t;
    }
    double frequency=(lo+hi)*.5/.300;
    double dt=1/(sampleRate*VUReconstructionPhases), alpha=damping*frequency, beta=damped*frequency;
    double decay=exp(-alpha*dt), cosine=decay*cos(beta*dt), sine=decay*sin(beta*dt)/beta;
    double referencePeak=pow(10,VUReferenceDBFS/20.0);
    double meanSine=tgamma((exponent+1)/2)/(sqrt(M_PI)*tgamma((exponent+2)/2));
    VUCalibration calibration={
        .a11=cosine+alpha*sine,.a12=sine,.a21=-frequency*frequency*sine,.a22=cosine-alpha*sine,
        .referenceDrive=pow(referencePeak,exponent)*meanSine
    };
    // Reconstruct between PCM samples before the nonlinear rectifier.
    // This avoids phase-dependent readings for high-frequency coherent tones.
    for (unsigned phase=1;phase<VUReconstructionPhases;++phase) {
        double sum=0;
        double *kernel=calibration.kernel[phase-1];
        for (unsigned k=0;k<VUReconstructionTaps;++k) {
            double x=(double)k-(VUReconstructionTaps/2-1)-phase/(double)VUReconstructionPhases;
            double angle=2*M_PI*x/VUReconstructionTaps;
            double window=.42+.5*cos(angle)+.08*cos(2*angle);
            kernel[k]=window*sin(M_PI*x)/(M_PI*x);
            sum+=kernel[k];
        }
        for (unsigned k=0;k<VUReconstructionTaps;++k) kernel[k]/=sum;
    }
    return calibration;
}

static void rectify(VUMeter *meter,const VUCalibration *calibration,double sample,double trim) {
    double drive=sample==0 ? 0 : pow(fabs(sample)*trim,exponent)/calibration->referenceDrive;
    double error=meter->position-drive;
    double velocity=calibration->a21*error+calibration->a22*meter->velocity;
    meter->position=drive+calibration->a11*error+calibration->a12*meter->velocity;
    meter->velocity=velocity;
}

void pushPCMSample(PCMReconstruction *state,double sample) {
    if (!isfinite(sample)) sample=0;
    unsigned next=state->next;
    state->history[next]=state->history[next+VUReconstructionTaps]=sample;
    state->next=(next+1)%VUReconstructionTaps;
}

static void reconstruct(PCMReconstruction *state,const VUCalibration *calibration,double sample,
                        double values[VUReconstructionPhases]) {
    pushPCMSample(state,sample);
    const double *history=state->history+state->next;
    values[0]=history[VUReconstructionTaps/2-1];
    for (unsigned phase=1;phase<VUReconstructionPhases;++phase) {
        double value=0;
        for (unsigned k=0;k<VUReconstructionTaps;++k)
            value+=history[k]*calibration->kernel[phase-1][k];
        values[phase]=value;
    }
}

void vuStep(VUMeter *meter,const VUCalibration *calibration,double sample,double trim) {
    double values[VUReconstructionPhases];
    reconstruct(&meter->input,calibration,sample,values);
    for (unsigned i=0;i<VUReconstructionPhases;++i) rectify(meter,calibration,values[i],trim);
}

double vuStepPeak(VUMeter *meter,const VUCalibration *calibration,double sample,double trim) {
    double values[VUReconstructionPhases];
    reconstruct(&meter->input,calibration,sample,values);
    double peak=isfinite(sample) ? fabs(sample) : 0;   // reconstruct() treats it as silence too
    for (unsigned i=0;i<VUReconstructionPhases;++i) {
        rectify(meter,calibration,values[i],trim);
        peak=fmax(peak,fabs(values[i]));
    }
    return peak;
}

double reconstructedPeak(PCMReconstruction *state,const VUCalibration *calibration,double sample) {
    double values[VUReconstructionPhases];
    reconstruct(state,calibration,sample,values);
    double peak=isfinite(sample) ? fabs(sample) : 0;   // reconstruct() treats it as silence too
    for (unsigned i=0;i<VUReconstructionPhases;++i) peak=fmax(peak,fabs(values[i]));
    return peak;
}

double vuReading(const VUMeter *meter) {
    return (20/exponent)*log10(fmax(1e-6,meter->position));
}

double vuDeflection(double reading) {
    return pow(10,exponent*reading/20);
}
