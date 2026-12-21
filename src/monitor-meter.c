#include "monitor-meter.h"
#include <math.h>
#include <string.h>

// PPM, IEC 60268-10 Type II: a 10 ms burst of 5 kHz reads 2 dB and a 5 ms burst
// 4 dB below its steady reading (each ±0.75 dB), and the reading falls 24 dB in
// 2.8 s. One integrator cannot do both: tuned for 10 ms it under-reads 5 ms by
// over a dB. Two integrators charging towards the full-wave rectified signal
// with these time constants, averaged, give -2.0 and -4.0 dB (and -9.7 dB at
// 1.5 ms, -17 dB at 0.5 ms). They run at the four reconstructed points of each
// sample, so they follow the waveform between samples as an analogue meter
// does: the response is the same at every sample rate and flat within 0.1 dB
// from 20 Hz to 20 kHz (on the samples alone, 16 kHz at 48 kHz read 1 dB low).
// A steady sine charges them to 0.973 of its peak; the gain makes it read its
// peak level (a square wave, without the sine's dips, reads 0.2 dB above it).
static const double PPMSlowChargeSeconds=.0046,PPMFastChargeSeconds=.00132,PPMSineGain=1.027537;
static const double PPMFallDB=24,PPMFallSeconds=2.8;
// RMS as an RMS meter measures it: the squared signal through an exponential
// average, as an analogue RMS detector does, timed as a VU meter is: it
// reaches 99% of a step in 300 ms and falls back 20 dB in 300 ms (66.7 dB a
// second), so RMS and VU rise and fall together. A steady tone reads the same
// as over any window, and when the sound stops the reading falls steadily
// instead of holding and then dropping out of sight once a fixed window has
// emptied.
static const double RMSTimeConstant=.3/4.605170185988091;   // 300 ms / ln 100
// Below this a filter or integrator state is silence for every reading; flushed
// to zero so long silence never leaves the analysis on subnormal numbers, which
// are slow on Intel processors.
static const double MonitorStateFloor=1e-30;

static int dbTenths(double power,double offset) {
    if (power<=0) return MonitorLevelFloor;
    return (int)lround(fmax(MonitorLevelFloor,fmin(99,100*log10(power)+offset)));
}

void monitorResetLoudness(MonitorMeter *meter) {
    MonitorLoudness *l=&meter->loudness;
    // Cleared in place: the histogram is too large for a temporary on the audio
    // thread's stack.
    memset(l,0,sizeof *l);
    l->momentary=l->shortTerm=l->integrated=MonitorLevelFloor;
    l->range=-1;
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
    l->measureShelf=l->shelf;
    l->measureHighPass=l->highPass;
}

static double weighted(MonitorWeightFilter *filter,unsigned channel,double x) {
    double *z=filter->state[channel];
    double y=filter->b0*x+z[0];
    z[0]=filter->b1*x-filter->a1*y+z[1];
    z[1]=filter->b2*x-filter->a2*y;
    return y;
}

void monitorResetPeaks(MonitorMeter *meter) {
    meter->heldSamplePeak=meter->heldTruePeak=0;
    // A lamp still held from before the reset would light again, and come
    // back as afterglow.
    memset(meter->clockHold,0,sizeof meter->clockHold);
    // The reconstruction trails its input: its first points after the reset
    // still lie between samples from before it.
    meter->truePeakSettle=MonitorTruePeakDelay;
}

static int peakTenths(double peak) {
    return peak>0 ? (int)lround(fmax(MonitorLevelFloor,fmin(200,200*log10(peak)))) : MonitorLevelFloor;
}

void monitorResetIntegrated(MonitorMeter *meter) {
    MonitorLoudness *l=&meter->loudness;
    memset(l->sum,0,sizeof l->sum);
    memset(l->count,0,sizeof l->count);
    memset(l->groupSum,0,sizeof l->groupSum);
    memset(l->groupCount,0,sizeof l->groupCount);
    memset(l->rangeCount,0,sizeof l->rangeCount);
    memset(l->rangeGroupCount,0,sizeof l->rangeGroupCount);
    l->rangeTotal=0;
    l->rangeBlocks=0;
    l->range=-1;
    l->measuredFrames=0;
    l->gatedTotal=0;
    l->gatedBlocks=0;
    l->topBin=0;
    l->integrated=MonitorLevelFloor;
    // The measurement's own filters and blocks start empty, as at a new start:
    // nothing from before the reset reaches it, not even the filters' ringing,
    // and its 400 ms and 3 s windows begin at the reset.
    memset(l->measureShelf.state,0,sizeof l->measureShelf.state);
    memset(l->measureHighPass.state,0,sizeof l->measureHighPass.state);
    memset(l->measureWindows,0,sizeof l->measureWindows);
    l->measureEnergy=0;
    l->measureOffset=l->measureFilled=l->measureFrames=0;
}

void monitorRestart(MonitorMeter *meter) {
    // The movement and every short window start from rest.
    memset(meter->meters,0,sizeof meter->meters);
    memset(meter->clockHold,0,sizeof meter->clockHold);
    memset(meter->blockPeak,0,sizeof meter->blockPeak);
    memset(meter->completedPeak,0,sizeof meter->completedPeak);
    memset(meter->rmsPower,0,sizeof meter->rmsPower);
    memset(meter->ppmSlow,0,sizeof meter->ppmSlow);
    memset(meter->ppmFast,0,sizeof meter->ppmFast);
    meter->peakFrames=0;
    meter->signalHoldFrames=0;
    meter->truePeakSettle=0;   // the reconstruction filter starts from silence
    MonitorLoudness *l=&meter->loudness;
    memset(l->windows,0,sizeof l->windows);
    memset(l->shelf.state,0,sizeof l->shelf.state);
    memset(l->highPass.state,0,sizeof l->highPass.state);
    l->energy=0;
    l->offset=l->filled=l->frames=0;
    l->momentary=l->shortTerm=MonitorLevelFloor;
    // The measurement's blocks start over too (a block spanning the pause
    // would mix audio from both sides of it); what they measured stays.
    memset(l->measureShelf.state,0,sizeof l->measureShelf.state);
    memset(l->measureHighPass.state,0,sizeof l->measureHighPass.state);
    memset(l->measureWindows,0,sizeof l->measureWindows);
    l->measureEnergy=0;
    l->measureOffset=l->measureFilled=l->measureFrames=0;
}

// EBU Tech 3342: short-term values above -70 LUFS, then above 20 LU below
// their power mean; the range is the spread from the 10th to the 95th
// percentile of what is left.
static void loudnessRangeBlock(MonitorLoudness *l,double power) {
    if (!(power>pow(10,(-70+.691)/10))) return;
    const double lufs=10*log10(power)-.691;
    const unsigned bin=(unsigned)fmin(MonitorLoudnessBins-1,fmax(0,floor((lufs+70)*100)));
    ++l->rangeCount[bin];
    ++l->rangeGroupCount[bin/MonitorLoudnessGroupBins];
    l->rangeTotal+=power;
    ++l->rangeBlocks;
    const double gateLUFS=10*log10(l->rangeTotal/l->rangeBlocks)-.691-20;
    const unsigned gate=(unsigned)fmin(MonitorLoudnessBins-1,fmax(0,ceil((gateLUFS+70)*100)));
    uint64_t total=0;
    const unsigned firstGroup=gate/MonitorLoudnessGroupBins;
    for (unsigned i=gate;i<(firstGroup+1)*MonitorLoudnessGroupBins && i<MonitorLoudnessBins;++i) total+=l->rangeCount[i];
    for (unsigned g=firstGroup+1;g<MonitorLoudnessGroups;++g) total+=l->rangeGroupCount[g];
    if (total<2) { l->range=-1; return; }
    // The bins holding the 10th and 95th percentiles of the gated values.
    const uint64_t lowRank=(uint64_t)ceil(.10*total), highRank=(uint64_t)ceil(.95*total);
    uint64_t seen=0;
    int low=-1, high=-1;
    for (unsigned i=gate;i<MonitorLoudnessBins && high<0;) {
        // Whole groups at a time where neither rank falls inside.
        if (i%MonitorLoudnessGroupBins==0 && i/MonitorLoudnessGroupBins>firstGroup) {
            const uint64_t g=l->rangeGroupCount[i/MonitorLoudnessGroupBins];
            if (seen+g<(low<0 ? lowRank : highRank)) { seen+=g; i+=MonitorLoudnessGroupBins; continue; }
        }
        seen+=l->rangeCount[i];
        if (low<0 && seen>=lowRank) low=(int)i;
        if (seen>=highRank) high=(int)i;
        ++i;
    }
    if (low>=0 && high>=0) l->range=(int)lround((high-low)/10.0);   // 0.01 LU bins to tenths
}

// The momentary (400 ms) and short-term (3 s) values shown, from 10 ms
// sub-blocks of K-weighted mean power.
static void displaySubBlock(MonitorLoudness *l,double power) {
    l->windows[l->offset]=power;
    l->offset=(l->offset+1)%MonitorDisplaySubBlocks;
    if (l->filled<MonitorDisplaySubBlocks) ++l->filled;
    if (l->filled<MonitorMomentarySubBlocks) return;
    double momentary=0,shortTerm=0;
    for (unsigned i=0;i<l->filled;++i) {
        double block=l->windows[(l->offset+MonitorDisplaySubBlocks-1-i)%MonitorDisplaySubBlocks];
        if (i<MonitorMomentarySubBlocks) momentary+=block;
        shortTerm+=block;
    }
    l->momentary=dbTenths(momentary/MonitorMomentarySubBlocks,-6.91);
    if (l->filled==MonitorDisplaySubBlocks) l->shortTerm=dbTenths(shortTerm/MonitorDisplaySubBlocks,-6.91);
}

// The integrated value and the range, from the blocks since the last reset.
static void measureBlock(MonitorLoudness *l,double power) {
    l->measureWindows[l->measureOffset]=power;
    l->measureOffset=(l->measureOffset+1)%30;
    if (l->measureFilled<30) ++l->measureFilled;
    if (l->measureFilled<4) return;
    double momentary=0,shortTerm=0;
    for (unsigned i=0;i<l->measureFilled;++i) {
        double block=l->measureWindows[(l->measureOffset+29-i)%30];
        if (i<4) momentary+=block;
        shortTerm+=block;
    }
    momentary/=4;
    if (l->measureFilled==30) loudnessRangeBlock(l,shortTerm/30);
    // Absolute -70 LUFS gate, then relative -10 LU gate (BS.1770: blocks above
    // both). Sums stay in linear power. Bins above the relative threshold pass
    // whole; the bin holding the threshold passes when its blocks' mean power
    // is above it, so the decision is off only for blocks within 0.01 LU of it.
    if (momentary>pow(10,(-70+.691)/10)) {
        double lufs=10*log10(momentary)-.691;
        unsigned bin=(unsigned)fmin(MonitorLoudnessBins-1,fmax(0,floor((lufs+70)*100)));
        l->sum[bin]+=momentary;
        ++l->count[bin];
        l->groupSum[bin/MonitorLoudnessGroupBins]+=momentary;
        ++l->groupCount[bin/MonitorLoudnessGroupBins];
        if (bin>l->topBin) l->topBin=bin;
        l->gatedTotal+=momentary;
        ++l->gatedBlocks;
        double relative=l->gatedTotal/l->gatedBlocks/10;
        double gateLUFS=10*log10(relative)-.691;
        unsigned gate=(unsigned)fmin(MonitorLoudnessBins-1,fmax(0,floor((gateLUFS+70)*100)));
        double total=0;
        uint64_t blocks=0;
        // The gate's bin on its own, the rest of its group bin by bin, then
        // whole groups up to the highest.
        if (gate<=l->topBin && l->count[gate] && l->sum[gate]/l->count[gate]>relative) {
            total+=l->sum[gate];
            blocks+=l->count[gate];
        }
        const unsigned group=gate/MonitorLoudnessGroupBins, topGroup=l->topBin/MonitorLoudnessGroupBins;
        const unsigned groupEnd=(group+1)*MonitorLoudnessGroupBins;
        for (unsigned i=gate+1;i<groupEnd && i<=l->topBin;++i) {
            total+=l->sum[i];
            blocks+=l->count[i];
        }
        for (unsigned g=group+1;g<=topGroup;++g) {
            total+=l->groupSum[g];
            blocks+=l->groupCount[g];
        }
        if (blocks) l->integrated=dbTenths(total/blocks,-6.91);
    }
}

void monitorLoudnessBlock(MonitorLoudness *l,double power) {
    for (unsigned i=0;i<MonitorSubBlocksPerBlock;++i) displaySubBlock(l,power);
    measureBlock(l,power);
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
    memset(meter->rmsPower,0,sizeof meter->rmsPower);
    memset(meter->ppmSlow,0,sizeof meter->ppmSlow);
    memset(meter->ppmFast,0,sizeof meter->ppmFast);
    meter->peakFrames=0;
    meter->signalHoldFrames=0;   // counted in frames of the old rate
    meter->configuredRate=meter->rate;
    const unsigned rate=meter->rate;
    meter->peakPeriod=rate*MonitorPeakWindowMS/1000 ? rate*MonitorPeakWindowMS/1000 : 1;
    // The PPM steps at the four reconstructed points of each sample.
    const double pointRate=(double)rate*VUReconstructionPhases;
    meter->ppmSlowCharge=1-exp(-1/(PPMSlowChargeSeconds*pointRate));
    meter->ppmFastCharge=1-exp(-1/(PPMFastChargeSeconds*pointRate));
    meter->ppmFall=pow(10,-PPMFallDB/(20*PPMFallSeconds*pointRate));
    meter->rmsCharge=1-exp(-1/(RMSTimeConstant*rate));
    meter->lampHold=rate*VUIndicatorHoldMS/1000;
    meter->loudnessPeriod=rate/10 ? rate/10 : 1;
    meter->displayPeriod=rate/100 ? rate/100 : 1;
    meter->gain=0;   // recomputed below for the current trim
}

static void flushFilter(MonitorWeightFilter *filter) {
    for (unsigned c=0;c<2;++c)
        for (unsigned k=0;k<2;++k) if (fabs(filter->state[c][k])<MonitorStateFloor) filter->state[c][k]=0;
}
static void flushStates(MonitorMeter *meter) {
    for (unsigned c=0;c<2;++c) {
        VUMeter *m=&meter->meters[c];
        if (fabs(m->position)<MonitorStateFloor && fabs(m->velocity)<MonitorStateFloor) m->position=m->velocity=0;
    }
    MonitorLoudness *l=&meter->loudness;
    flushFilter(&l->shelf);
    flushFilter(&l->highPass);
    flushFilter(&l->measureShelf);
    flushFilter(&l->measureHighPass);
}

MonitorReading monitorMeasure(MonitorMeter *meter,const float *left,const float *right,
                              size_t frames,unsigned stride,double trimDB,int referenceDB,bool truePeak) {
    if (!meter->rate) {
        // Nothing can be measured without a rate: report silence.
        MonitorReading idle={.vuHundredths={-6000,-6000},.vuTenths={-600,-600},.sampleLevelTenths={MonitorLevelFloor,MonitorLevelFloor},
            .rmsTenths={MonitorLevelFloor,MonitorLevelFloor},.ppmTenths={MonitorLevelFloor,MonitorLevelFloor},
            .momentaryTenths=MonitorLevelFloor,.shortTermTenths=MonitorLevelFloor,.integratedTenths=MonitorLevelFloor,
            .maxSamplePeakTenths=MonitorLevelFloor,.maxTruePeakTenths=MonitorLevelFloor,.loudnessRangeTenths=-1};
        return idle;
    }
    if (meter->configuredRate!=meter->rate) resetForRate(meter);
    if (meter->truePeak!=truePeak) {
        for (unsigned c=0;c<2;++c) meter->clockHold[c][0]=meter->clockHold[c][2]=0;
        meter->truePeak=truePeak;
        meter->heldTruePeak=0;   // a maximum measured in only part of the time would mislead
        meter->truePeakSettle=MonitorTruePeakDelay;
    }
    const double warning=truePeak && meter->truePeakWarning>0 ? meter->truePeakWarning : .8912509381337456;
    if (!(meter->gain>0) || meter->gainTrim!=trimDB || meter->gainReference!=referenceDB) {
        meter->gain=pow(10,(trimDB+VUReferenceDBFS-referenceDB)/20);
        meter->gainTrim=trimDB;
        meter->gainReference=referenceDB;
    }
    const double gain=meter->gain;
    // The host turns the VU model off while no VU scale is shown; the needle
    // restarts from rest when shown again. The reconstruction history it
    // shares with the true peak is kept: true peak may have fed it meanwhile.
    const bool vu=!meter->vuOff;
    if (vu && meter->vuWasOff) {
        for (unsigned c=0;c<2;++c) meter->meters[c].position=meter->meters[c].velocity=0;
    }
    meter->vuWasOff=!vu;
    MonitorReading reading={0};
    const float *input[]={left,right};
    double maximumEnergy=0;
    const unsigned peakPeriod=meter->peakPeriod, lampHold=meter->lampHold;
    const double ppmSlowCharge=meter->ppmSlowCharge, ppmFastCharge=meter->ppmFastCharge, ppmFall=meter->ppmFall;
    for (unsigned c=0;c<2;++c) {
        // Lamps lit (or still held) at any sample of this buffer.
        bool shown[4];
        for (unsigned k=0;k<4;++k) shown[k]=!frames && meter->clockHold[c][k]>0;
        double energy=0, blockPeak=meter->blockPeak[c], callPeak=-1;
        unsigned filled=meter->peakFrames;
        const double rmsCharge=meter->rmsCharge;
        double rmsPower=meter->rmsPower[c], ppmSlow=meter->ppmSlow[c], ppmFast=meter->ppmFast[c];
        // The VU movement and the reconstruction run in blocks; the per-sample
        // loop below uses their results. The reconstruction always runs: the
        // PPM follows its points, true peak its peaks.
        enum { Chunk=512 };
        double chunk[Chunk],peaks[Chunk],points[VUReconstructionPhases*Chunk];
        size_t chunkStart=0,chunkLength=0;
        for (size_t i=0;i<frames;++i) {
            if (i==chunkStart+chunkLength) {
                chunkStart=i;
                chunkLength=frames-i<Chunk ? frames-i : Chunk;
                for (size_t j=0;j<chunkLength;++j) {
                    double value=input[c] ? input[c][(i+j)*stride] : 0;
                    chunk[j]=isfinite(value) ? value : 0;
                }
                if (vu) vuProcess(&meter->meters[c],&meter->calibration,chunk,chunkLength,gain,peaks,points);
                else reconstructedPeaks(&meter->meters[c].input,&meter->calibration,chunk,chunkLength,peaks,points);
            }
            double x=chunk[i-chunkStart];
            double samplePeak=fabs(x);
            blockPeak=fmax(samplePeak,blockPeak);
            rmsPower+=rmsCharge*(x*x-rmsPower);
            const double *point=points+VUReconstructionPhases*(i-chunkStart);
            for (unsigned k=0;k<VUReconstructionPhases;++k) {
                ppmSlow*=ppmFall;
                ppmFast*=ppmFall;
                if (point[k]>ppmSlow) ppmSlow+=ppmSlowCharge*(point[k]-ppmSlow);
                if (point[k]>ppmFast) ppmFast+=ppmFastCharge*(point[k]-ppmFast);
            }
            if (++filled==peakPeriod) {
                // Several windows can complete in one call; keep the highest, so
                // a short peak early in a long buffer still reaches the meters.
                callPeak=fmax(callPeak,blockPeak);
                blockPeak=0;
                filled=0;
            }
            // The playback mix is already rendered. Full-scale hits are
            // observable here; earlier clipping cannot be inferred.
            bool fullScale=samplePeak>=8388607.0/8388608;
            // The VU and peak meters see the same mix but use separate gain and thresholds.
            double peak=truePeak && (!meter->truePeakSettle || i>=meter->truePeakSettle) ? peaks[i-chunkStart] : samplePeak;
            meter->heldSamplePeak=fmax(meter->heldSamplePeak,samplePeak);
            if (truePeak) meter->heldTruePeak=fmax(meter->heldTruePeak,peak);
            bool lit[]={peak>=warning,fullScale,truePeak && peak>1.0+1e-9,samplePeak>=.8912509381337456};
            for (unsigned k=0;k<4;++k) {
                if (lit[k]) meter->clockHold[c][k]=lampHold;
                else if (meter->clockHold[c][k]) --meter->clockHold[c][k];
                if (meter->clockHold[c][k]) shown[k]=true;
            }
            energy+=x*x;
        }
        if (callPeak>=0) meter->completedPeak[c]=callPeak;
        meter->blockPeak[c]=blockPeak;
        meter->rmsPower[c]=rmsPower<MonitorStateFloor ? 0 : rmsPower;
        meter->ppmSlow[c]=ppmSlow<MonitorStateFloor ? 0 : ppmSlow;
        meter->ppmFast[c]=ppmFast<MonitorStateFloor ? 0 : ppmFast;
        // AES17: a full-scale sine reads 0 dBFS (its mean square is half).
        reading.rmsTenths[c]=dbTenths(rmsPower,100*log10(2));
        const double ppm=(ppmSlow+ppmFast)/2*PPMSineGain;
        reading.ppmTenths[c]=dbTenths(ppm*ppm,0);
        reading.sampleLevelTenths[c]=(int)lround(200*log10(fmax(1e-5,fmin(1,meter->completedPeak[c]))));
        maximumEnergy=fmax(maximumEnergy,energy);
        reading.vuHundredths[c]=vu ? (int)lround(100*fmax(-60,fmin(3,vuReading(&meter->meters[c])))) : -6000;
        reading.vuTenths[c]=vu ? (int)lround(10*fmax(-60,fmin(3,vuReading(&meter->meters[c])))) : -600;
        if (shown[0]) reading.peakMask|=1u<<c;
        if (shown[1]) reading.clipMask|=1u<<c;
        if (shown[2]) reading.overMask|=1u<<c;
        if (shown[3]) reading.samplePeakMask|=1u<<c;
    }
    meter->truePeakSettle=frames>=meter->truePeakSettle ? 0 : meter->truePeakSettle-(unsigned)frames;
    meter->peakFrames=(meter->peakFrames+frames%peakPeriod)%peakPeriod;
    MonitorLoudness *l=&meter->loudness;
    const unsigned loudnessPeriod=meter->loudnessPeriod;
    for (size_t i=0;i<frames;++i) {
        for (unsigned c=0;c<2;++c) {
            double x=input[c] && isfinite(input[c][i*stride]) ? input[c][i*stride] : 0;
            double y=weighted(&l->highPass,c,weighted(&l->shelf,c,x));
            l->energy+=y*y;
            double z=weighted(&l->measureHighPass,c,weighted(&l->measureShelf,c,x));
            l->measureEnergy+=z*z;
        }
        if (++l->frames==meter->displayPeriod) {
            displaySubBlock(l,l->energy/meter->displayPeriod);
            l->energy=0;
            l->frames=0;
        }
        // Blocks of the measurement count from its reset.
        if (++l->measureFrames==loudnessPeriod) {
            measureBlock(l,l->measureEnergy/loudnessPeriod);
            l->measureEnergy=0;
            l->measureFrames=0;
        }
    }
    l->measuredFrames+=frames;
    flushStates(meter);
    reading.loudnessRangeTenths=l->range;
    reading.measuredSeconds=(double)l->measuredFrames/meter->rate;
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
