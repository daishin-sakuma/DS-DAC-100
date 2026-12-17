#pragma once
// Watches the audio Core Audio hands the driver for sudden gaps: programme
// that drops to exact digital silence and comes back a moment later. The
// driver plays such a gap as it receives it, so it shows that a dropout came
// from the app or the system mix, not from the driver or USB. Gaps between
// tracks (a fade first, or longer than a second) and pauses are left alone.
// Real-time safe: arithmetic only, no allocation.
#include <cmath>
#include <cstdint>

struct InputWatch {
    // What counts: loud is above -40 dBFS, silence is below -120 dBFS.
    static constexpr float loud=.01f, silent=1e-6f;
    unsigned minFrames=0, maxFrames=0, recentFrames=0;
    uint64_t sinceLoud=UINT64_MAX;   // frames since the last loud sample
    uint64_t silentRun=0;            // frames of the current silence
    bool armed=false;                // the silence began right after loud programme
    float peakBefore=0;              // the loudest sample just before it

    void configure(double rate) {
        minFrames=(unsigned)std::lround(rate*.003);    // 3 ms
        maxFrames=(unsigned)std::lround(rate*1.0);     // 1 s
        recentFrames=(unsigned)std::lround(rate*.005); // loud within 5 ms before
        reset();
    }
    void reset() { sinceLoud=UINT64_MAX; silentRun=0; armed=false; peakBefore=0; recentPeak=0; }
    // Interleaved stereo. `report(milliseconds, dB before, dB after)` is called
    // for each gap found.
    template <class Report>
    void feed(const float *samples,unsigned frames,double rate,Report report) {
        for (unsigned i=0;i<frames;++i) {
            const float l=std::fabs(samples[2*i]), r=std::fabs(samples[2*i+1]);
            const float peak=l>r ? l : r;
            if (!(peak<=silent)) {   // NaN counts as signal
                if (silentRun) {
                    if (armed && silentRun>=minFrames && silentRun<=maxFrames && peak>=loud*.3f)
                        report(silentRun*1000.0/rate,db(peakBefore),db(peak));
                    silentRun=0;
                    armed=false;
                }
                if (peak>=loud) { sinceLoud=0; recentPeak=peak>recentPeak ? peak : recentPeak; }
                else if (sinceLoud!=UINT64_MAX) ++sinceLoud;
                if (sinceLoud>recentFrames) recentPeak=0;
            } else {
                if (!silentRun) { armed=sinceLoud<=recentFrames; peakBefore=recentPeak; }
                ++silentRun;
                if (sinceLoud!=UINT64_MAX) ++sinceLoud;
            }
        }
    }
private:
    float recentPeak=0;
    static double db(float x) { return x>0 ? 20*std::log10(x) : -200; }
};
