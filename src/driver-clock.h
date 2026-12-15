#pragma once

#include <algorithm>
#include <limits>

// Steers the rate reported to Core Audio so the ring never runs dry.
//
// HAL writes the ring in IO-cycle chunks and the USB worker drains it in
// batch-sized bursts, so the fill level is a sawtooth. Controlling its average
// leaves the troughs wherever the chunk sizes put them; a large client buffer
// or a burst after a stall then empties the ring. The controller therefore
// works on the lowest level seen in each window and keeps that trough at the
// requested floor. Errors are in seconds so the gains hold at every PCM rate.
class DriverClock {
public:
    void reset() { *this = {}; }
    void pause() { frames_ = 0; trough_ = std::numeric_limits<double>::infinity(); }
    // New stream on the same DAC: the drift between host and DAC clocks is a
    // property of the hardware, so start from the rate learned last time.
    void restart() { pause(); correction_ = integral_; lastTrough_ = 0; }
    // Start from a drift saved by an earlier process (ratio - 1). Host and DAC
    // crystals differ by tens of ppm; anything far beyond that is a learning
    // error, so a saved value is trusted only up to +/-300 ppm.
    void seed(double offset) { integral_ = correction_ = std::clamp(offset, -.0003, .0003); }
    double learned() const { return integral_; }

    // levelSeconds: ring level after a read. floorSeconds: the trough to keep.
    double observe(unsigned frames, unsigned outputRate, double levelSeconds, double floorSeconds) {
        if (!outputRate) return 1 + correction_;
        frames_ += frames;
        trough_ = std::min(trough_, levelSeconds);
        if (frames_ >= outputRate) {
            const double error = trough_ - floorSeconds;
            const double elapsed = double(frames_) / outputRate;
            integral_ = std::clamp(integral_ - .0015 * error * elapsed, -.002, .002);
            correction_ = std::clamp(integral_ - .05 * error, -.002, .002);
            lastTrough_ = trough_;
            pause();
        }
        return 1 + correction_;
    }
    double correction() const { return correction_; }
    double lastTrough() const { return lastTrough_; }

private:
    unsigned frames_ = 0;
    double trough_ = std::numeric_limits<double>::infinity();
    double lastTrough_ = 0;
    double integral_ = 0;
    double correction_ = 0;
};

// Safety floor for the ring trough. Starts small for low latency, rises after
// each underrun or to cover a stall of the USB worker, and relaxes slowly after
// a long clean stretch.
struct AdaptiveFloor {
    double base = .008, step = .004, ceiling = .064, relaxAfter = 300, relaxStep = .001;
    double value = .008, clean = 0;
    void reset(double baseSeconds) { base = value = baseSeconds; clean = 0; }
    // Start from the floor this Mac needed before, never below the base.
    void restore(double learnedSeconds) {
        if (learnedSeconds == learnedSeconds) value = std::clamp(learnedSeconds, base, ceiling);
    }
    // Returns true when the floor changed.
    bool underrun() {
        clean = 0;
        const double next = std::min(ceiling, value + step);
        const bool changed = next != value;
        value = next;
        return changed;
    }
    // The USB worker went unscheduled for `seconds`. Raise the floor to cover a
    // stall that long before one empties the ring. Returns true when it changed.
    bool cover(double seconds) {
        clean = 0;
        const double next = std::min(ceiling, std::max(value, seconds));
        const bool changed = next != value;
        value = next;
        return changed;
    }
    bool elapse(double seconds) {
        clean += seconds;
        if (clean < relaxAfter || value <= base) return false;
        clean = 0;
        value = std::max(base, value - relaxStep);
        return true;
    }
};
