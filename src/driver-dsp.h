#pragma once

#include <stdint.h>

enum { DSDACFilterCount=5, DSDACDelayCapacity=4096, DSDACFIRCapacity=128 };
enum { DSDACFilterNone, DSDACFilterPeak, DSDACFilterLowShelf, DSDACFilterHighShelf,
       DSDACFilterHighPass, DSDACFilterLowPass, DSDACFilterNotch };

typedef struct {
    double inputGain,outputGain,leftGain,rightGain;
    double matrix[4];
    double leftDelayMs,rightDelayMs,crossfeed,crossfeedHz;
    double deemphasis,dcHz,limiterDB;
    unsigned filterType[DSDACFilterCount],filterChannel[DSDACFilterCount];
    double filterHz[DSDACFilterCount],filterGain[DSDACFilterCount],filterQ[DSDACFilterCount];
    unsigned quantization,bits,firCount[2];
    double fir[2][DSDACFIRCapacity];
    int bypass,limiter,silence,swap,mono,invertLeft,invertRight;
} DriverDSPSettings;

typedef struct {
    double b0,b1,b2,a1,a2,z1[2],z2[2];
    unsigned channel;
} DriverBiquad;

typedef struct {
    DriverDSPSettings settings;
    DriverBiquad filters[DSDACFilterCount+2];
    float delay[2][DSDACDelayCapacity];
    double firHistory[2][DSDACFIRCapacity];
    double crossfeedState[2],crossfeedAlpha,scale,rate;
    double inputGain,outputGain,channelGain[2],ceiling;
    double shape[2],limiterGain,limiterRelease;
    unsigned delays[2],cursor,filterCount,firCursor;
    uint32_t rng;
    uint64_t clips;
    double peak;
} DriverDSP;

#ifdef __cplusplus
extern "C" {
#endif
DriverBiquad driverEQFilter(unsigned type,unsigned channel,double hz,double db,double q,double rate);
double driverEQMagnitudeDB(DriverBiquad filter,double hz,double rate);
void driverDSPInit(DriverDSP *dsp,DriverDSPSettings settings,unsigned rate);
void driverDSPRender(DriverDSP *dsp,float *stereo,unsigned frames);
#ifdef __cplusplus
}
#endif
