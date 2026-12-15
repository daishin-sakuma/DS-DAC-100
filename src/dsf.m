#import <Foundation/Foundation.h>
#include "dsf.h"
#include <fcntl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <sys/stat.h>
#include <unistd.h>

// A DSF file is played from a ring of 4096-byte block pairs (left, right) that
// a reader thread fills from the file. The USB thread runs at real-time
// priority and only copies from the ring: it never waits on the disk, a file
// of any length plays, and a removed disk or a shortened file gives silence
// and ends playback instead of crashing.
enum { BlockBytes=4096, GroupBytes=2*BlockBytes, RingGroups=512 };   // 4 MiB: about 3 s of DSD128

struct DSFStream {
    int fd;
    unsigned rate;
    uint64_t bits, groups;
    BOOL lsbFirst;
    uint8_t *ring;
    _Atomic uint64_t loaded;     // block pairs read into the ring
    _Atomic uint64_t playing;    // the pair the USB thread is reading
    atomic_bool finished, failed, closing;
    pthread_t reader;
    BOOL readerStarted;
};

static uint32_t le32(const void *p) { uint32_t v; memcpy(&v,p,4); return CFSwapInt32LittleToHost(v); }
static uint64_t le64(const void *p) { uint64_t v; memcpy(&v,p,8); return CFSwapInt64LittleToHost(v); }

static void *readBlocks(void *ctx) {
    DSFStream *s=ctx;
    for (uint64_t group=0;group<s->groups && !atomic_load(&s->closing);) {
        if (group-atomic_load_explicit(&s->playing,memory_order_acquire)>=RingGroups) {
            usleep(2000);
            continue;
        }
        uint8_t *slot=s->ring+(group%RingGroups)*GroupBytes;
        if (pread(s->fd,slot,GroupBytes,92+(off_t)group*GroupBytes)!=GroupBytes) {
            atomic_store(&s->failed,true);
            break;
        }
        atomic_store_explicit(&s->loaded,++group,memory_order_release);
    }
    atomic_store_explicit(&s->finished,true,memory_order_release);
    return NULL;
}

DSFStream *dsfOpen(NSURL *url) {
    const int fd=open(url.fileSystemRepresentation,O_RDONLY);
    if (fd<0) return NULL;
    struct stat info;
    uint8_t p[92];
    if (fstat(fd,&info) || pread(fd,p,sizeof p,0)!=(ssize_t)sizeof p) { close(fd); return NULL; }
    const uint64_t length=(uint64_t)info.st_size;
    if (memcmp(p,"DSD ",4) || le64(p+4)!=28 ||
        le64(p+12)!=length || memcmp(p+28,"fmt ",4) || le64(p+32)!=52 ||
        le32(p+40)!=1 || le32(p+44)!=0 || le32(p+48)!=2 || le32(p+52)!=2 ||
        le32(p+72)!=BlockBytes || memcmp(p+80,"data",4)) { close(fd); return NULL; }
    unsigned rate=le32(p+56), order=le32(p+60);
    uint64_t bits=le64(p+64), data=le64(p+84);
    if ((rate!=2822400 && rate!=5644800) || (order!=1 && order!=8) ||
        !bits || bits>UINT64_MAX-32768 || data<12 || data>length-80 ||
        (bits+32767)/32768>(data-12)/GroupBytes) { close(fd); return NULL; }
    DSFStream *s=calloc(1,sizeof *s);
    uint8_t *ring=malloc((size_t)RingGroups*GroupBytes);
    if (!s || !ring) { free(s); free(ring); close(fd); return NULL; }
    s->fd=fd;
    s->rate=rate;
    s->bits=bits;
    s->groups=(bits+32767)/32768;
    s->lsbFirst=order==1;
    s->ring=ring;
    if (pthread_create(&s->reader,NULL,readBlocks,s)) { dsfClose(s); return NULL; }
    s->readerStarted=YES;
    return s;
}

unsigned dsfRate(const DSFStream *s) { return s->rate; }

BOOL dsfWaitReady(DSFStream *s,DACRunning keepPlaying,void *context) {
    const uint64_t wanted=MIN(s->groups,(uint64_t)RingGroups/2);
    while (atomic_load_explicit(&s->loaded,memory_order_acquire)<wanted) {
        if (atomic_load(&s->failed) || (keepPlaying && !keepPlaying(context))) return NO;
        usleep(2000);
    }
    return YES;
}

void dsfClose(DSFStream *s) {
    if (!s) return;
    atomic_store(&s->closing,true);
    if (s->readerStarted) pthread_join(s->reader,NULL);
    close(s->fd);
    free(s->ring);
    free(s);
}

// One byte of a channel at `offset` bytes into it, or the DSD silence pattern
// 0x69 past the end and while the reader has not caught up.
static uint8_t byteAt(const DSFStream *s,unsigned channel,uint64_t offset) {
    if (offset>=(s->bits+7)/8) return 0x69;
    const uint64_t group=offset/BlockBytes;
    if (group>=atomic_load_explicit(&s->loaded,memory_order_acquire)) return 0x69;
    uint8_t byte=s->ring[(group%RingGroups)*GroupBytes+channel*BlockBytes+offset%BlockBytes];
    if (s->lsbFirst) byte=__builtin_bitreverse8(byte);
    if (offset==s->bits/8 && s->bits%8) {
        uint8_t mask=0xff<<(8-s->bits%8);
        byte=(byte&mask)|(0x69&~mask);
    }
    return byte;
}

void dsfRender(DSFStream *s,uint64_t *offset,uint32_t *words,unsigned frames) {
    for (unsigned i=0;i<frames;++i,*offset+=8) {
        for (unsigned channel=0;channel<2;++channel) {
            for (unsigned half=0;half<2;++half) {
                uint32_t word=0;
                for (unsigned b=0;b<4;++b) word=(word<<8)|byteAt(s,channel,*offset+half*4+b);
                *words++=word;
            }
        }
    }
    // Let the reader reuse the slots behind this point.
    atomic_store_explicit(&s->playing,*offset/BlockBytes,memory_order_release);
}

BOOL dsfPlaying(const DSFStream *s,uint64_t offset) {
    if (offset>=(s->bits+7)/8) return NO;
    // A read error (disk removed, file shortened) ends playback once the
    // audio read before it has played.
    return !atomic_load(&s->failed) || offset/BlockBytes<atomic_load_explicit(&s->loaded,memory_order_acquire);
}

typedef struct {
    DSFStream *stream;
    uint64_t offset;
    DACRunning keepPlaying;
    DACStarted notify;
    void *context;
} Player;

static void render(void *ctx,uint32_t *words,unsigned frames) {
    Player *p=ctx;
    dsfRender(p->stream,&p->offset,words,frames);
}
static int running(void *ctx) {
    Player *p=ctx;
    return dsfPlaying(p->stream,p->offset) && (!p->keepPlaying || p->keepPlaying(p->context));
}
static void started(void *ctx,int ok) {
    Player *p=ctx;
    if (p->notify) p->notify(p->context,ok);
}

int playDSFFileWhileRunning(const char *firmware,NSURL *url,DACRunning keepPlaying,
                           DACStarted notify,void *context) {
    DSFStream *stream=dsfOpen(url);
    if (!stream) return 1;
    // A head start for the reader; Stop or Quit end the wait at once.
    if (!dsfWaitReady(stream,keepPlaying,context)) {
        dsfClose(stream);
        return keepPlaying && !keepPlaying(context) ? 0 : 1;
    }
    Player p={stream,0,keepPlaying,notify,context};
    const int result=playDSD(firmware,dsfRate(stream),render,running,started,&p);
    dsfClose(stream);
    return result;
}

int playDSFFile(const char *firmware,NSURL *url) {
    return playDSFFileWhileRunning(firmware,url,NULL,NULL,NULL);
}
