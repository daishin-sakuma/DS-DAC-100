#pragma once
// The presence monitor: the driver's own thread, started when Core Audio
// initialises the driver. It reads the stored settings and learned values
// once (off every HAL call, see driver-store.h), then polls for the DAC:
// one that appears is booted and listed with Core Audio, one gone for 3 s
// is removed.
//
// Part of the driver's single translation unit (driver.mm): internal linkage.
#include "driver-device.h"
#include "driver-output.h"
#include "driver-transport.h"
#include "playback.h"
#include <aspl/Driver.hpp>
#include <atomic>
#include <chrono>
#include <os/log.h>
#include <thread>

namespace {
class PresenceMonitor final : public aspl::DriverRequestHandler {
public:
    PresenceMonitor(std::shared_ptr<aspl::Plugin> plugin,std::shared_ptr<Device> device,std::string firmware)
        : plugin_(std::move(plugin)),device_(std::move(device)),firmware_(std::move(firmware)) {}
    ~PresenceMonitor() override { stop_=true; if (thread_.joinable()) thread_.join(); }
    OSStatus OnInitialize() override {
        if (thread_.joinable()) return noErr;
        thread_=std::thread([this]{
            if (auto *output=dynamic_cast<Output *>(device_->GetControlHandler())) output->loadStorage();
            bool listed=false;
            unsigned misses=0;
            while (!stop_) @autoreleasepool {
                if (present()) {
                    misses=0;
                    if (!listed) {
                        appeared();
                        listed=true;
                    }
                } else if (listed && ++misses>=missesBeforeRemoval) {
                    plugin_->RemoveDevice(device_);
                    listed=false;
                }
                std::this_thread::sleep_for(pollInterval);
            }
        });
        return noErr;
    }
private:
    static constexpr auto pollInterval=std::chrono::milliseconds(500);
    static constexpr unsigned missesBeforeRemoval=6;   // 3 s

    void appeared() {
        // Load the firmware now, while nothing waits on it. Otherwise the
        // first stream after connecting would spend several seconds booting
        // inside StartIO.
        if (!firmware_.empty()) {
            const int boot=bootDAC(firmware_.c_str());
            os_log(OS_LOG_DEFAULT,"DS-DAC connected: boot %{public}s",boot ? "failed" : "ready");
        }
        plugin_->AddDevice(device_);
        if (auto *output=dynamic_cast<Output *>(device_->GetControlHandler()))
            output->reportLatency(device_->GetNominalSampleRate());
    }

    std::shared_ptr<aspl::Plugin> plugin_;
    std::shared_ptr<Device> device_;
    std::string firmware_;
    std::thread thread_;
    std::atomic<bool> stop_{false};
};
}
