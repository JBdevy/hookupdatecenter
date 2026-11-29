#pragma once
#include "PluginTransport.hpp"
#include "../Project/Models.hpp"
#include "../Songs/TempoPlaybackRate.hpp"

namespace jaras {
inline std::vector<PluginTempoMap::Point> pluginTempoPoints(const Song& song) {
    std::vector<PluginTempoMap::Point> points;
    for (const auto& section : tempoPlayback::clockSections(song, std::numeric_limits<double>::infinity(), tempoPlayback::hasLinearTempo(song)))
        points.push_back({section.start, section.bpm, section.beats, section.unit, section.bpmSlope});
    return points;
}
inline PluginTempoMap pluginTempoMap(const Song& song) { return PluginTempoMap(pluginTempoPoints(song)); }
}
