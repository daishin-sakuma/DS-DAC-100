#import <AppKit/AppKit.h>
#import <AudioToolbox/AudioToolbox.h>
#include <stdatomic.h>
#include "pcm-dsp.h"
#include "dsf.h"
#import "front-panel.h"
#include "vu-meter.h"

static NSString *const firmware=@"/Library/Audio/Plug-Ins/HAL/DSDAC.driver/Contents/Resources/KORGUA";
static const unsigned rates[]={44100,48000,88200,96000,176400,192000};
enum { maxSourceFrames=16000000 };

static unsigned outputRate(NSInteger choice,double inputRate) {
    if (choice>=1 && choice<=6) return rates[choice-1];
    if (choice==8) return 192000;
    unsigned rate=48000;
    for (unsigned i=0;i<6;++i) {
        if (rates[i]==inputRate) rate=rates[i];
        if (choice==7 && inputRate>0 && rates[i]>=inputRate && fmod(rates[i],inputRate)==0)
            rate=rates[i];
    }
    return rate;
}

enum { MeterPostFader=1u, MeterTruePeak=2u, MeterReference20=4u };
enum { PeakLeft=1u, ClipLeft=4u, OverLeft=16u };
static const double peakWarning=0.8912509381337456; // -1 dBFS / dBTP

typedef struct {
    PCMResult pcm[2];
    double trim[2];
    unsigned rate;
    size_t cursor;
    double mix;
    bool dither[2];
    uint32_t noiseState;
    atomic_bool stop;
    atomic_uint selected;
    atomic_int started;
    atomic_bool paused;
    atomic_int gainTenths;
    atomic_uint positionPermille;
    atomic_int meterTenths[2];
    atomic_int vuTrimTenths;
    atomic_uint meterOptions, lamps;
    unsigned lastMeterOptions;
    unsigned peakHold[2],clipHold[2],overHold[2];
    PCMReconstruction peakInput[2];
    double gain;
    VUCalibration vu;
    VUMeter meters[2];
} Session;
// Long conversions stop as soon as playback is stopped or the app quits.
static bool sessionRunning(void *context) { return !atomic_load(&((Session *)context)->stop); }

static int keepPlaying(void *context) {
    Session *s=context;
    return !atomic_load(&s->stop);
}
static int running(void *context) {
    Session *s=context;
    return !atomic_load(&s->stop) && s->cursor<s->pcm[0].frames;
}
static void started(void *context,int ok) {
    Session *s=context;
    atomic_store(&s->started,ok ? 1 : -1);
}
static double randomUnit(uint32_t *state) {
    *state=*state*1664525u+1013904223u;
    return (*state>>8)/16777216.0;
}

static void render(void *context,float *output,unsigned frames) {
    Session *s=context;
    // Crossfade over 10 ms, retaining the same playback position.
    double target=atomic_load(&s->selected);
    const double step=100.0/s->rate;
    bool paused=atomic_load_explicit(&s->paused,memory_order_relaxed);
    double volume=paused ? 0 : pow(10,atomic_load_explicit(&s->gainTenths,memory_order_relaxed)/200.0);
    double gainCoefficient=1-exp(-1/(0.006*s->rate));
    unsigned options=atomic_load_explicit(&s->meterOptions,memory_order_relaxed);
    unsigned changed=options^s->lastMeterOptions;
    if (changed&(MeterTruePeak|MeterPostFader)) {
        memset(s->peakHold,0,sizeof s->peakHold);
        memset(s->overHold,0,sizeof s->overHold);
    }
    if (changed&MeterPostFader) {
        for (unsigned c=0;c<2;++c) {
            if (options&MeterPostFader) s->meters[c].input=s->peakInput[c];
            else {
                if (s->lastMeterOptions&MeterTruePeak) s->peakInput[c]=s->meters[c].input;
                memset(&s->meters[c].input,0,sizeof s->meters[c].input);
            }
        }
    }
    if ((changed&MeterTruePeak) && options&MeterPostFader && !(options&MeterTruePeak))
        for (unsigned c=0;c<2;++c) s->peakInput[c]=s->meters[c].input;
    s->lastMeterOptions=options;
    double referenceOffset=options&MeterReference20 ? VUReferenceDBFS-VUAlternateReferenceDBFS : 0;
    double meterTrim=pow(10,(atomic_load_explicit(&s->vuTrimTenths,memory_order_relaxed)/10.0+referenceOffset)/20);
    bool post=options&MeterPostFader, truePeak=options&MeterTruePeak;
    bool clipped[2]={false,false};
    double peaks[2]={0,0};
    for (unsigned i=0;i<frames;++i) {
        s->gain+=gainCoefficient*(volume-s->gain);
        if (s->mix<target) s->mix=fmin(target,s->mix+step);
        if (s->mix>target) s->mix=fmax(target,s->mix-step);
        for (unsigned c=0;c<2;++c) {
            size_t j=2*s->cursor+c;
            bool playing=(!paused || s->gain>=0.001) && s->cursor<s->pcm[0].frames;
            double before=playing ?
                (1-s->mix)*s->trim[0]*s->pcm[0].samples[j]+s->mix*s->trim[1]*s->pcm[1].samples[j] : 0;
            double sample=before*s->gain;
            double dither=(1-s->mix)*s->dither[0]+s->mix*s->dither[1];
            if (playing && dither>0) {
                double first=randomUnit(&s->noiseState),second=randomUnit(&s->noiseState);
                sample=nearbyint(sample*8388608+dither*(first-second))/8388608;
            }
            clipped[c]|=sample<-1 || sample>8388607.0/8388608;
            sample=fmax(-1,fmin(8388607.0/8388608,sample));
            // Meter the quantized output value while keeping playback unchanged.
            double sent=trunc(sample*8388608)/8388608;
            double peak;
            if (post && truePeak) {
                peak=vuStepPeak(&s->meters[c],&s->vu,sent,meterTrim);
            } else {
                vuStep(&s->meters[c],&s->vu,post ? sent : before,meterTrim);
                if (truePeak) peak=reconstructedPeak(&s->peakInput[c],&s->vu,sent);
                else { pushPCMSample(&s->peakInput[c],sent); peak=fabs(sent); }
            }
            peaks[c]=fmax(peaks[c],peak);
            output[2*i+c]=(float)sample;
        }
        if ((!paused || s->gain>=0.001) && s->cursor<s->pcm[0].frames) ++s->cursor;
    }
    unsigned lamps=0;
    for (unsigned c=0;c<2;++c) {
        s->peakHold[c]=peaks[c]>=peakWarning ? s->rate*VUIndicatorHoldMS/1000 : (s->peakHold[c]>frames ? s->peakHold[c]-frames : 0);
        s->clipHold[c]=clipped[c] ? s->rate*VUIndicatorHoldMS/1000 : (s->clipHold[c]>frames ? s->clipHold[c]-frames : 0);
        s->overHold[c]=truePeak && peaks[c]>1.0+1e-9 ? s->rate*VUIndicatorHoldMS/1000 : (s->overHold[c]>frames ? s->overHold[c]-frames : 0);
        if (s->peakHold[c]) lamps|=PeakLeft<<c;
        if (s->clipHold[c]) lamps|=ClipLeft<<c;
        if (s->overHold[c]) lamps|=OverLeft<<c;
        double vu=vuReading(&s->meters[c]);
        atomic_store_explicit(&s->meterTenths[c],(int)lround(fmax(-60,fmin(3,vu))*10),memory_order_relaxed);
    }
    atomic_store_explicit(&s->lamps,lamps,memory_order_relaxed);
    atomic_store_explicit(&s->positionPermille,(unsigned)(1000*s->cursor/s->pcm[0].frames),memory_order_relaxed);
}

static NSData *decode(NSURL *url,double *rate,NSString **message) {
    ExtAudioFileRef file=NULL;
    OSStatus error=ExtAudioFileOpenURL((__bridge CFURLRef)url,&file);
    if (error) { *message=[NSString stringWithFormat:@"音源を開けません（%d）",error]; return nil; }
    AudioStreamBasicDescription source={0};
    UInt32 size=sizeof source;
    error=ExtAudioFileGetProperty(file,kExtAudioFileProperty_FileDataFormat,&size,&source);
    SInt64 frames=0;
    size=sizeof frames;
    if (!error) error=ExtAudioFileGetProperty(file,kExtAudioFileProperty_FileLengthFrames,&size,&frames);
    if (error || frames<=0 || frames>maxSourceFrames || source.mChannelsPerFrame>2 ||
        source.mChannelsPerFrame==0 || !isfinite(source.mSampleRate) || source.mSampleRate<8000) {
        *message=@"この音源は処理できません。モノラルまたはステレオ、8 kHz以上、1,600万フレーム以下のPCM音源を選んでください。";
        ExtAudioFileDispose(file);
        return nil;
    }
    UInt32 channels=source.mChannelsPerFrame;
    AudioStreamBasicDescription format={source.mSampleRate,kAudioFormatLinearPCM,kAudioFormatFlagsNativeFloatPacked,
        channels*4,1,channels*4,channels,32,0};
    error=ExtAudioFileSetProperty(file,kExtAudioFileProperty_ClientDataFormat,sizeof format,&format);
    NSMutableData *data=[NSMutableData dataWithCapacity:(NSUInteger)frames*8];
    while (!error) {
        float samples[8192],stereo[8192];
        UInt32 count=4096;
        AudioBufferList buffer={1,{{channels,sizeof samples,samples}}};
        error=ExtAudioFileRead(file,&count,&buffer);
        if (error || !count) break;
        if (data.length/8+count>maxSourceFrames) { error=kAudio_ParamError; break; }
        for (UInt32 i=0;i<count;++i) for (unsigned c=0;c<2;++c) {
            float x=samples[i*channels+(channels==2 ? c : 0)];
            stereo[2*i+c]=isfinite(x) ? x : 0;
        }
        [data appendBytes:stereo length:count*8];
    }
    ExtAudioFileDispose(file);
    if (error || !data.length) { *message=@"音源を最後まで読み込めませんでした。"; return nil; }
    *rate=source.mSampleRate;
    return data;
}

static bool sessionRunning(void *context);

static BOOL applyImpulse(PCMResult *pcm,NSURL *url,unsigned rate,void *session,NSString **message) {
    if (!url) return YES;
    double sourceRate;
    NSData *data=decode(url,&sourceRate,message);
    if (!data) return NO;
    if ((data.length/8)*rate/sourceRate>16384) {
        *message=@"補正IRは出力レート換算で16,384フレーム以下にしてください。";
        return NO;
    }
    // Resampled with its gain kept and its start padded, so a minimum-phase
    // response is neither cut nor made louder or quieter by the rate change.
    size_t lead=0;
    PCMResult ir=pcmResampleImpulse(data.bytes,data.length/8,sourceRate,rate,&lead);
    if (ir.frames>16384+2*lead) {   // the padding does not count toward the limit
        free(ir.samples);
        *message=@"補正IRは出力レート換算で16,384フレーム以下にしてください。";
        return NO;
    }
    BOOL ok=ir.samples && pcmConvolveWhile(pcm,&ir,lead,sessionRunning,session);
    free(ir.samples);
    if (!ok && sessionRunning(session)) *message=@"補正IRを適用できませんでした。";
    return ok;
}

static double rms(PCMResult result) {
    double sum=0;
    for (size_t i=0;i<result.frames*2;++i) {
        double x=result.samples[i]; sum+=x*x;
    }
    return sqrt(sum/(2*result.frames));
}

@interface ResponseView : NSView
@property(nonatomic,copy) NSData *response;
@end
@implementation ResponseView
- (void)drawRect:(NSRect)dirtyRect {
    [super drawRect:dirtyRect];
    NSRect bounds=NSInsetRect(self.bounds,8,8);
    for (int row=0;row<3;++row) {
        [[NSColor separatorColor] setStroke];
        [NSBezierPath strokeLineFromPoint:NSMakePoint(NSMinX(bounds),NSMinY(bounds)+row*NSHeight(bounds)/2)
                                 toPoint:NSMakePoint(NSMaxX(bounds),NSMinY(bounds)+row*NSHeight(bounds)/2)];
    }
    const float *points=self.response.bytes;
    NSUInteger count=self.response.length/sizeof(float);
    if (count<2) return;
    NSBezierPath *line=[NSBezierPath bezierPath];
    [[NSColor controlAccentColor] setStroke];
    for (NSUInteger i=0;i<count;++i) {
        NSPoint p=NSMakePoint(NSMinX(bounds)+i*NSWidth(bounds)/(count-1),
                              NSMinY(bounds)+points[i]*NSHeight(bounds));
        if (!i) [line moveToPoint:p]; else [line lineToPoint:p];
    }
    [line stroke];
}
@end

static NSTextField *label(NSString *text) {
    NSTextField *field=[NSTextField wrappingLabelWithString:text];
    field.selectable=YES;
    return field;
}
static NSStackView *stack(NSArray<NSView *> *views,NSUserInterfaceLayoutOrientation axis,CGFloat gap) {
    NSStackView *view=[NSStackView stackViewWithViews:views];
    view.orientation=axis;
    view.spacing=gap;
    view.alignment=axis==NSUserInterfaceLayoutOrientationVertical ? NSLayoutAttributeLeading : NSLayoutAttributeCenterY;
    return view;
}
static NSButton *button(NSString *title,id target,SEL action) {
    return [NSButton buttonWithTitle:title target:target action:action];
}

static PanelButton *panelButton(NSString *title,NSString *engraving,id target,SEL action) {
    PanelButton *control=[PanelButton new];
    control.title=title;
    control.engraving=engraving;
    control.bordered=NO;
    control.target=target;
    control.action=action;
    return control;
}

static PanelToggle *panelToggle(NSString *title,NSString *off,NSString *on,
                                NSString *description,id target,SEL action) {
    PanelToggle *control=[PanelToggle new];
    [control setButtonType:NSButtonTypeSwitch];
    control.title=title;
    control.offLabel=off;
    control.onLabel=on;
    control.toolTip=description;
    control.accessibilityLabel=description;
    control.bordered=NO;
    control.target=target;
    control.action=action;
    return control;
}

@interface Settings : NSObject
@property NSPopUpButton *phase;
@property NSButton *dither,*mono,*swap,*invert,*impulseButton;
@property NSURL *impulse;
@property NSArray<NSTextField *> *fields;
@property NSView *view;
- (PCMProfile)profile;
- (NSDictionary *)preferences;
- (void)restore:(NSDictionary *)preferences;
@end
@implementation Settings
- (instancetype)init {
    if (!(self=[super init])) return nil;
    _phase=[[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [_phase addItemsWithTitles:@[@"線形",@"中間",@"最小"]];
    _dither=[NSButton checkboxWithTitle:@"24ビット TPDF ディザー" target:nil action:NULL];
    _mono=[NSButton checkboxWithTitle:@"モノラル" target:nil action:NULL];
    _swap=[NSButton checkboxWithTitle:@"左右入替" target:nil action:NULL];
    _invert=[NSButton checkboxWithTitle:@"極性反転" target:nil action:NULL];
    NSArray *titles=@[@"カットオフ (% Nyquist)",@"阻止帯域の設計値 (dB)",@"フィルター長 (タップ)",
                      @"ヘッドルーム (dB)",@"EQ 中心周波数 (Hz)",@"EQ Q",@"EQ ゲイン (dB)",@"クロスフィード (%)",@"バランス (dB)"];
    NSArray *defaults=@[@"94",@"100",@"128",@"-3",@"1000",@"0.707",@"0",@"0",@"0"];
    NSArray *limits=@[@"70–99",@"40–140",@"32–256",@"−24–0",@"20–20000",@"0.1–20",@"−18–18",@"0–50",@"−12–12"];
    NSMutableArray *fields=[NSMutableArray array],*rows=[NSMutableArray array];
    [rows addObject:stack(@[label(@"フィルター位相"),_phase],NSUserInterfaceLayoutOrientationHorizontal,8)];
    for (NSUInteger i=0;i<titles.count;++i) {
        NSTextField *field=[NSTextField textFieldWithString:defaults[i]];
        [field.widthAnchor constraintEqualToConstant:66].active=YES;
        [fields addObject:field];
        [rows addObject:stack(@[label(titles[i]),field,label(limits[i])],NSUserInterfaceLayoutOrientationHorizontal,8)];
    }
    _impulseButton=button(@"補正IRを選ぶ…",self,@selector(chooseImpulse:));
    [rows addObject:stack(@[_impulseButton,button(@"解除",self,@selector(clearImpulse:))],
                          NSUserInterfaceLayoutOrientationHorizontal,5)];
    [rows addObject:_dither];
    [rows addObject:stack(@[_mono,_swap,_invert],NSUserInterfaceLayoutOrientationHorizontal,5)];
    _fields=[fields copy];
    _view=stack(rows,NSUserInterfaceLayoutOrientationVertical,6);
    return self;
}
- (void)chooseImpulse:(id)sender {
    (void)sender;
    NSOpenPanel *panel=[NSOpenPanel openPanel];
    [panel beginSheetModalForWindow:self.view.window completionHandler:^(NSModalResponse response) {
        if (response!=NSModalResponseOK) return;
        self.impulse=panel.URL;
        self.impulseButton.title=@"補正IRを変更…";
        self.impulseButton.toolTip=panel.URL.path;
    }];
}
- (void)clearImpulse:(id)sender {
    (void)sender;
    self.impulse=nil;
    self.impulseButton.title=@"補正IRを選ぶ…";
    self.impulseButton.toolTip=nil;
}
- (PCMProfile)profile {
    double values[9];
    for (unsigned i=0;i<9;++i) {
        NSScanner *scanner=[NSScanner scannerWithString:self.fields[i].stringValue];
        double value;
        if (![scanner scanDouble:&value] || !scanner.isAtEnd || !isfinite(value)) value=NAN;
        values[i]=value;
    }
    double taps=values[2];
    return (PCMProfile){values[0],values[1],values[3],values[4],values[5],values[6],values[7],values[8],
        taps>=32 && taps<=256 && floor(taps)==taps ? (unsigned)taps : 0,
        (unsigned)self.phase.indexOfSelectedItem,self.mono.state==NSControlStateValueOn,
        self.swap.state==NSControlStateValueOn,self.invert.state==NSControlStateValueOn};
}
- (NSDictionary *)preferences {
    return @{@"Fields":[self.fields valueForKey:@"stringValue"],@"Phase":@(self.phase.indexOfSelectedItem),
             @"Dither":@(self.dither.state==NSControlStateValueOn),@"Mono":@(self.mono.state),
             @"Swap":@(self.swap.state),@"Invert":@(self.invert.state),@"Impulse":self.impulse.path ?: @""};
}
- (void)restore:(NSDictionary *)preferences {
    NSArray *fields=preferences[@"Fields"];
    if (![fields isKindOfClass:[NSArray class]] || fields.count!=self.fields.count) return;
    for (NSUInteger i=0;i<fields.count;++i)
        if ([fields[i] isKindOfClass:[NSString class]]) self.fields[i].stringValue=fields[i];
    NSInteger phase=[preferences[@"Phase"] integerValue];
    if (phase>=0 && phase<self.phase.numberOfItems) [self.phase selectItemAtIndex:phase];
    self.dither.state=[preferences[@"Dither"] boolValue];
    self.mono.state=[preferences[@"Mono"] boolValue];
    self.swap.state=[preferences[@"Swap"] boolValue];
    self.invert.state=[preferences[@"Invert"] boolValue];
    NSString *path=preferences[@"Impulse"];
    if ([path isKindOfClass:[NSString class]] && path.length) {
        self.impulse=[NSURL fileURLWithPath:path];
        self.impulseButton.title=@"補正IRを変更…";
        self.impulseButton.toolTip=path;
    }
}
@end

@interface PlayerWindow : NSWindow
@end
@implementation PlayerWindow
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return YES; }
@end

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
@property NSArray<Settings *> *settings;
@property ResponseView *graph,*frequency;
@property NSURL *url;
@property Session *session;
@property BOOL terminating;
@property NSTimeInterval finalLampDeadline;
@end

@implementation Studio
- (void)applicationDidFinishLaunching:(NSNotification *)note {
    (void)note;
    self.settings=@[[Settings new],[Settings new]];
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
    NSUserDefaults *defaults=[NSUserDefaults standardUserDefaults];
    [self.settings[0] restore:[defaults dictionaryForKey:@"ProfileA"]];
    [self.settings[1] restore:[defaults dictionaryForKey:@"ProfileB"]];
    NSInteger savedRate=[defaults integerForKey:@"RateIndex"];
    if (savedRate>=0 && savedRate<self.rate.numberOfItems) [self.rate selectItemAtIndex:savedRate];
    NSInteger savedTransfer=[defaults integerForKey:@"TransferIndex"];
    if (savedTransfer>=0 && savedTransfer<self.transfer.numberOfItems) [self.transfer selectItemAtIndex:savedTransfer];
    if ([defaults objectForKey:@"Match"]) self.match.state=[defaults boolForKey:@"Match"];
    self.panel=[[FrontPanel alloc] initWithFrame:NSMakeRect(0,0,1050,273)];
    self.panel.volume.target=self;
    self.panel.volume.action=@selector(volumeChanged:);
    if ([defaults objectForKey:@"VolumeDB"]) self.panel.volume.decibels=[defaults doubleForKey:@"VolumeDB"];
    self.panel.trimKnob.target=self;
    self.panel.trimKnob.action=@selector(vuTrimChanged:);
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
    self.detailStatus=label(@"");
    self.graph=[ResponseView new];
    self.frequency=[ResponseView new];
    NSButton *preview=button(@"応答を表示",self,@selector(preview:));
    self.profileButton=panelButton(@"比較", @"A",self,@selector(toggleProfile:));
    NSStackView *controls=stack(@[self.openButton,self.startButton,self.stopButton,self.profileButton,
        panelButton(@"設定", @"⋯",self,@selector(showSettings:))],NSUserInterfaceLayoutOrientationHorizontal,7);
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
    controls.translatesAutoresizingMaskIntoConstraints=NO;
    [self.panel addSubview:controls];
    [NSLayoutConstraint activateConstraints:@[
        [controls.leadingAnchor constraintEqualToAnchor:self.panel.leadingAnchor constant:714],
        [controls.bottomAnchor constraintEqualToAnchor:self.panel.bottomAnchor constant:-28]
    ]];
    for (NSView *v in @[self.graph,self.frequency,self.detailStatus]) {
        [v.widthAnchor constraintEqualToConstant:660].active=YES;
    }
    [self.graph.heightAnchor constraintEqualToConstant:56].active=YES;
    [self.frequency.heightAnchor constraintEqualToConstant:56].active=YES;
    self.settingsWindow=[[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,696,540)
        styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable backing:NSBackingStoreBuffered defer:NO];
    self.settingsWindow.title=@"DSDAC Studio — 詳細設定";
    self.settingsWindow.releasedWhenClosed=NO;
    self.settingsWindow.contentView=details;
    [self.settingsWindow setContentSize:details.fittingSize];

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
    if (self.panel.nativeDSD) {
        self.panel.transport=@"DSD 再生中";
    } else {
        BOOL paused=atomic_load(&session->paused);
        self.panel.transport=paused ? @"一時停止" : (self.selection.selectedSegment ? @"再生中 · B" : @"再生中 · A");
        unsigned lamps=atomic_load_explicit(&session->lamps,memory_order_relaxed);
        self.panel.peakMask=lamps&3u;
        self.panel.clipMask=(lamps>>2)&3u;
        self.panel.overMask=(lamps>>4)&3u;
        self.panel.leftVU=atomic_load(&session->meterTenths[0])/10.0;
        self.panel.rightVU=atomic_load(&session->meterTenths[1])/10.0;
        self.panel.progress=atomic_load(&session->positionPermille)/1000.0;
        self.startButton.engraving=paused ? @"▶" : @"Ⅱ";
        self.startButton.title=paused ? @"再開" : @"一時停止";
        self.startButton.enabled=YES;
    }
    [self.panel setNeedsDisplay:YES];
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
    unsigned rate=self.rate.indexOfSelectedItem ? outputRate(self.rate.indexOfSelectedItem,44100) : 96000;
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
    Session *session=calloc(1,sizeof *session);
    if (!session) return;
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
    self.openButton.enabled=self.startButton.enabled=NO;
    self.stopButton.enabled=YES;
    BOOL dsd=[url.pathExtension.lowercaseString isEqualToString:@"dsf"];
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
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{ @autoreleasepool {
        NSString *message=nil;
        BOOL completed=NO;
        if (dsd) {
            int result=playDSFFileWhileRunning(firmware.fileSystemRepresentation,url,keepPlaying,started,session);
            completed=result==0 && !atomic_load(&session->stop);
            message=atomic_load(&session->stop) ? @"停止しました。" :
                result ? @"DSFを再生できませんでした。ステレオのDSD64/128とUSB接続を確認してください。" :
                @"ネイティブDSDの再生が完了しました。";
        } else {
            double sourceRate=0;
            NSData *data=decode(url,&sourceRate,&message);
            unsigned rate=outputRate(rateIndex,sourceRate);
            session->rate=rate;
            session->vu=vuCalibration(rate);
            if (data && !atomic_load(&session->stop)) {
                if (ceil(data.length/8.0*rate/sourceRate)>PCMMaxOutputFrames) {
                    message=[NSString stringWithFormat:@"%.1f kHzでの再生は約%.0f分までです。出力レートを下げるか、短い音源を選んでください。",
                             rate/1000.0,floor(PCMMaxOutputFrames/(double)rate/60)];
                } else {
                    session->pcm[0]=pcmProcessWhile(data.bytes,data.length/8,sourceRate,rate,a,sessionRunning,session);
                    if (!atomic_load(&session->stop))
                        session->pcm[1]=pcmProcessWhile(data.bytes,data.length/8,sourceRate,rate,b,sessionRunning,session);
                }
            }
            if (session->pcm[0].samples && session->pcm[1].samples && !atomic_load(&session->stop) &&
                applyImpulse(&session->pcm[0],impulseA,rate,session,&message) &&
                applyImpulse(&session->pcm[1],impulseB,rate,session,&message) && !atomic_load(&session->stop)) {
                double levelA=rms(session->pcm[0]),levelB=rms(session->pcm[1]);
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
                int result=playDACWithTransferProfile(firmware.fileSystemRepresentation,rate,render,running,started,session,transfer);
                completed=result==0 && !atomic_load(&session->stop);
                message=atomic_load(&session->stop) ? @"停止しました。" :
                    result ? @"USB再生を完了できませんでした。接続と、ほかのアプリでの再生を確認してください。" : metrics;
            } else if (!message) {
                message=atomic_load(&session->stop) ? @"停止しました。" : @"設定値または変換後の音源サイズを確認してください。";
            }
        }
        free(session->pcm[0].samples);
        free(session->pcm[1].samples);
        dispatch_async(dispatch_get_main_queue(), ^{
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
        });
    }});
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
