#import <Foundation/Foundation.h>
#import <AudioToolbox/AudioToolbox.h>
#include "playback.h"
#include <stdio.h>

int playDSFFile(const char *firmware, NSURL *url);
typedef struct {
    ExtAudioFileRef file;
    float samples[2048];
    unsigned offset,count;
    OSStatus error;
    BOOL done;
} Player;

static void readFrames(void *ctx,float *out,unsigned frames) {
    Player *p=ctx;
    memset(out,0,frames*2*sizeof(float));
    while (frames && !p->done) {
        if (p->offset==p->count) {
            UInt32 n=1024;
            AudioBufferList buffers={1,{{2,sizeof p->samples,p->samples}}};
            p->error=ExtAudioFileRead(p->file,&n,&buffers);
            p->offset=0;
            p->count=n;
            if (p->error || !n) { p->done=YES; break; }
        }
        unsigned n=MIN(frames,p->count-p->offset);
        memcpy(out,p->samples+p->offset*2,n*2*sizeof(float));
        frames-=n;
        out+=n*2;
        p->offset+=n;
    }
}
static int playing(void *ctx) { return !((Player *)ctx)->done; }
static void startup(void *ctx,int success) { (void)ctx; (void)success; }

int main(int argc,char **argv) {
    @autoreleasepool {
        if (argc!=3) { fputs("Usage: play-file KORGUA audio-file\n",stderr); return 2; }
        NSURL *url=[NSURL fileURLWithPath:@(argv[2])];
        if ([url.pathExtension.lowercaseString isEqualToString:@"dsf"]) return playDSFFile(argv[1],url);
        Player p={0};
        OSStatus err=ExtAudioFileOpenURL((__bridge CFURLRef)url,&p.file);
        if (err) { fprintf(stderr,"Open audio file: %d\n",(int)err);return 1; }
        AudioStreamBasicDescription source={0};
        UInt32 size=sizeof source;
        err=ExtAudioFileGetProperty(p.file,kExtAudioFileProperty_FileDataFormat,&size,&source);
        unsigned rate=48000;
        const unsigned supported[]={44100,48000,88200,96000,176400,192000};
        for (unsigned i=0;i<6;++i) if (source.mSampleRate==supported[i]) rate=supported[i];
        AudioStreamBasicDescription format={rate,kAudioFormatLinearPCM,kAudioFormatFlagsNativeFloatPacked,8,1,8,2,32,0};
        if (!err) err=ExtAudioFileSetProperty(p.file,kExtAudioFileProperty_ClientDataFormat,sizeof format,&format);
        int result=err ? 1 : playDAC(argv[1],rate,readFrames,playing,startup,&p);
        ExtAudioFileDispose(p.file);
        return result || p.error;
    }
}
