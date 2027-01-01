// Device control: opening the DAC and booting it from the firmware in
// KORG's driver (KORGUA). Used by the USB transport and the tools.
#import <IOUSBHost/IOUSBHost.h>
#import <CommonCrypto/CommonDigest.h>
#include "playback.h"
#include <stdio.h>
#include <pthread.h>

// The parts of the KORGUA image this driver loads: the FX2 loader, the FPGA
// bitstream and the runtime firmware. Offsets are meaningful only in the exact
// image identified below.
typedef struct { NSUInteger offset, length; } ImagePart;
static const ImagePart loaderPart={0x26e70,8083}, fpgaPart={0x28e10,72668}, runtimePart={0x3a9f0,12021};
static NSData *imagePart(NSData *image,ImagePart part) { return [image subdataWithRange:NSMakeRange(part.offset,part.length)]; }

// USB control requests. The Cypress FX2 boot loader takes vendor request 0xa0
// to write its RAM, CPUCS (0xe600) holding the CPU in reset while it loads.
enum { vendorOut=0x40, vendorIn=0xc0, fx2Load=0xa0, fx2CPUCS=0xe600 };
// Requests of the DS-DAC's own loader (boot stages 1 to 3).
enum { requestIdentity=1, requestStatus=2, requestFPGABegin=8, requestFPGAEnd=9 };

// An error's description for a message; some calls fail without one.
static const char *reason(NSError *error) { return error ? error.description.UTF8String : "unknown error"; }

static NSData *verifiedDriver(const char *path) {
    if (!path || !*path) return nil;
    NSData *file = [NSData dataWithContentsOfFile:@(path)];
    const uint8_t expected[] = {0xc5,0xab,0xee,0x0e,0xd5,0x10,0x74,0x5c,
        0x30,0x0d,0x1f,0x6b,0xab,0x50,0xcf,0x8b,0xd5,0x03,0x71,0xc0,0xa0,
        0x8b,0xd1,0x3d,0x44,0x2c,0x2d,0x16,0xa8,0x55,0xc9,0xa1};
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    if (!file || file.length > UINT32_MAX || file.length < loaderPart.offset + loaderPart.length)
        return nil;
    CC_SHA256(file.bytes, (CC_LONG)file.length, digest);
    if (memcmp(digest, expected, sizeof expected)) return nil;
    return file;
}

static BOOL transfer(IOUSBHostDevice *device, uint8_t type, uint8_t code,
                     uint16_t value, NSMutableData *data) {
    IOUSBDeviceRequest request = {.bmRequestType=type, .bRequest=code,
        .wValue=CFSwapInt16HostToLittle(value), .wLength=CFSwapInt16HostToLittle(data.length)};
    NSError *error = nil;
    NSUInteger count = 0;
    BOOL ok = [device sendDeviceRequest:request data:data bytesTransferred:&count
                     completionTimeout:0.5 error:&error];
    if (ok && count == data.length) return YES;
    fprintf(stderr,"USB request %02x at %04x: %zu/%zu, %s\n",code,value,(size_t)count,
            (size_t)data.length,error ? error.description.UTF8String : "short transfer");
    return NO;
}

// Isochronous completions pace the transport thread. Deliver them on a
// user-interactive queue so a busy desktop cannot starve them.
static dispatch_queue_t completionQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("local.dsdac100.usb", dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
    });
    return queue;
}

IOUSBHostInterface *openInterface(IOUSBHostDevice *device, unsigned number) {
    for (unsigned attempt = 0; attempt < 50; ++attempt) {
        io_iterator_t children = 0;
        if (IORegistryEntryGetChildIterator(device.ioService, kIOServicePlane, &children)) return nil;
        io_service_t child;
        while ((child = IOIteratorNext(children))) {
            NSNumber *index = CFBridgingRelease(IORegistryEntryCreateCFProperty(child,
                CFSTR("bInterfaceNumber"), NULL, 0));
            BOOL matches = IOObjectConformsTo(child,"IOUSBHostInterface") && index && index.unsignedIntValue == number;
            if (matches) {
                NSError *error = nil;
                IOUSBHostInterface *iface = [[IOUSBHostInterface alloc] initWithIOService:child
                              options:0 queue:completionQueue() error:&error interestHandler:nil];
                IOObjectRelease(child);
                IOObjectRelease(children);
                if (!iface) fprintf(stderr,"Open interface: %s\n",reason(error));
                return iface;
            }
            IOObjectRelease(child);
        }
        IOObjectRelease(children);
        [NSThread sleepForTimeInterval:0.02];
    }
    return nil;
}

static BOOL configureFPGA(IOUSBHostDevice *device, NSData *bits) {
    NSError *error = nil;
    if (![device configureWithValue:1 matchInterfaces:YES error:&error]) {
        fprintf(stderr,"Configure USB: %s\n",reason(error));
        return NO;
    }
    IOUSBHostInterface *iface = openInterface(device,0);
    if (!iface) return NO;
    IOUSBHostPipe *pipe = [iface copyPipeWithAddress:2 error:&error];
    BOOL ok = pipe && transfer(device,vendorOut,requestFPGABegin,0,nil);
    const uint8_t *src = bits.bytes;
    // Configuration clocks continue for sixteen bytes after the bitstream.
    for (NSUInteger offset=0; ok && offset<=bits.length;) {
        BOOL trailer = offset==bits.length;
        NSUInteger n = trailer ? 16 : MIN(8192,bits.length-offset);
        NSMutableData *chunk = [NSMutableData dataWithLength:n];
        uint8_t *dst = chunk.mutableBytes;
        for (NSUInteger i=0;i<n;++i) dst[i]=trailer ? 0xff : __builtin_bitreverse8(src[offset+i]);
        NSUInteger written=0;
        ok=[pipe sendIORequestWithData:chunk bytesTransferred:&written completionTimeout:1 error:&error] && written==n;
        offset+=n;
    }
    if (ok) ok=transfer(device,vendorOut,requestFPGAEnd,0,nil);
    [iface destroy];
    if (!ok && error) fprintf(stderr,"FPGA download: %s\n",error.description.UTF8String);
    return ok;
}

static BOOL loadRAM(IOUSBHostDevice *device, NSData *image, NSData *endpoints) {
    const uint8_t *p = image.bytes;
    // Validate the entire record list before halting the FX2.
    size_t pos = 0;
    while (image.length - pos >= 4 && p[pos+3] == 0) {
        size_t length = p[pos];
        unsigned address = p[pos+1]*256u + p[pos+2];
        if (!length || length > image.length-pos-4 || address+length > 0x4000) return NO;
        pos += 4+length;
    }
    if (image.length-pos != 4 || memcmp(p+pos,"\0\0\0\1",4)) return NO;
    NSMutableData *reset = [NSMutableData dataWithBytes:"\1" length:1];
    if (!transfer(device,vendorOut,fx2Load,fx2CPUCS,reset)) return NO;
    for (size_t i=0; i<pos; i+=4+p[i]) {
        NSMutableData *record = [NSMutableData dataWithBytes:p+i+4 length:p[i]];
        if (!transfer(device,vendorOut,fx2Load,p[i+1]*256u+p[i+2],record)) return NO;
    }
    if (endpoints && !transfer(device,vendorOut,fx2Load,3,[endpoints mutableCopy])) return NO;
    [reset resetBytesInRange:NSMakeRange(0,1)];
    return transfer(device,vendorOut,fx2Load,fx2CPUCS,reset);
}

IOUSBHostDevice *openDevice(void) {
        NSDictionary *match = @{@"IOProviderClass":@"IOUSBHostDevice",
                                @"idVendor":@((int)DSDACUSBVendorID), @"idProduct":@((int)DSDACUSBProductID)};
        io_service_t s = IOServiceGetMatchingService(0,(__bridge_retained CFDictionaryRef)match);
        if (!s) return nil;
        NSError *error = nil;
        IOUSBHostDevice *device = [[IOUSBHostDevice alloc] initWithIOService:s options:0 queue:completionQueue()
                                                                      error:&error interestHandler:nil];
        IOObjectRelease(s);
        if (!device) { fprintf(stderr,"Open device: %s\n",reason(error)); return nil; }
        return device;
}

static int bootDACLocked(const char *path);
// The driver boots a newly connected DAC from its presence monitor and again,
// as a check, when a stream starts. Two boots at once would interleave the
// firmware download, so they run one at a time.
int bootDAC(const char *path) {
    static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&lock);
    int result = bootDACLocked(path);
    pthread_mutex_unlock(&lock);
    return result;
}

static int bootDACLocked(const char *path) {
    @autoreleasepool {
        NSData *image = verifiedDriver(path);
        if (!image) { fputs("Unsupported KORGUA binary\n",stderr); return 2; }
        for (unsigned pass=0; pass<4; ++pass) {
            IOUSBHostDevice *device = nil;
            for (unsigned i=0; i < (pass ? 80u : 1u) && !device; ++i) {
                device=openDevice();
                if (!device && pass) [NSThread sleepForTimeInterval:0.1];
            }
            if (!device) return 1;
            NSMutableData *identity = [NSMutableData dataWithLength:8];
            BOOL ok = transfer(device,vendorIn,requestIdentity,0,identity);
            const uint8_t *id = identity.bytes;
            if (!ok || memcmp(id,"\xeb\xaa\x55",3)) { [device destroy]; return 1; }
            printf("Boot stage %u\n",id[3]);
            if (id[3]==1) {
                ok = loadRAM(device,imagePart(image,loaderPart),nil);
            } else if (memcmp(id+5,"\x01\x23\x0e",3)) {
                ok = NO;
            } else if (id[3]==2) {
                // Max bytes per microframe, IN/OUT pairs from CalculateEndpointSizes.
                // Stereo PCM has one port pair, DSD has two. 352.8 kHz is the
                // only rate configured in the fourth alternate setting.
                const uint16_t endpoints[]={60,60,108,108,204,204,364,364,100,100,196,196};
                NSData *sizes=[NSData dataWithBytes:endpoints length:sizeof endpoints];
                ok = configureFPGA(device,imagePart(image,fpgaPart));
                if (ok) ok = loadRAM(device,imagePart(image,runtimePart),sizes);
            } else if (id[3]==3) {
                NSMutableData *status=[NSMutableData dataWithLength:1];
                ok = transfer(device,vendorIn,requestStatus,0,status) && *(const uint8_t *)status.bytes==0;
                [device destroy];
                if (ok) puts("FPGA configured, runtime ready");
                return ok ? 0 : 1;
            } else ok=NO;
            [device destroy];
            if (!ok) return 1;
            [NSThread sleepForTimeInterval:1.0];
        }
        return 1;
    }
}
