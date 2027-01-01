#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

enum { PCMResamplerPhases=128 };
// Longest output pcmProcess makes: about 5.5 minutes at 192 kHz.
enum { PCMMaxOutputFrames=64000000 };
// An impulse response for pcmConvolve: at most this many frames, with at most
// this much padding (`lead`) on each side.
enum { PCMMaxImpulseFrames=16384, PCMMaxImpulseLead=65536 };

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

// Return false to abandon a long conversion (for example when playback stops).
typedef bool (*PCMContinue)(void *context);

PCMResult pcmProcess(const float *input,size_t frames,double inputRate,unsigned outputRate,PCMProfile profile);
// pcmProcess that checks `keepGoing` as it runs; an abandoned run returns no samples.
PCMResult pcmProcessWhile(const float *input,size_t frames,double inputRate,unsigned outputRate,PCMProfile profile,
                          PCMContinue keepGoing,void *context);

// Apply a stereo FIR in place, keeping the original playback duration.
bool pcmConvolve(PCMResult *audio,const PCMResult *impulse);
// As pcmConvolve, for an impulse whose time zero sits `lead` frames in: the
// output is advanced by `lead` so the audio keeps its timing. The impulse may
// be up to PCMMaxImpulseFrames frames plus `lead` frames of padding on each
// side, with `lead` at most PCMMaxImpulseLead.
bool pcmConvolveWhile(PCMResult *audio,const PCMResult *impulse,size_t lead,PCMContinue keepGoing,void *context);

// An impulse response (stereo, interleaved) brought to `outputRate` for
// pcmConvolve. Resampling keeps its discrete sum, so the filter's gain does not
// change with the rate ratio, and pads it so pre-ringing at the start of a
// minimum-phase response is not cut; `lead` returns where time zero landed.
// At most PCMMaxOutputFrames frames in.
PCMResult pcmResampleImpulse(const float *impulse,size_t frames,double sourceRate,unsigned outputRate,size_t *lead);
