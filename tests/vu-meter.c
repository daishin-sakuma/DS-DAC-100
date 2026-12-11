#include "../src/vu-meter.h"
#include <assert.h>
#include <math.h>
#include <stdio.h>

static double tone(const VUCalibration *calibration,unsigned rate,double frequency,double level,double trim) {
    VUMeter meter={0};
    const double peak=pow(10,level/20), gain=pow(10,trim/20);
    double mean=0;
    for (unsigned i=0;i<rate*2;++i) {
        vuStep(&meter,calibration,peak*sin(2*M_PI*frequency*i/rate),gain);
        if (i>=rate) mean+=meter.position/rate;
    }
    meter.position=mean;
    return vuReading(&meter);
}
int main(void) {
    const unsigned rates[]={44100,48000,88200,96000,176400,192000};
    for (unsigned r=0;r<sizeof rates/sizeof rates[0];++r) {
        unsigned rate=rates[r];
        VUCalibration calibration=vuCalibration(rate);
        VUMeter meter={0};
        double peak=0,first99=0,reference=pow(10,VUReferenceDBFS/20.0);
        for (unsigned i=0;i<rate;++i) {
            vuStep(&meter,&calibration,reference*sin(2*M_PI*1000*i/rate),1);
            if (!first99 && meter.position>=.99) first99=(i+1.0)/rate;
            peak=fmax(peak,meter.position);
        }
        assert(first99>=.270 && first99<=.330);
        assert(peak>=1.01 && peak<=1.015);
        for (unsigned i=0;i<rate*3/10;++i) vuStep(&meter,&calibration,0,1);
        assert(fabs(meter.position)<=.012);
        assert(fabs(tone(&calibration,rate,1000,-18,0))<.02);
        assert(fabs(tone(&calibration,rate,1000,-6,-12))<.02);
        assert(fabs(tone(&calibration,rate,1000,-30,0)+12)<.02);
        VUMeter positive={0},negative={0};
        for (unsigned i=0;i<rate/2;++i) {
            double x=i%8<3 ? .06 : -.025;
            vuStep(&positive,&calibration,x,1);
            vuStep(&negative,&calibration,-x,1);
        }
        assert(positive.position==negative.position);
        PCMReconstruction reconstruction={0};
        double sampled=0,reconstructed=0;
        for (unsigned i=0;i<512;++i) {
            double x=1.05*sin(M_PI/2*(i%4)+M_PI/4);
            double peak=reconstructedPeak(&reconstruction,&calibration,x);
            if (i>64) {
                sampled=fmax(sampled,fabs(x));
                reconstructed=fmax(reconstructed,peak);
            }
        }
        assert(sampled<.75 && reconstructed>1.045 && reconstructed<1.055);
        for (unsigned i=0;i<7;++i) {
            const double frequencies[]={25,35,5000,8000,10000,12000,16000};
            double response=tone(&calibration,rate,frequencies[i],-18,0);
            printf("%u Hz: %.0f Hz %.3f VU\n",rate,frequencies[i],response);
            assert(fabs(response)<((i==0 || i>=5) ? .5 : .2));
        }
        printf("%u Hz: 99%% %.2f ms, overshoot %.3f%%\n",rate,first99*1000,(peak-1)*100);
    }
    assert(fabs(vuDeflection(0)-1)<1e-12);
}
