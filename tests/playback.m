#import "../src/playback.m"
#include <assert.h>
// Stand in for an isochronous endpoint that accepts a request but delays its callback.
@interface DelayedPipe : NSObject
@property(copy) void (^completion)(IOReturn,IOUSBHostIsochronousFrame *);
@property(assign) IOUSBHostIsochronousFrame *frames;
@end
@implementation DelayedPipe
- (BOOL)enqueueIORequestWithData:(NSMutableData *)data frameList:(IOUSBHostIsochronousFrame *)list
                  frameListCount:(NSUInteger)count firstFrameNumber:(uint64_t)frame
                           error:(NSError **)error completionHandler:(void (^)(IOReturn,IOUSBHostIsochronousFrame *))completion {
    assert(data.length && count==maxMicroframes);
    (void)frame;
    (void)error;
    self.frames=list;
    self.completion=completion;
    return YES;
}
- (void)finish {
    self.completion(kIOReturnAborted,self.frames);
    self.completion=nil;
}
@end

// A DS-DAC-100 on a fake bus, enough for play() and streamAudio: every control
// command is answered, and isochronous transfers complete with the frames the
// DAC takes at 48 kHz, at once or `completionDelayMs` later. One chosen OUT
// transfer reports a microframe error, and from `holdFromTransfer` on no
// transfer completes until its pipe is aborted. The same class stands in for
// the device, its interfaces and its pipes.
static uint64_t busStart;
static double busTicksPerMs;
static unsigned outTransfers, failingOutTransfer, holdFromTransfer, completionDelayMs;
// More faults, by batch (the OUT transfer's number, from 1), each over
// [from, to); 0: none. Set only by streamWithFaults().
typedef struct {
    unsigned outErrorFrom, outErrorTo, outError2From, outError2To;  // OUT microframe 0 fails
    unsigned outStatusFrom, outStatusTo;  // the OUT transfer as a whole fails
    unsigned inErrorFrom, inErrorTo;      // IN microframe 3 fails
    unsigned silentFrom;                  // the DAC's feedback carries no frames from here on
    unsigned refuseFrom, refuseTo;        // the OUT transfer is refused with refuseCode
    IOReturn refuseCode;
} Faults;
static Faults faults;
static BOOL inBatches(unsigned batch,unsigned from,unsigned to) { return from && batch>=from && batch<to; }
static _Atomic int pendingTransfers;   // isochronous transfers not completed yet
// Control commands sent, in all and after a pipe was aborted (the transfers
// had timed out); alternate settings selected after an abort.
static _Atomic unsigned commandsSent, commandsAfterAbort, settingsAfterAbort;
static _Atomic bool pipesAborted;
static uint8_t lastOpcode, lastSequence;
typedef void (^Completion)(IOReturn);
@interface FakeBus : NSObject
@property unsigned address;
@property NSMutableArray<Completion> *held;
@end
@implementation FakeBus
- (BOOL)configureWithValue:(NSUInteger)value matchInterfaces:(BOOL)match error:(NSError **)error {
    (void)value; (void)match; (void)error;
    return YES;
}
- (uint64_t)frameNumberWithTime:(IOUSBHostTime *)time {
    (void)time;
    return (uint64_t)((mach_absolute_time()-busStart)/busTicksPerMs);
}
- (BOOL)selectAlternateSetting:(NSUInteger)setting error:(NSError **)error {
    (void)setting; (void)error;
    if (pipesAborted) ++settingsAfterAbort;
    return YES;
}
- (IOUSBHostPipe *)copyPipeWithAddress:(NSUInteger)address error:(NSError **)error {
    (void)error;
    FakeBus *pipe=[FakeBus new];
    pipe.address=(unsigned)address;
    pipe.held=[NSMutableArray array];
    return (IOUSBHostPipe *)pipe;
}
- (void)destroy {}
- (BOOL)abortWithOption:(IOUSBHostAbortOption)option error:(NSError **)error {
    (void)option; (void)error;
    pipesAborted=true;
    NSArray<Completion> *held;
    @synchronized (self) { held=[self.held copy]; [self.held removeAllObjects]; }
    for (Completion complete in held) complete(kIOReturnAborted);
    return YES;
}
- (BOOL)enqueueIORequestWithData:(NSMutableData *)data completionTimeout:(NSTimeInterval)timeout
                           error:(NSError **)error completionHandler:(IOUSBHostCompletionHandler)completion {
    (void)timeout; (void)error;
    uint8_t *p=data.mutableBytes;
    if (self.address==1) {   // command out
        ++commandsSent;
        if (pipesAborted) ++commandsAfterAbort;
        lastOpcode=p[2];
        lastSequence=p[3];
        completion(kIOReturnSuccess,data.length);
    } else {                 // its reply
        p[0]=1; p[1]=2; p[2]=lastOpcode; p[3]=lastSequence;
        completion(kIOReturnSuccess,4);
    }
    return YES;
}
- (BOOL)enqueueIORequestWithData:(NSMutableData *)data frameList:(IOUSBHostIsochronousFrame *)list
                  frameListCount:(NSUInteger)count firstFrameNumber:(uint64_t)frame
                           error:(NSError **)error completionHandler:(IOUSBHostIsochronousCompletionHandler)completion {
    (void)data; (void)frame; (void)error;
    const BOOL out=self.address==6;
    const unsigned transfer=out ? ++outTransfers : outTransfers+1;   // IN goes first, for the same batch
    if (out && inBatches(transfer,faults.refuseFrom,faults.refuseTo)) {
        if (error) *error=[NSError errorWithDomain:NSOSStatusErrorDomain code:faults.refuseCode userInfo:nil];
        return NO;
    }
    const BOOL failing=out && (transfer==failingOutTransfer || inBatches(transfer,faults.outErrorFrom,faults.outErrorTo) ||
                               inBatches(transfer,faults.outError2From,faults.outError2To));
    const BOOL transferFails=out && inBatches(transfer,faults.outStatusFrom,faults.outStatusTo);
    const BOOL inFails=!out && inBatches(transfer,faults.inErrorFrom,faults.inErrorTo);
    const BOOL silent=!out && faults.silentFrom && transfer>=faults.silentFrom;
    ++pendingTransfers;
    Completion complete=^(IOReturn status) {
        for (NSUInteger i=0;i<count;++i) {
            list[i].status=status ? status : failing && i==0 ? kIOReturnError : inFails && i==3 ? kIOReturnNoDevice : kIOReturnSuccess;
            list[i].completeCount=status ? 0 : out ? list[i].requestCount : silent ? 4 : 4+8*6;
        }
        --pendingTransfers;
        completion(status ? status : transferFails ? kIOReturnAborted : kIOReturnSuccess,list);
    };
    if (holdFromTransfer && transfer>=holdFromTransfer) {
        @synchronized (self) { [self.held addObject:complete]; }
    } else if (completionDelayMs) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,completionDelayMs*NSEC_PER_MSEC),
                       dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE,0),^{ complete(kIOReturnSuccess); });
    } else {
        complete(kIOReturnSuccess);
    }
    return YES;
}
@end
IOUSBHostInterface *openInterface(IOUSBHostDevice *device,unsigned number) {
    (void)device; (void)number;
    return (IOUSBHostInterface *)[FakeBus new];
}
IOUSBHostDevice *openDevice(void) { return (IOUSBHostDevice *)[FakeBus new]; }
int bootDAC(const char *path) { (void)path; return 0; }

typedef struct {
    unsigned iterations, frameErrors, timeouts, stopResult, pendingAtStop;
    int realtime;
    BOOL started;
    unsigned enqueueErrors;
    int64_t persistedMs, persistedBatches, clockLostMs, sent, missed;
    int64_t frameErrorMicroframe, frameErrorIn;   // the last frame error's
} Stream;
static int keepStreaming(void *context) {
    Stream *s=context;
    if (s->iterations) { --s->iterations; return 1; }
    s->pendingAtStop=(unsigned)pendingTransfers;
    return 0;
}
static void streamStarted(void *context,int ok) { ((Stream *)context)->started=ok; }
static unsigned renderMode, afterMode;   // x86 MXCSR while rendering and after the stream
static void silence(void *context,float *stereo,unsigned frames) {
    (void)context;
#if defined(__x86_64__)
    renderMode=_mm_getcsr();
#endif
    memset(stereo,0,frames*2*sizeof(float));
}
static void silenceDSD(void *context,uint32_t *words,unsigned blocks) {
    (void)context; (void)words; (void)blocks;   // the transport's DSD silence stays
}
static void streamEvent(void *context,unsigned type,int64_t a,int64_t b,int64_t c) {
    Stream *s=context;
    if (type==DSDACEventFrameError) { ++s->frameErrors; s->frameErrorMicroframe=a; s->frameErrorIn=c; }
    if (type==DSDACEventTimeout) ++s->timeouts;
    if (type==DSDACEventTransportStop) { s->stopResult=(unsigned)a; s->sent=b; s->missed=c; }
    if (type==DSDACEventRealtime) s->realtime=(int)a;
    if (type==DSDACEventEnqueueError) ++s->enqueueErrors;
    if (type==DSDACEventErrorsPersisted) { s->persistedMs=a; s->persistedBatches=b; }
    if (type==DSDACEventClockLost) s->clockLostMs=a;
}
static TransferSettings streamSettings;
static unsigned streamClockLossMs;     // 0: the profile's
static const Rate *streamRate=&rates[1];
static BOOL streamDSD;
static void *runStream(void *context) {
    @autoreleasepool {
        BOOL announced=NO;
        BOOL ok=streamAudio((IOUSBHostDevice *)[FakeBus new],streamRate,streamDSD ? NULL : silence,streamDSD ? silenceDSD : NULL,
                            keepStreaming,streamStarted,context,&announced,streamSettings);
#if defined(__x86_64__)
        afterMode=_mm_getcsr();
#endif
        return ok && announced ? context : NULL;
    }
}
// Streams `iterations` batches on a thread of its own, as the driver does.
static Stream stream(unsigned iterations,unsigned failing,unsigned hold,unsigned delayMs,unsigned timeoutMs) {
    Stream result={.iterations=iterations};
    outTransfers=0;
    commandsSent=commandsAfterAbort=settingsAfterAbort=0;
    pipesAborted=false;
    failingOutTransfer=failing;
    holdFromTransfer=hold;
    completionDelayMs=delayMs;
    streamSettings=transferSettings(@{@"Profile":@"Custom",@"PCMWarmupMs":@0});
    streamSettings.timeoutMs=timeoutMs;
    if (streamClockLossMs) streamSettings.clockLossMs=streamClockLossMs;
    dacSetEventHandler(streamEvent,&result);
    pthread_t thread;
    void *ok=NULL;
    assert(!pthread_create(&thread,NULL,runStream,&result) && !pthread_join(thread,&ok));
    dacSetEventHandler(NULL,NULL);
    if (!ok) result.stopResult+=100;   // streamAudio reported a failure
    return result;
}
// A stream of `iterations` 8 ms batches with `f`, at 48 kHz PCM or DSD64,
// ClockLossMs at 128: failures persist once 17 batches in a row fail (136 ms).
static Stream streamWithFaults(unsigned iterations,Faults f,unsigned hold,unsigned timeoutMs,BOOL dsd) {
    faults=f;
    streamClockLossMs=128;
    streamDSD=dsd;
    streamRate=dsd ? &rates[6] : &rates[1];
    Stream s=stream(iterations,0,hold,0,timeoutMs);
    faults=(Faults){0};
    streamClockLossMs=0;
    streamDSD=NO;
    streamRate=&rates[1];
    assert(pendingTransfers==0);   // all completed or aborted before streamAudio returned
    return s;
}
// play() as the driver, the DSF player and Studio call it, on the thread
// given: it sets its own QoS and asks for real-time scheduling.
static int playRealtime(void) {
    Stream s={.iterations=3,.realtime=-1};
    outTransfers=failingOutTransfer=holdFromTransfer=completionDelayMs=0;
    dacSetEventHandler(streamEvent,&s);
    playDAC("/nonexistent/KORGUA",48000,silence,keepStreaming,streamStarted,&s);
    dacSetEventHandler(NULL,NULL);
    return s.realtime;
}
static void *playRealtimeThread(void *result) { *(int *)result=playRealtime(); return NULL; }

int main(void) { @autoreleasepool {
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    busTicksPerMs=1e6*timebase.denom/timebase.numer;
    busStart=mach_absolute_time();
    {
        // A microframe error that the stream rides through is reported once,
        // and the stream that then stops normally ends as stopped, not failed:
        // in a batch checked while streaming, in the last batch (checked when
        // the stream stops), and among several batches still in flight then.
        Stream checked=stream(16,10,0,0,1000), last=stream(16,16,0,0,1000), inFlight=stream(16,15,0,30,1000);
        // A stream that stops normally mutes the DAC and stops its runtime.
        const unsigned normalCommands=commandsSent;
        assert(normalCommands>=2 && !pipesAborted);
        for (unsigned i=0;i<3;++i) {
            const Stream s=i==0 ? checked : i==1 ? last : inFlight;
            assert(s.started && s.frameErrors==1 && s.timeouts==0 && s.stopResult==1);
        }
        assert(inFlight.pendingAtStop>=6);   // three batches or more, IN and OUT
        assert(pendingTransfers==0);         // all completed before streamAudio returned
#if defined(__x86_64__)
        // Intel: subnormals flushed while the stream renders, and only then.
        assert((renderMode&0x8040)==0x8040 && !(afterMode&0x8040));
#else
        (void)renderMode; (void)afterMode;
#endif
        // Transfers that never complete: the stop waits one timeout for all of
        // them, then aborts the pipes and reports the stream as timed out.
        const uint64_t t0=mach_absolute_time();
        Stream hung=stream(16,0,12,0,100);
        const double waited=(mach_absolute_time()-t0)/busTicksPerMs;
        assert(hung.timeouts==1 && hung.stopResult==100+2 && pendingTransfers==0);
        assert(waited<1000);
        // After the timeout nothing more is asked of the DAC: it answers no
        // command either, and each would wait out a timeout of its own while
        // the driver's StopIO waits for this thread. (This bus answers at
        // once, so the commands are counted, not timed.)
        assert(pipesAborted && commandsAfterAbort==0 && settingsAfterAbort==0 && commandsSent<normalCommands);
        // Real-time scheduling is reported as granted only where it took
        // effect: on the driver's own thread and on Studio's playback thread,
        // not on a dispatch worker thread, which accepts the request but keeps
        // its ordinary scheduling (DSDAC Studio once streamed from one).
        int realtime=-1;
        pthread_t thread;
        assert(!pthread_create(&thread,NULL,playRealtimeThread,&realtime) && !pthread_join(thread,NULL));
        assert(realtime==KERN_SUCCESS);
        __block int studio=-1;
        dispatch_semaphore_t done=dispatch_semaphore_create(0);
        NSThread *player=[[NSThread alloc] initWithBlock:^{ studio=playRealtime(); dispatch_semaphore_signal(done); }];
        player.qualityOfService=NSQualityOfServiceUserInitiated;
        [player start];
        dispatch_semaphore_wait(done,DISPATCH_TIME_FOREVER);
        assert(studio==KERN_SUCCESS);
        __block int worker=-1;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{ worker=playRealtime(); dispatch_semaphore_signal(done); });
        dispatch_semaphore_wait(done,DISPATCH_TIME_FOREVER);
        assert(worker==KERN_NOT_SUPPORTED);
    }
    {
        // Failures that persist: from batch 8 on, 17 batches fail (136 ms over
        // the 128 ms allowed) and the stream stops as failed (100: streamAudio
        // returned NO). Shorter runs are ridden through, and a batch that
        // goes through clears the count.
        const unsigned never=~0u;
        Stream recover=streamWithFaults(36,(Faults){.outErrorFrom=8,.outErrorTo=17,.outError2From=20,.outError2To=29},0,1000,NO);
        assert(recover.started && recover.frameErrors==18 && recover.persistedMs==0 && recover.stopResult==1);
        assert(outTransfers==36 && recover.frameErrorMicroframe==0);   // every batch went out
        Stream persist=streamWithFaults(36,(Faults){.outErrorFrom=8,.outErrorTo=never},0,1000,NO);
        assert(persist.persistedMs==136 && persist.persistedBatches==17 && persist.frameErrors>=17 && persist.stopResult==100);
        // The OUT transfer as a whole fails, its microframes fine.
        Stream status=streamWithFaults(36,(Faults){.outStatusFrom=8,.outStatusTo=11},0,1000,NO);
        assert(status.frameErrors==0 && status.persistedMs==0 && status.stopResult==1);
        Stream statusPersist=streamWithFaults(36,(Faults){.outStatusFrom=8,.outStatusTo=never},0,1000,NO);
        assert(statusPersist.frameErrors==0 && statusPersist.persistedMs==136 && statusPersist.persistedBatches==17 &&
               statusPersist.stopResult==100);
        // The DAC's feedback stops: its clock has stopped (after 136 ms without frames).
        Stream lost=streamWithFaults(36,(Faults){.silentFrom=8},0,1000,NO);
        assert(lost.clockLostMs==136 && lost.persistedMs==0 && lost.stopResult==100);
        // A few transfers refused: reported, and the stream goes on.
        Stream refused=streamWithFaults(36,(Faults){.refuseFrom=8,.refuseTo=11,.refuseCode=kIOReturnNoResources},0,1000,NO);
        assert(refused.enqueueErrors==3 && refused.persistedMs==0 && refused.stopResult==1);
        // Refused while no completion comes back: the failures add up to 17
        // batches; then the stop waits one timeout for those in flight.
        Stream refusedHeld=streamWithFaults(36,(Faults){.refuseFrom=8,.refuseTo=never,.refuseCode=kIOReturnNoResources},8,100,NO);
        assert(refusedHeld.enqueueErrors==17 && refusedHeld.persistedMs==136 && refusedHeld.persistedBatches==17);
        assert(refusedHeld.timeouts==1 && refusedHeld.stopResult==100+2);
        // Too late for the bus (kIOReturnIsoTooOld): not an error, but those
        // 3 batches' 64 microframes each count as missed.
        Stream tooOld=streamWithFaults(36,(Faults){.refuseFrom=8,.refuseTo=11,.refuseCode=kIOReturnIsoTooOld},0,1000,NO);
        assert(tooOld.enqueueErrors==0 && tooOld.frameErrors==0 && tooOld.stopResult==1 && tooOld.missed==3*64);
        // DSD: errors on the IN side.
        Stream dsd=streamWithFaults(36,(Faults){.inErrorFrom=8,.inErrorTo=11},0,1000,YES);
        assert(dsd.started && dsd.frameErrors==3 && dsd.frameErrorMicroframe==3 && dsd.frameErrorIn==kIOReturnNoDevice);
        assert(dsd.persistedMs==0 && dsd.stopResult==1);
        Stream dsdPersist=streamWithFaults(36,(Faults){.inErrorFrom=8,.inErrorTo=never},0,1000,YES);
        assert(dsdPersist.persistedMs==136 && dsdPersist.persistedBatches==17 && dsdPersist.stopResult==100);
    }
    TransferSettings standard=transferSettings(nil);
    assert(standard.batchMs==8 && standard.slots==6 && standard.leadMs==8 && standard.warmupMs==120);
    assert(transferSettings(@{@"Profile":@"LowLatency"}).batchMs==4);
    assert(transferSettings(@{@"Profile":@"Stable"}).slots==10);
    TransferSettings custom=transferSettings(@{@"Profile":@"Custom",@"BatchMs":@4.5,
        @"QueueDepth":@12,@"ScheduleLeadMs":@99,@"PCMWarmupMs":@0});
    assert(custom.batchMs==8 && custom.slots==12 && custom.leadMs==8 && custom.warmupMs==0);
    // Each batch goes out as far ahead as the queue holds, or as the schedule
    // lead asks when that is more: waiting longer than the lead allows would
    // reschedule every batch.
    assert(transferAheadMs(standard)==40);
    TransferSettings longLead=transferSettings(@{@"Profile":@"Custom",@"BatchMs":@4,@"QueueDepth":@4,@"ScheduleLeadMs":@24});
    assert(longLead.leadMs==24 && transferAheadMs(longLead)==24);
    assert(pcmWord(NAN)==0x40000000 && pcmWord(INFINITY)==pcmWord(0) && pcmWord(-INFINITY)==pcmWord(0));
    assert(pcmWord(1)==0x407fffff && pcmWord(-1)==0x40800000);
    assert(pcmWord(.5)==0x40400000 && pcmWord(-.5)==0x40c00000);
    assert(pcmWord(2)==pcmWord(1) && pcmWord(-2)==pcmWord(-1));
    DelayedPipe *input=[DelayedPipe new], *output=[DelayedPipe new];
    __weak Batch *pending;
    @autoreleasepool {
        Batch *batch=[Batch new];
        pending=batch;
        batch->microframes=maxMicroframes;
        batch->group=dispatch_group_create();
        batch->incoming=[NSMutableData dataWithLength:maxMicroframes*rates[0].maxPacket];
        batch->outgoing=[batch->incoming mutableCopy];
        unsigned phase=0;
        assert(queueBatch(batch,(id)input,(id)output,0,&rates[0],NULL,NULL,NULL,&phase,NO));
        [input finish];
        BOOL timedOut=NO;
        assert(!validate(batch,dispatch_time(DISPATCH_TIME_NOW,10*NSEC_PER_MSEC),&timedOut) && timedOut);
    }
    @autoreleasepool {
        Batch *batch=pending;
        assert(batch && output.frames==batch->tx);
        [output finish];
        BOOL timedOut=NO;
        assert(!validate(batch,DISPATCH_TIME_NOW,&timedOut) && !timedOut);
    }
    assert(pending==nil);
} }
