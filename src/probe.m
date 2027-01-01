#import <IOUSBHost/IOUSBHost.h>
#include "playback.h"
#include <stdio.h>

static int describe(const IOUSBConfigurationDescriptor *cfg) {
    const UInt8 *p = (const UInt8 *)cfg;
    size_t left = CFSwapInt16LittleToHost(cfg->wTotalLength);
    while (left >= 2 && p[0] >= 2 && p[0] <= left) {
        for (unsigned i = 0; i < p[0]; ++i) printf("%02x ", p[i]);
        if (p[1] == 4 && p[0] >= 9)
            printf(" interface %u alt %u class %02x", p[2], p[3], p[5]);
        if (p[1] == 5 && p[0] >= 7)
            printf(" endpoint %02x type %u maxPacket %u interval %u",
                   p[2], p[3] & 3, p[4] | p[5] << 8, p[6]);
        putchar('\n');
        left -= p[0];
        p += p[0];
    }
    return left != 0;
}

static int readBootIdentity(IOUSBHostDevice *device) {
    IOUSBDeviceRequest request = {
        .bmRequestType = 0xc0, .bRequest = 1, .wLength = CFSwapInt16HostToLittle(8)
    };
    NSMutableData *data = [NSMutableData dataWithLength:8];
    NSUInteger received = 0;
    NSError *error = nil;
    if (![device sendDeviceRequest:request data:data bytesTransferred:&received
                 completionTimeout:0.5 error:&error] || received != 8) {
        fprintf(stderr, "Boot identity: %zu/8 bytes, %s\n", (size_t)received,
                error ? error.description.UTF8String : "short reply");
        return 1;
    }
    const UInt8 *reply = data.bytes;
    printf("Boot identity:");
    for (int i = 0; i < 8; ++i) printf(" %02x", reply[i]);
    putchar('\n');
    if (memcmp(reply, "\xeb\xaa\x55", 3)) {
        fputs("Unrecognized protocol signature\n", stderr);
        return 1;
    }
    printf("Boot stage %u, firmware bytes %02x %02x %02x\n",
           reply[3], reply[5], reply[6], reply[7]);
    return 0;
}

static int probe(void) {
    NSDictionary *match = @{@"IOProviderClass": @"IOUSBHostDevice",
                            @"idVendor": @((int)DSDACUSBVendorID), @"idProduct": @((int)DSDACUSBProductID)};
    io_service_t service = IOServiceGetMatchingService(0, (__bridge_retained CFDictionaryRef)match);
    if (!service) { fputs("0944:0207 missing\n", stderr); return 1; }
    puts("Found KORG USB 0944:0207");
    NSError *error = nil;
    IOUSBHostDevice *device = [[IOUSBHostDevice alloc] initWithIOService:service options:0
                                     queue:nil error:&error interestHandler:nil];
    IOObjectRelease(service);
    if (!device) {
        fprintf(stderr, "USB open 0x%08x: %s\n", (unsigned)error.code,
                error ? error.description.UTF8String : "unknown error");
        return 1;
    }
    const IOUSBConfigurationDescriptor *cfg = [device configurationDescriptorWithIndex:0 error:&error];
    int result = 1;
    if (cfg) result = describe(cfg);
    else fprintf(stderr, "USB configuration: %s\n", error ? error.description.UTF8String : "unknown error");
    int identity = readBootIdentity(device);
    [device destroy];
    return result || identity;
}

int main(void) {
    @autoreleasepool { return probe(); }
}
