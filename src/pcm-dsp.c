#include "pcm-dsp.h"
#include <complex.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

enum { phases=PCMResamplerPhases, fftSize=65536 };
static void fft(double complex *data,size_t n,bool inverse) {
    for (size_t i=1,j=0;i<n;++i) {
        size_t bit=n/2;
        for (;j&bit;bit/=2) j^=bit;
        j^=bit;
        if (i<j) { double complex x=data[i]; data[i]=data[j]; data[j]=x; }
    }
    for (size_t step=2;step<=n;step*=2) {
        double angle=(inverse ? 2 : -2)*M_PI/step;
        double complex rotation=cos(angle)+I*sin(angle);
        for (size_t i=0;i<n;i+=step) {
            double complex w=1;
            for (size_t j=0;j<step/2;++j) {
                double complex a=data[i+j], b=data[i+j+step/2]*w;
                data[i+j]=a+b;
                data[i+j+step/2]=a-b;
                w*=rotation;
            }
        }
    }
    if (inverse) for (size_t i=0;i<n;++i) data[i]/=n;
}

static double bessel(double x) {
    double sum=1,term=1;
    for (unsigned k=1;k<=24;++k) {
        term*=x*x/(4.0*k*k);
        sum+=term;
    }
    return sum;
}

float *pcmResamplingKernels(PCMProfile profile,double ratio,int *anchor) {
    unsigned taps=profile.taps;
    size_t length=(size_t)taps*phases;
    double complex *impulse=calloc(fftSize,sizeof *impulse);
    float *table=malloc((length+ taps)*sizeof *table);
    if (!impulse || !table) {free(impulse); free(table); return NULL;}
    double cutoff=0.5*fmin(1,ratio)*profile.bandwidth/100;
    double a=profile.attenuation;
    double beta=a>50 ? .1102*(a-8.7) : .5842*pow(a-21,.4)+.07886*(a-21);
    double scale=bessel(beta);
    for (size_t i=0;i<length;++i) {
        double x=(double)i/phases-taps/2.0;
        double u=2*x/taps;
        double sinc=x==0 ? 2*cutoff : sin(2*M_PI*cutoff*x)/(M_PI*x);
        impulse[i]=sinc*bessel(beta*sqrt(fmax(0,1-u*u)))/scale;
    }
    *anchor=(int)taps/2;
    if (profile.phase) {
        // Homomorphic spectral factorization yields a causal minimum-phase
        // approximation of the windowed-sinc magnitude response.
        fft(impulse,fftSize,false);
        for (size_t i=0;i<fftSize;++i) impulse[i]=log(fmax(cabs(impulse[i]),1e-7));
        fft(impulse,fftSize,true);
        for (size_t i=1;i<fftSize/2;++i) impulse[i]*=2;
        for (size_t i=fftSize/2+1;i<fftSize;++i) impulse[i]=0;
        fft(impulse,fftSize,false);
        if (profile.phase==1) {
            // Blend linear and minimum phase in the frequency domain.
            *anchor=(int)taps/4;
            for (size_t i=0;i<fftSize;++i) {
                double bin=i<=fftSize/2 ? (double)i : (double)i-fftSize;
                impulse[i]=creal(impulse[i])+I*(0.5*cimag(impulse[i])-2*M_PI*bin*(*anchor)*phases/fftSize);
            }
        } else *anchor=0;
        for (size_t i=0;i<fftSize;++i) impulse[i]=cexp(impulse[i]);
        fft(impulse,fftSize,true);
    }
    for (unsigned phase=0;phase<=phases;++phase) {
        double sum=0;
        for (unsigned k=0;k<taps;++k) {
            double w=creal(impulse[k*phases+phase]);
            table[phase*taps+k]=(float)w;
            sum+=w;
        }
        if (fabs(sum)<1e-8) { free(impulse); free(table); return NULL; }
        for (unsigned k=0;k<taps;++k) table[phase*taps+k]/=(float)sum;
    }
    free(impulse);
    return table;
}
PCMResult pcmProcess(const float *input,size_t frames,double inputRate,unsigned rate,PCMProfile p) {
    PCMResult result={0};
    if (!input || !frames || !isfinite(inputRate) || inputRate<8000 || rate<8000 ||
        p.taps<32 || p.taps>256 || p.phase>2 || !(p.bandwidth>=70 && p.bandwidth<=99) ||
        !(p.attenuation>=40 && p.attenuation<=140) || !(p.eqHz>=20 && p.eqHz<rate/2.0) ||
        !(p.eqQ>=0.1 && p.eqQ<=20) || !(p.eqGain>=-18 && p.eqGain<=18) ||
        !(p.gain>=-24 && p.gain<=0) || !(p.crossfeed>=0 && p.crossfeed<=50) ||
        !(p.balance>=-12 && p.balance<=12)) return result;
    double ratio=rate/inputRate;
    double outputFrames=ceil(frames*ratio);
    if (outputFrames<1 || outputFrames>32000000) return result;
    int anchor=0;
    float *table=inputRate!=rate ? pcmResamplingKernels(p,ratio,&anchor) : NULL;
    if (inputRate!=rate && !table) return result;
    result.frames=(size_t)outputFrames;
    result.samples=malloc(result.frames*2*sizeof(float));
    if (!result.samples) { free(table); return (PCMResult){0}; }
    double w=2*M_PI*p.eqHz/rate, alpha=sin(w)/(2*p.eqQ);
    double A=pow(10,p.eqGain/40), norm=1+alpha/A;
    double b0=(1+alpha*A)/norm, b1=-2*cos(w)/norm, b2=(1-alpha*A)/norm;
    double a1=b1, a2=(1-alpha/A)/norm, gain=pow(10,p.gain/20);
    double z1[2]={0},z2[2]={0};
    double filter[2]={0}, wet=p.crossfeed/100;
    double smoothing=1-exp(-2*M_PI*700/rate);
    double balance[2]={pow(10,-fmax(0,p.balance)/20),pow(10,fmin(0,p.balance)/20)};
    for (size_t n=0;n<result.frames;++n) {
        double position=n/ratio;
        int64_t index=(int64_t)position;
        double phasePosition=(position-index)*phases;
        unsigned phase=(unsigned)fmin(phases-1,phasePosition);
        double fraction=phasePosition-phase;
        double stereo[2];
        for (unsigned c=0;c<2;++c) {
            double x=0;
            if (table) {
                for (unsigned k=0;k<p.taps;++k) {
                    int64_t i=index+anchor-(int64_t)k;
                    if (i>=0 && (uint64_t)i<frames) {
                        const float *weights=table+phase*p.taps+k;
                        x+=input[2*i+c]*(weights[0]+fraction*(weights[p.taps]-weights[0]));
                    }
                }
            } else if ((uint64_t)index<frames) x=input[2*index+c];
            x*=gain;
            if (p.eqGain!=0) {
                double y=b0*x+z1[c];
                z1[c]=b1*x-a1*y+z2[c];
                z2[c]=b2*x-a2*y;
                x=y;
            }
            stereo[c]=x;
        }
        if (p.swapChannels) { double left=stereo[0]; stereo[0]=stereo[1]; stereo[1]=left; }
        if (p.mono) stereo[0]=stereo[1]=(stereo[0]+stereo[1])/2;
        for (unsigned c=0;c<2;++c) filter[c]+=smoothing*(stereo[c]-filter[c]);
        for (unsigned c=0;c<2;++c) {
            double x=((1-wet)*stereo[c]+wet*filter[1-c])*balance[c];
            if (p.invertPolarity) x=-x;
            result.peak=fmax(result.peak,fabs(x));
            result.clipped+=x<-1 || x>=1;
            result.samples[2*n+c]=(float)x;
        }
    }
    free(table);
    return result;
}

bool pcmConvolve(PCMResult *audio,const PCMResult *impulse) {
    if (!audio->samples || !impulse->samples || !impulse->frames || impulse->frames>16384) return false;
    size_t n=4096;
    while (n<2*impulse->frames) n*=2;
    size_t history=impulse->frames-1, block=n-history;
    double complex *filter=calloc(n,sizeof *filter), *signal=calloc(n,sizeof *signal);
    float *previous=calloc(history+1,sizeof *previous);
    if (!filter || !signal || !previous) {
        free(filter); free(signal); free(previous);
        return false;
    }
    audio->peak=0;
    audio->clipped=0;
    for (unsigned c=0;c<2;++c) {
        memset(filter,0,n*sizeof *filter);
        memset(previous,0,(history+1)*sizeof *previous);
        for (size_t i=0;i<impulse->frames;++i) filter[i]=impulse->samples[2*i+c];
        fft(filter,n,false);
        for (size_t position=0;position<audio->frames;position+=block) {
            size_t count=audio->frames-position;
            if (count>block) count=block;
            memset(signal,0,n*sizeof *signal);
            for (size_t i=0;i<history;++i) signal[i]=previous[i];
            for (size_t i=0;i<count;++i) signal[history+i]=audio->samples[2*(position+i)+c];
            for (size_t i=0;i<history;++i) previous[i]=(float)creal(signal[count+i]);
            fft(signal,n,false);
            for (size_t i=0;i<n;++i) signal[i]*=filter[i];
            fft(signal,n,true);
            for (size_t i=0;i<count;++i) {
                double x=creal(signal[history+i]);
                audio->samples[2*(position+i)+c]=(float)x;
                audio->peak=fmax(audio->peak,fabs(x));
                audio->clipped+=x<-1 || x>=1;
            }
        }
    }
    free(previous); free(signal); free(filter);
    return true;
}
