// DSDAC Studio: plays a file straight to the DS-DAC-100 over USB, PCM
// through A/B profiles and native DSD, behind its front panel.
#import <AppKit/AppKit.h>
#include <stdatomic.h>
#include "dsf.h"
#include "playback.h"
#import "front-panel.h"
#import "studio-session.h"
#import "studio-views.h"
#include "vu-meter.h"

static NSString *const firmware=@"/Library/Audio/Plug-Ins/HAL/DSDAC.driver/Contents/Resources/KORGUA";

@interface Studio : NSObject <NSApplicationDelegate,NSWindowDelegate>
@property NSWindow *window,*settingsWindow;
@property PanelButton *openButton,*startButton,*stopButton,*profileButton;
@property NSButton *match,*truePeak;
@property PanelToggle *positionToggle,*truePeakToggle,*referenceToggle;
@property NSPopUpButton *vuPosition,*vuReference;
@property NSSlider *vuTrim;
@property NSTextField *vuTrimLabel;
@property NSTextField *detailStatus;
@property FrontPanel *panel;
@property NSTimer *panelTimer;
@property NSPopUpButton *rate,*transfer;
@property NSSegmentedControl *selection;
@property NSArray<ProfileForm *> *settings;
@property ResponseView *graph,*frequency;
@property NSURL *url;
@property Session *session;
@property BOOL terminating;
@property NSTimeInterval finalLampDeadline;
@end

@implementation Studio
- (void)applicationDidFinishLaunching:(NSNotification *)note {
    (void)note;
    NSUserDefaults *defaults=[NSUserDefaults standardUserDefaults];
    [self makeChoices];
    [self restoreChoices:defaults];
    [self makeFrontPanel:defaults];
    [self makeMeterControls:defaults];
    NSView *details=[self makeDetails];
    [self addTransportButtons];
    self.settingsWindow=[[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,696,540)
        styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable backing:NSBackingStoreBuffered defer:NO];
    self.settingsWindow.title=@"DSDAC Studio — 詳細設定";
    self.settingsWindow.releasedWhenClosed=NO;
    self.settingsWindow.contentView=details;
    [self.settingsWindow setContentSize:details.fittingSize];
    [self makePlayerWindow];
    [self installMenu];
    [self.window center];
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    __weak Studio *weakSelf=self;
    self.panelTimer=[NSTimer scheduledTimerWithTimeInterval:1.0/24 repeats:YES block:^(NSTimer *timer) {
        Studio *studio=weakSelf;
        if (studio) [studio refreshPanel]; else [timer invalidate];
    }];
}
// The A/B profiles, the transport buttons and the playback choices.
- (void)makeChoices {
    self.settings=@[[ProfileForm new],[ProfileForm new]];
    [self.settings[1].phase selectItemAtIndex:2];
    self.openButton=panelButton(@"音源", @"↑",self,@selector(open:));
    self.startButton=panelButton(@"再生", @"▶",self,@selector(playPause:));
    self.stopButton=panelButton(@"停止", @"■",self,@selector(stop:));
    self.startButton.enabled=NO;
    self.stopButton.enabled=NO;
    self.rate=[[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [self.rate addItemsWithTitles:@[@"音源に合わせる",@"44.1 kHz",@"48 kHz",@"88.2 kHz",@"96 kHz",@"176.4 kHz",@"192 kHz",@"最大の整数倍",@"最大レート"]];
    self.transfer=[[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [self.transfer addItemsWithTitles:@[@"ドライバ設定",@"標準",@"低遅延",@"安定優先"]];
    self.selection=[NSSegmentedControl segmentedControlWithLabels:@[@"A",@"B"]
        trackingMode:NSSegmentSwitchTrackingSelectOne target:self action:@selector(select:)];
    self.selection.selectedSegment=0;
    self.match=[NSButton checkboxWithTitle:@"A/BをRMSで音量合わせ" target:nil action:NULL];
    self.match.state=NSControlStateValueOn;
}
// The choices saved by saveSettings.
- (void)restoreChoices:(NSUserDefaults *)defaults {
    [self.settings[0] restore:[defaults dictionaryForKey:@"ProfileA"]];
    [self.settings[1] restore:[defaults dictionaryForKey:@"ProfileB"]];
    NSInteger savedRate=[defaults integerForKey:@"RateIndex"];
    if (savedRate>=0 && savedRate<self.rate.numberOfItems) [self.rate selectItemAtIndex:savedRate];
    NSInteger savedTransfer=[defaults integerForKey:@"TransferIndex"];
    if (savedTransfer>=0 && savedTransfer<self.transfer.numberOfItems) [self.transfer selectItemAtIndex:savedTransfer];
    if ([defaults objectForKey:@"Match"]) self.match.state=[defaults boolForKey:@"Match"];
}
- (void)makeFrontPanel:(NSUserDefaults *)defaults {
    self.panel=[[FrontPanel alloc] initWithFrame:NSMakeRect(0,0,1050,273)];
    self.panel.volume.target=self;
    self.panel.volume.action=@selector(volumeChanged:);
    if ([defaults objectForKey:@"VolumeDB"]) self.panel.volume.decibels=[defaults doubleForKey:@"VolumeDB"];
    self.panel.trimKnob.target=self;
    self.panel.trimKnob.action=@selector(vuTrimChanged:);
}
// The VU meter's input gain, tap point, calibration and true peak: in the
// settings window, and as levers on the front panel.
- (void)makeMeterControls:(NSUserDefaults *)defaults {
    self.vuTrim=[NSSlider sliderWithValue:[defaults doubleForKey:@"VUInputTrimDB"]
        minValue:VUTrimMinDB maxValue:VUTrimMaxDB target:self action:@selector(vuTrimChanged:)];
    self.vuTrim.continuous=YES;
    [self.vuTrim setAccessibilityLabel:@"VUメーター入力ゲイン"];
    self.vuTrim.toolTip=@"表示だけを調整。ヘッドホン音量は変わりません。";
    [self.vuTrim.widthAnchor constraintEqualToConstant:160].active=YES;
    self.vuTrimLabel=label(@"");
    [self.vuTrimLabel.widthAnchor constraintEqualToConstant:75].active=YES;
    [self vuTrimChanged:nil];
    self.vuPosition=[[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [self.vuPosition addItemsWithTitles:@[@"音量ノブ前",@"音量ノブ後"]];
    self.vuReference=[[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [self.vuReference addItemsWithTitles:@[@"−18 dBFS / 0 VU",@"−20 dBFS / 0 VU"]];
    self.truePeak=[NSButton checkboxWithTitle:@"True Peak推定" target:self action:@selector(meterOptionsChanged:)];
    self.truePeak.state=[defaults boolForKey:@"UseTruePeak"];
    [self.vuPosition selectItemAtIndex:[defaults boolForKey:@"VUPostFader"] ? 1 : 0];
    [self.vuReference selectItemAtIndex:[defaults boolForKey:@"VUReference20"] ? 1 : 0];
    for (NSPopUpButton *option in @[self.vuPosition,self.vuReference]) {
        option.target=self;
        option.action=@selector(meterOptionsChanged:);
    }
    self.positionToggle=panelToggle(@"VU TAP",@"PRE",@"POST",@"VU測定位置：音量ノブの前／後",
        self,@selector(frontMeterChanged:));
    self.truePeakToggle=panelToggle(@"TP",@"OFF",@"ON",@"True Peak推定：オフ／オン",
        self,@selector(frontMeterChanged:));
    self.referenceToggle=panelToggle(@"0 VU",@"−18",@"−20",@"0 VUのデジタル校正：−18／−20 dBFS",
        self,@selector(frontMeterChanged:));
    NSStackView *meterControls=stack(@[self.positionToggle,self.truePeakToggle,self.referenceToggle],
        NSUserInterfaceLayoutOrientationHorizontal,4);
    meterControls.translatesAutoresizingMaskIntoConstraints=NO;
    [self.panel addSubview:meterControls];
    [NSLayoutConstraint activateConstraints:@[
        [meterControls.centerXAnchor constraintEqualToAnchor:self.panel.leadingAnchor constant:694],
        [meterControls.bottomAnchor constraintEqualToAnchor:self.panel.bottomAnchor constant:-54]
    ]];
    [self meterOptionsChanged:nil];
}
// The settings window's content: choices, the A/B forms, meter settings
// and the response graphs.
- (NSView *)makeDetails {
    self.detailStatus=label(@"");
    self.graph=[ResponseView new];
    self.frequency=[ResponseView new];
    NSButton *preview=button(@"応答を表示",self,@selector(preview:));
    NSStackView *forms=stack(@[stack(@[label(@"プロファイル A"),self.settings[0].view],NSUserInterfaceLayoutOrientationVertical,7),
        stack(@[label(@"プロファイル B"),self.settings[1].view],NSUserInterfaceLayoutOrientationVertical,7)],
        NSUserInterfaceLayoutOrientationHorizontal,26);
    NSStackView *details=stack(@[stack(@[label(@"出力"),self.rate,label(@"比較"),self.selection],
             NSUserInterfaceLayoutOrientationHorizontal,8),forms,stack(@[label(@"USB転送"),self.transfer,self.match,preview],NSUserInterfaceLayoutOrientationHorizontal,12),
        stack(@[label(@"VU入力ゲイン"),self.vuTrim,self.vuTrimLabel,
                button(@"0 dBに戻す",self,@selector(resetVUTrim:)),label(@"表示のみ")],
              NSUserInterfaceLayoutOrientationHorizontal,8),
        stack(@[label(@"VU測定位置"),self.vuPosition,label(@"校正"),self.vuReference,self.truePeak],
              NSUserInterfaceLayoutOrientationHorizontal,8),
        label(@"インパルス応答（中央が入力時刻）"),self.graph,label(@"周波数応答（0 Hzから出力ナイキスト、−100〜+20 dB）"),
        self.frequency,self.detailStatus],NSUserInterfaceLayoutOrientationVertical,7);
    details.edgeInsets=NSEdgeInsetsMake(14,14,14,14);
    for (NSView *v in @[self.graph,self.frequency,self.detailStatus]) {
        [v.widthAnchor constraintEqualToConstant:660].active=YES;
    }
    [self.graph.heightAnchor constraintEqualToConstant:56].active=YES;
    [self.frequency.heightAnchor constraintEqualToConstant:56].active=YES;
    return details;
}
// Open, play, stop, A/B and settings, on the front panel.
- (void)addTransportButtons {
    self.profileButton=panelButton(@"比較", @"A",self,@selector(toggleProfile:));
    NSStackView *controls=stack(@[self.openButton,self.startButton,self.stopButton,self.profileButton,
        panelButton(@"設定", @"⋯",self,@selector(showSettings:))],NSUserInterfaceLayoutOrientationHorizontal,7);
    controls.translatesAutoresizingMaskIntoConstraints=NO;
    [self.panel addSubview:controls];
    [NSLayoutConstraint activateConstraints:@[
        [controls.leadingAnchor constraintEqualToAnchor:self.panel.leadingAnchor constant:714],
        [controls.bottomAnchor constraintEqualToAnchor:self.panel.bottomAnchor constant:-28]
    ]];
}
- (void)makePlayerWindow {
    self.window=[[PlayerWindow alloc] initWithContentRect:self.panel.frame
        styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    self.window.title=@"DSDAC Studio";
    // Borderless windows default to palette behaviour. Show this one in
    // Mission Control and the Command-` cycle like a document window.
    self.window.collectionBehavior=NSWindowCollectionBehaviorManaged|NSWindowCollectionBehaviorParticipatesInCycle;
    self.window.opaque=NO;
    self.window.backgroundColor=NSColor.clearColor;
    self.window.hasShadow=YES;
    self.window.movableByWindowBackground=YES;
    self.window.contentView=self.panel;
}
- (void)installMenu {
    NSMenu *menu=[NSMenu new];
    NSMenuItem *root=[NSMenuItem new];
    [menu addItem:root];
    NSMenu *appMenu=[[NSMenu alloc] initWithTitle:@"DSDAC Studio"];
    root.submenu=appMenu;
    NSArray<NSString *> *labels=@[@"音源を開く…",@"詳細設定…",@"プレーヤーを表示"];
    SEL actions[]={@selector(open:),@selector(showSettings:),@selector(showPlayer:)};
    NSArray<NSString *> *keys=@[@"o",@",",@"1"];
    for (NSUInteger i=0;i<labels.count;++i) {
        NSMenuItem *item=[appMenu addItemWithTitle:labels[i] action:actions[i] keyEquivalent:keys[i]];
        item.target=self;
    }
    [appMenu addItem:NSMenuItem.separatorItem];
    [appMenu addItemWithTitle:@"DSDAC Studioを隠す" action:@selector(hide:) keyEquivalent:@"h"];
    [appMenu addItemWithTitle:@"DSDAC Studioを終了" action:@selector(terminate:) keyEquivalent:@"q"];
    NSApp.mainMenu=menu;
}
- (void)showPlayer:(id)sender {
    (void)sender;
    [self.window makeKeyAndOrderFront:nil];
}
- (BOOL)applicationShouldHandleReopen:(NSApplication *)app hasVisibleWindows:(BOOL)visible {
    (void)app; (void)visible;
    // Quitting waits for playback to wind down; the windows stay closed.
    if (self.terminating) return NO;
    [self showPlayer:nil];
    return YES;
}
- (void)showSettings:(id)sender {
    (void)sender;
    if (!self.settingsWindow.visible) [self.settingsWindow center];
    [self.settingsWindow makeKeyAndOrderFront:nil];
}
- (BOOL)validateMenuItem:(NSMenuItem *)item {
    return item.action!=@selector(open:) || self.session==NULL;
}
- (void)refreshPanel {
    Session *session=self.session;
    if (!session) {
        if (self.finalLampDeadline && NSProcessInfo.processInfo.systemUptime>=self.finalLampDeadline) {
            self.finalLampDeadline=0;
            self.panel.peakMask=self.panel.clipMask=self.panel.overMask=0;
            [self.panel setNeedsDisplay:YES];
        }
        return;
    }
    if (atomic_load(&session->started)!=1 || atomic_load(&session->stop)) return;
    // Redraw only what changed: the whole face costs about a millisecond, and
    // while paused, silent or playing DSD nothing on it moves.
    FrontPanel *panel=self.panel;
    BOOL changed;
    if (panel.nativeDSD) {
        changed=![panel.transport isEqualToString:@"DSD 再生中"];
        panel.transport=@"DSD 再生中";
    } else {
        BOOL paused=atomic_load(&session->paused);
        NSString *transport=paused ? @"一時停止" : (self.selection.selectedSegment ? @"再生中 · B" : @"再生中 · A");
        unsigned lamps=atomic_load_explicit(&session->lamps,memory_order_relaxed);
        const double left=atomic_load(&session->meterTenths[0])/10.0, right=atomic_load(&session->meterTenths[1])/10.0;
        const double progress=atomic_load(&session->positionPermille)/1000.0;
        NSString *engraving=paused ? @"▶" : @"Ⅱ";
        changed=![panel.transport isEqualToString:transport] || panel.peakMask!=(lamps&3u) ||
            panel.clipMask!=((lamps>>2)&3u) || panel.overMask!=((lamps>>4)&3u) ||
            panel.leftVU!=left || panel.rightVU!=right || panel.progress!=progress ||
            ![self.startButton.engraving isEqualToString:engraving] || !self.startButton.enabled;
        panel.transport=transport;
        panel.peakMask=lamps&3u;
        panel.clipMask=(lamps>>2)&3u;
        panel.overMask=(lamps>>4)&3u;
        panel.leftVU=left;
        panel.rightVU=right;
        panel.progress=progress;
        if (changed) {
            self.startButton.engraving=engraving;
            self.startButton.title=paused ? @"再開" : @"一時停止";
            self.startButton.enabled=YES;
        }
    }
    if (changed) [panel setNeedsDisplay:YES];
}
- (unsigned)meterOptions {
    unsigned options=0;
    if (self.vuPosition.indexOfSelectedItem==1) options|=MeterPostFader;
    if (self.vuReference.indexOfSelectedItem==1) options|=MeterReference20;
    if (self.truePeak.state==NSControlStateValueOn) options|=MeterTruePeak;
    return options;
}
- (void)frontMeterChanged:(PanelToggle *)sender {
    if (sender==self.positionToggle) [self.vuPosition selectItemAtIndex:sender.state==NSControlStateValueOn ? 1 : 0];
    if (sender==self.truePeakToggle) self.truePeak.state=sender.state;
    if (sender==self.referenceToggle) [self.vuReference selectItemAtIndex:sender.state==NSControlStateValueOn ? 1 : 0];
    [self meterOptionsChanged:nil];
}
- (void)meterOptionsChanged:(id)sender {
    (void)sender;
    unsigned options=self.meterOptions;
    NSUserDefaults *defaults=[NSUserDefaults standardUserDefaults];
    [defaults setBool:(options&MeterPostFader)!=0 forKey:@"VUPostFader"];
    [defaults setBool:(options&MeterReference20)!=0 forKey:@"VUReference20"];
    [defaults setBool:(options&MeterTruePeak)!=0 forKey:@"UseTruePeak"];
    self.positionToggle.state=(options&MeterPostFader) ? NSControlStateValueOn : NSControlStateValueOff;
    self.truePeakToggle.state=(options&MeterTruePeak) ? NSControlStateValueOn : NSControlStateValueOff;
    self.referenceToggle.state=(options&MeterReference20) ? NSControlStateValueOn : NSControlStateValueOff;
    self.panel.postFader=(options&MeterPostFader)!=0;
    self.panel.truePeak=(options&MeterTruePeak)!=0;
    self.panel.referenceDBFS=options&MeterReference20 ? VUAlternateReferenceDBFS : VUReferenceDBFS;
    if (self.session) atomic_store_explicit(&self.session->meterOptions,options,memory_order_relaxed);
    [self.panel setNeedsDisplay:YES];
}
- (void)vuTrimChanged:(id)sender {
    (void)sender;
    double value=sender==self.panel.trimKnob ? self.panel.trimKnob.decibels : self.vuTrim.doubleValue;
    int gain=(int)lround(value*10);
    self.vuTrim.doubleValue=gain/10.0;
    self.panel.trimKnob.decibels=gain/10.0;
    self.vuTrimLabel.stringValue=[NSString stringWithFormat:@"%+.1f dB",gain/10.0];
    [self.panel setNeedsDisplay:YES];
    if (self.session) atomic_store_explicit(&self.session->vuTrimTenths,gain,memory_order_relaxed);
    [[NSUserDefaults standardUserDefaults] setDouble:gain/10.0 forKey:@"VUInputTrimDB"];
}
- (void)resetVUTrim:(id)sender {
    (void)sender;
    self.vuTrim.doubleValue=0;
    [self vuTrimChanged:nil];
}
- (void)volumeChanged:(VolumeKnob *)sender {
    if (self.session) atomic_store(&self.session->gainTenths,(int)lround(sender.decibels*10));
    [[NSUserDefaults standardUserDefaults] setDouble:sender.decibels forKey:@"VolumeDB"];
}
- (void)playPause:(id)sender {
    if (!self.session) { [self start:sender]; return; }
    if (!self.panel.nativeDSD && atomic_load(&self.session->started)==1) {
        atomic_store(&self.session->paused,!atomic_load(&self.session->paused));
        [self refreshPanel];
    }
}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender { (void)sender; return YES; }
- (void)saveSettings {
    NSUserDefaults *defaults=[NSUserDefaults standardUserDefaults];
    [defaults setObject:self.settings[0].preferences forKey:@"ProfileA"];
    [defaults setObject:self.settings[1].preferences forKey:@"ProfileB"];
    [defaults setInteger:self.rate.indexOfSelectedItem forKey:@"RateIndex"];
    [defaults setInteger:self.transfer.indexOfSelectedItem forKey:@"TransferIndex"];
    [defaults setBool:self.match.state==NSControlStateValueOn forKey:@"Match"];
}
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    (void)sender;
    [self saveSettings];
    if (!self.session) return NSTerminateNow;
    self.terminating=YES;
    atomic_store(&self.session->stop,true);
    [self.window orderOut:nil];
    [self.settingsWindow orderOut:nil];
    return NSTerminateLater;
}
- (void)open:(id)sender {
    (void)sender;
    if (self.session) return;
    NSOpenPanel *panel=[NSOpenPanel openPanel];
    panel.allowsMultipleSelection=NO;
    // A sheet on the player window: playback cannot start while it is open,
    // and a choice made later never replaces a file that is playing.
    [panel beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
        if (response!=NSModalResponseOK || self.session) return;
        self.url=panel.URL;
        self.panel.track=panel.URL.lastPathComponent;
        self.panel.notice=nil;
        self.panel.transport=@"待機中";
        self.panel.format=@"DS-DAC-100";
        self.panel.progress=0;
        [self.panel setNeedsDisplay:YES];
        self.startButton.enabled=YES;
    }];
}
- (void)toggleProfile:(id)sender {
    (void)sender;
    self.selection.selectedSegment=1-self.selection.selectedSegment;
    [self select:nil];
}
- (void)select:(id)sender {
    (void)sender;
    self.profileButton.engraving=self.selection.selectedSegment ? @"B" : @"A";
    [self.profileButton setNeedsDisplay:YES];
    if (self.session) atomic_store(&self.session->selected,(unsigned)self.selection.selectedSegment);
}
- (void)preview:(id)sender {
    (void)sender;
    PCMProfile profile=self.settings[self.selection.selectedSegment].profile;

    float impulse[1024]={0};
    impulse[512]=impulse[513]=1;
    unsigned rate=self.rate.indexOfSelectedItem ? studioOutputRate(self.rate.indexOfSelectedItem,44100) : 96000;
    // Reference 44.1 kHz input makes the SRC response visible before opening a file.
    PCMResult response=pcmProcess(impulse,512,44100,rate,profile);
    if (!response.samples) { self.detailStatus.stringValue=@"設定値を範囲内に入力してください。"; return; }
    float time[256],frequency[256];
    size_t center=(size_t)lround(256.0*rate/44100);
    for (unsigned i=0;i<256;++i) {
        size_t index=center+i-128;
        double x=index<response.frames ? response.samples[2*index] : 0;
        time[i]=(float)(0.5+0.5*fmax(-1,fmin(1,x)));
        double integralRe=0,integralIm=0,omega=M_PI*i/255;
        for (size_t n=0;n<response.frames;++n) {
            integralRe+=response.samples[2*n]*cos(omega*n);
            integralIm-=response.samples[2*n]*sin(omega*n);
        }
        double dB=20*log10(fmax(1e-5,hypot(integralRe,integralIm)*44100/rate));
        frequency[i]=(float)fmax(0,fmin(1,(dB+100)/120));
    }
    free(response.samples);
    self.graph.response=[NSData dataWithBytes:time length:sizeof time];
    self.frequency.response=[NSData dataWithBytes:frequency length:sizeof frequency];
    [self.graph setNeedsDisplay:YES];
    [self.frequency setNeedsDisplay:YES];
    self.detailStatus.stringValue=[NSString stringWithFormat:@"応答プレビュー %@：44.1 kHz → %.1f kHz。音源レートによって応答は変化します。",
        self.selection.selectedSegment ? @"B" : @"A",rate/1000.0];
    if (self.settings[self.selection.selectedSegment].impulse)
        self.detailStatus.stringValue=[self.detailStatus.stringValue stringByAppendingString:@" 外部補正IRはグラフに含みません。"];
}
- (void)stop:(id)sender {
    (void)sender;
    if (self.session) atomic_store(&self.session->stop,true);
    self.stopButton.enabled=NO;
    self.startButton.enabled=NO;
    self.panel.transport=@"停止処理中";
    [self.panel setNeedsDisplay:YES];
}
- (void)start:(id)sender {
    (void)sender;
    if (self.session || !self.url) return;
    [self saveSettings];
    if (![[NSFileManager defaultManager] isReadableFileAtPath:firmware]) {
        self.panel.notice=@"DS-DAC-100ドライバを先にインストールしてください。";
        [self.panel setNeedsDisplay:YES];
        return;
    }
    Session *session=[self newSession];
    if (!session) return;
    self.session=session;
    PCMProfile a=self.settings[0].profile,b=self.settings[1].profile;
    session->dither[0]=self.settings[0].dither.state==NSControlStateValueOn;
    session->dither[1]=self.settings[1].dither.state==NSControlStateValueOn;
    session->noiseState=0x0dbcfe21;
    NSInteger rateIndex=self.rate.indexOfSelectedItem;
    const char *profiles[]={NULL,"Standard","LowLatency","Stable"};
    const char *transfer=profiles[self.transfer.indexOfSelectedItem];
    BOOL match=self.match.state==NSControlStateValueOn;
    NSURL *url=self.url,*impulseA=self.settings[0].impulse,*impulseB=self.settings[1].impulse;
    BOOL dsd=[url.pathExtension.lowercaseString isEqualToString:@"dsf"];
    [self showStarting:url dsd:dsd];
    // Its own thread, not a dispatch worker: the USB transport asks for
    // real-time scheduling, which a dispatch worker thread accepts and ignores.
    NSThread *player=[[NSThread alloc] initWithBlock:^{ @autoreleasepool {
        BOOL completed=NO;
        NSString *message=dsd ? [self playDSD:url session:session completed:&completed] :
            [self playPCM:url session:session profileA:a profileB:b impulseA:impulseA impulseB:impulseB
                rateIndex:rateIndex transfer:transfer match:match completed:&completed];
        free(session->pcm[0].samples);
        free(session->pcm[1].samples);
        dispatch_async(dispatch_get_main_queue(), ^{ [self ended:session message:message completed:completed dsd:dsd]; });
    }}];
    player.name=@"DSDAC Studio playback";
    player.qualityOfService=NSQualityOfServiceUserInitiated;
    [player start];
}
// A session with the volume, meter settings and A/B choice of the moment.
- (Session *)newSession {
    Session *session=calloc(1,sizeof *session);
    if (!session) return NULL;
    atomic_init(&session->stop,false);
    atomic_init(&session->selected,(unsigned)self.selection.selectedSegment);
    atomic_init(&session->started,0);
    atomic_init(&session->paused,false);
    atomic_init(&session->gainTenths,(int)lround(self.panel.volume.decibels*10));
    atomic_init(&session->positionPermille,0);
    atomic_init(&session->meterTenths[0],-600);
    atomic_init(&session->meterTenths[1],-600);
    atomic_init(&session->meterOptions,self.meterOptions);
    atomic_init(&session->lamps,0);
    atomic_init(&session->vuTrimTenths,(int)lround(self.vuTrim.doubleValue*10));
    session->gain=pow(10,self.panel.volume.decibels/20);
    session->mix=self.selection.selectedSegment;
    return session;
}
// The panel while the session prepares: what DSD leaves out is disabled.
- (void)showStarting:(NSURL *)url dsd:(BOOL)dsd {
    self.openButton.enabled=self.startButton.enabled=NO;
    self.stopButton.enabled=YES;
    self.selection.enabled=!dsd;
    self.profileButton.enabled=!dsd;
    self.panel.track=url.lastPathComponent;
    self.panel.nativeDSD=dsd;
    self.panel.trimKnob.enabled=!dsd;
    self.positionToggle.enabled=self.truePeakToggle.enabled=self.referenceToggle.enabled=!dsd;
    self.panel.volume.enabled=!dsd;
    self.panel.transport=@"準備中";
    self.panel.notice=nil;
    self.panel.format=dsd ? @"NATIVE DSD" : @"PCM";
    self.panel.progress=0;
    self.panel.peakMask=self.panel.clipMask=self.panel.overMask=0;
    [self.panel setNeedsDisplay:YES];
    self.detailStatus.stringValue=dsd ? @"ネイティブDSDを準備しています…" : @"音源を読み込み、A/BのPCMを処理しています…";
}
// The player thread: native DSD. Returns the message to show.
- (NSString *)playDSD:(NSURL *)url session:(Session *)session completed:(BOOL *)completed {
    int result=playDSFFileWhileRunning(firmware.fileSystemRepresentation,url,sessionKeepPlaying,sessionStarted,session);
    *completed=result==0 && !atomic_load(&session->stop);
    return atomic_load(&session->stop) ? @"停止しました。" :
        result ? @"DSFを再生できませんでした。ステレオのDSD64/128とUSB接続を確認してください。" :
        @"ネイティブDSDの再生が完了しました。";
}
// The player thread: decodes, processes both profiles (and their IRs),
// matches their levels, then plays. Returns the message to show.
- (NSString *)playPCM:(NSURL *)url session:(Session *)session profileA:(PCMProfile)a profileB:(PCMProfile)b
             impulseA:(NSURL *)impulseA impulseB:(NSURL *)impulseB rateIndex:(NSInteger)rateIndex
             transfer:(const char *)transfer match:(BOOL)match completed:(BOOL *)completed {
    NSString *message=nil;
    double sourceRate=0;
    NSData *data=studioDecodeFile(url,&sourceRate,&message);
    unsigned rate=studioOutputRate(rateIndex,sourceRate);
    session->rate=rate;
    session->vu=vuCalibration(rate);
    if (data && !atomic_load(&session->stop)) {
        if (ceil(data.length/8.0*rate/sourceRate)>PCMMaxOutputFrames) {
            message=[NSString stringWithFormat:@"%.1f kHzでの再生は約%.0f分までです。出力レートを下げるか、短い音源を選んでください。",
                     rate/1000.0,floor(PCMMaxOutputFrames/(double)rate/60)];
        } else {
            session->pcm[0]=pcmProcessWhile(data.bytes,data.length/8,sourceRate,rate,a,sessionContinues,session);
            if (!atomic_load(&session->stop))
                session->pcm[1]=pcmProcessWhile(data.bytes,data.length/8,sourceRate,rate,b,sessionContinues,session);
        }
    }
    if (session->pcm[0].samples && session->pcm[1].samples && !atomic_load(&session->stop) &&
        studioApplyImpulse(&session->pcm[0],impulseA,rate,session,&message) &&
        studioApplyImpulse(&session->pcm[1],impulseB,rate,session,&message) && !atomic_load(&session->stop)) {
        double levelA=studioProgrammeRMS(session->pcm[0]),levelB=studioProgrammeRMS(session->pcm[1]);
        session->trim[0]=match && levelA>0 && levelB>0 ? fmin(1,levelB/levelA) : 1;
        session->trim[1]=match && levelA>0 && levelB>0 ? fmin(1,levelA/levelB) : 1;
        NSString *(^peakText)(double)=^NSString *(double peak) {
            return peak>0 ? [NSString stringWithFormat:@"%.1f dBFS",20*log10(peak)] : @"無音";
        };
        NSString *metrics=[NSString stringWithFormat:
            @"%.1f → %.1f kHz ／ A peak %@・クリップ候補 %zu ／ B peak %@・クリップ候補 %zu",
            sourceRate/1000.0,rate/1000.0,peakText(session->pcm[0].peak*session->trim[0]),session->pcm[0].clipped,
            peakText(session->pcm[1].peak*session->trim[1]),session->pcm[1].clipped];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.detailStatus.stringValue=metrics;
            self.panel.format=[NSString stringWithFormat:@"PCM 24 bit    %.1f kHz",rate/1000.0];
            [self.panel setNeedsDisplay:YES];
        });
        int result=playDACWithTransferProfile(firmware.fileSystemRepresentation,rate,sessionRender,sessionPlaying,sessionStarted,session,transfer);
        *completed=result==0 && !atomic_load(&session->stop);
        message=atomic_load(&session->stop) ? @"停止しました。" :
            result ? @"USB再生を完了できませんでした。接続と、ほかのアプリでの再生を確認してください。" : metrics;
    } else if (!message) {
        message=atomic_load(&session->stop) ? @"停止しました。" : @"設定値または変換後の音源サイズを確認してください。";
    }
    return message;
}
// The main thread, after the player thread: frees the session and puts the
// panel back, keeping the lamps a completed track lit for 2 s.
- (void)ended:(Session *)session message:(NSString *)message completed:(BOOL)completed dsd:(BOOL)dsd {
    self.session=NULL;

    self.panel.progress=atomic_load(&session->positionPermille)/1000.0;
    unsigned lastLamps=completed && !dsd ? atomic_load_explicit(&session->lamps,memory_order_relaxed) : 0;
    free(session);
    self.panel.transport=completed ? @"再生終了" : @"停止";
    if (!completed && ![message isEqualToString:@"停止しました。"]) self.panel.notice=message;
    self.panel.peakMask=lastLamps&3u;
    self.panel.clipMask=(lastLamps>>2)&3u;
    self.panel.overMask=(lastLamps>>4)&3u;
    self.finalLampDeadline=lastLamps ? NSProcessInfo.processInfo.systemUptime+2 : 0;
    self.panel.leftVU=self.panel.rightVU=-60;
    self.panel.volume.enabled=YES;
    self.panel.nativeDSD=NO;
    self.panel.trimKnob.enabled=YES;
    self.positionToggle.enabled=self.truePeakToggle.enabled=self.referenceToggle.enabled=YES;
    self.startButton.engraving=@"▶";
    self.startButton.title=@"再生";
    [self.panel setNeedsDisplay:YES];
    self.detailStatus.stringValue=message;
    self.openButton.enabled=self.startButton.enabled=YES;
    self.stopButton.enabled=NO;
    self.selection.enabled=YES;
    self.profileButton.enabled=YES;
    if (self.terminating) [NSApp replyToApplicationShouldTerminate:YES];
}
@end

int main(void) {
    @autoreleasepool {
        NSApplication *app=[NSApplication sharedApplication];
        Studio *delegate=[Studio new];
        app.delegate=delegate;
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        [app run];
    }
    return 0;
}
