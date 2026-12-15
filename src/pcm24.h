#pragma once

#include <math.h>
#include <stdint.h>

static inline int32_t pcm24Sample(float sample) {
    if (!isfinite(sample)) return 0;
    // Round to the nearest step: truncation toward zero leaves a one-step dead
    // band around zero.
    return (int32_t)lrintf(fminf(8388607.0f,fmaxf(-8388608.0f,sample*8388608.0f)));
}
