#include <CoreAudio/CoreAudio.h>
#include <CoreFoundation/CoreFoundation.h>
#include <math.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

typedef struct {
    double rate;
    unsigned position;
    atomic_uint callbacks;
    int tone;
} Session;

static OSStatus audioIO(AudioDeviceID id,const AudioTimeStamp *now,const AudioBufferList *input,
                        const AudioTimeStamp *inputTime,AudioBufferList *output,
                        const AudioTimeStamp *outTime,void *context) {
    Session *s=context;
    for (unsigned b=0;b<output->mNumberBuffers;++b) {
        AudioBuffer *buf=&output->mBuffers[b];
        float *samples=buf->mData;
        if (!samples || !buf->mNumberChannels) continue;
        unsigned frames=buf->mDataByteSize/(sizeof(float)*buf->mNumberChannels);
        for (unsigned i=0;i<frames;++i) {
            double t=(s->position+i)/s->rate;
            double beat=t-floor(t);
            double envelope=fmax(0,fmin(1,fmin((beat-0.1)*25,(0.84-beat)*25)));
            float x=s->tone ? 0.042*envelope*sin(2*M_PI*((unsigned)t%2 ? 660 : 440)*beat) : 0;
            for (unsigned c=0;c<buf->mNumberChannels;++c) samples[i*buf->mNumberChannels+c]=x;
        }
        if (b+1==output->mNumberBuffers) s->position+=frames;
    }
    atomic_fetch_add_explicit(&s->callbacks,1,memory_order_relaxed);
    return noErr;
}

int main(int argc,char **argv) {
    CFStringRef uid=CFSTR("local.dsdac100.output");
    AudioObjectPropertyAddress addr={kAudioHardwarePropertyTranslateUIDToDevice,kAudioObjectPropertyScopeGlobal,0};
    AudioDeviceID device=0;
    UInt32 n=sizeof device;
    OSStatus status=AudioObjectGetPropertyData(kAudioObjectSystemObject,&addr,sizeof uid,&uid,&n,&device);
    if (status || !device) { fputs("DS-DAC-100 is absent from system HAL\n",stderr); return 1; }
    if (argc==3 && !strcmp(argv[1],"--rate")) {
        Float64 rate=strtoul(argv[2],NULL,10),actual=0;
        addr.mSelector=kAudioDevicePropertyNominalSampleRate;
        status=AudioObjectSetPropertyData(device,&addr,0,NULL,sizeof rate,&rate);
        for (unsigned i=0; !status && i<100;++i) {
            n=sizeof actual;
            status=AudioObjectGetPropertyData(device,&addr,0,NULL,&n,&actual);
            if (actual==rate) break;
            usleep(20000);
        }
        if (status || actual!=rate) {fprintf(stderr,"Rate change failed\n");return 1;}
    }
    AudioStreamBasicDescription fmt={0};
    addr.mSelector=kAudioDevicePropertyStreamFormat;
    addr.mScope=kAudioDevicePropertyScopeOutput;
    n=sizeof fmt;
    status=AudioObjectGetPropertyData(device,&addr,0,NULL,&n,&fmt);
    if (status || fmt.mFormatID!=kAudioFormatLinearPCM || !(fmt.mFormatFlags&kAudioFormatFlagIsFloat) ||
        fmt.mBitsPerChannel!=32 || fmt.mChannelsPerFrame!=2) return 1;
    Session s={.rate=fmt.mSampleRate,.tone=argc==2 && !strcmp(argv[1],"--tone")};
    unsigned seconds=s.tone ? 6 : 1;
    if (argc==3 && !strcmp(argv[1],"--seconds")) {
        seconds=(unsigned)strtoul(argv[2],NULL,10);
        if (!seconds || seconds>600) return 2;
    }
    AudioDeviceIOProcID proc=NULL;
    status=AudioDeviceCreateIOProcID(device,audioIO,&s,&proc);
    if (!status) status=AudioDeviceStart(device,proc);
    if (!status) {
        sleep(seconds);
        status=AudioDeviceStop(device,proc);
    }
    if (proc) AudioDeviceDestroyIOProcID(device,proc);
    printf("System HAL device %u, %.0f Hz, callbacks %u, status %d\n",device,s.rate,s.callbacks,(int)status);
    return status || !s.callbacks;
}
