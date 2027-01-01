#include "../src/driver.mm"
#include <cassert>
using namespace std::chrono_literals;
static std::atomic<bool> connected{false}, resumed{false};
static std::atomic<unsigned> probes{0}, attempts{0};
static bool meterTest=false, manualTest=false;
// Meter test: the USB worker stops rendering while held, renders without a
// pause while spinning; renders counts its calls.
static std::atomic<bool> holdRender{false}, spinRender{false};
static std::atomic<unsigned> renders{0};
// Busy DAC: the first `busyStarts` attempts fail as if another process held
// the USB device; later ones play like manualTest.
static std::atomic<int> busyStarts{0}, busyCalls{0};
// hangStarted: the hanging DAC reports its start first.
static std::atomic<bool> hangTest{false}, hangRelease{false}, hangStarted{false};
static DACRender manualRender;
static DACStarted manualStarted;
static void *manualContext;
static bool simulatedPresence() { ++probes; return connected; }
extern "C" int playDAC(const char *, unsigned, DACRender render, DACRunning running,
                       DACStarted started, void *context) {
    if (hangTest) {
        // A DAC that never answers: no start report (unless hangStarted), and
        // the call does not return until released, whatever running() says.
        if (hangStarted) started(context,1);
        while (!hangRelease) std::this_thread::sleep_for(1ms);
        return 1;
    }
    if (busyStarts>0 || busyCalls>0) {
        if (++busyCalls<=busyStarts) { started(context,0); return 1; }
    }
    if (manualTest) {
        manualRender=render;
        manualStarted=started;
        manualContext=context;
        started(context,1);
        while (running(context)) std::this_thread::sleep_for(1ms);
        return 0;
    }
    if (meterTest) {
        started(context,1);
        while (running(context)) {
            float stereo[48]={};
            if (!holdRender) { render(context,stereo,24); ++renders; }
            if (!spinRender) std::this_thread::sleep_for(1ms);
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
static DACEventHandler eventHandler;
static void *eventContext;
extern "C" void dacSetEventHandler(DACEventHandler handler,void *context) { eventHandler=handler; eventContext=context; }
extern "C" int bootDAC(const char *) { return 0; }
// Core Audio's settings storage, for the storage load test.
static NSDictionary *storedPlayback;
static NSNumber *storedFloor, *storedDrift;
static NSMutableDictionary *storageWrites;   // key -> last value written
static OSStatus storageCopy(AudioServerPlugInHostRef,CFStringRef key,CFPropertyListRef *data) {
    *data=NULL;
    if (CFEqual(key,CFSTR("PlaybackSettingsV1")) && storedPlayback) *data=CFBridgingRetain(storedPlayback);
    if (CFEqual(key,CFSTR("RingFloorV1")) && storedFloor) *data=CFBridgingRetain(storedFloor);
    if (CFEqual(key,CFSTR("ClockDriftV1")) && storedDrift) *data=CFBridgingRetain(storedDrift);
    return noErr;
}
static OSStatus storageWrite(AudioServerPlugInHostRef,CFStringRef key,CFPropertyListRef data) {
    @synchronized (storageWrites) { storageWrites[(__bridge NSString *)key]=(__bridge id)data; }
    return noErr;
}
static NSDictionary *writesSoFar() {
    std::this_thread::sleep_for(std::chrono::milliseconds(100));   // the storage queue drains
    @synchronized (storageWrites) { return [storageWrites copy]; }
}
static OSStatus storageDelete(AudioServerPlugInHostRef,CFStringRef) { return noErr; }
static OSStatus hostChanged(AudioServerPlugInHostRef,AudioObjectID,UInt32,const AudioObjectPropertyAddress *) { return noErr; }
static OSStatus hostConfiguration(AudioServerPlugInHostRef,AudioObjectID,UInt64,void *) { return noErr; }
static uint64_t fakeTicks=0;
static bool timelineTest=true;
static uint64_t fakeClock() { return fakeTicks; }
static NSDictionary *diagnosticsOf(Output &output) { return CFBridgingRelease(output.copyDiagnostics(true)); }
// The journal's sequence number of the newest event kept.
static int64_t newestEvent(NSDictionary *d) {
    int64_t newest=-1;
    for (NSDictionary *e in d[@"Events"]) newest=std::max(newest,(int64_t)[e[@"Index"] longLongValue]);
    return newest;
}
// The events called `name` posted after event `after`, oldest first.
static NSArray<NSDictionary *> *eventsSince(NSDictionary *d,int64_t after,NSString *name) {
    NSMutableArray *found=[NSMutableArray array];
    for (NSDictionary *e in d[@"Events"])
        if ([e[@"Index"] longLongValue]>after && [e[@"Name"] isEqual:name]) [found addObject:e];
    return found;
}
// Steady programme on the manual transport, without a Core Audio timeline:
// HAL writes 512 frames as the reader takes them (at the DAC rate, which may
// be a multiple of Core Audio's), so the ring neither runs dry nor fills up.
static void playSteady(Output &output,double seconds) {
    NSDictionary *d=CFBridgingRelease(output.copyDiagnostics(false));
    const unsigned in=[d[@"InputRate"] unsignedIntValue], out=[d[@"OutputRate"] unsignedIntValue];
    assert(out%in==0);
    std::vector<float> block(2*512,.25f), sink(2*64);
    double sample=0;
    for (unsigned i=0;i<4;++i,sample+=512) output.OnWriteMixedOutput({},0,sample,block.data(),512*8);
    for (double played=0;played<out*seconds;sample+=512) {
        output.OnWriteMixedOutput({},0,sample,block.data(),512*8);
        for (unsigned r=0;r<8*(out/in);++r,played+=64) manualRender(manualContext,sink.data(),64);
    }
}
template<class Predicate> static void await(Predicate predicate) {
    auto end=std::chrono::steady_clock::now()+3s;
    while (!predicate() && std::chrono::steady_clock::now()<end) std::this_thread::sleep_for(5ms);
    assert(predicate());
}
int main() { @autoreleasepool {
    auto device=std::make_shared<Device>(std::make_shared<aspl::Context>(),aspl::DeviceParameters{});
    Output output(device,"",simulatedPresence);
    // Loaded but idle (no stream, no meter app): the meter thread sleeps
    // instead of waking the audio server every few milliseconds (it used to
    // pass every 5 ms, 60 to 200 times a second).
    {
        std::this_thread::sleep_for(300ms);
        const uint64_t before=output.meterPasses();
        std::this_thread::sleep_for(1500ms);
        const uint64_t idle=output.meterPasses()-before;
        std::printf("idle driver: %llu meter passes in 1.5 s\n",(unsigned long long)idle);
        assert(idle<=3);
        // Its filters run with subnormals flushed on Intel (denormals.h).
        assert(output.meterDenormalsSafe());
    }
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
    // A pause in reading of 0.6 s, shorter than the meter thread's idle wait,
    // that the USB worker notices only after the meter thread's last pass (it
    // renders in bursts), and that ends before the meter thread runs again
    // (here the worker spins, so it starts measuring again at once): nothing
    // was measured during the pause, so the meters start over from rest and
    // read as stopped until the next pass, not as they stood before it.
    double toneTime=4096;
    for (unsigned chunk=0;chunk<8;++chunk,toneTime+=4096) output.OnWriteMixedOutput({},0,toneTime,tone,sizeof tone);
    std::this_thread::sleep_for(300ms);   // the needle rises on the tone
    {
        const int steady=[CFBridgingRelease(output.copyMeter())[@"Left"] intValue];
        holdRender=true;
        std::this_thread::sleep_for(600ms);
        const unsigned rendered=renders;
        spinRender=true;
        holdRender=false;
        await([&] { return renders>rendered+50; });   // the worker sees that nobody reads
        NSDictionary *back=CFBridgingRelease(output.copyMeter());
        holdRender=true;
        spinRender=false;
        assert(![back[@"Running"] boolValue]);
        int after=0;
        await([&] {
            NSDictionary *reading=CFBridgingRelease(output.copyMeter());
            after=[reading[@"Left"] intValue];
            return [reading[@"Running"] boolValue];
        });
        std::printf("meter after a pause in reading: VU %d -> %d tenths\n",steady,after);
        assert(after<steady-100);
        holdRender=false;
    }
    // Enough programme for an integrated loudness (four 100 ms blocks).
    for (unsigned chunk=0;chunk<12;++chunk,toneTime+=4096) output.OnWriteMixedOutput({},0,toneTime,tone,sizeof tone);
    int integrated=MonitorLevelFloor, measured=0;
    await([&] {
        NSDictionary *reading=CFBridgingRelease(output.copyMeter());
        integrated=[reading[@"Integrated"] intValue];
        measured=[reading[@"MeasuredTime"] intValue];
        return integrated>MonitorLevelFloor && [reading[@"MaxSamplePeak"] intValue]>-10;
    });
    {
        // VU in hundredths alongside the tenths, and the time measured.
        NSDictionary *reading=CFBridgingRelease(output.copyMeter());
        const int tenths=[reading[@"Left"] intValue], hundredths=[reading[@"LeftHundredths"] intValue];
        assert(reading[@"LeftHundredths"] && reading[@"RightHundredths"] && std::abs(10*tenths-hundredths)<=5);
        assert(hundredths>=-20000 && hundredths<=10000);
        assert(measured>0 && [reading[@"MeasuredTime"] intValue]>=measured);
        measured=[reading[@"MeasuredTime"] intValue];
    }
    output.OnStopIO();
    NSDictionary *stopped=CFBridgingRelease(output.copyMeter());
    assert(![stopped[@"Running"] boolValue]);
    // Playback resumes at the same rate (a new IO start after a pause): the
    // integrated loudness and the peak maximum carry on until Ballistics
    // asks for a RESET; only the short windows start over.
    assert(output.OnStartIO()==noErr);
    {
        NSDictionary *resumed=CFBridgingRelease(output.copyMeter());
        assert([resumed[@"Integrated"] intValue]==integrated);
        assert([resumed[@"MeasuredTime"] intValue]>=measured);   // kept across the restart
        assert([resumed[@"Momentary"] intValue]==MonitorLevelFloor && [resumed[@"MaxSamplePeak"] intValue]>-10);
        output.OnWriteMixedOutput({},0,0,tone,sizeof tone);
        await([&] {
            NSDictionary *reading=CFBridgingRelease(output.copyMeter());
            return [reading[@"Running"] boolValue] && [reading[@"Signal"] boolValue];
        });
        std::this_thread::sleep_for(50ms);
        NSDictionary *running=CFBridgingRelease(output.copyMeter());
        assert([running[@"Integrated"] intValue]>MonitorLevelFloor && [running[@"MaxSamplePeak"] intValue]>-10);
        output.requestLoudnessReset();
        NSDictionary *reset=CFBridgingRelease(output.copyMeter());
        assert([reset[@"Integrated"] intValue]==MonitorLevelFloor && [reset[@"MaxSamplePeak"] intValue]==MonitorLevelFloor);
        assert(!reset[@"MeasuredTime"] && !reset[@"LoudnessRange"]);
    }
    output.OnStopIO();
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
    // The fade lasts 1 ms (44 frames at 44.1 kHz): frame i at 1-(44-i)/45.
    for (unsigned i=0;i<24;++i) assert(out[2*i]==.5f*(1-float(44-i)/45) && out[2*i+1]==out[2*i]);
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
    assert([after[@"FloorMs"] doubleValue]>20.5);  // floor raised after the underrun
    assert([afterNames containsObject:@"underrun"] && [afterNames containsObject:@"floor-changed"]);
    assert([after[@"DiagnosticsVersion"] intValue]==2);
    // Reading the detail does not end the second being measured: a reader
    // that polls it (dsdac-diag watch) once cut every second short and pushed
    // the history out. Only the publisher thread, once a second, adds one.
    {
        const NSUInteger seconds=[diagnosticsOf(output)[@"History"] count];
        for (int i=0;i<50;++i) diagnosticsOf(output);
        assert([diagnosticsOf(output)[@"History"] count]<=seconds+1);
    }
    output.OnStopIO();
    // The end of the stream adds what was measured since the last second.
    {
        NSDictionary *ended=diagnosticsOf(output);
        assert([ended[@"History"] count]>=1);
        unsigned writes=0, reads=0;
        for (NSDictionary *second in ended[@"History"]) {
            assert(second[@"MinLevelMs"] && second[@"MaxWriteGapMs"] && second[@"MaxLoopGapMs"]);
            writes+=[second[@"Writes"] unsignedIntValue];
            reads+=[second[@"Reads"] unsignedIntValue];
        }
        assert(writes>=5 && reads>=401);  // history also holds the earlier sessions
    }

    // HAL repeats whole blocks it already sent (starts 0, 512, 0, 512, 1024):
    // the repeats are dropped entirely and the audio comes out once, in order.
    // Each frame carries its number as left/right, which survives any gain.
    assert(output.OnStartIO()==noErr);
    {
        std::vector<float> numbered(2*512);
        auto send=[&](unsigned start) {
            for (unsigned i=0;i<512;++i) { numbered[2*i]=float(start+i+1); numbered[2*i+1]=1; }
            output.OnWriteMixedOutput({},0,start,numbered.data(),512*8);
        };
        const unsigned starts[]={0,512,0,512,1024,1536,2048,2560,3072,3584};
        for (unsigned start:starts) send(start);
        NSDictionary *repeat=CFBridgingRelease(output.copyDiagnostics());
        assert([repeat[@"HALOverlapFrames"] intValue]==1024 && [repeat[@"HALGapFrames"] intValue]==0);
        std::vector<float> played(2*64);
        long last=0;
        unsigned heard=0;
        for (int i=0;i<200;++i) {
            manualRender(manualContext,played.data(),64);
            for (unsigned f=0;f<64;++f) {
                if (played[2*f+1]==0) continue;
                const long frame=lround(played[2*f]/played[2*f+1]);
                assert(!last || frame==last+1);   // no frame twice, none skipped
                last=frame;
                ++heard;
            }
        }
        assert(heard>=3000 && last==4096);
    }
    output.OnStopIO();

    // A USB worker stall widens the safety floor at once, before any underrun.
    assert(output.OnStartIO()==noErr);
    {
        std::vector<float> steady(2*4096,.25f), sink(2*64);
        output.OnWriteMixedOutput({},0,0,steady.data(),4096*8);
        for (int i=0;i<20;++i) manualRender(manualContext,sink.data(),64);
        NSDictionary *before=CFBridgingRelease(output.copyDiagnostics());
        assert(std::fabs([before[@"FloorMs"] doubleValue]-20)<.5);   // the starting floor
        // Reported delay: floor 20 ms + 4 ms of lag sawtooth + 5 queued 8 ms
        // batches + half a batch.
        assert(std::fabs(output.presentationSeconds()-.068)<1e-9);
        assert(eventHandler);
        eventHandler(eventContext,DSDACEventWorkerStall,38,8,0);
        manualRender(manualContext,sink.data(),64);
        NSDictionary *after=CFBridgingRelease(output.copyDiagnostics(true));
        assert(std::fabs([after[@"FloorMs"] doubleValue]-38)<.5);
        assert(std::fabs(output.presentationSeconds()-.086)<1e-9);
        assert([after[@"WorkerStalls"] intValue]==1);
        assert([after[@"BufferRecoveries"] intValue]==[before[@"BufferRecoveries"] intValue]);
        BOOL widened=NO;
        for (NSDictionary *e in after[@"Events"])
            if ([e[@"Name"] isEqual:@"floor-changed"] && [e[@"B"] intValue]==3) widened=YES;
        assert(widened);
        // The reported delay follows the transfer profile the USB transport
        // uses: BatchMs and QueueDepth count only with Custom.
        output.updateTransferShape(@{});
        const double standard=output.presentationSeconds();
        auto shift=[&](NSDictionary *settings) {
            output.updateTransferShape(settings);
            return output.presentationSeconds()-standard;
        };
        assert(std::fabs(shift(@{@"Profile":@"Stable"})-.032)<1e-9);         // 10 x 8 ms
        assert(std::fabs(shift(@{@"Profile":@"LowLatency"})+.026)<1e-9);     // 5 x 4 ms
        assert(std::fabs(shift(@{@"Profile":@"Standard",@"BatchMs":@4,@"QueueDepth":@12}))<1e-9);
        assert(std::fabs(shift(@{@"Profile":@"Custom",@"BatchMs":@4,@"QueueDepth":@12})-.002)<1e-9);
        // A schedule lead longer than the queue (24 ms over 3 x 4 ms) counts.
        assert(std::fabs(shift(@{@"Profile":@"Custom",@"BatchMs":@4,@"QueueDepth":@4,@"ScheduleLeadMs":@24})+.018)<1e-9);
        output.updateTransferShape(nil);
    }
    output.OnStopIO();
    // The delay reported after the stream is the next stream's: it starts from
    // the stored floor (none here, so 20 ms), not from the 38 ms this one
    // widened to and did not store.
    assert(device->GetLatency()==(UInt32)llround(output.presentationSeconds(.020)*device->GetNominalSampleRate()));

    // The end of a refill and a catch-up skip in the same read: HAL wrote
    // late (its samples far behind its "now") while the ring had run dry,
    // and the USB worker had just lost time. The two skips together must not
    // pass the write position, or every later write would be discarded and
    // stale ring contents played back.
    output.setHostClock(fakeClock);
    assert(output.OnStartIO()==noErr);
    {
        fakeTicks=0;
        output.publishAnchor(0,0,1);   // HAL's now is the host clock, in frames
        std::vector<float> numbered(2*4096), heard(2*64);
        auto send=[&](unsigned start) {
            for (unsigned i=0;i<4096;++i) { numbered[2*i]=float(start+i+1); numbered[2*i+1]=1; }
            output.OnWriteMixedOutput({},0,start,numbered.data(),4096*8);
        };
        send(0);
        eventHandler(eventContext,DSDACEventTransportLate,0,0,0);
        fakeTicks=20000;               // HAL's now is 20000 frames past the block
        manualRender(manualContext,heard.data(),64);
        NSDictionary *before=CFBridgingRelease(output.copyDiagnostics());
        send(4096);
        NSDictionary *after=CFBridgingRelease(output.copyDiagnostics());
        assert([after[@"DiscardedFrames"] intValue]==[before[@"DiscardedFrames"] intValue]);
        // Whatever plays next is the new block, in order, never stale frames.
        fakeTicks=4096+4096+2000;
        long last=0;
        for (int i=0;i<64;++i) {
            manualRender(manualContext,heard.data(),64);
            for (unsigned f=0;f<64;++f) {
                if (heard[2*f+1]==0) continue;
                const long frame=lround(heard[2*f]/heard[2*f+1]);
                assert(frame>4096 && frame<=8192 && (!last || frame==last+1));
                last=frame;
            }
        }
    }
    output.OnStopIO();
    output.setHostClock(mach_absolute_time);

    // A start that fails because the USB device is still held (right after
    // Core Audio restarts) is tried again and then succeeds; a device that
    // stays busy fails once the retry window has passed.
    manualTest=true;
    busyStarts=3;
    busyCalls=0;
    {
        auto t0=std::chrono::steady_clock::now();
        assert(output.OnStartIO()==noErr);
        assert(busyCalls==4 && std::chrono::steady_clock::now()-t0<2s);
        NSDictionary *d=CFBridgingRelease(output.copyDiagnostics(true));
        unsigned retries=0;
        for (NSDictionary *e in d[@"Events"]) retries+=[e[@"Name"] isEqual:@"start-retry"];
        assert(retries==3);
        output.OnStopIO();
    }
    busyStarts=1000;
    busyCalls=0;
    output.setStartRetry(std::chrono::milliseconds(600));
    {
        auto t0=std::chrono::steady_clock::now();
        assert(output.OnStartIO()==kAudioHardwareNotRunningError);
        const auto took=std::chrono::steady_clock::now()-t0;
        assert(took>=500ms && took<2s && busyCalls>=2);
        output.OnStopIO();
    }
    output.setStartRetry(std::chrono::milliseconds(3000));
    busyStarts=0;
    busyCalls=0;
    manualTest=false;

    // The resampler's history count saturates: running past 2^32 input frames
    // (about 6 h at 192 kHz) keeps every tap valid, and a restart clears it.
    {
        SRCHistory history;
        assert(!history.covers(1));
        history.advance(3);
        assert(history.covers(3) && !history.covers(4));
        for (int i=0;i<5;++i) history.advance(1u<<31);   // 2^33.3 frames in all
        assert(history.covers(4096) && history.frames==SRCHistory::limit);
        history.advance(~0u);
        assert(history.covers(SRCHistory::limit));
        history.reset();
        assert(!history.covers(1));
    }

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
        if (fakeTicks==44100ull*65) {
            readClock+=44100*45/1000;
            // The real worker reports such a gap (well over three batches).
            eventHandler(eventContext,DSDACEventWorkerStall,53,8,0);
        }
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
        // After the stall the floor covers it (53 ms); the read position sits
        // just above that floor instead of trailing far behind.
        const double lagMs=[timeline[@"LagMs"] doubleValue], floorMs=[timeline[@"FloorMs"] doubleValue];
        assert(std::fabs(floorMs-53)<.5);
        assert(lagMs>floorMs-4 && lagMs<floorMs+20);
    }
    output.OnStopIO();
    output.setHostClock(mach_absolute_time);
    manualTest=false;

    // 192 kHz with 4096-frame HAL cycles and a 30 ms USB worker stall every
    // 20 s, as on a busy Mac, starting from a badly learned drift of +1500 ppm
    // saved by an earlier process (seen on a real system). The stalls may be
    // skipped once each, but the clock correction must settle near the true
    // drift (zero here) and the ring must not be skipped again and again
    // between stalls, which once kept the correction near +2000 ppm.
    {
        aspl::DeviceParameters fast;
        fast.SampleRate=192000;
        auto device192=std::make_shared<Device>(std::make_shared<aspl::Context>(),fast);
        Output output192(device192,"",simulatedPresence);
        manualTest=true;
        output192.setHostClock(fakeClock);
        output192.seedClock(.0015);
        assert(output192.OnStartIO()==noErr);
        double hal=0, next=0;
        uint64_t readAt=0;
        std::vector<float> chunk192(2*4096,.25f), sink192(2*256);
        const unsigned rate=192000, batch=1536, microframe=192;   // 8 ms in 8 reads
        for (fakeTicks=0;fakeTicks<rate*120ull;++fakeTicks) {
            const double ratio=output192.clockRate();
            hal+=ratio;
            output192.publishAnchor(fakeTicks,hal,1/ratio);
            while (next<=hal+4096) {
                output192.OnWriteMixedOutput({},0,next,chunk192.data(),4096*8);
                next+=4096;
            }
            if (fakeTicks>=readAt) {
                for (unsigned done=0;done<batch;done+=microframe) manualRender(manualContext,sink192.data(),microframe);
                readAt+=batch;
            }
            if (fakeTicks>=rate*10ull && fakeTicks%(rate*20ull)==0) {
                readAt+=rate*30/1000;                       // the worker lost 30 ms
                eventHandler(eventContext,DSDACEventWorkerStall,38,8,0);
            }
        }
        NSDictionary *d=CFBridgingRelease(output192.copyDiagnostics(true));
        unsigned aligns=0;
        for (NSDictionary *e in d[@"Events"]) aligns+=[e[@"Name"] isEqual:@"align"];
        const double ppm=[d[@"ClockPPM"] doubleValue];
        std::printf("192 kHz with stalls: clock %+.1f ppm, %u skips, floor %.1f ms, %u underruns\n",
                    ppm,aligns,[d[@"FloorMs"] doubleValue],[d[@"BufferRecoveries"] unsignedIntValue]);
        assert(std::fabs(ppm)<100);
        assert(aligns<=6);           // at most one per stall (6 stalls)
        assert([d[@"BufferRecoveries"] intValue]==0);
        output192.OnStopIO();
        manualTest=false;
    }

    // The DAC comes back after a reconnect (the transport reports a start
    // again): what the ring held is stale and dropped, and the ring fills
    // from empty as for a new start: an initial fill, its silence counted
    // neither as a recovery nor as a refill after running dry.
    manualTest=true;
    assert(output.OnStartIO()==noErr);
    {
        const int64_t mark=newestEvent(diagnosticsOf(output));
        std::vector<float> half(2*2048,.5f), out(2*64);
        output.OnWriteMixedOutput({},0,0,half.data(),2048*8);
        manualRender(manualContext,out.data(),64);
        manualStarted(manualContext,1);
        manualRender(manualContext,out.data(),64);          // silence while it fills
        assert(out[0]==0 && out[127]==0);
        output.OnWriteMixedOutput({},0,2048,half.data(),2048*8);
        output.OnWriteMixedOutput({},0,4096,half.data(),2048*8);
        manualRender(manualContext,out.data(),64);
        assert(out[0]==.5f*(1-44.f/45));                    // and fades in again
        NSDictionary *d=diagnosticsOf(output);
        NSArray *restarts=eventsSince(d,mark,@"stream-restart"), *fills=eventsSince(d,mark,@"initial-fill");
        assert(restarts.count==1 && [restarts[0][@"A"] intValue]==2048-64);
        assert([d[@"RestartDiscardedFrames"] intValue]==2048-64);
        assert(fills.count==2 && [fills[1][@"A"] intValue]==64);   // after the restart: 64 frames of silence
        assert(eventsSince(d,mark,@"recovered").count==0);
        assert([d[@"RefillFrames"] intValue]==0 && [d[@"BufferRecoveries"] intValue]==0);
    }
    output.OnStopIO();

    // HAL writes more than the ring holds: what does not fit is dropped and counted.
    assert(output.OnStartIO()==noErr);
    {
        const int64_t mark=newestEvent(diagnosticsOf(output));
        std::vector<float> block(2*4096,.25f);
        for (unsigned i=0;i<17;++i) output.OnWriteMixedOutput({},0,4096.0*i,block.data(),4096*8);
        NSDictionary *d=diagnosticsOf(output);
        NSArray *overruns=eventsSince(d,mark,@"overrun");
        assert([d[@"DiscardedFrames"] intValue]==4096 && overruns.count==1);
        assert([overruns[0][@"A"] intValue]==4096 && [overruns[0][@"B"] intValue]==65536 && [overruns[0][@"C"] intValue]==65536);
        assert([d[@"HALGapFrames"] intValue]==0 && [d[@"HALOverlapFrames"] intValue]==0);
    }
    output.OnStopIO();

    // Without Core Audio's timeline (no zero timestamps yet) the reader works
    // on the ring level: it waits for the floor plus a USB batch plus HAL's
    // largest write (512 frames assumed at the start), a target fixed when
    // the fill starts.
    assert(output.OnStartIO()==noErr);
    {
        const double rate=device->GetNominalSampleRate();
        const unsigned target=(unsigned)lround((PlaybackRing::floorBase+.008)*rate)+512;
        const int64_t mark=newestEvent(diagnosticsOf(output));
        std::vector<float> block(2*1024,.5f), out(2*32);
        output.OnWriteMixedOutput({},0,0,block.data(),1024*8);
        manualRender(manualContext,out.data(),32);
        assert(out[0]==0);                                  // 1024 frames: still filling
        output.OnWriteMixedOutput({},0,1024,block.data(),1024*8);
        manualRender(manualContext,out.data(),32);
        assert(out[0]>0);
        NSDictionary *d=diagnosticsOf(output);
        NSArray *fills=eventsSince(d,mark,@"initial-fill");
        assert(fills.count==1 && [fills[0][@"A"] intValue]==32 && [fills[0][@"B"] intValue]==2048);
        assert([fills[0][@"C"] unsignedIntValue]==target && [d[@"LagMs"] doubleValue]==0);
    }
    output.OnStopIO();

    // 300 s without a stall or an underrun lower the floor by 1 ms, here from
    // the 38 ms a stall widened it to. On the fake clock, a batch at a time.
    output.setHostClock(fakeClock);
    assert(output.OnStartIO()==noErr);
    {
        const int64_t mark=newestEvent(diagnosticsOf(output));
        const unsigned rate=44100, batch=352, read=88;
        std::vector<float> chunk(2*4096,.25f), sink(2*read);
        double hal=0, next=0;
        for (fakeTicks=0;fakeTicks<rate*310ull;fakeTicks+=batch) {
            const double ratio=output.clockRate();
            hal+=ratio*batch;
            output.publishAnchor(fakeTicks,hal,1/ratio);
            while (next<=hal+4096) {
                output.OnWriteMixedOutput({},0,next,chunk.data(),4096*8);
                next+=4096;
            }
            for (unsigned done=0;done<batch;done+=read) manualRender(manualContext,sink.data(),read);
            if (fakeTicks==batch*10ull) eventHandler(eventContext,DSDACEventWorkerStall,38,8,0);
        }
        NSDictionary *d=diagnosticsOf(output);
        NSMutableArray *relaxed=[NSMutableArray array];
        for (NSDictionary *e in eventsSince(d,mark,@"floor-changed"))
            if ([e[@"B"] intValue]==DSDACFloorRelaxed) [relaxed addObject:e];
        std::printf("floor after 310 s: %.1f ms\n",[d[@"FloorMs"] doubleValue]);
        assert(relaxed.count==1 && [relaxed[0][@"A"] intValue]==37000);
        assert(std::fabs([d[@"FloorMs"] doubleValue]-37)<.01 && [d[@"BufferRecoveries"] intValue]==0);
    }
    output.OnStopIO();

    // After the ring ran dry, HAL comes back late with a short block: the
    // read position trails HAL's "now" by more than the target, but the ring
    // holds less than one read. The refill must not end on that: it would run
    // dry within the same read, counted as a second underrun and widening the
    // floor again for nothing. It ends once the ring holds what a read takes.
    assert(output.OnStartIO()==noErr);
    {
        const int64_t mark=newestEvent(diagnosticsOf(output));
        std::vector<float> chunk(2*4096,.25f), sink(2*64);
        auto count=[&](NSString *name) { return eventsSince(diagnosticsOf(output),mark,name).count; };
        fakeTicks=0;
        output.publishAnchor(0,0,1);                        // one tick a frame
        output.OnWriteMixedOutput({},0,0,chunk.data(),4096*8);
        fakeTicks=4000;
        for (unsigned i=0;i<200 && !count(@"underrun");++i) manualRender(manualContext,sink.data(),64);
        assert(count(@"underrun")==1 && count(@"initial-fill")==1);
        const NSUInteger floors=count(@"floor-changed");
        output.OnWriteMixedOutput({},0,4096,chunk.data(),32*8);   // 32 frames, late
        fakeTicks=4096+3528;                                // HAL's now: 80 ms past them
        for (unsigned i=0;i<3;++i) {
            sink.assign(2*64,1);
            manualRender(manualContext,sink.data(),64);
            assert(sink[0]==0 && sink[127]==0);             // still filling
        }
        assert(count(@"underrun")==1 && count(@"recovered")==0 && count(@"floor-changed")==floors);
        output.OnWriteMixedOutput({},0,4128,chunk.data(),4096*8);
        manualRender(manualContext,sink.data(),64);
        assert(sink[127]>0);                                // plays again
        // The old frames are skipped, down to the target lag.
        NSDictionary *d=diagnosticsOf(output);
        NSArray *aligns=eventsSince(d,mark,@"align");
        assert(count(@"underrun")==1 && count(@"recovered")==1 && count(@"floor-changed")==floors);
        assert(aligns.count==2 && [aligns[1][@"A"] intValue]==[aligns[1][@"B"] intValue]-[aligns[1][@"C"] intValue]);
        assert(std::fabs([d[@"LagMs"] doubleValue]-[d[@"RefillTargetMs"] doubleValue])<2);
    }
    output.OnStopIO();
    // A HAL sample time that is not a number is taken as following the last
    // block. Passed on, it would become the write position's time: the lag
    // read against it is no number either, and the clock is steered on it.
    assert(output.OnStartIO()==noErr);
    {
        const int64_t mark=newestEvent(diagnosticsOf(output));
        std::vector<float> chunk(2*2048,.25f), sink(2*64);
        fakeTicks=0;
        output.publishAnchor(0,0,1);
        output.OnWriteMixedOutput({},0,0,chunk.data(),2048*8);
        output.OnWriteMixedOutput({},0,2048,chunk.data(),2048*8);
        fakeTicks=3600;
        manualRender(manualContext,sink.data(),64);
        assert(sink[127]>0);
        output.OnWriteMixedOutput({},0,std::nan(""),chunk.data(),2048*8);
        for (unsigned i=0;i<8;++i,fakeTicks+=64) manualRender(manualContext,sink.data(),64);
        NSDictionary *d=diagnosticsOf(output);
        assert(sink[127]==.25f && std::isfinite([d[@"LagMs"] doubleValue]) && std::isfinite([d[@"ClockPPM"] doubleValue]));
        assert(std::fabs([d[@"LagMs"] doubleValue]-[d[@"RefillTargetMs"] doubleValue])<5);
        // The block after it follows on: no gap, no overlap.
        output.OnWriteMixedOutput({},0,6144,chunk.data(),2048*8);
        manualRender(manualContext,sink.data(),64);
        d=diagnosticsOf(output);
        assert(std::isfinite([d[@"LagMs"] doubleValue]) && eventsSince(d,mark,@"underrun").count==0);
        assert(eventsSince(d,mark,@"hal-gap").count==0 && eventsSince(d,mark,@"hal-resync").count==0 &&
               eventsSince(d,mark,@"hal-overlap").count==0);
    }
    output.OnStopIO();
    output.setHostClock(mach_absolute_time);
    manualTest=false;

    // A DAC that hangs in USB must not hold HAL's control thread: start gives
    // up after its timeout and sets the worker aside, and further starts are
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
    // HAL sends no StopIO after a failed start: the next start must not wait
    // the stop timeout for the worker before it is refused.
    auto [second,secondTime]=timed([&]{ return output.OnStartIO(); });
    assert(second==kAudioHardwareNotRunningError && secondTime<100ms);
    // A client whose start fails through the device is never shown as running,
    // and the failure is recorded.
    device->SetControlHandler(&output);
    aspl::ClientInfo failing;
    failing.ClientID=7;
    failing.ProcessID=4242;
    output.OnAddClient(failing);
    assert(device->StartIO(device->GetID(),7)!=noErr);
    {
        NSDictionary *d=CFBridgingRelease(output.copyDiagnostics(true));
        BOOL listed=NO, failed=NO;
        for (NSDictionary *c in d[@"Clients"]) if ([c[@"ClientID"] intValue]==7) { listed=YES; assert(![c[@"Running"] boolValue]); }
        for (NSDictionary *e in d[@"Events"]) if ([e[@"Name"] isEqual:@"io-start-failed"]) failed=YES;
        assert(listed && failed);
    }
    auto stopTime=timed([&]{ output.OnStopIO(); return 0; }).second;
    assert(stopTime<1s);
    NSDictionary *hung=CFBridgingRelease(output.copyDiagnostics(true));
    NSMutableSet *hangEvents=[NSMutableSet set];
    for (NSDictionary *e in hung[@"Events"]) [hangEvents addObject:e[@"Name"]];
    assert([hangEvents containsObject:@"start-timeout"] && [hangEvents containsObject:@"worker-stuck"] &&
           ![hangEvents containsObject:@"stop-timeout"]);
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
    // A DAC that started and then does not return when the stream stops: stop
    // gives up after its timeout and sets the worker aside, and the next
    // start is refused at once until it returns.
    {
        const int64_t mark=newestEvent(diagnosticsOf(output));
        hangRelease=false;
        hangStarted=true;
        hangTest=true;
        assert(output.OnStartIO()==noErr);
        const auto hungStop=timed([&]{ output.OnStopIO(); return 0; }).second;
        assert(hungStop>=200ms && hungStop<1s);
        auto [refused,refusedTime]=timed([&]{ return output.OnStartIO(); });
        assert(refused==kAudioHardwareNotRunningError && refusedTime<100ms);
        NSDictionary *d=diagnosticsOf(output);
        NSArray *timeouts=eventsSince(d,mark,@"stop-timeout");
        assert(timeouts.count==1 && [timeouts[0][@"A"] intValue]==200 && eventsSince(d,mark,@"worker-stuck").count==1);
        hangRelease=true;
        hangTest=false;
        hangStarted=false;
        manualTest=true;
        await([&]{ return output.OnStartIO()==noErr; });
        output.OnStopIO();
        manualTest=false;
    }
    output.setTimeouts(15000ms,2000ms);

    // The first load from storage comes late (right after Core Audio starts).
    {
        static AudioServerPlugInHostInterface host={.PropertiesChanged=hostChanged,.CopyFromStorage=storageCopy,
            .WriteToStorage=storageWrite,.DeleteFromStorage=storageDelete,.RequestDeviceConfigurationChange=hostConfiguration};
        auto context=std::make_shared<aspl::Context>();
        context->Host=&host;
        NSBundle *bundle=[NSBundle bundleWithPath:@"build/DSDAC.driver"];
        assert(DSDACSettingsSchema(bundle).count>0);
        storageWrites=[NSMutableDictionary dictionary];
        storedPlayback=@{@"Profile":@"LowLatency",@"PrefillMs":@40,@"RatePolicy":@2};
        storedFloor=@0.040;
        storedDrift=@0.0002;
        auto storedDevice=std::make_shared<Device>(context,aspl::DeviceParameters{});
        Output stored(storedDevice,"",simulatedPresence);
        stored.configure(std::make_shared<aspl::Storage>(context),bundle);

        // The panel applies a change before the load: it read the defaults,
        // so only the item it changed counts, over the stored settings, and
        // nothing is saved until the load has the stored settings.
        NSMutableDictionary *early=[CFBridgingRelease(stored.copySettings()) mutableCopy];
        assert([early[@"Profile"] isEqual:@"Standard"]);
        early[@"Profile"]=@"Stable";
        stored.setSettings((__bridge CFPropertyListRef)early);
        assert(!writesSoFar()[@"PlaybackSettingsV1"]);

        // The delay reported for the next stream, from its starting floor.
        auto latency=[&](double floor) {
            const TransferSettings t=transferSettings(CFBridgingRelease(stored.copySettings()));
            return (UInt32)llround((floor+.004+transferAheadMs(t)/1000.0+t.batchMs/1000.0/2)*storedDevice->GetNominalSampleRate());
        };
        std::vector<float> sink(2*64);
        auto stall=[&](int64_t ms) {   // a USB worker stall widens the floor
            eventHandler(eventContext,DSDACEventWorkerStall,ms,8,0);
            manualRender(manualContext,sink.data(),64);
        };

        // A stream that starts before the load (after the bounded wait) and
        // stops learns from scratch: it must not replace the stored floor,
        // and the delay reported after it is the next stream's (20 ms floor,
        // nothing loaded yet), not the 45 ms this one widened to.
        manualTest=true;
        assert(stored.OnStartIO()==noErr);
        playSteady(stored,1.2);   // learns a drift of its own
        stall(45);
        assert(std::fabs([CFBridgingRelease(stored.copyDiagnostics(false))[@"FloorMs"] doubleValue]-45)<.5);
        stored.OnStopIO();
        assert(!writesSoFar()[@"RingFloorV1"] && !writesSoFar()[@"ClockDriftV1"]);
        assert(storedDevice->GetLatency()==latency(.020));

        stored.loadStorage();
        stored.reportLatency(storedDevice->GetNominalSampleRate());   // as when the device appears
        assert(storedDevice->GetLatency()==latency(.040));
        NSDictionary *now=CFBridgingRelease(stored.copySettings());
        assert([now[@"Profile"] isEqual:@"Stable"]);                       // the panel's change
        assert([now[@"PrefillMs"] intValue]==40 && [now[@"RatePolicy"] intValue]==2);   // kept
        NSDictionary *saved=writesSoFar()[@"PlaybackSettingsV1"];
        assert([saved isEqual:now]);

        // The next stream starts from the stored floor (40 ms, not 20 ms).
        assert(stored.OnStartIO()==noErr);
        NSDictionary *d=CFBridgingRelease(stored.copyDiagnostics());
        assert(std::fabs([d[@"FloorMs"] doubleValue]-40)<.5);
        // A floor widened in a stream that started from the stored values is
        // stored, and the next stream's delay reported with it.
        stall(55);
        stored.OnStopIO();
        assert([writesSoFar()[@"RingFloorV1"] doubleValue]==.055);
        assert(storedDevice->GetLatency()==latency(.055));
        // It started from the stored drift, not from what the stream before
        // the load learned (and rendered too little to learn more).
        assert([writesSoFar()[@"ClockDriftV1"] doubleValue]==.0002);

        // The next stream on the same Output starts from what the last one
        // kept: the floor it saved and the drift it learned.
        assert(stored.OnStartIO()==noErr);
        assert(std::fabs([CFBridgingRelease(stored.copyDiagnostics(false))[@"FloorMs"] doubleValue]-55)<.5);
        playSteady(stored,2.2);
        stored.OnStopIO();
        const double learned=[writesSoFar()[@"ClockDriftV1"] doubleValue];
        assert(learned!=.0002 && [writesSoFar()[@"RingFloorV1"] doubleValue]==.055);
        assert(stored.OnStartIO()==noErr);
        stored.OnStopIO();
        assert([writesSoFar()[@"ClockDriftV1"] doubleValue]==learned);
        manualTest=false;

        // After the load, a change of transfer profile while nothing plays is
        // reported to Core Audio at once, not after the next stream.
        NSMutableDictionary *settings=[CFBridgingRelease(stored.copySettings()) mutableCopy];
        settings[@"Profile"]=@"Standard";
        stored.setSettings((__bridge CFPropertyListRef)settings);
        const double standard=stored.presentationSeconds();
        settings[@"Profile"]=@"Stable";
        stored.setSettings((__bridge CFPropertyListRef)settings);
        assert(std::fabs(stored.presentationSeconds()-standard-.032)<1e-9);
        assert([writesSoFar()[@"PlaybackSettingsV1"][@"Profile"] isEqual:@"Stable"]);

        // With the resampler (44.1 kHz to a DAC at 192 kHz). Steady programme
        // on the timeline plays without a fault. Then the ring runs dry: the
        // resampler stops with its taps' worth of frames still in the ring,
        // and those must not end the refill, however far the read position
        // trails HAL's "now": not one frame could be made from them, and
        // every read would count an underrun and widen the floor.
        settings[@"RatePolicy"]=@1;
        settings[@"OutputRate"]=@192000;
        stored.setSettings((__bridge CFPropertyListRef)settings);
        manualTest=true;
        stored.setHostClock(fakeClock);
        assert(stored.OnStartIO()==noErr);
        {
            NSDictionary *begun=diagnosticsOf(stored);
            assert([begun[@"InputRate"] intValue]==44100 && [begun[@"OutputRate"] intValue]==192000);
            const int64_t mark=newestEvent(begun);
            auto count=[&](NSString *name) { return eventsSince(diagnosticsOf(stored),mark,name).count; };
            std::vector<float> chunk(2*4096,.25f), sink192(2*192);
            double hal=0, next=0, readAt=0;
            const uint64_t seconds=8;
            for (fakeTicks=0;fakeTicks<44100*seconds;++fakeTicks) {
                const double ratio=stored.clockRate();
                hal+=ratio;
                stored.publishAnchor(fakeTicks,hal,1/ratio);
                while (next<=hal+512) {
                    stored.OnWriteMixedOutput({},0,next,chunk.data(),512*8);
                    next+=512;
                }
                if (fakeTicks>=readAt) {                    // 8 ms: 1536 frames at 192 kHz
                    for (unsigned done=0;done<1536;done+=192) manualRender(manualContext,sink192.data(),192);
                    readAt+=352.8;
                }
            }
            NSDictionary *steady=diagnosticsOf(stored);
            std::printf("44.1 to 192 kHz: lag %.1f ms at a %.1f ms target, %u underruns\n",[steady[@"LagMs"] doubleValue],
                        [steady[@"RefillTargetMs"] doubleValue],[steady[@"BufferRecoveries"] unsignedIntValue]);
            assert(count(@"underrun")==0 && count(@"initial-fill")==1 && [steady[@"DiscardedFrames"] intValue]==0);
            assert(sink192[2*191]>.2f && sink192[2*191]<.3f);
            assert(std::fabs([steady[@"LagMs"] doubleValue]-[steady[@"FloorMs"] doubleValue])<12);
            // HAL stops writing: the reader runs dry.
            for (unsigned i=0;i<400 && !count(@"underrun");++i) manualRender(manualContext,sink192.data(),192);
            assert(count(@"underrun")==1);
            const NSUInteger floors=count(@"floor-changed");
            assert([diagnosticsOf(stored)[@"LevelMs"] doubleValue]>0);     // the taps ahead are still there
            fakeTicks+=44100/10;                                           // 100 ms later
            for (unsigned i=0;i<20;++i) {
                sink192.assign(2*192,1);
                manualRender(manualContext,sink192.data(),192);
                assert(sink192[0]==0 && sink192[2*191]==0);
            }
            assert(count(@"underrun")==1 && count(@"recovered")==0 && count(@"floor-changed")==floors);
            // HAL writes again: one recovery, and the sound is back.
            for (unsigned i=0;i<8;++i,next+=512) stored.OnWriteMixedOutput({},0,next,chunk.data(),512*8);
            for (unsigned i=0;i<8;++i) manualRender(manualContext,sink192.data(),192);
            assert(count(@"underrun")==1 && count(@"recovered")==1 && sink192[2*191]>.2f);
        }
        stored.OnStopIO();
        stored.setHostClock(mach_absolute_time);

        // RingFrames below what the safety floor can need: the stream uses
        // twice the floor's ceiling plus a USB burst (2 x 72 ms) instead. In
        // the 1024 frames asked for, the read position could trail HAL by
        // 512 frames at most (11.6 ms at 44.1 kHz, 2.7 ms at 192 kHz), far
        // less than the floor, and HAL's writes would overflow the ring.
        settings[@"RatePolicy"]=@0;
        settings[@"RingFrames"]=@1024;
        stored.setSettings((__bridge CFPropertyListRef)settings);
        stored.setHostClock(fakeClock);
        assert(stored.OnStartIO()==noErr);
        {
            NSDictionary *begun=diagnosticsOf(stored);
            assert([begun[@"RingLimitFrames"] intValue]==6350 && [begun[@"OutputRate"] intValue]==44100);
            const int64_t mark=newestEvent(begun);
            std::vector<float> chunk(2*512,.25f), sink(2*22);
            double hal=0, next=0;
            unsigned readAt=0;
            for (fakeTicks=0;fakeTicks<44100*8ull;++fakeTicks) {
                const double ratio=stored.clockRate();
                hal+=ratio;
                stored.publishAnchor(fakeTicks,hal,1/ratio);
                while (next<=hal+512) {
                    stored.OnWriteMixedOutput({},0,next,chunk.data(),512*8);
                    next+=512;
                }
                if (fakeTicks>=readAt) {
                    for (unsigned done=0;done<352;done+=22) manualRender(manualContext,sink.data(),22);
                    readAt+=352;
                }
            }
            NSDictionary *d=diagnosticsOf(stored);
            std::printf("RingFrames 1024 at 44.1 kHz: %d frames in use, lag %.1f ms at a %.1f ms floor, %d dropped\n",
                        [d[@"RingLimitFrames"] intValue],[d[@"LagMs"] doubleValue],[d[@"FloorMs"] doubleValue],
                        [d[@"DiscardedFrames"] intValue]-[begun[@"DiscardedFrames"] intValue]);
            assert([d[@"DiscardedFrames"] intValue]==[begun[@"DiscardedFrames"] intValue]);
            assert(eventsSince(d,mark,@"underrun").count==0 && eventsSince(d,mark,@"overrun").count==0);
            assert([d[@"LagMs"] doubleValue]>=[d[@"FloorMs"] doubleValue]-4 && std::fabs([d[@"ClockPPM"] doubleValue])<300);
        }
        stored.OnStopIO();
        stored.setHostClock(mach_absolute_time);
        manualTest=false;
        // A bundle whose settings schema cannot be read gives settings
        // without any item. The stream then plays as without settings (the
        // signal passed through, the whole ring); read as settings, they
        // were a signal matrix of zeros (silence) in a ring of 1024 frames.
        {
            auto bareDevice=std::make_shared<Device>(context,aspl::DeviceParameters{});
            Output bare(bareDevice,"",simulatedPresence);
            bare.configure(std::make_shared<aspl::Storage>(context),nil);
            bare.loadStorage();
            assert([CFBridgingRelease(bare.copySettings()) count]==0);
            manualTest=true;
            assert(bare.OnStartIO()==noErr);
            std::vector<float> chunk(2*4096,.25f), sink(2*64);
            bare.OnWriteMixedOutput({},0,0,chunk.data(),4096*8);
            for (unsigned i=0;i<4;++i) manualRender(manualContext,sink.data(),64);
            assert(sink[0]==.25f && sink[127]==.25f);
            assert([diagnosticsOf(bare)[@"RingLimitFrames"] intValue]==65536);
            bare.OnStopIO();
            manualTest=false;
        }
        // The same at 192 kHz: 27648 frames.
        {
            auto journal=std::make_unique<DiagnosticJournal>();
            auto window=std::make_unique<DiagnosticWindow>();
            auto counters=std::make_unique<StreamCounters>();
            auto ring=std::make_unique<PlaybackRing>(*journal,*window,*counters);
            StreamConfig config=streamConfig(@{@"RingFrames":@1024},192000);
            assert(config.ringLimit==1024);
            ring->prepare(config,NAN);
            assert(ring->limitFrames()==27648);
            config=streamConfig(@{@"RingFrames":@40000},192000);
            ring->prepare(config,NAN);
            assert(ring->limitFrames()==40000);
        }
    }
} }
