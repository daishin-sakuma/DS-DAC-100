// The input gap detector finds sudden digital gaps in programme and leaves
// fades, long silences and quiet passages alone.
#include "../src/input-watch.h"
#include <cassert>
#include <cmath>
#include <cstdio>
#include <vector>

static std::vector<float> tone(unsigned frames,float level,unsigned &phase) {
    std::vector<float> v(2*frames);
    for (unsigned i=0;i<frames;++i,++phase) v[2*i]=v[2*i+1]=level*(float)std::sin(2*M_PI*997*phase/48000.0);
    return v;
}
struct Found { double ms,before,after; };

int main() {
    const double rate=48000;
    auto run=[&](std::initializer_list<std::vector<float>> parts,unsigned block) {
        InputWatch w;
        w.configure(rate);
        std::vector<float> all;
        for (auto &p:parts) all.insert(all.end(),p.begin(),p.end());
        std::vector<Found> found;
        for (size_t at=0;at<all.size()/2;at+=block) {
            const unsigned n=(unsigned)std::min<size_t>(block,all.size()/2-at);
            w.feed(all.data()+2*at,n,rate,[&](double ms,double before,double after){ found.push_back({ms,before,after}); });
        }
        return found;
    };
    unsigned phase=0;
    auto silence=[](unsigned frames){ return std::vector<float>(2*frames,0.f); };
    // A 20 ms gap in loud music: found, about 20 ms, in any block size.
    for (unsigned block:{64u,512u,4096u}) {
        phase=0;
        auto f=run({tone(9600,.5f,phase),silence(960),tone(9600,.5f,phase)},block);
        assert(f.size()==1 && std::fabs(f[0].ms-20)<.5 && f[0].before>-7 && f[0].after>-60);
    }
    // A 1 ms gap (shorter than 3 ms): ignored, as are zero crossings.
    phase=0;
    assert(run({tone(9600,.5f,phase),silence(48),tone(9600,.5f,phase)},512).empty());
    // Two seconds of silence between tracks: ignored.
    phase=0;
    assert(run({tone(9600,.5f,phase),silence(96000),tone(9600,.5f,phase)},512).empty());
    // A fade to silence, then a gap: ignored (nothing loud just before).
    {
        phase=0;
        std::vector<float> fade(2*24000);
        for (unsigned i=0;i<24000;++i) fade[2*i]=fade[2*i+1]=.5f*(1-i/24000.f)*(1-i/24000.f)*(float)std::sin(2*M_PI*997*i/48000.0);
        assert(run({tone(9600,.5f,phase),fade,silence(4800),tone(9600,.5f,phase)},512).empty());
    }
    // Quiet programme (-50 dBFS) with a gap: ignored (not loud).
    phase=0;
    assert(run({tone(9600,.003f,phase),silence(960),tone(9600,.003f,phase)},512).empty());
    // Silence from the start (nothing played before): ignored.
    phase=0;
    assert(run({silence(960),tone(9600,.5f,phase)},512).empty());
    std::puts("Input gap detection passed.");
}
