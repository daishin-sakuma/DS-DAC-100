#include "driver-dsp.h"
#include <math.h>
#include <string.h>

static double gain(double db) { return pow(10,db/20); }

DriverBiquad driverEQFilter(unsigned type,unsigned channel,double hz,double db,double q,double rate) {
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

double driverEQMagnitudeDB(DriverBiquad filter,double hz,double rate) {
    double angle=2*M_PI*hz/rate;
    double real=cos(angle), imag=-sin(angle);
    double doubleReal=cos(2*angle), doubleImag=-sin(2*angle);
    double numerator=hypot(filter.b0+filter.b1*real+filter.b2*doubleReal,filter.b1*imag+filter.b2*doubleImag);
    double denominator=hypot(1+filter.a1*real+filter.a2*doubleReal,filter.a1*imag+filter.a2*doubleImag);
    return 20*log10(fmax(numerator/denominator,1e-12));
}

void driverDSPInit(DriverDSP *d,DriverDSPSettings p,unsigned rate) {
    memset(d,0,sizeof *d);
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
static double randomUnit(DriverDSP *d) {
    d->rng^=d->rng<<13; d->rng^=d->rng>>17; d->rng^=d->rng<<5;
    return (d->rng>>8)/16777216.0;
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
                for (unsigned c=0;c<2;++c) {
                    if (f->channel && f->channel!=c+1) continue;
                    double y=f->b0*x[c]+f->z1[c];
                    f->z1[c]=f->b1*x[c]-f->a1*y+f->z2[c];
                    f->z2[c]=f->b2*x[c]-f->a2*y;
                    x[c]=y;
                }
            }
            for (unsigned c=0;c<2;++c) d->crossfeedState[c]+=d->crossfeedAlpha*(x[c]-d->crossfeedState[c]);
            for (unsigned c=0;c<2;++c) {
                double y=(x[c]*(1-p->crossfeed)+p->crossfeed*d->crossfeedState[1-c])*d->channelGain[c];
                if (p->firCount[c]) {
                    d->firHistory[c][d->firCursor]=y;
                    y=0;
                    for (unsigned t=0;t<p->firCount[c];++t)
                        y+=p->fir[c][t]*d->firHistory[c][(d->firCursor+DSDACFIRCapacity-t)%DSDACFIRCapacity];
                }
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
                if (p->silence && x[c]==0) { d->shape[c]=0; samples[2*i+c]=0; continue; }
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
            samples[2*i+c]=(float)x[c];
        }
    }
}
