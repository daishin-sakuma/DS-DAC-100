#pragma once
#include <stdint.h>

// Playback diagnostics shared by the HAL driver, the USB transport and the
// dsdac-diag tool. Each event carries three integers whose meaning is listed
// next to the type. docs/diagnostics.md explains how to read them.
//
// Keep the numbers stable: collected reports and logs refer to them.
enum {
    // Driver session and ring buffer (src/driver.mm)
    DSDACEventSessionStart = 1,    // a=input Hz, b=output Hz, c=ring limit frames
    DSDACEventSessionStop = 2,     // a=discarded frames, b=silence frames, c=recoveries
    DSDACEventUnderrun = 3,        // a=requested output frames, b=delivered, c=ring level before read
    DSDACEventRecovered = 4,       // a=output frames of silence while refilling, b=ring level, c=refill target
    DSDACEventOverrun = 5,         // a=dropped input frames, b=ring level, c=ring limit
    DSDACEventHALGap = 6,          // a=silent frames inserted, b=expected sample time, c=actual sample time
    DSDACEventHALOverlap = 7,      // a=repeated frames skipped, b=expected sample time, c=actual sample time
    DSDACEventHALResync = 8,       // a=sample time jump (frames), b=expected, c=actual
    DSDACEventFloorChanged = 9,    // a=new floor in microseconds, b=1 after underrun / 2 relaxed / 3 after a worker stall, c=refill target frames
    DSDACEventStreamRestart = 10,  // a=frames discarded at restart, b=attempt, c=0
    DSDACEventReconnect = 11,      // a=attempt, b=play() result, c=0
    DSDACEventInitialFill = 12,    // a=output frames of silence before audio, b=ring level, c=fill target
    DSDACEventAlign = 13,          // a=stale frames skipped to reach the target lag, b=lag before, c=target lag

    // Core Audio clients (src/driver.mm)
    DSDACEventClientAdd = 20,      // a=pid, b=client id, c=clients now
    DSDACEventClientRemove = 21,   // a=pid, b=client id, c=clients now
    DSDACEventIOStart = 22,        // a=client id, b=running clients before, c=pid
    DSDACEventIOStop = 23,         // a=client id, b=running clients after, c=pid
    DSDACEventRateChange = 24,     // a=old Hz, b=new Hz, c=0
    DSDACEventStartTimeout = 25,   // a=timeout ms, b=0, c=0: the DAC did not report a start; IO refused
    DSDACEventStopTimeout = 26,    // a=timeout ms, b=0, c=0: the USB worker did not return; set aside
    DSDACEventWorkerStuck = 27,    // a=0, b=0, c=0: a start refused while a stuck worker remains
    DSDACEventIOStartFailed = 28,  // a=client id, b=OSStatus, c=pid: the client is not running
    DSDACEventLatency = 29,        // a=reported latency frames, b=rate Hz, c=floor microseconds
    DSDACEventStartRetry = 30,     // a=attempt, b=play() result, c=0: the first start failed; trying again

    // USB transport (src/playback.m)
    DSDACEventTransportStart = 40, // a=rate Hz, b=batch ms, c=queue depth
    DSDACEventTransportStop = 41,  // a=1 normal / 0 failed / 2 timed out, b=sent frames, c=missed microframes
    DSDACEventTransportLate = 42,  // a=ms behind schedule, b=reschedules so far, c=0
    DSDACEventFrameError = 43,     // a=microframe, b=OUT status, c=IN status
    DSDACEventEnqueueError = 44,   // a=IOReturn, b=USB frame number, c=0
    DSDACEventTimeout = 45,        // a=timeout ms, b=0, c=0
    DSDACEventClockLost = 46,      // a=ms without feedback, b=0, c=0
    DSDACEventErrorsPersisted = 47,// a=ms of consecutive failed batches, b=failed batches, c=0
    DSDACEventRealtime = 48,       // a=kern_return_t of the real-time request, b=period us, c=computation us
    DSDACEventWorkerStall = 49,    // a=ms between transport iterations, b=batch ms, c=0
    DSDACEventControlError = 50,   // a=opcode, b=0, c=0
    DSDACEventCompletionLate = 51, // a=ms the slowest USB completion came after its batch played, b=batches waiting, c=0
    DSDACEventInputGap = 52,       // a=tenths of ms of digital silence in the audio received, b=dB before, c=dB after

    // Per-batch measurements, folded into the per-second statistics.
    DSDACStatLoopGap = 200,        // a=host ticks between transport iterations
    DSDACStatRender = 201,         // a=host ticks spent rendering one batch
};

// DSDACEventFloorChanged b: why the floor moved.
enum { DSDACFloorAfterUnderrun = 1, DSDACFloorRelaxed = 2, DSDACFloorAfterStall = 3 };
// DSDACEventTransportStop a: how the stream ended.
enum { DSDACTransportFailed = 0, DSDACTransportStopped = 1, DSDACTransportTimedOut = 2 };

static inline const char *DSDACEventName(unsigned type) {
    switch (type) {
    case DSDACEventSessionStart: return "session-start";
    case DSDACEventSessionStop: return "session-stop";
    case DSDACEventUnderrun: return "underrun";
    case DSDACEventRecovered: return "recovered";
    case DSDACEventOverrun: return "overrun";
    case DSDACEventHALGap: return "hal-gap";
    case DSDACEventHALOverlap: return "hal-overlap";
    case DSDACEventHALResync: return "hal-resync";
    case DSDACEventFloorChanged: return "floor-changed";
    case DSDACEventStreamRestart: return "stream-restart";
    case DSDACEventReconnect: return "reconnect";
    case DSDACEventInitialFill: return "initial-fill";
    case DSDACEventAlign: return "align";
    case DSDACEventClientAdd: return "client-add";
    case DSDACEventClientRemove: return "client-remove";
    case DSDACEventIOStart: return "io-start";
    case DSDACEventIOStop: return "io-stop";
    case DSDACEventRateChange: return "rate-change";
    case DSDACEventStartTimeout: return "start-timeout";
    case DSDACEventStopTimeout: return "stop-timeout";
    case DSDACEventWorkerStuck: return "worker-stuck";
    case DSDACEventIOStartFailed: return "io-start-failed";
    case DSDACEventLatency: return "latency";
    case DSDACEventStartRetry: return "start-retry";
    case DSDACEventTransportStart: return "transport-start";
    case DSDACEventTransportStop: return "transport-stop";
    case DSDACEventTransportLate: return "transport-late";
    case DSDACEventFrameError: return "frame-error";
    case DSDACEventEnqueueError: return "enqueue-error";
    case DSDACEventTimeout: return "timeout";
    case DSDACEventClockLost: return "clock-lost";
    case DSDACEventErrorsPersisted: return "errors-persisted";
    case DSDACEventRealtime: return "realtime";
    case DSDACEventWorkerStall: return "worker-stall";
    case DSDACEventControlError: return "control-error";
    case DSDACEventCompletionLate: return "completion-late";
    case DSDACEventInputGap: return "input-gap";
    default: return "unknown";
    }
}

// Events that indicate an audible fault or its likely cause.
static inline int DSDACEventIsFault(unsigned type) {
    switch (type) {
    case DSDACEventUnderrun: case DSDACEventOverrun: case DSDACEventHALGap:
    case DSDACEventHALOverlap: case DSDACEventHALResync: case DSDACEventStreamRestart:
    case DSDACEventReconnect: case DSDACEventTransportLate: case DSDACEventFrameError:
    case DSDACEventEnqueueError: case DSDACEventTimeout: case DSDACEventClockLost:
    case DSDACEventErrorsPersisted: case DSDACEventWorkerStall: case DSDACEventControlError:
    case DSDACEventStartTimeout: case DSDACEventStopTimeout: case DSDACEventWorkerStuck:
    case DSDACEventIOStartFailed: case DSDACEventInputGap:
        return 1;
    default:
        return 0;
    }
}
