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

int main(void) { @autoreleasepool {
    TransferSettings standard=transferSettings(nil);
    assert(standard.batchMs==8 && standard.slots==6 && standard.leadMs==8 && standard.warmupMs==120);
    assert(transferSettings(@{@"Profile":@"LowLatency"}).batchMs==4);
    assert(transferSettings(@{@"Profile":@"Stable"}).slots==10);
    TransferSettings custom=transferSettings(@{@"Profile":@"Custom",@"BatchMs":@4.5,
        @"QueueDepth":@12,@"ScheduleLeadMs":@99,@"PCMWarmupMs":@0});
    assert(custom.batchMs==8 && custom.slots==12 && custom.leadMs==8 && custom.warmupMs==0);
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
