#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

enum { PCMResamplerPhases=128 };

typedef struct {
    double bandwidth, attenuation, gain, eqHz, eqQ, eqGain, crossfeed, balance;
    unsigned taps, phase; // 0 linear, 1 intermediate, 2 minimum
    bool mono, swapChannels, invertPolarity;
} PCMProfile;

typedef struct {
    float *samples;
    size_t frames;
    double peak;
    size_t clipped;
} PCMResult;

// (PCMResamplerPhases + 1) rows of profile.taps coefficients. Caller frees.
float *pcmResamplingKernels(PCMProfile profile,double ratio,int *anchor);

PCMResult pcmProcess(const float *input,size_t frames,double inputRate,unsigned outputRate,PCMProfile profile);

// Apply a stereo FIR in place, keeping the original playback duration.
bool pcmConvolve(PCMResult *audio,const PCMResult *impulse);
