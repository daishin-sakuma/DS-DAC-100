#pragma once

// Lock-free recording for the HAL IO thread and the USB worker. Neither may
// block or log, so they post fixed-size records and fold measurements into
// atomics. A background thread in the driver drains both once a second.

#include "diagnostic-events.h"
#include <array>
#include <atomic>
#include <cstdint>
#include <limits>
#include <mach/mach_time.h>

struct DiagnosticRecord {
    uint64_t index = 0;
    uint64_t host = 0;
    unsigned type = 0;
    int64_t a = 0, b = 0, c = 0;
};

class DiagnosticJournal {
public:
    static constexpr unsigned capacity = 2048;

    void post(unsigned type, int64_t a = 0, int64_t b = 0, int64_t c = 0) noexcept {
        const uint64_t index = next_.fetch_add(1, std::memory_order_relaxed);
        Slot &slot = slots_[index % capacity];
        slot.seq.store(0, std::memory_order_relaxed);
        std::atomic_thread_fence(std::memory_order_release);
        slot.host.store(mach_absolute_time(), std::memory_order_relaxed);
        slot.type.store(type, std::memory_order_relaxed);
        slot.a.store(a, std::memory_order_relaxed);
        slot.b.store(b, std::memory_order_relaxed);
        slot.c.store(c, std::memory_order_relaxed);
        slot.seq.store(index + 1, std::memory_order_release);
    }

    // Calls f(record) for each complete record at or after `from`, in order.
    // Returns the index to resume from and counts records lost to
    // wraparound. It stops at a record still being written (its thread took
    // the index and has not finished the slot yet) and resumes there next
    // time: going on past it would drop that record without counting it.
    template <class F> uint64_t drain(uint64_t from, uint64_t &lost, F f) const {
        const uint64_t end = next_.load(std::memory_order_acquire);
        if (end - from > capacity) {
            lost += end - from - capacity;
            from = end - capacity;
        }
        for (uint64_t i = from; i < end; ++i) {
            const Slot &slot = slots_[i % capacity];
            const uint64_t seq = slot.seq.load(std::memory_order_acquire);
            // A later record already took the slot: this one is lost.
            if (seq > i + 1) { ++lost; continue; }
            if (seq != i + 1) return i;
            DiagnosticRecord r;
            r.index = i;
            r.host = slot.host.load(std::memory_order_relaxed);
            r.type = slot.type.load(std::memory_order_relaxed);
            r.a = slot.a.load(std::memory_order_relaxed);
            r.b = slot.b.load(std::memory_order_relaxed);
            r.c = slot.c.load(std::memory_order_relaxed);
            std::atomic_thread_fence(std::memory_order_acquire);
            // Overwritten while it was read (the journal went once around).
            if (slot.seq.load(std::memory_order_relaxed) != i + 1) { ++lost; continue; }
            f(r);
        }
        return end;
    }
    uint64_t posted() const { return next_.load(std::memory_order_acquire); }

private:
    struct Slot {
        std::atomic<uint64_t> seq{0}, host{0};
        std::atomic<unsigned> type{0};
        std::atomic<int64_t> a{0}, b{0}, c{0};
    };
    std::array<Slot, capacity> slots_{};
    std::atomic<uint64_t> next_{0};
};

template <class T> static inline void atomicMax(std::atomic<T> &target, T value) {
    T current = target.load(std::memory_order_relaxed);
    while (value > current && !target.compare_exchange_weak(current, value, std::memory_order_relaxed)) {}
}
template <class T> static inline void atomicMin(std::atomic<T> &target, T value) {
    T current = target.load(std::memory_order_relaxed);
    while (value < current && !target.compare_exchange_weak(current, value, std::memory_order_relaxed)) {}
}

// One second of measurements. Writers only add, max or min; the publisher
// swaps every field back to its neutral value.
struct DiagnosticWindow {
    // HAL IO thread
    std::atomic<uint32_t> writes{0}, writeFrames{0}, maxWrite{0};
    std::atomic<uint32_t> minWrite{std::numeric_limits<uint32_t>::max()};
    std::atomic<uint64_t> maxWriteGap{0};          // host ticks between writes
    std::atomic<int64_t> maxLevel{0};              // ring frames after a write
    // USB worker
    std::atomic<uint32_t> reads{0}, readFrames{0};
    std::atomic<int64_t> minLevel{std::numeric_limits<int64_t>::max()}; // ring frames after a read
    std::atomic<uint64_t> maxReadGap{0};           // host ticks between render calls
    std::atomic<uint64_t> maxLoopGap{0}, maxRender{0};
    std::atomic<uint32_t> faults{0};
    // Core Audio timeline: how far behind "now" the reader plays (lag) and how
    // far ahead of "now" HAL delivers (lead). Frames, may be negative.
    std::atomic<int64_t> minLag{std::numeric_limits<int64_t>::max()}, maxLag{std::numeric_limits<int64_t>::min()};
    std::atomic<int64_t> minLead{std::numeric_limits<int64_t>::max()};

    struct Snapshot {
        uint32_t writes, writeFrames, maxWrite, minWrite, reads, readFrames, faults;
        uint64_t maxWriteGap, maxReadGap, maxLoopGap, maxRender;
        int64_t maxLevel, minLevel, minLag, maxLag, minLead;
    };
    Snapshot take() {
        Snapshot s;
        s.writes = writes.exchange(0);
        s.writeFrames = writeFrames.exchange(0);
        s.maxWrite = maxWrite.exchange(0);
        s.minWrite = minWrite.exchange(std::numeric_limits<uint32_t>::max());
        s.maxWriteGap = maxWriteGap.exchange(0);
        s.maxLevel = maxLevel.exchange(0);
        s.reads = reads.exchange(0);
        s.readFrames = readFrames.exchange(0);
        s.minLevel = minLevel.exchange(std::numeric_limits<int64_t>::max());
        s.maxReadGap = maxReadGap.exchange(0);
        s.maxLoopGap = maxLoopGap.exchange(0);
        s.maxRender = maxRender.exchange(0);
        s.faults = faults.exchange(0);
        s.minLag = minLag.exchange(std::numeric_limits<int64_t>::max());
        s.maxLag = maxLag.exchange(std::numeric_limits<int64_t>::min());
        s.minLead = minLead.exchange(std::numeric_limits<int64_t>::max());
        return s;
    }
};
