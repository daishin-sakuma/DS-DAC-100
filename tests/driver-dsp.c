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

    // A channel's trim and polarity apply to what that channel puts out,
    // the other channel's part through the cross FIR included: left is
    // (L + 0.25 R) inverted and 6 dB down, right (R + 0.5 L) as it is. (The
    // trim once went on before the FIRs, so the part crossing over came with
    // the other channel's trim and polarity: -0.125+0.125 and 0.5-0.0625.)
    settings.invertLeft=1;
    settings.leftGain=-20*log10(2);
    float trimmed[]={0.25f, 0.5f};
    driverDSPInit(&dsp, settings, 48000);
    driverDSPRender(&dsp, trimmed, 1);
    assert(fabs(trimmed[0]+.1875)<1e-6 && fabs(trimmed[1]-.625)<1e-6);
    // The same with the simple crossfeed in place of the FIRs.
    settings = (DriverDSPSettings){.matrix={1,0,0,1},.bits=24,.crossfeed=.5,.crossfeedHz=20000,.invertRight=1};
    driverDSPInit(&dsp, settings, 48000);
    float fed[2];
    for (unsigned i=0;i<4800;++i) {
        fed[0]=.5f; fed[1]=0;
        driverDSPRender(&dsp, fed, 1);
    }
    assert(fabs(fed[0]-.25)<1e-3 && fabs(fed[1]+.25)<1e-3);

    // No filter can be designed without a rate, a frequency or a Q (a schema
    // that could not be read gives settings of zeros): the band passes the
    // signal unchanged instead of putting out values that are not numbers.
    const double broken[][3]={{0,1,48000},{1000,0,48000},{1000,1,0},{-20,1,48000},{NAN,1,48000},{1000,NAN,48000}};
    for (unsigned i=0;i<sizeof broken/sizeof *broken;++i) {
        DriverBiquad flat=driverEQFilter(DSDACFilterPeak, 3, broken[i][0], 6, broken[i][1], broken[i][2]);
        assert(flat.b0==1 && flat.b1==0 && flat.b2==0 && flat.a1==0 && flat.a2==0 && flat.channel==3);
    }
    settings = (DriverDSPSettings){.matrix={1,0,0,1},.bits=24,
        .filterType={DSDACFilterPeak},.filterChannel={3},.filterGain={6}};      // a band at 0 Hz, Q 0
    driverDSPInit(&dsp, settings, 48000);
    float band[]={0.25f, -0.5f};
    driverDSPRender(&dsp, band, 1);
    assert(band[0]==0.25f && band[1]==-0.5f);
    // And without a rate the whole chain passes the signal through.
    settings = (DriverDSPSettings){.matrix={1,0,0,1},.bits=24,.crossfeed=.3,.crossfeedHz=700,.dcHz=5,.deemphasis=1,
        .truePeak=1,.leftDelayMs=1,.filterType={DSDACFilterPeak},.filterChannel={3},.filterHz={1000},.filterGain={6},.filterQ={1}};
    driverDSPInit(&dsp, settings, 0);
    for (unsigned i=0;i<64;++i) {
        float still[]={0.25f, -0.5f};
        driverDSPRender(&dsp, still, 1);
        assert(still[0]==0.25f && still[1]==-0.5f);
    }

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

    // After a reconnect the DSP forgets the signal (driverDSPResetHistory):
    // silence in gives silence out at once, with every part that remembers in
    // use (filters, crossfeed, the four FIRs, delays, limiter, noise shaping
    // off), and new programme comes out as from a DSP just set up. The
    // session's peak and clip count stay.
    static const double delays[]={0,1,20};
    for (unsigned n=0;n<3;++n) {
        settings = (DriverDSPSettings){.matrix={1,0,0,1},.bits=24,.leftDelayMs=delays[n],.rightDelayMs=delays[2-n],
            .crossfeed=.3,.crossfeedHz=700,.dcHz=5,.deemphasis=1,.limiter=1,.limiterDB=-6,.truePeak=1,
            .filterType={DSDACFilterPeak,DSDACFilterLowShelf},.filterChannel={0,3},.filterHz={1000,120},
            .filterGain={6,4},.filterQ={1,.7},
            .firCount={3,2,4,4},.fir={{.5,.25,.125},{.75,.25},{0,0,0,.5},{0,0,0,.25}}};
        static DriverDSP used, fresh;
        driverDSPInit(&used, settings, 48000);
        for (unsigned i=0;i<4800;++i) {
            float stereo[]={(float)(.9*sin(2*M_PI*i/48)),.5f};
            driverDSPRender(&used, stereo, 1);
        }
        const double peak=used.peak, truePeak=used.truePeak;
        assert(peak>0 && truePeak>0);
        driverDSPResetHistory(&used);
        for (unsigned i=0;i<4096;++i) {
            float stereo[]={0,0};
            driverDSPRender(&used, stereo, 1);
            assert(stereo[0]==0 && stereo[1]==0);
        }
        assert(used.peak==peak && used.truePeak==truePeak);
        driverDSPResetHistory(&used);
        driverDSPInit(&fresh, settings, 48000);
        for (unsigned i=0;i<4800;++i) {
            float a[]={(float)(.7*sin(2*M_PI*i/37)),(float)(.3*cos(2*M_PI*i/91))};
            float b[]={a[0],a[1]};
            driverDSPRender(&used, a, 1);
            driverDSPRender(&fresh, b, 1);
            assert(a[0]==b[0] && a[1]==b[1]);
        }
    }
}
