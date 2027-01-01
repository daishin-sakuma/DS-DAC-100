// The USB transport: streams PCM or DSD to a booted DS-DAC-100 over its
// isochronous endpoints, on the calling thread (the USB worker), which it
// runs like an audio I/O thread. Used by the driver, Studio and the tools.
//
// The worker queues batches of `batchMs` ms (8 microframes per ms) ahead of
// the DAC, paced by the USB frame clock; completions arrive on a queue of
// their own and are checked when they come. The render callbacks run on the
// worker: they must not block, allocate or log.
#include "pcm24.h"
#import <IOUSBHost/IOUSBHost.h>
#include "playback.h"
#include "diagnostic-events.h"
#include "transfer-settings.h"
#include "denormals.h"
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

#pragma mark - Runtime control

// The runtime firmware's endpoints: commands on interface 0, audio on 1.
enum { controlOutPipe=1, controlInPipe=0x81, feedbackPipe=0x82, audioOutPipe=6 };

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

// One command and its reply: [1, length+2, opcode, sequence, payload...].
// The reply with the same sequence number must echo the opcode.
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

// Output on and off, as KORG's driver switches it: an SPI value, then register 0.
static BOOL unmute(Commands *c) { return spi(c,0x3f) && regWrite(c,0,3); }

typedef struct { unsigned rate, alternate, maxPacket; uint16_t clock; uint8_t selector; } Rate;
static const Rate rates[]={
    {44100,1,60,0x11,0x40},{48000,1,60,0x111,0x43},
    {88200,2,108,0x10,0x41},{96000,2,108,0x110,0x44},
    {176400,3,204,0,0x42},{192000,3,204,0x100,0x45},
    {2822400,5,100,0x11,0x4c},{5644800,6,196,0x10,0x4d}
};
// Alternate settings 5 and up carry DSD.
static BOOL isDSD(const Rate *rate) { return rate->alternate>=5; }

// The command sequence that starts the runtime at `rate`, as KORG's driver sends it.
static BOOL configureRuntime(Commands *c,IOUSBHostInterface *audio,const Rate *rate,NSError **error) {
    const uint8_t high[]={4,1},out[]={4,8},in[]={3,0};
    const BOOL dsd=isDSD(rate);
    return command(c,0x22,high,2) && command(c,0x20,out,2) && command(c,0x20,in,2)
        && spi(c,rate->selector) && [audio selectAlternateSetting:rate->alternate error:error] && regWrite(c,1,rate->clock) && regWrite(c,0,2)
        && regWrite(c,5,0) && regWrite(c,2,dsd ? 0xc0c0 : 0x0101) && regWrite(c,4,dsd ? 0xc0 : 0) && regWrite(c,3,0);
}

#pragma mark - Batches

// USB high speed: 8 microframes per millisecond.
enum { microframesPerMs=8, microframesPerSecond=8000 };
// A packet: a 4-byte header (0xaaaa, frames in the upper half), then 8-byte
// stereo PCM frames or 16-byte DSD blocks. The DAC's feedback packets have
// the same layout.
enum { packetHeaderBytes=4, pcmFrameBytes=8, dsdBlockBytes=16, packetMarker=0xaaaa };
// A PCM packet holds at most 25 stereo frames (204 bytes at 192 kHz).
enum { maxPacketFrames=25 };
static const uint32_t dsdSilence=0x69696969, pcmWordMarker=0x40000000;

enum { maxMicroframes=64 };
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
    return pcmWordMarker | ((uint32_t)pcm24Sample(sample) & 0xffffff);
}

// Renders one batch and queues its IN (feedback) and OUT transfers at USB
// frame `frame`. Each packet takes the frames the clock phase gives, or what
// the DAC asked for in this buffer's last feedback (`feedback`).
static BOOL queueBatch(Batch *batch, IOUSBHostPipe *input, IOUSBHostPipe *output,
                       uint64_t frame, const Rate *rate, DACRender render,DACRenderDSD dsdRender,void *ctx,
                       unsigned *phase, BOOL feedback) {
    uint8_t *dst=batch->outgoing.mutableBytes;
    BOOL dsd=isDSD(rate);
    unsigned blockSize=dsd ? dsdBlockBytes : pcmFrameBytes;
    NSUInteger offset=0;
    for (unsigned i=0;i<batch->microframes;++i) {
        *phase+=dsd ? rate->rate/64 : rate->rate;
        unsigned frames=*phase/microframesPerSecond;
        *phase%=microframesPerSecond;
        if (feedback && batch->rx[i].completeCount>=packetHeaderBytes) {
            unsigned bytes=batch->rx[i].completeCount-packetHeaderBytes;
            if (bytes && bytes%blockSize==0 && bytes+packetHeaderBytes<=rate->maxPacket) frames=bytes/blockSize;
        }
        // Never ask for more than the sample buffer below holds.
        if (!dsd && frames>maxPacketFrames) frames=maxPacketFrames;
        uint32_t *words=(uint32_t *)(dst+offset);
        words[0]=packetMarker | (frames<<16);
        if (dsd) {
            for (unsigned j=0;j<4*frames;++j) words[1+j]=dsdSilence;
            if (dsdRender) dsdRender(ctx,words+1,frames);
        } else {
            float samples[2*maxPacketFrames]={0};
            if (render) render(ctx,samples,frames);
            for (unsigned j=0;j<2*frames;++j) words[1+j]=pcmWord(samples[j]);
        }
        batch->tx[i]=(IOUSBHostIsochronousFrame){.requestCount=packetHeaderBytes+blockSize*frames};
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

// Waits until `deadline` at most for the batch to complete, then checks its
// microframes. NO on a timeout (`timedOut` set) or a transfer error.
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

#pragma mark - The stream

static double hostTicksPerMs(void) {
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    return 1e6*timebase.denom/timebase.numer;
}

// Run the transport like an audio I/O thread. Ordinary QoS lets a busy
// desktop delay the thread until the whole USB queue has played out.
static void requestRealtime(unsigned batchMs) {
    const double ticksPerMs=hostTicksPerMs();
    thread_time_constraint_policy_data_t policy={
        .period=(uint32_t)(batchMs*ticksPerMs),
        // Half a batch: rendering takes well under that, and a tight budget
        // lets the kernel demote the thread when the CPU runs slowly.
        .computation=(uint32_t)(ticksPerMs*batchMs/2),
        .constraint=(uint32_t)(batchMs*ticksPerMs),
        .preemptible=TRUE};
    const thread_act_t thread=pthread_mach_thread_np(pthread_self());
    kern_return_t status=thread_policy_set(thread,THREAD_TIME_CONSTRAINT_POLICY,
                                           (thread_policy_t)&policy,THREAD_TIME_CONSTRAINT_POLICY_COUNT);
    // A dispatch worker thread accepts the request and keeps its ordinary
    // scheduling. Read the policy back so that is reported, not "granted".
    thread_time_constraint_policy_data_t applied;
    mach_msg_type_number_t count=THREAD_TIME_CONSTRAINT_POLICY_COUNT;
    boolean_t fallback=FALSE;
    if (status==KERN_SUCCESS &&
        (thread_policy_get(thread,THREAD_TIME_CONSTRAINT_POLICY,(thread_policy_t)&applied,&count,&fallback)!=KERN_SUCCESS ||
         fallback)) status=KERN_NOT_SUPPORTED;
    dacEvent(DSDACEventRealtime,status,batchMs*1000,batchMs*500);
    if (status!=KERN_SUCCESS) transportError("Real-time scheduling unavailable: %d",status);
}

// `slots` batches of audio stay queued ahead of the DAC, but the transport
// does not wait for each completion to queue the next batch: completions are
// delivered on an ordinary dispatch queue, and a busy desktop (window
// switches, memory pressure) can hold them back for tens of milliseconds,
// which used to stop the transport and break the sound. This real-time
// thread paces itself by the USB frame clock instead, with spare buffers to
// queue into while completions are late; it checks each batch's completion
// when it arrives.
enum { spareBuffers=24 };   // 192 ms of late completions at 8 ms batches
// The first batch goes out at least this far ahead of the bus.
enum { firstLeadMs=12 };
// An iteration longer than this many batches means the thread itself was
// not scheduled; completions later than it are noted.
static const double stallBatches=3.0;
enum { lateBatches=3 };

// One stream, as the transport thread keeps it between batches.
typedef struct {
    const Rate *rate;
    TransferSettings settings;
    BOOL dsd;
    double ticksPerMs;
    uint64_t lastIteration;   // host time of the last loop iteration
    BOOL completionsLate;     // late completions noted, not yet caught up
    // For the stop report.
    uint64_t feedbackFrames, sentFrames, missedMicroframes, failedBatches, reschedules;
    unsigned failingMs;       // ms of failing batches in a row
    unsigned emptyBatches;    // batches in a row without feedback from the DAC
    BOOL timedOut;            // a completion did not come within the timeout
} TransportState;

static dispatch_time_t batchDeadline(const TransportState *t) {
    return dispatch_time(DISPATCH_TIME_NOW,t->settings.timeoutMs*NSEC_PER_MSEC);
}

// Counts the frames the DAC took and asked for in a completed batch. NO when
// it sent no feedback for longer than ClockLossMs: its clock stopped.
static BOOL countFeedback(TransportState *t,Batch *b) {
    unsigned blockFrames=0;
    const unsigned stride=t->dsd ? dsdBlockBytes : pcmFrameBytes;
    for (unsigned i=0;i<b->microframes;++i) {
        unsigned bytes=b->rx[i].completeCount;
        if (bytes>packetHeaderBytes && (bytes-packetHeaderBytes)%stride==0) blockFrames+=(bytes-packetHeaderBytes)/stride;
        if (b->outputQueued && b->tx[i].status==0 && b->tx[i].completeCount>=packetHeaderBytes)
            t->sentFrames+=(b->tx[i].completeCount-packetHeaderBytes)/stride;
        else ++t->missedMicroframes;
    }
    t->feedbackFrames+=blockFrames;
    t->emptyBatches=blockFrames ? 0 : t->emptyBatches+1;
    if (t->emptyBatches*t->settings.batchMs>t->settings.clockLossMs) {
        dacEvent(DSDACEventClockLost,t->emptyBatches*t->settings.batchMs,0,0);
        transportError("Device sample clock stopped");
        return NO;
    }
    return YES;
}

// Checks one batch once it completes, waiting until `deadline` at most:
// errors, and (once the stream was announced) the frames the DAC took and sent.
static BOOL checkBatch(TransportState *t,Batch *b,dispatch_time_t deadline,BOOL announced) {
    BOOL valid=validate(b,deadline,&t->timedOut);
    // A batch that completed with errors has already played out. Keep the
    // stream alive and let the next batches cover the gap. Restarting the
    // DAC costs far more audio than a few missed microframes.
    if (valid) t->failingMs=0;
    else if (!t->timedOut) {
        ++t->failedBatches;
        t->failingMs+=t->settings.batchMs;
        valid=t->failingMs<=t->settings.clockLossMs;
        if (!valid) {
            dacEvent(DSDACEventErrorsPersisted,t->failingMs,(int64_t)t->failedBatches,0);
            transportError("Isochronous errors persisted for %u ms",t->failingMs);
        }
    }
    if (valid && b->submitted && announced) valid=countFeedback(t,b);
    return valid;
}

// Notes the gap since the last iteration. Iterations are paced by the USB
// clock, so a gap of several batches means this thread was not scheduled.
static void noteIteration(TransportState *t,BOOL announced) {
    const uint64_t iteration=mach_absolute_time();
    if (t->lastIteration) {
        const uint64_t gap=iteration-t->lastIteration;
        dacEvent(DSDACStatLoopGap,(int64_t)gap,0,0);
        if (announced && gap/t->ticksPerMs>stallBatches*t->settings.batchMs)
            dacEvent(DSDACEventWorkerStall,(int64_t)(gap/t->ticksPerMs),t->settings.batchMs,0);
    }
    t->lastIteration=iteration;
}

// The oldest batch in flight has not completed. Completions this late do
// not touch the sound now; note them once until they catch up.
static void noteLateCompletion(TransportState *t,IOUSBHostDevice *device,Batch *oldest,uint64_t waiting) {
    const uint64_t now=[device frameNumberWithTime:NULL];
    const int64_t late=(int64_t)now-(int64_t)(oldest->frame+t->settings.batchMs);
    if (late>lateBatches*(int64_t)t->settings.batchMs && !t->completionsLate) {
        t->completionsLate=YES;
        dacEvent(DSDACEventCompletionLate,late,(int64_t)waiting,0);
    } else if (late<=(int64_t)t->settings.batchMs) t->completionsLate=NO;
}

// A batch could not be queued. NO once that has gone on past ClockLossMs.
static BOOL countQueueFailure(TransportState *t) {
    ++t->failedBatches;
    t->failingMs+=t->settings.batchMs;
    if (t->failingMs>t->settings.clockLossMs) {
        dacEvent(DSDACEventErrorsPersisted,t->failingMs,(int64_t)t->failedBatches,0);
        transportError("USB scheduling failed for %u ms",t->failingMs);
        return NO;
    }
    return YES;
}

static NSMutableArray<Batch *> *makeBatches(unsigned count,const TransferSettings *settings,const Rate *rate) {
    NSMutableArray<Batch *> *pool=[NSMutableArray array];
    for (unsigned i=0;i<count;++i) {
        Batch *b=[Batch new];
        b->group=dispatch_group_create();
        b->microframes=settings->batchMs*microframesPerMs;
        b->incoming=[NSMutableData dataWithLength:b->microframes*rate->maxPacket];
        b->outgoing=[NSMutableData dataWithLength:b->microframes*rate->maxPacket];
        [pool addObject:b];
    }
    return pool;
}

static BOOL streamAudio(IOUSBHostDevice *device,const Rate *rate,DACRender render,DACRenderDSD dsdRender,DACRunning running,
                        DACStarted started,void *ctx,BOOL *announced,TransferSettings settings) {
    NSError *error=nil;
    if (![device configureWithValue:1 matchInterfaces:YES error:&error]) return NO;
    IOUSBHostInterface *control=openInterface(device,0), *audio=openInterface(device,1);
    Commands *c=[Commands new];
    c.output=[control copyPipeWithAddress:controlOutPipe error:&error];
    c.input=[control copyPipeWithAddress:controlInPipe error:&error];
    if (!c.input || !c.output || !audio) {
        transportError("Missing runtime interfaces");
        [audio destroy];
        [control destroy];
        return NO;
    }
    TransportState t={.rate=rate,.settings=settings,.dsd=isDSD(rate)};
    BOOL ok=configureRuntime(c,audio,rate,&error);
    IOUSBHostPipe *rx=ok ? [audio copyPipeWithAddress:feedbackPipe error:&error] : nil;
    IOUSBHostPipe *tx=ok ? [audio copyPipeWithAddress:audioOutPipe error:&error] : nil;
    ok=rx && tx;
    const unsigned buffers=settings.slots+spareBuffers;
    NSMutableArray<Batch *> *pool=makeBatches(buffers,&settings,rate);
    requestRealtime(settings.batchMs);
    dacEvent(DSDACEventTransportStart,rate->rate,settings.batchMs,settings.slots);
    t.ticksPerMs=hostTicksPerMs();
    uint64_t frame=[device frameNumberWithTime:NULL]+MAX(firstLeadMs,settings.leadMs);
    unsigned phase=0;
    BOOL unmuted=NO;
    uint64_t readyFrame=0;
    uint64_t checked=0;   // batches whose completion has been checked, in order
    uint64_t enqueued=0;  // batches handed to USB, in order
    // The render callbacks run the DSP and meters on this thread (see denormals.h).
    const unsigned floatingPoint=denormalsFlushBegin();
    for (uint64_t j=0;ok && running(ctx);++j) @autoreleasepool {
        // The first `slots` batches go out at once; each later one when the DAC
        // is `slots`-1 batches before it, where the oldest batch's completion
        // used to let it go, or the schedule lead if that is longer.
        if (j>=settings.slots) waitForFrame(device,frame-transferAheadMs(settings),t.ticksPerMs);
        noteIteration(&t,*announced);
        // Check the batches that have completed since the last iteration.
        while (ok && checked<j && completed(pool[checked%buffers])) ok=checkBatch(&t,pool[checked++%buffers],batchDeadline(&t),*announced);
        if (ok && checked<j) noteLateCompletion(&t,device,pool[checked%buffers],j-checked);
        // Every buffer in flight: only now wait for the oldest.
        while (ok && j-checked>=buffers) ok=checkBatch(&t,pool[checked++%buffers],batchDeadline(&t),*announced);
        if (!ok) break;
        Batch *b=pool[j%buffers];
        // Unmute once the first batch has gone through and the queue is full.
        if (!unmuted && checked>=1 && j>=settings.slots) {
            unmuted=YES;
            ok=unmute(c);
            // Keep feeding silence while the analog output settles after unmute.
            // HAL must not start delivering a short sound during that interval.
            if (ok) readyFrame=[device frameNumberWithTime:NULL]+(t.dsd ? 0 : settings.warmupMs);
        }
        if (ok && !*announced && readyFrame && [device frameNumberWithTime:NULL]>=readyFrame) {
            started(ctx,1);
            *announced=YES;
        }
        uint64_t earliest=[device frameNumberWithTime:NULL]+settings.leadMs;
        if (frame<earliest) {
            os_log(OS_LOG_DEFAULT,"DS-DAC transport late by %llu ms; rescheduled",(unsigned long long)(earliest-frame));
            dacEvent(DSDACEventTransportLate,(int64_t)(earliest-frame),(int64_t)t.reschedules+1,0);
            frame=earliest;
            ++t.reschedules;
        }
        const uint64_t renderStart=mach_absolute_time();
        BOOL queued=NO;
        if (ok) {
            queued=queueBatch(b,rx,tx,frame,rate,*announced ? render : NULL,*announced ? dsdRender : NULL,ctx,&phase,b->submitted);
            ++enqueued;
        }
        if (ok && *announced) dacEvent(DSDACStatRender,(int64_t)(mach_absolute_time()-renderStart),0,0);
        if (ok && !queued) ok=countQueueFailure(&t);
        frame+=settings.batchMs;
    }
    denormalsFlushEnd(floatingPoint);
    // Wait for the batches still in flight, all within one timeout, and check
    // them as above, with the same tolerance for a few microframe errors.
    // Those checked above have reported their errors already: checking them
    // again would count each error twice and fail a stream that rode through
    // it and then stopped normally.
    // After a failure the rest only has to complete: it is reported already.
    const dispatch_time_t deadline=batchDeadline(&t);
    while (checked<enqueued && !t.timedOut) {
        Batch *b=pool[checked++%buffers];
        if (!(ok ? checkBatch(&t,b,deadline,*announced) : validate(b,deadline,&t.timedOut))) ok=NO;
    }
    if (t.timedOut) {
        dacEvent(DSDACEventTimeout,settings.timeoutMs,0,0);
        os_log_error(OS_LOG_DEFAULT,"DS-DAC isochronous transfer timed out");
        [rx abortWithOption:IOUSBHostAbortOptionAsynchronous error:NULL];
        [tx abortWithOption:IOUSBHostAbortOptionAsynchronous error:NULL];
    }
    fprintf(stderr,"Device feedback: %llu stereo frames\n",(unsigned long long)t.feedbackFrames);
    dacEvent(DSDACEventTransportStop,ok ? DSDACTransportStopped : t.timedOut ? DSDACTransportTimedOut : DSDACTransportFailed,
             (int64_t)t.sentFrames,(int64_t)t.missedMicroframes);
    os_log(OS_LOG_DEFAULT,"DS-DAC stream %u Hz: %{public}s completed=%llu feedback=%llu missed microframes=%llu failed batches=%llu reschedules=%llu batch=%u ms queue=%u lead=%u ms warmup=%u ms",
           rate->rate,ok ? "stopped" : t.timedOut ? "timed out" : "failed",(unsigned long long)t.sentFrames,(unsigned long long)t.feedbackFrames,
           (unsigned long long)t.missedMicroframes,(unsigned long long)t.failedBatches,(unsigned long long)t.reschedules,
           settings.batchMs,settings.slots,settings.leadMs,t.dsd ? 0 : settings.warmupMs);
    // Mute and stop the runtime, then back to the idle alternate setting.
    // Not after a timeout: a DAC that completes nothing answers no command
    // either, and each would wait out its own timeout, seconds in all, past
    // the time the driver's StopIO waits for this thread. The next start
    // configures the runtime from the beginning.
    BOOL muted=NO, disabled=NO;
    if (!t.timedOut) {
        muted=spi(c,0);
        disabled=regWrite(c,0,2);
        [audio selectAlternateSetting:0 error:NULL];
    }
    [audio destroy];
    [control destroy];
    return ok && muted && disabled;
}

#pragma mark - Entry points

// The transfer settings: `profile` when given, else `settings`, else the
// Transfer.plist next to the firmware (in the driver bundle).
static int play(const char *file,unsigned sampleRate,DACRender render,DACRenderDSD dsdRender,DACRunning running,
            DACStarted started,void *ctx,const char *profile,CFDictionaryRef settings) {
    @autoreleasepool {
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE,0);
        const Rate *rate=NULL;
        for (unsigned i=0;i<sizeof rates/sizeof rates[0];++i)
            if (rates[i].rate==sampleRate) rate=&rates[i];
        BOOL announced=NO, ok=NO;
        if (rate && (isDSD(rate) == (dsdRender!=NULL)) && !bootDAC(file)) {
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
