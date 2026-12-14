#include "../src/driver.mm"
#include <cassert>
using namespace std::chrono_literals;
static std::atomic<bool> connected{false}, resumed{false};
static std::atomic<unsigned> probes{0}, attempts{0};
static bool meterTest=false, manualTest=false;
static std::atomic<bool> hangTest{false}, hangRelease{false};
static DACRender manualRender;
static void *manualContext;
static bool simulatedPresence() { ++probes; return connected; }
extern "C" int playDAC(const char *, unsigned, DACRender render, DACRunning running,
                       DACStarted started, void *context) {
    if (hangTest) {
        // A DAC that never answers: no start report, and the call does not
        // return until released, whatever running() says.
        while (!hangRelease) std::this_thread::sleep_for(1ms);
        return 1;
    }
    if (manualTest) {
        manualRender=render;
        manualContext=context;
        started(context,1);
        while (running(context)) std::this_thread::sleep_for(1ms);
        return 0;
    }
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
extern "C" void dacSetEventHandler(DACEventHandler,void *) {}
extern "C" int bootDAC(const char *) { return 0; }
static uint64_t fakeTicks=0;
static bool timelineTest=true;
static uint64_t fakeClock() { return fakeTicks; }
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
    meterTest=false;

    // Ring timing, fault recording and the diagnostics property.
    manualTest=true;
    assert(output.OnStartIO()==noErr);
    std::vector<float> block(2*4096,.5f), out(2*4096);
    auto names=[&] {
        NSDictionary *d=CFBridgingRelease(output.copyDiagnostics());
        NSMutableSet *set=[NSMutableSet set];
        for (NSDictionary *e in d[@"Events"]) [set addObject:e[@"Name"]];
        return std::make_pair(d,set);
    };
    output.OnWriteMixedOutput({},0,0,block.data(),2048*8);
    manualRender(manualContext,out.data(),24);
    assert(out[0]>0 && out[0]<.5f);                 // fade-in after the initial fill
    output.OnWriteMixedOutput({},0,2048,block.data(),512*8);
    output.OnWriteMixedOutput({},0,2048+512+100,block.data(),512*8);   // HAL skipped 100 frames
    output.OnWriteMixedOutput({},0,3172-50,block.data(),512*8);         // HAL repeated 50 frames
    output.OnWriteMixedOutput({},0,3634+100000,block.data(),512*8);     // re-anchored timeline
    auto [mid,midNames]=names();
    assert([mid[@"HALGapFrames"] intValue]==100 && [mid[@"HALOverlapFrames"] intValue]==50);
    assert([mid[@"HALResyncs"] intValue]==1 && [mid[@"BufferRecoveries"] intValue]==0);
    assert([midNames containsObject:@"hal-gap"] && [midNames containsObject:@"hal-overlap"] &&
           [midNames containsObject:@"hal-resync"] && [midNames containsObject:@"initial-fill"] &&
           [midNames containsObject:@"session-start"]);
    for (int i=0;i<400;++i) manualRender(manualContext,out.data(),24);  // drain past empty
    auto [after,afterNames]=names();
    assert([after[@"BufferRecoveries"] intValue]==1);
    assert([after[@"FloorMs"] doubleValue]>8.5);   // floor raised after the underrun
    assert([afterNames containsObject:@"underrun"] && [afterNames containsObject:@"floor-changed"]);
    assert([after[@"History"] count]>=1 && [after[@"DiagnosticsVersion"] intValue]==2);
    unsigned writes=0, reads=0;
    for (NSDictionary *second in after[@"History"]) {
        assert(second[@"MinLevelMs"] && second[@"MaxWriteGapMs"] && second[@"MaxLoopGapMs"]);
        writes+=[second[@"Writes"] unsignedIntValue];
        reads+=[second[@"Reads"] unsignedIntValue];
    }
    assert(writes>=5 && reads>=401);  // history also holds the earlier sessions
    output.OnStopIO();

    // A client with a small IO buffer joins and leaves. HAL then delivers
    // each sample later or earlier, so the ring level jumps by the change in
    // buffer size, but samples still arrive before their time. Reading
    // against the HAL timeline must ride through without running dry.
    output.setHostClock(fakeClock);
    assert(output.OnStartIO()==noErr);
    // HAL's clock follows the driver's rate correction, as it does through
    // the zero timestamps. The reader runs on the DAC clock (host ticks).
    double halTime=0, nextSample=0;
    unsigned readClock=0, settledRecoveries=0;
    std::vector<float> chunk(2*4096,.25f), sink(2*64);
    const unsigned batch=352, microframe=22;  // 8 ms at 44.1 kHz in 16 reads
    const uint64_t settle=44100ull*40, end=44100ull*70;
    for (fakeTicks=0;fakeTicks<end;++fakeTicks) {
        const double ratio=output.clockRate();
        halTime+=ratio;
        if (timelineTest) output.publishAnchor(fakeTicks,halTime,1/ratio);
        // Steady 4096-frame cycles, then a small-buffer client every 3 s.
        const unsigned cycle=fakeTicks<settle || (fakeTicks-settle)/(44100*3)%2 ? 4096 : 512;
        while (nextSample<=halTime+cycle) {   // one cycle ahead of HAL's now
            output.OnWriteMixedOutput({},0,nextSample,chunk.data(),cycle*8);
            nextSample+=cycle;
        }
        if (fakeTicks>=readClock) {
            for (unsigned done=0;done<batch;done+=microframe) manualRender(manualContext,sink.data(),microframe);
            readClock+=batch;
        }
        // At 65 s the USB worker loses 45 ms: it reschedules ahead, so those
        // frames are never read and the read position falls behind.
        if (fakeTicks==44100ull*65) readClock+=44100*45/1000;
        if (fakeTicks==settle) {
            NSDictionary *d=CFBridgingRelease(output.copyDiagnostics(false));
            settledRecoveries=[d[@"BufferRecoveries"] unsignedIntValue];
        }
    }
    NSDictionary *timeline=CFBridgingRelease(output.copyDiagnostics(true));
    const unsigned switchRecoveries=[timeline[@"BufferRecoveries"] unsignedIntValue]-settledRecoveries;
    std::printf("buffer-size switches: %u underruns (%s)\n",switchRecoveries,timelineTest ? "timeline" : "ring level");
    if (timelineTest) {
        assert(switchRecoveries==0 && [timeline[@"HALGapFrames"] intValue]==0);
        const double lagMs=[timeline[@"LagMs"] doubleValue];
        assert(lagMs>4 && lagMs<30);
        bool aligned=false;
        for (NSDictionary *e in timeline[@"Events"]) aligned|=[e[@"Name"] isEqual:@"align"] && [e[@"A"] intValue]>44100*30/1000;
        assert(aligned);   // the stall was skipped at once, not drained by the clock
    }
    output.OnStopIO();
    output.setHostClock(mach_absolute_time);
    manualTest=false;

    // A DAC that hangs in USB must not hold HAL's control thread: start gives
    // up after its timeout, stop sets the worker aside, and further starts are
    // refused at once until the worker returns. Then playback works again.
    output.setTimeouts(200ms,200ms);
    hangTest=true;
    auto timed=[&](auto call) {
        auto t0=std::chrono::steady_clock::now();
        auto result=call();
        return std::make_pair(result,std::chrono::steady_clock::now()-t0);
    };
    auto [first,firstTime]=timed([&]{ return output.OnStartIO(); });
    assert(first==kAudioHardwareNotRunningError && firstTime<1s);
    auto [second,secondTime]=timed([&]{ return output.OnStartIO(); });
    assert(second==kAudioHardwareNotRunningError && secondTime<1s);
    auto stopTime=timed([&]{ output.OnStopIO(); return 0; }).second;
    assert(stopTime<1s);
    NSDictionary *hung=CFBridgingRelease(output.copyDiagnostics(true));
    NSMutableSet *hangEvents=[NSMutableSet set];
    for (NSDictionary *e in hung[@"Events"]) [hangEvents addObject:e[@"Name"]];
    assert([hangEvents containsObject:@"start-timeout"] && [hangEvents containsObject:@"stop-timeout"] &&
           [hangEvents containsObject:@"worker-stuck"]);
    hangRelease=true;
    hangTest=false;
    manualTest=true;
    await([&]{ return output.OnStartIO()==noErr; });
    output.OnStopIO();
    manualTest=false;
    std::printf("stuck USB worker: start %lld ms, refused restart %lld ms, stop %lld ms\n",
        (long long)std::chrono::duration_cast<std::chrono::milliseconds>(firstTime).count(),
        (long long)std::chrono::duration_cast<std::chrono::milliseconds>(secondTime).count(),
        (long long)std::chrono::duration_cast<std::chrono::milliseconds>(stopTime).count());
} }
