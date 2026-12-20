#pragma once
// Recursive filters (EQ, DC filter, crossfeed, meter ballistics, K-weighting)
// fed digital silence decay into subnormal numbers within seconds and stay
// there. Intel processors take a microcode assist, around a hundred cycles,
// for each operation on one, which can multiply the cost of the DSP on the
// real-time USB thread. Flushed to zero, the tail simply ends: it is far below
// anything a 24-bit sample or a meter reading can show. Apple silicon handles
// subnormals at full speed and is left as it is.
// The mode is per thread: set it on the thread that runs the DSP.
#if defined(__x86_64__)
#include <xmmintrin.h>
static inline unsigned denormalsFlushBegin(void) {
    const unsigned saved=_mm_getcsr();
    _mm_setcsr(saved|0x8040);   // flush to zero (bit 15), denormals are zero (bit 6)
    return saved;
}
static inline void denormalsFlushEnd(unsigned saved) { _mm_setcsr(saved); }
// Whether this thread is safe from slow subnormal arithmetic (for tests).
static inline int denormalsSafe(void) { return (_mm_getcsr()&0x8040)==0x8040; }
#else
static inline unsigned denormalsFlushBegin(void) { return 0; }
static inline void denormalsFlushEnd(unsigned saved) { (void)saved; }
static inline int denormalsSafe(void) { return 1; }
#endif
