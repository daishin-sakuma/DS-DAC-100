#import "driver-client.h"

AudioObjectID DSDACDriverObject(void) {
    CFStringRef bundle=CFSTR("local.dsdac100.driver");
    AudioObjectID object=kAudioObjectUnknown;
    AudioObjectPropertyAddress address={kAudioHardwarePropertyTranslateBundleIDToPlugIn,
        kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};
    UInt32 size=sizeof object;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject,&address,sizeof bundle,&bundle,&size,&object) ||
        size!=sizeof object) return kAudioObjectUnknown;
    return object;
}

id DSDACCopyDriverProperty(AudioObjectID object,AudioObjectPropertySelector selector) {
    if (object==kAudioObjectUnknown) return nil;
    AudioObjectPropertyAddress address={selector,kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};
    CFPropertyListRef data=NULL;
    UInt32 size=sizeof data;
    if (AudioObjectGetPropertyData(object,&address,0,NULL,&size,&data) || !data) return nil;
    id result=CFBridgingRelease(data);
    return size==sizeof data ? result : nil;   // not a property list reference
}
