#pragma once
// The bridge to the USB transport (playback.m): the USB worker thread that
// runs one stream at a time, retries a first start the DAC refused, and
// reconnects after a USB failure. HAL calls StartIO and StopIO on its control
// thread, and coreaudiod answers nothing else meanwhile: every wait here is
// bounded, and a worker stuck in USB is set aside rather than waited for.
//
// Part of the driver's single translation unit (driver.mm): internal linkage.
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#include <CoreAudio/AudioServerPlugIn.h>
#include "driver-diagnostics.h"
#include "playback.h"
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <mutex>
#include <os/log.h>
#include <thread>

namespace {
// Whether the DAC is on the bus.
bool present() {
    NSDictionary *match=@{@"IOProviderClass":@"IOUSBHostDevice",@"idVendor":@((int)DSDACUSBVendorID),
                          @"idProduct":@((int)DSDACUSBProductID)};
    io_service_t s=IOServiceGetMatchingService(0,(__bridge_retained CFDictionaryRef)match);
    if (s) IOObjectRelease(s);
    return s!=0;
}

class StreamWorker {
public:
    // The owner's side of a stream, called on the USB worker.
    class Owner {
    public:
        // Runs the USB transport until the stream stops or fails; 0 when it
        // stopped normally. The transport renders from the ring meanwhile.
        virtual int play(unsigned rate,NSDictionary *settings)=0;
        // A reconnect begins: `attempt` counts from 1, after play() returned `result`.
        virtual void reconnecting(unsigned attempt,int result)=0;
    protected:
        ~Owner()=default;
    };
    // What one stream runs with (see StreamConfig).
    struct Stream {
        unsigned rate;
        NSDictionary *settings;   // nil: the bundle's transfer settings
        bool reconnect;
        unsigned retryMs;
        unsigned timeoutMs;       // the transport's completion timeout (TimeoutMs)
    };
    enum Stopped { NotRunning, Joined, SetAside };

    StreamWorker(Owner &owner,DiagnosticJournal &journal,bool (*isPresent)())
        : owner_(owner),journal_(journal),isPresent_(isPresent) {}

    // --- HAL's control thread.

    // A worker that never returned from USB keeps the device: refuse to start
    // (journaled) until it has. One that returned since is collected.
    bool refuseWhileStuck() {
        if (!stuck_.joinable()) return false;
        if (!done_.load()) {
            journal_.post(DSDACEventWorkerStuck,0,0,0);
            os_log_error(OS_LOG_DEFAULT,"DS-DAC start refused: the previous USB worker has not returned");
            return true;
        }
        stuck_.join();
        return false;
    }
    // Starts the worker and waits, a bounded time, for the DAC to report the
    // start.
    OSStatus start(const Stream &stream) {
        ready_=0;
        startFailed_=false;
        active_=true;
        done_=false;
        // A stopping transport waits up to TimeoutMs for the transfers in
        // flight before it returns: stop() waits that much longer than for
        // the standard timeout.
        stopWait_=stopTimeout_+std::chrono::milliseconds(stream.timeoutMs>standardTimeoutMs ? stream.timeoutMs-standardTimeoutMs : 0);
        thread_=std::thread([this,stream] { run(stream); });
        std::unique_lock lock(mutex_);
        if (!readyChanged_.wait_for(lock,startTimeout_,[this]{return ready_!=0;})) {
            // The DAC did not answer: give up the start and let the worker
            // wind down on its own. It is set aside at once: HAL sends no
            // StopIO after a failed start, so the next StartIO would
            // otherwise wait the whole stop timeout for it before being
            // refused. refuseWhileStuck() collects it once it has returned.
            active_=false;
            lock.unlock();
            readyChanged_.notify_all();
            stuck_=std::move(thread_);
            journal_.post(DSDACEventStartTimeout,milliseconds(startTimeout_),0,0);
            os_log_error(OS_LOG_DEFAULT,"DS-DAC start timed out after %lld ms",(long long)milliseconds(startTimeout_));
            return kAudioHardwareNotRunningError;
        }
        return ready_>0 ? kAudioHardwareNoError : kAudioHardwareNotRunningError;
    }
    // Stops the stream and waits a bounded time for USB to wind down. A
    // worker that does not return is set aside (still owned, joined at
    // unload) so HAL's control thread is never held by a stuck transfer.
    Stopped stop() {
        // The time allowed counts from here, whatever comes before the wait.
        // (The worker holds the lock for moments only: see awaitDevice.)
        const auto deadline=std::chrono::steady_clock::now()+stopWait_;
        {
            std::lock_guard guard(mutex_);
            active_=false;
        }
        readyChanged_.notify_all();
        if (!thread_.joinable()) return NotRunning;
        bool done;
        {
            std::unique_lock lock(mutex_);
            done=readyChanged_.wait_until(lock,deadline,[this]{return done_.load();});
        }
        if (!done) {
            stuck_=std::move(thread_);
            journal_.post(DSDACEventStopTimeout,milliseconds(stopWait_),0,0);
            os_log_error(OS_LOG_DEFAULT,"DS-DAC stop timed out after %lld ms; the USB worker is set aside",
                         (long long)milliseconds(stopWait_));
            return SetAside;
        }
        thread_.join();
        return Joined;
    }
    // Unload: a worker that never returned from USB is joined only here.
    void joinStuck() { if (stuck_.joinable()) stuck_.join(); }

    // A stream is running (or starting): HAL's IO thread writes the ring.
    const std::atomic<bool> &active() const { return active_; }

    // --- USB worker: the transport's callbacks.
    bool running() const { return active_; }
    // The DAC reported a start. The first one ends start()'s wait; one after
    // a reconnect calls `restarted`, under the worker's lock.
    template <class Restarted> void started(bool ok,Restarted restarted) {
        std::lock_guard guard(mutex_);
        if (ready_!=0) {
            if (ok) restarted();
            return;
        }
        // A failed first start is left to the worker, which may try again
        // (the DAC can still be held by a Core Audio process shutting down).
        if (!ok) { startFailed_=true; return; }
        ready_=1;
        readyChanged_.notify_one();
    }

    // --- Tests.
    void setTimeouts(std::chrono::milliseconds start,std::chrono::milliseconds stop) { startTimeout_=start; stopTimeout_=stop; }
    void setStartRetry(std::chrono::milliseconds window) { startRetry_=window; }

private:
    // A first start that fails is tried again every 250 ms for 3 s.
    static constexpr auto startRetryInterval=std::chrono::milliseconds(250);
    // The completion timeout the stop timeout allows for (TimeoutMs's default).
    static constexpr unsigned standardTimeoutMs=1000;

    static int64_t milliseconds(std::chrono::milliseconds duration) {
        return (int64_t)std::chrono::duration_cast<std::chrono::milliseconds>(duration).count();
    }

    void run(Stream stream) {
        unsigned attempt=0, startAttempt=0;
        const auto retryUntil=std::chrono::steady_clock::now()+startRetry_;
        for (;;) {
            const int result=owner_.play(stream.rate,stream.settings);
            if (retryStart(result,retryUntil)) {
                journal_.post(DSDACEventStartRetry,++startAttempt,result,0);
                std::unique_lock lock(mutex_);
                readyChanged_.wait_for(lock,startRetryInterval,[this]{return !active_;});
                if (!active_) break;
                continue;
            }
            if (!(result && active_ && stream.reconnect)) break;
            owner_.reconnecting(++attempt,result);
            {
                std::lock_guard guard(mutex_);
                if (ready_<=0) break;
            }
            awaitDevice(stream.retryMs);
            if (!active_) break;
        }
        {
            std::lock_guard guard(mutex_);
            active_=false;
            done_=true;
        }
        readyChanged_.notify_all();
    }
    // The first start failed (reported, or play() returned before it). Right
    // after Core Audio restarts, the old process can hold the USB device for
    // a few seconds, so it is tried again for a short while (true) before
    // the failure is reported to start().
    bool retryStart(int result,std::chrono::steady_clock::time_point until) {
        std::lock_guard guard(mutex_);
        if (!(startFailed_ || (ready_==0 && result))) return false;
        startFailed_=false;
        if (active_ && std::chrono::steady_clock::now()<until) return true;
        ready_=-1;
        readyChanged_.notify_all();
        return false;
    }
    // After a USB failure: until the DAC is back on the bus, checking every
    // `retryMs`, or the stream stops. The check is a synchronous search in
    // IOKit, which can take long: it runs without the lock, so stop() (which
    // takes the lock before its bounded wait) is never held up by it. A
    // stream stopped meanwhile is seen by run(), which starts nothing then,
    // also when the search found the DAC.
    void awaitDevice(unsigned retryMs) {
        for (;;) {
            {
                std::unique_lock lock(mutex_);
                readyChanged_.wait_for(lock,std::chrono::milliseconds(retryMs),[this]{return !active_;});
                if (!active_) return;
            }
            bool found;
            @autoreleasepool { found=isPresent_(); }
            if (found || !active_) return;
        }
    }

    Owner &owner_;
    DiagnosticJournal &journal_;
    bool (*isPresent_)();
    std::thread thread_, stuck_;
    std::mutex mutex_;
    std::condition_variable readyChanged_;
    int ready_=0;                // guarded by mutex_: 1 started, -1 failed, 0 not yet
    bool startFailed_=false;     // guarded by mutex_
    std::atomic<bool> active_{false}, done_{true};
    // Start covers a firmware boot if the presence monitor has not done it.
    std::chrono::milliseconds startTimeout_{15000}, stopTimeout_{2000}, startRetry_{3000};
    // HAL's control thread: the stop timeout of the stream started last.
    std::chrono::milliseconds stopWait_{2000};
};
}
