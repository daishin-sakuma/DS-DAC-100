#import <Foundation/Foundation.h>
#include "dsf.h"
#include <stdio.h>

typedef struct {
    const uint8_t *data;
    uint64_t bits, offset;
    BOOL lsbFirst;
    DACRunning keepPlaying;
    DACStarted notify;
    void *context;
} DSF;
static uint32_t le32(const void *p) { uint32_t v; memcpy(&v,p,4); return CFSwapInt32LittleToHost(v); }
static uint64_t le64(const void *p) { uint64_t v; memcpy(&v,p,8); return CFSwapInt64LittleToHost(v); }

static uint32_t nextWord(DSF *s,unsigned channel,uint64_t offset) {
    uint32_t word=0;
    for (unsigned i=0;i<4;++i,++offset) {
        uint8_t byte=0x69;
        if (offset<((s->bits+7)/8)) {
            byte=s->data[offset/4096*8192+channel*4096+offset%4096];
            if (s->lsbFirst) byte=__builtin_bitreverse8(byte);
            if (offset==s->bits/8 && s->bits%8) {
                uint8_t mask=0xff<<(8-s->bits%8);
                byte=(byte&mask)|(0x69&~mask);
            }
        }
        word=(word<<8)|byte;
    }
    return word;
}

static void render(void *ctx,uint32_t *words,unsigned frames) {
    DSF *s=ctx;
    for (unsigned i=0;i<frames;++i,s->offset+=8) {
        for (unsigned channel=0;channel<2;++channel) {
            *words++=nextWord(s,channel,s->offset);
            *words++=nextWord(s,channel,s->offset+4);
        }
    }
}
static int running(void *ctx) {
    DSF *s=ctx;
    return s->offset<(s->bits+7)/8 && (!s->keepPlaying || s->keepPlaying(s->context));
}
static void started(void *ctx,int ok) {
    DSF *s=ctx;
    if (s->notify) s->notify(s->context,ok);
}

// Reads and checks a stereo DSD64/128 DSF file into memory (see the header).
int dsfLoad(NSURL *url,DSFStream *stream) {
    *stream=(DSFStream){0};
    // Read the whole file into memory first. The USB thread runs at real-time
    // priority: reading a mapped file there would wait on the disk at every
    // page fault and crash (SIGBUS) if the disk went away or the file shrank.
    // 2 GiB holds about 24 minutes of DSD128 or 48 of DSD64.
    NSNumber *size=nil;
    [url getResourceValue:&size forKey:NSURLFileSizeKey error:NULL];
    if (!size || size.unsignedLongLongValue>(2ull<<30)) return 1;
    NSData *file=[NSData dataWithContentsOfURL:url options:NSDataReadingUncached error:NULL];
    const uint8_t *p=file.bytes;
    if (file.length<92 || memcmp(p,"DSD ",4) || le64(p+4)!=28 ||
        le64(p+12)!=file.length || memcmp(p+28,"fmt ",4) || le64(p+32)!=52 ||
        le32(p+40)!=1 || le32(p+44)!=0 || le32(p+48)!=2 || le32(p+52)!=2 ||
        le32(p+72)!=4096 || memcmp(p+80,"data",4)) return 1;
    unsigned rate=le32(p+56), order=le32(p+60);
    uint64_t bits=le64(p+64), data=le64(p+84);
    if ((rate!=2822400 && rate!=5644800) || (order!=1 && order!=8) ||
        !bits || bits>UINT64_MAX-32768 || data<12 || data>file.length-80 ||
        (bits+32767)/32768>(data-12)/8192) return 1;
    stream->file=file;
    stream->rate=rate;
    stream->bits=bits;
    stream->lsbFirst=order==1;
    return 0;
}

void dsfRender(const DSFStream *stream,uint64_t *offset,uint32_t *words,unsigned frames) {
    DSF s={(const uint8_t *)stream->file.bytes+92,stream->bits,*offset,stream->lsbFirst,NULL,NULL,NULL};
    render(&s,words,frames);
    *offset=s.offset;
}

int playDSFFileWhileRunning(const char *firmware,NSURL *url,DACRunning keepPlaying,
                           DACStarted notify,void *context) {
    DSFStream stream;
    if (dsfLoad(url,&stream)) return 1;
    NSData * __attribute__((objc_precise_lifetime)) file=stream.file;
    DSF s={(const uint8_t *)file.bytes+92,stream.bits,0,stream.lsbFirst,keepPlaying,notify,context};
    return playDSD(firmware,stream.rate,render,running,started,&s);
}

int playDSFFile(const char *firmware,NSURL *url) {
    return playDSFFileWhileRunning(firmware,url,NULL,NULL,NULL);
}
