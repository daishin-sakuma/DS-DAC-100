#include "../src/driver-clock.h"
#include <cassert>
#include <cmath>
#include <cstdio>

// Two hours of HAL chunk writes against USB batch bursts. The ring must never
// run dry, its trough must settle on the floor, and the reported rate must
// track the DAC clock.
static void simulate(DriverClock &clock, unsigned rate, double drift, unsigned chunk) {
    const double floor = .008;
    double level = (floor + .008) * rate + chunk, produced = 0, consumed = 0, ratio = 1, worst = 1e9, lastTrough = 0;
    for (unsigned ms = 0; ms < 2 * 3600 * 1000; ++ms) {
        // HAL: a 6 ms scheduling stall every 997 ms, then it catches up.
        if (ms % 997 >= 6) {
            produced += rate * ratio / 1000 * (ms % 997 == 6 ? 7 : 1);
            while (produced >= chunk) { level += chunk; produced -= chunk; }
        }
        // USB worker: one batch every 8 ms (DAC clock), read microframe by microframe.
        if (ms % 8 == 0) {
            for (unsigned i = 0; i < 64; ++i) {
                consumed += rate * (1 + drift) / 8000;
                const unsigned frames = (unsigned)consumed;
                consumed -= frames;
                level -= frames;
                assert(level >= 0);
                ratio = clock.observe(frames, rate, level / rate, floor);
            }
        }
        if (ms > 30 * 60 * 1000) worst = std::fmin(worst, level / rate);
        lastTrough = clock.lastTrough();
    }
    assert(std::abs(clock.learned() - drift) < .00002);
    assert(std::abs(ratio - (1 + drift)) < .0003);
    assert(std::abs(lastTrough - floor) < .004);
    assert(worst > 0);
    std::printf("  %6u Hz chunk %4u drift %+4.0f ppm: learned %+6.1f ppm, trough %.2f ms, worst %.2f ms\n",
                rate, chunk, drift * 1e6, clock.learned() * 1e6, lastTrough * 1e3, worst * 1e3);
}

int main() {
    for (unsigned rate : {44100u, 48000u, 192000u})
        for (unsigned chunk : {512u, rate / 20}) {
            // Cold start with a typical crystal offset.
            for (double drift : {-.0001, .0001}) {
                DriverClock clock;
                simulate(clock, rate, drift, chunk);
            }
            // A large offset: the first session learns it, later ones start from it.
            for (double drift : {-.0004, .0004}) {
                DriverClock clock;
                clock.seed(drift);
                clock.restart();
                simulate(clock, rate, drift, chunk);
            }
        }

    DriverClock clock;
    clock.observe(48000, 48000, .02, .008);
    const double ratio = clock.observe(1, 48000, .02, .008);
    clock.pause();
    assert(std::abs(clock.observe(1, 48000, 0, .008) - ratio) < 1e-9);
    clock.seed(.0015);   // an implausible saved drift is trusted only to 300 ppm
    assert(clock.learned() == .0003);
    clock.seed(.0003);
    clock.restart();
    assert(std::abs(clock.observe(1, 48000, .008, .008) - 1.0003) < 1e-9);
    clock.reset();
    assert(clock.observe(1, 48000, 0, .008) == 1);

    AdaptiveFloor floor;
    floor.reset(.008);
    assert(floor.underrun() && std::abs(floor.value - .012) < 1e-9);
    for (int i = 0; i < 20; ++i) floor.underrun();
    assert(floor.value == floor.ceiling && !floor.underrun());
    assert(!floor.elapse(299));
    assert(floor.elapse(2) && std::abs(floor.value - (floor.ceiling - .001)) < 1e-9);
    for (int i = 0; i < 100; ++i) floor.elapse(300);
    assert(floor.value == floor.base);
    // A worker stall raises the floor to its length at once, never lowers it,
    // stays under the ceiling and restarts the clean stretch.
    assert(floor.cover(.038) && std::abs(floor.value - .038) < 1e-9);
    assert(!floor.cover(.024) && std::abs(floor.value - .038) < 1e-9);
    assert(!floor.elapse(299));
    assert(floor.cover(.5) && floor.value == floor.ceiling);
    // A floor learned in an earlier stream is restored within base and ceiling.
    floor.reset(.020);
    floor.restore(.038);
    assert(std::abs(floor.value - .038) < 1e-9);
    floor.restore(.001);
    assert(floor.value == .020);
    floor.restore(1);
    assert(floor.value == floor.ceiling);
    floor.restore(std::numeric_limits<double>::quiet_NaN());
    assert(floor.value == floor.ceiling);

    std::puts("Two-hour trough-control simulations passed at 44.1, 48 and 192 kHz.");
}
