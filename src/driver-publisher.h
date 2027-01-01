#pragma once
// Diagnostics off the real-time threads. The HAL IO thread and the USB
// worker post records to the journal and fold numbers into the per-second
// window (driver-diagnostics.h); the publisher thread drains both once a
// second (and on demand), writes log lines, and keeps the recent events and
// per-second history for the diagnostics property ('dcdx', dsdac-diag). It
// also keeps the Core Audio clients. Logging, allocation and locks are fine
// here, never on the real-time threads.
//
// Part of the driver's single translation unit (driver.mm): internal linkage.
#import <Foundation/Foundation.h>
#include "driver-diagnostics.h"
#include <aspl/Client.hpp>
#include <atomic>
#include <condition_variable>
#include <deque>
#include <map>
#include <mach/mach_time.h>
#include <mutex>
#include <os/log.h>
#include <set>
#include <thread>
#include <vector>

namespace {
static os_log_t diagnosticsLog() {
    static os_log_t log=os_log_create("local.dsdac100","playback");
    return log;
}
static double hostTicksPerSecond() {
    static double ticks=[] {
        mach_timebase_info_data_t timebase{};
        mach_timebase_info(&timebase);
        return 1e9*timebase.denom/timebase.numer;
    }();
    return ticks;
}
static double hostToUnix(uint64_t host) {
    // The difference as integers: host ticks as doubles lose their last
    // bits once a Mac has been up for months.
    const uint64_t now=mach_absolute_time();
    const double offset=(now>=host ? double(now-host) : -double(host-now))/hostTicksPerSecond();
    return [NSDate date].timeIntervalSince1970-offset;
}
static double ticksToMs(uint64_t ticks) { return ticks*1000.0/hostTicksPerSecond(); }

class DiagnosticsPublisher {
public:
    // The running stream, read as each second is published.
    struct Source {
        const std::atomic<bool> &streaming;
        const std::atomic<unsigned> &inputRate;
        const std::atomic<int64_t> &floorMicros;
        const std::atomic<double> &clockRate;
        const std::atomic<uint64_t> &recoveries;
    };
    DiagnosticsPublisher(DiagnosticJournal &journal,DiagnosticWindow &window,Source source)
        : journal_(journal),window_(window),source_(source) {}
    DiagnosticsPublisher(const DiagnosticsPublisher &)=delete;
    DiagnosticsPublisher &operator=(const DiagnosticsPublisher &)=delete;
    ~DiagnosticsPublisher() { stop(); }

    // The publisher thread: once a second.
    void start() {
        thread_=std::thread([this] {
            std::unique_lock lock(threadMutex_);
            while (!stop_) {
                wake_.wait_for(lock,publishInterval);
                lock.unlock();
                @autoreleasepool { publish(); }
                lock.lock();
            }
        });
    }
    void stop() {
        {
            std::lock_guard guard(threadMutex_);
            stop_=true;
        }
        wake_.notify_all();
        if (thread_.joinable()) thread_.join();
    }

    // Any thread, as often as asked (a 'dcdx' read): turn the journal's new
    // records into log lines and keep them for dsdac-diag. Each record is
    // taken once.
    void drain() {
        std::lock_guard publishing(publishMutex_);
        keep(freshEvents(),nil);
    }
    // The publisher thread, once a second, and the end of a stream: the
    // journal as above, and the window's measurements as one record of the
    // per-second history. Not on a diagnostics read: every call ends the
    // window, so a reader polling 'dcdx' would cut the seconds short, push
    // the 15 minutes of history out sooner and add to the log.
    void publish() {
        std::lock_guard publishing(publishMutex_);
        NSArray *entries=freshEvents();
        const auto w=window_.take();
        const double now=[NSDate date].timeIntervalSince1970;
        const double elapsed=lastPublish_ ? now-lastPublish_ : 1;
        lastPublish_=now;
        NSDictionary *second=nil;
        if (source_.streaming || w.writes || w.reads) {
            const double in=std::max(1u,source_.inputRate.load());
            second=secondRecord(w,in,now,elapsed);
            // One line every ten seconds, and every second that had a fault.
            if (w.faults || ++quietSeconds_>=quietLogSeconds) {
                quietSeconds_=0;
                logSecond(w,in);
            }
        }
        keep(entries,second);
    }
    // Read by the diagnostics property on HAL's threads without the publish lock.
    uint64_t lostEvents() const { return lostEvents_.load(); }

    // The settings of the stream that runs (or ran last).
    void setSessionSettings(NSDictionary *settings) {
        std::lock_guard guard(historyMutex_);
        sessionSettings_=settings;
    }
    // Adds Settings, and with `detail` the events, history and clients.
    void addRecords(NSMutableDictionary *d,bool detail) {
        std::lock_guard guard(historyMutex_);
        d[@"Settings"]=sessionSettings_ ?: @{};
        if (!detail) return;
        NSMutableArray *events=[NSMutableArray array];
        for (const auto &e:events_) [events addObject:e];
        NSMutableArray *history=[NSMutableArray array];
        for (const auto &h:history_) [history addObject:h];
        NSMutableArray *clients=[NSMutableArray array];
        for (const auto &[id,client]:clients_)
            [clients addObject:@{@"ClientID":@(id),@"PID":@(client.pid),@"Bundle":client.bundle ?: @"",
                                  @"Running":@(ioClients_.count(id)!=0)}];
        d[@"Events"]=events;
        d[@"History"]=history;
        d[@"Clients"]=clients;
    }

    // Core Audio clients. HAL's control threads, never the IO thread.
    void clientAdded(const aspl::ClientInfo &info) {
        NSString *bundle=@(info.BundleID.c_str());
        size_t count;
        {
            std::lock_guard guard(historyMutex_);
            clients_[info.ClientID]={info.ProcessID,bundle};
            count=clients_.size();
        }
        journal_.post(DSDACEventClientAdd,info.ProcessID,info.ClientID,count);
        os_log(diagnosticsLog(),"DS-DAC client add id=%u pid=%d bundle=%{public}@",info.ClientID,info.ProcessID,bundle);
    }
    void clientRemoved(const aspl::Client &client) {
        size_t count;
        {
            std::lock_guard guard(historyMutex_);
            clients_.erase(client.GetClientID());
            ioClients_.erase(client.GetClientID());
            count=clients_.size();
        }
        journal_.post(DSDACEventClientRemove,client.GetProcessID(),client.GetClientID(),count);
        os_log(diagnosticsLog(),"DS-DAC client remove id=%u pid=%d bundle=%{public}s",client.GetClientID(),
               client.GetProcessID(),client.GetBundleID().c_str());
    }
    // A client's IO started or stopped.
    void ioChanged(UInt32 client,bool start) {
        @autoreleasepool {
        pid_t pid=0;
        size_t running;
        NSString *bundle=@"";
        {
            std::lock_guard guard(historyMutex_);
            if (clients_.count(client)) { pid=clients_[client].pid; bundle=clients_[client].bundle ?: @""; }
            running=ioClients_.size();
            if (start) ioClients_.insert(client); else ioClients_.erase(client);
            if (!start) running=ioClients_.size();
        }
        journal_.post(start ? DSDACEventIOStart : DSDACEventIOStop,client,running,pid);
        os_log(diagnosticsLog(),"DS-DAC io %{public}s id=%u pid=%d bundle=%{public}@ running=%zu",
               start ? "start" : "stop",client,pid,bundle,running);
        }
    }
    void ioStartFailed(UInt32 client,OSStatus status) {
        pid_t pid=0;
        {
            std::lock_guard guard(historyMutex_);
            if (clients_.count(client)) pid=clients_[client].pid;
        }
        journal_.post(DSDACEventIOStartFailed,client,status,pid);
        os_log(diagnosticsLog(),"DS-DAC io start failed id=%u pid=%d status=%d",client,pid,(int)status);
    }

private:
    static constexpr auto publishInterval=std::chrono::seconds(1);
    // Kept for the diagnostics property: the last 1,000 events, 15 minutes
    // of seconds.
    static constexpr size_t eventsKept=1000, secondsKept=900;
    // Seconds without a fault between two statistics lines in the log.
    static constexpr unsigned quietLogSeconds=10;

    // With publishMutex_ held: the journal's records since the last call,
    // logged and as dictionaries.
    NSArray *freshEvents() {
        std::vector<DiagnosticRecord> fresh;
        uint64_t lost=0;
        journalCursor_=journal_.drain(journalCursor_,lost,[&](const DiagnosticRecord &r) { fresh.push_back(r); });
        lostEvents_+=lost;
        if (lost) os_log_error(diagnosticsLog(),"DS-DAC diagnostics lost %llu events",(unsigned long long)lost);
        NSMutableArray *entries=[NSMutableArray array];
        for (const auto &r:fresh) [entries addObject:eventRecord(r)];
        return entries;
    }
    // Adds events, and a second of history if there is one, to what is kept.
    void keep(NSArray *entries,NSDictionary *second) {
        std::lock_guard guard(historyMutex_);
        for (NSDictionary *e in entries) {
            events_.push_back(e);
            if (events_.size()>eventsKept) events_.pop_front();
        }
        if (second) {
            history_.push_back(second);
            if (history_.size()>secondsKept) history_.pop_front();
        }
    }
    NSDictionary *eventRecord(const DiagnosticRecord &r) {
        const double t=hostToUnix(r.host);
        const char *name=DSDACEventName(r.type);
        if (DSDACEventIsFault(r.type))
            os_log_error(diagnosticsLog(),"DS-DAC event %{public}s a=%lld b=%lld c=%lld",name,r.a,r.b,r.c);
        else
            os_log(diagnosticsLog(),"DS-DAC event %{public}s a=%lld b=%lld c=%lld",name,r.a,r.b,r.c);
        // Index: the journal's sequence number. Times of events posted
        // together can be equal; readers tell records apart by Index.
        return @{@"Index":@(r.index),@"Time":@(t),@"Type":@(r.type),@"Name":@(name),
                 @"A":@(r.a),@"B":@(r.b),@"C":@(r.c)};
    }
    double clockPPM() const { return (source_.clockRate.load(std::memory_order_relaxed)-1)*1e6; }
    // `in`: the input rate, to give frames in milliseconds.
    NSDictionary *secondRecord(const DiagnosticWindow::Snapshot &w,double in,double now,double elapsed) {
        auto ms=[&](int64_t frames) { return frames*1000.0/in; };
        return @{@"Index":@(++historyIndex_),@"Time":@(now),@"Seconds":@(elapsed),@"Writes":@(w.writes),@"WriteFrames":@(w.writeFrames),
            @"MaxWrite":@(w.maxWrite),@"MinWrite":@(w.writes ? w.minWrite : 0),
            @"MaxWriteGapMs":@(ticksToMs(w.maxWriteGap)),@"MaxLevelMs":@(ms(w.maxLevel)),
            @"Reads":@(w.reads),@"ReadFrames":@(w.readFrames),
            @"MinLevelMs":@(w.minLevel==std::numeric_limits<int64_t>::max() ? -1 : ms(w.minLevel)),
            @"MaxReadGapMs":@(ticksToMs(w.maxReadGap)),@"MaxLoopGapMs":@(ticksToMs(w.maxLoopGap)),
            @"MaxRenderMs":@(ticksToMs(w.maxRender)),@"Faults":@(w.faults),
            @"FloorMs":@(source_.floorMicros.load()/1000.0),@"ClockPPM":@(clockPPM()),
            @"Recoveries":@(source_.recoveries.load()),
            @"MinLagMs":@(w.minLag==std::numeric_limits<int64_t>::max() ? -1 : ms(w.minLag)),
            @"MaxLagMs":@(w.maxLag==std::numeric_limits<int64_t>::min() ? -1 : ms(w.maxLag)),
            @"MinWriteLeadMs":@(w.minLead==std::numeric_limits<int64_t>::max() ? 0 : ms(w.minLead)),
            @"TimelineValid":@(w.minLead!=std::numeric_limits<int64_t>::max())};
    }
    void logSecond(const DiagnosticWindow::Snapshot &w,double in) {
        auto ms=[&](int64_t frames) { return frames*1000.0/in; };
        os_log(diagnosticsLog(),"DS-DAC stats lag=%.2f-%.2f ms lead=%.2f ms writes=%u frames=%u chunk=%u-%u write-gap=%.2f ms level=%.2f-%.2f ms read-gap=%.2f ms loop-gap=%.2f ms render=%.3f ms faults=%u floor=%.1f ms clock=%.1f ppm recoveries=%llu",
               w.minLag==std::numeric_limits<int64_t>::max() ? -1 : ms(w.minLag),
               w.maxLag==std::numeric_limits<int64_t>::min() ? -1 : ms(w.maxLag),
               w.minLead==std::numeric_limits<int64_t>::max() ? 0 : ms(w.minLead),
               w.writes,w.writeFrames,w.writes ? w.minWrite : 0,w.maxWrite,ticksToMs(w.maxWriteGap),
               w.minLevel==std::numeric_limits<int64_t>::max() ? -1 : ms(w.minLevel),ms(w.maxLevel),
               ticksToMs(w.maxReadGap),ticksToMs(w.maxLoopGap),ticksToMs(w.maxRender),w.faults,
               source_.floorMicros.load()/1000.0,clockPPM(),(unsigned long long)source_.recoveries.load());
    }

    struct ClientRecord { pid_t pid=0; NSString *bundle=nil; };

    DiagnosticJournal &journal_;
    DiagnosticWindow &window_;
    Source source_;
    std::mutex publishMutex_;   // one publish at a time
    uint64_t journalCursor_=0, historyIndex_=0;
    std::atomic<uint64_t> lostEvents_{0};
    unsigned quietSeconds_=0;
    double lastPublish_=0;
    std::mutex historyMutex_;   // guards the records and clients below
    std::deque<NSDictionary *> events_, history_;
    std::map<UInt32,ClientRecord> clients_;
    std::set<UInt32> ioClients_;
    NSDictionary *sessionSettings_=nil;
    std::mutex threadMutex_;
    std::condition_variable wake_;
    std::thread thread_;
    bool stop_=false;
};
}
