#pragma once
// The 'dcvu' property: measurements of the PCM sent to the DAC, for an
// external meter app (Ballistics). The USB worker only copies the audio into
// a ring (feed); the meter thread analyses it (VU, RMS, PPM, R128, true peak)
// and publishes packed words that HAL's property threads read lock-free.
//
// Meter analysis costs over a millisecond per 8 ms batch at 192 kHz. It must
// not run on the real-time USB worker: that pushed the worker past its time
// budget and let other work stall it for 50 ms at a time.
//
// Part of the driver's single translation unit (driver.mm): internal linkage.
#import <Foundation/Foundation.h>
#include "denormals.h"
#include "monitor-meter.h"
#include "pcm24.h"
#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstring>
#include <mutex>
#include <pthread/qos.h>
#include <thread>

namespace {
// The packed words. Every field is offset to stay positive.
namespace MeterWord {
// Levels in tenths of dB, +1000, in 11 bits.
constexpr uint64_t tenths(int value) { return uint64_t(value+1000); }
constexpr int fromTenths(uint64_t word,unsigned shift) { return (int)((word>>shift)&2047)-1000; }
// reading: the VU needles (hundredths of VU +32768, 16 bits each: the scale is
// stretched near the top, where a tenth of a dB moves a needle almost a
// degree), the lamps lit now (2 bits each, one per channel), whether there is
// signal, and the sample levels (tenths of dB +1000, 10 bits each).
constexpr unsigned vuLeft=0, vuRight=16, samplePeak=32, truePeak=34, clip=36, over=38, signal=40,
                   levelLeft=41, levelRight=51;
// dynamics: RMS and PPM, left and right.
constexpr unsigned rmsLeft=0, rmsRight=11, ppmLeft=22, ppmRight=33;
// programme: R128 momentary, short-term and integrated loudness.
constexpr unsigned momentary=0, shortTerm=11, integrated=22;
// peaks: the highest sample and true peak since the last RESET, and the lamps
// lit since (8 bits: sample peak, true peak, clip, over, 2 bits each).
constexpr unsigned maxSamplePeak=0, maxTruePeak=11, lampsSeen=22;
// measure: the loudness range since the last RESET (tenths of LU +1, 0 before
// there is one) and the time measured since (tenths of a second); the word is
// 0 before anything is measured.
constexpr unsigned range=0, measuredTime=11;
// The VU sent: hundredths, within what the protocol takes (-200 to +100 dB).
constexpr int vuLowest=-20000, vuHighest=10000;
// The momentary and short-term fields of programme (0 reads as no value);
// the integrated value above them stays across a restart.
constexpr uint64_t shortWindows=(uint64_t(1)<<22)-1;
}

class MeterPublisher {
public:
    MeterPublisher()=default;
    MeterPublisher(const MeterPublisher &)=delete;
    MeterPublisher &operator=(const MeterPublisher &)=delete;
    ~MeterPublisher() { stop(); }

    void start() {
        thread_=std::thread([this] {
            pthread_set_qos_class_self_np(QOS_CLASS_UTILITY,0);
            denormalsFlushBegin();   // the meters' filters decay in silence (denormals.h)
            denormalsSafe_=::denormalsSafe();
            while (!stop_.load(std::memory_order_relaxed)) {
                passes_.fetch_add(1,std::memory_order_relaxed);
                // Every 5 ms while a meter app asks. Otherwise wait for one to
                // ask (copy wakes this thread): nobody reads the meter
                // most of the time, and the audio server should not wake
                // 60-200 times a second for it.
                if (asked()) {
                    std::this_thread::sleep_for(passInterval);
                } else {
                    std::unique_lock lock(wakeMutex_);
                    wake_.wait_for(lock,idleWait,[this] { return stop_.load() || asked(); });
                }
                @autoreleasepool { analyse(); }
            }
        });
    }
    void stop() {
        {
            std::lock_guard guard(wakeMutex_);
            stop_=true;
        }
        wake_.notify_all();
        if (thread_.joinable()) thread_.join();
    }

    // --- HAL's property threads.

    // A 'dcvu' read. `streaming` and `rate` are the stream's, read as the
    // reply is made.
    CFPropertyListRef copy(const std::atomic<bool> &streaming,const std::atomic<unsigned> &rate) {
        // The clock is read again after the exchange: a meter thread that
        // saw the old deadline as passed did so before this second reading.
        const int64_t before=requestedUntil_.exchange(clockMs()+requestWindowMs);
        if (before<clockMs()) {
            // The first request after a pause. Nothing was measured during
            // it; the meters start over (the meter thread does so on its next
            // pass, see feed()) and until then read as stopped, not as they
            // were before the pause. Wake the meter thread now rather than at
            // the end of its idle wait.
            reading_=dynamics_=0;
            std::lock_guard guard(wakeMutex_);
            wake_.notify_one();
        }
        using namespace MeterWord;
        uint64_t reading=reading_.load();
        uint64_t dynamics=dynamics_.load(), programme=programme_.load(), peaks=peaks_.load(), measure=measure_.load();
        const int vu[2]={(int)(reading & 0xffff)-32768,(int)((reading>>vuRight) & 0xffff)-32768};
        NSMutableDictionary *snapshot=[NSMutableDictionary dictionaryWithDictionary:@{
            @"Running":@(streaming.load() && reading!=0),@"Rate":@(rate.load()),
            // VU in tenths for every meter app, and in hundredths for those
            // that read them.
            @"Left":@((int)lround(vu[0]/10.0)),@"Right":@((int)lround(vu[1]/10.0)),
            @"LeftHundredths":@(vu[0]),@"RightHundredths":@(vu[1]),
            @"SamplePeak":@((reading>>samplePeak)&3),@"TruePeak":@((reading>>truePeak)&3),
            @"Clip":@((reading>>clip)&3),@"Over":@((reading>>over)&3),@"Signal":@((reading>>signal)&1),
            @"LevelLeft":@((int)((reading>>levelLeft)&1023)-1000),@"LevelRight":@((int)((reading>>levelRight)&1023)-1000),
            @"RMSLeft":@(fromTenths(dynamics,rmsLeft)),@"RMSRight":@(fromTenths(dynamics,rmsRight)),
            @"PPMLeft":@(fromTenths(dynamics,ppmLeft)),@"PPMRight":@(fromTenths(dynamics,ppmRight)),
            @"Momentary":@(fromTenths(programme,momentary)),@"ShortTerm":@(fromTenths(programme,shortTerm)),
            @"Integrated":@(fromTenths(programme,integrated)),
            // Since the last reset: the highest peaks and the lamps that lit.
            @"MaxSamplePeak":@(fromTenths(peaks,maxSamplePeak)),@"MaxTruePeak":@(fromTenths(peaks,maxTruePeak)),
            @"SamplePeakSeen":@((peaks>>lampsSeen)&3),@"TruePeakSeen":@((peaks>>(lampsSeen+2))&3),
            @"ClipSeen":@((peaks>>(lampsSeen+4))&3),@"OverSeen":@((peaks>>(lampsSeen+6))&3)
        }];
        // Since the last reset: the loudness range and the time measured.
        if (measure) {
            if (const uint64_t lra=(measure>>MeterWord::range)&2047) snapshot[@"LoudnessRange"]=@(lra-1);
            snapshot[@"MeasuredTime"]=@(measure>>measuredTime);
        }
        return CFBridgingRetain(snapshot);
    }
    // A 'dcvu' write of true, Ballistics' RESET: the integrated loudness, the
    // peak maxima and the lamp history.
    void requestReset() { resetLoudnessRequested_=true; programme_=0; peaks_=0; measure_=0; }

    // --- OnStartIO (HAL's control thread): a new stream at `rate`.
    // At the same rate as before (playback resumed after a pause, or a new
    // track), only the meters' movement restarts: the integrated loudness,
    // the peak maxima and the lamp history carry on until Ballistics asks
    // for a RESET. A new rate starts everything over.
    void streamStarted(unsigned rate) {
        if (rate_.exchange(rate)!=rate) {
            programme_=peaks_=measure_=0;
            fullReset_=true;   // before resetRequested_, which carries it
        } else {
            programme_&=~MeterWord::shortWindows;
        }
        resetRequested_=true;
        reading_=dynamics_=0;
    }

    // --- USB worker.

    // A reconnect: the movement starts over.
    void restart() { resetRequested_=true; }
    // Hands the sent PCM to the meter thread. Copying only.
    void feed(const float *samples,unsigned frames) {
        if (requestedUntil_.load(std::memory_order_relaxed)<clockMs()) {
            // Nobody reads the meter: stop copying, and mark where, so the
            // meter thread pauses the meters and drops the audio queued before
            // the gap even if reading resumes before it runs again.
            if (wanted_.load(std::memory_order_relaxed)) {
                lapseHead_.store(head_.load(std::memory_order_relaxed),std::memory_order_relaxed);
                lapsed_.store(true,std::memory_order_release);
                wanted_.store(false,std::memory_order_relaxed);
            }
            return;
        }
        wanted_.store(true,std::memory_order_relaxed);
        const unsigned head=head_.load(std::memory_order_relaxed);
        const unsigned tail=tail_.load(std::memory_order_acquire);
        const unsigned count=std::min(frames,capacity-(head-tail));
        for (unsigned i=0;i<count;++i)
            std::memcpy(&ring_[2*((head+i)%capacity)],samples+2*i,2*sizeof(float));
        head_.store(head+count,std::memory_order_release);
    }

    // --- Tests.
    uint64_t passes() const { return passes_.load(); }
    bool denormalsSafe() const { return denormalsSafe_.load(); }

private:
    static constexpr unsigned capacity=32768;   // stereo frames
    // A meter app counts as asking for half a second after each read.
    static constexpr int64_t requestWindowMs=500;
    static constexpr auto passInterval=std::chrono::milliseconds(5);
    static constexpr auto idleWait=std::chrono::seconds(1);
    // Frames analysed per call into the meters.
    static constexpr unsigned block=32;

    static int64_t clockMs() {
        return std::chrono::duration_cast<std::chrono::milliseconds>(
            std::chrono::steady_clock::now().time_since_epoch()).count();
    }
    // A meter app read the meter within the last half second.
    bool asked() const { return requestedUntil_.load(std::memory_order_relaxed)>=clockMs(); }

    // Meter thread only. A new stream or a reconnect: at the same rate as
    // before, the movement starts over and what was recorded since the last
    // RESET stays; at a new rate, everything starts over.
    // A rate change in between (A, B, A) is a new rate even if the meter
    // thread never measured at B: fullReset_ says so.
    void resetMeters() {
        const unsigned rate=rate_.load(std::memory_order_relaxed);
        if (!fullReset_.exchange(false) && rate && rate==meter_.rate) {
            monitorRestart(&meter_);
            reading_=dynamics_=0;
            programme_&=~MeterWord::shortWindows;
            monitoring_=false;
            return;
        }
        // Cleared in place: the loudness histograms are too large for a
        // temporary on this thread's stack. The first measurement sets the
        // meters up for the rate.
        std::memset(&meter_,0,sizeof meter_);
        meter_.rate=rate;
        reading_=dynamics_=programme_=peaks_=measure_=0;
        lampsSeen_=0;
        monitoring_=false;
    }
    // Meter thread only. Nobody is asking: nothing is measured until someone
    // asks again. The needles start over then, but what was recorded since the
    // last reset (integrated loudness, peak maxima, lamp history) carries on.
    void pauseMeters() {
        monitorRestart(&meter_);
        reading_=dynamics_=0;
        monitoring_=false;
    }
    // Meter thread: analyse whatever the worker queued since the last pass.
    void analyse() {
        if (resetRequested_.exchange(false)) {
            resetMeters();
            tail_.store(head_.load(std::memory_order_acquire),std::memory_order_release);
        }
        if (lapsed_.exchange(false,std::memory_order_acquire)) {
            if (monitoring_) pauseMeters();
            const unsigned lapse=lapseHead_.load(std::memory_order_relaxed);
            const unsigned head=head_.load(std::memory_order_acquire), tail=tail_.load(std::memory_order_relaxed);
            if (lapse-tail<=head-tail) tail_.store(lapse,std::memory_order_release);
        }
        if (!wanted_.load(std::memory_order_relaxed)) {
            if (monitoring_) pauseMeters();
            tail_.store(head_.load(std::memory_order_acquire),std::memory_order_release);
            return;
        }
        const unsigned head=head_.load(std::memory_order_acquire);
        unsigned tail=tail_.load(std::memory_order_relaxed);
        if (head==tail) return;
        monitoring_=true;
        if (resetLoudnessRequested_.exchange(false)) {
            // A new integrated measurement from the next sample, as at a new
            // start; momentary and short-term carry on.
            monitorResetIntegrated(&meter_);
            monitorResetPeaks(&meter_);
            lampsSeen_=0;
        }
        MonitorReading reading{};
        while (tail!=head) {
            float packed[2*block];
            const unsigned count=std::min(head-tail,block);
            for (unsigned i=0;i<2*count;++i)
                packed[i]=pcm24Sample(ring_[(2*((tail+i/2)%capacity))+(i&1)])/8388608.0f;
            reading=monitorMeasure(&meter_,packed,packed+1,count,2,0,VUReferenceDBFS,true);
            // Every lamp that lit in any block of this pass, not only the last.
            lampsSeen_|=reading.samplePeakMask|(reading.peakMask<<2)|(reading.clipMask<<4)|(reading.overMask<<6);
            tail+=count;
        }
        tail_.store(tail,std::memory_order_release);
        publish(reading);
    }
    // Meter thread: packs the last reading into the words copy() reads.
    void publish(const MonitorReading &reading) {
        using namespace MeterWord;
        // Before any trim (the meter app applies it), so not reading.vuHundredths,
        // which stops at +3.
        auto needle=[this](unsigned channel) {
            return uint64_t(32768+std::clamp(int(lround(100*vuReading(&meter_.meters[channel]))),vuLowest,vuHighest));
        };
        dynamics_=tenths(reading.rmsTenths[0])|(tenths(reading.rmsTenths[1])<<rmsRight)|
            (tenths(reading.ppmTenths[0])<<ppmLeft)|(tenths(reading.ppmTenths[1])<<ppmRight);
        programme_=tenths(reading.momentaryTenths)|(tenths(reading.shortTermTenths)<<shortTerm)|
            (tenths(reading.integratedTenths)<<integrated);
        peaks_=tenths(reading.maxSamplePeakTenths)|(tenths(reading.maxTruePeakTenths)<<maxTruePeak)|(uint64_t(lampsSeen_)<<lampsSeen);
        const uint64_t time=uint64_t(llround(std::clamp(10*reading.measuredSeconds,0.0,1e9)));
        const uint64_t lra=reading.loudnessRangeTenths>=0 ? uint64_t(std::min(reading.loudnessRangeTenths,1000)+1) : 0;
        measure_=time || lra ? (lra<<MeterWord::range)|(time<<measuredTime) : 0;
        // A reset that came in during this pass is applied on the next one;
        // until then, publish it as cleared rather than the old values.
        if (resetLoudnessRequested_.load()) programme_=peaks_=measure_=0;
        reading_=needle(0)|(needle(1)<<vuRight)|(uint64_t(reading.samplePeakMask)<<samplePeak)|
            (uint64_t(reading.peakMask)<<truePeak)|(uint64_t(reading.clipMask)<<clip)|
            (uint64_t(reading.overMask)<<over)|(uint64_t(reading.signal)<<signal)|
            (uint64_t(reading.sampleLevelTenths[0]+1000)<<levelLeft)|(uint64_t(reading.sampleLevelTenths[1]+1000)<<levelRight);
    }

    // The packed words (see MeterWord): written by the meter thread, cleared
    // by HAL's threads, read by copy().
    std::atomic<uint64_t> reading_{0}, dynamics_{0}, programme_{0}, peaks_{0}, measure_{0};
    std::atomic<int64_t> requestedUntil_{0};   // steady clock ms
    std::atomic<bool> resetLoudnessRequested_{false};
    // The audio queued by feed() (USB worker) for analyse() (meter thread).
    std::array<float,capacity*2> ring_{};
    std::atomic<unsigned> head_{0}, tail_{0}, rate_{0};
    std::atomic<bool> wanted_{false}, resetRequested_{true}, fullReset_{false}, stop_{false};
    std::atomic<bool> lapsed_{false};      // set by feed() where reading stopped
    std::atomic<unsigned> lapseHead_{0};
    // Meter thread only.
    MonitorMeter meter_{};
    unsigned lampsSeen_=0;   // lamps lit since the reset
    bool monitoring_=false;
    std::mutex wakeMutex_;   // only for wake_
    std::condition_variable wake_;
    std::thread thread_;
    std::atomic<uint64_t> passes_{0};   // tests: meter thread passes
    std::atomic<bool> denormalsSafe_{false};
};
}
