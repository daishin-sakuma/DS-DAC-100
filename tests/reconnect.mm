#include "../src/driver.mm"
#include <cassert>
using namespace std::chrono_literals;
static std::atomic<bool> connected{false}, resumed{false};
static std::atomic<unsigned> probes{0}, attempts{0};
static bool meterTest=false;
static bool simulatedPresence() { ++probes; return connected; }
extern "C" int playDAC(const char *, unsigned, DACRender render, DACRunning running,
                       DACStarted started, void *context) {
    if (meterTest) {
        started(context,1);
        while (running(context)) {
            float stereo[48]={};
            render(context,stereo,24);
            std::this_thread::sleep_for(1ms);
        }
        return 0;
    }
    ++attempts;
    started(context,1);
    if (attempts==2) {
        float stereo[2]={1,1};
        render(context,stereo,1);
        assert(stereo[0]==0 && stereo[1]==0);
        resumed=true;
    }
    return 1;
}
extern "C" int playDACWithSettings(const char *firmware,unsigned rate,DACRender render,DACRunning running,
                                   DACStarted started,void *context,CFDictionaryRef) {
    return playDAC(firmware,rate,render,running,started,context);
}
template<class Predicate> static void await(Predicate predicate) {
    auto end=std::chrono::steady_clock::now()+3s;
    while (!predicate() && std::chrono::steady_clock::now()<end) std::this_thread::sleep_for(5ms);
    assert(predicate());
}
int main() { @autoreleasepool {
    auto device=std::make_shared<Device>(std::make_shared<aspl::Context>(),aspl::DeviceParameters{});
    Output output(device,"",simulatedPresence);
    assert(output.OnStartIO()==noErr);
    await([]{ return probes>=2; });
    assert(attempts==1);
    float stale[2]={0.5,0.5};
    output.OnWriteMixedOutput({},0,0,stale,sizeof stale);
    connected=true;
    await([]{return resumed.load();});
    connected=false;
    await([]{return probes>=4;});
    output.OnStopIO();
    assert(attempts==2);

    meterTest=true;
    assert(output.OnStartIO()==noErr);
    NSDictionary *initial=CFBridgingRelease(output.copyMeter());
    assert(![initial[@"Signal"] boolValue]);
    float tone[4096*2];
    for (unsigned i=0;i<4096;++i) {
        tone[2*i]=(i%2 ? -.98f : .98f);
        tone[2*i+1]=0;
    }
    output.OnWriteMixedOutput({},0,0,tone,sizeof tone);
    await([&] {
        NSDictionary *reading=CFBridgingRelease(output.copyMeter());
        return [reading[@"Signal"] boolValue] && [reading[@"SamplePeak"] unsignedIntValue]==1 &&
            [reading[@"LevelLeft"] intValue]>-10 && [reading[@"LevelRight"] intValue]<=-600;
    });
    output.OnStopIO();
    NSDictionary *stopped=CFBridgingRelease(output.copyMeter());
    assert(![stopped[@"Running"] boolValue]);
} }
