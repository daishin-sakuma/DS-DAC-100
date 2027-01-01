#pragma once
// Core Audio's timeline, as the driver's zero timestamps define it, and the
// ring position HAL wrote last with its sample time. The reader compares the
// two to know how far it trails HAL's "now" (the lag it controls).
//
// Each is a sequence lock: the count is odd while a write is in progress,
// and a reader keeps a copy only when the count was even and unchanged
// around it. Lock-free for readers on every thread. It takes one write at a
// time: each is written from more than one place, but never from two at
// once, as noted below; two writes at once would leave a torn value.
//
// Part of the driver's single translation unit (driver.mm): internal linkage.
#include <atomic>
#include <cstdint>

namespace {
// HAL's sample time as a line through (host, sample) with `ticks` host ticks
// per frame; read by the HAL IO thread and the USB worker. Written when the
// first client starts, on HAL's control thread, before IO runs: OnStartIO
// clears it, then Device::StartIOImpl sets the first anchor. While IO runs,
// Device::GetZeroTimeStampImpl moves it on the IO thread; HAL asks for zero
// timestamps only while the device is running. (Tests write it themselves.)
class HALTimeline {
public:
    void publish(uint64_t host,double sample,double ticksPerFrame) {
        const uint32_t seq=seq_.load(std::memory_order_relaxed);
        seq_.store(seq+1,std::memory_order_relaxed);
        std::atomic_thread_fence(std::memory_order_release);
        host_.store(host,std::memory_order_relaxed);
        sample_.store(sample,std::memory_order_relaxed);
        ticks_.store(ticksPerFrame,std::memory_order_relaxed);
        seq_.store(seq+2,std::memory_order_release);
    }
    // HAL's sample time at host time `host`. False without a timeline (none
    // yet, or cleared) or while one is being written.
    bool now(uint64_t host,double &sample) const {
        for (int attempt=0;attempt<4;++attempt) {
            const uint32_t seq=seq_.load(std::memory_order_acquire);
            if (seq&1) continue;
            const uint64_t anchor=host_.load(std::memory_order_relaxed);
            const double base=sample_.load(std::memory_order_relaxed);
            const double ticks=ticks_.load(std::memory_order_relaxed);
            std::atomic_thread_fence(std::memory_order_acquire);
            if (seq_.load(std::memory_order_relaxed)!=seq) continue;
            if (ticks<=0) return false;
            // The difference as integers: host ticks as doubles lose their
            // last bits once a Mac has been up for months.
            sample=base+(host>=anchor ? double(host-anchor) : -double(anchor-host))/ticks;
            return true;
        }
        return false;
    }
private:
    std::atomic<uint32_t> seq_{0};
    std::atomic<uint64_t> host_{0};
    std::atomic<double> sample_{0}, ticks_{0};
};

// The ring index of the next frame HAL writes and its HAL sample time.
// Written by the HAL IO thread, and cleared by OnStartIO while no stream is
// active (the IO thread then writes nothing); read by the USB worker.
class WriteHeadStamp {
public:
    void publish(unsigned head,double sample) {
        const uint32_t seq=seq_.load(std::memory_order_relaxed);
        seq_.store(seq+1,std::memory_order_relaxed);
        std::atomic_thread_fence(std::memory_order_release);
        head_.store(head,std::memory_order_relaxed);
        sample_.store(sample,std::memory_order_relaxed);
        seq_.store(seq+2,std::memory_order_release);
    }
    // Nothing written since: read() then reports no stamp.
    void clear() { seq_.store(0,std::memory_order_release); }
    bool read(unsigned &head,double &sample) const {
        for (int attempt=0;attempt<4;++attempt) {
            const uint32_t seq=seq_.load(std::memory_order_acquire);
            if (seq&1 || seq==0) { if (seq==0) return false; continue; }
            head=head_.load(std::memory_order_relaxed);
            sample=sample_.load(std::memory_order_relaxed);
            std::atomic_thread_fence(std::memory_order_acquire);
            if (seq_.load(std::memory_order_relaxed)==seq) return true;
        }
        return false;
    }
private:
    std::atomic<uint32_t> seq_{0};
    std::atomic<unsigned> head_{0};
    std::atomic<double> sample_{0};
};
}
