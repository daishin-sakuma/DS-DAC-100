#include "../src/pcm-dsp.h"
#include <assert.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

static bool stopAtOnce(void *context) { (void)context; return false; }
static double peakFrom(const PCMResult *result,size_t start,unsigned channel) {
    double peak=0;
    for (size_t i=start;i<result->frames;++i) peak=fmax(peak,fabs(result->samples[2*i+channel]));
    return peak;
}
static double rms(const PCMResult *result,size_t skip) {
    double sum=0;
    for (size_t i=skip;i<result->frames-skip;++i) sum+=pow(result->samples[2*i],2);
    return sqrt(sum/(result->frames-2*skip));
}

int main(void) {
    enum { length=4096 };
    float input[2*length];
    PCMProfile profile={.bandwidth=94,.attenuation=100,.eqHz=1000,.eqQ=0.707,.taps=128};
    for (size_t i=0;i<length;++i) input[2*i]=input[2*i+1]=(float)(0.2*sin(2*M_PI*1000*i/48000));
    PCMResult flat=pcmProcess(input,length,48000,48000,profile);
    assert(flat.samples && flat.frames==length && flat.samples[32]==input[32]);
    profile.eqGain=6;
    PCMResult boosted=pcmProcess(input,length,48000,48000,profile);
    assert(boosted.samples && fabs(rms(&boosted,512)/rms(&flat,512)-pow(10,6.0/20))<0.01);
    free(flat.samples);
    free(boosted.samples);
    profile.eqGain=0;
    for (unsigned phase=0;phase<3;++phase) {
        profile.phase=phase;
        PCMResult up=pcmProcess(input,length,48000,96000,profile);
        assert(up.samples && up.frames==length*2);
        assert(fabs(rms(&up,512)-0.2/sqrt(2))<0.003);
        free(up.samples);
    }
    float step[1024]={0};
    step[512]=step[513]=1;
    profile.phase=0;
    PCMResult linear=pcmProcess(step,512,48000,96000,profile);
    profile.phase=2;
    PCMResult minimum=pcmProcess(step,512,48000,96000,profile);
    assert(linear.samples && minimum.samples);
    assert(fabs(linear.samples[2*511])>0.1 && fabs(minimum.samples[2*511])<1e-6);
    free(linear.samples);
    free(minimum.samples);
    profile.phase=0;
    for (size_t i=0;i<length;++i) input[2*i]=input[2*i+1]=(float)(0.2*sin(2*M_PI*30000*i/96000));
    PCMResult down=pcmProcess(input,length,96000,48000,profile);
    assert(down.samples && rms(&down,256)<0.0005);
    free(down.samples);
    for (size_t i=0;i<2*length;++i) input[i]=0;
    input[2*4094]=1;
    float impulse[]={0,0,0.25f,0.5f};
    PCMResult samples={.samples=input,.frames=length};
    PCMResult ir={.samples=impulse,.frames=2};
    assert(pcmConvolve(&samples,&ir));
    assert(fabs(input[2*4095]-0.25)<1e-6 && fabs(input[2*4095+1])<1e-6);
    // The right channel convolves with its own impulse.
    memset(input,0,sizeof input);
    input[2*4094+1]=1;
    PCMResult rightSamples={.samples=input,.frames=length};
    float rightImpulse[]={0,0.5f,0,0.25f};
    PCMResult rightIR={.samples=rightImpulse,.frames=2};
    assert(pcmConvolve(&rightSamples,&rightIR));
    assert(fabs(input[2*4094+1]-0.5)<1e-6 && fabs(input[2*4095+1]-0.25)<1e-6 && fabs(input[2*4095])<1e-6);

    // Non-integer ratios use the interpolation between polyphase rows.
    const double ratios[][2]={{44100,48000},{48000,44100},{44100,192000}};
    for (unsigned r=0;r<3;++r) {
        for (size_t i=0;i<length;++i) input[2*i]=input[2*i+1]=(float)(0.2*sin(2*M_PI*1000*i/ratios[r][0]));
        PCMResult converted=pcmProcess(input,length,ratios[r][0],(unsigned)ratios[r][1],profile);
        assert(converted.samples && fabs(rms(&converted,600)-0.2/sqrt(2))<0.003);
        free(converted.samples);
    }

    profile.bandwidth=94;
    // A non-finite source sample is silence, not a NaN in every later sample.
    for (size_t i=0;i<length;++i) input[2*i]=input[2*i+1]=(float)(0.2*sin(2*M_PI*1000*i/48000));
    input[2*100]=NAN;
    input[2*200+1]=INFINITY;
    for (unsigned r=0;r<2;++r) {
        PCMResult clean=pcmProcess(input,length,48000,r ? 96000 : 48000,profile);
        assert(clean.samples);
        for (size_t i=0;i<clean.frames*2;++i) assert(isfinite(clean.samples[i]));
        free(clean.samples);
    }
    // A conversion that is told to stop returns nothing.
    assert(!pcmProcessWhile(input,length,48000,96000,profile,stopAtOnce,NULL).samples);

    // Kernel arguments outside the design's range are refused.
    int anchor=0;
    PCMProfile bad=profile;
    bad.taps=512; assert(!pcmResamplingKernels(bad,2,&anchor));
    bad=profile; bad.taps=0; assert(!pcmResamplingKernels(bad,2,&anchor));
    bad=profile; bad.attenuation=20; assert(!pcmResamplingKernels(bad,2,&anchor));
    bad=profile; bad.bandwidth=0; assert(!pcmResamplingKernels(bad,2,&anchor));
    assert(!pcmResamplingKernels(profile,NAN,&anchor) && !pcmResamplingKernels(profile,2,NULL));
    float *table=pcmResamplingKernels(profile,2,&anchor);
    assert(table);
    free(table);

    // A correction impulse keeps its gain across rate changes: a unit impulse
    // (at time zero, as a minimum-phase response starts) passes a -6 dBFS sine
    // at the same level whether it was made at a lower or a higher rate.
    const double irRates[][2]={{44100,192000},{192000,44100},{48000,96000}};
    for (unsigned r=0;r<3;++r) {
        float unit[2*64]={0};
        unit[0]=unit[1]=1;
        size_t lead=0;
        PCMResult ir=pcmResampleImpulse(unit,64,irRates[r][0],(unsigned)irRates[r][1],&lead);
        assert(ir.samples && lead>0);
        double sum[2]={0};
        for (size_t i=0;i<ir.frames;++i) for (unsigned c=0;c<2;++c) sum[c]+=ir.samples[2*i+c];
        assert(fabs(sum[0]-1)<0.01 && fabs(sum[1]-1)<0.01);
        const unsigned rate=(unsigned)irRates[r][1];
        const size_t frames=rate/4;
        PCMResult sine={.samples=malloc(frames*2*sizeof(float)),.frames=frames};
        assert(sine.samples);
        for (size_t i=0;i<frames;++i) sine.samples[2*i]=sine.samples[2*i+1]=(float)(0.5*sin(2*M_PI*1000*i/rate));
        assert(pcmConvolveWhile(&sine,&ir,lead,NULL,NULL));
        assert(sine.frames==frames);
        assert(fabs(peakFrom(&sine,frames/2,0)-0.5)<0.01 && fabs(peakFrom(&sine,frames/2,1)-0.5)<0.01);
        // Time zero stays put: the output follows the input, not `lead` behind.
        const double expected=0.5*sin(2*M_PI*1000*(frames/2)/(double)rate);
        assert(fabs(sine.samples[2*(frames/2)]-expected)<0.02);
        free(sine.samples);
        free(ir.samples);
    }
    // A response just within 16384 frames at the output rate is accepted
    // although its padding takes it past that.
    {
        const size_t frames=3600;   // 15,673 frames at 192 kHz, plus padding
        float *longIR=calloc(frames*2,sizeof(float));
        assert(longIR);
        longIR[0]=longIR[1]=1;
        size_t lead=0;
        PCMResult ir=pcmResampleImpulse(longIR,frames,44100,192000,&lead);
        assert(ir.samples && ir.frames>16384 && ir.frames-2*lead<=16384);
        PCMResult audio={.samples=calloc(8192*2,sizeof(float)),.frames=8192};
        assert(audio.samples && pcmConvolveWhile(&audio,&ir,lead,NULL,NULL));
        free(audio.samples); free(ir.samples); free(longIR);
    }
    // The padding has a limit of its own. Without one, a large `lead` let an
    // impulse of any length through (the limit on its length grows with the
    // lead), and the sizes made from it could wrap.
    {
        const size_t frames=PCMMaxImpulseFrames+2*(size_t)PCMMaxImpulseLead+2;
        PCMResult ir={.samples=calloc(frames*2,sizeof(float)),.frames=frames};
        PCMResult audio={.samples=calloc(64*2,sizeof(float)),.frames=64};
        assert(ir.samples && audio.samples);
        ir.samples[0]=ir.samples[1]=1;
        assert(!pcmConvolveWhile(&audio,&ir,PCMMaxImpulseLead+1,NULL,NULL));   // the lead is too long
        assert(!pcmConvolveWhile(&audio,&ir,SIZE_MAX/2+1,NULL,NULL));          // 2*lead wraps to 0
        assert(!pcmConvolveWhile(&audio,&ir,SIZE_MAX,NULL,NULL));
        assert(!pcmConvolveWhile(&audio,&ir,PCMMaxImpulseLead,NULL,NULL));     // two frames over the limit
        assert(audio.frames==64);                                              // and the audio is left as it was
        // An impulse response too long to resample is refused before any
        // memory is taken for it (its length is not read: nothing is copied).
        size_t lead=7;
        PCMResult none=pcmResampleImpulse(ir.samples,(size_t)PCMMaxOutputFrames+1,44100,192000,&lead);
        assert(!none.samples && !none.frames && lead==0);
        none=pcmResampleImpulse(ir.samples,SIZE_MAX/2,44100,192000,&lead);
        assert(!none.samples && lead==0);
        free(audio.samples); free(ir.samples);
    }
    profile.bandwidth=101;
    assert(!pcmProcess(input,length,48000,96000,profile).samples);
}
