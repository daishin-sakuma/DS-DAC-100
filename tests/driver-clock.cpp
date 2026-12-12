#include "../src/driver-clock.h"
#include <cassert>
#include <cmath>
#include <cstdio>

int main() {
    for (unsigned rate : {44100u, 48000u, 192000u}) {
        for (double drift : {-.0004, .0004}) {
            DriverClock clock;
            const double target = rate * .024;
            double fill = target;
            double ratio = 1;
            for (unsigned block = 0; block < 720000; ++block) {
                const unsigned frames = rate / 100;
                const double jitter = (block % 4 == 0 ? 1 : block % 4 == 1 ? -1 : 0) * (rate * .004);
                fill += frames * (ratio / (1 + drift) - 1) + jitter;
                assert(fill > 0 && fill < rate * .06);
                ratio = clock.observe(frames, rate, (fill - target) / rate);
            }
            assert(std::abs(ratio - (1 + drift)) < .00001);
            clock.pause();
            assert(std::abs(clock.observe(1, rate, 0) - ratio) < .0000001);
            clock.reset();
            assert(clock.observe(1, rate, 0) == 1);
        }
    }
    std::puts("Two-hour clock drift simulations passed at 44.1, 48 and 192 kHz.");
}
