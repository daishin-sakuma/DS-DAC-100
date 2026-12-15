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

int main(void) {
    @autoreleasepool {
        DSFStream stream;
        uint32_t words[8];
        uint64_t offset=0;

        // Most significant bit first: bytes go out as they are, four to a word,
        // left channel then right; past the end comes the DSD silence pattern.
        NSURL *url=writeDSF(@"dsf-test-msb.dsf",2822400,8,64,nil);
        assert(dsfLoad(url,&stream)==0 && stream.rate==2822400 && stream.bits==64 && !stream.lsbFirst);
        dsfRender(&stream,&offset,words,2);
        assert(words[0]==0x01020304 && words[1]==0x05060708 && words[2]==0x11121314 && words[3]==0x15161718);
        assert(words[4]==0x69696969 && words[7]==0x69696969 && offset==16);

        // Least significant bit first: every byte is bit-reversed.
        url=writeDSF(@"dsf-test-lsb.dsf",5644800,1,64,nil);
        assert(dsfLoad(url,&stream)==0 && stream.lsbFirst && stream.rate==5644800);
        offset=0;
        dsfRender(&stream,&offset,words,1);
        assert(words[0]==(uint32_t)(0x80<<24|0x40<<16|0xc0<<8|0x20));

        // A last byte only partly used: its unused bits take the silence pattern.
        url=writeDSF(@"dsf-test-partial.dsf",2822400,8,60,nil);
        assert(dsfLoad(url,&stream)==0);
        offset=0;
        dsfRender(&stream,&offset,words,1);
        assert(words[1]==0x05060709);

        // Malformed files are refused.
        assert(dsfLoad(writeDSF(@"dsf-test-rate.dsf",44100,8,64,nil),&stream));
        assert(dsfLoad(writeDSF(@"dsf-test-size.dsf",2822400,8,64,^(NSMutableData *d) { put64(d,12,d.length+1); }),&stream));
        assert(dsfLoad(writeDSF(@"dsf-test-blocks.dsf",2822400,8,40000,nil),&stream));   // needs 2 blocks, has 1
        assert(dsfLoad(writeDSF(@"dsf-test-mono.dsf",2822400,8,64,^(NSMutableData *d) { put32(d,52,1); }),&stream));
        assert(dsfLoad([NSURL fileURLWithPath:@"/nonexistent.dsf"],&stream));
        puts("DSF parsing and rendering passed.");
    }
    return 0;
}
