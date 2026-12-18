#pragma once
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <vector>

namespace catlive::resampling {
// Band-limited interpolation for clips whose file rate, speed or tempo differ
// from the device. A Kaiser-windowed sinc keeps the top octave that linear
// interpolation dulled and suppresses the images it folded back as grit.
// Upsampling and unit rate keep the source band (cutoff 1); faster reads lower
// the cutoff to the output Nyquist so content above it cannot alias.
constexpr int taps = 24;            // zero crossings on each side at cutoff 1
constexpr int resolution = 512;     // table points per zero crossing
constexpr double maximumStep = 4;   // wider reads keep this cutoff (rare)
constexpr int maximumReach = int(taps * maximumStep);
constexpr int maximumWeights = 2 * maximumReach;

inline double besselI0(double x) {
    double sum = 1, term = 1;
    for (int k = 1; k < 64; ++k) {
        term *= (x / (2 * k)) * (x / (2 * k));
        sum += term;
        if (term < sum * 1e-17) break;
    }
    return sum;
}

// h(d) for d in [0, taps], sampled every 1/resolution; exact zeros at integers.
inline const std::vector<float> &kernel() {
    static const std::vector<float> table = [] {
        constexpr double beta = 8.6; // about -85 dB side lobes
        const double norm = besselI0(beta);
        std::vector<float> values((size_t)taps * resolution + 2, 0.f);
        for (int i = 0; i <= taps * resolution; ++i) {
            if (i % resolution == 0) { values[(size_t)i] = i == 0 ? 1.f : 0.f; continue; }
            const double d = double(i) / resolution, x = 3.14159265358979323846 * d;
            const double ratio = d / taps;
            const double window = besselI0(beta * std::sqrt(std::max(0., 1 - ratio * ratio))) / norm;
            values[(size_t)i] = float(std::sin(x) / x * window);
        }
        return values;
    }();
    return table;
}

inline double cutoffFor(double step) { return step > 1 ? 1 / std::min(step, maximumStep) : 1; }
inline int reachFor(double cutoff) { return (int)std::ceil(taps / cutoff); }

// Cutoff 1 (unit rate and upsampling, e.g. 44.1 kHz files on a 48 kHz
// device): one normalized row of 2 * taps weights per table phase.
inline const std::vector<float> &phases() {
    static const std::vector<float> rows = [] {
        const auto &table = kernel();
        constexpr int width = 2 * taps;
        std::vector<float> values((size_t)(resolution + 1) * width, 0.f);
        for (int row = 0; row <= resolution; ++row) {
            float *w = values.data() + (size_t)row * width;
            double sum = 0;
            for (int k = 0; k < width; ++k) {
                const int index = std::abs((k - taps + 1) * resolution - row);
                w[k] = index < taps * resolution ? table[(size_t)index] : 0.f;
                sum += w[k];
            }
            for (int k = 0; k < width; ++k) w[k] = float(w[k] / sum);
        }
        return values;
    }();
    return rows;
}

// Weights for the source frames first - reach + 1 ... first + reach around a
// position first + fraction (0 <= fraction < 1). They sum to one, so DC and
// integer positions at cutoff 1 pass unchanged.
inline int weights(double fraction, double cutoff, float *out) {
    if (cutoff >= 1) {
        constexpr int width = 2 * taps;
        const double where = fraction * resolution;
        const int row = std::min(resolution - 1, (int)where);
        const float t = float(where - row);
        const float *a = phases().data() + (size_t)row * width, *b = a + width;
        if (t == 0) std::copy(a, b, out);
        else for (int k = 0; k < width; ++k) out[k] = a[k] + t * (b[k] - a[k]);
        return width;
    }
    const auto &table = kernel();
    const int reach = reachFor(cutoff), count = 2 * reach;
    const double scale = cutoff * resolution;
    float sum = 0;
    for (int k = 0; k < count; ++k) {
        const double distance = std::abs(double(k - reach + 1) - fraction) * scale;
        const int index = (int)distance;
        float w = 0;
        if (index < taps * resolution) {
            const float t = float(distance - index);
            w = table[(size_t)index] + t * (table[(size_t)index + 1] - table[(size_t)index]);
        }
        out[k] = w;
        sum += w;
    }
    if (sum != 0 && sum != 1)
        for (int k = 0; k < count; ++k) out[k] /= sum;
    return count;
}

// One interpolated value; `sample(n)` returns the source frame n (0 outside).
template <typename Sample>
float value(Sample &&sample, double frame, double cutoff) {
    const auto first = (std::int64_t)std::floor(frame);
    std::array<float, maximumWeights> w{};
    const int count = weights(frame - double(first), cutoff, w.data());
    const int reach = count / 2;
    float result = 0;
    for (int k = 0; k < count; ++k) result += w[(size_t)k] * sample(first - reach + 1 + k);
    return result;
}
} // namespace catlive::resampling
