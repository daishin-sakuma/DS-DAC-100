// dsdac-diag: read, watch and collect DS-DAC-100 playback diagnostics.
//
//   dsdac-diag [status]          current state, counters, recent faults
//   dsdac-diag watch             live events and one statistics line per second
//   dsdac-diag mark [text]       put a marker in the log when you hear a glitch
//   dsdac-diag collect [--minutes N] [--out DIR]
//                                write a report folder and ZIP for analysis
//
// docs/diagnostics.md describes every field.

#import <Foundation/Foundation.h>
#include <CoreAudio/CoreAudio.h>
#include <os/log.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include "driver-client.h"
#include "driver-settings.h"
#include "diagnostic-events.h"

// SDKs older than macOS 14 (Command Line Tools 14.x on Big Sur and Monterey)
// lack the process object constants. The values match AudioHardware.h; every
// use is guarded by @available(macOS 14.0, *).
#if __MAC_OS_X_VERSION_MAX_ALLOWED < 140000
enum {
    kAudioHardwarePropertyProcessObjectList = 'prs#',
    kAudioProcessPropertyPID = 'ppid',
    kAudioProcessPropertyBundleID = 'pbid',
    kAudioProcessPropertyIsRunningOutput = 'piro',
};
#endif

// What the status shows of what the driver keeps: the latest faults and seconds.
static const unsigned faultsShown=15, secondsShown=5;
// The summary: events within 3 s and seconds within 2 s of each fault, and the
// seconds with the least margin.
static const double faultEventWindow=3, faultSecondWindow=2;
static const unsigned tightestSecondsShown=10;
// The longest log window collect takes (--minutes): 30 days.
static const long maxLogMinutes=30*24*60;

// The detail ('dcdx', with events and history), or the counters of a driver
// older than 0.3.9.
static NSDictionary *diagnostics(void) {
    AudioObjectID object=DSDACDriverObject();
    id d=DSDACCopyDriverProperty(object,DSDACDiagnosticsDetailProperty) ?: DSDACCopyDriverProperty(object,DSDACDiagnosticsProperty);
    return [d isKindOfClass:[NSDictionary class]] ? d : nil;
}

static NSString *timeOfDay(double unix) {
    static NSDateFormatter *f;
    if (!f) { f=[NSDateFormatter new]; f.dateFormat=@"HH:mm:ss.SSS"; }
    return [f stringFromDate:[NSDate dateWithTimeIntervalSince1970:unix]];
}
static NSString *stamp(double unix) {
    static NSDateFormatter *f;
    if (!f) { f=[NSDateFormatter new]; f.dateFormat=@"yyyy-MM-dd HH:mm:ss.SSS"; }
    return [f stringFromDate:[NSDate dateWithTimeIntervalSince1970:unix]];
}

// One readable line per event, with the arguments named.
static NSString *describe(NSDictionary *e) {
    long long a=[e[@"A"] longLongValue], b=[e[@"B"] longLongValue], c=[e[@"C"] longLongValue];
    NSString *detail;
    switch ([e[@"Type"] unsignedIntValue]) {
    case DSDACEventSessionStart: detail=[NSString stringWithFormat:@"%lld Hz -> %lld Hz, ring %lld frames",a,b,c]; break;
    case DSDACEventSessionStop: detail=[NSString stringWithFormat:@"discarded %lld, silence %lld, recoveries %lld",a,b,c]; break;
    case DSDACEventUnderrun: detail=[NSString stringWithFormat:@"needed %lld frames, had %lld (ring %lld)",a,b,c]; break;
    case DSDACEventRecovered: detail=[NSString stringWithFormat:@"silent for %lld output frames, resumed at ring %lld (target %lld)",a,b,c]; break;
    case DSDACEventAlign: detail=[NSString stringWithFormat:@"skipped %lld stale frames, lag %lld -> target %lld",a,b,c]; break;
    case DSDACEventInitialFill: detail=[NSString stringWithFormat:@"%lld output frames before audio, ring %lld (target %lld)",a,b,c]; break;
    case DSDACEventOverrun: detail=[NSString stringWithFormat:@"dropped %lld frames, ring %lld of %lld",a,b,c]; break;
    case DSDACEventHALGap: detail=[NSString stringWithFormat:@"HAL skipped %lld frames (expected %lld, got %lld)",a,b,c]; break;
    case DSDACEventHALOverlap: detail=[NSString stringWithFormat:@"HAL repeated %lld frames (expected %lld, got %lld)",a,b,c]; break;
    case DSDACEventHALResync: detail=[NSString stringWithFormat:@"HAL timeline jumped %lld frames",a]; break;
    case DSDACEventFloorChanged: detail=[NSString stringWithFormat:@"floor %.1f ms (%@), refill %lld frames",a/1000.0,
        b==DSDACFloorAfterUnderrun ? @"after underrun" : b==DSDACFloorAfterStall ? @"after a USB worker stall" : @"relaxed",c]; break;
    case DSDACEventStreamRestart: detail=[NSString stringWithFormat:@"discarded %lld stale frames, reconnects %lld",a,b]; break;
    case DSDACEventReconnect: detail=[NSString stringWithFormat:@"attempt %lld, play() returned %lld",a,b]; break;
    case DSDACEventClientAdd: detail=[NSString stringWithFormat:@"pid %lld client %lld (%lld clients)",a,b,c]; break;
    case DSDACEventClientRemove: detail=[NSString stringWithFormat:@"pid %lld client %lld (%lld clients)",a,b,c]; break;
    case DSDACEventIOStart: detail=[NSString stringWithFormat:@"client %lld pid %lld, %lld already running",a,c,b]; break;
    case DSDACEventIOStop: detail=[NSString stringWithFormat:@"client %lld pid %lld, %lld still running",a,c,b]; break;
    case DSDACEventRateChange: detail=[NSString stringWithFormat:@"%lld Hz -> %lld Hz",a,b]; break;
    case DSDACEventStartTimeout: detail=[NSString stringWithFormat:@"the DAC did not start within %lld ms; IO refused",a]; break;
    case DSDACEventStopTimeout: detail=[NSString stringWithFormat:@"the USB worker did not return within %lld ms; set aside",a]; break;
    case DSDACEventWorkerStuck: detail=@"start refused: an earlier USB worker has not returned"; break;
    case DSDACEventIOStartFailed: detail=[NSString stringWithFormat:@"client %lld pid %lld could not start (OSStatus %lld)",a,c,b]; break;
    case DSDACEventLatency: detail=[NSString stringWithFormat:@"reported %lld frames at %lld Hz (%.1f ms), floor %.1f ms",a,b,
        b ? a*1000.0/b : 0.0,c/1000.0]; break;
    case DSDACEventStartRetry: detail=[NSString stringWithFormat:@"start attempt %lld failed (play() returned %lld); trying again",a,b]; break;
    case DSDACEventTransportStart: detail=[NSString stringWithFormat:@"%lld Hz, batch %lld ms, queue %lld",a,b,c]; break;
    case DSDACEventTransportStop: detail=[NSString stringWithFormat:@"%@, sent %lld frames, missed %lld microframes",
        a==DSDACTransportStopped ? @"stopped" : a==DSDACTransportTimedOut ? @"TIMED OUT" : @"FAILED",b,c]; break;
    case DSDACEventTransportLate: detail=[NSString stringWithFormat:@"%lld ms behind, rescheduled (total %lld)",a,b]; break;
    case DSDACEventFrameError: detail=[NSString stringWithFormat:@"microframe %lld OUT 0x%08llx IN 0x%08llx",a,b,c]; break;
    case DSDACEventEnqueueError: detail=[NSString stringWithFormat:@"IOReturn 0x%08llx at frame %lld",a,b]; break;
    case DSDACEventTimeout: detail=[NSString stringWithFormat:@"no completion within %lld ms",a]; break;
    case DSDACEventClockLost: detail=[NSString stringWithFormat:@"no DAC feedback for %lld ms",a]; break;
    case DSDACEventErrorsPersisted: detail=[NSString stringWithFormat:@"%lld ms of failing batches (%lld total)",a,b]; break;
    case DSDACEventRealtime: detail=[NSString stringWithFormat:@"%@ (period %lld us, computation %lld us)",a ? [NSString stringWithFormat:@"FAILED %lld",a] : @"granted",b,c]; break;
    case DSDACEventWorkerStall: detail=[NSString stringWithFormat:@"USB worker idle %lld ms (batch %lld ms)",a,b]; break;
    case DSDACEventInputGap: detail=[NSString stringWithFormat:@"the audio received went silent for %.1f ms (%lld dB before, %lld dB after); the app or the system mix sent the gap, played as received",a/10.0,b,c]; break;
    case DSDACEventCompletionLate: detail=[NSString stringWithFormat:@"USB completions %lld ms late (%lld batches waiting), sound unaffected",a,b]; break;
    case DSDACEventControlError: detail=[NSString stringWithFormat:@"opcode 0x%02llx",a]; break;
    default: detail=[NSString stringWithFormat:@"a=%lld b=%lld c=%lld",a,b,c]; break;
    }
    BOOL fault=DSDACEventIsFault([e[@"Type"] unsignedIntValue]);
    return [NSString stringWithFormat:@"%@ %@%-16@ %@",timeOfDay([e[@"Time"] doubleValue]),fault ? @"!" : @" ",e[@"Name"],detail];
}

static NSString *describeSecond(NSDictionary *s) {
    NSString *timeline=[s[@"TimelineValid"] boolValue] ?
        [NSString stringWithFormat:@"lag %6.2f–%6.2f ms  lead %6.2f ms  ",[s[@"MinLagMs"] doubleValue],[s[@"MaxLagMs"] doubleValue],
         [s[@"MinWriteLeadMs"] doubleValue]] : @"";
    return [NSString stringWithFormat:@"%@ %@level %6.2f–%6.2f ms  chunk %4@–%-5@ write-gap %6.2f ms  read-gap %6.2f  loop-gap %6.2f  render %.3f ms  floor %4.1f  clock %+7.1f ppm  faults %@",
            timeOfDay([s[@"Time"] doubleValue]),timeline,[s[@"MinLevelMs"] doubleValue],[s[@"MaxLevelMs"] doubleValue],
            s[@"MinWrite"],s[@"MaxWrite"],[s[@"MaxWriteGapMs"] doubleValue],[s[@"MaxReadGapMs"] doubleValue],
            [s[@"MaxLoopGapMs"] doubleValue],[s[@"MaxRenderMs"] doubleValue],[s[@"FloorMs"] doubleValue],
            [s[@"ClockPPM"] doubleValue],s[@"Faults"]];
}

// The last `count` records, oldest first.
static NSArray *latest(NSArray *records,unsigned count) {
    return [records subarrayWithRange:NSMakeRange(records.count>count ? records.count-count : 0,MIN(count,records.count))];
}

static NSArray *faultsIn(NSArray *events) {
    NSMutableArray *faults=[NSMutableArray array];
    for (NSDictionary *e in events) if (DSDACEventIsFault([e[@"Type"] unsignedIntValue])) [faults addObject:e];
    return faults;
}

static NSString *statusText(NSDictionary *d) {
    NSMutableString *t=[NSMutableString string];
    [t appendFormat:@"Driver %@ (diagnostics v%@), %@\n",d[@"DriverVersion"] ?: @"0.3.8 or older",d[@"DiagnosticsVersion"] ?: @"1",
        [d[@"Running"] boolValue] ? @"RUNNING" : @"idle"];
    [t appendFormat:@"Rates: input %@ Hz, output %@ Hz\n",d[@"InputRate"],d[@"OutputRate"]];
    if (d[@"FloorMs"])
        [t appendFormat:@"Ring: lag %.2f ms behind Core Audio, level %.2f ms, floor %.1f ms, refill target %.2f ms, largest HAL write %@ frames, limit %@ frames\nClock correction %+.1f ppm\n",
            [d[@"LagMs"] doubleValue],[d[@"LevelMs"] doubleValue],[d[@"FloorMs"] doubleValue],[d[@"RefillTargetMs"] doubleValue],d[@"MaxWriteFrames"],
            d[@"RingLimitFrames"],[d[@"ClockPPM"] doubleValue]];
    [t appendString:@"\nCounters since the stream started:\n"];
    NSArray *keys=@[@"BufferRecoveries",@"SilenceFrames",@"RefillFrames",@"DiscardedFrames",@"RestartDiscardedFrames",
                    @"HALGapFrames",@"HALOverlapFrames",@"HALResyncs",@"TransportLate",@"TransportErrors",@"WorkerStalls",
                    @"Reconnects",@"InputGaps",@"ClipCandidates",@"Peak",@"LostEvents"];
    for (NSString *k in keys) if (d[k]) [t appendFormat:@"  %-24s %@\n",k.UTF8String,d[k]];
    NSArray *clients=d[@"Clients"];
    if (clients.count) {
        [t appendString:@"\nCore Audio clients:\n"];
        for (NSDictionary *c in clients)
            [t appendFormat:@"  %@ pid %@ %@%@\n",c[@"ClientID"],c[@"PID"],c[@"Bundle"],[c[@"Running"] boolValue] ? @" (playing)" : @""];
    }
    NSArray *faults=faultsIn(d[@"Events"]);
    if (faults.count) {
        [t appendFormat:@"\nRecent faults (%lu kept):\n",(unsigned long)faults.count];
        for (NSDictionary *e in latest(faults,faultsShown)) [t appendFormat:@"  %@\n",describe(e)];
    }
    NSArray *history=d[@"History"];
    if (history.count) {
        [t appendString:@"\nLast seconds:\n"];
        for (NSDictionary *s in latest(history,secondsShown)) [t appendFormat:@"  %@\n",describeSecond(s)];
    }
    return t;
}

static int status(void) {
    NSDictionary *d=diagnostics();
    if (!d) { fputs("DS-DAC-100 driver not found. Is it installed and is the DAC connected?\n",stderr); return 1; }
    fputs(statusText(d).UTF8String,stdout);
    return 0;
}

// New records by their Index (driver 0.3.17 and later): events posted in the
// same instant share a Time, so comparing times would drop all but one.
static BOOL isNew(NSDictionary *record,uint64_t *lastIndex,double *lastTime) {
    if ([record[@"Index"] isKindOfClass:NSNumber.class]) {
        const uint64_t next=[record[@"Index"] unsignedLongLongValue]+1;   // 0 means none seen yet
        if (next<=*lastIndex) return NO;
        *lastIndex=next;
        return YES;
    }
    const double time=[record[@"Time"] doubleValue];
    if (time<=*lastTime) return NO;
    *lastTime=time;
    return YES;
}

// One past the highest Index in `records`; 0 when there is none or the driver
// does not number its records.
static uint64_t newestIndex(NSArray *records) {
    uint64_t newest=0;
    for (NSDictionary *r in records)
        if ([r[@"Index"] isKindOfClass:NSNumber.class]) newest=MAX(newest,[r[@"Index"] unsignedLongLongValue]+1);
    return newest ? newest : UINT64_MAX;
}

static int watch(void) {
    uint64_t eventIndex=0, secondIndex=0;
    double lastEvent=0, lastSecond=0;
    for (;;) @autoreleasepool {
        NSDictionary *d=diagnostics();
        if (!d) { fputs("waiting for the driver...\n",stderr); [NSThread sleepForTimeInterval:2]; continue; }
        // The driver restarted (Core Audio restarted, or a new version was
        // installed): its numbering began again below what was seen, so read
        // from the start of its records again.
        if (newestIndex(d[@"Events"])<eventIndex) eventIndex=0;
        if (newestIndex(d[@"History"])<secondIndex) secondIndex=0;
        for (NSDictionary *e in d[@"Events"]) {
            if (!isNew(e,&eventIndex,&lastEvent)) continue;
            printf("%s\n",describe(e).UTF8String);
        }
        for (NSDictionary *s in d[@"History"]) {
            if (!isNew(s,&secondIndex,&lastSecond)) continue;
            printf("  %s\n",describeSecond(s).UTF8String);
        }
        fflush(stdout);
        [NSThread sleepForTimeInterval:1];
    }
}

static int mark(NSString *text) {
    os_log_t log=os_log_create("local.dsdac100","marker");
    os_log(log,"DS-DAC marker: %{public}@",text.length ? text : @"glitch heard");
    printf("Marked %s: %s\n",stamp([NSDate date].timeIntervalSince1970).UTF8String,
           (text.length ? text : @"glitch heard").UTF8String);
    return 0;
}

// --- collect -------------------------------------------------------------

// The output of a program; `status` (when given) gets its exit status, -1
// when it could not be run or did not end by itself.
static NSString *runStatus(NSString *path,NSArray *args,NSTimeInterval timeout,int *status) {
    if (status) *status=-1;
    NSTask *task=[NSTask new];
    task.executableURL=[NSURL fileURLWithPath:path];
    task.arguments=args;
    NSPipe *pipe=[NSPipe pipe];
    task.standardOutput=pipe;
    task.standardError=pipe;
    NSMutableData *output=[NSMutableData data];
    NSFileHandle *handle=pipe.fileHandleForReading;
    handle.readabilityHandler=^(NSFileHandle *h) {
        NSData *chunk=h.availableData;
        // No data means the end of the output: without this the handler
        // would be called again and again until the process has gone.
        if (!chunk.length) { h.readabilityHandler=nil; return; }
        @synchronized (output) { [output appendData:chunk]; }
    };
    NSError *error=nil;
    if (![task launchAndReturnError:&error]) return [NSString stringWithFormat:@"(could not run %@: %@)\n",path,error];
    NSDate *deadline=[NSDate dateWithTimeIntervalSinceNow:timeout];
    while (task.running && deadline.timeIntervalSinceNow>0) [NSThread sleepForTimeInterval:.05];
    const BOOL late=task.running;
    if (late) {
        // Asked to end, then, two seconds later, ended.
        [task terminate];
        NSDate *grace=[NSDate dateWithTimeIntervalSinceNow:2];
        while (task.running && grace.timeIntervalSinceNow>0) [NSThread sleepForTimeInterval:.05];
        if (task.running) kill(task.processIdentifier,SIGKILL);
    }
    [task waitUntilExit];
    if (status && !late && task.terminationReason==NSTaskTerminationReasonExit) *status=task.terminationStatus;
    handle.readabilityHandler=nil;
    @synchronized (output) { [output appendData:[handle readDataToEndOfFile]]; }
    return [[NSString alloc] initWithData:output encoding:NSUTF8StringEncoding] ?: @"";
}
static NSString *run(NSString *path,NSArray *args,NSTimeInterval timeout) { return runStatus(path,args,timeout,NULL); }

static NSString *section(NSString *title,NSString *path,NSArray *args) {
    return [NSString stringWithFormat:@"### %@\n$ %@ %@\n%@\n",title,path.lastPathComponent,
            [args componentsJoinedByString:@" "],run(path,args,60)];
}

static id propertyValue(AudioObjectID object,AudioObjectPropertySelector selector,AudioObjectPropertyScope scope) {
    AudioObjectPropertyAddress address={selector,scope,kAudioObjectPropertyElementMain};
    if (!AudioObjectHasProperty(object,&address)) return nil;
    UInt32 size=0;
    if (AudioObjectGetPropertyDataSize(object,&address,0,NULL,&size)) return nil;
    switch (selector) {
    case kAudioObjectPropertyName: case kAudioDevicePropertyDeviceUID: case kAudioObjectPropertyManufacturer: {
        CFStringRef s=NULL; size=sizeof s;
        if (AudioObjectGetPropertyData(object,&address,0,NULL,&size,&s) || !s) return nil;
        return CFBridgingRelease(s);
    }
    case kAudioDevicePropertyNominalSampleRate: {
        Float64 v=0; size=sizeof v;
        return AudioObjectGetPropertyData(object,&address,0,NULL,&size,&v) ? nil : @(v);
    }
    default: {
        UInt32 v=0; size=sizeof v;
        return AudioObjectGetPropertyData(object,&address,0,NULL,&size,&v) ? nil : @(v);
    }
    }
}

static NSArray<NSNumber *> *objectList(AudioObjectID object,AudioObjectPropertySelector selector) {
    AudioObjectPropertyAddress address={selector,kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};
    UInt32 size=0;
    if (!AudioObjectHasProperty(object,&address) || AudioObjectGetPropertyDataSize(object,&address,0,NULL,&size)) return @[];
    NSMutableData *data=[NSMutableData dataWithLength:size];
    if (AudioObjectGetPropertyData(object,&address,0,NULL,&size,data.mutableBytes)) return @[];
    NSMutableArray *ids=[NSMutableArray array];
    const AudioObjectID *p=data.bytes;
    for (UInt32 i=0;i<size/sizeof(AudioObjectID);++i) [ids addObject:@(p[i])];
    return ids;
}

static NSDictionary *audioSystem(void) {
    NSMutableArray *devices=[NSMutableArray array];
    AudioObjectID defaultOutput=[propertyValue(kAudioObjectSystemObject,kAudioHardwarePropertyDefaultOutputDevice,kAudioObjectPropertyScopeGlobal) unsignedIntValue];
    AudioObjectID systemOutput=[propertyValue(kAudioObjectSystemObject,kAudioHardwarePropertyDefaultSystemOutputDevice,kAudioObjectPropertyScopeGlobal) unsignedIntValue];
    for (NSNumber *n in objectList(kAudioObjectSystemObject,kAudioHardwarePropertyDevices)) {
        AudioObjectID d=n.unsignedIntValue;
        NSMutableDictionary *e=[NSMutableDictionary dictionaryWithDictionary:@{@"ID":n}];
        e[@"Name"]=propertyValue(d,kAudioObjectPropertyName,kAudioObjectPropertyScopeGlobal);
        e[@"UID"]=propertyValue(d,kAudioDevicePropertyDeviceUID,kAudioObjectPropertyScopeGlobal);
        e[@"NominalRate"]=propertyValue(d,kAudioDevicePropertyNominalSampleRate,kAudioObjectPropertyScopeGlobal);
        e[@"BufferFrames"]=propertyValue(d,kAudioDevicePropertyBufferFrameSize,kAudioObjectPropertyScopeGlobal);
        e[@"OutputSafetyOffset"]=propertyValue(d,kAudioDevicePropertySafetyOffset,kAudioObjectPropertyScopeOutput);
        e[@"OutputLatency"]=propertyValue(d,kAudioDevicePropertyLatency,kAudioObjectPropertyScopeOutput);
        e[@"Transport"]=propertyValue(d,kAudioDevicePropertyTransportType,kAudioObjectPropertyScopeGlobal);
        e[@"Running"]=propertyValue(d,kAudioDevicePropertyDeviceIsRunningSomewhere,kAudioObjectPropertyScopeGlobal);
        e[@"Hogged"]=propertyValue(d,kAudioDevicePropertyHogMode,kAudioObjectPropertyScopeGlobal);
        e[@"DefaultOutput"]=@(d==defaultOutput);
        e[@"SystemOutput"]=@(d==systemOutput);
        [devices addObject:e];
    }
    NSMutableArray *processes=[NSMutableArray array];
    if (@available(macOS 14.0,*)) {
        for (NSNumber *n in objectList(kAudioObjectSystemObject,kAudioHardwarePropertyProcessObjectList)) {
            AudioObjectID p=n.unsignedIntValue;
            NSNumber *output=propertyValue(p,kAudioProcessPropertyIsRunningOutput,kAudioObjectPropertyScopeGlobal);
            NSNumber *pid=propertyValue(p,kAudioProcessPropertyPID,kAudioObjectPropertyScopeGlobal);
            AudioObjectPropertyAddress a={kAudioProcessPropertyBundleID,kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};
            CFStringRef bundle=NULL; UInt32 size=sizeof bundle;
            NSString *b=AudioObjectGetPropertyData(p,&a,0,NULL,&size,&bundle) || !bundle ? @"" : CFBridgingRelease(bundle);
            [processes addObject:@{@"PID":pid ?: @0,@"Bundle":b,@"RunningOutput":output ?: @0}];
        }
    }
    return @{@"Devices":devices,@"Processes":processes};
}

static NSData *json(id object) {
    if (![NSJSONSerialization isValidJSONObject:object]) return [[object description] dataUsingEncoding:NSUTF8StringEncoding];
    return [NSJSONSerialization dataWithJSONObject:object options:NSJSONWritingPrettyPrinted|NSJSONWritingSortedKeys error:NULL];
}

// Each fault, the seconds around it and the client activity next to it.
static NSString *summary(NSDictionary *d,NSDictionary *audio,unsigned minutes) {
    NSMutableString *t=[NSMutableString stringWithFormat:@"# DS-DAC-100 diagnostics %@\n\nLog window: last %u minutes.\n\n```\n%@```\n",
                        stamp([NSDate date].timeIntervalSince1970),minutes,d ? statusText(d) : @"Driver not found.\n"];
    if (!d) return t;
    NSArray *events=d[@"Events"], *history=d[@"History"];
    NSArray *faults=faultsIn(events);
    [t appendFormat:@"\n## Faults kept in the driver: %lu\n",(unsigned long)faults.count];
    for (NSDictionary *f in faults) {
        const double at=[f[@"Time"] doubleValue];
        [t appendFormat:@"\n### %@\n```\n",describe(f)];
        for (NSDictionary *e in events) {
            const double dt=[e[@"Time"] doubleValue]-at;
            if (fabs(dt)<=faultEventWindow && e!=f) [t appendFormat:@"%+7.3f s  %@\n",dt,describe(e)];
        }
        for (NSDictionary *s in history) {
            const double dt=[s[@"Time"] doubleValue]-at;
            if (dt>=-faultSecondWindow && dt<=faultSecondWindow) [t appendFormat:@"%+7.3f s  %@\n",dt,describeSecond(s)];
        }
        [t appendString:@"```\n"];
    }
    // The worst seconds by lowest ring level and by longest gaps.
    NSArray *byLevel=[history sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a,NSDictionary *b) {
        NSString *key=[a[@"TimelineValid"] boolValue] && [b[@"TimelineValid"] boolValue] ? @"MinLagMs" : @"MinLevelMs";
        return [a[key] compare:b[key]];
    }];
    NSMutableArray *valid=[NSMutableArray array];
    for (NSDictionary *s in byLevel) if ([s[@"MinLevelMs"] doubleValue]>=0) [valid addObject:s];
    [t appendString:@"\n## Seconds with the least ring margin\n```\n"];
    for (NSDictionary *s in [valid subarrayWithRange:NSMakeRange(0,MIN(tightestSecondsShown,valid.count))]) [t appendFormat:@"%@\n",describeSecond(s)];
    [t appendString:@"```\n"];
    double maxWriteGap=0, maxLoopGap=0, maxRender=0; unsigned maxChunk=0;
    for (NSDictionary *s in history) {
        maxWriteGap=fmax(maxWriteGap,[s[@"MaxWriteGapMs"] doubleValue]);
        maxLoopGap=fmax(maxLoopGap,[s[@"MaxLoopGapMs"] doubleValue]);
        maxRender=fmax(maxRender,[s[@"MaxRenderMs"] doubleValue]);
        maxChunk=MAX(maxChunk,[s[@"MaxWrite"] unsignedIntValue]);
    }
    [t appendFormat:@"\nOver %lu seconds of history: largest HAL write %u frames, longest gap between HAL writes %.2f ms, longest USB worker gap %.2f ms, slowest batch render %.3f ms.\n",
        (unsigned long)history.count,maxChunk,maxWriteGap,maxLoopGap,maxRender];
    [t appendString:@"\n## Output devices\n```\n"];
    for (NSDictionary *dev in audio[@"Devices"])
        [t appendFormat:@"%-32@ %@ Hz buffer %@ safety %@ latency %@%@%@%@\n",dev[@"Name"],dev[@"NominalRate"],dev[@"BufferFrames"],
            dev[@"OutputSafetyOffset"],dev[@"OutputLatency"],[dev[@"Running"] boolValue] ? @" running" : @"",
            [dev[@"DefaultOutput"] boolValue] ? @" [default]" : @"",[dev[@"SystemOutput"] boolValue] ? @" [alerts]" : @""];
    [t appendString:@"```\n\n## Processes using audio output\n```\n"];
    for (NSDictionary *p in audio[@"Processes"])
        if ([p[@"RunningOutput"] boolValue]) [t appendFormat:@"%@ %@\n",p[@"PID"],p[@"Bundle"]];
    [t appendString:@"```\n"];
    return t;
}

// The unified log of the last `last` (as `log show --last`): the driver and
// transport, Core Audio's errors, and what was on screen and sounding.
static void collectLogs(void (^text)(NSString *,NSString *),NSString *last) {
    NSString *log=@"/usr/bin/log";
    fputs("  driver and transport log...\n",stderr);
    text(@"log-dsdac.txt",run(log,@[@"show",@"--last",last,@"--info",@"--style",@"compact",@"--predicate",
        @"(subsystem == \"local.dsdac100\" OR sender == \"DSDAC\" OR eventMessage BEGINSWITH \"DS-DAC\") AND NOT eventMessage CONTAINS \"[aspl]\""],120));
    fputs("  Core Audio log...\n",stderr);
    text(@"log-coreaudio.txt",run(log,@[@"show",@"--last",last,@"--style",@"compact",@"--predicate",
        @"(process == \"coreaudiod\" OR process BEGINSWITH \"com.apple.audio.Core-Audio-Driver-Service\") AND (messageType == error OR messageType == fault OR eventMessage CONTAINS[c] \"overload\" OR eventMessage CONTAINS[c] \"glitch\" OR eventMessage CONTAINS[c] \"DSDAC\")"],120));
    fputs("  app switches and alert sounds...\n",stderr);
    text(@"log-context.txt",run(log,@[@"show",@"--last",last,@"--style",@"compact",@"--predicate",
        @"process == \"systemsoundserverd\" OR (process == \"WindowServer\" AND eventMessage CONTAINS \"overall window state\") OR (subsystem == \"com.apple.runningboard\" AND eventMessage CONTAINS \"FUSBProcessWindowState\")"],120));
}

static NSString *systemState(void) {
    NSMutableString *system=[NSMutableString string];
    [system appendString:section(@"macOS",@"/usr/bin/sw_vers",@[])];
    [system appendString:section(@"Kernel",@"/usr/bin/uname",@[@"-a"])];
    [system appendString:section(@"Hardware",@"/usr/sbin/sysctl",@[@"hw.model",@"hw.ncpu",@"hw.memsize",@"machdep.cpu.brand_string",@"kern.boottime"])];
    [system appendString:section(@"Uptime and load",@"/usr/bin/uptime",@[])];
    [system appendString:section(@"Thermal",@"/usr/bin/pmset",@[@"-g",@"therm"])];
    [system appendString:section(@"Power",@"/usr/bin/pmset",@[@"-g"])];
    [system appendString:section(@"Busiest processes",@"/usr/bin/top",@[@"-l",@"1",@"-n",@"15",@"-o",@"cpu",@"-stats",@"pid,command,cpu,threads,mem"])];
    // The programs by name (comm), without their arguments (command): a
    // command line can hold a password, a token or the name of a private
    // file, and this report is made to be passed on.
    [system appendString:section(@"Processes",@"/bin/ps",@[@"-axo",@"pid,pri,nice,%cpu,rss,etime,comm"])];
    return system;
}

static NSString *usbState(void) {
    NSMutableString *usb=[NSMutableString string];
    [usb appendString:section(@"DS-DAC-100 USB registry",@"/usr/sbin/ioreg",@[@"-p",@"IOUSB",@"-w0",@"-l",@"-r",@"-n",@"DS-DAC-10"])];
    [usb appendString:section(@"USB tree",@"/usr/sbin/ioreg",@[@"-p",@"IOUSB",@"-w0"])];
    return usb;
}

static NSString *installedDriver(void) {
    NSString *bundle=@"/Library/Audio/Plug-Ins/HAL/DSDAC.driver";
    NSMutableString *install=[NSMutableString string];
    [install appendString:section(@"Installed driver",@"/usr/bin/defaults",@[@"read",[bundle stringByAppendingPathComponent:@"Contents/Info"]])];
    [install appendString:section(@"Signature",@"/usr/bin/codesign",@[@"-dv",bundle])];
    [install appendString:section(@"Transfer settings in bundle",@"/bin/cat",@[[bundle stringByAppendingPathComponent:@"Contents/Resources/Transfer.plist"]])];
    return install;
}

// Collects a report into a folder of its own and a ZIP of it, and says so
// only when both are there and whole. What a report cannot do without (the
// folder, the driver's diagnostics, the audio system, the summary, the ZIP)
// ends the collection with a failure when it cannot be written; the rest
// (logs, system state) is listed as missing and the report is still made.
static int collect(unsigned minutes,NSString *outRoot) {
    NSFileManager *files=[NSFileManager defaultManager];
    // For the user alone, wherever --out points: the report describes this
    // Mac. Also what the programs started here create (the ZIP).
    umask(077);
    NSDateFormatter *f=[NSDateFormatter new];
    f.dateFormat=@"yyyyMMdd-HHmmss";
    NSString *stamp=[@"DS-DAC-diagnostics-" stringByAppendingString:[f stringFromDate:[NSDate date]]];
    NSString *root=outRoot ?: [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/DS-DAC-100"];
    NSError *error=nil;
    if (![files createDirectoryAtPath:root withIntermediateDirectories:YES attributes:nil error:&error]) {
        fprintf(stderr,"The folder for the report could not be made: %s\n  %s\nChoose another place with --out DIR.\n",
                root.UTF8String,error.localizedDescription.UTF8String);
        return 1;
    }
    // A folder no other collection has: two started in the same second get
    // two names (making a folder that exists fails, whoever made it).
    NSString *dir=nil;
    for (unsigned n=1;n<=100 && !dir;++n) {
        NSString *name=n==1 ? stamp : [NSString stringWithFormat:@"%@-%u",stamp,n];
        NSString *candidate=[root stringByAppendingPathComponent:name];
        if ([files fileExistsAtPath:candidate] || [files fileExistsAtPath:[candidate stringByAppendingPathExtension:@"zip"]]) continue;
        if ([files createDirectoryAtPath:candidate withIntermediateDirectories:NO
                              attributes:@{NSFilePosixPermissions:@0700} error:&error]) dir=candidate;
        else if (![files fileExistsAtPath:candidate]) break;   // not a name just taken: it cannot be written here
    }
    if (!dir) {
        fprintf(stderr,"The report's folder could not be made in %s\n  %s\nChoose another place with --out DIR.\n",
                root.UTF8String,error.localizedDescription.UTF8String);
        return 1;
    }
    // Tests: a file whose write fails.
    NSString *failing=NSProcessInfo.processInfo.environment[@"DSDAC_DIAG_FAIL_WRITE"];
    NSMutableArray<NSString *> *unwritten=[NSMutableArray array];
    void (^write)(NSString *,NSData *)=^(NSString *file,NSData *data) {
        NSError *failure=nil;
        if (data && ![file isEqual:failing] &&
            [data writeToFile:[dir stringByAppendingPathComponent:file] options:NSDataWritingAtomic error:&failure]) return;
        [unwritten addObject:file];
        fprintf(stderr,"  could not write %s%s%s\n",file.UTF8String,failure ? ": " : "",
                failure ? failure.localizedDescription.UTF8String : "");
    };
    void (^text)(NSString *,NSString *)=^(NSString *file,NSString *s) { write(file,[s dataUsingEncoding:NSUTF8StringEncoding]); };
    fprintf(stderr,"Collecting into %s\n",dir.UTF8String);

    AudioObjectID driver=DSDACDriverObject();
    NSDictionary *d=diagnostics();
    write(@"diagnostics.json",json(d ?: @{}));
    id settings=DSDACCopyDriverProperty(driver,DSDACSettingsProperty);
    if (settings) write(@"settings.json",json(settings));
    NSDictionary *audio=audioSystem();
    write(@"audio-system.json",json(audio));

    collectLogs(text,[NSString stringWithFormat:@"%um",minutes]);
    fputs("  system state...\n",stderr);
    text(@"system.txt",systemState());
    text(@"usb.txt",usbState());
    text(@"driver-install.txt",installedDriver());
    text(@"summary.md",summary(d,audio,minutes));

    NSArray<NSString *> *required=@[@"diagnostics.json",@"audio-system.json",@"summary.md"];
    for (NSString *file in required) {
        if (![unwritten containsObject:file]) continue;
        fprintf(stderr,"The report is not complete: %s could not be written. What was collected is in\n  %s\n"
                       "Check the free space and the folder's permissions, or choose another place with --out DIR.\n",
                file.UTF8String,dir.UTF8String);
        return 1;
    }
    if (unwritten.count) {
        // Part of the report: said here and in the report itself.
        NSString *list=[unwritten componentsJoinedByString:@"\n"];
        [[NSString stringWithFormat:@"These files could not be written and are missing from this report:\n%@\n",list]
            writeToFile:[dir stringByAppendingPathComponent:@"missing.txt"] atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        fprintf(stderr,"Missing from the report (it is made without them): %s\n",
                [unwritten componentsJoinedByString:@", "].UTF8String);
    }

    // The ZIP, checked before it is named: made, whole, with the files a
    // report needs, and readable by the user alone.
    NSString *zip=[dir stringByAppendingPathExtension:@"zip"];
    int made=-1, whole=-1, listed=-1;
    NSString *output=runStatus(@"/usr/bin/ditto",@[@"-c",@"-k",@"--keepParent",dir,zip],120,&made);
    NSString *problem=nil;
    if (made!=0 || ![files fileExistsAtPath:zip]) {
        problem=[NSString stringWithFormat:@"the ZIP could not be made (%d) %@",made,output];
    } else if (![files setAttributes:@{NSFilePosixPermissions:@0600} ofItemAtPath:zip error:&error] ||
               ([[files attributesOfItemAtPath:zip error:NULL][NSFilePosixPermissions] unsignedIntValue]&077)) {
        problem=@"the ZIP could not be made private to you";
        [files removeItemAtPath:zip error:NULL];
    } else {
        runStatus(@"/usr/bin/unzip",@[@"-tqq",zip],120,&whole);
        NSArray<NSString *> *names=[runStatus(@"/usr/bin/zipinfo",@[@"-1",zip],120,&listed) componentsSeparatedByString:@"\n"];
        if (whole!=0 || listed!=0) problem=@"the ZIP cannot be read back";
        for (NSString *file in required)
            if (!problem && ![names containsObject:[dir.lastPathComponent stringByAppendingPathComponent:file]])
                problem=[NSString stringWithFormat:@"the ZIP lacks %@",file];
        if (problem) [files removeItemAtPath:zip error:NULL];
    }
    if (problem) {
        fprintf(stderr,"The report's ZIP is not usable: %s\nThe report itself is in\n  %s\n"
                       "Check the free space, or choose another place with --out DIR.\n",problem.UTF8String,dir.UTF8String);
        return 1;
    }
    printf("%s\n%s\n",dir.UTF8String,zip.UTF8String);
    fputs("The report holds this Mac's model and settings, the names of its running programs,\n"
          "its audio and USB devices and the log lines of the driver and Core Audio.\n"
          "Look through it before you post it where others can read it.\n",stderr);
    return 0;
}

int main(int argc,const char *argv[]) {
    @autoreleasepool {
        NSString *command=argc>1 ? @(argv[1]) : @"status";
        if ([command isEqual:@"status"]) return status();
        if ([command isEqual:@"watch"]) return watch();
        if ([command isEqual:@"mark"]) {
            NSMutableArray *words=[NSMutableArray array];
            for (int i=2;i<argc;++i) [words addObject:@(argv[i])];
            return mark([words componentsJoinedByString:@" "]);
        }
        if ([command isEqual:@"collect"]) {
            // An option that is not known, has no value or is not a number of
            // minutes ends with the usage, not with a report of something else.
            unsigned minutes=30;
            NSString *out=nil;
            BOOL valid=YES;
            for (int i=2;i<argc && valid;i+=2) {
                const char *value=i+1<argc ? argv[i+1] : NULL;
                if (value && !strcmp(argv[i],"--minutes")) {
                    char *end=NULL;
                    const long count=strtol(value,&end,10);
                    valid=*value && !*end && count>=1 && count<=maxLogMinutes;
                    minutes=(unsigned)count;
                } else if (value && *value && !strcmp(argv[i],"--out")) out=@(value);
                else valid=NO;
            }
            if (valid) return collect(minutes,out);
        }
        fputs("usage: dsdac-diag [status | watch | mark [text] | collect [--minutes N] [--out DIR]]\n",stderr);
        return 2;
    }
}
