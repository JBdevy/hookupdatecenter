#pragma once
#include <algorithm>
#include <cmath>
#include <vector>

namespace jaras {
struct PluginTransport {
    double seconds = 0, quarterNotes = 0, tempo = 120;
    int numerator = 4, denominator = 4;
    bool playing = false;
    double barStartQuarterNotes = 0;
};

struct TempoPhase {
    double bpm = 120, slope = 0;
    double tempoAt(double elapsed) const noexcept { return slope == 0 ? bpm : bpm + slope * elapsed; }
    double quartersAt(double elapsed) const noexcept { return elapsed * (bpm + (slope == 0 ? 0 : slope * elapsed / 2)) / 60; }
    double secondsAt(double quarters) const noexcept {
        if (slope == 0) return 60 * quarters / bpm;
        return 120 * quarters / (bpm + std::sqrt(std::max(0., bpm * bpm + 120 * slope * quarters)));
    }
};

// Construct and replace on control. Queries on the render thread neither
// allocate nor lock. Quarter notes accumulate across tempo changes; a tempo
// marker starts a new measure, matching the timeline's bar numbering.
class PluginTempoMap {
public:
    struct Point { double seconds = 0, bpm = 120; int beats = 4, unit = 4; double bpmSlope = 0; };
    PluginTempoMap() = default;
    explicit PluginTempoMap(std::vector<Point> points) {
        std::stable_sort(points.begin(), points.end(), [](const auto& a, const auto& b) { return a.seconds < b.seconds; });
        for (const auto& p : points) {
            if (!std::isfinite(p.seconds) || p.seconds < 0 || !std::isfinite(p.bpm) || p.bpm <= 0 || p.beats <= 0 || p.unit <= 0) continue;
            if (sections.empty() && p.seconds > 0) sections.push_back({{}, 0});
            if (!sections.empty() && sections.back().point.seconds == p.seconds) sections.pop_back();
            const double quarter = sections.empty() ? 0 : sections.back().quarter +
                sections.back().phase().quartersAt(p.seconds - sections.back().point.seconds);
            sections.push_back({p, quarter});
        }
    }
    PluginTransport at(double seconds, bool playing) const noexcept {
        const Section fallback{{}, 0};
        auto found = std::upper_bound(sections.begin(), sections.end(), seconds,
            [](double time, const Section& s) { return time < s.point.seconds; });
        const auto& s = found == sections.begin() ? (sections.empty() ? fallback : sections.front()) : *--found;
        const auto phase = s.phase();
        const double elapsed = std::max(0., seconds - s.point.seconds);
        const double offset = phase.quartersAt(elapsed);
        const double bar = s.point.beats * 4. / s.point.unit;
        return {seconds, s.quarter + offset, phase.tempoAt(elapsed), s.point.beats, s.point.unit, playing,
                s.quarter + std::floor(offset / bar + 1e-10) * bar};
    }
    double nextBeatAfter(double seconds, bool bar = false) const noexcept {
        constexpr double epsilon = 1e-9;
        const auto next = std::upper_bound(sections.begin(), sections.end(), seconds + epsilon,
            [](double time, const Section &section) { return time < section.point.seconds; });
        const auto point = next == sections.begin() ? Point{} : (next - 1)->point;
        const TempoPhase phase{point.bpm, point.bpmSlope};
        const double beat = (4. / point.unit) * (bar ? point.beats : 1);
        const double quarter = (std::floor(phase.quartersAt(seconds - point.seconds + epsilon) / beat) + 1) * beat;
        if (next != sections.end() && quarter >= phase.quartersAt(next->point.seconds - point.seconds))
            return next->point.seconds;
        const double boundary = point.seconds + phase.secondsAt(quarter);
        return next == sections.end() ? boundary : std::min(boundary, next->point.seconds);
    }
    void swap(PluginTempoMap& other) noexcept { sections.swap(other.sections); }
private:
    struct Section {
        Point point; double quarter;
        TempoPhase phase() const noexcept { return {point.bpm, point.bpmSlope}; }
    };
    std::vector<Section> sections;
};
}
