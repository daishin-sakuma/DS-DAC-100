#pragma once
// The HAL objects: the DS-DAC-100 output device and its stream. The device
// hands Core Audio zero timestamps on a clock steered by the ring reader
// (Output::clockRate), so HAL's timeline follows the DAC's; the same line
// is published to the ring (HALTimeline) so the reader can measure its lag.
//
// Part of the driver's single translation unit (driver.mm): internal linkage.
#include "driver-output.h"
#include "driver-stream-config.h"
#include <aspl/Device.hpp>
#include <aspl/Stream.hpp>
#include <mach/mach_time.h>
#include <vector>

namespace {
class Device final : public aspl::Device {
public:
    using aspl::Device::Device;
    UInt32 GetTransportType() const override { return kAudioDeviceTransportTypeUSB; }
    std::vector<AudioValueRange> GetAvailableSampleRates() const override {
        std::vector<AudioValueRange> result;
        for (double rate:deviceSampleRates) result.push_back({rate,rate});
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
        // The first client: the timeline starts now at sample 0.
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
    // The last zero timestamp, and the host ticks per period now.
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
        for (double rate:deviceSampleRates) { fmt.mSampleRate=rate; result.push_back({fmt,{rate,rate}}); }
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
}
