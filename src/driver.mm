// The DS-DAC-100 HAL plug-in: Core Audio loads it and calls DSDACFactory.
//
// The driver builds as this one translation unit; its parts are headers with
// internal linkage, so the plug-in exports DSDACFactory alone:
//
//   driver-output.h         Output: HAL's IO and control requests, owns the rest
//   driver-ring.h           the ring, its writer (HAL IO thread) and reader (USB worker)
//   driver-resampler.h      the reader's resampler
//   driver-timeline.h       HAL's timeline and the write head, lock-free
//   driver-clock.h          the clock correction and the adaptive floor
//   driver-stream-config.h  what a stream plays with, from the settings
//   driver-transport.h      the USB worker running playback.m
//   driver-meter.h          the 'dcvu' meter and its thread
//   driver-publisher.h      diagnostics: log lines, history, clients
//   driver-diagnostics.h    the journal and per-second window the real-time threads write
//   driver-store.h          settings and learned values in Core Audio's storage
//   driver-device.h         the HAL device (zero timestamps) and stream
//   driver-presence.h       the presence monitor thread
#import <Foundation/Foundation.h>
#include "driver-presence.h"
#include "driver-device.h"
#include "driver-output.h"
#include "driver-settings.h"
#include <aspl/Driver.hpp>

namespace {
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
    // The custom properties (driver-settings.h): settings, diagnostics, meter.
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
    driver->SetDriverHandler(std::make_shared<PresenceMonitor>(plugin,device,path ? path.fileSystemRepresentation : ""));
    return driver;
}
}

extern "C" void *DSDACFactory(CFAllocatorRef,CFUUIDRef type) {
    if (!CFEqual(type,kAudioServerPlugInTypeUUID)) return nullptr;
    static auto driver=createDriver();
    return driver->GetReference();
}
