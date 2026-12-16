#include "pcm24.h"
#import <IOUSBHost/IOUSBHost.h>
#include "playback.h"
#include "diagnostic-events.h"
#include <stdatomic.h>
#include <math.h>
#include <os/log.h>
#include <stdio.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <stdarg.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/thread_policy.h>

IOUSBHostDevice *openDevice(void);
IOUSBHostInterface *openInterface(IOUSBHostDevice *device,unsigned number);

// The handler and its context change together under a sequence count (odd
// while changing): a reader takes a pair only when the count was even and the
// same before and after, so it never calls a handler with another context.
static _Atomic(DACEventHandler) eventHandler;
static _Atomic(void *) eventContext;
static atomic_uint eventSequence;
void dacSetEventHandler(DACEventHandler handler,void *context) {
    atomic_fetch_add(&eventSequence,1);
    atomic_store(&eventHandler,handler);
    atomic_store(&eventContext,context);
    atomic_fetch_add(&eventSequence,1);
}
static void dacEvent(unsigned type,int64_t a,int64_t b,int64_t c) {
    for (unsigned tries=0;tries<64;++tries) {
        const unsigned before=atomic_load(&eventSequence);
        if (before&1) continue;
        DACEventHandler handler=atomic_load(&eventHandler);
        void *context=atomic_load(&eventContext);
        if (atomic_load(&eventSequence)!=before) continue;
        if (handler) handler(context,type,a,b,c);
        return;
    }
}
static double ticksToMs(uint64_t ticks) {
    static mach_timebase_info_data_t timebase;
    if (!timebase.denom) mach_timebase_info(&timebase);
    return ticks*(double)timebase.numer/timebase.denom/1e6;
}

// Tools print to the terminal. The HAL driver has no terminal, so keep the
// reason for a transport failure in the unified log as well.
static void transportError(const char *format,...) __attribute__((format(printf,1,2)));
static void transportError(const char *format,...) {
    char message[512];
    va_list args;
    va_start(args,format);
    vsnprintf(message,sizeof message,format,args);
    va_end(args);
    fprintf(stderr,"%s\n",message);
    os_log_error(OS_LOG_DEFAULT,"DS-DAC transport: %{public}s",message);
}

@interface Commands : NSObject
@property IOUSBHostPipe *input;
@property IOUSBHostPipe *output;
@property uint8_t sequence;
@end
@implementation Commands
@end

// Interrupt pipes do not accept a nonzero USB completion timeout. Bound their
// asynchronous transfers here so a disconnected or stalled device releases HAL.
static BOOL interruptTransfer(IOUSBHostPipe *pipe, NSMutableData *data, NSUInteger *count,NSError **error) {
    dispatch_semaphore_t done=dispatch_semaphore_create(0);
    __block IOReturn result=kIOReturnError;
    __block NSUInteger size=0;
    if (![pipe enqueueIORequestWithData:data completionTimeout:0 error:error
                      completionHandler:^(IOReturn status,NSUInteger bytes) {
        (void)data.bytes; // Keep the buffer alive through a late completion.
        result=status;
        size=bytes;
        dispatch_semaphore_signal(done);
    }]) return NO;
    if (dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,NSEC_PER_SEC))) {
        [pipe abortWithOption:IOUSBHostAbortOptionAsynchronous error:NULL];
        return NO;
    }
    *count=size;
    return result==kIOReturnSuccess;
}

static BOOL command(Commands *c,uint8_t op,const uint8_t *payload,size_t length) {
    uint8_t seq=c.sequence++;
    uint8_t header[]={1,(uint8_t)(length+2),op,seq};
    NSMutableData *tx=[NSMutableData dataWithBytes:header length:4];
    [tx appendBytes:payload length:length];
    NSUInteger n=0;
    NSError *error=nil;
    if (interruptTransfer(c.output,tx,&n,&error) && n==tx.length) {
        for (int attempt=0;attempt<12;++attempt) {
            NSMutableData *reply=[NSMutableData dataWithLength:64];
            if (!interruptTransfer(c.input,reply,&n,&error)) break;
            const uint8_t *p=reply.bytes;
            if (n>=4 && p[0]==1 && p[3]==seq) {
                if (p[2]==op && (NSUInteger)p[1]+2<=n) return YES;
                break;
            }
        }
    }
    dacEvent(DSDACEventControlError,op,0,0);
    transportError("Control opcode %02x failed: %s",op,error ? error.description.UTF8String : "invalid reply");
    return NO;
}

static BOOL regWrite(Commands *c,uint8_t reg,uint16_t value) {
    uint8_t bytes[]={reg,(uint8_t)(value>>8),(uint8_t)value};
    return command(c,2,bytes,sizeof bytes);
}

static BOOL spi(Commands *c,uint8_t value) {
    uint8_t bytes[]={0,8,4,0,0,0,value};
    return command(c,0x12,bytes,sizeof bytes);
}

typedef struct { unsigned rate, alternate, maxPacket; uint16_t clock; uint8_t selector; } Rate;
static const Rate rates[]={
    {44100,1,60,0x11,0x40},{48000,1,60,0x111,0x43},
    {88200,2,108,0x10,0x41},{96000,2,108,0x110,0x44},
    {176400,3,204,0,0x42},{192000,3,204,0x100,0x45},
    {2822400,5,100,0x11,0x4c},{5644800,6,196,0x10,0x4d}
};

enum { maxMicroframes=64 };
typedef struct { unsigned batchMs, slots, leadMs, warmupMs, timeoutMs, clockLossMs; } TransferSettings;

static unsigned boundedSetting(NSDictionary *settings, NSString *key,
                               unsigned minimum, unsigned maximum, unsigned fallback) {
    id value=settings[key];
    if (![value isKindOfClass:[NSNumber class]] ||
        CFGetTypeID((__bridge CFTypeRef)value)==CFBooleanGetTypeID()) return fallback;
    double number=[value doubleValue];
    return number>=minimum && number<=maximum && floor(number)==number ? (unsigned)number : fallback;
}

static TransferSettings transferSettings(NSDictionary *settings) {
    TransferSettings standard={8,6,8,120,1000,512};
    NSString *profile=settings[@"Profile"];
    if ([@"LowLatency" isEqual:profile]) standard=(TransferSettings){4,5,4,120,1000,512};
    if ([@"Stable" isEqual:profile]) standard=(TransferSettings){8,10,12,120,1000,512};
    if ([@"Custom" isEqual:profile]) {
        standard.batchMs=boundedSetting(settings,@"BatchMs",4,8,standard.batchMs);
        standard.slots=boundedSetting(settings,@"QueueDepth",4,12,standard.slots);
        standard.leadMs=boundedSetting(settings,@"ScheduleLeadMs",4,24,standard.leadMs);
        standard.warmupMs=boundedSetting(settings,@"PCMWarmupMs",0,1000,standard.warmupMs);
    }
    standard.timeoutMs=boundedSetting(settings,@"TimeoutMs",250,2000,standard.timeoutMs);
    standard.clockLossMs=boundedSetting(settings,@"ClockLossMs",128,2000,standard.clockLossMs);
    return standard;
}

@interface Batch : NSObject {
@public
    IOUSBHostIsochronousFrame rx[maxMicroframes], tx[maxMicroframes];
    NSMutableData *incoming,*outgoing;
    dispatch_group_t group;
    unsigned microframes;
    uint64_t frame;   // first USB frame of the batch
    BOOL submitted, inputQueued, outputQueued;
    IOReturn inStatus,outStatus;
}
@end
@implementation Batch
@end

static uint32_t pcmWord(float sample) {
    return 0x40000000 | ((uint32_t)pcm24Sample(sample) & 0xffffff);
}

static BOOL queueBatch(Batch *batch, IOUSBHostPipe *input, IOUSBHostPipe *output,
                       uint64_t frame, const Rate *rate, DACRender render,DACRenderDSD dsdRender,void *ctx,
                       unsigned *phase, BOOL feedback) {
    uint8_t *dst=batch->outgoing.mutableBytes;
    BOOL dsd=rate->alternate>=5;
    unsigned blockSize=dsd ? 16 : 8;
    NSUInteger offset=0;
    for (unsigned i=0;i<batch->microframes;++i) {
        *phase+=dsd ? rate->rate/64 : rate->rate;
        unsigned frames=*phase/8000;
        *phase%=8000;
        if (feedback && batch->rx[i].completeCount>=4) {
            unsigned bytes=batch->rx[i].completeCount-4;
            if (bytes && bytes%blockSize==0 && bytes+4<=rate->maxPacket) frames=bytes/blockSize;
        }
        // A PCM packet holds at most 25 stereo frames (204 bytes at 192 kHz),
        // the size of the sample buffer below; never ask for more.
        if (!dsd && frames>25) frames=25;
        uint32_t *words=(uint32_t *)(dst+offset);
        words[0]=0xaaaa | (frames<<16);
        if (dsd) {
            for (unsigned j=0;j<4*frames;++j) words[1+j]=0x69696969;
            if (dsdRender) dsdRender(ctx,words+1,frames);
        } else {
            float samples[50]={0};
            if (render) render(ctx,samples,frames);
            for (unsigned j=0;j<2*frames;++j) words[1+j]=pcmWord(samples[j]);
        }
        batch->tx[i]=(IOUSBHostIsochronousFrame){.requestCount=4+blockSize*frames};
        batch->rx[i]=(IOUSBHostIsochronousFrame){.requestCount=rate->maxPacket};
        offset+=batch->tx[i].requestCount;
    }
    NSError *error=nil;
    batch->inputQueued=NO;
    batch->outputQueued=NO;
    dispatch_group_enter(batch->group);
    BOOL ok=[input enqueueIORequestWithData:batch->incoming frameList:batch->rx frameListCount:batch->microframes
                     firstFrameNumber:frame error:&error completionHandler:^(IOReturn status,IOUSBHostIsochronousFrame *list){
        (void)list;
        batch->inStatus=status;
        dispatch_group_leave(batch->group);
    }];
    batch->inputQueued=ok;
    if (!ok) dispatch_group_leave(batch->group);
    if (ok) {
        dispatch_group_enter(batch->group);
        ok=[output enqueueIORequestWithData:batch->outgoing frameList:batch->tx frameListCount:batch->microframes
                       firstFrameNumber:frame error:&error completionHandler:^(IOReturn status,IOUSBHostIsochronousFrame *list){
            (void)list;
            batch->outStatus=status;
            dispatch_group_leave(batch->group);
        }];
        batch->outputQueued=ok;
        if (!ok) dispatch_group_leave(batch->group);
    }
    if (!ok && error && (IOReturn)error.code==kIOReturnIsoTooOld) ok=YES;
    if (!ok) dacEvent(DSDACEventEnqueueError,error ? error.code : 0,(int64_t)frame,0);
    if (!ok) transportError("USB scheduling at frame %llu: %s",(unsigned long long)frame,
                            error ? error.description.UTF8String : "unknown error");
    batch->submitted=YES;
    batch->frame=frame;
    return ok;
}

// Whether the batch's transfers have completed (never waits).
static BOOL completed(Batch *batch) {
    return !batch->submitted || !dispatch_group_wait(batch->group,DISPATCH_TIME_NOW);
}

// Sleeps the transport thread until the controller reaches USB frame `target`.
static void waitForFrame(IOUSBHostDevice *device,uint64_t target,double ticksPerMs) {
    const uint64_t start=mach_absolute_time(), now=[device frameNumberWithTime:NULL];
    if (now>=target) return;
    // Never more than a few batches: the target is at most the queue ahead.
    const uint64_t frames=MIN(target-now,(uint64_t)64);
    mach_wait_until(start+(uint64_t)(frames*ticksPerMs));
}

static BOOL validate(Batch *batch,dispatch_time_t deadline,BOOL *timedOut) {
    if (!batch->submitted) return YES;
    if (dispatch_group_wait(batch->group,deadline)) {
        *timedOut=YES;
        return NO;
    }
    for (unsigned i=0;i<batch->microframes;++i) {
        // The controller can miss an individual microframe while other frames
        // in this batch complete. Audio already in the past cannot be replayed.
        BOOL txError=batch->outputQueued && batch->tx[i].status!=kIOReturnIsoTooOld &&
            (batch->tx[i].status || batch->tx[i].completeCount!=batch->tx[i].requestCount);
        BOOL rxError=batch->inputQueued && batch->rx[i].status &&
            batch->rx[i].status!=kIOReturnUnderrun && batch->rx[i].status!=kIOReturnIsoTooOld;
        if (txError || rxError) {
            dacEvent(DSDACEventFrameError,i,batch->tx[i].status,batch->rx[i].status);
            transportError("Isochronous frame %u: OUT %08x %u/%u IN %08x %u",i,
                    batch->tx[i].status,batch->tx[i].completeCount,batch->tx[i].requestCount,
                    batch->rx[i].status,batch->rx[i].completeCount);
            return NO;
        }
    }
    return (!batch->outputQueued || batch->outStatus==0 || batch->outStatus==kIOReturnIsoTooOld) &&
           (!batch->inputQueued || batch->inStatus==0 || batch->inStatus==kIOReturnUnderrun ||
            batch->inStatus==kIOReturnIsoTooOld);
}

// Run the transport like an audio I/O thread. Ordinary QoS lets a busy
// desktop delay the thread until the whole USB queue has played out.
static void requestRealtime(unsigned batchMs) {
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    const double ticksPerMs=1e6*timebase.denom/timebase.numer;
    thread_time_constraint_policy_data_t policy={
        .period=(uint32_t)(batchMs*ticksPerMs),
        // Half a batch: rendering takes well under that, and a tight budget
        // lets the kernel demote the thread when the CPU runs slowly.
        .computation=(uint32_t)(ticksPerMs*batchMs/2),
        .constraint=(uint32_t)(batchMs*ticksPerMs),
        .preemptible=TRUE};
    kern_return_t status=thread_policy_set(pthread_mach_thread_np(pthread_self()),THREAD_TIME_CONSTRAINT_POLICY,
                                           (thread_policy_t)&policy,THREAD_TIME_CONSTRAINT_POLICY_COUNT);
    dacEvent(DSDACEventRealtime,status,batchMs*1000,batchMs*500);
    if (status!=KERN_SUCCESS) transportError("Real-time scheduling unavailable: %d",status);
}

static BOOL streamAudio(IOUSBHostDevice *device,const Rate *rate,DACRender render,DACRenderDSD dsdRender,DACRunning running,
                        DACStarted started,void *ctx,BOOL *announced,TransferSettings settings) {
    NSError *error=nil;
    if (![device configureWithValue:1 matchInterfaces:YES error:&error]) return NO;
    IOUSBHostInterface *control=openInterface(device,0), *audio=openInterface(device,1);
    Commands *c=[Commands new];
    c.output=[control copyPipeWithAddress:1 error:&error];
    c.input=[control copyPipeWithAddress:0x81 error:&error];
    if (!c.input || !c.output || !audio) {
        transportError("Missing runtime interfaces");
        [audio destroy];
        [control destroy];
        return NO;
    }
    const uint8_t high[]={4,1},out[]={4,8},in[]={3,0};
    BOOL dsd=rate->alternate>=5;
    BOOL ok=command(c,0x22,high,2) && command(c,0x20,out,2) && command(c,0x20,in,2)
        && spi(c,rate->selector) && [audio selectAlternateSetting:rate->alternate error:&error] && regWrite(c,1,rate->clock) && regWrite(c,0,2)
        && regWrite(c,5,0) && regWrite(c,2,dsd ? 0xc0c0 : 0x0101) && regWrite(c,4,dsd ? 0xc0 : 0) && regWrite(c,3,0);
    IOUSBHostPipe *rx=ok ? [audio copyPipeWithAddress:0x82 error:&error] : nil;
    IOUSBHostPipe *tx=ok ? [audio copyPipeWithAddress:6 error:&error] : nil;
    ok=rx && tx;
    // `slots` batches of audio stay queued ahead of the DAC, as before, but the
    // transport no longer waits for each completion to queue the next batch:
    // completions are delivered on an ordinary dispatch queue, and a busy
    // desktop (window switches, memory pressure) can hold them back for tens
    // of milliseconds, which used to stop the transport and break the sound.
    // This real-time thread paces itself by the USB frame clock instead, with
    // spare buffers to queue into while completions are late; it checks each
    // batch's completion when it arrives.
    enum { spareBuffers=24 };   // 192 ms of late completions at 8 ms batches
    const unsigned buffers=settings.slots+spareBuffers;
    NSMutableArray<Batch *> *pool=[NSMutableArray array];
    for (unsigned i=0;i<buffers;++i) {
        Batch *b=[Batch new];
        b->group=dispatch_group_create();
        b->microframes=settings.batchMs*8;
        b->incoming=[NSMutableData dataWithLength:b->microframes*rate->maxPacket];
        b->outgoing=[NSMutableData dataWithLength:b->microframes*rate->maxPacket];
        [pool addObject:b];
    }
    requestRealtime(settings.batchMs);
    dacEvent(DSDACEventTransportStart,rate->rate,settings.batchMs,settings.slots);
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    const double ticksPerMs=1e6*timebase.denom/timebase.numer;
    uint64_t lastIteration=0;
    uint64_t frame=[device frameNumberWithTime:NULL]+MAX(12,settings.leadMs);
    unsigned phase=0;
    __block unsigned emptyBatches=0;
    uint64_t reschedules=0;
    __block uint64_t feedbackFrames=0, sentFrames=0, missedMicroframes=0, failedBatches=0;
    __block unsigned failingMs=0;
    __block BOOL timedOut=NO;
    BOOL unmuted=NO, completionsLate=NO;
    uint64_t readyFrame=0;
    uint64_t checked=0;   // batches whose completion has been checked, in order
    // Checks one completed batch: errors, and the frames the DAC took and sent.
    BOOL (^check)(Batch *)=^BOOL(Batch *b) {
        BOOL valid=validate(b,dispatch_time(DISPATCH_TIME_NOW,settings.timeoutMs*NSEC_PER_MSEC),&timedOut);
        // A batch that completed with errors has already played out. Keep the
        // stream alive and let the next batches cover the gap. Restarting the
        // DAC costs far more audio than a few missed microframes.
        if (valid) failingMs=0;
        else if (!timedOut) {
            ++failedBatches;
            failingMs+=settings.batchMs;
            valid=failingMs<=settings.clockLossMs;
            if (!valid) {
                dacEvent(DSDACEventErrorsPersisted,failingMs,(int64_t)failedBatches,0);
                transportError("Isochronous errors persisted for %u ms",failingMs);
            }
        }
        if (valid && b->submitted && *announced) {
            unsigned blockFrames=0;
            for (unsigned i=0;i<b->microframes;++i) {
                unsigned bytes=b->rx[i].completeCount;
                unsigned stride=dsd ? 16 : 8;
                if (bytes>4 && (bytes-4)%stride==0) blockFrames+=(bytes-4)/stride;
                if (b->outputQueued && b->tx[i].status==0 && b->tx[i].completeCount>=4)
                    sentFrames+=(b->tx[i].completeCount-4)/stride;
                else ++missedMicroframes;
            }
            feedbackFrames+=blockFrames;
            emptyBatches=blockFrames ? 0 : emptyBatches+1;
            if (emptyBatches*settings.batchMs>settings.clockLossMs) {
                dacEvent(DSDACEventClockLost,emptyBatches*settings.batchMs,0,0);
                transportError("Device sample clock stopped");
                valid=NO;
            }
        }
        return valid;
    };
    for (uint64_t j=0;ok && running(ctx);++j) @autoreleasepool {
        // The first `slots` batches go out at once; each later one when the DAC
        // is `slots`-1 batches before it, where the oldest batch's completion
        // used to let it go.
        if (j>=settings.slots) waitForFrame(device,frame-(settings.slots-1)*settings.batchMs,ticksPerMs);
        const uint64_t iteration=mach_absolute_time();
        if (lastIteration) {
            const uint64_t gap=iteration-lastIteration;
            dacEvent(DSDACStatLoopGap,(int64_t)gap,0,0);
            // Iterations are paced by the USB clock. Much longer than two
            // batches means this thread itself was not scheduled.
            if (*announced && ticksToMs(gap)>3.0*settings.batchMs)
                dacEvent(DSDACEventWorkerStall,(int64_t)ticksToMs(gap),settings.batchMs,0);
        }
        lastIteration=iteration;
        // Check the batches that have completed since the last iteration.
        while (ok && checked<j && completed(pool[checked%buffers])) ok=check(pool[checked++%buffers]);
        // Completions this late do not touch the sound now; note them once.
        if (ok && checked<j) {
            const uint64_t now=[device frameNumberWithTime:NULL];
            Batch *oldest=pool[checked%buffers];
            const int64_t late=(int64_t)now-(int64_t)(oldest->frame+settings.batchMs);
            if (late>3*(int64_t)settings.batchMs && !completionsLate) {
                completionsLate=YES;
                dacEvent(DSDACEventCompletionLate,late,(int64_t)(j-checked),0);
            } else if (late<=(int64_t)settings.batchMs) completionsLate=NO;
        }
        // Every buffer in flight: only now wait for the oldest.
        while (ok && j-checked>=buffers) ok=check(pool[checked++%buffers]);
        if (!ok) break;
        Batch *b=pool[j%buffers];
        // Unmute once the first batch has gone through and the queue is full.
        if (!unmuted && checked>=1 && j>=settings.slots) {
            unmuted=YES;
            ok=spi(c,0x3f) && regWrite(c,0,3);
            // Keep feeding silence while the analog output settles after unmute.
            // HAL must not start delivering a short sound during that interval.
            if (ok) readyFrame=[device frameNumberWithTime:NULL]+(dsd ? 0 : settings.warmupMs);
        }
        if (ok && !*announced && readyFrame && [device frameNumberWithTime:NULL]>=readyFrame) {
            started(ctx,1);
            *announced=YES;
        }
        uint64_t earliest=[device frameNumberWithTime:NULL]+settings.leadMs;
        if (frame<earliest) {
            os_log(OS_LOG_DEFAULT,"DS-DAC transport late by %llu ms; rescheduled",(unsigned long long)(earliest-frame));
            dacEvent(DSDACEventTransportLate,(int64_t)(earliest-frame),(int64_t)reschedules+1,0);
            frame=earliest;
            ++reschedules;
        }
        const uint64_t renderStart=mach_absolute_time();
        BOOL queued=ok && queueBatch(b,rx,tx,frame,rate,*announced ? render : NULL,*announced ? dsdRender : NULL,ctx,&phase,b->submitted);
        if (ok && *announced) dacEvent(DSDACStatRender,(int64_t)(mach_absolute_time()-renderStart),0,0);
        if (ok && !queued) {
            ++failedBatches;
            failingMs+=settings.batchMs;
            if (failingMs>settings.clockLossMs) {
                dacEvent(DSDACEventErrorsPersisted,failingMs,(int64_t)failedBatches,0);
                transportError("USB scheduling failed for %u ms",failingMs);
                ok=NO;
            }
        }
        frame+=settings.batchMs;
    }
    dispatch_time_t deadline=dispatch_time(DISPATCH_TIME_NOW,settings.timeoutMs*NSEC_PER_MSEC);
    for (Batch *b in pool) {
        if (timedOut) break;
        if (!validate(b,deadline,&timedOut)) ok=NO;
    }
    if (timedOut) {
        dacEvent(DSDACEventTimeout,settings.timeoutMs,0,0);
        os_log_error(OS_LOG_DEFAULT,"DS-DAC isochronous transfer timed out");
        [rx abortWithOption:IOUSBHostAbortOptionAsynchronous error:NULL];
        [tx abortWithOption:IOUSBHostAbortOptionAsynchronous error:NULL];
    }
    fprintf(stderr,"Device feedback: %llu stereo frames\n",(unsigned long long)feedbackFrames);
    dacEvent(DSDACEventTransportStop,ok ? 1 : timedOut ? 2 : 0,(int64_t)sentFrames,(int64_t)missedMicroframes);
    os_log(OS_LOG_DEFAULT,"DS-DAC stream %u Hz: %{public}s completed=%llu feedback=%llu missed microframes=%llu failed batches=%llu reschedules=%llu batch=%u ms queue=%u lead=%u ms warmup=%u ms",
           rate->rate,ok ? "stopped" : timedOut ? "timed out" : "failed",(unsigned long long)sentFrames,(unsigned long long)feedbackFrames,
           (unsigned long long)missedMicroframes,(unsigned long long)failedBatches,(unsigned long long)reschedules,
           settings.batchMs,settings.slots,settings.leadMs,dsd ? 0 : settings.warmupMs);
    BOOL muted=spi(c,0);
    BOOL disabled=regWrite(c,0,2);
    [audio selectAlternateSetting:0 error:NULL];
    [audio destroy];
    [control destroy];
    return ok && muted && disabled;
}

static int play(const char *file,unsigned sampleRate,DACRender render,DACRenderDSD dsdRender,DACRunning running,
            DACStarted started,void *ctx,const char *profile,CFDictionaryRef settings) {
    @autoreleasepool {
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE,0);
        const Rate *rate=NULL;
        for (unsigned i=0;i<sizeof rates/sizeof rates[0];++i)
            if (rates[i].rate==sampleRate) rate=&rates[i];
        BOOL announced=NO, ok=NO;
        if (rate && ((rate->alternate>=5) == (dsdRender!=NULL)) && !bootDAC(file)) {
            IOUSBHostDevice *device=openDevice();
            if (device) {
                NSString *directory=[[NSString stringWithUTF8String:file] stringByDeletingLastPathComponent];
                NSDictionary *preferences=[NSDictionary dictionaryWithContentsOfFile:
                    [directory stringByAppendingPathComponent:@"Transfer.plist"]];
                if (settings) preferences=(__bridge NSDictionary *)settings;
                if (profile) preferences=@{@"Profile":@(profile)};
                ok=streamAudio(device,rate,render,dsdRender,running,started,ctx,&announced,
                               transferSettings(preferences));
            }
            [device destroy];
        }
        if (!announced) started(ctx,0);
        return ok && announced ? 0 : 1;
    }
}


int playDAC(const char *file,unsigned rate,DACRender render,DACRunning running,DACStarted started,void *ctx) {
    return play(file,rate,render,NULL,running,started,ctx,NULL,NULL);
}
int playDACWithTransferProfile(const char *file,unsigned rate,DACRender render,DACRunning running,
                              DACStarted started,void *ctx,const char *profile) {
    return play(file,rate,render,NULL,running,started,ctx,profile,NULL);
}
int playDACWithSettings(const char *file,unsigned rate,DACRender render,DACRunning running,
                        DACStarted started,void *ctx,CFDictionaryRef settings) {
    return play(file,rate,render,NULL,running,started,ctx,NULL,settings);
}
int playDSD(const char *file,unsigned rate,DACRenderDSD render,DACRunning running,DACStarted started,void *ctx) {
    return play(file,rate,NULL,render,running,started,ctx,NULL,NULL);
}
