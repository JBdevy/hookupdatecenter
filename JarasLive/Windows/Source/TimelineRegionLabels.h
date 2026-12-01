#pragma once
#include "Common.h"
#include "Localization.h"

namespace catlive::timelineRegionLabels {
inline String displayName(const jaras::Part &part) {
    const auto name=text(part.name);
    if (!part.uppercaseName.value_or(true)) return name;
    // Match Part.displayName on Mac: uppercase the name by default while
    // preserving annotations inside parentheses, including nested ones.
    String result, outside;
    int depth=0;
    for (const auto character:name) {
        if (character=='(') {
            result+=unicodeCase(outside);outside.clear();++depth;
        }
        if (depth>0) result+=String::charToString(character);
        else outside+=String::charToString(character);
        if (character==')') depth=std::max(0,depth-1);
    }
    return result+unicodeCase(outside);
}

inline bool isNavigationMarker(const jaras::TimelineMarker &marker) {
    return !marker.tempoBPM && !marker.section.value_or(false);
}

inline const jaras::Part *markerSource(const jaras::Song &song, const jaras::TimelineMarker &marker) {
    if (marker.sourceRegionID)
        for (const auto &part : song.parts)
            if (part.id == *marker.sourceRegionID) return &part;
    return nullptr;
}

inline std::set<ID> parents(const jaras::Song &song) {
    std::set<ID> result;
    for (const auto &part : song.parts) if (part.parentRegionID) result.insert(*part.parentRegionID);
    return result;
}
inline String identifier(const jaras::Song &song, size_t index, const std::set<ID> &parents) {
    if (index >= song.parts.size() || song.parts[index].parentRegionID) return {};
    const auto &part = song.parts[index];
    if (parents.count(part.id)) return localization::translate("Special");
    // Like the Mac header, the number belongs to the persisted region, not its
    // chronological position or the currently selected playlist.
    return String::formatted("%dst  %02d", part.pitchSemitones.value_or(0), (int)index + 1);
}

// Match the Mac's region-boundary clipping, including overlapping regions.
// A linked song marker belongs to its unified parent; other markers use the
// earliest end of the root regions that contain their position.
inline double markerRegionEnd(const jaras::Song &song, const jaras::TimelineMarker &marker) {
    double end=std::numeric_limits<double>::infinity();
    for(const auto &part:song.parts) {
        if(part.parentRegionID) continue;
        if(marker.unifiedRegionID && *marker.unifiedRegionID==part.id) return part.endTime;
        if(part.startTime<=marker.position && marker.position<part.endTime) end=std::min(end,part.endTime);
    }
    return end;
}
inline bool isArrangementMarker(const jaras::TimelineMarker &marker) {
    return !marker.tempoBPM && marker.section.value_or(false) && !marker.unifiedRegionID && !marker.sourceRegionID;
}

inline std::map<ID, double> sectionMarkerEnds(const jaras::Song &song, const std::vector<jaras::TimelineMarker> &markers) {
    std::vector<const jaras::TimelineMarker *> parts;
    std::map<ID, std::vector<double>> unifiedCues;
    std::set<ID> flaggedChildren;
    for (const auto &marker : markers) {
        if (isArrangementMarker(marker)) parts.push_back(&marker);
        if (!marker.tempoBPM && marker.unifiedRegionID) {
            unifiedCues[*marker.unifiedRegionID].push_back(marker.position);
            if (marker.sourceRegionID) flaggedChildren.insert(*marker.sourceRegionID);
        }
    }
    if (parts.empty()) return {};
    std::stable_sort(parts.begin(), parts.end(), [](auto a, auto b) { return a->position < b->position; });
    for (const auto &part : song.parts)
        if (part.parentRegionID && !flaggedChildren.count(part.id))
            unifiedCues[*part.parentRegionID].push_back(part.startTime);
    for (auto &cue : unifiedCues) std::sort(cue.second.begin(), cue.second.end());
    std::map<ID, const jaras::Part *> byID;
    for (const auto &part : song.parts) byID.emplace(part.id, &part);
    std::map<ID, double> result;
    std::map<std::optional<ID>, std::pair<double, double>> sectionTimes;
    for (auto it = parts.rbegin(); it != parts.rend(); ++it) {
        const auto &marker = **it;
        const double current = marker.position;
        const jaras::Part *root = nullptr;
        if (marker.regionOwnerID) {
            if (auto owner = byID.find(*marker.regionOwnerID); owner != byID.end()) {
                const auto group = byID.find(owner->second->parentRegionID.value_or(owner->first));
                if (group != byID.end() && group->second->startTime <= current && current < group->second->endTime) root = group->second;
            }
        }
        if (!root) {
            if (const auto owner = jaras::regionMovementOwner(song, current); owner && byID.count(*owner)) root = byID.at(*owner);
        }
        const auto rootID = root ? std::optional<ID>{root->id} : std::nullopt;
        double next = std::numeric_limits<double>::infinity();
        if (const auto later = sectionTimes.find(rootID); later != sectionTimes.end())
            next = later->second.first == current ? later->second.second : later->second.first;
        sectionTimes[rootID] = {current, next};
        double end = std::min(next, root ? root->endTime : song.duration);
        if (root) {
            if (const auto cues = unifiedCues.find(root->id); cues != unifiedCues.end()) {
                const auto boundary = std::upper_bound(cues->second.begin(), cues->second.end(), current);
                if (boundary != cues->second.end()) end = std::min(end, *boundary);
            }
        }
        if (end > current) result.emplace(marker.id, end);
    }
    return result;
}
inline float markerHeadWidth(double position, double next, double regionEnd, float naturalWidth, double scale) {
    const auto available=std::min({(double)naturalWidth,(next-position)*scale-3,(regionEnd-position)*scale});
    return available>=18 ? (float)available : 0.f;
}

inline float programChangeHeadWidth(const jaras::Song &song, double position, float naturalWidth, double scale) {
    double end=std::numeric_limits<double>::infinity();
    for(const auto &part:song.parts)
        if(!part.parentRegionID && part.startTime<=position && position<part.endTime)
            end=std::min(end,part.endTime);
    return markerHeadWidth(position,std::numeric_limits<double>::infinity(),end,naturalWidth,scale);
}

inline String marker(const jaras::Song &song, const jaras::TimelineMarker &value) {
    if (value.tempoBPM)
        return String::formatted("%g  %d/%d",*value.tempoBPM,value.tempoBeats.value_or(4),value.tempoUnit.value_or(4));
    if (value.sourceRegionID)
        for (const auto &part : song.parts)
            if (part.id == *value.sourceRegionID)
                return String(part.pitchSemitones.value_or(0)) + "st  " + text(value.name);
    return value.section.value_or(false) ? unicodeCase(text(value.name)) : text(value.name);
}
}
