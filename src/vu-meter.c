#include "vu-meter.h"
#include <math.h>
#include <string.h>
#include <Accelerate/Accelerate.h>

static const double exponent=1.20;

void vuMovement(double *dampingRatio,double *naturalFrequency) {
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
    *dampingRatio=damping;
    *naturalFrequency=(lo+hi)*.5/.300;
}

VUCalibration vuCalibration(double sampleRate) {
    double damping,frequency;
    vuMovement(&damping,&frequency);
    const double damped=sqrt(1-damping*damping);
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

enum { VUChunk=256 };

// Interleaves the magnitudes of the four reconstructed points of each sample
// (values[phase] already hold magnitudes) into points[4*i+phase].
static void storePoints(double values[VUReconstructionPhases][VUChunk],size_t count,double *points) {
    for (size_t i=0;i<count;++i)
        for (unsigned phase=0;phase<VUReconstructionPhases;++phase) points[VUReconstructionPhases*i+phase]=values[phase][i];
}

// Reconstructs a chunk: out[0] is the PCM sample itself (at the filter delay),
// out[1..3] the points between samples. Keeps the history ring in step with
// pushPCMSample.
static void reconstructChunk(PCMReconstruction *state,const VUCalibration *calibration,const double *samples,size_t count,
                             double out[VUReconstructionPhases][VUChunk],double *magnitude) {
    enum { history=VUReconstructionTaps-1 };
    double extended[history+VUChunk];
    memcpy(extended,state->history+state->next+1,history*sizeof(double));
    for (size_t i=0;i<count;++i) {
        double x=isfinite(samples[i]) ? samples[i] : 0;
        extended[history+i]=x;
        magnitude[i]=fabs(x);
    }
    memcpy(out[0],extended+VUReconstructionTaps/2-1,count*sizeof(double));
    for (unsigned phase=1;phase<VUReconstructionPhases;++phase)
        vDSP_convD(extended,1,calibration->kernel[phase-1],1,out[phase],1,count,VUReconstructionTaps);
    memcpy(state->history,extended+count-1,VUReconstructionTaps*sizeof(double));
    memcpy(state->history+VUReconstructionTaps,extended+count-1,VUReconstructionTaps*sizeof(double));
    state->next=0;
}

static void chunkPeaks(double values[VUReconstructionPhases][VUChunk],const double *magnitude,size_t count,double *peaks) {
    double scratch[VUChunk];
    memcpy(peaks,magnitude,count*sizeof(double));
    for (unsigned phase=0;phase<VUReconstructionPhases;++phase) {
        vDSP_vabsD(values[phase],1,scratch,1,count);
        vDSP_vmaxD(peaks,1,scratch,1,peaks,1,count);
    }
}

void vuProcess(VUMeter *meter,const VUCalibration *calibration,const double *samples,size_t count,double trim,double *peaks,double *points) {
    static float exponents[VUChunk];
    if (exponents[0]!=(float)exponent) for (unsigned i=0;i<VUChunk;++i) exponents[i]=(float)exponent;
    // pow(|x|*trim, e) / reference = pow(|x|, e) * scale
    const double scale=pow(trim,exponent)/calibration->referenceDrive;
    // The movement is linear in its drive: one step is s' = A s + b d with
    // s = (position, velocity). Four steps per PCM sample fold into
    // s' = A^4 s + sum(A^(3-p) b d_p), leaving one 2x2 step per sample.
    const double a[2][2]={{calibration->a11,calibration->a12},{calibration->a21,calibration->a22}};
    double power[2][2]={{1,0},{0,1}},weights[VUReconstructionPhases][2];
    for (int phase=VUReconstructionPhases-1;phase>=0;--phase) {
        const double b[2]={1-a[0][0],-a[1][0]};
        weights[phase][0]=power[0][0]*b[0]+power[0][1]*b[1];
        weights[phase][1]=power[1][0]*b[0]+power[1][1]*b[1];
        double next[2][2];
        for (unsigned r=0;r<2;++r)
            for (unsigned c=0;c<2;++c) next[r][c]=power[r][0]*a[0][c]+power[r][1]*a[1][c];
        memcpy(power,next,sizeof next);
    }
    double position=meter->position,velocity=meter->velocity;
    while (count) {
        const size_t n=count<VUChunk ? count : VUChunk;
        double values[VUReconstructionPhases][VUChunk],magnitude[VUChunk];
        reconstructChunk(&meter->input,calibration,samples,n,values,magnitude);
        if (peaks) chunkPeaks(values,magnitude,n,peaks);
        // Drive of each reconstructed point; single precision is ample for the
        // rectifier's power law and twice as fast.
        const int length=(int)n;
        double driveX[VUChunk],driveV[VUChunk];
        for (unsigned phase=0;phase<VUReconstructionPhases;++phase) vDSP_vabsD(values[phase],1,values[phase],1,n);
        if (points) storePoints(values,n,points);
        for (unsigned phase=0;phase<VUReconstructionPhases;++phase) {
            float drive[VUChunk];
            vDSP_vdpsp(values[phase],1,drive,1,n);
            vvpowf(drive,exponents,drive,&length);
            vDSP_vspdp(drive,1,values[phase],1,n);
            const double wx=weights[phase][0]*scale,wv=weights[phase][1]*scale;
            if (!phase) {
                vDSP_vsmulD(values[0],1,&wx,driveX,1,n);
                vDSP_vsmulD(values[0],1,&wv,driveV,1,n);
            } else {
                vDSP_vsmaD(values[phase],1,&wx,driveX,1,driveX,1,n);
                vDSP_vsmaD(values[phase],1,&wv,driveV,1,driveV,1,n);
            }
        }
        for (size_t i=0;i<n;++i) {
            double p=power[0][0]*position+power[0][1]*velocity+driveX[i];
            velocity=power[1][0]*position+power[1][1]*velocity+driveV[i];
            position=p;
        }
        samples+=n;
        if (peaks) peaks+=n;
        if (points) points+=VUReconstructionPhases*n;
        count-=n;
    }
    meter->position=position;
    meter->velocity=velocity;
}

void reconstructedPeaks(PCMReconstruction *state,const VUCalibration *calibration,const double *samples,size_t count,double *peaks,double *points) {
    while (count) {
        const size_t n=count<VUChunk ? count : VUChunk;
        double values[VUReconstructionPhases][VUChunk],magnitude[VUChunk];
        reconstructChunk(state,calibration,samples,n,values,magnitude);
        chunkPeaks(values,magnitude,n,peaks);
        if (points) {
            for (unsigned phase=0;phase<VUReconstructionPhases;++phase) vDSP_vabsD(values[phase],1,values[phase],1,n);
            storePoints(values,n,points);
            points+=VUReconstructionPhases*n;
        }
        samples+=n;
        peaks+=n;
        count-=n;
    }
}

double vuReading(const VUMeter *meter) {
    return vuDeflectionReading(meter->position);
}

double vuDeflectionReading(double deflection) {
    return (20/exponent)*log10(fmax(1e-6,deflection));
}

double vuDeflection(double reading) {
    return pow(10,exponent*reading/20);
}
