#include "../src/monitor-meter.h"
#include <assert.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>

// BS.1770 integrated loudness computed exactly from 100 ms block powers: the
// momentary values (4 blocks), the absolute -70 LUFS gate, then the relative gate.
static double referenceIntegrated(const double *powers,size_t count) {
    double total=0,gated=0;
    size_t blocks=0,passed=0;
    for (size_t j=3;j<count;++j) {
        double m=(powers[j]+powers[j-1]+powers[j-2]+powers[j-3])/4;
        if (10*log10(m)-.691>-70) {total+=m;++blocks;}
    }
    double relative=total/blocks/10;
    for (size_t j=3;j<count;++j) {
        double m=(powers[j]+powers[j-1]+powers[j-2]+powers[j-3])/4;
        if (10*log10(m)-.691>-70 && m>relative) {gated+=m;++passed;}
    }
    return 10*log10(gated/passed)-.691;
}
static double blockPower(double lufs) { return pow(10,(lufs+.691)/10); }

// A tone of `seconds` at `db` dBFS (stereo, same both sides), then silence, in
// buffers of `buffer` frames; returns the highest PPM reading seen and leaves
// the meter running.
static MonitorMeter ppmMeter(unsigned rate) { MonitorMeter m={0}; m.rate=rate; return m; }
static double ppmBurst(MonitorMeter *m,double freq,double db,double seconds,double after,unsigned buffer,double phase) {
    const unsigned rate=m->rate;
    const size_t total=(size_t)llround((seconds+after)*rate), tone=(size_t)llround(seconds*rate);
    float *x=malloc(sizeof(float)*2*buffer);
    double highest=-1000;
    for (size_t done=0;done<total;done+=buffer) {
        const size_t n=total-done<buffer ? total-done : buffer;
        for (size_t i=0;i<n;++i) {
            const size_t k=done+i;
            x[2*i]=x[2*i+1]=k<tone ? (float)(pow(10,db/20)*sin(2*M_PI*freq*k/rate+phase)) : 0;
        }
        MonitorReading r=monitorMeasure(m,x,x+1,n,2,0,VUReferenceDBFS,false);
        if (r.ppmTenths[0]/10.0>highest) highest=r.ppmTenths[0]/10.0;
    }
    free(x);
    return highest;
}
// IEC 60268-10 Type II: steady 5 kHz reads its level; a 10 ms burst 2 dB and a
// 5 ms burst 4 dB below it (±0.75 dB; held here to ±0.3 dB, whatever the
// burst's phase); 24 dB fall in 2.8 s; and the same at every sample rate.
static void ppmTypeII(void) {
    const unsigned rates[]={44100,48000,96000,192000};
    for (unsigned r=0;r<4;++r) {
        MonitorMeter m=ppmMeter(rates[r]);
        const double steady=ppmBurst(&m,5000,-10,1,0,512,0);
        assert(fabs(steady+10)<=.1);
        // Fall: from the steady reading to 24 dB below it.
        const unsigned step=rates[r]/1000;
        float *quiet=calloc(2*step,sizeof(float));
        double fell=0;
        for (unsigned ms=1;ms<4000;++ms) {
            MonitorReading q=monitorMeasure(&m,quiet,quiet+1,step,2,0,VUReferenceDBFS,false);
            if (q.ppmTenths[0]/10.0<=steady-24) { fell=ms/1000.0; break; }
        }
        free(quiet);
        assert(fabs(fell-2.8)<=.1);
        for (unsigned p=0;p<4;++p) {
            MonitorMeter ten=ppmMeter(rates[r]),five=ppmMeter(rates[r]);
            const double phase=p*M_PI/4;
            const double d10=ppmBurst(&ten,5000,-10,.010,.05,256,phase)-steady;
            const double d5=ppmBurst(&five,5000,-10,.005,.05,256,phase)-steady;
            assert(fabs(d10+2)<=.3 && fabs(d5+4)<=.3);
        }
        // Flat across the band: the PPM follows the waveform between samples,
        // so a high tone whose samples miss its crests still reads its level.
        const double tones[]={50,1000,10000,rates[r]/3.0};
        for (unsigned t=0;t<4;++t) {
            MonitorMeter flat=ppmMeter(rates[r]);
            assert(fabs(ppmBurst(&flat,tones[t],-10,1,0,512,.3)+10)<=.2);
        }
    }
}
// RMS is time weighted as an RMS meter does it, timed as a VU meter: a steady
// tone reads its level (AES17: a sine reads its peak level), a 300 ms burst
// within 0.05 dB of it (99% of the power), and after the sound stops the
// reading falls 20 dB in 300 ms at every sample rate, steadily, never dropping
// out at once.
static void rmsTimeWeighted(void) {
    const unsigned rates[]={44100,48000,192000};
    for (unsigned r=0;r<3;++r) {
        const unsigned rate=rates[r], buffer=rate/100;
        MonitorMeter m=ppmMeter(rate);
        float *x=calloc(2*buffer,sizeof(float));
        MonitorReading read={0};
        for (unsigned b=0;b<300;++b) {   // 3 s of 997 Hz at -12 dBFS
            for (unsigned i=0;i<buffer;++i) x[2*i]=x[2*i+1]=(float)(pow(10,-12/20.0)*sin(2*M_PI*997*(b*buffer+i)/(double)rate));
            read=monitorMeasure(&m,x,x+1,buffer,2,0,VUReferenceDBFS,false);
        }
        assert(abs(read.rmsTenths[0]+120)<=1);
        memset(x,0,sizeof(float)*2*buffer);
        double previous=read.rmsTenths[0]/10.0;
        for (unsigned b=1;b<=60;++b) {   // 0.6 s of silence, in 10 ms steps
            read=monitorMeasure(&m,x,x+1,buffer,2,0,VUReferenceDBFS,false);
            const double now=read.rmsTenths[0]/10.0;
            assert(fabs((previous-now)-2/3.0)<.12);   // 0.67 dB per 10 ms, every step
            previous=now;
            if (b==30) assert(fabs(now-(-12-20))<.2);   // 20 dB in 300 ms
        }
        assert(fabs(previous-(-12-40))<.2);
        free(x);
        // Bursts after silence: 300 ms reaches 99% of the power, one time
        // constant (300 ms / ln 100) 1 - 1/e of it (2 dB below).
        const double lengths[]={.3,.3/log(100)},expected[]={10*log10(.99),10*log10(1-exp(-1))};
        for (unsigned k=0;k<2;++k) {
            MonitorMeter fresh=ppmMeter(rate);
            const size_t n=(size_t)lround(lengths[k]*rate);
            float *tone=malloc(sizeof(float)*2*n);
            for (size_t i=0;i<n;++i) tone[2*i]=tone[2*i+1]=(float)(pow(10,-12/20.0)*sin(2*M_PI*997*i/(double)rate));
            read=monitorMeasure(&fresh,tone,tone+1,n,2,0,VUReferenceDBFS,false);
            free(tone);
            assert(fabs(read.rmsTenths[0]/10.0-(-12+expected[k]))<.15);
        }
    }
}
// Momentary and short-term loudness move in 10 ms steps, and read as BS.1770
// gives them (a -23 dBFS tone at 997 Hz reads -23 LUFS on both).
static void loudnessDisplayEvery10ms(void) {
    MonitorMeter m=ppmMeter(48000);
    float x[2*480];
    int last=MonitorLevelFloor,changes=0,steps=0;
    // A tone rising 20 dB per second for 2 s, in 10 ms buffers: the momentary
    // value moves about 0.2 dB per 10 ms, so it must change in most buffers,
    // not only once per 100 ms block.
    for (unsigned b=0;b<200;++b) {
        for (unsigned i=0;i<480;++i) {
            const double t=(b*480+i)/48000.0;
            x[2*i]=x[2*i+1]=(float)(pow(10,(-50+20*t)/20)*sin(2*M_PI*997*t));
        }
        MonitorReading r=monitorMeasure(&m,x,x+1,480,2,0,VUReferenceDBFS,false);
        if (b>=40 && r.momentaryTenths!=last) ++changes;
        if (b>=40) ++steps;
        last=r.momentaryTenths;
    }
    assert(changes>steps*8/10);
    MonitorMeter tone=ppmMeter(48000);
    MonitorReading r={0};
    for (unsigned b=0;b<400;++b) {
        for (unsigned i=0;i<480;++i) x[2*i]=x[2*i+1]=(float)(pow(10,-23/20.0)*sin(2*M_PI*997*(b*480+i)/48000.0));
        r=monitorMeasure(&tone,x,x+1,480,2,0,VUReferenceDBFS,false);
    }
    assert(abs(r.momentaryTenths+230)<=1 && abs(r.shortTermTenths+230)<=1 && abs(r.integratedTenths+230)<=1);
}
static MonitorLoudness gateTest;
// Two samples of 0.9 then silence, stereo interleaved.
static float *pair2(void) {
    static float buffer[2*480];
    memset(buffer,0,sizeof buffer);
    buffer[0]=buffer[1]=buffer[2]=buffer[3]=.9f;
    return buffer;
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
    assert(read.signal && abs(read.vuHundredths[0])<=10 && abs(read.vuHundredths[1]+1200)<=10);
    assert(!read.peakMask && !read.clipMask && !read.overMask);
    assert(abs(read.sampleLevelTenths[0]+180)<=2 && abs(read.sampleLevelTenths[1]+300)<=2);
    vu=meter();
    read=monitorMeasure(&vu,samples,samples+1,frames,2,-6,VUAlternateReferenceDBFS,true);
    assert(abs(read.vuHundredths[0]+400)<=10 && abs(read.vuHundredths[1]+1600)<=10);
    assert(abs(read.vuTenths[0]+40)<=1 && abs(read.vuTenths[1]+160)<=1);
    assert(abs(read.vuTenths[0]*10-read.vuHundredths[0])<=5);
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

    // Resetting the integrated value keeps momentary and short-term running.
    for (unsigned block=0;block<8;++block) read=monitorMeasure(&loudness,samples,samples+1,frames,2,0,-18,false);
    monitorResetIntegrated(&loudness);
    read=monitorMeasure(&loudness,samples,samples+1,480,2,0,-18,false);
    assert(abs(read.momentaryTenths+230)<=2 && abs(read.shortTermTenths+230)<=2);
    assert(read.integratedTenths==MonitorLevelFloor);

    // A restart after a pause (the driver's meter) starts the movement over
    // and keeps the records: integrated loudness, range, time and maxima.
    {
        MonitorMeter *paused=calloc(1,sizeof *paused);
        paused->rate=48000;
        enum { Seconds=5 };
        float *tone=malloc(sizeof(float)*2*48000*Seconds);
        for (unsigned i=0;i<48000*Seconds;++i) tone[2*i]=tone[2*i+1]=(float)(pow(10,-20.0/20)*sin(2*M_PI*997*i/48000)*(i<48000*3 ? 1 : .5));
        MonitorReading before=monitorMeasure(paused,tone,tone+1,48000*Seconds,2,0,VUReferenceDBFS,true);
        assert(before.integratedTenths>MonitorLevelFloor && before.maxSamplePeakTenths>MonitorLevelFloor);
        assert(before.loudnessRangeTenths>=0 && before.measuredSeconds>4.99);
        monitorRestart(paused);
        MonitorReading after=monitorMeasure(paused,NULL,NULL,480,1,0,VUReferenceDBFS,true);
        assert(after.integratedTenths==before.integratedTenths && after.loudnessRangeTenths==before.loudnessRangeTenths);
        assert(after.maxSamplePeakTenths==before.maxSamplePeakTenths && after.maxTruePeakTenths==before.maxTruePeakTenths);
        assert(fabs(after.measuredSeconds-before.measuredSeconds-.01)<1e-9);
        assert(after.vuHundredths[0]==-6000 && after.vuTenths[0]==-600 && after.momentaryTenths==MonitorLevelFloor);
        assert(after.rmsTenths[0]==MonitorLevelFloor && after.ppmTenths[0]==MonitorLevelFloor && !after.signal && !after.peakMask);
        // Measuring carries on from silence: the same tone reads as after a new start.
        MonitorMeter *fresh=calloc(1,sizeof *fresh);
        fresh->rate=48000;
        MonitorReading resumed=monitorMeasure(paused,tone,tone+1,48000,2,0,VUReferenceDBFS,true);
        MonitorReading started=monitorMeasure(fresh,tone,tone+1,48000,2,0,VUReferenceDBFS,true);
        assert(resumed.momentaryTenths==started.momentaryTenths && resumed.vuHundredths[0]==started.vuHundredths[0]);
        assert(resumed.rmsTenths[0]==started.rmsTenths[0] && resumed.ppmTenths[0]==started.ppmTenths[0]);
        free(tone); free(paused); free(fresh);
    }

    // Relative gate: quiet programme sitting just above the gate must count.
    // Sweep the quiet level across many positions relative to the threshold
    // and compare with the exact computation.
    static double powers[600];
    for (unsigned quietBlocks=150;quietBlocks<=450;quietBlocks+=150) {
        for (double quiet=-40;quiet<=-30;quiet+=.0131) {
            memset(&gateTest,0,sizeof gateTest);
            gateTest.momentary=gateTest.shortTerm=gateTest.integrated=MonitorLevelFloor;
            size_t count=0;
            for (unsigned i=0;i<60;++i) powers[count++]=blockPower(-20);
            for (unsigned i=0;i<quietBlocks;++i) powers[count++]=blockPower(quiet);
            for (size_t i=0;i<count;++i) monitorLoudnessBlock(&gateTest,powers[i]);
            int expected=(int)lround(10*referenceIntegrated(powers,count));
            if (abs(gateTest.integrated-expected)>1) {
                fprintf(stderr,"gate: quiet %.4f LUFS x%u: %d, expected %d\n",quiet,quietBlocks,gateTest.integrated,expected);
                return 1;
            }
        }
    }
    // Blocks spread over the whole range (the gate then lands in every part
    // of the group totals): the result matches the exact computation.
    {
        static double spread[3000];
        unsigned seed=12345;
        memset(&gateTest,0,sizeof gateTest);
        gateTest.integrated=MonitorLevelFloor;
        for (size_t i=0;i<3000;++i) {
            seed=seed*1103515245+12345;
            const double lufs=-75+85.0*((seed>>8)&0xffff)/65535.0;   // -75 to +10 LUFS
            spread[i]=blockPower(lufs);
            monitorLoudnessBlock(&gateTest,spread[i]);
            if (i>=3 && i%97==0) {
                int expected=(int)lround(10*referenceIntegrated(spread,i+1));
                if (abs(gateTest.integrated-expected)>1) {
                    fprintf(stderr,"spread: block %zu: %d, expected %d\n",i,gateTest.integrated,expected);
                    return 1;
                }
            }
        }
    }
    // Loudness range (EBU Tech 3342) against the exact computation: short-term
    // values (mean of the last 30 blocks) above -70 LUFS and above 20 LU below
    // their power mean, 95th minus 10th percentile.
    {
        static double blocks[2400], st[2400];
        unsigned seed=777;
        memset(&gateTest,0,sizeof gateTest);
        gateTest.integrated=MonitorLevelFloor;
        gateTest.range=-1;
        size_t n=0;
        for (size_t i=0;i<2400;++i) {
            seed=seed*1103515245+12345;
            // Sections of different loudness, so the range is wide.
            const double base=(i/300)%2 ? -28 : -16;
            blocks[i]=blockPower(base+6.0*((seed>>8)&0xffff)/65535.0-3);
            monitorLoudnessBlock(&gateTest,blocks[i]);
            if (i>=29) {
                double sum=0;
                for (size_t k=i-29;k<=i;++k) sum+=blocks[k];
                st[n++]=sum/30;
            }
        }
        // Exact: gate, sort, percentiles by rank (ceil of p x count).
        static double kept[2400];
        double total=0; size_t m=0;
        for (size_t i=0;i<n;++i) if (st[i]>blockPower(-70)) { total+=st[i]; ++m; }
        const double gate=10*log10(total/m)-.691-20;
        size_t k=0;
        for (size_t i=0;i<n;++i) { double l=10*log10(st[i])-.691; if (st[i]>blockPower(-70) && l>=gate) kept[k++]=l; }
        for (size_t i=1;i<k;++i) for (size_t j=i;j>0 && kept[j-1]>kept[j];--j) { double t=kept[j]; kept[j]=kept[j-1]; kept[j-1]=t; }
        const double low=kept[(size_t)ceil(.10*k)-1], high=kept[(size_t)ceil(.95*k)-1];
        const int expected=(int)lround(10*(high-low));
        if (abs(gateTest.range-expected)>1) { fprintf(stderr,"LRA %d, expected %d\n",gateTest.range,expected); return 1; }
        assert(expected>80);   // the sections differ by 12 LU
    }

    // LRA and measured time through the meter: a steady tone has almost no
    // range, and the time counts from the reset.
    {
        MonitorMeter range=meter();
        static float steady[48000*2];
        for (unsigned i=0;i<48000;++i) steady[2*i]=steady[2*i+1]=(float)(.1*sin(2*M_PI*997*i/48000));
        for (unsigned k=0;k<8;++k) read=monitorMeasure(&range,steady,steady+1,48000,2,0,VUReferenceDBFS,false);
        assert(read.loudnessRangeTenths>=0 && read.loudnessRangeTenths<=2);
        assert(fabs(read.measuredSeconds-8)<.01);
        monitorResetIntegrated(&range);
        read=monitorMeasure(&range,steady,steady+1,24000,2,0,VUReferenceDBFS,false);
        assert(fabs(read.measuredSeconds-.5)<.01 && read.loudnessRangeTenths==-1);
    }

    // The reviewer's case: threshold -40.0718 LUFS, quiet blocks at -40.0500.
    {
        double quietPower=blockPower(-40.05);
        // Loud blocks chosen so the relative threshold lands at -40.0718 LUFS.
        double target=blockPower(-30.0718);
        size_t quietCount=400;
        double loudPower=(target*(quietCount+60)-quietPower*quietCount)/60;
        memset(&gateTest,0,sizeof gateTest);
        gateTest.integrated=MonitorLevelFloor;
        size_t count=0;
        for (unsigned i=0;i<63;++i) powers[count++]=loudPower;
        for (size_t i=0;i<quietCount+3;++i) powers[count++]=quietPower;
        for (size_t i=0;i<count;++i) monitorLoudnessBlock(&gateTest,powers[i]);
        int expected=(int)lround(10*referenceIntegrated(powers,count));
        assert(abs(gateTest.integrated-expected)<=1);
    }

    // A single full-scale sample at the start of a 40 ms buffer reaches the
    // PEAK reading although a silent window completes after it.
    {
        MonitorMeter single=meter();
        float *burst=calloc(1920,sizeof(float));
        assert(burst);
        burst[0]=1;
        read=monitorMeasure(&single,burst,NULL,1920,1,0,VUReferenceDBFS,false);
        assert(read.clipMask&1);
        assert(read.sampleLevelTenths[0]==0);
        free(burst);
    }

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

    // Peak maxima since the reset, and the true-peak warning level.
    {
        MonitorMeter peaks=meter();
        static float tone[4800*2];
        for (unsigned i=0;i<4800;++i) tone[2*i]=tone[2*i+1]=(float)(0.85*sin(2*M_PI*997*i/48000));   // about -1.4 dB
        read=monitorMeasure(&peaks,tone,tone+1,4800,2,0,VUReferenceDBFS,false);
        assert(abs(read.maxSamplePeakTenths+14)<=1 && read.maxTruePeakTenths==MonitorLevelFloor);
        assert(!read.peakMask);                                   // below -1 dBFS
        read=monitorMeasure(&peaks,tone,tone+1,4800,2,0,VUReferenceDBFS,true);
        assert(read.maxTruePeakTenths>=read.maxSamplePeakTenths-1 && read.maxTruePeakTenths<=-12);
        assert(!read.peakMask);                                   // below -1 dBTP
        peaks.truePeakWarning=pow(10,-2.0/20);                    // -2 dBTP
        read=monitorMeasure(&peaks,tone,tone+1,4800,2,0,VUReferenceDBFS,true);
        assert(read.peakMask==3 && !read.overMask);
        // A reset clears both; silence afterwards adds nothing (the true peak
        // filter still rings out the last few samples, so let it settle).
        monitorMeasure(&peaks,NULL,NULL,480,1,0,VUReferenceDBFS,true);
        monitorResetPeaks(&peaks);
        read=monitorMeasure(&peaks,NULL,NULL,480,1,0,VUReferenceDBFS,true);
        assert(read.maxSamplePeakTenths==MonitorLevelFloor && read.maxTruePeakTenths==MonitorLevelFloor);
        // With TP off there is no true-peak maximum.
        read=monitorMeasure(&peaks,tone,tone+1,4800,2,0,VUReferenceDBFS,false);
        assert(read.maxTruePeakTenths==MonitorLevelFloor && abs(read.maxSamplePeakTenths+14)<=1);
    }

    // ---- State changes: RESET, long buffers, irregular buffers --------------
    {
        // A stereo 997 Hz tone at `db` dBFS, `count` frames from frame `start`.
        static float tone2[48000*2];
        #define TONE(db,count,start) for (unsigned i=0;i<(count);++i) \
            tone2[2*i]=tone2[2*i+1]=(float)(pow(10,(db)/20.0)*sin(2*M_PI*997*((start)+i)/48000))

        // RESET, then nothing but silence: the integrated value stays empty
        // (the 400 ms window must not carry the tone in from before).
        MonitorMeter m=meter();
        TONE(-6,48000,0);
        monitorMeasure(&m,tone2,tone2+1,48000,2,0,VUReferenceDBFS,false);
        monitorResetIntegrated(&m);
        for (unsigned i=0;i<200;++i) read=monitorMeasure(&m,NULL,NULL,480,1,0,VUReferenceDBFS,false);
        if (read.integratedTenths!=MonitorLevelFloor) { fprintf(stderr,"after reset: %d\n",read.integratedTenths); return 1; }

        // RESET, then a quieter tone: the result is that tone's loudness alone,
        // whether the reset falls on a block boundary or in the middle of one.
        for (unsigned offset=0;offset<4800;offset+=1200) {
            MonitorMeter q=meter();
            TONE(-6,48000,0);
            monitorMeasure(&q,tone2,tone2+1,48000,2,0,VUReferenceDBFS,false);
            monitorMeasure(&q,tone2,tone2+1,offset,2,0,VUReferenceDBFS,false);
            monitorResetIntegrated(&q);
            TONE(-26,48000,0);
            for (unsigned k=0;k<3;++k) read=monitorMeasure(&q,tone2,tone2+1,48000,2,0,VUReferenceDBFS,false);
            MonitorMeter alone=meter();
            MonitorReading expected={0};
            for (unsigned k=0;k<3;++k) expected=monitorMeasure(&alone,tone2,tone2+1,48000,2,0,VUReferenceDBFS,false);
            if (abs(read.integratedTenths-expected.integratedTenths)>1) {
                fprintf(stderr,"reset at %u: %d, expected %d\n",offset,read.integratedTenths,expected.integratedTenths);
                return 1;
            }
        }

        // CLIP, then RESET: after 10 ms of silence no lamp is lit and the
        // maxima are empty, so nothing returns as afterglow.
        MonitorMeter clip=meter();
        float hit[2]={1,1};
        monitorMeasure(&clip,hit,hit+1,1,2,0,VUReferenceDBFS,true);
        monitorResetPeaks(&clip);
        read=monitorMeasure(&clip,NULL,NULL,480,1,0,VUReferenceDBFS,true);
        assert(!read.peakMask && !read.clipMask && !read.overMask && !read.samplePeakMask);
        assert(read.maxSamplePeakTenths==MonitorLevelFloor);

        // A full-scale sample at the start of a 4096- or 8192-frame buffer
        // (85 or 171 ms, longer than the 80 ms hold) still lights the lamps.
        static float longBuffer[8192*2];
        for (unsigned size=4096;size<=8192;size*=2) {
            for (unsigned rate=44100;rate<=48000;rate+=3900) {
                MonitorMeter big={.calibration=vuCalibration(rate),.rate=rate};
                memset(longBuffer,0,sizeof longBuffer);
                longBuffer[0]=longBuffer[1]=1;
                read=monitorMeasure(&big,longBuffer,longBuffer+1,size,2,0,VUReferenceDBFS,false);
                assert(read.peakMask==3 && read.clipMask==3 && read.maxSamplePeakTenths==0);
                // The next buffer, all silence, no longer shows them.
                read=monitorMeasure(&big,NULL,NULL,size,1,0,VUReferenceDBFS,false);
                assert(!read.peakMask && !read.clipMask);
            }
        }

        // The same programme in irregular buffers reads the same as in even ones.
        TONE(-14,48000,0);
        for (unsigned i=12000;i<12010;++i) tone2[2*i]=.99f;   // a short peak on the left
        MonitorMeter even=meter(), uneven=meter();
        MonitorReading a={0},b={0};
        unsigned seenA=0,seenB=0;
        for (unsigned at=0;at<48000;at+=480) {
            a=monitorMeasure(&even,tone2+2*at,tone2+2*at+1,480,2,0,VUReferenceDBFS,true);
            seenA|=a.peakMask|(a.clipMask<<2);
        }
        const unsigned sizes[]={1,7,64,333,512,1024,4096,129,2000,5};
        for (unsigned at=0,k=0;at<48000;++k) {
            unsigned n=sizes[k%10];
            if (n>48000-at) n=48000-at;
            b=monitorMeasure(&uneven,tone2+2*at,tone2+2*at+1,n,2,0,VUReferenceDBFS,true);
            seenB|=b.peakMask|(b.clipMask<<2);
            at+=n;
        }
        assert(a.integratedTenths==b.integratedTenths && a.momentaryTenths==b.momentaryTenths);
        assert(a.maxSamplePeakTenths==b.maxSamplePeakTenths && a.maxTruePeakTenths==b.maxTruePeakTenths);
        assert(seenA==seenB && seenA==1);   // only the left PEAK lamp

        // A short tone right after RESET reads exactly as it does from a new
        // start, wherever the reset falls (the reviewer's 50 to 200 ms cases,
        // with the reset moved through a 100 ms block in steps of 1 ms).
        {
            static float shortTone[48000*2];
            for (unsigned length=50;length<=200;length+=50) {
                memset(shortTone,0,sizeof shortTone);
                for (unsigned i=0;i<48*length;++i)
                    shortTone[2*i]=shortTone[2*i+1]=(float)(.5*sin(2*M_PI*1000*i/48000));
                MonitorMeter fresh=meter();
                const MonitorReading expected=monitorMeasure(&fresh,shortTone,shortTone+1,48000,2,0,VUReferenceDBFS,false);
                assert(expected.integratedTenths>MonitorLevelFloor);
                for (unsigned offset=0;offset<100;++offset) {
                    MonitorMeter r=meter();
                    TONE(-6,48000,0);
                    monitorMeasure(&r,tone2,tone2+1,48000,2,0,VUReferenceDBFS,false);
                    monitorMeasure(&r,tone2,tone2+1,48*offset,2,0,VUReferenceDBFS,false);
                    monitorResetIntegrated(&r);
                    read=monitorMeasure(&r,shortTone,shortTone+1,48000,2,0,VUReferenceDBFS,false);
                    if (read.integratedTenths!=expected.integratedTenths || fabs(read.measuredSeconds-1)>1e-9) {
                        fprintf(stderr,"%u ms after a reset %u ms into a block: %d, expected %d\n",
                                length,offset,read.integratedTenths,expected.integratedTenths);
                        return 1;
                    }
                }
            }
        }

        // Two samples of 0.9 right after RESET: the point between them (about
        // +1.1 dBTP) counts and lights OVER, as without the reset.
        {
            float pair[2*480]={0};
            pair[0]=pair[1]=pair[2]=pair[3]=.9f;
            MonitorMeter plain=meter(), reset=meter();
            monitorMeasure(&plain,NULL,NULL,480,1,0,VUReferenceDBFS,true);
            const MonitorReading expected=monitorMeasure(&plain,pair,pair+1,480,2,0,VUReferenceDBFS,true);
            assert(expected.maxTruePeakTenths>5 && (expected.overMask&1));
            monitorMeasure(&reset,NULL,NULL,480,1,0,VUReferenceDBFS,true);
            monitorResetPeaks(&reset);
            read=monitorMeasure(&reset,pair,pair+1,480,2,0,VUReferenceDBFS,true);
            if (read.maxTruePeakTenths!=expected.maxTruePeakTenths || !(read.overMask&1)) {
                fprintf(stderr,"true peak after reset: %d, expected %d\n",read.maxTruePeakTenths,expected.maxTruePeakTenths);
                return 1;
            }
            // The points that still lie before the reset do not count: a
            // reset right after the pair keeps only the faint tail after it.
            MonitorMeter after=meter();
            monitorMeasure(&after,pair,pair+1,2,2,0,VUReferenceDBFS,true);
            monitorResetPeaks(&after);
            read=monitorMeasure(&after,NULL,NULL,480,1,0,VUReferenceDBFS,true);
            assert(read.maxTruePeakTenths<-150 && !read.overMask && !read.peakMask);   // only its faint tail (about -22 dBTP)
        }

        // The VU model stopped and restarted (window hidden and shown, or VU
        // chosen again) does not lose the true peak's history: the same pair,
        // split across the restart, reads as without it, and a tone through
        // many restarts reads as through none.
        {
            float first[2]={.9f,.9f}, rest[2*480]={0};
            rest[0]=rest[1]=.9f;
            MonitorMeter steady=meter(), toggled=meter();
            monitorMeasure(&steady,NULL,NULL,480,1,0,VUReferenceDBFS,true);
            monitorMeasure(&steady,first,first+1,1,2,0,VUReferenceDBFS,true);
            const MonitorReading expected=monitorMeasure(&steady,rest,rest+1,480,2,0,VUReferenceDBFS,true);
            toggled.vuOff=true;
            monitorMeasure(&toggled,NULL,NULL,480,1,0,VUReferenceDBFS,true);
            monitorMeasure(&toggled,first,first+1,1,2,0,VUReferenceDBFS,true);
            toggled.vuOff=false;
            read=monitorMeasure(&toggled,rest,rest+1,480,2,0,VUReferenceDBFS,true);
            if (read.maxTruePeakTenths!=expected.maxTruePeakTenths || !(read.overMask&1)) {
                fprintf(stderr,"true peak across a VU restart: %d, expected %d\n",read.maxTruePeakTenths,expected.maxTruePeakTenths);
                return 1;
            }
            // A 12 kHz tone 45 degrees off the samples peaks 3 dB between them.
            static float high[48000*2];
            for (unsigned i=0;i<48000;++i) high[2*i]=high[2*i+1]=(float)(.8*sin(2*M_PI*12000*i/48000+M_PI/4));
            MonitorMeter always=meter(), flicker=meter();
            MonitorReading x={0},y={0};
            const unsigned sizes[]={512,7,333,1024,64,2000,129};
            for (unsigned at=0,k=0;at<48000;++k) {
                unsigned n=sizes[k%7];
                if (n>48000-at) n=48000-at;
                x=monitorMeasure(&always,high+2*at,high+2*at+1,n,2,0,VUReferenceDBFS,true);
                flicker.vuOff=k%2;
                y=monitorMeasure(&flicker,high+2*at,high+2*at+1,n,2,0,VUReferenceDBFS,true);
                at+=n;
            }
            assert(x.maxTruePeakTenths>x.maxSamplePeakTenths);
            if (x.maxTruePeakTenths!=y.maxTruePeakTenths) {
                fprintf(stderr,"true peak with VU restarts: %d, expected %d\n",y.maxTruePeakTenths,x.maxTruePeakTenths);
                return 1;
            }
            // The reconstruction runs with neither VU nor true peak too (the PPM
            // follows it), so its history always holds the samples just before:
            // turning true peak on reads the next pair as a meter that had it on
            // all along.
            MonitorMeter idle=meter(), along=meter();
            idle.vuOff=along.vuOff=true;
            TONE(-3,4800,0);
            monitorMeasure(&idle,tone2,tone2+1,4800,2,0,VUReferenceDBFS,false);
            monitorMeasure(&along,tone2,tone2+1,4800,2,0,VUReferenceDBFS,true);
            monitorResetPeaks(&along);
            read=monitorMeasure(&idle,pair2(),pair2()+1,480,2,0,VUReferenceDBFS,true);
            const MonitorReading reference=monitorMeasure(&along,pair2(),pair2()+1,480,2,0,VUReferenceDBFS,true);
            assert(read.maxTruePeakTenths==reference.maxTruePeakTenths);
        }

        // NaN and infinity read as silence; nothing lights and nothing breaks.
        MonitorMeter bad=meter();
        float junk[8]={NAN,NAN,INFINITY,-INFINITY,NAN,0,0,NAN};
        read=monitorMeasure(&bad,junk,junk+1,4,2,0,VUReferenceDBFS,true);
        assert(!read.peakMask && !read.clipMask && !read.overMask && read.maxSamplePeakTenths==MonitorLevelFloor);
        #undef TONE
    }

    ppmTypeII();
    rmsTimeWeighted();
    loudnessDisplayEvery10ms();
    free(samples);
    free(copy);
}
