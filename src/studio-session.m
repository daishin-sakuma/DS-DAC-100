#import "studio-session.h"
#import <AudioToolbox/AudioToolbox.h>
#include <math.h>

static const unsigned rates[]={44100,48000,88200,96000,176400,192000};
// Lamps light at -1 dBFS (sample peak) or dBTP (true peak).
static const double peakWarning=0.8912509381337456;

unsigned studioOutputRate(NSInteger choice,double inputRate) {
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

bool sessionContinues(void *context) { return !atomic_load(&((Session *)context)->stop); }

int sessionKeepPlaying(void *context) {
    Session *s=context;
    return !atomic_load(&s->stop);
}
int sessionPlaying(void *context) {
    Session *s=context;
    return !atomic_load(&s->stop) && s->cursor<s->pcm[0].frames;
}
void sessionStarted(void *context,int ok) {
    Session *s=context;
    atomic_store(&s->started,ok ? 1 : -1);
}
static double randomUnit(uint32_t *state) {
    *state=*state*1664525u+1013904223u;
    return (*state>>8)/16777216.0;
}

void sessionRender(void *context,float *output,unsigned frames) {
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

NSData *studioDecodeFile(NSURL *url,double *rate,NSString **message) {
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

BOOL studioApplyImpulse(PCMResult *pcm,NSURL *url,unsigned rate,void *session,NSString **message) {
    if (!url) return YES;
    double sourceRate;
    NSData *data=studioDecodeFile(url,&sourceRate,message);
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
    BOOL ok=ir.samples && pcmConvolveWhile(pcm,&ir,lead,sessionContinues,session);
    free(ir.samples);
    if (!ok && sessionContinues(session)) *message=@"補正IRを適用できませんでした。";
    return ok;
}

double studioProgrammeRMS(PCMResult result) {
    double sum=0;
    for (size_t i=0;i<result.frames*2;++i) {
        double x=result.samples[i]; sum+=x*x;
    }
    return sqrt(sum/(2*result.frames));
}