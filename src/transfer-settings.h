#pragma once
// The USB transfer settings a stream runs with, from the driver settings or
// the bundle's Transfer.plist. Shared by the USB transport (playback.m) and
// the driver, which reports the resulting delay to Core Audio: both must read
// the same batch length and queue depth for the same settings.
#import <Foundation/Foundation.h>
#include <math.h>

typedef struct { unsigned batchMs, slots, leadMs, warmupMs, timeoutMs, clockLossMs; } TransferSettings;

static inline unsigned transferBoundedSetting(NSDictionary *settings, NSString *key,
                                              unsigned minimum, unsigned maximum, unsigned fallback) {
    id value=settings[key];
    if (![value isKindOfClass:[NSNumber class]] ||
        CFGetTypeID((__bridge CFTypeRef)value)==CFBooleanGetTypeID()) return fallback;
    double number=[value doubleValue];
    return number>=minimum && number<=maximum && floor(number)==number ? (unsigned)number : fallback;
}

// BatchMs, QueueDepth, ScheduleLeadMs and PCMWarmupMs count only with the
// Custom profile; the other profiles have fixed values.
static inline TransferSettings transferSettings(NSDictionary *settings) {
    TransferSettings standard={8,6,8,120,1000,512};
    NSString *profile=settings[@"Profile"];
    if ([@"LowLatency" isEqual:profile]) standard=(TransferSettings){4,5,4,120,1000,512};
    if ([@"Stable" isEqual:profile]) standard=(TransferSettings){8,10,12,120,1000,512};
    if ([@"Custom" isEqual:profile]) {
        standard.batchMs=transferBoundedSetting(settings,@"BatchMs",4,8,standard.batchMs);
        standard.slots=transferBoundedSetting(settings,@"QueueDepth",4,12,standard.slots);
        standard.leadMs=transferBoundedSetting(settings,@"ScheduleLeadMs",4,24,standard.leadMs);
        standard.warmupMs=transferBoundedSetting(settings,@"PCMWarmupMs",0,1000,standard.warmupMs);
    }
    standard.timeoutMs=transferBoundedSetting(settings,@"TimeoutMs",250,2000,standard.timeoutMs);
    standard.clockLossMs=transferBoundedSetting(settings,@"ClockLossMs",128,2000,standard.clockLossMs);
    return standard;
}

// How far ahead of the DAC each batch is scheduled: the queue of slots-1
// batches, or the schedule lead when that asks for more. The transport waits
// until the DAC is this far before a batch; waiting longer than the lead
// allows would reschedule every batch and leave gaps in the sound.
static inline unsigned transferAheadMs(TransferSettings transfer) {
    const unsigned queue=(transfer.slots-1)*transfer.batchMs;
    return transfer.leadMs>queue ? transfer.leadMs : queue;
}
