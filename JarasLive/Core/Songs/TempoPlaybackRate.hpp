#pragma once
#include "Song.hpp"
#include <cmath>
#include <algorithm>
#include <limits>
#include <queue>
#include <tuple>
namespace jaras::tempoPlayback {
// Region-owned tempo stops at the song boundary without a persisted reset marker.
inline double markerEnd(const Song& song,const TimelineMarker& marker) {
    const auto folder=[&](const auto& part){return std::any_of(song.parts.begin(),song.parts.end(),[&](const auto& child){return child.parentRegionID==part.id;});};
    const auto id=marker.regionOwnerID;
    const auto found=id?std::find_if(song.parts.begin(),song.parts.end(),[&](const auto& p){return p.id==*id;}):song.parts.end();
    const Part* owner=found==song.parts.end()?nullptr:&*found;
    if(!owner)return std::numeric_limits<double>::infinity();
    double end=owner->endTime;
    if(!folder(*owner))for(const auto& next:song.parts)
        if(!folder(next) && next.startTime>owner->startTime && (!owner->parentRegionID || next.parentRegionID==owner->parentRegionID))end=std::min(end,next.startTime);
    return end;
}
inline const TimelineMarker* active(const Song& song,double position) {
    const TimelineMarker* result=nullptr;
    if(song.markers)for(const auto& marker:*song.markers)
        if(marker.tempoBPM && marker.position<=position && position<markerEnd(song,marker) &&
           (!result || marker.position>result->position || (marker.position==result->position && marker.id>result->id)))result=&marker;
    return result;
}
inline double curveSlope(const TimelineMarker& marker, const TimelineMarker* next, double end) {
    if (marker.tempoCurve != "linear" || !next || next->position <= marker.position || next->position > end) return 0;
    return (*next->tempoBPM - *marker.tempoBPM) / (next->position - marker.position);
}
inline double bpmAt(const Song& song, double position) {
    const auto* marker = active(song, position);
    if (!marker) return song.bpm;
    if (marker->tempoCurve != "linear") return *marker->tempoBPM;
    const TimelineMarker* next = nullptr;
    for (const auto& candidate : *song.markers) if (candidate.tempoBPM && candidate.position > marker->position &&
        (!next || candidate.position < next->position || (candidate.position == next->position && candidate.id > next->id))) next = &candidate;
    if (!next || next->position <= position) return *marker->tempoBPM;
    return *marker->tempoBPM + curveSlope(*marker, next, markerEnd(song, *marker)) * (position - marker->position);
}
struct ClockSection {
    double start, end, bpm;
    int beats, unit;
    double bpmSlope = 0;
};
inline bool hasLinearTempo(const Song& song) {
    return song.markers && std::any_of(song.markers->begin(), song.markers->end(),
        [](const auto& marker) { return marker.tempoCurve == "linear"; });
}
inline std::vector<ClockSection> clockSections(const Song& song, double end, bool respectOwnership = true) {
    if (!(end > 0)) return {};
    struct MarkerSpan { const TimelineMarker* marker; double end; double slope = 0; };
    std::vector<MarkerSpan> spans;
    std::vector<double> edges{0, end};
    if (song.markers) for (const auto& marker : *song.markers) {
        if (!marker.tempoBPM || !std::isfinite(marker.position) || marker.position < 0) continue;
        const double limit = respectOwnership ? markerEnd(song, marker) : std::numeric_limits<double>::infinity();
        spans.push_back({&marker, limit});
        if (marker.position < end) edges.push_back(marker.position);
        if (limit > 0 && limit < end) edges.push_back(limit);
    }
    std::sort(spans.begin(), spans.end(), [](const auto& a, const auto& b) {
        return std::tie(a.marker->position, a.marker->id) < std::tie(b.marker->position, b.marker->id);
    });
    const TimelineMarker* next = nullptr;
    for (size_t endGroup = spans.size(); endGroup > 0;) {
        const auto* latest = spans[endGroup - 1].marker;
        auto startGroup = endGroup - 1;
        while (startGroup > 0 && spans[startGroup - 1].marker->position == latest->position) --startGroup;
        for (auto i = startGroup; i < endGroup; ++i)
            spans[i].slope = curveSlope(*spans[i].marker, next, spans[i].end);
        next = latest;
        endGroup = startGroup;
    }
    std::sort(edges.begin(), edges.end());
    edges.erase(std::unique(edges.begin(), edges.end()), edges.end());
    std::priority_queue<size_t> active;
    size_t n = 0;
    std::vector<ClockSection> result;
    result.reserve(edges.size() - 1);
    for (size_t i = 0; i + 1 < edges.size(); ++i) {
        const double start = edges[i], stop = edges[i + 1];
        while (n < spans.size() && spans[n].marker->position <= start) active.push(n++);
        while (!active.empty() && spans[active.top()].end <= start) active.pop();
        if (active.empty()) {
            result.push_back({start, stop, song.bpm, song.beatsPerBar, song.beatUnit});
        } else {
            const auto& span = spans[active.top()];
            const auto& marker = *span.marker;
            const double slope = active.top() + 1 == n ? span.slope : 0;
            result.push_back({start, stop, *marker.tempoBPM + slope * (start - marker.position),
                              marker.tempoBeats.value_or(4), marker.tempoUnit.value_or(4), slope});
        }
    }
    return result;
}
inline bool follows(const Song& song,const TimelineMarker& marker) {
    const auto mode=marker.tempoTimebase.value_or("global");
    return mode=="relative" || (mode=="global" && song.timeSettings.value_or(ProjectTimeSettings{}).timebase==ProjectTimebase::relative);
}
inline const TimelineMarker* regionAnchor(const Song& song, const ID& owner) {
    if (song.markers) for (const auto& marker : *song.markers)
        if (marker.regionOwnerID == owner && marker.regionTempoAnchor.value_or(false) && marker.tempoBPM && marker.tempoPlaybackRate) return &marker;
    return nullptr;
}
inline double rate(const Song& song,const TimelineMarker& marker) {
    if (!marker.regionTempoAnchor.value_or(false) && marker.regionOwnerID)
        if (const auto* anchor = regionAnchor(song, *marker.regionOwnerID)) return *anchor->tempoPlaybackRate;
    if(marker.tempoPlaybackRate)return *marker.tempoPlaybackRate;
    return marker.tempoBPM && follows(song,marker) ? *marker.tempoBPM/marker.tempoReferenceBPM.value_or(song.bpm) : 1.;
}
inline void edited(const Song& before,const TimelineMarker* previous,TimelineMarker& next) {
    if(!next.tempoBPM){next.tempoPlaybackRate.reset();next.regionTempoAnchor.reset();return;}
    const auto owner = previous && previous->regionOwnerID ? previous->regionOwnerID : next.regionOwnerID;
    if (owner) if (const auto* anchor = regionAnchor(before, *owner)) {
        next.regionTempoAnchor = previous ? previous->regionTempoAnchor : std::nullopt;
        next.tempoPlaybackRate = anchor->tempoPlaybackRate;
        return;
    }
    if(previous && previous->tempoBPM) {
        const double prior=rate(before,*previous);
        next.tempoPlaybackRate=follows(before,next)?prior*(*next.tempoBPM/ *previous->tempoBPM):prior;
    } else if(!next.tempoPlaybackRate) {
        const auto* active=tempoPlayback::active(before,next.position);
        const double prior=active?rate(before,*active):1.;
        const double oldBPM=active?*active->tempoBPM:before.bpm;
        next.tempoPlaybackRate=follows(before,next)?prior*(*next.tempoBPM/oldBPM):prior;
    }
}
// Follow mode controls future edits; it never undoes audio already stretched.
inline void retainRates(Song& song) {
    if(song.markers)for(auto& marker:*song.markers)if(marker.tempoBPM)
        marker.tempoPlaybackRate=rate(song,marker);
}
}
