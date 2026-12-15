#import <Foundation/Foundation.h>
#import <AudioToolbox/AudioToolbox.h>
#include "dsf.h"
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>

// Control-C, closing the terminal or a kill ask playback to stop. The USB loop
// then ends normally, so the DAC is muted and its stream stopped before exit,
// instead of being cut off mid-stream with a pop.
static volatile sig_atomic_t stopRequested;
static void requestStop(int signal) { (void)signal; stopRequested=1; }
static int keepPlaying(void *ctx) { (void)ctx; return !stopRequested; }

// The file is decoded on its own thread into a ring of about two seconds; the
// real-time USB thread only copies from the ring and never waits on the disk.
enum { RingFrames=1<<19 };
typedef struct {
    ExtAudioFileRef file;
    unsigned channels;
    float *ring;
    _Atomic uint64_t written, read;
    atomic_bool finished;
    OSStatus error;
} Player;

static void *decode(void *ctx) {
    Player *p=ctx;
    float chunk[4096*2], stereo[4096*2];
    while (!stopRequested) {
        uint64_t written=atomic_load_explicit(&p->written,memory_order_relaxed);
        if (written-atomic_load_explicit(&p->read,memory_order_acquire)>RingFrames-4096) {
            usleep(5000);
            continue;
        }
        UInt32 n=4096;
        AudioBufferList buffers={1,{{p->channels,(UInt32)(n*p->channels*sizeof(float)),chunk}}};
        OSStatus error=ExtAudioFileRead(p->file,&n,&buffers);
        if (error || !n) { p->error=error; break; }
        for (UInt32 i=0;i<n;++i) {
            // A mono file plays on both channels.
            stereo[2*i]=chunk[i*p->channels];
            stereo[2*i+1]=chunk[i*p->channels+(p->channels>1)];
        }
        for (UInt32 i=0;i<n;++i) memcpy(&p->ring[2*((written+i)%RingFrames)],&stereo[2*i],2*sizeof(float));
        atomic_store_explicit(&p->written,written+n,memory_order_release);
    }
    atomic_store_explicit(&p->finished,true,memory_order_release);
    return NULL;
}
static void readFrames(void *ctx,float *out,unsigned frames) {
    Player *p=ctx;
    uint64_t read=atomic_load_explicit(&p->read,memory_order_relaxed);
    const uint64_t available=atomic_load_explicit(&p->written,memory_order_acquire)-read;
    const unsigned count=(unsigned)MIN((uint64_t)frames,available);
    for (unsigned i=0;i<count;++i) memcpy(&out[2*i],&p->ring[2*((read+i)%RingFrames)],2*sizeof(float));
    memset(out+2*count,0,(frames-count)*2*sizeof(float));
    atomic_store_explicit(&p->read,read+count,memory_order_release);
}
static int playing(void *ctx) {
    Player *p=ctx;
    if (stopRequested) return 0;
    return !atomic_load_explicit(&p->finished,memory_order_acquire) ||
        atomic_load_explicit(&p->written,memory_order_acquire)!=atomic_load_explicit(&p->read,memory_order_relaxed);
}
static void startup(void *ctx,int success) { (void)ctx; (void)success; }

int main(int argc,char **argv) {
    @autoreleasepool {
        if (argc!=3) { fputs("Usage: play-file KORGUA audio-file\n",stderr); return 2; }
        struct sigaction action={0};
        action.sa_handler=requestStop;
        sigemptyset(&action.sa_mask);
        sigaction(SIGINT,&action,NULL);
        sigaction(SIGTERM,&action,NULL);
        sigaction(SIGHUP,&action,NULL);
        NSURL *url=[NSURL fileURLWithPath:@(argv[2])];
        if ([url.pathExtension.lowercaseString isEqualToString:@"dsf"])
            return playDSFFileWhileRunning(argv[1],url,keepPlaying,NULL,NULL);
        Player p={0};
        OSStatus err=ExtAudioFileOpenURL((__bridge CFURLRef)url,&p.file);
        if (err) { fprintf(stderr,"Open audio file: %d\n",(int)err);return 1; }
        AudioStreamBasicDescription source={0};
        UInt32 size=sizeof source;
        err=ExtAudioFileGetProperty(p.file,kExtAudioFileProperty_FileDataFormat,&size,&source);
        if (!err && (source.mChannelsPerFrame<1 || source.mChannelsPerFrame>2)) {
            fputs("Only mono and stereo files can be played.\n",stderr);
            ExtAudioFileDispose(p.file);
            return 1;
        }
        p.channels=source.mChannelsPerFrame;
        unsigned rate=48000;
        const unsigned supported[]={44100,48000,88200,96000,176400,192000};
        for (unsigned i=0;i<6;++i) if (source.mSampleRate==supported[i]) rate=supported[i];
        AudioStreamBasicDescription format={rate,kAudioFormatLinearPCM,kAudioFormatFlagsNativeFloatPacked,
            p.channels*4,1,p.channels*4,p.channels,32,0};
        if (!err) err=ExtAudioFileSetProperty(p.file,kExtAudioFileProperty_ClientDataFormat,sizeof format,&format);
        p.ring=calloc((size_t)RingFrames*2,sizeof(float));
        if (err || !p.ring) { ExtAudioFileDispose(p.file); free(p.ring); return 1; }
        pthread_t reader;
        if (pthread_create(&reader,NULL,decode,&p)) { ExtAudioFileDispose(p.file); free(p.ring); return 1; }
        // Let the reader get ahead before the DAC starts asking for audio.
        for (int i=0;i<200 && !atomic_load(&p.finished) && atomic_load(&p.written)<(uint64_t)rate/2;++i) usleep(5000);
        int result=playDAC(argv[1],rate,readFrames,playing,startup,&p);
        stopRequested=1;
        pthread_join(reader,NULL);
        ExtAudioFileDispose(p.file);
        free(p.ring);
        return result || p.error;
    }
}
