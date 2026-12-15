#include "../src/monitor-meter.h"
#include <assert.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>

// BS.1770 integrated loudness of 100 ms block powers: 400 ms momentary
// blocks, absolute -70 LUFS gate, then relative -10 LU gate.
static double exactIntegrated(const double *powers,size_t count) {
    static double momentary[1000];
    size_t n=0;
    for (size_t i=3;i<count;++i) momentary[n++]=(powers[i]+powers[i-1]+powers[i-2]+powers[i-3])/4;
    double total=0;
    size_t blocks=0;
    for (size_t i=0;i<n;++i) if (momentary[i]>pow(10,(-70+.691)/10)) { total+=momentary[i]; ++blocks; }
    if (!blocks) return -100;
    const double relative=total/blocks/10;
    total=0; blocks=0;
    for (size_t i=0;i<n;++i) if (momentary[i]>pow(10,(-70+.691)/10) && momentary[i]>relative) { total+=momentary[i]; ++blocks; }
    return blocks ? 10*log10(total/blocks)-.691 : -100;
}

static MonitorMeter meter(void) {
    return (MonitorMeter){.calibration=vuCalibration(48000),.rate=48000};
}

int main(void) {
    const unsigned frames=24000;
    float *samples=malloc(frames*2*sizeof(float));
    float *copy=malloc(frames*2*sizeof(float));
    assert(samples && copy);
    for (unsigned i=0;i<frames;++i) {
        samples[i*2]=(float)(pow(10,-18.0/20)*sin(2*M_PI*1000*i/48000));
        samples[i*2+1]=(float)(pow(10,-30.0/20)*sin(2*M_PI*1000*i/48000));
    }
    memcpy(copy,samples,frames*2*sizeof(float));
    MonitorMeter vu=meter();
    MonitorReading read=monitorMeasure(&vu,samples,samples+1,frames,2,0,VUReferenceDBFS,false);
    assert(read.signal && abs(read.vuTenths[0])<=1 && abs(read.vuTenths[1]+120)<=1);
    assert(!read.peakMask && !read.clipMask && !read.overMask);
    assert(abs(read.sampleLevelTenths[0]+180)<=2 && abs(read.sampleLevelTenths[1]+300)<=2);
    vu=meter();
    read=monitorMeasure(&vu,samples,samples+1,frames,2,-6,VUAlternateReferenceDBFS,true);
    assert(abs(read.vuTenths[0]+40)<=1 && abs(read.vuTenths[1]+160)<=1);
    assert(!memcmp(copy,samples,frames*2*sizeof(float)));

    for (unsigned i=0;i<frames;++i) {
        samples[i*2]=(float)(1.05*sin((i%4)*M_PI/2+M_PI/4));
        samples[i*2+1]=i ? 0 : 1;
    }
    vu=meter();
    read=monitorMeasure(&vu,samples,samples+1,2048,2,-30,VUReferenceDBFS,false);
    assert(read.peakMask==2 && read.clipMask==2 && read.overMask==0);
    vu=meter();
    read=monitorMeasure(&vu,samples,samples+1,2048,2,-30,VUReferenceDBFS,true);
    assert((read.overMask&1)==1 && read.clipMask==2 && read.peakMask==3 && read.samplePeakMask==2);
    MonitorMeter flash=meter();
    float impulse=1;
    read=monitorMeasure(&flash,&impulse,NULL,1,1,0,VUReferenceDBFS,false);
    assert(read.peakMask==1 && read.clipMask==1);
    read=monitorMeasure(&flash,NULL,NULL,3840-1,1,0,VUReferenceDBFS,false);
    assert(read.peakMask==1 && read.clipMask==1);
    read=monitorMeasure(&flash,NULL,NULL,1,1,0,VUReferenceDBFS,false);
    assert(!read.peakMask && !read.clipMask);
    for (unsigned i=0;i<5;++i) read=monitorMeasure(&vu,NULL,NULL,frames,1,0,VUReferenceDBFS,true);
    assert(!read.signal && !read.clipMask && !read.peakMask && !read.overMask);
    vu=meter();
    for (unsigned i=0;i<frames;++i) samples[2*i]=i%2 ? 0.00002f : -0.00002f;
    read=monitorMeasure(&vu,samples,NULL,frames,2,12,VUReferenceDBFS,false);
    assert(!read.signal);
    for (unsigned i=0;i<frames;++i) samples[2*i]=i%2 ? 0.0002f : -0.0002f;
    read=monitorMeasure(&vu,samples,NULL,1024,2,-30,VUReferenceDBFS,false);
    assert(read.signal);
    read=monitorMeasure(&vu,NULL,NULL,12000,1,0,VUReferenceDBFS,false);
    assert(read.signal);
    read=monitorMeasure(&vu,NULL,NULL,8000,1,0,VUReferenceDBFS,false);
    assert(!read.signal);
    const unsigned rates[]={44100,48000,96000,192000};
    for (unsigned index=0;index<sizeof rates/sizeof *rates;++index) {
        unsigned rate=rates[index];
        MonitorMeter untrimmed={.calibration=vuCalibration(rate),.rate=rate};
        MonitorMeter trimmed=untrimmed;
        unsigned period=rate*MonitorPeakWindowMS/1000;
        float left=-.5f,right=.25f;
        MonitorReading normal=monitorMeasure(&untrimmed,NULL,NULL,period-1,1,0,VUReferenceDBFS,false);
        MonitorReading adjusted=monitorMeasure(&trimmed,NULL,NULL,period-1,1,12,VUAlternateReferenceDBFS,true);
        assert(normal.sampleLevelTenths[0]==-1000 && adjusted.sampleLevelTenths[1]==-1000);
        normal=monitorMeasure(&untrimmed,&left,&right,1,1,0,VUReferenceDBFS,false);
        adjusted=monitorMeasure(&trimmed,&left,&right,1,1,12,VUAlternateReferenceDBFS,true);
        assert(normal.sampleLevelTenths[0]==-60 && normal.sampleLevelTenths[1]==-120);
        assert(!memcmp(normal.sampleLevelTenths,adjusted.sampleLevelTenths,sizeof normal.sampleLevelTenths));
        normal=monitorMeasure(&untrimmed,NULL,NULL,period-1,1,0,VUReferenceDBFS,false);
        assert(normal.sampleLevelTenths[0]==-60);
        left=.125f;
        normal=monitorMeasure(&untrimmed,&left,NULL,1,1,0,VUReferenceDBFS,false);
        assert(normal.sampleLevelTenths[0]==-181 && normal.sampleLevelTenths[1]==-1000);
        normal=monitorMeasure(&untrimmed,NULL,NULL,period,1,0,VUReferenceDBFS,false);
        assert(normal.sampleLevelTenths[0]==-1000 && normal.sampleLevelTenths[1]==-1000);
    }
    MonitorMeter loudness=meter();
    for (unsigned i=0;i<frames;++i) {
        float value=(float)(pow(10,-23.0/20)*sin(2*M_PI*1000*i/48000));
        samples[2*i]=samples[2*i+1]=value;
    }
    for (unsigned block=0;block<8;++block) read=monitorMeasure(&loudness,samples,samples+1,frames,2,0,-18,false);
    assert(abs(read.rmsTenths[0]+230)<=1);
    assert(abs(read.momentaryTenths+230)<=2 && abs(read.shortTermTenths+230)<=2 && abs(read.integratedTenths+230)<=2);
    monitorResetLoudness(&loudness);
    read=monitorMeasure(&loudness,NULL,NULL,4800,1,0,-18,false);
    assert(read.integratedTenths==MonitorLevelFloor);

    // The rate changes in place mid-window (192 kHz to 44.1 kHz): the windows
    // start over at the new rate, so the next 20 ms window still completes.
    {
        MonitorMeter change={.calibration=vuCalibration(192000),.rate=192000};
        monitorMeasure(&change,NULL,NULL,3000,1,0,VUReferenceDBFS,false);
        change.rate=44100;
        float half=.5f;
        read=monitorMeasure(&change,&half,NULL,1,1,0,VUReferenceDBFS,false);
        read=monitorMeasure(&change,NULL,NULL,882-1,1,0,VUReferenceDBFS,false);
        assert(read.sampleLevelTenths[0]==-60);
        // The signal hold does not carry over from the old rate: after a
        // 192 kHz signal, 0.4 s of silence at 44.1 kHz clears it.
        float loud[2048];
        for (unsigned i=0;i<2048;++i) loud[i]=i%2 ? .5f : -.5f;
        MonitorMeter hold={.calibration=vuCalibration(192000),.rate=192000};
        read=monitorMeasure(&hold,loud,NULL,2048,1,0,VUReferenceDBFS,false);
        assert(read.signal);
        hold.rate=44100;
        read=monitorMeasure(&hold,NULL,NULL,44100*4/10,1,0,VUReferenceDBFS,false);
        assert(!read.signal);
        // Without a rate nothing is measured and nothing breaks.
        change.rate=0;
        read=monitorMeasure(&change,&half,NULL,1,1,0,VUReferenceDBFS,false);
        assert(read.sampleLevelTenths[0]==MonitorLevelFloor && read.integratedTenths==MonitorLevelFloor);
    }

    // Peak maxima since the reset; a reset clears them and puts the lamps out.
    {
        MonitorMeter peaks=meter();
        static float tone[4800*2];
        for (unsigned i=0;i<4800;++i) tone[2*i]=tone[2*i+1]=(float)(0.85*sin(2*M_PI*997*i/48000));   // about -1.4 dB
        read=monitorMeasure(&peaks,tone,tone+1,4800,2,0,VUReferenceDBFS,false);
        assert(abs(read.maxSamplePeakTenths+14)<=1 && read.maxTruePeakTenths==MonitorLevelFloor);
        read=monitorMeasure(&peaks,tone,tone+1,4800,2,0,VUReferenceDBFS,true);
        assert(read.maxTruePeakTenths>=read.maxSamplePeakTenths-1 && read.maxTruePeakTenths<=-12);
        float hit[2]={1,1};
        read=monitorMeasure(&peaks,hit,hit+1,1,2,0,VUReferenceDBFS,true);
        assert(read.clipMask==3 && read.maxSamplePeakTenths==0);
        monitorResetPeaks(&peaks);
        read=monitorMeasure(&peaks,NULL,NULL,480,1,0,VUReferenceDBFS,true);
        assert(!read.peakMask && !read.clipMask && !read.overMask && !read.samplePeakMask);
        assert(read.maxSamplePeakTenths==MonitorLevelFloor && read.maxTruePeakTenths==MonitorLevelFloor);
    }

    // A restart after a pause starts the movement over and keeps the records.
    {
        MonitorMeter paused=meter();
        static float tone[48000*2];
        for (unsigned i=0;i<48000;++i) tone[2*i]=tone[2*i+1]=(float)(pow(10,-20.0/20)*sin(2*M_PI*997*i/48000));
        MonitorReading before=monitorMeasure(&paused,tone,tone+1,48000,2,0,VUReferenceDBFS,true);
        assert(before.integratedTenths>MonitorLevelFloor && before.maxSamplePeakTenths>MonitorLevelFloor);
        monitorRestart(&paused);
        read=monitorMeasure(&paused,NULL,NULL,480,1,0,VUReferenceDBFS,true);
        assert(read.integratedTenths==before.integratedTenths);
        assert(read.maxSamplePeakTenths==before.maxSamplePeakTenths && read.maxTruePeakTenths==before.maxTruePeakTenths);
        assert(read.vuTenths[0]==-600 && read.momentaryTenths==MonitorLevelFloor && !read.signal);
    }

    // Relative gate: quiet programme sitting just above the -10 LU threshold
    // must count. Sweep the quiet level across the threshold and compare with
    // the exact BS.1770 computation.
    {
        static MonitorLoudness gate;
        static double powers[520];
        for (double quiet=-40;quiet<=-30;quiet+=.0131) {
            memset(&gate,0,sizeof gate);
            gate.momentary=gate.shortTerm=gate.integrated=MonitorLevelFloor;
            size_t count=0;
            for (unsigned i=0;i<60;++i) powers[count++]=pow(10,(-20+.691)/10);
            for (unsigned i=0;i<450;++i) powers[count++]=pow(10,(quiet+.691)/10);
            for (size_t i=0;i<count;++i) monitorLoudnessBlock(&gate,powers[i]);
            int expected=(int)lround(10*exactIntegrated(powers,count));
            if (abs(gate.integrated-expected)>1) {
                fprintf(stderr,"gate: quiet %.4f LUFS: %d, expected %d\n",quiet,gate.integrated,expected);
                return 1;
            }
        }
    }

    MonitorMeter ppm=meter();
    for (unsigned i=0;i<frames;++i) samples[2*i]=1;
    read=monitorMeasure(&ppm,samples,NULL,480,2,0,-18,false);
    assert(abs(read.ppmTenths[0]+19)<=1);
    read=monitorMeasure(&ppm,samples,NULL,frames,2,0,-18,false);
    assert(read.ppmTenths[0]==0);
    read=monitorMeasure(&ppm,NULL,NULL,134400,1,0,-18,false);
    assert(abs(read.ppmTenths[0]+240)<=1);
    free(samples);
    free(copy);
}
