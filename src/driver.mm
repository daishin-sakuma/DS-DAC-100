#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#include <os/log.h>
#include <mach/mach_time.h>
#include "driver-clock.h"
#include "driver-diagnostics.h"
#include <aspl/Driver.hpp>
#include "playback.h"
#include "transfer-settings.h"
#include "driver-settings.h"
#include "driver-dsp.h"
#include "monitor-meter.h"
#include "pcm24.h"
extern "C" {
#include "pcm-dsp.h"
}
#include "input-watch.h"
#include <array>
#include <algorithm>
#include <atomic>
#include <condition_variable>
#include <chrono>
#include <thread>
#include <pthread/qos.h>
#include <cmath>
#include <deque>
#include <map>
#include <mutex>
#include <set>
#include <vector>

namespace {
constexpr unsigned sampleRates[]={44100,48000,88200,96000,176400,192000};
constexpr unsigned capacity=65536;

bool present();

static os_log_t diagnosticsLog() {
    static os_log_t log=os_log_create("local.dsdac100","playback");
    return log;
}
static double hostTicksPerSecond() {
    static double ticks=[] {
        mach_timebase_info_data_t timebase{};
        mach_timebase_info(&timebase);
        return 1e9*timebase.denom/timebase.numer;
    }();
    return ticks;
}
static double hostToUnix(uint64_t host) {
    const uint64_t now=mach_absolute_time();
    const double offset=(double(now)-double(host))/hostTicksPerSecond();
    return [NSDate date].timeIntervalSince1970-offset;
}
static double ticksToMs(uint64_t ticks) { return ticks*1000.0/hostTicksPerSecond(); }

static double number(NSDictionary *settings,NSString *key) { return [settings[key] doubleValue]; }

static DriverDSPSettings signalSettings(NSDictionary *settings) {
    DriverDSPSettings p{};
    p.bypass=!settings || [settings[@"Bypass"] isEqual:@1];
    p.inputGain=number(settings,@"InputGain");
    p.outputGain=number(settings,@"OutputGain");
    p.leftGain=number(settings,@"LeftGain");
    p.rightGain=number(settings,@"RightGain");
    p.matrix[0]=number(settings,@"MatrixLL"); p.matrix[1]=number(settings,@"MatrixLR");
    p.matrix[2]=number(settings,@"MatrixRL"); p.matrix[3]=number(settings,@"MatrixRR");
    p.leftDelayMs=number(settings,@"LeftDelay");
    p.rightDelayMs=number(settings,@"RightDelay");
    p.crossfeed=number(settings,@"Crossfeed")/100;
    p.crossfeedHz=number(settings,@"CrossfeedHz");
    p.deemphasis=number(settings,@"Deemphasis")!=0;
    p.dcHz=number(settings,@"DCFilter");
    p.limiterDB=number(settings,@"LimiterCeiling");
    p.limiter=number(settings,@"Limiter")!=0;
    p.bits=(unsigned)number(settings,@"Bits");
    p.quantization=(unsigned)number(settings,@"Quantization");
    p.truePeak=number(settings,@"MeasureTruePeak")!=0;
    p.silence=number(settings,@"Silence")!=0;
    p.swap=number(settings,@"Swap")!=0;
    p.mono=number(settings,@"Mono")!=0;
    p.invertLeft=number(settings,@"InvertL")!=0;
    p.invertRight=number(settings,@"InvertR")!=0;
    for (unsigned i=0;i<DSDACFilterCount;++i) {
        p.filterType[i]=(unsigned)number(settings,[NSString stringWithFormat:@"EQ%uType",i+1]);
        p.filterChannel[i]=(unsigned)number(settings,[NSString stringWithFormat:@"EQ%uChannel",i+1]);
        p.filterHz[i]=number(settings,[NSString stringWithFormat:@"EQ%uHz",i+1]);
        p.filterGain[i]=number(settings,[NSString stringWithFormat:@"EQ%uGain",i+1]);
        p.filterQ[i]=number(settings,[NSString stringWithFormat:@"EQ%uQ",i+1]);
    }
    NSArray *firKeys=@[@"FIRLeft",@"FIRRight",@"FIRRightToLeft",@"FIRLeftToRight"];
    for (unsigned c=0;settings && c<firKeys.count;++c) {
        NSScanner *scanner=[NSScanner scannerWithString:settings[firKeys[c]] ?: @""];
        scanner.charactersToBeSkipped=[NSCharacterSet characterSetWithCharactersInString:@" ,;\n\r\t"];
        double value;
        while (p.firCount[c]<DSDACFIRCapacity && [scanner scanDouble:&value])
            p.fir[c][p.firCount[c]++]=value;
    }
    return p;
}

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

class Output final : public aspl::ControlRequestHandler, public aspl::IORequestHandler {
public:
    Output(std::shared_ptr<aspl::Device> device,std::string firmware,bool (*isPresent)()=present)
        : device_(device), firmware_(std::move(firmware)),isPresent_(isPresent) {
        // Meter analysis (VU, RMS, PPM, R128, true peak) costs over a
        // millisecond per 8 ms batch at 192 kHz. It must not run on the
        // real-time USB worker: that pushed the worker past its time budget
        // and let other work stall it for 50 ms at a time.
        meterThread_=std::thread([this] {
            pthread_set_qos_class_self_np(QOS_CLASS_UTILITY,0);
            while (!meterStop_.load(std::memory_order_relaxed)) {
                std::this_thread::sleep_for(std::chrono::milliseconds(5));
                @autoreleasepool { analyseMeter(); }
            }
        });
        publisher_=std::thread([this] {
            std::unique_lock lock(publisherMutex_);
            while (!publisherStop_) {
                publisherWake_.wait_for(lock,std::chrono::seconds(1));
                lock.unlock();
                @autoreleasepool { publish(); }
                lock.lock();
            }
        });
    }
    ~Output() override {
        OnStopIO();
        // A worker that never returned from USB is joined only here, at unload.
        if (stuck_.joinable()) stuck_.join();
        meterStop_=true;
        if (meterThread_.joinable()) meterThread_.join();
        {
            std::lock_guard guard(publisherMutex_);
            publisherStop_=true;
        }
        publisherWake_.notify_all();
        if (publisher_.joinable()) publisher_.join();
        free(srcKernel_);
    }
    void configure(std::shared_ptr<aspl::Storage> storage, NSBundle *bundle) {
        storage_=std::move(storage);
        schema_=DSDACSettingsSchema(bundle);
        NSURL *base=[bundle URLForResource:@"Transfer" withExtension:@"plist"];
        initial_=base ? [NSDictionary dictionaryWithContentsOfURL:base] : @{};
        version_=[bundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"unknown";
    }
    // Storage (the settings, the learned clock drift and ring floor) lives in
    // Core Audio and is reached over XPC with a reply. HAL's calls into this
    // driver (StartIO, StopIO, property access) must never wait for it: going
    // to sleep, Core Audio waits for StopIO and answers nothing else, so a
    // storage write from StopIO deadlocked both, and all audio on the Mac
    // stopped until coreaudiod was restarted. The values are kept here; the
    // driver's own thread reads them once, and writes go out on a queue.
    void loadStorage() {   // Monitor thread, once
        NSDictionary *settings=nil;
        double floor=NAN, drift=NAN;
        if (storage_) {
            auto [saved,ok]=storage_->ReadCustom("PlaybackSettingsV1");
            if (ok && saved) settings=DSDACSanitizeSettings(CFBridgingRelease(saved),schema_);
            auto [savedFloor,floorOk]=storage_->ReadFloat("RingFloorV1");
            if (floorOk && std::isfinite(savedFloor)) floor=savedFloor;
            auto [savedDrift,driftOk]=storage_->ReadFloat("ClockDriftV1");
            if (driftOk && std::isfinite(savedDrift)) drift=savedDrift;
        }
        NSDictionary *merged=nil;
        {
            // Settings the panel applied before this load finished were made
            // from the defaults, not from what was stored: only the items it
            // changed count, laid over the stored settings, and the result is
            // saved now (setSettings did not save them). Learned values are
            // never set here before the load (see OnStopIO).
            std::lock_guard guard(storeMutex_);
            if (pendingChanges_) {
                NSMutableDictionary *base=[(settings ?: DSDACSanitizeSettings(initial_,schema_)) mutableCopy];
                [base addEntriesFromDictionary:pendingChanges_];
                merged=DSDACSanitizeSettings(base,schema_);
                pendingChanges_=nil;
                storedSettings_=merged;
            } else {
                storedSettings_=settings;
            }
            storedFloor_=floor;
            storedDrift_=drift;
            loaded_=true;
        }
        if (merged) storeLater(^(aspl::Storage &storage) { storage.WriteCustom("PlaybackSettingsV1",(__bridge CFPropertyListRef)merged); });
        if (!storeLoaded_.exchange(true)) dispatch_group_leave(storeLoading_);
    }
    // Waits a bounded time for the first load (the first stream right after
    // Core Audio starts); the defaults stand in if it has not come.
    void awaitStorage() {
        if (storage_ && !storeLoaded_.load()) dispatch_group_wait(storeLoading_,dispatch_time(DISPATCH_TIME_NOW,NSEC_PER_SEC));
    }
    void storeLater(void (^write)(aspl::Storage &)) {
        if (!storage_) return;
        std::shared_ptr<aspl::Storage> storage=storage_;
        dispatch_async(storeQueue_,^{ write(*storage); });
    }
    CFPropertyListRef copySettings() {
        std::lock_guard guard(storeMutex_);
        return CFBridgingRetain(storedSettings_ ?: DSDACSanitizeSettings(initial_,schema_));
    }
    void setSettings(CFPropertyListRef plist) {
        if (!storage_ || !plist || CFGetTypeID(plist)!=CFDictionaryGetTypeID()) return;
        NSDictionary *settings=DSDACSanitizeSettings((__bridge NSDictionary *)plist,schema_);
        bool loaded;
        {
            std::lock_guard guard(storeMutex_);
            loaded=loaded_;
            if (!loaded) {
                // Before the first load the panel only saw the defaults: keep
                // what it changed, for loadStorage to lay over the stored
                // settings. Writing the whole set now would replace them.
                NSDictionary *before=storedSettings_ ?: DSDACSanitizeSettings(initial_,schema_);
                NSMutableDictionary *changes=pendingChanges_ ? [pendingChanges_ mutableCopy] : [NSMutableDictionary dictionary];
                for (NSString *key in settings)
                    if (![settings[key] isEqual:before[key]]) changes[key]=settings[key];
                pendingChanges_=changes;
            }
            storedSettings_=settings;
        }
        if (loaded) storeLater(^(aspl::Storage &storage) { storage.WriteCustom("PlaybackSettingsV1",(__bridge CFPropertyListRef)settings); });
        // A new transfer profile changes the delay of the next stream: tell
        // Core Audio now while nothing plays (see reportLatency).
        if (!active_.load())
            if (auto device=device_.lock()) reportLatency(device->GetNominalSampleRate());
    }
    CFPropertyListRef copyDiagnostics(bool detail=true) {
        if (detail) publish();
        NSMutableDictionary *d=[@{@"Running":@(active_.load()),@"InputRate":@(inputRate_.load()),
          @"OutputRate":@(outputRate_.load()),@"DiscardedFrames":@(overrunFrames_.load()),
          @"SilenceFrames":@(underrunFrames_.load()),@"BufferRecoveries":@(bufferRecoveries_.load()),@"ClipCandidates":@(clips_.load()),@"InputGaps":@(inputGaps_.load()),@"Peak":@(peak_.load()),@"TruePeakEnabled":@(truePeakEnabled_.load()),@"TruePeak":@(truePeak_.load())} mutableCopy];
        const double in=std::max(1u,inputRate_.load());
        [d addEntriesFromDictionary:@{
            @"DiagnosticsVersion":@2,@"DriverVersion":version_ ?: @"unknown",
            @"SessionStart":@(sessionStart_.load()),@"Now":@([NSDate date].timeIntervalSince1970),
            @"RefillFrames":@(refillFrames_.load()),@"RestartDiscardedFrames":@(restartDiscarded_.load()),
            @"HALGapFrames":@(halGapFrames_.load()),@"HALOverlapFrames":@(halOverlapFrames_.load()),
            @"HALResyncs":@(halResyncs_.load()),@"TransportLate":@(transportLate_.load()),
            @"TransportErrors":@(transportErrors_.load()),@"WorkerStalls":@(workerStalls_.load()),
            @"Reconnects":@(reconnects_.load()),@"LostEvents":@(lostEvents_.load()),
            @"FloorMs":@(floorMicros_.load()/1000.0),@"RefillTargetMs":@(prefillPublished_.load()*1000.0/in),
            @"LevelMs":@(double(head_.load()-tail_.load())*1000.0/in),@"LagMs":@(lagPublished_.load()*1000.0/in),
            @"MaxWriteFrames":@(maxWriteSeen_.load()),@"ClockPPM":@((clockRate()-1)*1e6),
            @"RingLimitFrames":@(limit_.load())}];
        std::lock_guard guard(historyMutex_);
        d[@"Settings"]=sessionSettings_ ?: @{};
        if (!detail) return CFBridgingRetain(d);
        NSMutableArray *events=[NSMutableArray array];
        for (const auto &e:events_) [events addObject:e];
        NSMutableArray *history=[NSMutableArray array];
        for (const auto &h:history_) [history addObject:h];
        NSMutableArray *clients=[NSMutableArray array];
        for (const auto &[id,client]:clients_)
            [clients addObject:@{@"ClientID":@(id),@"PID":@(client.pid),@"Bundle":client.bundle ?: @"",
                                  @"Running":@(ioClients_.count(id)!=0)}];
        d[@"Events"]=events;
        d[@"History"]=history;
        d[@"Clients"]=clients;
        return CFBridgingRetain(d);
    }
    // Core Audio clients. Called on HAL's control threads, never the IO thread.
    std::shared_ptr<aspl::Client> OnAddClient(const aspl::ClientInfo &info) override {
        NSString *bundle=@(info.BundleID.c_str());
        size_t count;
        {
            std::lock_guard guard(historyMutex_);
            clients_[info.ClientID]={info.ProcessID,bundle};
            count=clients_.size();
        }
        journal_.post(DSDACEventClientAdd,info.ProcessID,info.ClientID,count);
        os_log(diagnosticsLog(),"DS-DAC client add id=%u pid=%d bundle=%{public}@",info.ClientID,info.ProcessID,bundle);
        return std::make_shared<aspl::Client>(info);
    }
    void OnRemoveClient(std::shared_ptr<aspl::Client> client) override {
        size_t count;
        {
            std::lock_guard guard(historyMutex_);
            clients_.erase(client->GetClientID());
            ioClients_.erase(client->GetClientID());
            count=clients_.size();
        }
        journal_.post(DSDACEventClientRemove,client->GetProcessID(),client->GetClientID(),count);
        os_log(diagnosticsLog(),"DS-DAC client remove id=%u pid=%d bundle=%{public}s",client->GetClientID(),
               client->GetProcessID(),client->GetBundleID().c_str());
    }
    void noteIO(UInt32 client,bool start) {
        @autoreleasepool {
        pid_t pid=0;
        size_t running;
        NSString *bundle=@"";
        {
            std::lock_guard guard(historyMutex_);
            if (clients_.count(client)) { pid=clients_[client].pid; bundle=clients_[client].bundle ?: @""; }
            running=ioClients_.size();
            if (start) ioClients_.insert(client); else ioClients_.erase(client);
            if (!start) running=ioClients_.size();
        }
        journal_.post(start ? DSDACEventIOStart : DSDACEventIOStop,client,running,pid);
        os_log(diagnosticsLog(),"DS-DAC io %{public}s id=%u pid=%d bundle=%{public}@ running=%zu",
               start ? "start" : "stop",client,pid,bundle,running);
        }
    }
    void noteIOFailed(UInt32 client,OSStatus status) {
        pid_t pid=0;
        {
            std::lock_guard guard(historyMutex_);
            if (clients_.count(client)) pid=clients_[client].pid;
        }
        journal_.post(DSDACEventIOStartFailed,client,status,pid);
        os_log(diagnosticsLog(),"DS-DAC io start failed id=%u pid=%d status=%d",client,pid,(int)status);
    }
    void noteRate(double from,double to) {
        journal_.post(DSDACEventRateChange,llround(from),llround(to),0);
        reportLatency(to);
    }
    // How long after HAL's "now" for a sample the DAC plays it: the read
    // position trails HAL by the floor plus about half the lag sawtooth, then
    // each batch waits behind the rest of the USB queue.
    // The batch length and queue depth the USB transport will use with these
    // settings: as playDACWithSettings reads them, or, without settings, as
    // playDAC reads the bundle's Transfer.plist (initial_).
    void updateTransferShape(NSDictionary *settings) {
        const TransferSettings transfer=transferSettings(settings ?: initial_);
        batchMs_=transfer.batchMs;
        queueDepth_=transfer.slots;
    }
    double presentationSeconds() const {
        const double batch=batchMs_.load()/1000.0;
        return floor_.value+.004+(queueDepth_.load()-1)*batch+batch/2;
    }
    // Publishes that delay as the device latency. HAL applies a latency change
    // as a configuration change, which restarts IO, so it is only called while
    // no stream runs: when the device appears, after a stream stops and on a
    // rate change. A margin widened during a stream is reported at its end.
    void reportLatency(double rate) {
        if (!(rate>0)) return;
        if (!floorRestored_ && storeLoaded_.load()) {
            floor_.reset(floorBase);
            double saved;
            {
                std::lock_guard guard(storeMutex_);
                saved=storedFloor_;
            }
            if (std::isfinite(saved)) floor_.restore(saved);
            floorRestored_=true;
        }
        // The settings the next stream will start with, also before any
        // stream ran and after the transfer profile was changed.
        updateTransferShape(storage_ ? CFBridgingRelease(copySettings()) : nil);
        const UInt32 frames=(UInt32)llround(presentationSeconds()*rate);
        if (auto device=device_.lock(); device && device->GetLatency()!=frames) {
            device->SetLatencyAsync(frames);
            journal_.post(DSDACEventLatency,frames,llround(rate),llround(floor_.value*1e6));
        }
    }
    CFPropertyListRef copyMeter() {
        monitorRequestedUntil_=monitorClock()+500;
        uint64_t reading=monitorReading_.load();
        uint64_t dynamics=monitorDynamics_.load(), programme=monitorProgramme_.load(), peaks=monitorPeaks_.load();
        auto measurement=[](uint64_t value,unsigned shift) { return (int)((value>>shift)&2047)-1000; };
        return CFBridgingRetain(@{
            @"Running":@(active_.load() && reading!=0),@"Rate":@(outputRate_.load()),
            @"Left":@((int)(reading & 0xffff)-32768),@"Right":@((int)((reading>>16) & 0xffff)-32768),
            @"SamplePeak":@((reading>>32)&3),@"TruePeak":@((reading>>34)&3),
            @"Clip":@((reading>>36)&3),@"Over":@((reading>>38)&3),@"Signal":@((reading>>40)&1),
            @"LevelLeft":@((int)((reading>>41)&1023)-1000),@"LevelRight":@((int)((reading>>51)&1023)-1000),
            @"RMSLeft":@(measurement(dynamics,0)),@"RMSRight":@(measurement(dynamics,11)),
            @"PPMLeft":@(measurement(dynamics,22)),@"PPMRight":@(measurement(dynamics,33)),
            @"Momentary":@(measurement(programme,0)),@"ShortTerm":@(measurement(programme,11)),
            @"Integrated":@(measurement(programme,22)),
            // Since the last reset: the highest peaks and the lamps that lit.
            @"MaxSamplePeak":@(measurement(peaks,0)),@"MaxTruePeak":@(measurement(peaks,11)),
            @"SamplePeakSeen":@((peaks>>22)&3),@"TruePeakSeen":@((peaks>>24)&3),
            @"ClipSeen":@((peaks>>26)&3),@"OverSeen":@((peaks>>28)&3)
        });
    }
    // Ballistics' RESET: the integrated loudness, the peak maxima and the lamp history.
    void requestLoudnessReset() { resetLoudnessRequested_=true; monitorProgramme_=0; monitorPeaks_=0; }
    OSStatus OnStartIO() override {
        OnStopIO();
        // HAL calls this on its control thread: never wait on USB without a
        // limit, or the whole audio system stops answering (coreaudiod waits
        // on this driver service). A worker stuck in USB keeps the device.
        if (stuck_.joinable()) {
            if (!workerDone_.load()) {
                journal_.post(DSDACEventWorkerStuck,0,0,0);
                os_log_error(OS_LOG_DEFAULT,"DS-DAC start refused: the previous USB worker has not returned");
                return kAudioHardwareNotRunningError;
            }
            stuck_.join();
        }
        auto device=device_.lock();
        if (!device) return kAudioHardwareBadDeviceError;
        const unsigned inRate=device->GetNominalSampleRate();
        awaitStorage();
        learnedFromStore_=storeLoaded_.load();
        NSDictionary *settings=storage_ ? CFBridgingRelease(copySettings()) : nil;
        double savedFloor,savedDrift;
        {
            std::lock_guard guard(storeMutex_);
            savedFloor=storedFloor_;
            savedDrift=storedDrift_;
        }
        unsigned rate=inRate;
        int policy=(int)number(settings,@"RatePolicy");
        if (policy==1) rate=(unsigned)number(settings,@"OutputRate");
        if (policy==2) for (unsigned candidate:sampleRates)
            if (candidate>=inRate && candidate%inRate==0) rate=candidate;
        if (policy==3) rate=192000;
        inputRate_=inRate; outputRate_=rate;
        inputWatch_.configure(inRate);
        limit_=settings ? std::clamp((unsigned)number(settings,@"RingFrames"),1024u,capacity) : capacity;
        unsigned prefillMs=(unsigned)number(settings,@"PrefillMs");
        // PrefillMs is now a lower bound on every refill. The floor below
        // adapts to the chunk sizes and stalls actually seen on this Mac.
        prefillSetting_=inRate*prefillMs/1000;
        // Start with room for a typical stall on a busy Mac, and from the floor
        // this Mac needed in earlier streams when that was more.
        floor_.reset(floorBase);
        if (std::isfinite(savedFloor)) floor_.restore(savedFloor);
        updateTransferShape(settings);
        stallPendingMs_=0;
        lostTime_=false;
        catchUpFrames_=0;
        floorMicros_=llround(floor_.value*1e6);
        maxWriteSeen_=512;
        nextSample_=-1;
        publishAnchor(0,0,0);
        headSeq_.store(0,std::memory_order_release);
        lagPublished_=0;
        lastWrite_=lastRead_=0;
        fadeIn_=0;
        fadeLength_=std::max(32u,rate/1000);
        refillWait_=0;
        refillKind_=0;
        prefill_=refillTarget(false);
        prefilling_=true;
        // Keep the learned host/DAC drift: within this process from the last
        // stream, otherwise from storage written when a stream stopped.
        if (!clockSeeded_ && storeLoaded_.load()) {
            if (std::isfinite(savedDrift)) clock_.seed(savedDrift);
            clockSeeded_=true;
        }
        clock_.restart();
        clockRate_=1;
        reconnect_=!settings || number(settings,@"Reconnect")!=0;
        unsigned retry=settings ? (unsigned)number(settings,@"RetryMs") : 250;
        free(srcKernel_);
        srcKernel_=nullptr;
        srcIndex_=0;
        srcHistory_.reset();
        fraction_=0;
        step_=double(inRate)/rate;
        if (rate!=inRate) {
            PCMProfile p{};
            p.bandwidth=number(settings,@"SRCBandwidth");
            p.attenuation=number(settings,@"SRCAttenuation");
            p.taps=(unsigned)number(settings,@"SRCTaps");
            p.phase=(unsigned)number(settings,@"SRCPhase");
            srcTaps_=p.taps;
            srcKernel_=pcmResamplingKernels(p,1/step_,&srcAnchor_);
            if (!srcKernel_) return kAudioHardwareUnspecifiedError;
        }
        driverDSPInit(&dsp_,signalSettings(settings),rate);
        // A new stream at the same rate (playback resumed after a pause, or a
        // new track) restarts only the meters' movement: the integrated
        // loudness, the peak maxima and the lamp history carry on until
        // Ballistics asks for a RESET. A new rate starts everything over.
        if (meterRate_.exchange(rate)!=rate) {
            monitorProgramme_=monitorPeaks_=0;
            meterFullReset_=true;   // before meterResetRequested_, which carries it
        } else {
            monitorProgramme_&=~monitorShortWindows;
        }
        meterResetRequested_=true;
        monitorReading_=monitorDynamics_=0;
        clips_=0;
        inputGaps_=0;
        peak_=0;
        truePeak_=0;
        truePeakEnabled_=dsp_.settings.truePeak;
        head_=tail_=0;
        ready_=0;
        startFailed_=false;
        overrunFrames_=underrunFrames_=bufferRecoveries_=0;
        refillFrames_=restartDiscarded_=halGapFrames_=halOverlapFrames_=halResyncs_=0;
        transportLate_=transportErrors_=workerStalls_=reconnects_=0;
        sessionStart_=[NSDate date].timeIntervalSince1970;
        {
            std::lock_guard guard(historyMutex_);
            sessionSettings_=settings;
        }
        window_.take();
        journal_.post(DSDACEventSessionStart,inRate,rate,limit_.load());
        os_log(diagnosticsLog(),"DS-DAC session start %u -> %u Hz version=%{public}@ ring=%u refill=%u frames profile=%{public}@ batch=%.0f ms queue=%.0f prefill=%u ms bypass=%@ policy=%d",
               inRate,rate,version_,limit_.load(),prefill_,(settings ?: initial_)[@"Profile"] ?: @"default",batchMs_.load(),
               queueDepth_.load(),prefillMs,settings[@"Bypass"],policy);
        dacSetEventHandler(transportEvent,this);
        active_=true;
        workerDone_=false;
        worker_=std::thread([this,rate,retry,settings] {
            auto play=[&] {
                return settings ? playDACWithSettings(firmware_.c_str(),rate,render,running,started,this,
                                                    (__bridge CFDictionaryRef)settings) :
                                  playDAC(firmware_.c_str(),rate,render,running,started,this);
            };
            unsigned attempt=0, startAttempt=0;
            const auto retryUntil=std::chrono::steady_clock::now()+startRetry_;
            for (;;) {
                const int result=play();
                // The first start failed. Right after Core Audio restarts, the
                // old process can hold the USB device for a few seconds, so try
                // again every 250 ms for a short while before reporting it.
                bool retryStart=false;
                {
                    std::lock_guard guard(mutex_);
                    if (startFailed_ || (ready_==0 && result)) {
                        startFailed_=false;
                        if (active_ && std::chrono::steady_clock::now()<retryUntil) retryStart=true;
                        else { ready_=-1; readyChanged_.notify_all(); }
                    }
                }
                if (retryStart) {
                    journal_.post(DSDACEventStartRetry,++startAttempt,result,0);
                    std::unique_lock lock(mutex_);
                    readyChanged_.wait_for(lock,std::chrono::milliseconds(250),[this]{return !active_;});
                    if (!active_) break;
                    continue;
                }
                if (!(result && active_ && reconnect_)) break;
                ++reconnects_;
                journal_.post(DSDACEventReconnect,++attempt,result,0);
                meterResetRequested_=true;
                {
                    std::lock_guard guard(mutex_);
                    if (ready_<=0) break;
                }
                do {
                    std::unique_lock lock(mutex_);
                    readyChanged_.wait_for(lock,std::chrono::milliseconds(retry),[this]{return !active_;});
                    if (!active_) break;
                    @autoreleasepool { if (isPresent_()) break; }
                } while (active_);
                if (!active_) break;
            }
            {
                std::lock_guard guard(mutex_);
                active_=false;
                workerDone_=true;
            }
            readyChanged_.notify_all();
        });
        std::unique_lock lock(mutex_);
        if (!readyChanged_.wait_for(lock,startTimeout_,[this]{return ready_!=0;})) {
            // The DAC did not answer: give up the start and let the worker
            // wind down on its own. OnStopIO collects it without blocking HAL.
            active_=false;
            lock.unlock();
            readyChanged_.notify_all();
            journal_.post(DSDACEventStartTimeout,
                          (int64_t)std::chrono::duration_cast<std::chrono::milliseconds>(startTimeout_).count(),0,0);
            os_log_error(OS_LOG_DEFAULT,"DS-DAC start timed out after %lld ms",
                         (long long)std::chrono::duration_cast<std::chrono::milliseconds>(startTimeout_).count());
            return kAudioHardwareNotRunningError;
        }
        return ready_>0 ? kAudioHardwareNoError : kAudioHardwareNotRunningError;
    }
    void OnStopIO() override {
        {
            std::lock_guard guard(mutex_);
            active_=false;
        }
        readyChanged_.notify_all();
        if (worker_.joinable()) {
            // Wait a bounded time for USB to wind down. A worker that does not
            // return is set aside (still owned, joined at unload) so HAL's
            // control thread is never held by a stuck transfer.
            bool done;
            {
                std::unique_lock lock(mutex_);
                done=readyChanged_.wait_for(lock,stopTimeout_,[this]{return workerDone_.load();});
            }
            if (!done) {
                stuck_=std::move(worker_);
                journal_.post(DSDACEventStopTimeout,
                              (int64_t)std::chrono::duration_cast<std::chrono::milliseconds>(stopTimeout_).count(),0,0);
                os_log_error(OS_LOG_DEFAULT,"DS-DAC stop timed out after %lld ms; the USB worker is set aside",
                             (long long)std::chrono::duration_cast<std::chrono::milliseconds>(stopTimeout_).count());
                publish();
                return;
            }
            worker_.join();
            dacSetEventHandler(nullptr,nullptr);
            // Kept for the next stream, and saved off HAL's thread (see loadStorage).
            const double drift=clock_.learned(), floor=floor_.value;
            if (storage_ && learnedFromStore_) {
                {
                    std::lock_guard guard(storeMutex_);
                    storedDrift_=drift;
                    storedFloor_=floor;
                }
                storeLater(^(aspl::Storage &storage) {
                    storage.WriteFloat("ClockDriftV1",drift);
                    storage.WriteFloat("RingFloorV1",floor);
                });
            }
            // While nothing plays, tell Core Audio the delay of the next
            // stream, so players can line video up with the sound.
            if (auto device=device_.lock()) reportLatency(device->GetNominalSampleRate());
            journal_.post(DSDACEventSessionStop,overrunFrames_.load(),underrunFrames_.load(),bufferRecoveries_.load());
            os_log(OS_LOG_DEFAULT,"DS-DAC ring: discarded=%llu silence=%llu frames recoveries=%llu refill=%llu hal-gap=%llu hal-overlap=%llu resyncs=%llu late=%llu errors=%llu stalls=%llu reconnects=%llu floor=%.1f ms clock=%{public}.1f ppm",
                   (unsigned long long)overrunFrames_.load(),(unsigned long long)underrunFrames_.load(),
                   (unsigned long long)bufferRecoveries_.load(),(unsigned long long)refillFrames_.load(),
                   (unsigned long long)halGapFrames_.load(),(unsigned long long)halOverlapFrames_.load(),
                   (unsigned long long)halResyncs_.load(),(unsigned long long)transportLate_.load(),
                   (unsigned long long)transportErrors_.load(),(unsigned long long)workerStalls_.load(),
                   (unsigned long long)reconnects_.load(),floorMicros_.load()/1000.0,(clockRate()-1)*1e6);
            publish();
        }
    }
    double clockRate() const { return clockRate_.load(std::memory_order_relaxed); }
    // HAL IO thread. Must not block, allocate or log.
    void OnWriteMixedOutput(const std::shared_ptr<aspl::Stream>&,Float64,Float64 sampleTime,
                            const void *data,UInt32 bytes) override {
        if (!active_) return;
        const uint64_t now=hostNow_();
        if (lastWrite_) atomicMax(window_.maxWriteGap,now-lastWrite_);
        double halNow;
        if (timelineNow(now,halNow)) atomicMin(window_.minLead,(int64_t)llround(sampleTime-halNow));
        lastWrite_=now;
        unsigned frames=bytes/8;
        const float *samples=static_cast<const float *>(data);
        window_.writes.fetch_add(1,std::memory_order_relaxed);
        window_.writeFrames.fetch_add(frames,std::memory_order_relaxed);
        atomicMax(window_.maxWrite,(uint32_t)frames);
        atomicMin(window_.minWrite,(uint32_t)frames);
        atomicMax(maxWriteSeen_,frames);
        unsigned head=head_.load(std::memory_order_relaxed);
        const unsigned used=head-tail_.load(std::memory_order_acquire);
        const unsigned limit=limit_.load(std::memory_order_relaxed);
        unsigned room=limit-std::min(used,limit);
        // HAL numbers every output frame. A jump forward means HAL skipped an
        // IO cycle; fill it with silence so the ring keeps its timing instead
        // of losing margin. A step back repeats frames already queued.
        if (nextSample_>=0) {
            const double delta=sampleTime-nextSample_;
            if (std::fabs(delta)>=inputRate_.load(std::memory_order_relaxed)/10.0) {
                ++halResyncs_;
                window_.faults.fetch_add(1,std::memory_order_relaxed);
                journal_.post(DSDACEventHALResync,llround(delta),llround(nextSample_),llround(sampleTime));
            } else if (delta>=1) {
                const unsigned missing=std::min<unsigned>((unsigned)llround(delta),room);
                for (unsigned i=0;i<missing;++i) {
                    ring_[2*((head+i)%capacity)]=0;
                    ring_[2*((head+i)%capacity)+1]=0;
                }
                head+=missing;
                room-=missing;
                halGapFrames_+=llround(delta);
                window_.faults.fetch_add(1,std::memory_order_relaxed);
                journal_.post(DSDACEventHALGap,llround(delta),llround(nextSample_),llround(sampleTime));
            } else if (delta<=-1) {
                // Only the frames past what is already queued are new. When the
                // whole block was queued before, keep the expected position
                // and the write head where they are: moving them back would
                // queue the following blocks a second time.
                const unsigned repeated=std::min<unsigned>((unsigned)llround(-delta),frames);
                samples+=2*repeated;
                frames-=repeated;
                halOverlapFrames_+=repeated;
                window_.faults.fetch_add(1,std::memory_order_relaxed);
                journal_.post(DSDACEventHALOverlap,repeated,llround(nextSample_),llround(sampleTime));
                if (!frames) return;
            }
        }
        nextSample_=sampleTime+bytes/8;
        const double firstSample=sampleTime+(bytes/8-frames);
        const unsigned count=std::min(frames,room);
        if (count<frames) {
            overrunFrames_.fetch_add(frames-count,std::memory_order_relaxed);
            window_.faults.fetch_add(1,std::memory_order_relaxed);
            journal_.post(DSDACEventOverrun,frames-count,used,limit);
        }
        for (unsigned i=0;i<count;++i)
            std::memcpy(&ring_[2*((head+i)%capacity)],samples+2*i,2*sizeof(float));
        head_.store(head+count,std::memory_order_release);
        // Gaps already in what Core Audio sent (see input-watch.h).
        inputWatch_.feed(samples,frames,inputRate_.load(std::memory_order_relaxed),[this](double ms,double before,double after) {
            ++inputGaps_;
            window_.faults.fetch_add(1,std::memory_order_relaxed);
            journal_.post(DSDACEventInputGap,llround(ms*10),llround(before),llround(after));
        });
        publishWriteHead(head+count,firstSample+count);
        atomicMax(window_.maxLevel,(int64_t)(head+count-tail_.load(std::memory_order_relaxed)));
    }
private:
    static int running(void *ctx) { return static_cast<Output *>(ctx)->active_; }
    static void started(void *ctx,int ok) {
        auto *self=static_cast<Output *>(ctx);
        std::lock_guard guard(self->mutex_);
        if (self->ready_!=0) {
            if (ok) {
                unsigned head=self->head_.load(std::memory_order_acquire);
                const unsigned stale=head-self->tail_.load(std::memory_order_relaxed);
                self->restartDiscarded_+=stale;
                self->journal_.post(DSDACEventStreamRestart,stale,self->reconnects_.load(),0);
                self->refillKind_=2;
                self->refillWait_=0;
                self->prefill_=self->refillTarget(false);
                self->tail_.store(head,std::memory_order_release);
                self->srcIndex_=head;
                self->srcHistory_.reset();
                self->fraction_=0;
                self->prefilling_=true;
                self->clock_.pause();
            }
            return;
        }
        // A failed first start is left to the worker, which may try again
        // (the DAC can still be held by a Core Audio process shutting down).
        if (!ok) { self->startFailed_=true; return; }
        self->ready_=1;
        self->readyChanged_.notify_one();
    }
    static void render(void *ctx,float *samples,unsigned frames) {
        auto *self=static_cast<Output *>(ctx);
        const uint64_t now=self->hostNow_();
        if (self->lastRead_) atomicMax(self->window_.maxReadGap,now-self->lastRead_);
        self->lastRead_=now;
        self->read(samples,frames);
        driverDSPRender(&self->dsp_,samples,frames);
        self->measure(samples,frames);
        self->clips_.store(self->dsp_.clips,std::memory_order_relaxed);
        self->truePeak_.store(self->dsp_.truePeak,std::memory_order_relaxed);
        self->peak_.store(self->dsp_.peak,std::memory_order_relaxed);
    }
    static int64_t monitorClock() {
        return std::chrono::duration_cast<std::chrono::milliseconds>(
            std::chrono::steady_clock::now().time_since_epoch()).count();
    }
    // Meter thread only. A new stream or a reconnect: at the same rate as
    // before, the movement starts over and what was recorded since the last
    // RESET stays; at a new rate, everything starts over.
    // A rate change in between (A, B, A) is a new rate even if the meter
    // thread never measured at B: meterFullReset_ says so.
    void resetMonitor() {
        const unsigned rate=meterRate_.load(std::memory_order_relaxed);
        if (!meterFullReset_.exchange(false) && rate && rate==monitor_.rate) {
            monitorRestart(&monitor_);
            monitorReading_=monitorDynamics_=0;
            monitorProgramme_&=~monitorShortWindows;
            monitoring_=false;
            return;
        }
        monitor_={};
        monitor_.rate=rate;
        monitor_.calibration=vuCalibration(rate ? rate : 48000);
        monitorReading_=monitorDynamics_=monitorProgramme_=monitorPeaks_=0;
        monitorSeen_=0;
        monitoring_=false;
    }
    // Meter thread only. Nobody is asking: nothing is measured until someone
    // asks again. The needles start over then, but what was recorded since the
    // last reset (integrated loudness, peak maxima, lamp history) carries on.
    void pauseMonitor() {
        monitorRestart(&monitor_);
        monitorReading_=monitorDynamics_=0;
        monitoring_=false;
    }
    // USB worker: hand the sent PCM to the meter thread. Copying only.
    void measure(const float *samples,unsigned frames) {
        if (monitorRequestedUntil_.load(std::memory_order_relaxed)<monitorClock()) {
            meterWanted_.store(false,std::memory_order_relaxed);
            return;
        }
        meterWanted_.store(true,std::memory_order_relaxed);
        const unsigned head=meterHead_.load(std::memory_order_relaxed);
        const unsigned tail=meterTail_.load(std::memory_order_acquire);
        const unsigned count=std::min(frames,meterCapacity-(head-tail));
        for (unsigned i=0;i<count;++i)
            std::memcpy(&meterRing_[2*((head+i)%meterCapacity)],samples+2*i,2*sizeof(float));
        meterHead_.store(head+count,std::memory_order_release);
    }
    // Meter thread: analyse whatever the worker queued since the last pass.
    void analyseMeter() {
        if (meterResetRequested_.exchange(false)) {
            resetMonitor();
            meterTail_.store(meterHead_.load(std::memory_order_acquire),std::memory_order_release);
        }
        if (!meterWanted_.load(std::memory_order_relaxed)) {
            if (monitoring_) pauseMonitor();
            meterTail_.store(meterHead_.load(std::memory_order_acquire),std::memory_order_release);
            return;
        }
        const unsigned head=meterHead_.load(std::memory_order_acquire);
        unsigned tail=meterTail_.load(std::memory_order_relaxed);
        if (head==tail) return;
        monitoring_=true;
        if (resetLoudnessRequested_.exchange(false)) {
            monitorResetLoudness(&monitor_);
            monitorResetPeaks(&monitor_);
            monitorSeen_=0;
        }
        MonitorReading reading{};
        while (tail!=head) {
            float packed[64];
            const unsigned count=std::min(head-tail,32u);
            for (unsigned i=0;i<2*count;++i)
                packed[i]=pcm24Sample(meterRing_[(2*((tail+i/2)%meterCapacity))+(i&1)])/8388608.0f;
            reading=monitorMeasure(&monitor_,packed,packed+1,count,2,0,VUReferenceDBFS,true);
            // Every lamp that lit in any block of this pass, not only the last.
            monitorSeen_|=reading.samplePeakMask|(reading.peakMask<<2)|(reading.clipMask<<4)|(reading.overMask<<6);
            tail+=count;
        }
        meterTail_.store(tail,std::memory_order_release);
        auto level=[this](unsigned channel) {
            return uint64_t(32768+std::clamp(int(lround(10*vuReading(&monitor_.meters[channel]))),-32767,32767));
        };
        auto measure=[](int value) { return uint64_t(value+1000); };
        monitorDynamics_=measure(reading.rmsTenths[0])|(measure(reading.rmsTenths[1])<<11)|
            (measure(reading.ppmTenths[0])<<22)|(measure(reading.ppmTenths[1])<<33);
        monitorProgramme_=measure(reading.momentaryTenths)|(measure(reading.shortTermTenths)<<11)|
            (measure(reading.integratedTenths)<<22);
        monitorPeaks_=measure(reading.maxSamplePeakTenths)|(measure(reading.maxTruePeakTenths)<<11)|(uint64_t(monitorSeen_)<<22);
        // A reset that came in during this pass is applied on the next one;
        // until then, publish it as cleared rather than the old values.
        if (resetLoudnessRequested_.load()) monitorProgramme_=monitorPeaks_=0;
        monitorReading_=level(0)|(level(1)<<16)|(uint64_t(reading.samplePeakMask)<<32)|
            (uint64_t(reading.peakMask)<<34)|(uint64_t(reading.clipMask)<<36)|
            (uint64_t(reading.overMask)<<38)|(uint64_t(reading.signal)<<40)|
            (uint64_t(reading.sampleLevelTenths[0]+1000)<<41)|(uint64_t(reading.sampleLevelTenths[1]+1000)<<51);
    }
    void read(float *samples,unsigned frames) {
        unsigned tail=tail_.load(std::memory_order_relaxed);
        unsigned head=head_.load(std::memory_order_acquire);
        // Kept current as the read position moves: two skips in one call
        // (the end of a refill, then a catch-up) must not both count the same
        // frames, or the read position would pass the write position.
        unsigned available=head-(srcKernel_ ? srcIndex_ : tail);
        // Lag: how far the read position trails Core Audio's "now". HAL
        // delivers sample T before time T whatever its IO buffer size, so the
        // lag does not jump when a client with a different buffer size starts
        // or stops. The ring level does: it includes HAL's one-cycle lead.
        double lag=0;
        bool timeline=false;
        auto measureLag=[&](unsigned readIndex) {
            double halNow, headSample;
            unsigned stampHead;
            timeline=timelineNow(hostNow_(),halNow) && writeHead(stampHead,headSample);
            if (timeline) lag=halNow-(headSample-double(int(stampHead-readIndex)));
        };
        measureLag(srcKernel_ ? srcIndex_ : tail);
        // A USB worker stall: the next one as long would empty the ring, so
        // widen the floor now instead of after an underrun. Before the target
        // below, so a catch-up skip lands on the wider floor.
        if (const uint32_t stall=stallPendingMs_.exchange(0,std::memory_order_relaxed)) {
            if (floor_.cover(stall/1000.0)) {
                floorMicros_=llround(floor_.value*1e6);
                journal_.post(DSDACEventFloorChanged,floorMicros_.load(),3,refillTarget(timeline));
            }
        }
        // The level target is fixed when the fill starts; the lag target
        // follows the floor.
        const unsigned target=timeline ? refillTarget(true) : prefill_;
        if (prefilling_ && (timeline ? available>0 && lag>=target : available>=target)) {
            prefilling_=false;
            fadeIn_=fadeLength_;
            journal_.post(refillKind_==1 ? DSDACEventRecovered : DSDACEventInitialFill,refillWait_,available,target);
            refillWait_=0;
            // Old audio from before the fill would only add latency.
            if (timeline && lag>target+inputRate_.load(std::memory_order_relaxed)*.004) {
                const unsigned skip=std::min<unsigned>((unsigned)(lag-target),available-1);
                journal_.post(DSDACEventAlign,skip,llround(lag),target);
                if (srcKernel_) { srcIndex_+=skip; srcHistory_.advance(skip); } else tail+=skip;
                lag-=skip;
                available-=skip;
            }
        }
        // After the USB worker lost time (a stall made it reschedule ahead),
        // the read position trails far behind. Jump back to the target at
        // once, behind a short fade, instead of slowing the clock for half a
        // minute; the stall has already interrupted the sound.
        // Only then: a lag that grows slowly means the clock correction is
        // off, and skipping it away would hide that error from the clock and
        // cut the sound again every few seconds.
        if (lostTime_.exchange(false,std::memory_order_relaxed)) catchUpFrames_=outputRate_.load(std::memory_order_relaxed)/5;
        const bool catchingUp=catchUpFrames_>0;
        catchUpFrames_-=std::min(catchUpFrames_,frames);
        if (timeline && !prefilling_ && catchingUp && lag>target+inputRate_.load(std::memory_order_relaxed)*.012 && available>1) {
            const unsigned skip=std::min<unsigned>((unsigned)(lag-target),available-1);
            journal_.post(DSDACEventAlign,skip,llround(lag),target);
            if (srcKernel_) { srcIndex_+=skip; srcHistory_.advance(skip); } else tail+=skip;
            lag-=skip;
            available-=skip;
            fadeIn_=fadeLength_;
            clock_.pause();
        }
        unsigned count=0;
        if (!prefilling_ && !srcKernel_) {
            count=std::min(frames,head-tail);
            for (unsigned i=0;i<count;++i)
                std::memcpy(samples+2*i,&ring_[2*((tail+i)%capacity)],2*sizeof(float));
            tail+=count;
        } else if (!prefilling_) {
            for (;count<frames && head-srcIndex_>(unsigned)srcAnchor_ &&
                   head-srcIndex_>=(unsigned)(fraction_+step_);++count) {
                double phase=fraction_*PCMResamplerPhases;
                unsigned row=std::min<unsigned>((unsigned)phase,PCMResamplerPhases-1);
                double sub=phase-row;
                float stereo[2]={};
                for (unsigned k=0;k<srcTaps_;++k) {
                    int offset=srcAnchor_-(int)k;
                    if (offset<0 && !srcHistory_.covers((unsigned)-offset)) continue;
                    unsigned index=srcIndex_+offset;
                    float *coeff=srcKernel_+row*srcTaps_+k;
                    float weight=coeff[0]+sub*(coeff[srcTaps_]-coeff[0]);
                    stereo[0]+=ring_[2*(index%capacity)]*weight;
                    stereo[1]+=ring_[2*(index%capacity)+1]*weight;
                }
                std::memcpy(samples+2*count,stereo,sizeof stereo);
                fraction_+=step_;
                unsigned advance=(unsigned)fraction_;
                srcIndex_+=advance;
                srcHistory_.advance(advance);
                fraction_-=advance;
            }
            if (srcIndex_-tail>srcTaps_) tail=srcIndex_-srcTaps_;
        }
        const unsigned level=head-(srcKernel_ ? srcIndex_ : tail);
        measureLag(srcKernel_ ? srcIndex_ : tail);   // after this read and any skip
        const double inRate=inputRate_.load(std::memory_order_relaxed);
        const unsigned outRate=outputRate_.load(std::memory_order_relaxed);
        window_.reads.fetch_add(1,std::memory_order_relaxed);
        window_.readFrames.fetch_add(frames,std::memory_order_relaxed);
        if (!prefilling_) {
            atomicMin(window_.minLevel,(int64_t)level);
            if (timeline) {
                atomicMin(window_.minLag,(int64_t)llround(lag));
                atomicMax(window_.maxLag,(int64_t)llround(lag));
                lagPublished_.store(lag,std::memory_order_relaxed);
            }
            if (count<frames) {
                // Ran dry. Ramp the last delivered frames down rather than
                // cutting mid-waveform, then refill to a higher floor.
                const unsigned ramp=std::min(count,fadeLength_);
                for (unsigned i=0;i<ramp;++i) {
                    const float gain=float(ramp-i)/(ramp+1);
                    samples[2*(count-ramp+i)]*=gain;
                    samples[2*(count-ramp+i)+1]*=gain;
                }
                underrunFrames_.fetch_add(frames-count,std::memory_order_relaxed);
                bufferRecoveries_.fetch_add(1,std::memory_order_relaxed);
                window_.faults.fetch_add(1,std::memory_order_relaxed);
                journal_.post(DSDACEventUnderrun,frames,count,available);
                if (floor_.underrun()) {
                    floorMicros_=llround(floor_.value*1e6);
                    journal_.post(DSDACEventFloorChanged,floorMicros_.load(),1,refillTarget(timeline));
                }
                prefill_=refillTarget(timeline);
                refillKind_=1;
                refillWait_=frames-count;
                refillFrames_.fetch_add(frames-count,std::memory_order_relaxed);
                prefilling_=true;
                clock_.pause();
            } else {
                clockRate_.store(clock_.observe(frames,outRate,(timeline ? lag : level)/inRate,floor_.value),std::memory_order_relaxed);
                if (floor_.elapse(double(frames)/outRate)) {
                    floorMicros_=llround(floor_.value*1e6);
                    journal_.post(DSDACEventFloorChanged,floorMicros_.load(),2,refillTarget(timeline));
                }
            }
            for (unsigned i=0;i<count && fadeIn_;++i,--fadeIn_) {
                const float gain=1-float(fadeIn_)/(fadeLength_+1);
                samples[2*i]*=gain;
                samples[2*i+1]*=gain;
            }
        } else {
            refillWait_+=frames;
            if (refillKind_==1) refillFrames_.fetch_add(frames,std::memory_order_relaxed);
        }
        prefillPublished_.store(target,std::memory_order_relaxed);
        std::fill(samples+2*count,samples+2*frames,0.0f);
        tail_.store(tail,std::memory_order_release);
    }
    // Where audio resumes: the adaptive floor plus one USB batch burst, but
    // never less than PrefillMs. With the Core Audio timeline this is a lag;
    // without it, a ring level that must also cover HAL's largest write.
    unsigned refillTarget(bool timeline=true) const {
        const double in=inputRate_.load(std::memory_order_relaxed);
        unsigned frames=(unsigned)lround((floor_.value+.008)*in)+(timeline ? 0 : maxWriteSeen_.load(std::memory_order_relaxed));
        frames=std::max(frames,prefillSetting_);
        return std::min(frames,limit_.load(std::memory_order_relaxed)/2);
    }
public:
    // Core Audio timeline, from Device::GetZeroTimeStampImpl. Single writer.
    void publishAnchor(uint64_t host,double sample,double ticksPerFrame) const {
        const uint32_t seq=anchorSeq_.load(std::memory_order_relaxed);
        anchorSeq_.store(seq+1,std::memory_order_relaxed);
        std::atomic_thread_fence(std::memory_order_release);
        anchorHost_.store(host,std::memory_order_relaxed);
        anchorSample_.store(sample,std::memory_order_relaxed);
        anchorTicks_.store(ticksPerFrame,std::memory_order_relaxed);
        anchorSeq_.store(seq+2,std::memory_order_release);
    }
    bool timelineNow(uint64_t host,double &sample) const {
        for (int attempt=0;attempt<4;++attempt) {
            const uint32_t seq=anchorSeq_.load(std::memory_order_acquire);
            if (seq&1) continue;
            const uint64_t anchor=anchorHost_.load(std::memory_order_relaxed);
            const double base=anchorSample_.load(std::memory_order_relaxed);
            const double ticks=anchorTicks_.load(std::memory_order_relaxed);
            std::atomic_thread_fence(std::memory_order_acquire);
            if (anchorSeq_.load(std::memory_order_relaxed)!=seq) continue;
            if (ticks<=0) return false;
            sample=base+(double(host)-double(anchor))/ticks;
            return true;
        }
        return false;
    }
    void setHostClock(uint64_t (*clock)()) { hostNow_=clock; }
    // Tests: start from a drift as if it had been saved by an earlier process.
    void seedClock(double drift) { clock_.seed(drift); clockSeeded_=true; }
    void setTimeouts(std::chrono::milliseconds start,std::chrono::milliseconds stop) { startTimeout_=start; stopTimeout_=stop; }
    void setStartRetry(std::chrono::milliseconds window) { startRetry_=window; }
private:
    // Ring index of the next frame to write and its HAL sample time.
    void publishWriteHead(unsigned head,double sample) {
        const uint32_t seq=headSeq_.load(std::memory_order_relaxed);
        headSeq_.store(seq+1,std::memory_order_relaxed);
        std::atomic_thread_fence(std::memory_order_release);
        headIndex_.store(head,std::memory_order_relaxed);
        headSample_.store(sample,std::memory_order_relaxed);
        headSeq_.store(seq+2,std::memory_order_release);
    }
    bool writeHead(unsigned &head,double &sample) const {
        for (int attempt=0;attempt<4;++attempt) {
            const uint32_t seq=headSeq_.load(std::memory_order_acquire);
            if (seq&1 || seq==0) { if (seq==0) return false; continue; }
            head=headIndex_.load(std::memory_order_relaxed);
            sample=headSample_.load(std::memory_order_relaxed);
            std::atomic_thread_fence(std::memory_order_acquire);
            if (headSeq_.load(std::memory_order_relaxed)==seq) return true;
        }
        return false;
    }
    mutable std::atomic<uint32_t> anchorSeq_{0};
    mutable std::atomic<uint64_t> anchorHost_{0};
    mutable std::atomic<double> anchorSample_{0}, anchorTicks_{0};
    std::atomic<uint32_t> headSeq_{0};
    std::atomic<unsigned> headIndex_{0};
    std::atomic<double> headSample_{0}, lagPublished_{0};
    uint64_t (*hostNow_)()=mach_absolute_time;
    std::atomic<uint32_t> stallPendingMs_{0};
    // Starting floor: room for the 20-30 ms stalls seen on busy Macs.
    static constexpr double floorBase=.020;
    // Set from HAL's threads and the presence monitor alike.
    std::atomic<double> batchMs_{8}, queueDepth_{6};
    bool floorRestored_=false;
    // Set when the USB worker lost time; lets read() skip ahead for a moment.
    std::atomic<bool> lostTime_{false};
    unsigned catchUpFrames_=0;
    static void transportEvent(void *ctx,unsigned type,int64_t a,int64_t b,int64_t c) {
        auto *self=static_cast<Output *>(ctx);
        switch (type) {
        case DSDACStatLoopGap: atomicMax(self->window_.maxLoopGap,(uint64_t)a); return;
        case DSDACStatRender: atomicMax(self->window_.maxRender,(uint64_t)a); return;
        case DSDACEventTransportLate:
            ++self->transportLate_;
            self->lostTime_.store(true,std::memory_order_relaxed);
            break;
        case DSDACEventFrameError: case DSDACEventEnqueueError: case DSDACEventControlError: ++self->transportErrors_; break;
        case DSDACEventWorkerStall:
            ++self->workerStalls_;
            self->lostTime_.store(true,std::memory_order_relaxed);
            // The reader runs on this same thread and raises the floor before
            // its next read (see read()).
            atomicMax(self->stallPendingMs_,(uint32_t)std::max<int64_t>(0,a));
            break;
        default: break;
        }
        if (DSDACEventIsFault(type)) self->window_.faults.fetch_add(1,std::memory_order_relaxed);
        self->journal_.post(type,a,b,c);
    }
    // Background thread, once a second and on demand: turn journal records
    // into log lines and keep a short per-second history for dsdac-diag.
    void publish() {
        std::lock_guard publishing(publishMutex_);
        std::vector<DiagnosticRecord> fresh;
        uint64_t lost=0;
        journalCursor_=journal_.drain(journalCursor_,lost,[&](const DiagnosticRecord &r) { fresh.push_back(r); });
        lostEvents_+=lost;
        if (lost) os_log_error(diagnosticsLog(),"DS-DAC diagnostics lost %llu events",(unsigned long long)lost);
        NSMutableArray *entries=[NSMutableArray array];
        for (const auto &r:fresh) {
            const double t=hostToUnix(r.host);
            const char *name=DSDACEventName(r.type);
            if (DSDACEventIsFault(r.type))
                os_log_error(diagnosticsLog(),"DS-DAC event %{public}s a=%lld b=%lld c=%lld",name,r.a,r.b,r.c);
            else
                os_log(diagnosticsLog(),"DS-DAC event %{public}s a=%lld b=%lld c=%lld",name,r.a,r.b,r.c);
            // Index: the journal's sequence number. Times of events posted
            // together can be equal; readers tell records apart by Index.
            [entries addObject:@{@"Index":@(r.index),@"Time":@(t),@"Type":@(r.type),@"Name":@(name),
                                 @"A":@(r.a),@"B":@(r.b),@"C":@(r.c)}];
        }
        const auto w=window_.take();
        const double now=[NSDate date].timeIntervalSince1970;
        const double elapsed=lastPublish_ ? now-lastPublish_ : 1;
        lastPublish_=now;
        NSDictionary *second=nil;
        if (active_ || w.writes || w.reads) {
            const double in=std::max(1u,inputRate_.load());
            auto ms=[&](int64_t frames) { return frames*1000.0/in; };
            second=@{@"Index":@(++historyIndex_),@"Time":@(now),@"Seconds":@(elapsed),@"Writes":@(w.writes),@"WriteFrames":@(w.writeFrames),
                @"MaxWrite":@(w.maxWrite),@"MinWrite":@(w.writes ? w.minWrite : 0),
                @"MaxWriteGapMs":@(ticksToMs(w.maxWriteGap)),@"MaxLevelMs":@(ms(w.maxLevel)),
                @"Reads":@(w.reads),@"ReadFrames":@(w.readFrames),
                @"MinLevelMs":@(w.minLevel==std::numeric_limits<int64_t>::max() ? -1 : ms(w.minLevel)),
                @"MaxReadGapMs":@(ticksToMs(w.maxReadGap)),@"MaxLoopGapMs":@(ticksToMs(w.maxLoopGap)),
                @"MaxRenderMs":@(ticksToMs(w.maxRender)),@"Faults":@(w.faults),
                @"FloorMs":@(floorMicros_.load()/1000.0),@"ClockPPM":@((clockRate()-1)*1e6),
                @"Recoveries":@(bufferRecoveries_.load()),
                @"MinLagMs":@(w.minLag==std::numeric_limits<int64_t>::max() ? -1 : ms(w.minLag)),
                @"MaxLagMs":@(w.maxLag==std::numeric_limits<int64_t>::min() ? -1 : ms(w.maxLag)),
                @"MinWriteLeadMs":@(w.minLead==std::numeric_limits<int64_t>::max() ? 0 : ms(w.minLead)),
                @"TimelineValid":@(w.minLead!=std::numeric_limits<int64_t>::max())};
            // One line every ten seconds, and every second that had a fault.
            if (w.faults || ++quietSeconds_>=10) {
                quietSeconds_=0;
                os_log(diagnosticsLog(),"DS-DAC stats lag=%.2f-%.2f ms lead=%.2f ms writes=%u frames=%u chunk=%u-%u write-gap=%.2f ms level=%.2f-%.2f ms read-gap=%.2f ms loop-gap=%.2f ms render=%.3f ms faults=%u floor=%.1f ms clock=%.1f ppm recoveries=%llu",
                       w.minLag==std::numeric_limits<int64_t>::max() ? -1 : ms(w.minLag),
                       w.maxLag==std::numeric_limits<int64_t>::min() ? -1 : ms(w.maxLag),
                       w.minLead==std::numeric_limits<int64_t>::max() ? 0 : ms(w.minLead),
                       w.writes,w.writeFrames,w.writes ? w.minWrite : 0,w.maxWrite,ticksToMs(w.maxWriteGap),
                       w.minLevel==std::numeric_limits<int64_t>::max() ? -1 : ms(w.minLevel),ms(w.maxLevel),
                       ticksToMs(w.maxReadGap),ticksToMs(w.maxLoopGap),ticksToMs(w.maxRender),w.faults,
                       floorMicros_.load()/1000.0,(clockRate()-1)*1e6,(unsigned long long)bufferRecoveries_.load());
            }
        }
        std::lock_guard guard(historyMutex_);
        for (NSDictionary *e in entries) {
            events_.push_back(e);
            if (events_.size()>1000) events_.pop_front();
        }
        if (second) {
            history_.push_back(second);
            if (history_.size()>900) history_.pop_front();
        }
    }
    struct ClientRecord { pid_t pid=0; NSString *bundle=nil; };
    DiagnosticJournal journal_;
    DiagnosticWindow window_;
    std::mutex publishMutex_, historyMutex_, publisherMutex_;
    std::condition_variable publisherWake_;
    std::thread publisher_;
    bool publisherStop_=false;
    uint64_t journalCursor_=0, historyIndex_=0;
    // Read by copyDiagnostics on HAL threads without the publish lock.
    std::atomic<uint64_t> lostEvents_{0};
    unsigned quietSeconds_=0;
    double lastPublish_=0;
    std::deque<NSDictionary *> events_, history_;
    std::map<UInt32,ClientRecord> clients_;
    std::set<UInt32> ioClients_;
    NSString *version_=@"unknown";
    NSDictionary *sessionSettings_=nil;
    std::atomic<double> sessionStart_{0};
    AdaptiveFloor floor_;
    bool clockSeeded_=false;
    bool startFailed_=false;   // guarded by mutex_
    std::atomic<int64_t> floorMicros_{8000};
    std::atomic<unsigned> maxWriteSeen_{512}, prefillPublished_{0};
    unsigned prefillSetting_=0, fadeIn_=0, fadeLength_=192, refillKind_=0;
    uint64_t refillWait_=0, lastWrite_=0, lastRead_=0;
    double nextSample_=-1;
    std::atomic<uint64_t> refillFrames_{0}, restartDiscarded_{0}, halGapFrames_{0}, halOverlapFrames_{0}, halResyncs_{0};
    std::atomic<uint64_t> transportLate_{0}, transportErrors_{0}, workerStalls_{0}, reconnects_{0};
    std::shared_ptr<aspl::Storage> storage_;
    std::mutex storeMutex_;
    NSDictionary *storedSettings_=nil;
    double storedFloor_=NAN, storedDrift_=NAN;
    // Set by the first load from storage. Before it, the panel's changes are
    // kept in pendingChanges_ for the load to lay over the stored settings.
    bool loaded_=false;
    NSDictionary *pendingChanges_=nil;
    // The running stream started from the stored learned values. One that
    // started without them (the load came too late) learned from scratch,
    // and must not replace what earlier streams learned.
    bool learnedFromStore_=false;
    std::atomic<bool> storeLoaded_{false};
    dispatch_group_t storeLoading_=[]{ dispatch_group_t g=dispatch_group_create(); dispatch_group_enter(g); return g; }();
    dispatch_queue_t storeQueue_=dispatch_queue_create("local.dsdac100.storage",DISPATCH_QUEUE_SERIAL);
    NSArray<NSDictionary *> *schema_;
    NSDictionary *initial_;
    DriverDSP dsp_{};
    MonitorMeter monitor_{};
    std::atomic<int64_t> monitorRequestedUntil_{0};
    std::atomic<uint64_t> monitorReading_{0},monitorDynamics_{0},monitorProgramme_{0},monitorPeaks_{0};
    // The momentary and short-term fields of monitorProgramme_ (0 reads as
    // no value); the integrated value above them stays across a restart.
    static constexpr uint64_t monitorShortWindows=(uint64_t(1)<<22)-1;
    unsigned monitorSeen_=0;   // meter thread only: lamps lit since the reset
    std::atomic<bool> resetLoudnessRequested_{false};
    bool monitoring_=false;
    static constexpr unsigned meterCapacity=32768;
    std::array<float,meterCapacity*2> meterRing_{};
    std::atomic<unsigned> meterHead_{0},meterTail_{0},meterRate_{0};
    std::atomic<bool> meterWanted_{false},meterResetRequested_{true},meterFullReset_{false},meterStop_{false};
    std::thread meterThread_;
    float *srcKernel_=nullptr;
    unsigned srcIndex_=0,srcTaps_=0,prefill_=0;
    std::atomic<unsigned> limit_{capacity};   // set on start, read by diagnostics
    SRCHistory srcHistory_;
    int srcAnchor_=0;
    double fraction_=0,step_=1;
    bool reconnect_=true,prefilling_=false;
    std::atomic<unsigned> inputRate_{0},outputRate_{0};
    std::atomic<uint64_t> clips_{0}, inputGaps_{0};
    InputWatch inputWatch_;   // HAL's IO thread only
    std::atomic<double> peak_{0}, truePeak_{0};
    std::atomic<bool> truePeakEnabled_{false};
    std::weak_ptr<aspl::Device> device_;
    std::string firmware_;
    bool (*isPresent_)();
    std::thread worker_, stuck_;
    std::mutex mutex_;
    std::condition_variable readyChanged_;
    int ready_=0;
    std::atomic<bool> active_{false}, workerDone_{true};
    // Start covers a firmware boot if the presence monitor has not done it.
    std::chrono::milliseconds startTimeout_{15000}, stopTimeout_{2000}, startRetry_{3000};
    std::array<float,capacity*2> ring_{};
    DriverClock clock_;
    std::atomic<double> clockRate_{1};
    std::atomic<uint64_t> bufferRecoveries_{0};
    std::atomic<uint64_t> overrunFrames_{0};
    std::atomic<uint64_t> underrunFrames_{0};
    std::atomic<unsigned> head_{0},tail_{0};
};

class Device final : public aspl::Device {
public:
    using aspl::Device::Device;
    UInt32 GetTransportType() const override { return kAudioDeviceTransportTypeUSB; }
    std::vector<AudioValueRange> GetAvailableSampleRates() const override {
        std::vector<AudioValueRange> result;
        for (double rate:sampleRates) result.push_back({rate,rate});
        return result;
    }
protected:
    OSStatus StopIOImpl(UInt32 client,UInt32 startCount) override {
        OSStatus status=aspl::Device::StopIOImpl(client,startCount);
        if (auto *output=dynamic_cast<Output *>(GetControlHandler())) output->noteIO(client,false);
        return status;
    }
    OSStatus SetNominalSampleRateImpl(Float64 rate) override {
        const Float64 old=GetNominalSampleRate();
        OSStatus status=aspl::Device::SetNominalSampleRateImpl(rate);
        if (auto *output=dynamic_cast<Output *>(GetControlHandler()); output && !status) output->noteRate(old,rate);
        return status;
    }
    OSStatus StartIOImpl(UInt32 client,UInt32 startCount) override {
        OSStatus status=aspl::Device::StartIOImpl(client,startCount);
        // A client counts as running only once its start succeeded: libASPL
        // sends no StopIO for a failed start.
        if (auto *output=dynamic_cast<Output *>(GetControlHandler())) {
            if (status) output->noteIOFailed(client,status); else output->noteIO(client,true);
        }
        if (!status && startCount==0) {
            mach_timebase_info_data_t timebase{};
            mach_timebase_info(&timebase);
            ticksPerSecond_=1e9*timebase.denom/timebase.numer;
            stampHost_=mach_absolute_time();
            stampSample_=0;
            periodTicks_=nominalPeriodTicks();
            publishAnchor();
        }
        return status;
    }
    OSStatus GetZeroTimeStampImpl(UInt32 client,Float64 *sample,UInt64 *host,UInt64 *seed) override {
        if (periodTicks_<=0 || !GetIsRunning())
            return aspl::Device::GetZeroTimeStampImpl(client,sample,host,seed);

        const UInt64 now=mach_absolute_time();
        const UInt64 periods=now>=stampHost_ ? UInt64((now-stampHost_)/periodTicks_) : 0;
        if (periods) {
            // Advance with the old slope before applying the new one. The clock
            // correction must never retime a timestamp already handed to HAL.
            stampHost_+=UInt64(periods*periodTicks_+.5);
            stampSample_+=double(periods)*GetZeroTimeStampPeriod();
            const auto *output=static_cast<const Output *>(GetControlHandler());
            periodTicks_=nominalPeriodTicks()/output->clockRate();
            publishAnchor();
        }
        *sample=stampSample_;
        *host=stampHost_;
        *seed=1;
        return noErr;
    }
private:
    void publishAnchor() {
        if (auto *output=dynamic_cast<Output *>(GetControlHandler()))
            output->publishAnchor(stampHost_,stampSample_,periodTicks_/GetZeroTimeStampPeriod());
    }
    double nominalPeriodTicks() const {
        return ticksPerSecond_*GetZeroTimeStampPeriod()/GetNominalSampleRate();
    }
    UInt64 stampHost_=0;
    double stampSample_=0,ticksPerSecond_=0,periodTicks_=0;

};

class Stream final : public aspl::Stream {
public:
    Stream(std::shared_ptr<aspl::Context> c,std::shared_ptr<Device> d,aspl::StreamParameters p)
        : aspl::Stream(c,d,p),device_(d),format_(p.Format) {}
    AudioStreamBasicDescription GetPhysicalFormat() const override {
        auto fmt=format_;
        if (auto d=device_.lock()) fmt.mSampleRate=d->GetNominalSampleRate();
        return fmt;
    }
    AudioStreamBasicDescription GetVirtualFormat() const override { return GetPhysicalFormat(); }
    std::vector<AudioStreamRangedDescription> GetAvailablePhysicalFormats() const override {
        std::vector<AudioStreamRangedDescription> result;
        auto fmt=format_;
        for (double rate:sampleRates) { fmt.mSampleRate=rate; result.push_back({fmt,{rate,rate}}); }
        return result;
    }
    std::vector<AudioStreamRangedDescription> GetAvailableVirtualFormats() const override {
        return GetAvailablePhysicalFormats();
    }
protected:
    OSStatus SetPhysicalFormatImpl(const AudioStreamBasicDescription& fmt) override {
        if (auto d=device_.lock()) {
            if (fmt.mSampleRate==d->GetNominalSampleRate()) return noErr;
            return d->SetNominalSampleRateAsync(fmt.mSampleRate);
        }
        return kAudioHardwareBadDeviceError;
    }
    OSStatus SetVirtualFormatImpl(const AudioStreamBasicDescription& fmt) override {
        return SetPhysicalFormatImpl(fmt);
    }
private:
    std::weak_ptr<Device> device_;
    AudioStreamBasicDescription format_;
};

bool present() {
    NSDictionary *match=@{@"IOProviderClass":@"IOUSBHostDevice",@"idVendor":@2372,@"idProduct":@519};
    io_service_t s=IOServiceGetMatchingService(0,(__bridge_retained CFDictionaryRef)match);
    if (s) IOObjectRelease(s);
    return s!=0;
}
class Monitor final : public aspl::DriverRequestHandler {
public:
    Monitor(std::shared_ptr<aspl::Plugin> plugin,std::shared_ptr<Device> device,std::string firmware)
        : plugin_(std::move(plugin)),device_(std::move(device)),firmware_(std::move(firmware)) {}
    ~Monitor() override { stop_=true; if (worker_.joinable()) worker_.join(); }
    OSStatus OnInitialize() override {
        if (worker_.joinable()) return noErr;
        worker_=std::thread([this]{
            // Read the stored values here, off every HAL call (see loadStorage).
            if (auto *output=dynamic_cast<Output *>(device_->GetControlHandler())) output->loadStorage();
            bool listed=false;
            unsigned misses=0;
            while (!stop_) @autoreleasepool {
                if (present()) {
                    misses=0;
                    if (!listed) {
                        // Load the firmware now, while nothing waits on it.
                        // Otherwise the first stream after connecting would
                        // spend several seconds booting inside StartIO.
                        if (!firmware_.empty()) {
                            const int boot=bootDAC(firmware_.c_str());
                            os_log(OS_LOG_DEFAULT,"DS-DAC connected: boot %{public}s",boot ? "failed" : "ready");
                        }
                        plugin_->AddDevice(device_);
                        if (auto *output=dynamic_cast<Output *>(device_->GetControlHandler()))
                            output->reportLatency(device_->GetNominalSampleRate());
                        listed=true;
                    }
                } else if (listed && ++misses>=6) {
                    plugin_->RemoveDevice(device_);
                    listed=false;
                }
                std::this_thread::sleep_for(std::chrono::milliseconds(500));
            }
        });
        return noErr;
    }
private:
    std::shared_ptr<aspl::Plugin> plugin_;
    std::shared_ptr<Device> device_;
    std::string firmware_;
    std::thread worker_;
    std::atomic<bool> stop_{false};
};

std::shared_ptr<aspl::Driver> createDriver() {
    // libASPL traces every property call to the unified log by default. Meter
    // polling would then log hundreds of lines per second from the audio process.
    auto context=std::make_shared<aspl::Context>(std::make_shared<aspl::Tracer>(aspl::Tracer::Mode::Noop));
    aspl::DeviceParameters p;
    p.Name="DS-DAC-100";
    p.Manufacturer="Independent DS-DAC driver";
    p.DeviceUID="local.dsdac100.output";
    p.ModelUID="local.dsdac100";
    p.SampleRate=48000;
    p.ChannelCount=2;
    p.EnableMixing=true;
    p.ClockIsStable=false;
    auto device=std::make_shared<Device>(context,p);
    aspl::StreamParameters sp;
    sp.Direction=aspl::Direction::Output;
    sp.Format={48000,kAudioFormatLinearPCM,kAudioFormatFlagsNativeFloatPacked,8,1,8,2,32,0};
    device->AddStreamAsync(std::make_shared<Stream>(context,device,sp));
    NSBundle *bundle=[NSBundle bundleWithIdentifier:@"local.dsdac100.driver"];
    NSString *path=[bundle pathForResource:@"KORGUA" ofType:nil];
    auto handler=std::make_shared<Output>(device,path ? path.fileSystemRepresentation : "");
    device->SetControlHandler(handler);
    device->SetIOHandler(handler);
    auto plugin=std::make_shared<aspl::Plugin>(context);
    auto driver=std::make_shared<aspl::Driver>(context,plugin);
    handler->configure(driver->GetStorage(),bundle);
    auto settingsGetter=[handler]() -> CFPropertyListRef { return handler->copySettings(); };
    auto settingsSetter=[handler](CFPropertyListRef settings) { handler->setSettings(settings); };
    auto diagnostics=[handler]() -> CFPropertyListRef { return handler->copyDiagnostics(false); };
    auto detail=[handler]() -> CFPropertyListRef { return handler->copyDiagnostics(true); };
    plugin->RegisterCustomProperty(DSDACSettingsProperty,std::function<CFPropertyListRef()>(settingsGetter),
        std::function<void(CFPropertyListRef)>(settingsSetter));
    plugin->RegisterCustomProperty(DSDACDiagnosticsProperty,diagnostics);
    plugin->RegisterCustomProperty(DSDACDiagnosticsDetailProperty,detail);
    plugin->RegisterCustomProperty(DSDACMonitorProperty,
        std::function<CFPropertyListRef()>([handler] { return handler->copyMeter(); }),
        std::function<void(CFPropertyListRef)>([handler](CFPropertyListRef value) {
            if (value && CFEqual(value,kCFBooleanTrue)) handler->requestLoudnessReset();
        }));
    driver->SetDriverHandler(std::make_shared<Monitor>(plugin,device,path ? path.fileSystemRepresentation : ""));
    return driver;
}
}

extern "C" void *DSDACFactory(CFAllocatorRef,CFUUIDRef type) {
    if (!CFEqual(type,kAudioServerPlugInTypeUUID)) return nullptr;
    static auto driver=createDriver();
    return driver->GetReference();
}
