#include "monitor-meter.h"
#include <math.h>

MonitorReading monitorMeasure(MonitorMeter *meter,const float *left,const float *right,
                              size_t frames,unsigned stride,double trimDB,int referenceDB,bool truePeak) {
    if (meter->truePeak!=truePeak) {
        for (unsigned c=0;c<2;++c) meter->clockHold[c][0]=meter->clockHold[c][2]=0;
        meter->truePeak=truePeak;
    }
    double gain=pow(10,(trimDB+VUReferenceDBFS-referenceDB)/20);
    MonitorReading reading={0};
    const float *input[]={left,right};
    double maximumEnergy=0;
    // Capture the full magnitude of each sample. Use the digital PPM return rate of 20 dB in 1.7 s.
    double release=pow(10,-1.0/(1.7*meter->rate));
    unsigned lampHold=meter->rate*VUIndicatorHoldMS/1000;
    for (unsigned c=0;c<2;++c) {
        double energy=0, envelope=meter->sampleEnvelope[c];
        for (size_t i=0;i<frames;++i) {
            double x=input[c] && isfinite(input[c][i*stride]) ? input[c][i*stride] : 0;
            double samplePeak=fabs(x);
            envelope=fmax(samplePeak,envelope*release);
            // The playback mix is already rendered. Full-scale hits are
            // observable here; earlier clipping cannot be inferred.
            bool fullScale=samplePeak>=8388607.0/8388608;
            // The VU and peak meters see the same mix but use separate gain and thresholds.
            double peak=samplePeak;
            if (truePeak) peak=vuStepPeak(&meter->meters[c],&meter->calibration,x,gain);
            else vuStep(&meter->meters[c],&meter->calibration,x,gain);
            bool lit[]={peak>=.8912509381337456,fullScale,truePeak && peak>1.0+1e-9,samplePeak>=.8912509381337456};
            for (unsigned k=0;k<4;++k) {
                if (lit[k]) meter->clockHold[c][k]=lampHold;
                else if (meter->clockHold[c][k]) --meter->clockHold[c][k];
            }
            energy+=x*x;
        }
        meter->sampleEnvelope[c]=envelope;
        reading.sampleLevelTenths[c]=(int)lround(200*log10(fmax(1e-5,fmin(1,envelope))));
        maximumEnergy=fmax(maximumEnergy,energy);
        reading.vuTenths[c]=(int)lround(10*fmax(-60,fmin(3,vuReading(&meter->meters[c]))));
        if (meter->clockHold[c][0]) reading.peakMask|=1u<<c;
        if (meter->clockHold[c][1]) reading.clipMask|=1u<<c;
        if (meter->clockHold[c][2]) reading.overMask|=1u<<c;
        if (meter->clockHold[c][3]) reading.samplePeakMask|=1u<<c;
    }
    // Detect programme above a quiet noise floor, independently of meter trim.
    // Hysteresis and a short hold keep the status stable between notes.
    double threshold= meter->signalHoldFrames ? 1e-9 : 4e-9; // −90 / approximately −84 dBFS RMS
    if (frames && maximumEnergy >= threshold*frames) meter->signalHoldFrames=meter->rate/3;
    else if (frames>=meter->signalHoldFrames) meter->signalHoldFrames=0;
    else meter->signalHoldFrames-=frames;
    reading.signal=meter->signalHoldFrames>0;
    return reading;
}
