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
    // The design runs in one fftSize buffer and reads taps*phases+1 points of
    // it, so taps stays below fftSize/phases. Kaiser's formula needs at least
    // 21 dB, and the cutoff a bandwidth within (0, 100] %.
    if (!anchor || profile.taps<8 || (size_t)profile.taps*phases>=fftSize || profile.phase>2 ||
        !(isfinite(ratio) && ratio>0) || !(profile.bandwidth>0 && profile.bandwidth<=100) ||
        !(isfinite(profile.attenuation) && profile.attenuation>=21)) return NULL;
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
    return pcmProcessWhile(input,frames,inputRate,rate,p,NULL,NULL);
}
PCMResult pcmProcessWhile(const float *input,size_t frames,double inputRate,unsigned rate,PCMProfile p,
                          PCMContinue keepGoing,void *context) {
    PCMResult result={0};
    if (!input || !frames || !isfinite(inputRate) || inputRate<8000 || rate<8000 ||
        p.taps<32 || p.taps>256 || p.phase>2 || !(p.bandwidth>=70 && p.bandwidth<=99) ||
        !(p.attenuation>=40 && p.attenuation<=140) || !(p.eqHz>=20 && p.eqHz<rate/2.0) ||
        !(p.eqQ>=0.1 && p.eqQ<=20) || !(p.eqGain>=-18 && p.eqGain<=18) ||
        !(p.gain>=-24 && p.gain<=0) || !(p.crossfeed>=0 && p.crossfeed<=50) ||
        !(p.balance>=-12 && p.balance<=12)) return result;
    double ratio=rate/inputRate;
    double outputFrames=ceil(frames*ratio);
    if (outputFrames<1 || outputFrames>PCMMaxOutputFrames) return result;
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
        if (keepGoing && !(n&65535) && !keepGoing(context)) {
            free(table); free(result.samples);
            return (PCMResult){0};
        }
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
                    // A NaN or infinity in the source would spread through the
                    // filters to every later sample; treat it as silence.
                    if (i>=0 && (uint64_t)i<frames && isfinite(input[2*i+c])) {
                        const float *weights=table+phase*p.taps+k;
                        x+=input[2*i+c]*(weights[0]+fraction*(weights[p.taps]-weights[0]));
                    }
                }
            } else if ((uint64_t)index<frames && isfinite(input[2*index+c])) x=input[2*index+c];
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
    return pcmConvolveWhile(audio,impulse,0,NULL,NULL);
}
bool pcmConvolveWhile(PCMResult *audio,const PCMResult *impulse,size_t lead,PCMContinue keepGoing,void *context) {
    // The padding is on top of the limit. The lead has a limit of its own:
    // without one, a large lead would let through an impulse of any length,
    // and the sizes computed below would wrap.
    if (!audio || !impulse || !audio->samples || !audio->frames || !impulse->samples || !impulse->frames ||
        lead>PCMMaxImpulseLead || impulse->frames>PCMMaxImpulseFrames+2*lead || lead>=impulse->frames ||
        audio->frames>SIZE_MAX/(2*sizeof(float))-lead) return false;
    // With a lead, run `lead` frames past the end on silence and drop the
    // first `lead` output frames, so the result lines up with the input.
    const size_t frames=audio->frames;
    if (lead) {
        float *longer=realloc(audio->samples,(frames+lead)*2*sizeof(float));
        if (!longer) return false;
        memset(longer+2*frames,0,lead*2*sizeof(float));
        audio->samples=longer;
        audio->frames=frames+lead;
    }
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
            if (keepGoing && !keepGoing(context)) {
                free(previous); free(signal); free(filter);
                audio->frames=frames;
                return false;
            }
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
    if (lead) {
        memmove(audio->samples,audio->samples+2*lead,frames*2*sizeof(float));
        audio->frames=frames;
        audio->peak=0;
        audio->clipped=0;
        for (size_t i=0;i<frames*2;++i) {
            const double x=audio->samples[i];
            audio->peak=fmax(audio->peak,fabs(x));
            audio->clipped+=x<-1 || x>=1;
        }
    }
    return true;
}

PCMResult pcmResampleImpulse(const float *impulse,size_t frames,double sourceRate,unsigned rate,size_t *lead) {
    PCMResult result={0};
    if (lead) *lead=0;
    if (!impulse || !frames || frames>PCMMaxOutputFrames || !lead || !isfinite(sourceRate) || sourceRate<8000 ||
        rate<8000) return result;
    const PCMProfile neutral={.bandwidth=94,.attenuation=100,.eqHz=1000,.eqQ=0.707,.taps=128};
    if (sourceRate==rate) return pcmProcess(impulse,frames,sourceRate,rate,neutral);
    // At least half the kernel of silence on each side keeps the resampler's
    // ringing around the first and last taps. When the rates allow it, the
    // pad is a whole number of frames at both rates, so time zero lands
    // exactly on an output frame instead of up to half a frame off.
    size_t pad=neutral.taps/2;
    const double whole=rint(sourceRate);
    if (whole==sourceRate) {
        uint64_t a=(uint64_t)whole, b=rate;
        while (b) { const uint64_t t=a%b; a=b; b=t; }
        const uint64_t step=(uint64_t)whole/a;          // source frames per whole output frame
        if (step<=1024) pad=(size_t)((pad+step-1)/step*step);   // every pair of common rates fits (192 kHz to 44.1 kHz needs 640)
    }
    float *padded=calloc((frames+2*pad)*2,sizeof(float));
    if (!padded) return result;
    memcpy(padded+2*pad,impulse,frames*2*sizeof(float));
    result=pcmProcess(padded,frames+2*pad,sourceRate,rate,neutral);
    free(padded);
    if (!result.samples) return result;
    // The resampler preserves a waveform's amplitude, so n times the rate
    // gives n times the samples, and the filter's gain (its sum) grows n-fold.
    const double scale=sourceRate/rate;
    result.peak=0;
    for (size_t i=0;i<result.frames*2;++i) {
        result.samples[i]=(float)(result.samples[i]*scale);
        result.peak=fmax(result.peak,fabs(result.samples[i]));
    }
    *lead=(size_t)llround(pad*rate/sourceRate);
    return result;
}
