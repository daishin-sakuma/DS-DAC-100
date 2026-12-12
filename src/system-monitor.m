#import <AppKit/AppKit.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreAudio/CATapDescription.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <AudioToolbox/AudioToolbox.h>
#import <AVFoundation/AVFoundation.h>
#import <WebKit/WebKit.h>
#include <stdatomic.h>
#include <math.h>
#include "front-panel.h"
#include "monitor-meter.h"
#import "driver-settings.h"
#import "app-language.h"

typedef struct {
    MonitorMeter meter;
    atomic_int trimTenths,reference,vu[2],level[2],rms[2],ppm[2],loudness[3];
    atomic_bool truePeak,signal,cancelled,resetLoudness;
    atomic_uint lamps,callbacks;
    AudioUnit inputUnit;
    Float32 *inputBuffer;
    UInt32 bufferFrames;
} TapAnalysis;

static OSStatus monitorIO(AudioObjectID device,const AudioTimeStamp *now,const AudioBufferList *input,
                          const AudioTimeStamp *inputTime,AudioBufferList *output,
                          const AudioTimeStamp *outputTime,void *context) {
    (void)device; (void)now; (void)inputTime; (void)output; (void)outputTime;
    if (!input || !input->mNumberBuffers) return noErr;
    const AudioBuffer *first=&input->mBuffers[0];
    unsigned channels=first->mNumberChannels;
    if (!channels || channels>2) return noErr;
    const float *left=first->mData,*right=left;
    size_t frames=first->mDataByteSize/(channels*sizeof(float));
    if (channels==2) right=left ? left+1 : NULL;
    else if (input->mNumberBuffers>=2) {
        const AudioBuffer *second=&input->mBuffers[1];
        if (second->mNumberChannels!=1) return noErr;
        right=second->mData;
        frames=MIN(frames,second->mDataByteSize/sizeof(float));
    }
    if (!frames) return noErr;
    TapAnalysis *analysis=context;
    if (atomic_exchange_explicit(&analysis->resetLoudness,false,memory_order_relaxed))
        monitorResetLoudness(&analysis->meter);
    MonitorReading reading=monitorMeasure(&analysis->meter,left,right,frames,channels,
        atomic_load_explicit(&analysis->trimTenths,memory_order_relaxed)/10.0,
        atomic_load_explicit(&analysis->reference,memory_order_relaxed),
        atomic_load_explicit(&analysis->truePeak,memory_order_relaxed));
    for (unsigned c=0;c<2;++c) {
        atomic_store_explicit(&analysis->vu[c],reading.vuTenths[c],memory_order_relaxed);
        atomic_store_explicit(&analysis->level[c],reading.sampleLevelTenths[c],memory_order_relaxed);
        atomic_store_explicit(&analysis->rms[c],reading.rmsTenths[c],memory_order_relaxed);
        atomic_store_explicit(&analysis->ppm[c],reading.ppmTenths[c],memory_order_relaxed);
    }
    atomic_store_explicit(&analysis->loudness[0],reading.momentaryTenths,memory_order_relaxed);
    atomic_store_explicit(&analysis->loudness[1],reading.shortTermTenths,memory_order_relaxed);
    atomic_store_explicit(&analysis->loudness[2],reading.integratedTenths,memory_order_relaxed);
    atomic_store_explicit(&analysis->lamps,reading.peakMask|(reading.clipMask<<2)|(reading.overMask<<4),memory_order_relaxed);
    atomic_store_explicit(&analysis->signal,reading.signal,memory_order_relaxed);
    atomic_fetch_add_explicit(&analysis->callbacks,1,memory_order_relaxed);
    return noErr;
}

static AudioObjectID meterDriver(void) {
    AudioObjectPropertyAddress address={kAudioHardwarePropertyTranslateBundleIDToPlugIn,
        kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};
    CFStringRef bundle=CFSTR("local.dsdac100.driver");
    AudioObjectID object=kAudioObjectUnknown;
    UInt32 size=sizeof object;
    AudioObjectGetPropertyData(kAudioObjectSystemObject,&address,sizeof bundle,&bundle,&size,&object);
    return object;
}

static NSDictionary *meterSnapshot(AudioObjectID object) {
    if (!object) return nil;
    AudioObjectPropertyAddress address={DSDACMonitorProperty,kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};
    CFPropertyListRef data=NULL;
    UInt32 size=sizeof data;
    if (AudioObjectGetPropertyData(object,&address,0,NULL,&size,&data)) return nil;
    id snapshot=CFBridgingRelease(data);
    return [snapshot isKindOfClass:NSDictionary.class] ? snapshot : nil;
}

static AudioObjectID loopbackDevice(void) {
    AudioObjectPropertyAddress address={kAudioHardwarePropertyTranslateUIDToDevice,
        kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};
    CFStringRef uid=CFSTR("BlackHole2ch_UID");
    AudioObjectID device=kAudioObjectUnknown;
    UInt32 size=sizeof device;
    OSStatus error=AudioObjectGetPropertyData(kAudioObjectSystemObject,&address,sizeof uid,&uid,&size,&device);
    return error ? kAudioObjectUnknown : device;
}

static AudioObjectID monitorOutputDevice(BOOL driver) {
    AudioObjectID device=kAudioObjectUnknown;
    UInt32 size=sizeof device;
    AudioObjectPropertyAddress address={driver ? kAudioHardwarePropertyTranslateUIDToDevice :
        kAudioHardwarePropertyDefaultOutputDevice,kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};
    CFStringRef uid=CFSTR("local.dsdac100.output");
    AudioObjectGetPropertyData(kAudioObjectSystemObject,&address,driver ? sizeof uid : 0,
                               driver ? &uid : NULL,&size,&device);
    return device;
}

static AudioStreamBasicDescription monitorDeviceFormat(AudioObjectID device,AudioObjectPropertyScope scope) {
    AudioStreamBasicDescription format={0};
    if (!device) return format;

    AudioObjectPropertyAddress streams={kAudioDevicePropertyStreams,scope,kAudioObjectPropertyElementMain};
    UInt32 bytes=0;
    if (!AudioObjectGetPropertyDataSize(device,&streams,0,NULL,&bytes) && bytes>=sizeof(AudioStreamID)) {
        NSMutableData *ids=[NSMutableData dataWithLength:bytes];
        if (!AudioObjectGetPropertyData(device,&streams,0,NULL,&bytes,ids.mutableBytes) && bytes>=sizeof(AudioStreamID)) {
            AudioObjectPropertyAddress physical={kAudioStreamPropertyPhysicalFormat,kAudioObjectPropertyScopeGlobal,
                                                 kAudioObjectPropertyElementMain};
            UInt32 size=sizeof format;
            AudioObjectGetPropertyData(*(const AudioStreamID *)ids.bytes,&physical,0,NULL,&size,&format);
        }
    }
    AudioObjectPropertyAddress nominal={kAudioDevicePropertyNominalSampleRate,kAudioObjectPropertyScopeGlobal,
                                        kAudioObjectPropertyElementMain};
    Float64 rate=0;
    UInt32 size=sizeof rate;
    if (!AudioObjectGetPropertyData(device,&nominal,0,NULL,&size,&rate)) format.mSampleRate=rate;
    return format;
}

static OSStatus loopbackIO(void *context,AudioUnitRenderActionFlags *flags,const AudioTimeStamp *time,
                           UInt32 bus,UInt32 frames,AudioBufferList *ignored) {
    (void)bus; (void)ignored;
    TapAnalysis *analysis=context;
    if (frames>analysis->bufferFrames) return kAudioUnitErr_TooManyFramesToProcess;
    AudioBufferList input={1,{{2,frames*2*sizeof(Float32),analysis->inputBuffer}}};
    OSStatus error=AudioUnitRender(analysis->inputUnit,flags,time,1,frames,&input);
    if (error) return error;
    return monitorIO(0,NULL,&input,time,NULL,NULL,context);
}

@interface SystemTap : NSObject {
@public
    TapAnalysis analysis;
}
@property(readonly) unsigned rate;
- (OSStatus)startSystemTap API_AVAILABLE(macos(14.2));
- (OSStatus)startLoopback:(AudioObjectID)device;
- (unsigned)currentRate;
- (void)stop;
@end

@implementation SystemTap {
    AudioObjectID _tapID,_deviceID;
    AudioDeviceIOProcID _io;
    BOOL _running,_loopback;
}
- (instancetype)init {
    if ((self=[super init])) {
        atomic_init(&analysis.vu[0],-600);
        atomic_init(&analysis.vu[1],-600);
        atomic_init(&analysis.level[0],-600);
        atomic_init(&analysis.level[1],-600);
        for (unsigned c=0;c<2;++c) {
            atomic_init(&analysis.rms[c],MonitorLevelFloor);
            atomic_init(&analysis.ppm[c],MonitorLevelFloor);
        }
        for (unsigned i=0;i<3;++i) atomic_init(&analysis.loudness[i],MonitorLevelFloor);
        atomic_init(&analysis.resetLoudness,false);
        atomic_init(&analysis.lamps,0);
        atomic_init(&analysis.callbacks,0);
        atomic_init(&analysis.trimTenths,0);
        atomic_init(&analysis.reference,VUReferenceDBFS);
        atomic_init(&analysis.truePeak,false);
        atomic_init(&analysis.signal,false);
        atomic_init(&analysis.cancelled,false);
    }
    return self;
}
- (OSStatus)readTapFormat:(AudioStreamBasicDescription *)format API_AVAILABLE(macos(14.2)) {
    AudioObjectPropertyAddress address={kAudioTapPropertyFormat,kAudioObjectPropertyScopeGlobal,
                                        kAudioObjectPropertyElementMain};
    UInt32 size=sizeof *format;
    return AudioObjectGetPropertyData(_tapID,&address,0,NULL,&size,format);
}
- (unsigned)currentRate {
    AudioStreamBasicDescription format={0};
    if (_loopback) {
        AudioObjectPropertyAddress address={kAudioDevicePropertyNominalSampleRate,
            kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};
        UInt32 size=sizeof format.mSampleRate;
        if (AudioObjectGetPropertyData(_deviceID,&address,0,NULL,&size,&format.mSampleRate)) return 0;
    } else if (@available(macOS 14.2,*)) {
        if ([self readTapFormat:&format]) return 0;
    }
    if (!isfinite(format.mSampleRate) ||
        format.mSampleRate<8000 || format.mSampleRate>384000) return 0;
    return (unsigned)lround(format.mSampleRate);
}
- (unsigned)rate { return analysis.meter.rate; }
- (OSStatus)startSystemTap API_AVAILABLE(macos(14.2)) {
    CATapDescription *tap=[[CATapDescription alloc] initStereoGlobalTapButExcludeProcesses:@[]];
    tap.name=@"Audio Meter";
    tap.privateTap=YES;
    tap.muteBehavior=CATapUnmuted;
    OSStatus status=AudioHardwareCreateProcessTap(tap,&_tapID);
    if (status) return status;
    AudioStreamBasicDescription format={0};
    status=[self readTapFormat:&format];
    if (status) return status;
    if (format.mFormatID!=kAudioFormatLinearPCM || format.mBitsPerChannel!=32 ||
        !(format.mFormatFlags&kAudioFormatFlagIsFloat) ||
        (format.mFormatFlags&kAudioFormatFlagIsBigEndian) || !isfinite(format.mSampleRate) ||
        format.mSampleRate<8000 || format.mSampleRate>384000) return kAudioDeviceUnsupportedFormatError;
    analysis.meter.rate=(unsigned)lround(format.mSampleRate);
    analysis.meter.calibration=vuCalibration(analysis.meter.rate);

    NSDictionary *properties=@{
        @kAudioAggregateDeviceNameKey:@"Audio Meter input",
        @kAudioAggregateDeviceUIDKey:NSUUID.UUID.UUIDString,
        @kAudioAggregateDeviceIsPrivateKey:@YES,
        @kAudioAggregateDeviceTapListKey:@[@{@kAudioSubTapUIDKey:tap.UUID.UUIDString,
                                            @kAudioSubTapDriftCompensationKey:@YES}]
    };
    status=AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)properties,&_deviceID);
    if (!status) status=AudioDeviceCreateIOProcID(_deviceID,monitorIO,&analysis,&_io);
    if (!status) status=AudioDeviceStart(_deviceID,_io);
    _running=status==noErr;
    return status;
}
- (OSStatus)startLoopback:(AudioObjectID)device {
    _loopback=YES;
    _deviceID=device;
    unsigned rate=self.currentRate;
    if (!rate) return kAudioDeviceUnsupportedFormatError;
    AudioComponentDescription description={kAudioUnitType_Output,kAudioUnitSubType_HALOutput,
                                           kAudioUnitManufacturer_Apple,0,0};
    AudioComponent component=AudioComponentFindNext(NULL,&description);
    if (!component) return kAudioHardwareUnsupportedOperationError;
    OSStatus status=AudioComponentInstanceNew(component,&analysis.inputUnit);
    if (status) return status;
    // Input bus only. The unit has no output to the selected device.
    UInt32 on=1,off=0;
    status=AudioUnitSetProperty(analysis.inputUnit,kAudioOutputUnitProperty_EnableIO,
                                kAudioUnitScope_Input,1,&on,sizeof on);
    if (!status) status=AudioUnitSetProperty(analysis.inputUnit,kAudioOutputUnitProperty_EnableIO,
                                            kAudioUnitScope_Output,0,&off,sizeof off);
    if (!status) status=AudioUnitSetProperty(analysis.inputUnit,kAudioOutputUnitProperty_CurrentDevice,
                                            kAudioUnitScope_Global,0,&device,sizeof device);
    AudioStreamBasicDescription format={rate,kAudioFormatLinearPCM,kAudioFormatFlagsNativeFloatPacked,
                                         8,1,8,2,32,0};
    if (!status) status=AudioUnitSetProperty(analysis.inputUnit,kAudioUnitProperty_StreamFormat,
                                            kAudioUnitScope_Output,1,&format,sizeof format);
    AURenderCallbackStruct callback={loopbackIO,&analysis};
    if (!status) status=AudioUnitSetProperty(analysis.inputUnit,kAudioOutputUnitProperty_SetInputCallback,
                                            kAudioUnitScope_Global,0,&callback,sizeof callback);
    if (!status) status=AudioUnitInitialize(analysis.inputUnit);
    UInt32 size=sizeof analysis.bufferFrames;
    if (!status) status=AudioUnitGetProperty(analysis.inputUnit,kAudioUnitProperty_MaximumFramesPerSlice,
                                            kAudioUnitScope_Global,0,&analysis.bufferFrames,&size);
    if (status) return status;
    if (!analysis.bufferFrames || analysis.bufferFrames>65536) return kAudioDeviceUnsupportedFormatError;
    analysis.inputBuffer=calloc(analysis.bufferFrames*2,sizeof(Float32));
    if (!analysis.inputBuffer) return kAudioHardwareUnspecifiedError;
    analysis.meter.rate=rate;
    analysis.meter.calibration=vuCalibration(rate);
    status=AudioOutputUnitStart(analysis.inputUnit);
    _running=status==noErr;
    return status;
}
- (void)stop {
    if (_loopback) {
        if (analysis.inputUnit) {
            if (_running) AudioOutputUnitStop(analysis.inputUnit);
            AudioUnitUninitialize(analysis.inputUnit);
            AudioComponentInstanceDispose(analysis.inputUnit);
            analysis.inputUnit=NULL;
        }
        free(analysis.inputBuffer);
        analysis.inputBuffer=NULL;
    } else {
        if (_running) AudioDeviceStop(_deviceID,_io);
        if (_io) AudioDeviceDestroyIOProcID(_deviceID,_io);
        if (_deviceID) AudioHardwareDestroyAggregateDevice(_deviceID);
        if (@available(macOS 14.2,*)) {
            if (_tapID) AudioHardwareDestroyProcessTap(_tapID);
        }
    }
    _running=NO;
    _deviceID=_tapID=kAudioObjectUnknown;
    _io=NULL;
}
@end

@interface MeterWindow : NSWindow
@property(copy) dispatch_block_t escapeAction,focusAction,finishAction;
@end
@implementation MeterWindow
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return YES; }
- (void)sendEvent:(NSEvent *)event {
    if (self.escapeAction && event.type==NSEventTypeKeyDown && event.keyCode==53) {
        self.escapeAction();
        return;
    }
    NSEventModifierFlags modifiers=event.modifierFlags & (NSEventModifierFlagCommand |
        NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagShift);
    if (self.focusAction && event.type==NSEventTypeKeyDown && !modifiers &&
        [event.charactersIgnoringModifiers.lowercaseString isEqualToString:@"f"]) {
        if (!event.isARepeat) self.focusAction();
        return;
    }
    if (self.finishAction && event.type==NSEventTypeKeyDown && !modifiers &&
        [event.charactersIgnoringModifiers.lowercaseString isEqualToString:@"x"]) {
        if (!event.isARepeat) self.finishAction();
        return;
    }
    [super sendEvent:event];
}
@end

static NSString * const DefaultDisplayFontName=@"CourierNewPSMT";

@interface MonitorApp : NSObject<NSApplicationDelegate,WKScriptMessageHandler>
@property MeterWindow *window;
@property NSView *focusBackdrop;
@property NSRect regularFrame;
@property NSInteger regularWindowLevel;
@property NSApplicationPresentationOptions regularPresentation;
@property MonitorPanel *panel;
@property SystemTap *tap;
@property NSTimer *timer;
@property dispatch_queue_t captureQueue;
@property BOOL ready,terminating,loopback,driverMode;
@property AudioObjectID meterObject;
@property NSTimeInterval nextMeterLookup;
@property NSWindow *settingsWindow;
@property WKWebView *settingsView;
@property BOOL settingsReady;
@property unsigned lastCallbacks;
@property NSTimeInterval lastCallbackTime,lastFormatCheck,nextDeviceFormatCheck;
@end

static NSString *const inkDefaultsKeys[]={@"MeterScaleInk",@"MeterRedInk",@"MeterNeedleInk"};

static NSColor *inkFromDefaults(NSInteger role) {
    id value=[NSUserDefaults.standardUserDefaults objectForKey:inkDefaultsKeys[role]];
    if (![value isKindOfClass:NSNumber.class]) return nil;
    unsigned hex=[value unsignedIntValue];
    return [NSColor colorWithSRGBRed:((hex>>16)&255)/255.0 green:((hex>>8)&255)/255.0 blue:(hex&255)/255.0 alpha:1];
}

static NSString *hexColor(NSColor *color) {
    NSColor *c=[color colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    if (!c) return @"#000000";
    return [NSString stringWithFormat:@"#%02lx%02lx%02lx",lround(c.redComponent*255),lround(c.greenComponent*255),lround(c.blueComponent*255)];
}
static NSColor *colorFromHex(NSString *hex) {
    if (![hex isKindOfClass:NSString.class] || hex.length!=7 || ![hex hasPrefix:@"#"]) return nil;
    unsigned value=0;
    if (![[NSScanner scannerWithString:[hex substringFromIndex:1]] scanHexInt:&value]) return nil;
    return [NSColor colorWithSRGBRed:((value>>16)&255)/255.0 green:((value>>8)&255)/255.0 blue:(value&255)/255.0 alpha:1];
}

// WKUserContentController retains its handlers; keep the app out of that cycle.
@interface SettingsMessageProxy : NSObject<WKScriptMessageHandler>
@property(weak) id<WKScriptMessageHandler> target;
@end
@implementation SettingsMessageProxy
- (void)userContentController:(WKUserContentController *)controller didReceiveScriptMessage:(WKScriptMessage *)message {
    [self.target userContentController:controller didReceiveScriptMessage:message];
}
@end

@implementation MonitorApp
- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    (void)notification;
    self.captureQueue=dispatch_queue_create("local.dsdac100.meter.capture",DISPATCH_QUEUE_SERIAL);
    self.panel=[[MonitorPanel alloc] initWithFrame:NSMakeRect(0,0,MonitorPanelWidth,MonitorPanelHeight)];
    NSUserDefaults *defaults=NSUserDefaults.standardUserDefaults;
    self.panel.displayFontName=[defaults stringForKey:@"DisplayFontName"] ?: DefaultDisplayFontName;
    self.panel.caseFinish=[defaults integerForKey:@"CaseFinish"]==MonitorCaseBlack ? MonitorCaseBlack : MonitorCaseSilver;
    for (NSInteger role=0;role<3;++role) [self applyInk:inkFromDefaults(role) role:role];
    [defaults removeObjectForKey:@"MeterFixedInkContrast"];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(syncSettings)
                                               name:MonitorPanelSettingsDidChangeNotification object:self.panel];
    NSInteger savedMode=[defaults objectForKey:@"MeterDisplayMode"] ? [defaults integerForKey:@"MeterDisplayMode"] : MonitorDisplayPeak;
    self.panel.displayMode=MIN(MonitorDisplayPPM,MAX(MonitorDisplayVU,savedMode));
    NSInteger savedNeedleMode=[defaults integerForKey:@"NeedleDisplayMode"];
    self.panel.needleMode=MIN(MonitorDisplayPPM,MAX(MonitorDisplayVU,savedNeedleMode));
    for (NSControl *selector in @[self.panel.needleSelector,self.panel.barSelector]) {
        selector.target=self;
        selector.action=@selector(selectMeterMode:);
    }
    self.panel.trimKnob.decibels=[defaults doubleForKey:@"InputTrimDB"];
    self.panel.peakMode.state=[defaults boolForKey:@"TruePeak"] ? NSControlStateValueOn : NSControlStateValueOff;
    self.panel.referenceMode.state=[defaults boolForKey:@"Reference20"] ? NSControlStateValueOn : NSControlStateValueOff;
    for (NSControl *control in @[self.panel.trimKnob,self.panel.peakMode,self.panel.referenceMode]) {
        control.target=self;
        control.action=@selector(settingsChanged:);
    }
    self.window=[[MeterWindow alloc] initWithContentRect:self.panel.frame styleMask:NSWindowStyleMaskBorderless
                    backing:NSBackingStoreBuffered defer:NO];
    __weak MonitorApp *weakSelf=self;
    self.window.focusAction=^{ [weakSelf toggleFocusMode:nil]; };
    self.window.finishAction=^{ [weakSelf toggleCaseFinish:nil]; };
    self.window.title=@"Audio Meter";
    self.window.opaque=NO;
    self.window.backgroundColor=NSColor.clearColor;
    self.window.hasShadow=YES;
    self.window.movableByWindowBackground=YES;
    self.window.contentView=self.panel;
    self.window.level=[defaults boolForKey:@"FloatOnTop"] ? NSFloatingWindowLevel : NSNormalWindowLevel;
    // Borderless and floating windows default to palette behaviour: hidden
    // from Mission Control and skipped by Command-`. Keep this one managed
    // like a document window, also while it floats.
    self.window.collectionBehavior=NSWindowCollectionBehaviorManaged|NSWindowCollectionBehaviorParticipatesInCycle;
    self.driverMode=[defaults boolForKey:@"UseDSDACOutput"];
    self.loopback=YES;
    if (@available(macOS 14.2,*)) self.loopback=[defaults boolForKey:@"UseBlackHole"];
    [self installMenu];
    [self.window center];
    double width=[defaults doubleForKey:@"MonitorWidth"];
    if (width>0) {
        [self.panel resizeToWidth:width];
        [self.window center];
    }
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    // Common modes keep the meters moving while a menu is open, a window is
    // dragged or a control in the settings window is tracking the mouse.
    self.timer=[NSTimer timerWithTimeInterval:1.0/60 repeats:YES block:^(NSTimer *timer) {
        MonitorApp *app=weakSelf;
        if (app) [app refresh]; else [timer invalidate];
    }];
    [NSRunLoop.mainRunLoop addTimer:self.timer forMode:NSRunLoopCommonModes];
    [self startCapture:nil];
}
// Menus hold only what is not on the panel or in the settings window:
// app commands, monitoring actions and window/view commands.
- (void)installMenu {
    NSMenu *main=[NSMenu new];

    NSMenuItem *root=[NSMenuItem new];
    [main addItem:root];
    NSMenu *menu=[[NSMenu alloc] initWithTitle:@"Audio Meter"];
    root.submenu=menu;
    NSMenuItem *preferences=[menu addItemWithTitle:L(@"Settings…",@"設定…") action:@selector(showSettings:) keyEquivalent:@","];
    preferences.target=self;
    [menu addItem:NSMenuItem.separatorItem];
    [menu addItemWithTitle:L(@"Hide Audio Meter",@"Audio Meterを隠す") action:@selector(hide:) keyEquivalent:@"h"];
    NSMenuItem *others=[menu addItemWithTitle:L(@"Hide Others",@"ほかを隠す") action:@selector(hideOtherApplications:) keyEquivalent:@"h"];
    others.keyEquivalentModifierMask=NSEventModifierFlagCommand|NSEventModifierFlagOption;
    [menu addItemWithTitle:L(@"Show All",@"すべてを表示") action:@selector(unhideAllApplications:) keyEquivalent:@""];
    [menu addItem:NSMenuItem.separatorItem];
    [menu addItemWithTitle:L(@"Quit Audio Meter",@"Audio Meterを終了") action:@selector(terminate:) keyEquivalent:@"q"];

    NSMenuItem *meterRoot=[NSMenuItem new];
    [main addItem:meterRoot];
    NSMenu *meter=[[NSMenu alloc] initWithTitle:L(@"Meter",@"メーター")];
    meterRoot.submenu=meter;
    NSMenuItem *reconnect=[meter addItemWithTitle:L(@"Reconnect Audio Monitoring",@"オーディオの監視を再接続") action:@selector(startCapture:) keyEquivalent:@"r"];
    reconnect.target=self;
    NSMenuItem *reset=[meter addItemWithTitle:L(@"Reset Integrated Loudness",@"積算ラウドネスをリセット") action:@selector(resetLoudness:) keyEquivalent:@""];
    reset.target=self;

    NSMenuItem *viewRoot=[NSMenuItem new];
    [main addItem:viewRoot];
    NSMenu *view=[[NSMenu alloc] initWithTitle:L(@"View",@"表示")];
    viewRoot.submenu=view;
    NSMenuItem *focus=[view addItemWithTitle:L(@"Focus Mode",@"鑑賞モード") action:@selector(toggleFocusMode:) keyEquivalent:@"f"];
    focus.keyEquivalentModifierMask=0;
    focus.target=self;
    NSMenuItem *floating=[view addItemWithTitle:L(@"Keep on Top",@"常に手前に表示") action:@selector(toggleFloating:) keyEquivalent:@"t"];
    floating.target=self;
    NSMenuItem *finish=[view addItemWithTitle:L(@"Black Case",@"ブラックの筐体") action:@selector(toggleCaseFinish:) keyEquivalent:@"x"];
    finish.keyEquivalentModifierMask=0;
    finish.target=self;
    [view addItem:NSMenuItem.separatorItem];
    NSArray *titles=@[L(@"Zoom In",@"拡大"),L(@"Zoom Out",@"縮小"),L(@"Actual Size",@"元のサイズ")];
    NSArray *keys=@[@"=",@"-",@"0"];
    for (NSUInteger index=0;index<titles.count;++index) {
        NSMenuItem *item=[view addItemWithTitle:titles[index] action:@selector(resizeMonitor:) keyEquivalent:keys[index]];
        item.target=self;
        item.tag=index;
    }
    NSApp.mainMenu=main;
}
- (void)showDisplayFonts:(id)sender {
    (void)sender;
    NSFontManager *manager=NSFontManager.sharedFontManager;
    manager.target=self;
    NSFont *font=self.panel.displayFontName.length ? [NSFont fontWithName:self.panel.displayFontName size:13] : nil;
    [manager setSelectedFont:font ?: [NSFont systemFontOfSize:13 weight:NSFontWeightMedium] isMultiple:NO];
    [manager orderFrontFontPanel:self];
}
- (void)changeFont:(NSFontManager *)manager {
    NSFont *selected=manager.selectedFont;
    if (!selected) return;
    NSFont *font=[manager convertFont:selected];
    if ([font.fontName isEqualToString:selected.fontName]) return;
    self.panel.displayFontName=font.fontName;
    [NSUserDefaults.standardUserDefaults setObject:font.fontName forKey:@"DisplayFontName"];
    [manager setSelectedFont:font isMultiple:NO];
    [self syncSettings];
}
- (void)resetDisplayFont:(id)sender {
    (void)sender;
    self.panel.displayFontName=DefaultDisplayFontName;
    [NSUserDefaults.standardUserDefaults removeObjectForKey:@"DisplayFontName"];
    NSFont *font=[NSFont fontWithName:DefaultDisplayFontName size:13];
    [NSFontManager.sharedFontManager setSelectedFont:font ?: [NSFont systemFontOfSize:13 weight:NSFontWeightMedium] isMultiple:NO];
    [self syncSettings];
}
- (void)layoutFocusOnScreen:(NSScreen *)screen {
    if (!screen) return;
    [self.window setFrame:screen.frame display:NO];
    NSRect area=self.focusBackdrop.bounds;
    CGFloat ratio=(CGFloat)MonitorPanelWidth/MonitorPanelHeight;
    CGFloat width=MIN(NSWidth(area)*.92,NSHeight(area)*.86*ratio);
    CGFloat height=width/ratio;
    self.panel.frame=NSMakeRect(NSMidX(area)-width/2,NSMidY(area)-height/2,width,height);
    [self.window displayIfNeeded];
}
- (void)toggleFocusMode:(id)sender {
    NSEvent *event=NSApp.currentEvent;
    if (sender && event.type==NSEventTypeKeyDown && event.isARepeat) return;
    if (self.focusBackdrop) {
        self.window.escapeAction=nil;
        [self.panel removeFromSuperview];
        self.focusBackdrop=nil;
        self.window.contentView=self.panel;
        self.window.opaque=NO;
        self.window.backgroundColor=NSColor.clearColor;
        self.window.hasShadow=YES;
        self.window.movableByWindowBackground=YES;
        self.window.level=self.regularWindowLevel;
        NSApp.presentationOptions=self.regularPresentation;
        [self.panel setResizeHandleVisible:YES];
        [self.window setFrame:self.regularFrame display:YES];
        return;
    }

    NSScreen *screen=self.window.screen ?: NSScreen.mainScreen;
    if (!screen) return;
    self.regularFrame=self.window.frame;
    self.regularWindowLevel=self.window.level;
    self.regularPresentation=NSApp.presentationOptions;
    self.focusBackdrop=[[NSView alloc] initWithFrame:self.panel.frame];
    self.window.contentView=self.focusBackdrop;
    [self.focusBackdrop addSubview:self.panel];
    [self.panel setResizeHandleVisible:NO];
    self.window.opaque=YES;
    self.window.backgroundColor=NSColor.blackColor;
    self.window.hasShadow=NO;
    self.window.movableByWindowBackground=NO;
    self.window.level=NSNormalWindowLevel;
    NSApp.presentationOptions=NSApplicationPresentationAutoHideDock|NSApplicationPresentationAutoHideMenuBar;
    __weak MonitorApp *weakSelf=self;
    self.window.escapeAction=^{ [weakSelf toggleFocusMode:nil]; };
    [self layoutFocusOnScreen:screen];
    [self.window makeKeyAndOrderFront:nil];
}
- (void)applicationDidChangeScreenParameters:(NSNotification *)notification {
    (void)notification;
    if (self.focusBackdrop) [self layoutFocusOnScreen:self.window.screen ?: NSScreen.mainScreen];
}
- (void)resizeMonitor:(NSMenuItem *)item {
    CGFloat width=NSWidth(self.window.frame);
    [self.panel resizeToWidth:item.tag==0 ? width*1.2 : item.tag==1 ? width/1.2 : MonitorPanelWidth];
    [NSUserDefaults.standardUserDefaults setDouble:NSWidth(self.window.frame) forKey:@"MonitorWidth"];
}
- (void)selectMeterMode:(id)sender {
    BOOL needle=sender==self.panel.needleSelector;
    MonitorDisplayMode mode;
    if (needle || sender==self.panel.barSelector) {
        mode=[sender integerValue];
    } else {
        NSInteger tag=[sender tag];
        needle=tag>=10;
        mode=tag%10;
    }
    [self applyMeterMode:mode needle:needle];
}
- (void)applyMeterMode:(MonitorDisplayMode)mode needle:(BOOL)needle {
    if (mode<MonitorDisplayVU || mode>MonitorDisplayPPM) return;
    if (needle) {
        self.panel.needleMode=mode;
        self.panel.leftNeedle=self.panel.rightNeedle=-100;
    } else {
        self.panel.displayMode=mode;
        self.panel.leftLevel=self.panel.rightLevel=-100;
    }
    [NSUserDefaults.standardUserDefaults setInteger:mode forKey:needle ? @"NeedleDisplayMode" : @"MeterDisplayMode"];
    [self refresh];
    [self syncSettings];
}
- (void)resetLoudness:(id)sender {
    (void)sender;
    if (self.driverMode && self.meterObject) {
        AudioObjectPropertyAddress address={DSDACMonitorProperty,kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};
        CFPropertyListRef reset=kCFBooleanTrue;
        AudioObjectSetPropertyData(self.meterObject,&address,0,NULL,sizeof reset,&reset);
    } else if (self.tap) {
        atomic_store_explicit(&self.tap->analysis.resetLoudness,true,memory_order_relaxed);
        atomic_store_explicit(&self.tap->analysis.loudness[2],MonitorLevelFloor,memory_order_relaxed);
    }
}
- (BOOL)validateMenuItem:(NSMenuItem *)item {
    if (item.action==@selector(toggleFocusMode:))
        item.state=self.focusBackdrop ? NSControlStateValueOn : NSControlStateValueOff;
    if (item.action==@selector(toggleCaseFinish:))
        item.state=self.panel.caseFinish==MonitorCaseBlack ? NSControlStateValueOn : NSControlStateValueOff;
    if (item.action==@selector(toggleFloating:))
        item.state=self.window.level==NSFloatingWindowLevel ? NSControlStateValueOn : NSControlStateValueOff;
    if (item.action==@selector(resizeMonitor:) || item.action==@selector(toggleFloating:))
        return self.focusBackdrop==nil;
    if (item.action==@selector(selectMeterMode:))
        item.state=item.tag==10+self.panel.needleMode || item.tag==self.panel.displayMode;
    if (item.action==@selector(resetLoudness:)) return self.driverMode ? self.meterObject!=0 : self.ready;
    if (item.action==@selector(startCapture:))
        return !self.terminating && (!self.tap || self.ready);
    return YES;
}
// 0: Core Audio tap, 1: BlackHole, 2: DS-DAC-100 output.
- (NSInteger)currentSource {
    return self.driverMode ? 2 : self.loopback ? 1 : 0;
}
- (void)useSource:(NSInteger)source {
    if (self.terminating || (self.tap && !self.ready)) { [self syncSettings]; return; }
    BOOL driver=source==2;
    BOOL legacy=source==1;
    if (driver==self.driverMode && (driver || legacy==self.loopback)) return;
    self.driverMode=driver;
    if (!driver) self.loopback=legacy;
    [NSUserDefaults.standardUserDefaults setBool:driver forKey:@"UseDSDACOutput"];
    if (!driver) [NSUserDefaults.standardUserDefaults setBool:legacy forKey:@"UseBlackHole"];
    [self startCapture:nil];
    [self syncSettings];
}
// X swaps the silver and black cases.
- (void)toggleCaseFinish:(id)sender {
    (void)sender;
    [self setCaseFinish:self.panel.caseFinish==MonitorCaseBlack ? MonitorCaseSilver : MonitorCaseBlack];
}
- (void)setCaseFinish:(MonitorCaseFinish)finish {
    self.panel.caseFinish=finish;
    [NSUserDefaults.standardUserDefaults setInteger:finish forKey:@"CaseFinish"];
    [self syncSettings];
}
- (void)toggleFloating:(id)sender {
    (void)sender;
    [self setFloating:self.window.level!=NSFloatingWindowLevel];
}
- (void)setFloating:(BOOL)floating {
    if (self.focusBackdrop) { [self syncSettings]; return; }
    self.window.level=floating ? NSFloatingWindowLevel : NSNormalWindowLevel;
    self.settingsWindow.level=self.window.level;
    [NSUserDefaults.standardUserDefaults setBool:floating forKey:@"FloatOnTop"];
    [self syncSettings];
}

#pragma mark - Settings window

// The settings window hosts settings.html, a shadcn-style page that follows
// the case finish (light for silver, dark for black). State goes to the page
// with applyState(); changes come back through the "settings" message handler.

- (void)applySettingsTheme {
    if (!self.settingsWindow) return;
    BOOL dark=self.panel.caseFinish==MonitorCaseBlack;
    self.settingsWindow.appearance=[NSAppearance appearanceNamed:dark ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua];
    // Page background of the zinc theme, so the title bar blends into it.
    self.settingsWindow.backgroundColor=dark ? [NSColor colorWithSRGBRed:9/255.0 green:9/255.0 blue:11/255.0 alpha:1] :
                                               [NSColor colorWithSRGBRed:248/255.0 green:248/255.0 blue:249/255.0 alpha:1];
    self.settingsWindow.title=L(@"Settings",@"設定");
}
- (void)buildSettings {
    WKWebViewConfiguration *configuration=[WKWebViewConfiguration new];
    SettingsMessageProxy *proxy=[SettingsMessageProxy new];
    proxy.target=self;
    [configuration.userContentController addScriptMessageHandler:proxy name:@"settings"];
    WKWebView *web=[[WKWebView alloc] initWithFrame:NSMakeRect(0,0,540,720) configuration:configuration];
    [web setValue:@NO forKey:@"drawsBackground"];
    web.autoresizingMask=NSViewWidthSizable|NSViewHeightSizable;
    NSURL *page=[NSBundle.mainBundle URLForResource:@"settings" withExtension:@"html"];
    if (page) [web loadFileURL:page allowingReadAccessToURL:page.URLByDeletingLastPathComponent];
    self.settingsView=web;
    self.settingsReady=NO;

    NSWindow *window=[[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,540,720)
        styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable|NSWindowStyleMaskResizable
        backing:NSBackingStoreBuffered defer:YES];
    window.titlebarAppearsTransparent=YES;
    window.releasedWhenClosed=NO;
    window.contentMinSize=NSMakeSize(480,360);
    window.contentMaxSize=NSMakeSize(720,1400);
    window.contentView=web;
    self.settingsWindow=window;
    [self applySettingsTheme];
}
- (void)showSettings:(id)sender {
    (void)sender;
    BOOL created=!self.settingsWindow;
    if (created) [self buildSettings];
    [self syncSettings];
    if (created) [self.settingsWindow center];
    // Stay above the meter when it floats.
    self.settingsWindow.level=MAX(NSNormalWindowLevel,self.window.level);
    [NSApp activateIgnoringOtherApps:YES];
    [self.settingsWindow makeKeyAndOrderFront:nil];
}
- (void)syncSettings {
    if (!self.settingsWindow) return;
    [self applySettingsTheme];
    if (!self.settingsReady) return;
    NSFont *font=[NSFont fontWithName:self.panel.displayFontName size:13];
    PMLampColor lamp=self.panel.lampColor;
    NSColor *const inks[3]={self.panel.scaleInk,self.panel.redInk,self.panel.needleInk};
    NSMutableArray *inkHex=[NSMutableArray new],*inkCustom=[NSMutableArray new];
    for (NSInteger role=0;role<3;++role) {
        [inkHex addObject:hexColor(inks[role] ?: [MonitorPanel defaultInkForRole:role])];
        [inkCustom addObject:@(inks[role]!=nil)];
    }
    BOOL tapAvailable=NO;
    if (@available(macOS 14.2,*)) tapAvailable=YES;
    NSDictionary *state=@{
        @"lang":AppUsesJapanese() ? @"ja" : @"en",
        @"tapAvailable":@(tapAvailable),
        @"source":@([self currentSource]),
        @"sourceEnabled":@(!self.terminating),
        @"floating":@(self.window.level==NSFloatingWindowLevel),
        @"floatingEnabled":@(self.focusBackdrop==nil),
        @"finish":@(self.panel.caseFinish),
        @"font":@{@"display":font.displayName ?: self.panel.displayFontName ?: @"—",
                  @"family":font.familyName ?: @"Menlo"},
        @"lamp":@{@"h":@(lround(lamp.hue)),@"s":@(lround(lamp.saturation*100)),@"l":@(lround(lamp.lightness*100))},
        @"lampDefault":@{@"h":@(lround(PMDefaultLampColor.hue)),@"s":@(lround(PMDefaultLampColor.saturation*100)),
                         @"l":@(lround(PMDefaultLampColor.lightness*100))},
        @"inks":inkHex,
        @"inkCustom":inkCustom,
        @"needle":@(self.panel.needleMode),
        @"bar":@(self.panel.displayMode),
        @"reference":@(self.panel.referenceMode.state==NSControlStateValueOn ? 1 : 0),
        @"truePeak":@(self.panel.peakMode.state==NSControlStateValueOn),
    };
    NSData *json=[NSJSONSerialization dataWithJSONObject:state options:0 error:NULL];
    if (!json) return;
    NSString *script=[NSString stringWithFormat:@"applyState(%@)",[[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding]];
    [self.settingsView evaluateJavaScript:script completionHandler:nil];
}
- (void)userContentController:(WKUserContentController *)controller didReceiveScriptMessage:(WKScriptMessage *)message {
    (void)controller;
    NSDictionary *body=[message.body isKindOfClass:NSDictionary.class] ? message.body : nil;
    NSString *key=body[@"k"];
    id value=body[@"v"];
    if (![key isKindOfClass:NSString.class]) return;
    NSNumber *number=[value isKindOfClass:NSNumber.class] ? value : nil;
    if ([key isEqualToString:@"copy"] && [value isKindOfClass:NSString.class]) {
        [NSPasteboard.generalPasteboard clearContents];
        [NSPasteboard.generalPasteboard setString:value forType:NSPasteboardTypeString];
        return;
    }
    if ([key isEqualToString:@"ready"]) {
        self.settingsReady=YES;
    } else if ([key isEqualToString:@"language"]) {
        BOOL japanese=[value isEqual:@"ja"];
        if (japanese!=AppUsesJapanese()) {
            [NSUserDefaults.standardUserDefaults setObject:japanese ? @"ja" : @"en" forKey:AppLanguageDefaultsKey];
            [self installMenu];
            [self.panel updateLanguage];
            [self refresh];
        }
    } else if ([key isEqualToString:@"source"] && number) {
        [self useSource:number.integerValue];
    } else if ([key isEqualToString:@"floating"] && number) {
        [self setFloating:number.boolValue];
    } else if ([key isEqualToString:@"finish"] && number) {
        [self setCaseFinish:number.integerValue==1 ? MonitorCaseBlack : MonitorCaseSilver];
        return;
    } else if ([key isEqualToString:@"chooseFont"]) {
        [self showDisplayFonts:nil];
        return;
    } else if ([key isEqualToString:@"resetFont"]) {
        [self resetDisplayFont:nil];
        return;
    } else if ([key isEqualToString:@"lamp"] && [value isKindOfClass:NSDictionary.class]) {
        self.panel.lampColor=(PMLampColor){[value[@"h"] doubleValue],[value[@"s"] doubleValue]/100,[value[@"l"] doubleValue]/100};
    } else if ([key isEqualToString:@"lampReset"]) {
        self.panel.lampColor=PMDefaultLampColor;
    } else if ([key isEqualToString:@"ink"] && [value isKindOfClass:NSDictionary.class]) {
        NSInteger role=[value[@"role"] integerValue];
        NSColor *color=colorFromHex(value[@"hex"]);
        if (role<0 || role>2 || !color) return;
        NSColor *c=[color colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
        unsigned hex=(unsigned)((lround(c.redComponent*255)<<16)|(lround(c.greenComponent*255)<<8)|lround(c.blueComponent*255));
        [NSUserDefaults.standardUserDefaults setObject:@(hex) forKey:inkDefaultsKeys[role]];
        [self applyInk:color role:role];
    } else if ([key isEqualToString:@"inkReset"] && number) {
        NSInteger role=number.integerValue;
        if (role<0 || role>2) return;
        [NSUserDefaults.standardUserDefaults removeObjectForKey:inkDefaultsKeys[role]];
        [self applyInk:nil role:role];
    } else if (([key isEqualToString:@"needle"] || [key isEqualToString:@"bar"]) && number) {
        [self applyMeterMode:number.integerValue needle:[key isEqualToString:@"needle"]];
        return;
    } else if ([key isEqualToString:@"reference"] && number) {
        self.panel.referenceMode.state=number.integerValue==1 ? NSControlStateValueOn : NSControlStateValueOff;
        [self settingsChanged:nil];
        return;
    } else if ([key isEqualToString:@"truePeak"] && number) {
        self.panel.peakMode.state=number.boolValue ? NSControlStateValueOn : NSControlStateValueOff;
        [self settingsChanged:nil];
        return;
    }
    [self syncSettings];
}
- (void)applyInk:(NSColor *)ink role:(NSInteger)role {
    if (role==0) self.panel.scaleInk=ink;
    else if (role==1) self.panel.redInk=ink;
    else self.panel.needleInk=ink;
}
- (void)settingsChanged:(id)sender {
    (void)sender;
    double trim=self.panel.trimKnob.decibels;
    BOOL truePeak=self.panel.peakMode.state==NSControlStateValueOn;
    BOOL reference20=self.panel.referenceMode.state==NSControlStateValueOn;
    NSUserDefaults *defaults=NSUserDefaults.standardUserDefaults;
    [defaults setDouble:trim forKey:@"InputTrimDB"];
    [defaults setBool:truePeak forKey:@"TruePeak"];
    [defaults setBool:reference20 forKey:@"Reference20"];
    if (self.tap) {
        TapAnalysis *analysis=&self.tap->analysis;
        atomic_store_explicit(&analysis->trimTenths,(int)lround(trim*10),memory_order_relaxed);
        atomic_store_explicit(&analysis->truePeak,truePeak,memory_order_relaxed);
        atomic_store_explicit(&analysis->reference,reference20 ? VUAlternateReferenceDBFS : VUReferenceDBFS,memory_order_relaxed);
    }
    [self.panel setNeedsDisplay:YES];
    if (self.driverMode) [self refreshDriver];
    [self syncSettings];
}
- (void)startCapture:(id)sender {
    (void)sender;
    if (self.terminating || (self.tap && !self.ready)) return;
    self.nextDeviceFormatCheck=0;
    self.panel.measuresUSB=self.driverMode;
    SystemTap *previous=self.tap;
    if (self.driverMode) {
        self.tap=nil;
        self.ready=NO;
        self.meterObject=kAudioObjectUnknown;
        self.nextMeterLookup=0;
        if (previous) dispatch_async(self.captureQueue,^{ [previous stop]; });
        [self refreshDriver];
        return;
    }
    SystemTap *tap=[SystemTap new];
    self.tap=tap;
    self.ready=NO;
    BOOL legacy=self.loopback;
    self.panel.status=legacy ? L(@"Connecting to BlackHole 2ch…",@"BlackHole 2chに接続中…") : L(@"Connecting to Core Audio…",@"Core Audioに接続中…");
    self.panel.sampleRate=self.panel.sampleBits=0;
    self.panel.leftVU=self.panel.rightVU=-60;
    self.panel.leftNeedle=self.panel.rightNeedle=self.panel.leftLevel=self.panel.rightLevel=-100;
    self.panel.peakMask=self.panel.clipMask=self.panel.overMask=0;
    [self settingsChanged:nil];
    dispatch_async(self.captureQueue,^{
        [previous stop];
        if (!legacy) {
            OSStatus error=kAudioHardwareUnsupportedOperationError;
            if (@available(macOS 14.2,*)) error=[tap startSystemTap];
            [self completeTap:tap error:error message:L(@"Check the permission to record system audio.",@"システムオーディオ収録の許可を確認してください。")];
            return;
        }
        AudioObjectID device=loopbackDevice();
        if (!device) {
            [self completeTap:tap error:kAudioHardwareBadDeviceError
                      message:L(@"Install BlackHole 2ch, then reconnect with ⌘R.",@"BlackHole 2chをインストールし、⌘Rで再接続してください。")];
            return;
        }
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL granted) {
            dispatch_async(self.captureQueue,^{
                if (atomic_load_explicit(&tap->analysis.cancelled,memory_order_relaxed)) return;
                OSStatus error=granted ? [tap startLoopback:device] : kAudioHardwareIllegalOperationError;
                [self completeTap:tap error:error message:granted ?
                    L(@"Check BlackHole 2ch in Audio MIDI Setup.",@"Audio MIDI設定でBlackHole 2chを確認してください。") :
                    L(@"Allow microphone input for Audio Meter in Privacy & Security settings.",@"プライバシー設定でAudio Meterのマイク入力を許可してください。")];
            });
        }];
    });
}
- (void)completeTap:(SystemTap *)tap error:(OSStatus)error message:(NSString *)message {
    if (error) [tap stop];
    dispatch_async(dispatch_get_main_queue(),^{
        if (self.terminating || self.tap!=tap) return;
        if (error) {
            self.tap=nil;
            self.panel.status=[NSString stringWithFormat:L(@"Input not connected (%d) · %@",@"入力未接続 (%d) · %@"),error,message];
        } else {
            self.ready=YES;
            self.lastCallbacks=0;
            self.lastFormatCheck=self.lastCallbackTime=NSProcessInfo.processInfo.systemUptime;
            [self refresh];
        }
        [self.panel setNeedsDisplay:YES];
    });
}
- (void)refreshDeviceFormat {
    NSTimeInterval now=NSProcessInfo.processInfo.systemUptime;
    if (now<self.nextDeviceFormatCheck) return;
    self.nextDeviceFormatCheck=now+1;
    BOOL loopback=!self.driverMode && self.loopback;
    AudioObjectID device=loopback ? loopbackDevice() : monitorOutputDevice(self.driverMode);
    AudioStreamBasicDescription format=monitorDeviceFormat(device,loopback ? kAudioDevicePropertyScopeInput :
                                                           kAudioDevicePropertyScopeOutput);
    unsigned rate=isfinite(format.mSampleRate) && format.mSampleRate>0 && format.mSampleRate<=UINT_MAX ?
        (unsigned)lround(format.mSampleRate) : 0;
    unsigned bits=format.mFormatID==kAudioFormatLinearPCM ? format.mBitsPerChannel : 0;
    BOOL floating=bits && (format.mFormatFlags&kAudioFormatFlagIsFloat);
    if (self.panel.deviceRate==rate && self.panel.deviceBits==bits && self.panel.deviceFloat==floating) return;
    self.panel.deviceRate=rate;
    self.panel.deviceBits=bits;
    self.panel.deviceFloat=floating;
    self.panel.needsDisplay=YES;
}
- (void)refresh {
    [self refreshDeviceFormat];
    if (self.driverMode) { [self refreshDriver]; return; }
    if (!self.ready || !self.tap) return;
    TapAnalysis *analysis=&self.tap->analysis;
    unsigned callbacks=atomic_load_explicit(&analysis->callbacks,memory_order_relaxed);
    NSTimeInterval now=NSProcessInfo.processInfo.systemUptime;
    if (now-self.lastFormatCheck>=1) {
        self.lastFormatCheck=now;
        unsigned liveRate=self.tap.currentRate;
        if (liveRate && liveRate!=self.tap.rate) { [self startCapture:nil]; return; }
    }
    if (callbacks!=self.lastCallbacks) {
        self.lastCallbacks=callbacks;
        self.lastCallbackTime=now;
    }
    BOOL flowing=callbacks && now-self.lastCallbackTime<.4;
    BOOL signal=flowing && atomic_load_explicit(&analysis->signal,memory_order_relaxed);
    double left=flowing ? atomic_load_explicit(&analysis->vu[0],memory_order_relaxed)/10.0 : -60;
    double right=flowing ? atomic_load_explicit(&analysis->vu[1],memory_order_relaxed)/10.0 : -60;
    unsigned lamps=flowing ? atomic_load_explicit(&analysis->lamps,memory_order_relaxed) : 0;
    unsigned peak=lamps&3,clip=(lamps>>2)&3,over=(lamps>>4)&3;
    NSString *state=signal ? L(@"Signal",@"信号あり") : flowing ? L(@"Silent",@"無音") : L(@"Waiting for input",@"入力待ち");
    NSString *status=[NSString stringWithFormat:@"%@    %.1f kHz / STEREO    %@",
        self.loopback ? @"BLACKHOLE 2CH" : @"CORE AUDIO",self.tap.rate/1000.0,state];
    double levels[][2]={{left,right},{-100,-100},{-100,-100},{-100,-100},{-100,-100}};
    atomic_int *sources[]={NULL,analysis->level,analysis->rms,analysis->loudness,analysis->ppm};
    if (flowing) {
        for (NSInteger mode=MonitorDisplayPeak;mode<=MonitorDisplayPPM;++mode)
            for (unsigned c=0;c<2;++c)
                levels[mode][c]=atomic_load_explicit(&sources[mode][c],memory_order_relaxed)/10.0;
    }
    double integrated=atomic_load_explicit(&analysis->loudness[2],memory_order_relaxed)/10.0;
    [self displayStatus:status rate:flowing ? self.tap.rate : 0 bits:flowing ? 32 : 0 levels:levels integrated:integrated peak:peak clip:clip over:over];
}
- (void)refreshDriver {
    NSTimeInterval now=NSProcessInfo.processInfo.systemUptime;
    if (!self.meterObject && now>=self.nextMeterLookup) {
        self.meterObject=meterDriver();
        self.nextMeterLookup=now+1;
    }
    NSDictionary *meter=meterSnapshot(self.meterObject);
    if (!meter) self.meterObject=kAudioObjectUnknown;
    BOOL running=[meter[@"Running"] boolValue];
    BOOL tp=self.panel.peakMode.state==NSControlStateValueOn;
    double trim=self.panel.trimKnob.decibels+(self.panel.referenceMode.state==NSControlStateValueOn ? 2 : 0);
    double left=running ? fmax(-60,fmin(3,[meter[@"Left"] doubleValue]/10+trim)) : -60;
    double right=running ? fmax(-60,fmin(3,[meter[@"Right"] doubleValue]/10+trim)) : -60;
    unsigned peak=running ? [meter[tp ? @"TruePeak" : @"SamplePeak"] unsignedIntValue] : 0;
    unsigned clip=running ? [meter[@"Clip"] unsignedIntValue] : 0;
    unsigned over=running && tp ? [meter[@"Over"] unsignedIntValue] : 0;
    NSString *status;
    if (!meter) status=L(@"DS-DAC-100    Requires driver 0.3.4 or later",@"DS-DAC-100    ドライバ0.3.4以降が必要");
    else if (!running) status=L(@"DS-DAC-100    Waiting for PCM output",@"DS-DAC-100    PCM出力待ち");
    else status=[NSString stringWithFormat:@"DS-DAC-100    %.1f kHz / PCM    %@",
        [meter[@"Rate"] doubleValue]/1000,[meter[@"Signal"] boolValue] ? L(@"Signal",@"信号あり") : L(@"Silent",@"無音")];
    double levels[][2]={{left,right},{-100,-100},{-100,-100},{-100,-100},{-100,-100}};
    if (running) {
        NSString * const keys[][2]={
            {nil,nil},{@"LevelLeft",@"LevelRight"},{@"RMSLeft",@"RMSRight"},
            {@"Momentary",@"ShortTerm"},{@"PPMLeft",@"PPMRight"}
        };
        for (NSInteger mode=MonitorDisplayPeak;mode<=MonitorDisplayPPM;++mode) {
            for (unsigned c=0;c<2;++c) {
                NSNumber *value=meter[keys[mode][c]];
                if (value) levels[mode][c]=value.doubleValue/10;
            }
        }
    }
    double integrated=meter[@"Integrated"] ? [meter[@"Integrated"] doubleValue]/10 : -100;
    [self displayStatus:status rate:running ? [meter[@"Rate"] unsignedIntValue] : 0 bits:running ? 24 : 0
                    levels:levels integrated:integrated peak:peak clip:clip over:over];
}
- (void)displayStatus:(NSString *)status rate:(unsigned)rate bits:(unsigned)bits levels:(const double (*)[2])levels integrated:(double)integrated
                 peak:(unsigned)peak clip:(unsigned)clip over:(unsigned)over {
    const double *vu=levels[MonitorDisplayVU];
    const double *needle=levels[self.panel.needleMode];
    // VU follows the input trim on the needles and the bars alike; the other
    // modes read in dBFS or LUFS and ignore it.
    const double *bar=levels[self.panel.displayMode];
    if (rate==self.panel.sampleRate && bits==self.panel.sampleBits && vu[0]==self.panel.leftVU && vu[1]==self.panel.rightVU &&
        needle[0]==self.panel.leftNeedle && needle[1]==self.panel.rightNeedle &&
        bar[0]==self.panel.leftLevel && bar[1]==self.panel.rightLevel &&
        integrated==self.panel.integratedLevel && peak==self.panel.peakMask &&
        clip==self.panel.clipMask && over==self.panel.overMask && [status isEqualToString:self.panel.status]) return;
    self.panel.sampleRate=rate;
    self.panel.sampleBits=bits;
    self.panel.leftVU=vu[0];
    self.panel.rightVU=vu[1];
    self.panel.leftNeedle=needle[0];
    self.panel.rightNeedle=needle[1];
    self.panel.leftLevel=bar[0];
    self.panel.rightLevel=bar[1];
    self.panel.integratedLevel=integrated;
    self.panel.peakMask=peak;
    self.panel.clipMask=clip;
    self.panel.overMask=over;
    self.panel.status=status;
    [self.panel setNeedsDisplay:YES];
}
- (BOOL)applicationShouldHandleReopen:(NSApplication *)app hasVisibleWindows:(BOOL)visible {
    (void)app; (void)visible;
    [self.window makeKeyAndOrderFront:nil];
    return YES;
}
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)app {
    if (!self.tap) return NSTerminateNow;
    self.terminating=YES;
    [self.timer invalidate];
    [self.window orderOut:nil];
    SystemTap *tap=self.tap;
    atomic_store_explicit(&tap->analysis.cancelled,true,memory_order_relaxed);
    dispatch_async(self.captureQueue,^{
        [tap stop];
        dispatch_async(dispatch_get_main_queue(),^{ [app replyToApplicationShouldTerminate:YES]; });
    });
    return NSTerminateLater;
}
@end

int main(void) {
    @autoreleasepool {
        NSApplication *app=NSApplication.sharedApplication;
        MonitorApp *delegate=[MonitorApp new];
        app.delegate=delegate;
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        [app run];
    }
    return 0;
}
