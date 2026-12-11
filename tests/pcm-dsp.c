#include "../src/pcm-dsp.h"
#include <assert.h>
#include <math.h>
#include <stdlib.h>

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
    profile.bandwidth=101;
    assert(!pcmProcess(input,length,48000,96000,profile).samples);
}
