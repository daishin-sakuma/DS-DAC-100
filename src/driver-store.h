#pragma once
// The driver's settings and the values it learns (the host/DAC clock drift
// and the ring floor), kept in Core Audio's settings storage.
//
// Storage lives in Core Audio and is reached over XPC with a reply. HAL's
// calls into this driver (StartIO, StopIO, property access) must never wait
// for it: going to sleep, Core Audio waits for StopIO and answers nothing
// else, so a storage write from StopIO deadlocked both, and all audio on the
// Mac stopped until coreaudiod was restarted. The values are kept here; the
// presence monitor thread reads them once (load), and writes go out in order
// on a serial queue of their own.
//
// Part of the driver's single translation unit (driver.mm): internal linkage.
#import <Foundation/Foundation.h>
#include "driver-settings.h"
#include <aspl/Storage.hpp>
#include <atomic>
#include <cmath>
#include <memory>
#include <mutex>
#include <os/log.h>

namespace {
// Keys in Core Audio's settings storage. Never rename them: they hold what
// earlier versions saved.
constexpr const char *settingsStorageKey="PlaybackSettingsV1";
constexpr const char *floorStorageKey="RingFloorV1";
constexpr const char *driftStorageKey="ClockDriftV1";

class SettingsStore {
public:
    // The values a stream starts from; NAN when none is stored.
    struct Learned { double floor=NAN, drift=NAN; };
    // What became of the settings in storage ('dcdg'). Every set of settings
    // taken (setSettings, and the load that merges early changes) has a
    // generation, counted from 1. They are written in that order, so the
    // storage holds the settings of generation `generation` once `saved`
    // has reached it; `failed` reaching it first means that write failed
    // (the settings are in use but gone after a restart of Core Audio, until
    // they are set again). Before the load nothing is written: `loaded`.
    // `failures` counts every failed write, the learned values' included.
    struct SaveState { uint64_t generation=0, saved=0, failed=0, failures=0; bool loaded=false; };

    // createDriver, before Core Audio calls in.
    void configure(std::shared_ptr<aspl::Storage> storage,NSBundle *bundle) {
        storage_=std::move(storage);
        schema_=DSDACSettingsSchema(bundle);
        NSURL *base=[bundle URLForResource:@"Transfer" withExtension:@"plist"];
        initial_=base ? [NSDictionary dictionaryWithContentsOfURL:base] : @{};
    }
    // Without storage (the tests' plain driver) there are no settings: the
    // stream then runs on the defaults.
    bool available() const { return storage_!=nullptr; }
    // The bundle's Transfer.plist (empty when it has none).
    NSDictionary *bundleTransfer() const { return initial_; }

    // Presence monitor thread, once.
    void load() {
        NSDictionary *settings=nil;
        double floor=NAN, drift=NAN;
        if (storage_) {
            auto [saved,ok]=storage_->ReadCustom(settingsStorageKey);
            if (ok && saved) settings=DSDACSanitizeSettings(CFBridgingRelease(saved),schema_);
            auto [savedFloor,floorOk]=storage_->ReadFloat(floorStorageKey);
            if (floorOk && std::isfinite(savedFloor)) floor=savedFloor;
            auto [savedDrift,driftOk]=storage_->ReadFloat(driftStorageKey);
            if (driftOk && std::isfinite(savedDrift)) drift=savedDrift;
        }
        {
            // Settings the panel applied before this load finished were made
            // from the defaults, not from what was stored: only the items it
            // changed count, laid over the stored settings, and the result is
            // saved now (setSettings did not save them). Learned values are
            // never set here before the load (see saveLearned).
            // Writes are queued under the lock, so storage gets them in the
            // order the values were set here.
            std::lock_guard guard(mutex_);
            if (pendingChanges_) {
                NSMutableDictionary *base=[(settings ?: DSDACSanitizeSettings(initial_,schema_)) mutableCopy];
                [base addEntriesFromDictionary:pendingChanges_];
                NSDictionary *merged=DSDACSanitizeSettings(base,schema_);
                pendingChanges_=nil;
                settings_=merged;
                writeSettings(merged,++generation_);
            } else {
                settings_=settings;
            }
            floor_=floor;
            drift_=drift;
            loaded_=true;
        }
        if (!firstLoadDone_.exchange(true)) dispatch_group_leave(firstLoad_);
    }
    // HAL's control thread: waits a bounded time for the first load (the
    // first stream right after Core Audio starts); the defaults stand in if
    // it has not come.
    void awaitFirstLoad() {
        if (storage_ && !firstLoadDone_.load()) dispatch_group_wait(firstLoad_,dispatch_time(DISPATCH_TIME_NOW,firstLoadWait));
    }
    bool loaded() const { return firstLoadDone_.load(); }

    // Any thread. The settings a stream starts with now.
    CFPropertyListRef copySettings() {
        std::lock_guard guard(mutex_);
        return CFBridgingRetain(settings_ ?: DSDACSanitizeSettings(initial_,schema_));
    }
    // HAL's property threads: settings from the panel. False when there is
    // no storage or the value is not a dictionary (nothing changes then).
    bool setSettings(CFPropertyListRef plist) {
        if (!storage_ || !plist || CFGetTypeID(plist)!=CFDictionaryGetTypeID()) return false;
        NSDictionary *proposed=(__bridge NSDictionary *)plist;
        id all=proposed[DSDACSettingsReplaceAllKey];
        const bool replaceAll=[all isKindOfClass:NSNumber.class] && [all boolValue];
        NSDictionary *settings=DSDACSanitizeSettings(proposed,schema_);
        std::lock_guard guard(mutex_);
        const uint64_t generation=++generation_;
        if (!loaded_) {
            // Before the first load the panel only saw the defaults: keep
            // what it changed, for load() to lay over the stored settings.
            // Writing the whole set now would replace them. Unless every
            // item is meant (the panel's Reset and Import say so): then all
            // of them are laid over the stored settings, those equal to the
            // defaults too.
            if (replaceAll) {
                pendingChanges_=settings;
            } else {
                NSDictionary *before=settings_ ?: DSDACSanitizeSettings(initial_,schema_);
                NSMutableDictionary *changes=pendingChanges_ ? [pendingChanges_ mutableCopy] : [NSMutableDictionary dictionary];
                for (NSString *key in settings)
                    if (![settings[key] isEqual:before[key]]) changes[key]=settings[key];
                pendingChanges_=changes;
            }
        } else {
            // Queued under the lock: two panels applying at once are
            // saved in the order they were set here.
            writeSettings(settings,generation);
        }
        settings_=settings;
        return true;
    }
    // Any thread: what storage did with the settings (see SaveState).
    SaveState saveState() {
        std::lock_guard guard(mutex_);
        return {generation_,status_->saved.load(),status_->failed.load(),status_->failures.load(),loaded_};
    }

    // The learned values the next stream starts from.
    Learned learned() {
        std::lock_guard guard(mutex_);
        return {floor_,drift_};
    }
    double storedFloor() {
        std::lock_guard guard(mutex_);
        return floor_;
    }
    // HAL's control thread, after a stream that started from the stored
    // values: keep what it learned for the next one, and save it.
    void saveLearned(double drift,double floor) {
        std::lock_guard guard(mutex_);
        drift_=drift;
        floor_=floor;
        std::shared_ptr<Status> status=status_;
        writeLater(^(aspl::Storage &storage) {
            // Not both in one condition: the second is written whatever the first did.
            const bool driftSaved=storage.WriteFloat(driftStorageKey,drift);
            const bool floorSaved=storage.WriteFloat(floorStorageKey,floor);
            if (!(driftSaved && floorSaved)) {
                ++status->failures;
                os_log_error(OS_LOG_DEFAULT,"DS-DAC storage: the learned clock drift and ring floor could not be saved");
            }
        });
    }

    // Tests: returns once every write queued so far has been made.
    void drain() { dispatch_sync(queue_,^{}); }

private:
    // How long the first stream waits for the first load.
    static constexpr int64_t firstLoadWait=NSEC_PER_SEC;

    // What the storage queue reports back. Shared with its blocks, which can
    // outlive this object.
    struct Status { std::atomic<uint64_t> saved{0}, failed{0}, failures{0}; };

    // Queues the write of the settings of `generation` (under the lock, so in
    // the order of the generations) and records what storage answered.
    void writeSettings(NSDictionary *settings,uint64_t generation) {
        std::shared_ptr<Status> status=status_;
        writeLater(^(aspl::Storage &storage) {
            if (storage.WriteCustom(settingsStorageKey,(__bridge CFPropertyListRef)settings)) {
                status->saved.store(generation);
            } else {
                status->failed.store(generation);
                ++status->failures;
                os_log_error(OS_LOG_DEFAULT,"DS-DAC storage: the settings could not be saved (generation %llu)",
                             (unsigned long long)generation);
            }
        });
    }
    // On the storage queue, in the order queued.
    void writeLater(void (^write)(aspl::Storage &)) {
        if (!storage_) return;
        std::shared_ptr<aspl::Storage> storage=storage_;
        dispatch_async(queue_,^{ write(*storage); });
    }

    std::shared_ptr<aspl::Storage> storage_;
    NSArray<NSDictionary *> *schema_;
    NSDictionary *initial_;
    std::mutex mutex_;   // guards everything below up to loaded_
    NSDictionary *settings_=nil;
    uint64_t generation_=0;   // of settings_; 0: nothing was set
    double floor_=NAN, drift_=NAN;
    // Set by the first load from storage. Before it, the panel's changes are
    // kept in pendingChanges_ for the load to lay over the stored settings.
    bool loaded_=false;
    NSDictionary *pendingChanges_=nil;
    std::shared_ptr<Status> status_=std::make_shared<Status>();
    std::atomic<bool> firstLoadDone_{false};
    dispatch_group_t firstLoad_=[]{ dispatch_group_t g=dispatch_group_create(); dispatch_group_enter(g); return g; }();
    dispatch_queue_t queue_=dispatch_queue_create("local.dsdac100.storage",DISPATCH_QUEUE_SERIAL);
};
}
