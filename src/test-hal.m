#import <Foundation/Foundation.h>
#import <CoreAudio/AudioServerPlugIn.h>
#include <unistd.h>

static OSStatus changed(AudioServerPlugInHostRef h, AudioObjectID obj, UInt32 n,
                        const AudioObjectPropertyAddress *addr) { return noErr; }
// Settings storage, as coreaudiod provides it: the driver saves its learned
// clock drift when a stream stops, so the host must implement both calls.
// The driver calls them on threads of its own (it reads on its presence
// monitor and writes on its storage queue), so every access takes the lock.
static NSMutableDictionary *storage;
static OSStatus copySetting(AudioServerPlugInHostRef host,CFStringRef key,CFPropertyListRef *data) {
    (void)host;
    id value;
    @synchronized (storage) { value=storage[(__bridge NSString *)key]; }
    *data=value ? CFBridgingRetain(value) : NULL;
    return noErr;
}
static OSStatus saveSetting(AudioServerPlugInHostRef host,CFStringRef key,CFPropertyListRef data) {
    (void)host;
    if (!key || !data) return kAudioHardwareIllegalOperationError;
    @synchronized (storage) { storage[(__bridge NSString *)key]=(__bridge id)data; }
    return noErr;
}
static OSStatus deleteSetting(AudioServerPlugInHostRef host,CFStringRef key) {
    (void)host;
    @synchronized (storage) { [storage removeObjectForKey:(__bridge NSString *)key]; }
    return noErr;
}
static id stored(NSString *key) {
    @synchronized (storage) { return storage[key]; }
}
static AudioObjectID child(AudioServerPlugInDriverRef driver, AudioObjectID obj,
                           UInt32 selector,UInt32 scope) {
    UInt32 bytes=0;
    AudioObjectID id=0;
    AudioObjectPropertyAddress addr={selector,scope,0};
    OSStatus status=(*driver)->GetPropertyData(driver,obj,0,&addr,0,NULL,sizeof id,&bytes,&id);
    return bytes==sizeof id && status==0 ? id : 0;
}

int main(int argc,char **argv) {
    @autoreleasepool {
        if (argc!=2) return 2;
        NSString *path=[@(argv[1]) stringByStandardizingPath];
        NSBundle *bundle=[NSBundle bundleWithPath:[path isAbsolutePath] ? path :
            [NSFileManager.defaultManager.currentDirectoryPath stringByAppendingPathComponent:path]];
        if (![bundle load]) return 1;
        CFBundleRef cf=CFBundleGetBundleWithIdentifier(CFSTR("local.dsdac100.driver"));
        if (!cf) return 1;
        void *(*factory)(CFAllocatorRef,CFUUIDRef)=CFBundleGetFunctionPointerForName(cf,CFSTR("DSDACFactory"));
        AudioServerPlugInDriverRef driver=factory ? factory(NULL,kAudioServerPlugInTypeUUID) : NULL;
        storage=[NSMutableDictionary dictionary];
        static AudioServerPlugInHostInterface host={.PropertiesChanged=changed,.CopyFromStorage=copySetting,
                                                    .WriteToStorage=saveSetting,.DeleteFromStorage=deleteSetting};
        if (!driver || (*driver)->Initialize(driver,&host)) return 1;
        AudioObjectID device=0;
        for (int i=0;i<50 && !device;++i) {
            usleep(20000);
            device=child(driver,kAudioObjectPlugInObject,kAudioPlugInPropertyDeviceList,kAudioObjectPropertyScopeGlobal);
        }
        AudioObjectID stream=child(driver,device,kAudioDevicePropertyStreams,kAudioObjectPropertyScopeOutput);
        if (!device || !stream) {fprintf(stderr,"HAL device/stream absent\n");return 1;}
        OSStatus status=(*driver)->StartIO(driver,device,1);
        if (status) {fprintf(stderr,"HAL StartIO: %d\n",(int)status);return 1;}
        float samples[960]={0};
        AudioServerPlugInIOCycleInfo cycle={0};
        Float64 lastSample=0;
        UInt64 lastHost=0;
        for (int i=0;i<100 && !status;++i) {
            Float64 sample=0;
            UInt64 hostTime=0,seed=0;
            status=(*driver)->GetZeroTimeStamp(driver,device,1,&sample,&hostTime,&seed);
            if (status || sample<lastSample || hostTime<lastHost || !seed) {
                fprintf(stderr,"HAL timestamp failed: %d\n",(int)status);
                status=kAudioHardwareUnspecifiedError;
                break;
            }
            lastSample=sample;
            lastHost=hostTime;
            cycle.mOutputTime.mSampleTime=i*480;
            status=(*driver)->DoIOOperation(driver,device,stream,1,kAudioServerPlugInIOOperationWriteMix,
                                           480,&cycle,samples,NULL);
            usleep(10000);
        }
        OSStatus stopped=(*driver)->StopIO(driver,device,1);
        // Stopping saves the learned drift and the safety floor (seconds,
        // 20 to 64 ms), each a finite number under its key. The driver writes
        // them after StopIO has returned, on its storage queue: wait for both,
        // two seconds at most.
        for (int i=0;i<100 && !(stored(@"ClockDriftV1") && stored(@"RingFloorV1"));++i) usleep(20000);
        id drift=stored(@"ClockDriftV1"), floor=stored(@"RingFloorV1");
        BOOL saved=drift && [drift isKindOfClass:NSNumber.class] && isfinite([drift doubleValue]) &&
                   floor && [floor isKindOfClass:NSNumber.class] && [floor doubleValue]>=.0199 && [floor doubleValue]<=.0641;
        printf("HAL device %u stream %u write %d stop %d drift %s floor %s\n",device,stream,(int)status,(int)stopped,
               drift ? [[drift description] UTF8String] : "missing",floor ? [[floor description] UTF8String] : "missing");
        return status || stopped || !saved;
    }
}
