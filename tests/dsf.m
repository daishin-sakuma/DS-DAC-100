// DSF parsing and the words sent to the DAC, without a DAC.
#import <Foundation/Foundation.h>
#include "../src/dsf.h"
#include <assert.h>

static void put32(NSMutableData *d,size_t at,uint32_t v) { v=CFSwapInt32HostToLittle(v); [d replaceBytesInRange:NSMakeRange(at,4) withBytes:&v]; }
static void put64(NSMutableData *d,size_t at,uint64_t v) { v=CFSwapInt64HostToLittle(v); [d replaceBytesInRange:NSMakeRange(at,8) withBytes:&v]; }

// A stereo DSF of one 4096-byte block per channel: left bytes 0x01.., right 0x11...
static NSURL *writeDSF(NSString *name,unsigned rate,unsigned order,uint64_t bits,void (^tweak)(NSMutableData *)) {
    NSMutableData *d=[NSMutableData dataWithLength:92+8192];
    memcpy(d.mutableBytes,"DSD ",4);
    put64(d,4,28);
    put64(d,12,d.length);
    memcpy((uint8_t *)d.mutableBytes+28,"fmt ",4);
    put64(d,32,52);
    put32(d,40,1); put32(d,44,0); put32(d,48,2); put32(d,52,2);
    put32(d,56,rate); put32(d,60,order); put64(d,64,bits); put32(d,72,4096);
    memcpy((uint8_t *)d.mutableBytes+80,"data",4);
    put64(d,84,12+8192);
    uint8_t *data=(uint8_t *)d.mutableBytes+92;
    for (unsigned i=0;i<8;++i) { data[i]=(uint8_t)(1+i); data[4096+i]=(uint8_t)(0x11+i); }
    if (tweak) tweak(d);
    NSURL *url=[NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:name]];
    assert([d writeToURL:url atomically:YES]);
    return url;
}

static DSFStream *ready(NSURL *url) {
    DSFStream *stream=dsfOpen(url);
    if (stream) assert(dsfWaitReady(stream,NULL,NULL));
    return stream;
}

int main(void) {
    @autoreleasepool {
        uint32_t words[8];
        uint64_t offset=0;

        // Most significant bit first: bytes go out as they are, four to a word,
        // left channel then right; past the end comes the DSD silence pattern.
        DSFStream *stream=ready(writeDSF(@"dsf-test-msb.dsf",2822400,8,64,nil));
        assert(stream && dsfRate(stream)==2822400 && dsfPlaying(stream,0));
        dsfRender(stream,&offset,words,2);
        assert(words[0]==0x01020304 && words[1]==0x05060708 && words[2]==0x11121314 && words[3]==0x15161718);
        assert(words[4]==0x69696969 && words[7]==0x69696969 && offset==16 && !dsfPlaying(stream,offset));
        dsfClose(stream);

        // Least significant bit first: every byte is bit-reversed.
        stream=ready(writeDSF(@"dsf-test-lsb.dsf",5644800,1,64,nil));
        assert(stream && dsfRate(stream)==5644800);
        offset=0;
        dsfRender(stream,&offset,words,1);
        assert(words[0]==(uint32_t)(0x80<<24|0x40<<16|0xc0<<8|0x20));
        dsfClose(stream);

        // A last byte only partly used: its unused bits take the silence pattern.
        stream=ready(writeDSF(@"dsf-test-partial.dsf",2822400,8,60,nil));
        assert(stream);
        offset=0;
        dsfRender(stream,&offset,words,1);
        assert(words[1]==0x05060709);
        dsfClose(stream);

        // A file far longer than the ring plays through in order: the reader
        // refills slots behind the playing position.
        {
            const uint64_t groups=1500;   // about 3 x the 512-pair ring
            NSMutableData *d=[NSMutableData dataWithLength:92+groups*8192];
            NSURL *base=writeDSF(@"dsf-test-long-header.dsf",2822400,8,groups*32768,nil);
            NSData *header=[NSData dataWithContentsOfURL:base];
            [d replaceBytesInRange:NSMakeRange(0,92) withBytes:header.bytes];
            put64(d,12,d.length);
            put64(d,84,12+groups*8192);
            uint8_t *data=(uint8_t *)d.mutableBytes+92;
            for (uint64_t g=0;g<groups;++g) { data[g*8192]=(uint8_t)g; data[g*8192+4096]=(uint8_t)~g; }
            NSURL *url=[NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:@"dsf-test-long.dsf"]];
            assert([d writeToURL:url atomically:YES]);
            stream=ready(url);
            assert(stream);
            offset=0;
            uint32_t frame[4];
            for (uint64_t g=0;g<groups;++g) {
                // Wait for the reader, as the DAC's pacing would.
                for (int tries=0;tries<2000;++tries) {
                    uint64_t probe=offset;
                    dsfRender(stream,&probe,frame,1);
                    if (frame[0]>>24==(uint8_t)g || g==0) break;
                    usleep(1000);
                }
                uint64_t at=offset;
                dsfRender(stream,&at,frame,1);
                assert(frame[0]>>24==(uint8_t)g && frame[2]>>24==(uint8_t)~g);
                offset+=4096;
                uint64_t skip=offset;
                dsfRender(stream,&skip,frame,0);   // publish the position
            }
            assert(!dsfPlaying(stream,offset));
            dsfClose(stream);
        }

        // Malformed files are refused.
        assert(!dsfOpen(writeDSF(@"dsf-test-rate.dsf",44100,8,64,nil)));
        assert(!dsfOpen(writeDSF(@"dsf-test-size.dsf",2822400,8,64,^(NSMutableData *d) { put64(d,12,d.length+1); })));
        assert(!dsfOpen(writeDSF(@"dsf-test-blocks.dsf",2822400,8,40000,nil)));   // needs 2 blocks, has 1
        assert(!dsfOpen(writeDSF(@"dsf-test-mono.dsf",2822400,8,64,^(NSMutableData *d) { put32(d,52,1); })));
        assert(!dsfOpen([NSURL fileURLWithPath:@"/nonexistent.dsf"]));
        puts("DSF parsing and rendering passed.");
    }
    return 0;
}
