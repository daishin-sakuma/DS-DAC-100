#import <IOUSBHost/IOUSBHost.h>
#include "playback.h"
#include <math.h>
#include <os/log.h>
#include <stdio.h>
#include <pthread/qos.h>

int bootDAC(const char *path);
IOUSBHostDevice *openDevice(void);
IOUSBHostInterface *openInterface(IOUSBHostDevice *device,unsigned number);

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
    fprintf(stderr,"Control opcode %02x failed: %s\n",op,error ? error.description.UTF8String : "invalid reply");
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
    BOOL submitted, inputQueued, outputQueued;
    IOReturn inStatus,outStatus;
}
@end
@implementation Batch
@end

static uint32_t pcmWord(float sample) {
    if (!isfinite(sample)) return 0x40000000;
    float x=fminf(8388607.0f,fmaxf(-8388608.0f,sample*8388608.0f));
    return 0x40000000 | ((uint32_t)(int32_t)x & 0xffffff);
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
    if (!ok) fprintf(stderr,"USB scheduling: %s\n",error.description.UTF8String);
    batch->submitted=YES;
    return ok;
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
            fprintf(stderr,"Isochronous frame %u: OUT %08x %u/%u IN %08x %u\n",i,
                    batch->tx[i].status,batch->tx[i].completeCount,batch->tx[i].requestCount,
                    batch->rx[i].status,batch->rx[i].completeCount);
            return NO;
        }
    }
    return (!batch->outputQueued || batch->outStatus==0 || batch->outStatus==kIOReturnIsoTooOld) &&
           (!batch->inputQueued || batch->inStatus==0 || batch->inStatus==kIOReturnUnderrun ||
            batch->inStatus==kIOReturnIsoTooOld);
}

static BOOL streamAudio(IOUSBHostDevice *device,const Rate *rate,DACRender render,DACRenderDSD dsdRender,DACRunning running,
                        DACStarted started,void *ctx,BOOL *announced,TransferSettings settings) {
    NSError *error=nil;
    if (![device configureWithValue:1 matchInterfaces:YES error:&error]) return NO;
    IOUSBHostInterface *control=openInterface(device,0), *audio=openInterface(device,1);
    Commands *c=[Commands new];
    c.output=[control copyPipeWithAddress:1 error:&error];
    c.input=[control copyPipeWithAddress:0x81 error:&error];
    if (!c.input || !c.output || !audio) { fprintf(stderr,"Missing runtime interfaces\n"); return NO; }
    const uint8_t high[]={4,1},out[]={4,8},in[]={3,0};
    BOOL dsd=rate->alternate>=5;
    BOOL ok=command(c,0x22,high,2) && command(c,0x20,out,2) && command(c,0x20,in,2)
        && spi(c,rate->selector) && [audio selectAlternateSetting:rate->alternate error:&error] && regWrite(c,1,rate->clock) && regWrite(c,0,2)
        && regWrite(c,5,0) && regWrite(c,2,dsd ? 0xc0c0 : 0x0101) && regWrite(c,4,dsd ? 0xc0 : 0) && regWrite(c,3,0);
    IOUSBHostPipe *rx=ok ? [audio copyPipeWithAddress:0x82 error:&error] : nil;
    IOUSBHostPipe *tx=ok ? [audio copyPipeWithAddress:6 error:&error] : nil;
    ok=rx && tx;
    NSMutableArray<Batch *> *pool=[NSMutableArray array];
    for (unsigned i=0;i<settings.slots;++i) {
        Batch *b=[Batch new];
        b->group=dispatch_group_create();
        b->microframes=settings.batchMs*8;
        b->incoming=[NSMutableData dataWithLength:b->microframes*rate->maxPacket];
        b->outgoing=[NSMutableData dataWithLength:b->microframes*rate->maxPacket];
        [pool addObject:b];
    }
    uint64_t frame=[device frameNumberWithTime:NULL]+MAX(12,settings.leadMs);
    unsigned phase=0, emptyBatches=0;
    uint64_t reschedules=0;
    uint64_t feedbackFrames=0, sentFrames=0, missedMicroframes=0;
    BOOL timedOut=NO;
    uint64_t readyFrame=0;
    for (unsigned j=0;ok && running(ctx);++j) @autoreleasepool {
        Batch *b=pool[j%settings.slots];
        ok=validate(b,dispatch_time(DISPATCH_TIME_NOW,settings.timeoutMs*NSEC_PER_MSEC),&timedOut);
        if (ok && b->submitted && *announced) {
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
            if (emptyBatches*settings.batchMs>settings.clockLossMs) { fputs("Device sample clock stopped\n",stderr); ok=NO; }
        }
        if (ok && j==settings.slots) {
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
        if (frame<earliest) { frame=earliest; ++reschedules; }
        if (ok) ok=queueBatch(b,rx,tx,frame,rate,*announced ? render : NULL,*announced ? dsdRender : NULL,ctx,&phase,b->submitted);
        frame+=settings.batchMs;
    }
    dispatch_time_t deadline=dispatch_time(DISPATCH_TIME_NOW,settings.timeoutMs*NSEC_PER_MSEC);
    for (Batch *b in pool) {
        if (timedOut) break;
        if (!validate(b,deadline,&timedOut)) ok=NO;
    }
    if (timedOut) {
        os_log_error(OS_LOG_DEFAULT,"DS-DAC isochronous transfer timed out");
        [rx abortWithOption:IOUSBHostAbortOptionAsynchronous error:NULL];
        [tx abortWithOption:IOUSBHostAbortOptionAsynchronous error:NULL];
    }
    fprintf(stderr,"Device feedback: %llu stereo frames\n",(unsigned long long)feedbackFrames);
    os_log(OS_LOG_DEFAULT,"DS-DAC stream %u Hz: completed=%llu feedback=%llu missed microframes=%llu reschedules=%llu batch=%u ms queue=%u lead=%u ms warmup=%u ms",
           rate->rate,(unsigned long long)sentFrames,(unsigned long long)feedbackFrames,
           (unsigned long long)missedMicroframes,(unsigned long long)reschedules,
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
