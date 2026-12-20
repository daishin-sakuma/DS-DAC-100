#pragma once
// What a stream plays with, read from the driver settings when it starts
// (OnStartIO, HAL's control thread). Without settings (no storage), the
// defaults: bypass, the input rate, the whole ring, reconnect after 250 ms.
//
// Part of the driver's single translation unit (driver.mm): like the rest of
// the driver it has internal linkage, so nothing here is exported.
#import <Foundation/Foundation.h>
#include "driver-dsp.h"
extern "C" {
#include "pcm-dsp.h"
}
#include <algorithm>

namespace {
// The PCM rates the device offers Core Audio, lowest first.
constexpr unsigned deviceSampleRates[]={44100,48000,88200,96000,176400,192000};
// Ring size in stereo frames; RingFrames may lower the part in use.
constexpr unsigned ringCapacity=65536;
constexpr unsigned ringMinimumFrames=1024;
// Reconnect delay without settings (RetryMs).
constexpr unsigned defaultRetryMs=250;

// RatePolicy: the DAC rate for a Core Audio rate.
enum : int { RateFollowsInput=0, RateFixed=1, RateHighestMultiple=2, RateHighest=3 };

static double settingNumber(NSDictionary *settings,NSString *key) { return [settings[key] doubleValue]; }

static DriverDSPSettings signalSettings(NSDictionary *settings) {
    DriverDSPSettings p{};
    p.bypass=!settings || [settings[@"Bypass"] isEqual:@1];
    p.inputGain=settingNumber(settings,@"InputGain");
    p.outputGain=settingNumber(settings,@"OutputGain");
    p.leftGain=settingNumber(settings,@"LeftGain");
    p.rightGain=settingNumber(settings,@"RightGain");
    p.matrix[0]=settingNumber(settings,@"MatrixLL"); p.matrix[1]=settingNumber(settings,@"MatrixLR");
    p.matrix[2]=settingNumber(settings,@"MatrixRL"); p.matrix[3]=settingNumber(settings,@"MatrixRR");
    p.leftDelayMs=settingNumber(settings,@"LeftDelay");
    p.rightDelayMs=settingNumber(settings,@"RightDelay");
    p.crossfeed=settingNumber(settings,@"Crossfeed")/100;
    p.crossfeedHz=settingNumber(settings,@"CrossfeedHz");
    p.deemphasis=settingNumber(settings,@"Deemphasis")!=0;
    p.dcHz=settingNumber(settings,@"DCFilter");
    p.limiterDB=settingNumber(settings,@"LimiterCeiling");
    p.limiter=settingNumber(settings,@"Limiter")!=0;
    p.bits=(unsigned)settingNumber(settings,@"Bits");
    p.quantization=(unsigned)settingNumber(settings,@"Quantization");
    p.truePeak=settingNumber(settings,@"MeasureTruePeak")!=0;
    p.silence=settingNumber(settings,@"Silence")!=0;
    p.swap=settingNumber(settings,@"Swap")!=0;
    p.mono=settingNumber(settings,@"Mono")!=0;
    p.invertLeft=settingNumber(settings,@"InvertL")!=0;
    p.invertRight=settingNumber(settings,@"InvertR")!=0;
    for (unsigned i=0;i<DSDACFilterCount;++i) {
        p.filterType[i]=(unsigned)settingNumber(settings,[NSString stringWithFormat:@"EQ%uType",i+1]);
        p.filterChannel[i]=(unsigned)settingNumber(settings,[NSString stringWithFormat:@"EQ%uChannel",i+1]);
        p.filterHz[i]=settingNumber(settings,[NSString stringWithFormat:@"EQ%uHz",i+1]);
        p.filterGain[i]=settingNumber(settings,[NSString stringWithFormat:@"EQ%uGain",i+1]);
        p.filterQ[i]=settingNumber(settings,[NSString stringWithFormat:@"EQ%uQ",i+1]);
    }
    NSArray *firKeys=@[@"FIRLeft",@"FIRRight",@"FIRRightToLeft",@"FIRLeftToRight"];
    for (unsigned c=0;settings && c<firKeys.count;++c) {
        NSScanner *scanner=[NSScanner scannerWithString:settings[firKeys[c]] ?: @""];
        scanner.charactersToBeSkipped=[NSCharacterSet characterSetWithCharactersInString:@" ,;\n\r\t"];
        double value;
        while (p.firCount[c]<DSDACFIRCapacity && [scanner scanDouble:&value])
            p.fir[c][p.firCount[c]++]=value;
    }
    return p;
}

struct StreamConfig {
    unsigned inputRate=0, outputRate=0;   // Core Audio's rate, the DAC's
    int ratePolicy=RateFollowsInput;
    unsigned ringLimit=ringCapacity;      // frames of the ring in use
    unsigned prefillMs=0;                 // the lowest refill (PrefillMs)
    unsigned prefillFrames=0;             // the same in input frames
    bool reconnect=true;                  // reconnect after a USB failure
    unsigned retryMs=defaultRetryMs;      // between presence checks then
    PCMProfile resampler{};               // used when the rates differ
};

static StreamConfig streamConfig(NSDictionary *settings,unsigned inputRate) {
    StreamConfig c;
    c.inputRate=inputRate;
    unsigned rate=inputRate;
    c.ratePolicy=(int)settingNumber(settings,@"RatePolicy");
    if (c.ratePolicy==RateFixed) rate=(unsigned)settingNumber(settings,@"OutputRate");
    if (c.ratePolicy==RateHighestMultiple) for (unsigned candidate:deviceSampleRates)
        if (candidate>=inputRate && candidate%inputRate==0) rate=candidate;
    if (c.ratePolicy==RateHighest) rate=192000;
    c.outputRate=rate;
    c.ringLimit=settings ? std::clamp((unsigned)settingNumber(settings,@"RingFrames"),ringMinimumFrames,ringCapacity) : ringCapacity;
    // PrefillMs is now a lower bound on every refill. The floor adapts to the
    // chunk sizes and stalls actually seen on this Mac.
    c.prefillMs=(unsigned)settingNumber(settings,@"PrefillMs");
    c.prefillFrames=inputRate*c.prefillMs/1000;
    c.reconnect=!settings || settingNumber(settings,@"Reconnect")!=0;
    c.retryMs=settings ? (unsigned)settingNumber(settings,@"RetryMs") : defaultRetryMs;
    if (rate!=inputRate) {
        c.resampler.bandwidth=settingNumber(settings,@"SRCBandwidth");
        c.resampler.attenuation=settingNumber(settings,@"SRCAttenuation");
        c.resampler.taps=(unsigned)settingNumber(settings,@"SRCTaps");
        c.resampler.phase=(unsigned)settingNumber(settings,@"SRCPhase");
    }
    return c;
}
}
