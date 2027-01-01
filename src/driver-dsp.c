#include "driver-dsp.h"
#include "pcm24.h"
#include <math.h>
#include <complex.h>
#include <string.h>

static double gain(double db) { return pow(10,db/20); }

// The true-peak estimate. The waveform between two samples is reconstructed
// at the quarter points with a Blackman-windowed sinc, each phase scaled to
// unity gain at DC.
static void peakKernel(double kernel[DSDACPeakPhases-1][DSDACPeakTaps]) {
    for (unsigned phase=1;phase<DSDACPeakPhases;++phase) {
        double sum=0, *taps=kernel[phase-1];
        for (unsigned k=0;k<DSDACPeakTaps;++k) {
            double x=(double)k-(DSDACPeakTaps/2-1)-phase/(double)DSDACPeakPhases;
            double angle=2*M_PI*x/DSDACPeakTaps;
            taps[k]=(.42+.5*cos(angle)+.08*cos(2*angle))*sin(M_PI*x)/(M_PI*x);
            sum+=taps[k];
        }
        for (unsigned k=0;k<DSDACPeakTaps;++k) taps[k]/=sum;
    }
}

// The largest magnitude of `sample` and of the points reconstructed around
// the middle of the history, which trail it by half the taps.
static double reconstructedPeak(DriverPeakHistory *state,const double kernel[DSDACPeakPhases-1][DSDACPeakTaps],double sample) {
    if (!isfinite(sample)) sample=0;
    state->history[state->next]=state->history[state->next+DSDACPeakTaps]=sample;
    state->next=(state->next+1)%DSDACPeakTaps;
    const double *history=state->history+state->next;
    double peak=fmax(fabs(sample),fabs(history[DSDACPeakTaps/2-1]));
    for (unsigned phase=1;phase<DSDACPeakPhases;++phase) {
        double value=0;
        for (unsigned k=0;k<DSDACPeakTaps;++k) value+=history[k]*kernel[phase-1][k];
        peak=fmax(peak,fabs(value));
    }
    return peak;
}

DriverBiquad driverEQFilter(unsigned type,unsigned channel,double hz,double db,double q,double rate) {
    // Without a rate, a frequency or a Q there is no filter to design (the
    // coefficients would not be numbers): the signal passes unchanged.
    if (!(rate>0) || !(hz>0) || !(q>0)) return (DriverBiquad){.b0=1,.channel=channel};
    double angle=2*M_PI*fmin(hz,rate*.475)/rate;
    double cosine=cos(angle), sine=sin(angle);
    double alpha=sine/(2*q), A=pow(10,db/40);
    double b0=1,b1=0,b2=0,a0=1,a1=0,a2=0;
    switch (type) {
        case DSDACFilterPeak:
            b0=1+alpha*A; b1=-2*cosine; b2=1-alpha*A;
            a0=1+alpha/A; a1=b1; a2=1-alpha/A;
            break;
        case DSDACFilterLowShelf: case DSDACFilterHighShelf: {
            double slope=2*sqrt(A)*sine/sqrt(2);
            double direction=type==DSDACFilterLowShelf ? 1 : -1;
            double c=cosine*direction;
            b0=A*((A+1)-(A-1)*c+slope);
            b1=direction*2*A*((A-1)-(A+1)*c);
            b2=A*((A+1)-(A-1)*c-slope);
            a0=(A+1)+(A-1)*c+slope;
            a1=-direction*2*((A-1)+(A+1)*c);
            a2=(A+1)+(A-1)*c-slope;
            break;
        }
        case DSDACFilterHighPass: case DSDACFilterLowPass:
            b0=b2=(1+(type==DSDACFilterHighPass ? cosine : -cosine))/2;
            b1=(type==DSDACFilterHighPass ? -2 : 2)*b0;
            a0=1+alpha; a1=-2*cosine; a2=1-alpha;
            break;
        case DSDACFilterNotch:
            b0=b2=1; b1=-2*cosine;
            a0=1+alpha; a1=b1; a2=1-alpha;
            break;
        default: break;
    }
    return (DriverBiquad){.b0=b0/a0,.b1=b1/a0,.b2=b2/a0,
        .a1=a1/a0,.a2=a2/a0,.channel=channel};
}

static void addFilter(DriverDSP *d,unsigned type,unsigned channel,double hz,double db,double q) {
    if (type >= DSDACFilterPeak && type <= DSDACFilterNotch)
        d->filters[d->filterCount++]=driverEQFilter(type,channel,hz,db,q,d->rate);
}

static double complex filterResponse(DriverBiquad filter,double hz,double rate) {
    double angle=2*M_PI*hz/rate;
    double complex z=cos(angle)-I*sin(angle), zz=z*z;
    return (filter.b0+filter.b1*z+filter.b2*zz)/(1+filter.a1*z+filter.a2*zz);
}

static double magnitudeDB(double complex value) { return 20*log10(fmax(cabs(value),1e-12)); }

double driverEQMagnitudeDB(DriverBiquad filter,double hz,double rate) {
    return magnitudeDB(filterResponse(filter,hz,rate));
}

void driverEQResponse(const DriverBiquad *filters,unsigned count,double hz,double rate,double result[2]) {
    double complex ll=1,lr=0,rl=0,rr=1;
    for (unsigned i=0;i<count;++i) {
        DriverBiquad filter=filters[i];
        double complex h=filterResponse(filter,hz,rate);
        if (filter.channel>=3) {
            double complex a=(h+1)*.5, b=(h-1)*(filter.channel==3 ? .5 : -.5);
            double complex l=ll,r=lr;
            ll=a*l+b*rl; lr=a*r+b*rr;
            rl=b*l+a*rl; rr=b*r+a*rr;
        } else {
            if (filter.channel!=2) {ll*=h; lr*=h;}
            if (filter.channel!=1) {rl*=h; rr*=h;}
        }
    }
    result[0]=magnitudeDB(ll);
    result[1]=magnitudeDB(rr);
}

void driverDSPInit(DriverDSP *d,DriverDSPSettings p,unsigned rate) {
    memset(d,0,sizeof *d);
    // The FIR history holds DSDACFIRCapacity taps; never trust a caller's count.
    for (unsigned c=0;c<4;++c) if (p.firCount[c]>DSDACFIRCapacity) p.firCount[c]=DSDACFIRCapacity;
    // Nothing below can be set up without a rate: pass the signal through.
    if (!rate) { p.bypass=1; p.truePeak=0; }
    d->settings=p;
    d->rate=rate;
    d->inputGain=gain(p.inputGain);
    d->outputGain=gain(p.outputGain);
    d->channelGain[0]=gain(p.leftGain)*(p.invertLeft ? -1 : 1);
    d->channelGain[1]=gain(p.rightGain)*(p.invertRight ? -1 : 1);
    d->crossfeedAlpha=1-exp(-2*M_PI*p.crossfeedHz/rate);
    d->ceiling=gain(p.limiterDB);
    d->limiterGain=1;
    d->limiterRelease=exp(-1/(.1*rate));
    d->delays[0]=(unsigned)fmin(DSDACDelayCapacity-1,round(rate*p.leftDelayMs/1000));
    d->delays[1]=(unsigned)fmin(DSDACDelayCapacity-1,round(rate*p.rightDelayMs/1000));
    d->scale=p.bits==16 ? 32768 : 8388608;
    d->rng=0xe275a31d;
    if (p.truePeak) peakKernel(d->peakKernel);
    if (p.dcHz) addFilter(d,DSDACFilterHighPass,0,p.dcHz,0,.707);
    if (p.deemphasis) {
        // Bilinear transform of (1+s*15 us)/(1+s*50 us).
        double pole=1+.0001*rate;
        d->filters[d->filterCount++]=(DriverBiquad){.b0=(1+.00003*rate)/pole,
            .b1=(1-.00003*rate)/pole,.a1=(1-.0001*rate)/pole};
    }
    for (unsigned i=0;i<DSDACFilterCount;++i)
        addFilter(d,p.filterType[i],p.filterChannel[i],p.filterHz[i],p.filterGain[i],p.filterQ[i]);
}
// The stream restarts (the DAC came back after a reconnect): what the DSP
// remembers of the signal before it goes, so that the silence the ring gives
// while it refills stays silence, and the new programme does not start on the
// tail of the old one. That is the filters' state (equaliser, DC, de-emphasis),
// the crossfeed's, the FIR and delay lines, the noise shaper's error and the
// true-peak history; the limiter starts again at unity gain, as after
// driverDSPInit. What is kept: the settings and coefficients, the dither's
// generator (its noise carries on, it is not a memory of the signal) and the
// session's peak, true peak and clip count. No allocation: the USB worker
// calls this between two renders.
void driverDSPResetHistory(DriverDSP *d) {
    for (unsigned i=0;i<sizeof d->filters/sizeof *d->filters;++i)
        for (unsigned c=0;c<2;++c) d->filters[i].z1[c]=d->filters[i].z2[c]=0;
    memset(d->delay,0,sizeof d->delay);
    memset(d->firHistory,0,sizeof d->firHistory);
    memset(d->peakHistory,0,sizeof d->peakHistory);
    d->crossfeedState[0]=d->crossfeedState[1]=0;
    d->shape[0]=d->shape[1]=0;
    d->cursor=d->firCursor=0;
    d->limiterGain=1;
}
static double randomUnit(DriverDSP *d) {
    d->rng^=d->rng<<13; d->rng^=d->rng>>17; d->rng^=d->rng<<5;
    return (d->rng>>8)/16777216.0;
}
static double filterSample(DriverBiquad *f,unsigned c,double x) {
    double y=f->b0*x+f->z1[c];
    f->z1[c]=f->b1*x-f->a1*y+f->z2[c];
    f->z2[c]=f->b2*x-f->a2*y;
    return y;
}

void driverDSPRender(DriverDSP *d,float *samples,unsigned frames) {
    DriverDSPSettings *p=&d->settings;
    for (unsigned i=0;i<frames;++i) {
        double x[]={samples[2*i],samples[2*i+1]};
        for (unsigned c=0;c<2;++c) if (!isfinite(x[c])) x[c]=0;
        if (!p->bypass) {
            if (p->swap) { double left=x[0]; x[0]=x[1]; x[1]=left; }
            double left=x[0],right=x[1];
            x[0]=(p->matrix[0]*left+p->matrix[1]*right)*d->inputGain;
            x[1]=(p->matrix[2]*left+p->matrix[3]*right)*d->inputGain;
            if (p->mono) x[0]=x[1]=(x[0]+x[1])*.5;
            for (unsigned j=0;j<d->filterCount;++j) {
                DriverBiquad *f=&d->filters[j];
                if (f->channel>=3) {
                    double mid=(x[0]+x[1])*.5, side=(x[0]-x[1])*.5;
                    if (f->channel==3) mid=filterSample(f,0,mid);
                    else side=filterSample(f,0,side);
                    x[0]=mid+side;
                    x[1]=mid-side;
                } else {
                    for (unsigned c=0;c<2;++c)
                        if (!f->channel || f->channel==c+1) x[c]=filterSample(f,c,x[c]);
                }
            }
            for (unsigned c=0;c<2;++c) d->crossfeedState[c]+=d->crossfeedAlpha*(x[c]-d->crossfeedState[c]);
            double routed[2];
            for (unsigned c=0;c<2;++c) {
                routed[c]=x[c]*(1-p->crossfeed)+p->crossfeed*d->crossfeedState[1-c];
                d->firHistory[c][d->firCursor]=routed[c];
            }
            for (unsigned c=0;c<2;++c) {
                double y=p->firCount[c] ? 0 : routed[c];
                for (unsigned t=0;t<p->firCount[c];++t)
                    y+=p->fir[c][t]*d->firHistory[c][(d->firCursor+DSDACFIRCapacity-t)%DSDACFIRCapacity];
                for (unsigned t=0;t<p->firCount[c+2];++t)
                    y+=p->fir[c+2][t]*d->firHistory[1-c][(d->firCursor+DSDACFIRCapacity-t)%DSDACFIRCapacity];
                // The channel's trim and polarity, on what it puts out: after
                // everything mixed into it, the other channel's part through
                // the cross FIR included (which once came with the other
                // channel's trim and polarity instead).
                y*=d->channelGain[c];
                if (d->delays[c]) {
                    d->delay[c][d->cursor]=(float)y;
                    y=d->delay[c][(d->cursor+DSDACDelayCapacity-d->delays[c])%DSDACDelayCapacity];
                }
                x[c]=y*d->outputGain;
            }
            d->cursor=(d->cursor+1)%DSDACDelayCapacity;
            d->firCursor=(d->firCursor+1)%DSDACFIRCapacity;
            if (p->limiter) {
                double high=fmax(fabs(x[0]),fabs(x[1]));
                double desired=high>d->ceiling ? d->ceiling/high : 1;
                d->limiterGain=fmin(desired,1+(d->limiterGain-1)*d->limiterRelease);
                x[0]*=d->limiterGain; x[1]*=d->limiterGain;
            }
        }
        for (unsigned c=0;c<2;++c) {
            d->peak=fmax(d->peak,fabs(x[c]));
            if (x[c]>=1 || x[c]<-1) ++d->clips;
            if (!p->bypass && (p->quantization || p->bits==16)) {
                if (p->silence && x[c]==0) d->shape[c]=0;
                else {
                    double y=x[c]*d->scale;
                    if (p->quantization>=2) {
                        double a=randomUnit(d),b=randomUnit(d);
                        y+=a-b;
                    }
                    if (p->quantization==3) y+=.72*d->shape[c];
                    double rounded=p->quantization ? nearbyint(y) : trunc(y);
                    double limited=fmax(-d->scale,fmin(d->scale-1,rounded));
                    d->shape[c]=limited==rounded ? y-rounded : 0;
                    x[c]=limited/d->scale;
                }
            }
            samples[2*i+c]=(float)x[c];
            if (p->truePeak) {
                double observed=reconstructedPeak(&d->peakHistory[c],d->peakKernel,pcm24Sample(samples[2*i+c])/8388608.0);
                d->truePeak=fmax(d->truePeak,observed);
            }
        }
    }
}
