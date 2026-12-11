#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#include <os/log.h>
#include <aspl/Driver.hpp>
#include "playback.h"
#include <array>
#include <atomic>
#include <condition_variable>
#include <thread>

namespace {
constexpr unsigned sampleRates[]={44100,48000,88200,96000,176400,192000};
constexpr unsigned capacity=65536;

bool present();

class Output final : public aspl::ControlRequestHandler, public aspl::IORequestHandler {
public:
    Output(std::shared_ptr<aspl::Device> device,std::string firmware,bool (*isPresent)()=present)
        : device_(device), firmware_(std::move(firmware)),isPresent_(isPresent) {}
    ~Output() override { OnStopIO(); }
    OSStatus OnStartIO() override {
        OnStopIO();
        auto device=device_.lock();
        if (!device) return kAudioHardwareBadDeviceError;
        const unsigned rate=device->GetNominalSampleRate();
        head_=tail_=0;
        ready_=0;
        overrunFrames_=underrunFrames_=0;
        active_=true;
        worker_=std::thread([this,rate] {
            while (playDAC(firmware_.c_str(),rate,render,running,started,this) && active_) {
                {
                    std::lock_guard guard(mutex_);
                    if (ready_<=0) break;
                }
                do {
                    std::unique_lock lock(mutex_);
                    readyChanged_.wait_for(lock,std::chrono::milliseconds(250),[this]{return !active_;});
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
            os_log(OS_LOG_DEFAULT,"DS-DAC ring: discarded=%llu silence=%llu frames",
                   (unsigned long long)overrunFrames_.load(),(unsigned long long)underrunFrames_);
        }
    }
    void OnWriteMixedOutput(const std::shared_ptr<aspl::Stream>&,Float64,Float64,
                            const void *data,UInt32 bytes) override {
        if (!active_) return;
        unsigned head=head_.load(std::memory_order_relaxed);
        unsigned count=std::min<unsigned>(bytes/8,capacity-(head-tail_.load(std::memory_order_acquire)));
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
            if (ok) self->tail_.store(self->head_.load(std::memory_order_acquire),std::memory_order_release);
            return;
        }
        self->ready_=ok ? 1 : -1;
        self->readyChanged_.notify_one();
    }
    static void render(void *ctx,float *samples,unsigned frames) {
        auto *self=static_cast<Output *>(ctx);
        unsigned tail=self->tail_.load(std::memory_order_relaxed);
        unsigned count=std::min(frames,self->head_.load(std::memory_order_acquire)-tail);
        for (unsigned i=0;i<count;++i)
            std::memcpy(samples+2*i,&self->ring_[2*((tail+i)%capacity)],2*sizeof(float));
        self->underrunFrames_+=frames-count;
        std::fill(samples+2*count,samples+2*frames,0.0f);
        self->tail_.store(tail+count,std::memory_order_release);
    }
    std::weak_ptr<aspl::Device> device_;
    std::string firmware_;
    bool (*isPresent_)();
    std::thread worker_;
    std::mutex mutex_;
    std::condition_variable readyChanged_;
    int ready_=0;
    std::atomic<bool> active_{false};
    std::array<float,capacity*2> ring_{};
    std::atomic<uint64_t> overrunFrames_{0};
    uint64_t underrunFrames_=0;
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
    driver->SetDriverHandler(std::make_shared<Monitor>(plugin,device));
    return driver;
}
}

extern "C" void *DSDACFactory(CFAllocatorRef,CFUUIDRef type) {
    if (!CFEqual(type,kAudioServerPlugInTypeUUID)) return nullptr;
    static auto driver=createDriver();
    return driver->GetReference();
}
