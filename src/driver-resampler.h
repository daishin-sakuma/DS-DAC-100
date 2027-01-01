#pragma once
// The polyphase resampler the ring reader runs when the DAC plays at another
// rate than Core Audio's: windowed-sinc kernels from pcm-dsp.c, applied to
// the ring's frames in place. USB worker only, apart from configure() by
// OnStartIO before the worker starts.
//
// Part of the driver's single translation unit (driver.mm): internal linkage.
#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <cstring>
extern "C" {
#include "pcm-dsp.h"
}

namespace {
// How many input frames behind the resampler's read position are valid audio
// since the stream (re)started. Kept as a saturating count, not as a difference
// of free-running 32-bit positions, which wraps after 2^32 input frames (about
// 6 hours at 192 kHz) and would drop valid history for a moment.
struct SRCHistory {
    static constexpr unsigned limit=1u<<20;   // far more than any kernel's taps
    unsigned frames=0;
    void reset() { frames=0; }
    void advance(unsigned count) { frames=count>=limit-frames ? limit : frames+count; }
    bool covers(unsigned back) const { return back<=frames; }
};

// Reads stereo frames from a ring of `Capacity` frames.
template <unsigned Capacity> class RingResampler {
public:
    ~RingResampler() { free(kernel_); }
    bool active() const { return kernel_!=nullptr; }
    // The ring index of the next input frame (its kernel's anchor tap).
    unsigned position() const { return index_; }

    // A new stream from `inRate` to `outRate`; resamples only when they
    // differ. False when the kernels could not be made.
    bool configure(unsigned inRate,unsigned outRate,PCMProfile profile) {
        free(kernel_);
        kernel_=nullptr;
        index_=0;
        history_.reset();
        fraction_=0;
        step_=double(inRate)/outRate;
        if (outRate!=inRate) {
            taps_=profile.taps;
            kernel_=pcmResamplingKernels(profile,1/step_,&anchor_);
            if (!kernel_) return false;
        }
        return true;
    }
    // Resume at ring index `head` with no history (the DAC reconnected).
    void restart(unsigned head) {
        index_=head;
        history_.reset();
        fraction_=0;
    }
    // Skip `frames` input frames, which stay valid history.
    void skip(unsigned frames) {
        index_+=frames;
        history_.advance(frames);
    }
    // How many input frames must lie between the read position and `head`
    // for render() to make `frames` output frames: the taps ahead of the last
    // frame's anchor, and the frames the position moves by (its fraction can
    // carry one more).
    unsigned needed(unsigned frames) const { return (unsigned)anchor_+2+(unsigned)std::ceil(frames*step_); }
    // Up to `frames` output frames from the ring's frames before `head`.
    // Returns how many it made: it stops where the kernel would read past head.
    unsigned render(const float *ring,unsigned head,float *samples,unsigned frames) {
        unsigned count=0;
        for (;count<frames && head-index_>(unsigned)anchor_ &&
               head-index_>=(unsigned)(fraction_+step_);++count) {
            double phase=fraction_*PCMResamplerPhases;
            unsigned row=std::min<unsigned>((unsigned)phase,PCMResamplerPhases-1);
            double sub=phase-row;
            float stereo[2]={};
            for (unsigned k=0;k<taps_;++k) {
                int offset=anchor_-(int)k;
                if (offset<0 && !history_.covers((unsigned)-offset)) continue;
                unsigned index=index_+offset;
                float *coeff=kernel_+row*taps_+k;
                float weight=coeff[0]+sub*(coeff[taps_]-coeff[0]);
                stereo[0]+=ring[2*(index%Capacity)]*weight;
                stereo[1]+=ring[2*(index%Capacity)+1]*weight;
            }
            std::memcpy(samples+2*count,stereo,sizeof stereo);
            fraction_+=step_;
            unsigned advance=(unsigned)fraction_;
            index_+=advance;
            history_.advance(advance);
            fraction_-=advance;
        }
        return count;
    }
    // The ring's read position (tail) with the kernel's history kept behind
    // the resampler: only frames older than every tap are given back.
    unsigned keepHistory(unsigned tail) const { return index_-tail>taps_ ? index_-taps_ : tail; }

private:
    float *kernel_=nullptr;   // (PCMResamplerPhases + 1) rows of taps_
    unsigned index_=0, taps_=0;
    int anchor_=0;
    SRCHistory history_;
    double fraction_=0, step_=1;
};
}
