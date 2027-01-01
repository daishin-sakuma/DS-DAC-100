#pragma once
// The ring between Core Audio and the USB transport. HAL's IO thread writes
// what clients mixed (write); the USB worker reads it for the DAC (read),
// resampled when the DAC runs at another rate, and keeps its read position a
// safety floor behind HAL's "now" by steering the clock reported to Core
// Audio (driver-clock.h). Neither path may block, allocate or log: they
// post fixed-size records to the journal and fold numbers into atomics.
//
// Part of the driver's single translation unit (driver.mm): internal linkage.
#import <CoreAudio/CoreAudio.h>
#include "driver-clock.h"
#include "driver-diagnostics.h"
#include "driver-resampler.h"
#include "driver-stream-config.h"
#include "driver-timeline.h"
#include "input-watch.h"
#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstring>
#include <mach/mach_time.h>

namespace {
// Per-stream counters for the diagnostics property, zeroed when a stream
// starts. Added to lock-free by the HAL IO thread and the USB worker.
struct StreamCounters {
    // The ring
    std::atomic<uint64_t> overrunFrames{0}, underrunFrames{0}, bufferRecoveries{0};
    std::atomic<uint64_t> refillFrames{0}, restartDiscarded{0};
    std::atomic<uint64_t> halGapFrames{0}, halOverlapFrames{0}, halResyncs{0}, inputGaps{0};
    // The USB transport
    std::atomic<uint64_t> transportLate{0}, transportErrors{0}, workerStalls{0}, reconnects{0};
    // The signal sent, after the DSP
    std::atomic<uint64_t> clips{0};
    std::atomic<double> peak{0}, truePeak{0};
    std::atomic<bool> truePeakEnabled{false};

    void reset(bool measureTruePeak) {
        clips=0;
        inputGaps=0;
        peak=0;
        truePeak=0;
        truePeakEnabled=measureTruePeak;
        overrunFrames=underrunFrames=bufferRecoveries=0;
        refillFrames=restartDiscarded=halGapFrames=halOverlapFrames=halResyncs=0;
        transportLate=transportErrors=workerStalls=reconnects=0;
    }
};

// The frames between a ring's read and write positions, for a thread that
// owns neither (the diagnostics). Read one after the other, the pair can be
// from two moments: a tail read after the head may have passed that head, and
// the unsigned difference is then a huge number. The tail is read before and
// after the head: unchanged, the head was read while the tail stood there
// (the positions only move forward, and wrap together). A pair that keeps
// changing, or a difference above the ring's size, gives no value (false)
// rather than a wrong one.
inline bool ringLevel(const std::atomic<unsigned> &head,const std::atomic<unsigned> &tail,unsigned capacity,unsigned &level) {
    for (int attempt=0;attempt<4;++attempt) {
        const unsigned before=tail.load(std::memory_order_acquire);
        const unsigned h=head.load(std::memory_order_acquire);
        if (tail.load(std::memory_order_acquire)!=before) continue;
        if (h-before>capacity) return false;
        level=h-before;
        return true;
    }
    return false;
}

class PlaybackRing {
public:
    static constexpr unsigned capacity=ringCapacity;
    // HAL delivers stereo 32-bit float.
    static constexpr unsigned frameBytes=8;

    PlaybackRing(DiagnosticJournal &journal,DiagnosticWindow &window,StreamCounters &counters)
        : journal_(journal),window_(window),counters_(counters) {}

    // --- A new stream: OnStartIO on HAL's control thread. Neither the HAL IO
    // thread (it returns while no stream is active) nor the USB worker (not
    // started yet) touches the ring meanwhile.

    // Rates, limits, the floor, the timeline and the first fill.
    void prepare(const StreamConfig &config,double storedFloor) {
        inputRate_=config.inputRate; outputRate_=config.outputRate;
        inputWatch_.configure(config.inputRate);
        // RingFrames, but never less than the floor can need (minimumLimit).
        limit_=std::min(capacity,std::max(config.ringLimit,minimumLimit(config.inputRate)));
        prefillSetting_=config.prefillFrames;
        // Start with room for a typical stall on a busy Mac, and from the floor
        // this Mac needed in earlier streams when that was more.
        floor_.reset(floorBase);
        if (std::isfinite(storedFloor)) floor_.restore(storedFloor);
        stallPendingMs_=0;
        lostTime_=false;
        catchUpFrames_=0;
        floorMicros_=llround(floor_.value*1e6);
        maxWriteSeen_=initialMaxWrite;
        nextSample_=-1;
        timeline_.publish(0,0,0);
        writeHead_.clear();
        lagPublished_=0;
        lastWrite_=lastRead_=0;
        fadeIn_=0;
        fadeLength_=std::max(minimumFadeFrames,config.outputRate/1000);
        refillWait_=0;
        refillKind_=InitialFill;
        prefill_=refillTarget(false);
        prefilling_=true;
    }
    // Start from a drift saved by an earlier process (DriverClock::seed).
    void seedClock(double drift) { clock_.seed(drift); }
    // Keep the drift learned so far; only the trough window starts over.
    void restartClock() {
        clock_.restart();
        clockRate_=1;
    }
    bool configureResampler(const StreamConfig &config) {
        return resampler_.configure(config.inputRate,config.outputRate,config.resampler);
    }
    void empty() { head_=tail_=0; }

    // --- HAL IO thread. Must not block, allocate or log.
    void write(Float64 sampleTime,const void *data,UInt32 bytes) {
        const uint64_t now=hostNow_();
        // HAL stamps every write. A time that is not a number would reach the
        // write head, and from there the lag and the clock: such a block is
        // taken as following the last one.
        if (!std::isfinite(sampleTime)) sampleTime=nextSample_<0 ? 0 : nextSample_;
        if (lastWrite_) atomicMax(window_.maxWriteGap,now-lastWrite_);
        double halNow;
        if (timeline_.now(now,halNow)) atomicMin(window_.minLead,(int64_t)llround(sampleTime-halNow));
        lastWrite_=now;
        Block block{static_cast<const float *>(data),bytes/frameBytes};
        window_.writes.fetch_add(1,std::memory_order_relaxed);
        window_.writeFrames.fetch_add(block.frames,std::memory_order_relaxed);
        atomicMax(window_.maxWrite,(uint32_t)block.frames);
        atomicMin(window_.minWrite,(uint32_t)block.frames);
        atomicMax(maxWriteSeen_,block.frames);
        block.head=head_.load(std::memory_order_relaxed);
        block.used=block.head-tail_.load(std::memory_order_acquire);
        block.limit=limit_.load(std::memory_order_relaxed);
        block.room=block.limit-std::min(block.used,block.limit);
        if (!followSampleTime(sampleTime,block)) return;
        nextSample_=sampleTime+bytes/frameBytes;
        const double firstSample=sampleTime+(bytes/frameBytes-block.frames);
        const unsigned count=std::min(block.frames,block.room);
        if (count<block.frames) {
            counters_.overrunFrames.fetch_add(block.frames-count,std::memory_order_relaxed);
            window_.faults.fetch_add(1,std::memory_order_relaxed);
            journal_.post(DSDACEventOverrun,block.frames-count,block.used,block.limit);
        }
        for (unsigned i=0;i<count;++i)
            std::memcpy(&ring_[2*((block.head+i)%capacity)],block.samples+2*i,2*sizeof(float));
        head_.store(block.head+count,std::memory_order_release);
        // Gaps already in what Core Audio sent (see input-watch.h).
        inputWatch_.feed(block.samples,block.frames,inputRate_.load(std::memory_order_relaxed),[this](double ms,double before,double after) {
            ++counters_.inputGaps;
            window_.faults.fetch_add(1,std::memory_order_relaxed);
            journal_.post(DSDACEventInputGap,llround(ms*10),llround(before),llround(after));
        });
        writeHead_.publish(block.head+count,firstSample+count);
        atomicMax(window_.maxLevel,(int64_t)(block.head+count-tail_.load(std::memory_order_relaxed)));
    }

    // --- USB worker: read() in the render chain, the rest from the
    // transport's callbacks. Must not block, allocate or log.

    // Fills `frames` frames at the DAC rate. Silence while the ring refills.
    void read(float *samples,unsigned frames) {
        const uint64_t now=hostNow_();
        if (lastRead_) atomicMax(window_.maxReadGap,now-lastRead_);
        lastRead_=now;
        Read r;
        r.tail=tail_.load(std::memory_order_relaxed);
        r.head=head_.load(std::memory_order_acquire);
        // Kept current as the read position moves: two skips in one call
        // (the end of a refill, then a catch-up) must not both count the same
        // frames, or the read position would pass the write position.
        r.available=r.head-readIndex(r.tail);
        measureLag(r,readIndex(r.tail));
        widenFloorAfterStall(r.timeline);
        // The level target is fixed when the fill starts; the lag target
        // follows the floor.
        const unsigned target=r.timeline ? refillTarget(true) : prefill_;
        // What this read takes from the ring: a refill ends, and a skip stops,
        // with that much left. Never more than half the ring in use, which a
        // fill always reaches (USB reads are a few hundred frames at most).
        const unsigned needed=std::min(resampler_.active() ? resampler_.needed(frames) : frames,
                                       limit_.load(std::memory_order_relaxed)/2);
        endRefill(r,target,needed);
        catchUp(r,target,frames,needed);
        const bool playing=!prefilling_;
        const unsigned count=playing ? deliver(r,samples,frames) : 0;
        const unsigned level=r.head-readIndex(r.tail);
        measureLag(r,readIndex(r.tail));   // after this read and any skip
        window_.reads.fetch_add(1,std::memory_order_relaxed);
        window_.readFrames.fetch_add(frames,std::memory_order_relaxed);
        if (playing) {
            atomicMin(window_.minLevel,(int64_t)level);
            if (r.timeline) {
                atomicMin(window_.minLag,(int64_t)llround(r.lag));
                atomicMax(window_.maxLag,(int64_t)llround(r.lag));
                lagPublished_.store(r.lag,std::memory_order_relaxed);
            }
            if (count<frames) ranDry(samples,frames,count,r.available,r.timeline);
            else steerClock(frames,r.timeline ? r.lag : level,r.timeline);
            fadeIn(samples,count);
        } else {
            refillWait_+=frames;
            if (refillKind_==AfterUnderrun) counters_.refillFrames.fetch_add(frames,std::memory_order_relaxed);
        }
        prefillPublished_.store(target,std::memory_order_relaxed);
        std::fill(samples+2*count,samples+2*frames,0.0f);
        tail_.store(r.tail,std::memory_order_release);
    }
    // The DAC came back after a reconnect: what the ring holds is stale.
    void restartAfterReconnect() {
        unsigned head=head_.load(std::memory_order_acquire);
        const unsigned stale=head-tail_.load(std::memory_order_relaxed);
        counters_.restartDiscarded+=stale;
        journal_.post(DSDACEventStreamRestart,stale,counters_.reconnects.load(),0);
        refillKind_=AfterRestart;
        refillWait_=0;
        prefill_=refillTarget(false);
        tail_.store(head,std::memory_order_release);
        resampler_.restart(head);
        prefilling_=true;
        clock_.pause();
    }
    // The USB transport lost time (it rescheduled ahead): read() may skip ahead.
    void transportLostTime() { lostTime_.store(true,std::memory_order_relaxed); }
    // The USB worker went unscheduled for `ms`. It runs read() itself and
    // raises the floor before its next read.
    void workerStalled(int64_t ms) { atomicMax(stallPendingMs_,(uint32_t)std::max<int64_t>(0,ms)); }

    // --- Core Audio's timeline, from Device::GetZeroTimeStampImpl.
    void publishAnchor(uint64_t host,double sample,double ticksPerFrame) { timeline_.publish(host,sample,ticksPerFrame); }
    // Tests: a host clock of their own.
    void setHostClock(uint64_t (*clock)()) { hostNow_=clock; }

    // --- Any thread.
    double clockRate() const { return clockRate_.load(std::memory_order_relaxed); }
    const std::atomic<double> &clockRateValue() const { return clockRate_; }
    const std::atomic<unsigned> &inputRate() const { return inputRate_; }
    const std::atomic<unsigned> &outputRate() const { return outputRate_; }
    const std::atomic<int64_t> &floorMicros() const { return floorMicros_; }
    // The frames in the ring now; false when no value can be given. The two
    // positions are separate atomics, and the IO thread and the USB worker
    // move them meanwhile (see ringLevel).
    bool levelFrames(unsigned &frames) const { return ringLevel(head_,tail_,capacity,frames); }
    double lagFrames() const { return lagPublished_.load(); }
    unsigned refillTargetFrames() const { return prefillPublished_.load(); }
    unsigned maxWriteFrames() const { return maxWriteSeen_.load(); }
    unsigned limitFrames() const { return limit_.load(); }
    // HAL's control thread: the level the first fill waits for (the session log).
    unsigned fillTarget() const { return prefill_; }
    // The floor and the learned drift: the USB worker's, read once it stopped
    // (and by the tests).
    double floorSeconds() const { return floor_.value; }
    double learnedDrift() const { return clock_.learned(); }

    // Starting floor: room for the 20-30 ms stalls seen on busy Macs.
    static constexpr double floorBase=.020;

private:
    // Where the reader resumes after a refill: past the floor by one USB
    // batch burst (8 ms).
    static constexpr double refillBurstSeconds=.008;
    // Old audio left after a refill is skipped when the lag exceeds the
    // target by this much; after the transport lost time, by the larger one.
    static constexpr double refillSlackSeconds=.004, catchUpSlackSeconds=.012;
    // After the transport lost time, read() may skip ahead for 200 ms
    // (a fifth of the output rate in frames).
    static constexpr unsigned catchUpWindowsPerSecond=5;
    // Fades at the edges of a refill: 1 ms, at least 32 frames.
    static constexpr unsigned minimumFadeFrames=32;
    // The largest HAL write assumed until one is seen (a typical IO cycle).
    static constexpr unsigned initialMaxWrite=512;

    // What the ring is filling for: the stream's first fill, a refill after
    // it ran dry, or a fresh start after a reconnect.
    enum RefillKind : unsigned { InitialFill=0, AfterUnderrun=1, AfterRestart=2 };

    // One HAL write in progress.
    struct Block {
        const float *samples;
        unsigned frames;
        unsigned head=0, used=0, limit=0, room=0;
    };
    // One read in progress.
    struct Read {
        unsigned tail=0, head=0, available=0;
        double lag=0;        // frames the read position trails HAL's "now"
        bool timeline=false; // lag is known (the reader then controls it)
    };

    // HAL numbers every output frame. A jump forward means HAL skipped an IO
    // cycle; fill it with silence so the ring keeps its timing instead of
    // losing margin. A step back repeats frames already queued. False when
    // nothing of the block is new.
    bool followSampleTime(Float64 sampleTime,Block &block) {
        if (nextSample_<0) return true;
        const double delta=sampleTime-nextSample_;
        // A jump of 100 ms or more: HAL re-anchored its timeline.
        if (std::fabs(delta)>=inputRate_.load(std::memory_order_relaxed)/10.0) {
            ++counters_.halResyncs;
            window_.faults.fetch_add(1,std::memory_order_relaxed);
            journal_.post(DSDACEventHALResync,llround(delta),llround(nextSample_),llround(sampleTime));
        } else if (delta>=1) {
            const unsigned missing=std::min<unsigned>((unsigned)llround(delta),block.room);
            for (unsigned i=0;i<missing;++i) {
                ring_[2*((block.head+i)%capacity)]=0;
                ring_[2*((block.head+i)%capacity)+1]=0;
            }
            block.head+=missing;
            block.room-=missing;
            counters_.halGapFrames+=llround(delta);
            window_.faults.fetch_add(1,std::memory_order_relaxed);
            journal_.post(DSDACEventHALGap,llround(delta),llround(nextSample_),llround(sampleTime));
        } else if (delta<=-1) {
            // Only the frames past what is already queued are new. When the
            // whole block was queued before, keep the expected position
            // and the write head where they are: moving them back would
            // queue the following blocks a second time.
            const unsigned repeated=std::min<unsigned>((unsigned)llround(-delta),block.frames);
            block.samples+=2*repeated;
            block.frames-=repeated;
            counters_.halOverlapFrames+=repeated;
            window_.faults.fetch_add(1,std::memory_order_relaxed);
            journal_.post(DSDACEventHALOverlap,repeated,llround(nextSample_),llround(sampleTime));
            if (!block.frames) return false;
        }
        return true;
    }

    // The ring index the next output frame is read from: the resampler's
    // position when it runs, which stays ahead of the tail by its taps.
    unsigned readIndex(unsigned tail) const { return resampler_.active() ? resampler_.position() : tail; }

    // Lag: how far the read position trails Core Audio's "now". HAL
    // delivers sample T before time T whatever its IO buffer size, so the
    // lag does not jump when a client with a different buffer size starts
    // or stops. The ring level does: it includes HAL's one-cycle lead.
    // Without a timeline the lag keeps its last value and is not used.
    void measureLag(Read &r,unsigned readIndex) const {
        double halNow, headSample;
        unsigned stampHead;
        r.timeline=timeline_.now(hostNow_(),halNow) && writeHead_.read(stampHead,headSample);
        if (r.timeline) r.lag=halNow-(headSample-double(int(stampHead-readIndex)));
    }

    // A USB worker stall: the next one as long would empty the ring, so
    // widen the floor now instead of after an underrun. Before the target
    // is taken, so a catch-up skip lands on the wider floor.
    void widenFloorAfterStall(bool timeline) {
        if (const uint32_t stall=stallPendingMs_.exchange(0,std::memory_order_relaxed)) {
            if (floor_.cover(stall/1000.0)) noteFloor(DSDACFloorAfterStall,timeline);
        }
    }

    // The fill reached its target: play again behind a short fade-in. Not
    // before the ring holds what this read takes (`needed`): when HAL wrote
    // late, the lag is past the target with only a few frames in the ring,
    // and playing those would run dry within this same read (with the
    // resampler, which needs its taps ahead, without playing a frame),
    // counted as an underrun and widening the floor for nothing.
    void endRefill(Read &r,unsigned target,unsigned needed) {
        if (!prefilling_ || r.available<needed) return;
        if (!(r.timeline ? r.lag>=target : r.available>=target)) return;
        prefilling_=false;
        fadeIn_=fadeLength_;
        journal_.post(refillKind_==AfterUnderrun ? DSDACEventRecovered : DSDACEventInitialFill,refillWait_,r.available,target);
        refillWait_=0;
        // Old audio from before the fill would only add latency.
        if (r.timeline && r.lag>target+inputRate_.load(std::memory_order_relaxed)*refillSlackSeconds)
            align(r,target,needed);
    }

    // After the USB worker lost time (a stall made it reschedule ahead),
    // the read position trails far behind. Jump back to the target at
    // once, behind a short fade, instead of slowing the clock for half a
    // minute; the stall has already interrupted the sound.
    // Only then: a lag that grows slowly means the clock correction is
    // off, and skipping it away would hide that error from the clock and
    // cut the sound again every few seconds.
    void catchUp(Read &r,unsigned target,unsigned frames,unsigned needed) {
        if (lostTime_.exchange(false,std::memory_order_relaxed))
            catchUpFrames_=outputRate_.load(std::memory_order_relaxed)/catchUpWindowsPerSecond;
        const bool catchingUp=catchUpFrames_>0;
        catchUpFrames_-=std::min(catchUpFrames_,frames);
        if (r.timeline && !prefilling_ && catchingUp &&
            r.lag>target+inputRate_.load(std::memory_order_relaxed)*catchUpSlackSeconds && align(r,target,needed)) {
            fadeIn_=fadeLength_;
            clock_.pause();
        }
    }

    // Skips the read position ahead to the lag `target`, as far as the ring
    // holds frames beyond the `needed` ones this read takes. False when there
    // was nothing to skip. The lag is past the target here; it is limited
    // before it becomes a frame count, as a lag from a timeline far off would
    // not fit one.
    bool align(Read &r,unsigned target,unsigned needed) {
        if (r.available<=needed) return false;
        const unsigned skip=(unsigned)std::min<double>(r.lag-target,r.available-needed);
        if (!skip) return false;
        journal_.post(DSDACEventAlign,skip,llround(r.lag),target);
        if (resampler_.active()) resampler_.skip(skip); else r.tail+=skip;
        r.lag-=skip;
        r.available-=skip;
        return true;
    }

    // Copies or resamples up to `frames` frames; returns how many.
    unsigned deliver(Read &r,float *samples,unsigned frames) {
        if (!resampler_.active()) {
            const unsigned count=std::min(frames,r.head-r.tail);
            for (unsigned i=0;i<count;++i)
                std::memcpy(samples+2*i,&ring_[2*((r.tail+i)%capacity)],2*sizeof(float));
            r.tail+=count;
            return count;
        }
        const unsigned count=resampler_.render(ring_.data(),r.head,samples,frames);
        r.tail=resampler_.keepHistory(r.tail);
        return count;
    }

    // Ran dry. Ramp the last delivered frames down rather than cutting
    // mid-waveform, then refill to a higher floor.
    void ranDry(float *samples,unsigned frames,unsigned count,unsigned available,bool timeline) {
        const unsigned ramp=std::min(count,fadeLength_);
        for (unsigned i=0;i<ramp;++i) {
            const float gain=float(ramp-i)/(ramp+1);
            samples[2*(count-ramp+i)]*=gain;
            samples[2*(count-ramp+i)+1]*=gain;
        }
        counters_.underrunFrames.fetch_add(frames-count,std::memory_order_relaxed);
        counters_.bufferRecoveries.fetch_add(1,std::memory_order_relaxed);
        window_.faults.fetch_add(1,std::memory_order_relaxed);
        journal_.post(DSDACEventUnderrun,frames,count,available);
        if (floor_.underrun()) noteFloor(DSDACFloorAfterUnderrun,timeline);
        prefill_=refillTarget(timeline);
        refillKind_=AfterUnderrun;
        refillWait_=frames-count;
        counters_.refillFrames.fetch_add(frames-count,std::memory_order_relaxed);
        prefilling_=true;
        clock_.pause();
    }

    // A full read: steer the clock on the lag (or, without the timeline, the
    // level after the read) and let the floor relax after a clean stretch.
    void steerClock(unsigned frames,double margin,bool timeline) {
        const double inRate=inputRate_.load(std::memory_order_relaxed);
        const unsigned outRate=outputRate_.load(std::memory_order_relaxed);
        clockRate_.store(clock_.observe(frames,outRate,margin/inRate,floor_.value),std::memory_order_relaxed);
        if (floor_.elapse(double(frames)/outRate)) noteFloor(DSDACFloorRelaxed,timeline);
    }

    void fadeIn(float *samples,unsigned count) {
        for (unsigned i=0;i<count && fadeIn_;++i,--fadeIn_) {
            const float gain=1-float(fadeIn_)/(fadeLength_+1);
            samples[2*i]*=gain;
            samples[2*i+1]*=gain;
        }
    }

    void noteFloor(unsigned reason,bool timeline) {
        floorMicros_=llround(floor_.value*1e6);
        journal_.post(DSDACEventFloorChanged,floorMicros_.load(),reason,refillTarget(timeline));
    }

    // The least of the ring a stream uses, whatever RingFrames says: twice
    // the highest refill target (the floor's ceiling plus one USB burst), the
    // rest for what HAL writes ahead. In a smaller ring the read position
    // could never trail by the floor: the clock correction would run to its
    // limit and HAL overflow the ring, cycle after cycle.
    unsigned minimumLimit(unsigned rate) const {
        return 2*(unsigned)lround((floor_.ceiling+refillBurstSeconds)*rate);
    }

    // Where audio resumes: the adaptive floor plus one USB batch burst, but
    // never less than PrefillMs. With the Core Audio timeline this is a lag;
    // without it, a ring level that must also cover HAL's largest write.
    unsigned refillTarget(bool timeline=true) const {
        const double in=inputRate_.load(std::memory_order_relaxed);
        unsigned frames=(unsigned)lround((floor_.value+refillBurstSeconds)*in)+(timeline ? 0 : maxWriteSeen_.load(std::memory_order_relaxed));
        frames=std::max(frames,prefillSetting_);
        return std::min(frames,limit_.load(std::memory_order_relaxed)/2);
    }

    DiagnosticJournal &journal_;
    DiagnosticWindow &window_;
    StreamCounters &counters_;

    // Shared by both threads.
    std::array<float,capacity*2> ring_{};
    std::atomic<unsigned> head_{0}, tail_{0};
    std::atomic<unsigned> limit_{capacity};          // set on start, read by diagnostics
    std::atomic<unsigned> inputRate_{0}, outputRate_{0};
    std::atomic<unsigned> maxWriteSeen_{initialMaxWrite};
    HALTimeline timeline_;
    WriteHeadStamp writeHead_;
    uint64_t (*hostNow_)()=mach_absolute_time;

    // HAL IO thread only.
    double nextSample_=-1;   // HAL sample time expected next
    uint64_t lastWrite_=0;
    InputWatch inputWatch_;

    // USB worker only (set by OnStartIO before it starts).
    RingResampler<capacity> resampler_;
    AdaptiveFloor floor_;
    DriverClock clock_;
    unsigned prefill_=0, fadeIn_=0, fadeLength_=192, catchUpFrames_=0;
    unsigned refillKind_=InitialFill;
    uint64_t refillWait_=0, lastRead_=0;
    bool prefilling_=false;
    unsigned prefillSetting_=0;

    // Published by the USB worker.
    std::atomic<double> clockRate_{1};
    std::atomic<int64_t> floorMicros_{8000};
    std::atomic<double> lagPublished_{0};
    std::atomic<unsigned> prefillPublished_{0};
    // Set by the transport's events (USB worker) for the next read.
    std::atomic<uint32_t> stallPendingMs_{0};
    std::atomic<bool> lostTime_{false};
};
}
