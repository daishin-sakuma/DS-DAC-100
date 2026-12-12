#pragma once

#include <algorithm>

// Express queue error in seconds so the gains stay the same at every PCM rate.
class DriverClock {
public:
    void reset() { *this = {}; }
    void pause() { frames_ = 0; weightedError_ = 0; }

    double observe(unsigned frames, unsigned outputRate, double queueErrorSeconds) {
        frames_ += frames;
        weightedError_ += frames * queueErrorSeconds;
        if (frames_ >= outputRate) {
            const double error = weightedError_ / frames_;
            const double elapsed = double(frames_) / outputRate;
            integral_ = std::clamp(integral_ - .00015 * error * elapsed, -.002, .002);
            correction_ = std::clamp(integral_ - .012 * error, -.002, .002);
            pause();
        }
        return 1 + correction_;
    }

private:
    unsigned frames_ = 0;
    double weightedError_ = 0;
    double integral_ = 0;
    double correction_ = 0;
};
