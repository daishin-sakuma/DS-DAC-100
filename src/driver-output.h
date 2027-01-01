#pragma once
// The output device's handler: HAL's IO and control requests on one side,
// the USB transport on the other. It owns the parts and their threads:
//
//   HAL IO thread      OnWriteMixedOutput: writes the ring (PlaybackRing::write)
//   HAL control/property threads
//                      OnStartIO, OnStopIO, settings, diagnostics
//   USB worker         StreamWorker: runs the transport (playback.m) at
//                      real-time priority. Only the render chain it calls
//                      for each packet (ring read, DSP) is
//                      real-time safe: no locks, allocation, Objective-C or
//                      logging. The rest of the worker is not: the transport
//                      loop uses Objective-C and logs failures; started()
//                      takes the worker's lock, and a reconnect journals,
//                      logs and waits.
//   publisher thread   DiagnosticsPublisher: log lines, history ('dcdg', 'dcdx')
//   storage queue      SettingsStore: writes to Core Audio's storage
//   presence monitor   PresenceMonitor (driver-presence.h): loads storage,
//                      boots and lists the DAC
//
// Part of the driver's single translation unit (driver.mm): internal linkage.
#import <Foundation/Foundation.h>
#include "driver-diagnostics.h"
#include "driver-dsp.h"
#include "driver-publisher.h"
#include "driver-ring.h"
#include "driver-store.h"
#include "driver-stream-config.h"
#include "driver-transport.h"
#include "transfer-settings.h"
#include <aspl/Driver.hpp>
#include <cstddef>
#include <os/log.h>

namespace {
class Output final : public aspl::ControlRequestHandler, public aspl::IORequestHandler, private StreamWorker::Owner {
public:
    Output(std::shared_ptr<aspl::Device> device,std::string firmware,bool (*isPresent)()=present)
        : device_(device), firmware_(std::move(firmware)), worker_(*this,journal_,isPresent) {
        // Members are constructed in the order they are declared, and the
        // initialisers of ring_, worker_ and publisher_ take members declared
        // before them. A call on a member not yet constructed is a
        // -Wuninitialized error; a reference to one is not, hence this check.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Winvalid-offsetof"
        static_assert(offsetof(Output,journal_)<offsetof(Output,ring_) && offsetof(Output,window_)<offsetof(Output,ring_) &&
                      offsetof(Output,counters_)<offsetof(Output,ring_) && offsetof(Output,journal_)<offsetof(Output,worker_) &&
                      offsetof(Output,ring_)<offsetof(Output,publisher_) && offsetof(Output,worker_)<offsetof(Output,publisher_) &&
                      offsetof(Output,counters_)<offsetof(Output,publisher_),
                      "declare journal_, window_ and counters_ before ring_, and ring_ and worker_ before publisher_");
#pragma clang diagnostic pop
        publisher_.start();
    }
    ~Output() override {
        OnStopIO();
        worker_.joinStuck();
        publisher_.stop();
    }
    void configure(std::shared_ptr<aspl::Storage> storage,NSBundle *bundle) {
        store_.configure(std::move(storage),bundle);
        version_=[bundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"unknown";
    }

    // --- Settings ('dcst'). Kept here and saved off HAL's threads (driver-store.h).

    // Presence monitor thread, once.
    void loadStorage() { store_.load(); }
    CFPropertyListRef copySettings() { return store_.copySettings(); }
    void setSettings(CFPropertyListRef plist) {
        if (!store_.setSettings(plist)) return;
        // A new transfer profile changes the delay of the next stream: tell
        // Core Audio now while nothing plays (see reportLatency).
        if (!worker_.active().load())
            if (auto device=device_.lock()) reportLatency(device->GetNominalSampleRate());
    }

    // --- Diagnostics ('dcdg', and with the detail 'dcdx').
    CFPropertyListRef copyDiagnostics(bool detail=true) {
        // The events posted since the last read; the seconds of the history
        // stay the publisher thread's (see DiagnosticsPublisher::publish).
        if (detail) publisher_.drain();
        NSMutableDictionary *d=[@{@"Running":@(worker_.active().load()),@"InputRate":@(ring_.inputRate().load()),
          @"OutputRate":@(ring_.outputRate().load()),@"DiscardedFrames":@(counters_.overrunFrames.load()),
          @"SilenceFrames":@(counters_.underrunFrames.load()),@"BufferRecoveries":@(counters_.bufferRecoveries.load()),
          @"ClipCandidates":@(counters_.clips.load()),@"InputGaps":@(counters_.inputGaps.load()),@"Peak":@(counters_.peak.load()),
          @"TruePeakEnabled":@(counters_.truePeakEnabled.load()),@"TruePeak":@(counters_.truePeak.load())} mutableCopy];
        const double in=std::max(1u,ring_.inputRate().load());
        unsigned level=0;
        const bool levelKnown=ring_.levelFrames(level);
        const SettingsStore::SaveState save=store_.saveState();
        [d addEntriesFromDictionary:@{
            @"DiagnosticsVersion":@(diagnosticsVersion),@"DriverVersion":version_ ?: @"unknown",
            @"SessionStart":@(sessionStart_.load()),@"Now":@([NSDate date].timeIntervalSince1970),
            @"RefillFrames":@(counters_.refillFrames.load()),@"RestartDiscardedFrames":@(counters_.restartDiscarded.load()),
            @"HALGapFrames":@(counters_.halGapFrames.load()),@"HALOverlapFrames":@(counters_.halOverlapFrames.load()),
            @"HALResyncs":@(counters_.halResyncs.load()),@"TransportLate":@(counters_.transportLate.load()),
            @"TransportErrors":@(counters_.transportErrors.load()),@"WorkerStalls":@(counters_.workerStalls.load()),
            @"Reconnects":@(counters_.reconnects.load()),@"LostEvents":@(publisher_.lostEvents()),
            @"FloorMs":@(ring_.floorMicros().load()/1000.0),@"RefillTargetMs":@(ring_.refillTargetFrames()*1000.0/in),
            @"LevelMs":@(levelKnown ? double(level)*1000.0/in : -1.0),@"LagMs":@(ring_.lagFrames()*1000.0/in),
            @"MaxWriteFrames":@(ring_.maxWriteFrames()),@"ClockPPM":@((clockRate()-1)*1e6),
            @"RingLimitFrames":@(ring_.limitFrames()),
            // The settings in Core Audio's storage (driver-store.h).
            @"SettingsLoaded":@(save.loaded),@"SettingsGeneration":@(save.generation),
            @"SettingsSaved":@(save.saved),@"SettingsSaveFailed":@(save.failed),
            @"StorageWriteFailures":@(save.failures)}];
        publisher_.addRecords(d,detail);
        return CFBridgingRetain(d);
    }

    // --- Core Audio clients. HAL's control threads, never the IO thread.
    std::shared_ptr<aspl::Client> OnAddClient(const aspl::ClientInfo &info) override {
        publisher_.clientAdded(info);
        return std::make_shared<aspl::Client>(info);
    }
    void OnRemoveClient(std::shared_ptr<aspl::Client> client) override { publisher_.clientRemoved(*client); }
    // From Device: a client's IO started (only once it succeeded) or stopped.
    void noteIO(UInt32 client,bool start) { publisher_.ioChanged(client,start); }
    void noteIOFailed(UInt32 client,OSStatus status) { publisher_.ioStartFailed(client,status); }
    void noteRate(double from,double to) {
        journal_.post(DSDACEventRateChange,llround(from),llround(to),0);
        reportLatency(to);
    }

    // --- Latency. How long after HAL's "now" for a sample the DAC plays it:
    // the read position trails HAL by the floor plus about half the lag
    // sawtooth, then each batch is scheduled that far ahead of the DAC (the
    // rest of the USB queue, or the schedule lead if longer; transferAheadMs).

    // The batch length and queue depth the USB transport will use with these
    // settings: as playDACWithSettings reads them, or, without settings, as
    // playDAC reads the bundle's Transfer.plist.
    void updateTransferShape(NSDictionary *settings) {
        const TransferSettings transfer=transferSettings(settings ?: store_.bundleTransfer());
        batchMs_=transfer.batchMs;
        queueDepth_=transfer.slots;
        aheadMs_=transferAheadMs(transfer);
    }
    static double presentationSeconds(double floorSeconds,double batchMs,double aheadMs) {
        const double batch=batchMs/1000.0;
        return floorSeconds+lagSawtoothSeconds+aheadMs/1000.0+batch/2;
    }
    // Tests: the delay with the running stream's floor, or with the floor
    // given, and the transfer shape last set by updateTransferShape.
    double presentationSeconds() const { return presentationSeconds(ring_.floorSeconds()); }
    double presentationSeconds(double floorSeconds) const {
        return presentationSeconds(floorSeconds,batchMs_.load(),aheadMs_.load());
    }
    // Publishes that delay as the device latency. HAL applies a latency change
    // as a configuration change, which restarts IO, so it is only called while
    // no stream runs: when the device appears, after a stream stops and on a
    // rate change. A margin widened during a stream is reported at its end.
    void reportLatency(double rate) {
        if (!(rate>0)) return;
        // The floor the next stream starts from (as OnStartIO sets it), from
        // the stored value: the ring's floor belongs to the USB worker, which
        // may still run while a stream winds down, and to OnStartIO on
        // another thread.
        AdaptiveFloor next;
        next.reset(PlaybackRing::floorBase);
        next.restore(store_.storedFloor());
        // The settings the next stream will start with, also before any
        // stream ran and after the transfer profile was changed. Computed
        // here, so a call on another thread cannot mix in its values.
        NSDictionary *settings=streamSettings();
        updateTransferShape(settings);
        const TransferSettings transfer=transferSettings(settings ?: store_.bundleTransfer());
        const UInt32 frames=(UInt32)llround(presentationSeconds(next.value,transfer.batchMs,transferAheadMs(transfer))*rate);
        if (auto device=device_.lock(); device && device->GetLatency()!=frames) {
            device->SetLatencyAsync(frames);
            journal_.post(DSDACEventLatency,frames,llround(rate),llround(next.value*1e6));
        }
    }

    // --- Streams. HAL's control thread.
    OSStatus OnStartIO() override {
        OnStopIO();
        if (worker_.refuseWhileStuck()) return kAudioHardwareNotRunningError;
        auto device=device_.lock();
        if (!device) return kAudioHardwareBadDeviceError;
        const unsigned inRate=device->GetNominalSampleRate();
        store_.awaitFirstLoad();
        learnedFromStore_=store_.loaded();
        NSDictionary *settings=streamSettings();
        const SettingsStore::Learned saved=store_.learned();
        const StreamConfig config=streamConfig(settings,inRate);
        ring_.prepare(config,saved.floor);
        updateTransferShape(settings);
        // Keep the learned host/DAC drift: within this process from the last
        // stream, otherwise from storage written when a stream stopped.
        if (!clockSeeded_ && store_.loaded()) {
            if (std::isfinite(saved.drift)) ring_.seedClock(saved.drift);
            clockSeeded_=true;
        }
        ring_.restartClock();
        if (!ring_.configureResampler(config)) return kAudioHardwareUnspecifiedError;
        driverDSPInit(&dsp_,signalSettings(settings),config.outputRate);
        counters_.reset(dsp_.settings.truePeak);
        ring_.empty();
        sessionStart_=[NSDate date].timeIntervalSince1970;
        publisher_.setSessionSettings(settings);
        window_.take();
        journal_.post(DSDACEventSessionStart,inRate,config.outputRate,ring_.limitFrames());
        os_log(diagnosticsLog(),"DS-DAC session start %u -> %u Hz version=%{public}@ ring=%u refill=%u frames profile=%{public}@ batch=%.0f ms queue=%.0f prefill=%u ms bypass=%@ policy=%d",
               inRate,config.outputRate,version_,ring_.limitFrames(),ring_.fillTarget(),
               (settings ?: store_.bundleTransfer())[@"Profile"] ?: @"default",batchMs_.load(),
               queueDepth_.load(),config.prefillMs,settings[@"Bypass"],config.ratePolicy);
        dacSetEventHandler(transportEvent,this);
        return worker_.start({config.outputRate,settings,config.reconnect,config.retryMs,
                              transferSettings(settings ?: store_.bundleTransfer()).timeoutMs});
    }
    void OnStopIO() override {
        switch (worker_.stop()) {
        case StreamWorker::NotRunning: return;
        case StreamWorker::SetAside: publish(); return;
        case StreamWorker::Joined: break;
        }
        dacSetEventHandler(nullptr,nullptr);
        // Kept for the next stream, and saved off HAL's thread (driver-store.h).
        // Only what a stream that started from the stored values learned: one
        // that started without them (the load came too late) learned from
        // scratch, and must not replace what earlier streams learned.
        const double drift=ring_.learnedDrift(), floor=ring_.floorSeconds();
        if (store_.available() && learnedFromStore_) store_.saveLearned(drift,floor);
        // While nothing plays, tell Core Audio the delay of the next
        // stream, so players can line video up with the sound.
        if (auto device=device_.lock()) reportLatency(device->GetNominalSampleRate());
        journal_.post(DSDACEventSessionStop,counters_.overrunFrames.load(),counters_.underrunFrames.load(),
                      counters_.bufferRecoveries.load());
        os_log(OS_LOG_DEFAULT,"DS-DAC ring: discarded=%llu silence=%llu frames recoveries=%llu refill=%llu hal-gap=%llu hal-overlap=%llu resyncs=%llu late=%llu errors=%llu stalls=%llu reconnects=%llu floor=%.1f ms clock=%{public}.1f ppm",
               (unsigned long long)counters_.overrunFrames.load(),(unsigned long long)counters_.underrunFrames.load(),
               (unsigned long long)counters_.bufferRecoveries.load(),(unsigned long long)counters_.refillFrames.load(),
               (unsigned long long)counters_.halGapFrames.load(),(unsigned long long)counters_.halOverlapFrames.load(),
               (unsigned long long)counters_.halResyncs.load(),(unsigned long long)counters_.transportLate.load(),
               (unsigned long long)counters_.transportErrors.load(),(unsigned long long)counters_.workerStalls.load(),
               (unsigned long long)counters_.reconnects.load(),ring_.floorMicros().load()/1000.0,(clockRate()-1)*1e6);
        publish();
    }
    double clockRate() const { return ring_.clockRate(); }

    // HAL IO thread. Must not block, allocate or log.
    void OnWriteMixedOutput(const std::shared_ptr<aspl::Stream>&,Float64,Float64 sampleTime,
                            const void *data,UInt32 bytes) override {
        if (!worker_.active()) return;
        ring_.write(sampleTime,data,bytes);
    }

    // Core Audio timeline, from Device (one write at a time, see HALTimeline).
    void publishAnchor(uint64_t host,double sample,double ticksPerFrame) { ring_.publishAnchor(host,sample,ticksPerFrame); }

    // --- Tests.
    void setHostClock(uint64_t (*clock)()) { ring_.setHostClock(clock); }
    // Start from a drift as if it had been saved by an earlier process.
    void seedClock(double drift) { ring_.seedClock(drift); clockSeeded_=true; }
    void setTimeouts(std::chrono::milliseconds start,std::chrono::milliseconds stop) { worker_.setTimeouts(start,stop); }
    void setStartRetry(std::chrono::milliseconds window) { worker_.setStartRetry(window); }
    // Returns once every storage write queued so far has been made.
    void drainStorage() { store_.drain(); }

private:
    // The diagnostics property's format (docs/diagnostics.md).
    static constexpr int diagnosticsVersion=2;
    // The read position's sawtooth around the floor, on average (the reported latency).
    static constexpr double lagSawtoothSeconds=.004;

    // The settings a stream starts with now; nil without storage, for the
    // defaults (see driver-stream-config.h). Also nil when the settings are
    // empty: a bundle whose DriverSettings.plist cannot be read has no schema,
    // and settings without any item would play silence (a signal matrix of
    // zeros) in a ring of the smallest size.
    NSDictionary *streamSettings() {
        if (!store_.available()) return nil;
        NSDictionary *settings=CFBridgingRelease(copySettings());
        return settings.count ? settings : nil;
    }

    // --- The USB transport's callbacks (playback.h), on the USB worker.
    // `context` is the Output.
    int play(unsigned rate,NSDictionary *settings) override {
        return settings ? playDACWithSettings(firmware_.c_str(),rate,render,running,started,this,
                                              (__bridge CFDictionaryRef)settings) :
                          playDAC(firmware_.c_str(),rate,render,running,started,this);
    }
    void reconnecting(unsigned attempt,int result) override {
        ++counters_.reconnects;
        journal_.post(DSDACEventReconnect,attempt,result,0);
    }
    static int running(void *context) { return static_cast<Output *>(context)->worker_.running(); }
    static void started(void *context,int ok) {
        auto *self=static_cast<Output *>(context);
        // After a reconnect the ring starts over and refills: the DSP forgets
        // the signal from before too, or its delay lines and filters would
        // play the old programme's tail into the silence.
        self->worker_.started(ok,[self] {
            self->ring_.restartAfterReconnect();
            driverDSPResetHistory(&self->dsp_);
        });
    }
    static void render(void *context,float *samples,unsigned frames) {
        auto *self=static_cast<Output *>(context);
        self->ring_.read(samples,frames);
        driverDSPRender(&self->dsp_,samples,frames);
        self->counters_.clips.store(self->dsp_.clips,std::memory_order_relaxed);
        self->counters_.truePeak.store(self->dsp_.truePeak,std::memory_order_relaxed);
        self->counters_.peak.store(self->dsp_.peak,std::memory_order_relaxed);
    }
    static void transportEvent(void *context,unsigned type,int64_t a,int64_t b,int64_t c) {
        auto *self=static_cast<Output *>(context);
        switch (type) {
        case DSDACStatLoopGap: atomicMax(self->window_.maxLoopGap,(uint64_t)a); return;
        case DSDACStatRender: atomicMax(self->window_.maxRender,(uint64_t)a); return;
        case DSDACEventTransportLate:
            ++self->counters_.transportLate;
            self->ring_.transportLostTime();
            break;
        case DSDACEventFrameError: case DSDACEventEnqueueError: case DSDACEventControlError:
            ++self->counters_.transportErrors;
            break;
        case DSDACEventWorkerStall:
            ++self->counters_.workerStalls;
            self->ring_.transportLostTime();
            self->ring_.workerStalled(a);
            break;
        default: break;
        }
        if (DSDACEventIsFault(type)) self->window_.faults.fetch_add(1,std::memory_order_relaxed);
        self->journal_.post(type,a,b,c);
    }

    void publish() { publisher_.publish(); }

    std::weak_ptr<aspl::Device> device_;
    std::string firmware_;
    NSString *version_=@"unknown";
    SettingsStore store_;
    // Keep the order of the members below: each initialiser takes members
    // declared before it (checked in the constructor).
    // Lock-free recording shared by every thread (driver-diagnostics.h).
    DiagnosticJournal journal_;
    DiagnosticWindow window_;
    StreamCounters counters_;
    PlaybackRing ring_{journal_,window_,counters_};
    DriverDSP dsp_{};   // USB worker (set up by OnStartIO before it starts)
    StreamWorker worker_;
    DiagnosticsPublisher publisher_{journal_,window_,{worker_.active(),ring_.inputRate(),ring_.floorMicros(),
                                                      ring_.clockRateValue(),counters_.bufferRecoveries}};
    // Set from HAL's threads and the presence monitor alike.
    std::atomic<double> batchMs_{8}, queueDepth_{6}, aheadMs_{40};
    std::atomic<double> sessionStart_{0};
    // HAL's control thread.
    bool learnedFromStore_=false;   // the running stream started from the stored values
    bool clockSeeded_=false;        // the stored drift was taken (once per process)
};
}
