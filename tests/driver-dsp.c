#include "../src/driver-dsp.h"
#include <assert.h>
#include <math.h>

int main(void) {
    DriverBiquad peak = driverEQFilter(DSDACFilterPeak, 1, 1000, 6, 1, 48000);
    assert(fabs(driverEQMagnitudeDB(peak, 1000, 48000) - 6) < 1e-8);
    assert(fabs(driverEQMagnitudeDB(peak, 20, 48000)) < 0.01);
    DriverBiquad notch = driverEQFilter(DSDACFilterNotch, 0, 2000, 0, 2, 48000);
    assert(driverEQMagnitudeDB(notch, 2000, 48000) < -90);

    DriverDSP dsp;
    DriverDSPSettings settings = {
        .bypass = 1, .matrix = {1, 0, 0, 1}, .bits = 24,
        .crossfeedHz = 700
    };
    float dry[] = {0.25f, -0.5f, NAN, INFINITY};
    driverDSPInit(&dsp, settings, 48000);
    driverDSPRender(&dsp, dry, 2);
    assert(dry[0] == 0.25f && dry[1] == -0.5f);
    assert(dry[2] == 0 && dry[3] == 0);

    settings.bypass = 0;
    settings.inputGain = 20 * log10(0.5);
    settings.firCount[0] = 2;
    settings.fir[0][0] = 1;
    settings.fir[0][1] = 0.5;
    float impulse[] = {1, -0.5f, 0, 0};
    driverDSPInit(&dsp, settings, 48000);
    driverDSPRender(&dsp, impulse, 1);
    driverDSPRender(&dsp, impulse + 2, 1);
    assert(impulse[0] == 0.5f && impulse[1] == -0.25f);
    assert(impulse[2] == 0.25f && impulse[3] == 0);

    settings.inputGain = 0;
    settings.firCount[0] = 0;
    settings.limiter = 1;
    settings.limiterDB = 20 * log10(0.5);
    settings.bits = 16;
    settings.quantization = 2;
    settings.silence = 1;
    float loud[] = {2, 1, 0, 0};
    driverDSPInit(&dsp, settings, 48000);
    driverDSPRender(&dsp, loud, 2);
    assert(fabs(loud[0] - 0.5) <= 1.0 / 32768);
    assert(fabs(loud[1] - 0.25) <= 1.0 / 32768);
    assert(loud[0] * 32768 == round(loud[0] * 32768));
    assert(loud[2] == 0 && loud[3] == 0);
    assert(dsp.clips == 0 && fabs(dsp.peak - 0.5) < 1e-9);

    settings = (DriverDSPSettings){.matrix={1,0,0,1},.bits=24,
        .firCount={0,0,1,1},.fir={[2]={0.25},[3]={0.5}}};
    float routed[]={0.25f, 0.5f};
    driverDSPInit(&dsp, settings, 48000);
    driverDSPRender(&dsp, routed, 1);
    assert(routed[0]==.375f && routed[1]==.625f);

    settings = (DriverDSPSettings){.matrix={1,0,0,1},.bits=24,
        .filterType={DSDACFilterPeak},.filterChannel={3},.filterHz={1000},.filterGain={6},.filterQ={1}};
    driverDSPInit(&dsp, settings, 48000);
    for (unsigned i=0;i<960;++i) {
        float input=.2f*sin(2*M_PI*i/48);
        float stereo[]={input,-input};
        driverDSPRender(&dsp, stereo, 1);
        assert(stereo[0]==input && stereo[1]==-input);
    }

    settings = (DriverDSPSettings){.bypass=1,.truePeak=1};
    driverDSPInit(&dsp, settings, 48000);
    for (unsigned i=0;i<256;++i) {
        float sample=(float)(.9*sin(M_PI*i/2+M_PI/4));
        float stereo[]={sample,sample};
        driverDSPRender(&dsp, stereo, 1);
        assert(stereo[0]==sample && stereo[1]==sample);
    }
    assert(dsp.truePeak > dsp.peak + .15);

}
