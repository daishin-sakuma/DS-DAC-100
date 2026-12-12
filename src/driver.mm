#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#include <os/log.h>
#include <mach/mach_time.h>
#include "driver-clock.h"
#include <aspl/Driver.hpp>
#include "playback.h"
#include "driver-settings.h"
#include "driver-dsp.h"
#include "monitor-meter.h"
#include "pcm24.h"
extern "C" {
#include "pcm-dsp.h"
}
#include <array>
#include <algorithm>
#include <atomic>
#include <condition_variable>
#include <chrono>
#include <thread>

namespace {
constexpr unsigned sampleRates[]={44100,48000,88200,96000,176400,192000};
constexpr unsigned capacity=65536;

bool present();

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

class Output final : public aspl::ControlRequestHandler, public aspl::IORequestHandler {
public:
    Output(std::shared_ptr<aspl::Device> device,std::string firmware,bool (*isPresent)()=present)
        : device_(device), firmware_(std::move(firmware)),isPresent_(isPresent) {}
    ~Output() override { OnStopIO(); free(srcKernel_); }
    void configure(std::shared_ptr<aspl::Storage> storage, NSBundle *bundle) {
        storage_=std::move(storage);
        schema_=DSDACSettingsSchema(bundle);
        NSURL *base=[bundle URLForResource:@"Transfer" withExtension:@"plist"];
        initial_=base ? [NSDictionary dictionaryWithContentsOfURL:base] : @{};
    }
    CFPropertyListRef copySettings() const {
        if (storage_) {
            auto [saved,ok]=storage_->ReadCustom("PlaybackSettingsV1");
            if (ok && saved) {
                NSDictionary *settings=DSDACSanitizeSettings(CFBridgingRelease(saved),schema_);
                return CFBridgingRetain(settings);
            }
        }
        return CFBridgingRetain(DSDACSanitizeSettings(initial_,schema_));
    }
    void setSettings(CFPropertyListRef plist) {
        if (!storage_ || !plist || CFGetTypeID(plist)!=CFDictionaryGetTypeID()) return;
        NSDictionary *settings=DSDACSanitizeSettings((__bridge NSDictionary *)plist,schema_);
        storage_->WriteCustom("PlaybackSettingsV1",(__bridge CFPropertyListRef)settings);
    }
    CFPropertyListRef copyDiagnostics() const {
        return CFBridgingRetain(@{@"Running":@(active_.load()),@"InputRate":@(inputRate_.load()),
          @"OutputRate":@(outputRate_.load()),@"DiscardedFrames":@(overrunFrames_.load()),
          @"SilenceFrames":@(underrunFrames_.load()),@"BufferRecoveries":@(bufferRecoveries_.load()),@"ClipCandidates":@(clips_.load()),@"Peak":@(peak_.load()),@"TruePeakEnabled":@(truePeakEnabled_.load()),@"TruePeak":@(truePeak_.load())});
    }
    CFPropertyListRef copyMeter() {
        monitorRequestedUntil_=monitorClock()+500;
        uint64_t reading=monitorReading_.load();
        uint64_t dynamics=monitorDynamics_.load(), programme=monitorProgramme_.load();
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
            @"Integrated":@(measurement(programme,22))
        });
    }
    void requestLoudnessReset() { resetLoudnessRequested_=true; monitorProgramme_=0; }
    OSStatus OnStartIO() override {
        OnStopIO();
        auto device=device_.lock();
        if (!device) return kAudioHardwareBadDeviceError;
        const unsigned inRate=device->GetNominalSampleRate();
        NSDictionary *settings=storage_ ? CFBridgingRelease(copySettings()) : nil;
        unsigned rate=inRate;
        int policy=(int)number(settings,@"RatePolicy");
        if (policy==1) rate=(unsigned)number(settings,@"OutputRate");
        if (policy==2) for (unsigned candidate:sampleRates)
            if (candidate>=inRate && candidate%inRate==0) rate=candidate;
        if (policy==3) rate=192000;
        inputRate_=inRate; outputRate_=rate;
        limit_=settings ? (unsigned)number(settings,@"RingFrames") : capacity;
        unsigned prefillMs=(unsigned)number(settings,@"PrefillMs");
        prefill_=std::min(inRate*(prefillMs ? prefillMs : 24)/1000,limit_/2);
        prefilling_=true;
        clock_.reset();
        clockRate_=1;
        reconnect_=!settings || number(settings,@"Reconnect")!=0;
        unsigned retry=settings ? (unsigned)number(settings,@"RetryMs") : 250;
        free(srcKernel_);
        srcKernel_=nullptr;
        srcIndex_=srcOrigin_=0;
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
        monitor_={};
        monitor_.rate=rate;
        monitor_.calibration=vuCalibration(rate);
        monitorReading_=monitorDynamics_=monitorProgramme_=0;
        monitoring_=false;
        clips_=0;
        peak_=0;
        truePeak_=0;
        truePeakEnabled_=dsp_.settings.truePeak;
        head_=tail_=0;
        ready_=0;
        overrunFrames_=underrunFrames_=bufferRecoveries_=0;
        active_=true;
        worker_=std::thread([this,rate,retry,settings] {
            auto play=[&] {
                return settings ? playDACWithSettings(firmware_.c_str(),rate,render,running,started,this,
                                                    (__bridge CFDictionaryRef)settings) :
                                  playDAC(firmware_.c_str(),rate,render,running,started,this);
            };
            while (play() && active_ && reconnect_) {
                resetMonitor();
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
            active_=false;
        });
        std::unique_lock lock(mutex_);
        readyChanged_.wait(lock,[this]{return ready_!=0;});
        return ready_>0 ? kAudioHardwareNoError : kAudioHardwareNotRunningError;
    }
    void OnStopIO() override {
        {
            std::lock_guard guard(mutex_);
            active_=false;
        }
        readyChanged_.notify_all();
        if (worker_.joinable()) {
            worker_.join();
            os_log(OS_LOG_DEFAULT,"DS-DAC ring: discarded=%llu silence=%llu frames recoveries=%llu clock=%{public}.1f ppm",
                   (unsigned long long)overrunFrames_.load(),(unsigned long long)underrunFrames_.load(),
                   (unsigned long long)bufferRecoveries_.load(),(clockRate()-1)*1e6);
        }
    }
    double clockRate() const { return clockRate_.load(std::memory_order_relaxed); }
    void OnWriteMixedOutput(const std::shared_ptr<aspl::Stream>&,Float64,Float64,
                            const void *data,UInt32 bytes) override {
        if (!active_) return;
        unsigned head=head_.load(std::memory_order_relaxed);
        unsigned count=std::min<unsigned>(bytes/8,limit_-(head-tail_.load(std::memory_order_acquire)));
        if (count<bytes/8) overrunFrames_.fetch_add(bytes/8-count,std::memory_order_relaxed);
        const float *samples=static_cast<const float *>(data);
        for (unsigned i=0;i<count;++i)
            std::memcpy(&ring_[2*((head+i)%capacity)],samples+2*i,2*sizeof(float));
        head_.store(head+count,std::memory_order_release);
    }
private:
    static int running(void *ctx) { return static_cast<Output *>(ctx)->active_; }
    static void started(void *ctx,int ok) {
        auto *self=static_cast<Output *>(ctx);
        std::lock_guard guard(self->mutex_);
        if (self->ready_!=0) {
            if (ok) {
                unsigned head=self->head_.load(std::memory_order_acquire);
                self->tail_.store(head,std::memory_order_release);
                self->srcIndex_=self->srcOrigin_=head;
                self->fraction_=0;
                self->prefilling_=true;
                self->clock_.pause();
            }
            return;
        }
        self->ready_=ok ? 1 : -1;
        self->readyChanged_.notify_one();
    }
    static void render(void *ctx,float *samples,unsigned frames) {
        auto *self=static_cast<Output *>(ctx);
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
    void resetMonitor() {
        unsigned rate=monitor_.rate;
        VUCalibration calibration=monitor_.calibration;
        monitor_={};
        monitor_.rate=rate;
        monitor_.calibration=calibration;
        monitorReading_=monitorDynamics_=monitorProgramme_=0;
        monitoring_=false;
    }
    void measure(const float *samples,unsigned frames) {
        if (monitorRequestedUntil_.load(std::memory_order_relaxed)<monitorClock()) {
            if (monitoring_) resetMonitor();
            return;
        }
        monitoring_=true;
        if (resetLoudnessRequested_.exchange(false)) monitorResetLoudness(&monitor_);
        // The transport renders a microframe at a time. Chunk defensively for other callers.
        MonitorReading reading{};
        while (frames) {
            float packed[64];
            unsigned count=std::min(frames,32u);
            for (unsigned i=0;i<2*count;++i) packed[i]=pcm24Sample(samples[i])/8388608.0f;
            reading=monitorMeasure(&monitor_,packed,packed+1,count,2,0,VUReferenceDBFS,true);
            frames-=count;
            samples+=2*count;
        }
        auto level=[this](unsigned channel) {
            return uint64_t(32768+std::clamp(int(lround(10*vuReading(&monitor_.meters[channel]))),-32767,32767));
        };
        auto measure=[](int value) { return uint64_t(value+1000); };
        monitorDynamics_=measure(reading.rmsTenths[0])|(measure(reading.rmsTenths[1])<<11)|
            (measure(reading.ppmTenths[0])<<22)|(measure(reading.ppmTenths[1])<<33);
        monitorProgramme_=measure(reading.momentaryTenths)|(measure(reading.shortTermTenths)<<11)|
            (measure(reading.integratedTenths)<<22);
        monitorReading_=level(0)|(level(1)<<16)|(uint64_t(reading.samplePeakMask)<<32)|
            (uint64_t(reading.peakMask)<<34)|(uint64_t(reading.clipMask)<<36)|
            (uint64_t(reading.overMask)<<38)|(uint64_t(reading.signal)<<40)|
            (uint64_t(reading.sampleLevelTenths[0]+1000)<<41)|(uint64_t(reading.sampleLevelTenths[1]+1000)<<51);
    }
    void read(float *samples,unsigned frames) {
        unsigned tail=tail_.load(std::memory_order_relaxed);
        unsigned head=head_.load(std::memory_order_acquire);
        const unsigned available=head-(srcKernel_ ? srcIndex_ : tail);
        if (prefilling_ && available>=prefill_) prefilling_=false;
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
                    if (offset<0 && srcIndex_-srcOrigin_<(unsigned)-offset) continue;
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
                fraction_-=advance;
            }
            if (srcIndex_-tail>srcTaps_) tail=srcIndex_-srcTaps_;
        }
        if (!prefilling_) {
            if (count<frames) {
                underrunFrames_.fetch_add(frames-count,std::memory_order_relaxed);
                bufferRecoveries_.fetch_add(1,std::memory_order_relaxed);
                prefilling_=true;
                clock_.pause();
            } else {
                double error=(double(available)-prefill_)/inputRate_.load(std::memory_order_relaxed);
                clockRate_.store(clock_.observe(frames,outputRate_.load(std::memory_order_relaxed),error),std::memory_order_relaxed);
            }
        }
        std::fill(samples+2*count,samples+2*frames,0.0f);
        tail_.store(tail,std::memory_order_release);
    }
    std::shared_ptr<aspl::Storage> storage_;
    NSArray<NSDictionary *> *schema_;
    NSDictionary *initial_;
    DriverDSP dsp_{};
    MonitorMeter monitor_{};
    std::atomic<int64_t> monitorRequestedUntil_{0};
    std::atomic<uint64_t> monitorReading_{0},monitorDynamics_{0},monitorProgramme_{0};
    std::atomic<bool> resetLoudnessRequested_{false};
    bool monitoring_=false;
    float *srcKernel_=nullptr;
    unsigned srcIndex_=0,srcOrigin_=0,srcTaps_=0,limit_=capacity,prefill_=0;
    int srcAnchor_=0;
    double fraction_=0,step_=1;
    bool reconnect_=true,prefilling_=false;
    std::atomic<unsigned> inputRate_{0},outputRate_{0};
    std::atomic<uint64_t> clips_{0};
    std::atomic<double> peak_{0}, truePeak_{0};
    std::atomic<bool> truePeakEnabled_{false};
    std::weak_ptr<aspl::Device> device_;
    std::string firmware_;
    bool (*isPresent_)();
    std::thread worker_;
    std::mutex mutex_;
    std::condition_variable readyChanged_;
    int ready_=0;
    std::atomic<bool> active_{false};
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
    OSStatus StartIOImpl(UInt32 client,UInt32 startCount) override {
        OSStatus status=aspl::Device::StartIOImpl(client,startCount);
        if (!status && startCount==0) {
            mach_timebase_info_data_t timebase{};
            mach_timebase_info(&timebase);
            ticksPerSecond_=1e9*timebase.denom/timebase.numer;
            stampHost_=mach_absolute_time();
            stampSample_=0;
            periodTicks_=nominalPeriodTicks();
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
        }
        *sample=stampSample_;
        *host=stampHost_;
        *seed=1;
        return noErr;
    }
private:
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
    Monitor(std::shared_ptr<aspl::Plugin> plugin,std::shared_ptr<Device> device)
        : plugin_(std::move(plugin)),device_(std::move(device)) {}
    ~Monitor() override { stop_=true; if (worker_.joinable()) worker_.join(); }
    OSStatus OnInitialize() override {
        if (worker_.joinable()) return noErr;
        worker_=std::thread([this]{
            bool listed=false;
            unsigned misses=0;
            while (!stop_) @autoreleasepool {
                if (present()) {
                    misses=0;
                    if (!listed) { plugin_->AddDevice(device_); listed=true; }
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
    std::thread worker_;
    std::atomic<bool> stop_{false};
};

std::shared_ptr<aspl::Driver> createDriver() {
    auto context=std::make_shared<aspl::Context>();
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
    auto diagnostics=[handler]() -> CFPropertyListRef { return handler->copyDiagnostics(); };
    plugin->RegisterCustomProperty(DSDACSettingsProperty,std::function<CFPropertyListRef()>(settingsGetter),
        std::function<void(CFPropertyListRef)>(settingsSetter));
    plugin->RegisterCustomProperty(DSDACDiagnosticsProperty,diagnostics);
    plugin->RegisterCustomProperty(DSDACMonitorProperty,
        std::function<CFPropertyListRef()>([handler] { return handler->copyMeter(); }),
        std::function<void(CFPropertyListRef)>([handler](CFPropertyListRef value) {
            if (value && CFEqual(value,kCFBooleanTrue)) handler->requestLoudnessReset();
        }));
    driver->SetDriverHandler(std::make_shared<Monitor>(plugin,device));
    return driver;
}
}

extern "C" void *DSDACFactory(CFAllocatorRef,CFUUIDRef type) {
    if (!CFEqual(type,kAudioServerPlugInTypeUUID)) return nullptr;
    static auto driver=createDriver();
    return driver->GetReference();
}
