#include "monitor-meter.h"
#include <math.h>
#include <string.h>

static int dbTenths(double power,double offset) {
    if (power<=0) return MonitorLevelFloor;
    return (int)lround(fmax(MonitorLevelFloor,fmin(99,100*log10(power)+offset)));
}

void monitorResetLoudness(MonitorMeter *meter) {
    MonitorLoudness *l=&meter->loudness;
    *l=(MonitorLoudness){.momentary=MonitorLevelFloor,.shortTerm=MonitorLevelFloor,.integrated=MonitorLevelFloor};
    // BS.1770 K-weighting design, bilinear-transformed for the capture rate.
    double k=tan(M_PI*1681.974450955533/meter->rate), q=.7071752369554196;
    double vh=pow(10,3.999843853973347/20), vb=pow(vh,.4996667741545416);
    double d=1+k/q+k*k;
    l->shelf=(MonitorWeightFilter){.b0=(vh+vb*k/q+k*k)/d,.b1=2*(k*k-vh)/d,.b2=(vh-vb*k/q+k*k)/d,
        .a1=2*(k*k-1)/d,.a2=(1-k/q+k*k)/d};
    k=tan(M_PI*38.13547087602444/meter->rate);
    q=.5003270373238773;
    d=1+k/q+k*k;
    // BS.1770 gives this stage at 48 kHz with an unscaled numerator, which
    // leaves a gain of d(48 kHz) above the cutoff. Keep that same gain at
    // every rate instead of letting it drift with d.
    const double k48=tan(M_PI*38.13547087602444/48000), d48=1+k48/q+k48*k48, n=d48/d;
    l->highPass=(MonitorWeightFilter){.b0=n,.b1=-2*n,.b2=n,.a1=2*(k*k-1)/d,.a2=(1-k/q+k*k)/d};
}

static double weighted(MonitorWeightFilter *filter,unsigned channel,double x) {
    double *z=filter->state[channel];
    double y=filter->b0*x+z[0];
    z[0]=filter->b1*x-filter->a1*y+z[1];
    z[1]=filter->b2*x-filter->a2*y;
    return y;
}

void monitorLoudnessBlock(MonitorLoudness *l,double power) {
    l->windows[l->offset]=power;
    l->offset=(l->offset+1)%30;
    if (l->filled<30) ++l->filled;
    if (l->filled<4) return;
    double momentary=0,shortTerm=0;
    for (unsigned i=0;i<l->filled;++i) {
        double block=l->windows[(l->offset+29-i)%30];
        if (i<4) momentary+=block;
        shortTerm+=block;
    }
    momentary/=4;
    l->momentary=dbTenths(momentary,-6.91);
    if (l->filled==30) l->shortTerm=dbTenths(shortTerm/30,-6.91);
    // Absolute -70 LUFS gate, then relative -10 LU gate (BS.1770: blocks above
    // both). Sums stay in linear power, in 0.1 LU bins. Bins above the
    // relative threshold pass whole; the bin holding it passes when its
    // blocks' mean power is above it, so the decision is off only for blocks
    // within 0.1 LU of the threshold.
    if (momentary>pow(10,(-70+.691)/10)) {
        unsigned bin=(unsigned)fmin(MonitorLoudnessBins-1,fmax(0,floor(100*log10(momentary)-6.91+700)));
        l->sum[bin]+=momentary;
        ++l->count[bin];
        l->gatedTotal+=momentary;
        ++l->gatedBlocks;
        const double relative=l->gatedTotal/l->gatedBlocks/10;
        unsigned gate=(unsigned)fmin(MonitorLoudnessBins-1,fmax(0,floor(100*log10(relative)-6.91+700)));
        double total=0;
        uint64_t blocks=0;
        for (unsigned i=gate;i<MonitorLoudnessBins;++i) {
            if (!l->count[i] || (i==gate && l->sum[i]/l->count[i]<=relative)) continue;
            total+=l->sum[i];
            blocks+=l->count[i];
        }
        if (blocks) l->integrated=dbTenths(total/blocks,-6.91);
    }
}

void monitorResetPeaks(MonitorMeter *meter) {
    meter->heldSamplePeak=meter->heldTruePeak=0;
    // A lamp still held from before the reset would light again.
    memset(meter->clockHold,0,sizeof meter->clockHold);
    // The reconstruction filter still holds the audio from before the reset.
    meter->truePeakSettle=VUReconstructionTaps;
}

static int peakTenths(double peak) {
    return peak>0 ? (int)lround(fmax(MonitorLevelFloor,fmin(200,200*log10(peak)))) : MonitorLevelFloor;
}

void monitorRestart(MonitorMeter *meter) {
    // The movement and every short window start from rest; the integrated
    // histogram and the peak maxima stay.
    memset(meter->meters,0,sizeof meter->meters);
    memset(meter->clockHold,0,sizeof meter->clockHold);
    memset(meter->blockPeak,0,sizeof meter->blockPeak);
    memset(meter->completedPeak,0,sizeof meter->completedPeak);
    memset(meter->rmsEnergy,0,sizeof meter->rmsEnergy);
    memset(meter->rmsWindows,0,sizeof meter->rmsWindows);
    memset(meter->ppm,0,sizeof meter->ppm);
    memset(meter->ppmPeak,0,sizeof meter->ppmPeak);
    meter->peakFrames=meter->rmsOffset=meter->rmsFilled=meter->ppmFrames=0;
    meter->signalHoldFrames=0;
    meter->truePeakSettle=0;   // the reconstruction filter starts from silence
    MonitorLoudness *l=&meter->loudness;
    memset(l->windows,0,sizeof l->windows);
    memset(l->shelf.state,0,sizeof l->shelf.state);
    memset(l->highPass.state,0,sizeof l->highPass.state);
    l->energy=0;
    l->offset=l->filled=l->frames=0;
    l->momentary=l->shortTerm=MonitorLevelFloor;
}

// A new sample rate (or the first call): every window, hold and ballistic
// state was sized for the old rate, so all of them start over.
static void resetForRate(MonitorMeter *meter) {
    monitorResetLoudness(meter);
    meter->calibration=vuCalibration(meter->rate);
    memset(meter->meters,0,sizeof meter->meters);
    memset(meter->clockHold,0,sizeof meter->clockHold);
    memset(meter->blockPeak,0,sizeof meter->blockPeak);
    memset(meter->completedPeak,0,sizeof meter->completedPeak);
    memset(meter->rmsEnergy,0,sizeof meter->rmsEnergy);
    memset(meter->rmsWindows,0,sizeof meter->rmsWindows);
    memset(meter->ppm,0,sizeof meter->ppm);
    memset(meter->ppmPeak,0,sizeof meter->ppmPeak);
    meter->peakFrames=meter->rmsOffset=meter->rmsFilled=meter->ppmFrames=0;
    meter->signalHoldFrames=0;   // counted in frames of the old rate
    meter->truePeakSettle=0;     // the reconstruction filter starts from silence
    meter->configuredRate=meter->rate;
}

MonitorReading monitorMeasure(MonitorMeter *meter,const float *left,const float *right,
                              size_t frames,unsigned stride,double trimDB,int referenceDB,bool truePeak) {
    if (!meter->rate) {
        // Nothing can be measured without a rate: report silence.
        MonitorReading idle={.vuTenths={-600,-600},.sampleLevelTenths={MonitorLevelFloor,MonitorLevelFloor},
            .rmsTenths={MonitorLevelFloor,MonitorLevelFloor},.ppmTenths={MonitorLevelFloor,MonitorLevelFloor},
            .momentaryTenths=MonitorLevelFloor,.shortTermTenths=MonitorLevelFloor,.integratedTenths=MonitorLevelFloor,
            .maxSamplePeakTenths=MonitorLevelFloor,.maxTruePeakTenths=MonitorLevelFloor};
        return idle;
    }
    if (meter->configuredRate!=meter->rate) resetForRate(meter);
    if (meter->truePeak!=truePeak) {
        for (unsigned c=0;c<2;++c) meter->clockHold[c][0]=meter->clockHold[c][2]=0;
        meter->truePeak=truePeak;
        meter->heldTruePeak=0;   // a maximum measured in only part of the time would mislead
    }
    double gain=pow(10,(trimDB+VUReferenceDBFS-referenceDB)/20);
    MonitorReading reading={0};
    const float *input[]={left,right};
    double maximumEnergy=0;
    unsigned peakPeriod=meter->rate*MonitorPeakWindowMS/1000;
    if (!peakPeriod) peakPeriod=1;
    unsigned ppmPeriod=meter->rate/1000;
    if (!ppmPeriod) ppmPeriod=1;
    double ppmAttack=1-pow(.2,100.0*ppmPeriod/meter->rate);
    double ppmRelease=pow(10,-24.0*ppmPeriod/(20*2.8*meter->rate));
    unsigned lampHold=meter->rate*VUIndicatorHoldMS/1000;
    for (unsigned c=0;c<2;++c) {
        double energy=0, blockPeak=meter->blockPeak[c];
        unsigned filled=meter->peakFrames, rmsOffset=meter->rmsOffset, rmsFilled=meter->rmsFilled;
        unsigned ppmFrames=meter->ppmFrames;
        double rmsEnergy=meter->rmsEnergy[c], ppm=meter->ppm[c], ppmPeak=meter->ppmPeak[c];
        for (size_t i=0;i<frames;++i) {
            double x=input[c] && isfinite(input[c][i*stride]) ? input[c][i*stride] : 0;
            double samplePeak=fabs(x);
            blockPeak=fmax(samplePeak,blockPeak);
            rmsEnergy+=x*x;
            ppmPeak=fmax(samplePeak,ppmPeak);
            if (++ppmFrames==ppmPeriod) {
                ppm=ppmPeak>ppm ? ppm+(ppmPeak-ppm)*ppmAttack : fmax(ppmPeak,ppm*ppmRelease);
                ppmFrames=0;
                ppmPeak=0;
            }
            if (++filled==peakPeriod) {
                meter->completedPeak[c]=blockPeak;
                meter->rmsWindows[c][rmsOffset]=rmsEnergy/peakPeriod;
                rmsOffset=(rmsOffset+1)%15;
                if (rmsFilled<15) ++rmsFilled;
                rmsEnergy=0;
                blockPeak=0;
                filled=0;
            }
            // The playback mix is already rendered. Full-scale hits are
            // observable here; earlier clipping cannot be inferred.
            bool fullScale=samplePeak>=8388607.0/8388608;
            // The VU and peak meters see the same mix but use separate gain and thresholds.
            double peak=samplePeak;
            if (truePeak) {
                double reconstructed=vuStepPeak(&meter->meters[c],&meter->calibration,x,gain);
                if (!meter->truePeakSettle || i>=meter->truePeakSettle) peak=reconstructed;
            } else vuStep(&meter->meters[c],&meter->calibration,x,gain);
            meter->heldSamplePeak=fmax(meter->heldSamplePeak,samplePeak);
            if (truePeak) meter->heldTruePeak=fmax(meter->heldTruePeak,peak);
            bool lit[]={peak>=.8912509381337456,fullScale,truePeak && peak>1.0+1e-9,samplePeak>=.8912509381337456};
            for (unsigned k=0;k<4;++k) {
                if (lit[k]) meter->clockHold[c][k]=lampHold;
                else if (meter->clockHold[c][k]) --meter->clockHold[c][k];
            }
            energy+=x*x;
        }
        meter->blockPeak[c]=blockPeak;
        meter->rmsEnergy[c]=rmsEnergy;
        meter->ppm[c]=ppm;
        meter->ppmPeak[c]=ppmPeak;
        double rms=0;
        for (unsigned i=0;i<rmsFilled;++i) rms+=meter->rmsWindows[c][i];
        reading.rmsTenths[c]=dbTenths(rmsFilled ? rms/rmsFilled : 0,100*log10(2));
        reading.ppmTenths[c]=dbTenths(ppm*ppm,0);
        reading.sampleLevelTenths[c]=(int)lround(200*log10(fmax(1e-5,fmin(1,meter->completedPeak[c]))));
        maximumEnergy=fmax(maximumEnergy,energy);
        reading.vuTenths[c]=(int)lround(10*fmax(-60,fmin(3,vuReading(&meter->meters[c]))));
        if (meter->clockHold[c][0]) reading.peakMask|=1u<<c;
        if (meter->clockHold[c][1]) reading.clipMask|=1u<<c;
        if (meter->clockHold[c][2]) reading.overMask|=1u<<c;
        if (meter->clockHold[c][3]) reading.samplePeakMask|=1u<<c;
    }
    meter->truePeakSettle=frames>=meter->truePeakSettle ? 0 : meter->truePeakSettle-(unsigned)frames;
    size_t windows=(meter->peakFrames+frames)/peakPeriod;
    meter->rmsOffset=(meter->rmsOffset+windows)%15;
    meter->rmsFilled=(unsigned)fmin(15,meter->rmsFilled+windows);
    meter->peakFrames=(meter->peakFrames+frames%peakPeriod)%peakPeriod;
    meter->ppmFrames=(meter->ppmFrames+frames%ppmPeriod)%ppmPeriod;
    MonitorLoudness *l=&meter->loudness;
    unsigned loudnessPeriod=meter->rate/10;
    if (!loudnessPeriod) loudnessPeriod=1;
    for (size_t i=0;i<frames;++i) {
        for (unsigned c=0;c<2;++c) {
            double x=input[c] && isfinite(input[c][i*stride]) ? input[c][i*stride] : 0;
            double y=weighted(&l->highPass,c,weighted(&l->shelf,c,x));
            l->energy+=y*y;
        }
        if (++l->frames==loudnessPeriod) {
            monitorLoudnessBlock(l,l->energy/loudnessPeriod);
            l->energy=0;
            l->frames=0;
        }
    }
    reading.maxSamplePeakTenths=peakTenths(meter->heldSamplePeak);
    reading.maxTruePeakTenths=truePeak ? peakTenths(meter->heldTruePeak) : MonitorLevelFloor;
    reading.momentaryTenths=l->momentary;
    reading.shortTermTenths=l->shortTerm;
    reading.integratedTenths=l->integrated;
    // Detect programme above a quiet noise floor, independently of meter trim.
    // Hysteresis and a short hold keep the status stable between notes.
    double threshold= meter->signalHoldFrames ? 1e-9 : 4e-9; // −90 / approximately −84 dBFS RMS
    if (frames && maximumEnergy >= threshold*frames) meter->signalHoldFrames=meter->rate/3;
    else if (frames>=meter->signalHoldFrames) meter->signalHoldFrames=0;
    else meter->signalHoldFrames-=frames;
    reading.signal=meter->signalHoldFrames>0;
    return reading;
}
