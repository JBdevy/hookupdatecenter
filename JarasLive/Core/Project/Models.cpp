#include "../Tracks/ElasticTime.hpp"
#include <map>
#include <functional>
#include "Models.hpp"
#include "../../WindowsNative/ThirdParty/nlohmann/json.hpp"
#include <cmath>
#include <set>
#include <algorithm>
#include <stdexcept>
#include <unordered_map>
namespace jaras {
// Imported region boundaries are commonly rounded to microseconds while item
// positions retain sample/tempo precision. Less than one microsecond is the
// same placement edge; it is still below one sample at 384 kHz.
static constexpr double regionPlacementTolerance = 1e-6;
static constexpr int regionOwnershipVersion = 4;
// Membership is established on placement, never by moving a region across material.
static std::optional<ID> resolveRegionOwner(const Song& song, double start, std::optional<double> end, bool legacy) {
    const Part* selected = nullptr;
    for (const auto& part : song.parts) {
        if (start < part.startTime - regionPlacementTolerance || start >= part.endTime - regionPlacementTolerance || (end && *end > part.endTime + regionPlacementTolerance)) continue;
        if (!selected || (part.parentRegionID.has_value() != selected->parentRegionID.has_value() ? part.parentRegionID.has_value() :
            !legacy && part.parentRegionID && part.parentRegionID == selected->parentRegionID && part.startTime != selected->startTime ? part.startTime > selected->startTime :
            part.endTime - part.startTime != selected->endTime - selected->startTime ? part.endTime - part.startTime < selected->endTime - selected->startTime : part.id < selected->id)) selected = &part;
    }
    return selected ? std::optional<ID>(selected->id) : std::nullopt;
}
std::optional<ID> regionOwnerAt(const Song& song, double start, std::optional<double> end) {
    return resolveRegionOwner(song, start, end, false);
}
bool regionOwns(const Song& song, const ID& root, const std::optional<ID>& owner) {
    if (!owner) return false;
    if (*owner == root) return true;
    for (const auto& part : song.parts) if (part.id == *owner) return part.parentRegionID == root;
    return false;
}
std::optional<ID> regionMovementOwner(const Song& song, double start, std::optional<double> end,
                                    const std::optional<ID>& preferred) {
    const Part* selected = nullptr;
    double largest = 0;
    for (const auto& part : song.parts) {
        if (part.parentRegionID) continue;
        const double overlap = end ? std::max(0.0, std::min(*end, part.endTime) - std::max(start, part.startTime))
            : start >= part.startTime - regionPlacementTolerance && start < part.endTime - regionPlacementTolerance ? 1.0 : 0.0;
        if (overlap <= 0) continue;
        const bool same = selected && std::abs(overlap - largest) <= 1e-9;
        const bool preferredHere = regionOwns(song, part.id, preferred);
        const bool preferredBefore = selected && regionOwns(song, selected->id, preferred);
        if (!selected || overlap > largest + 1e-9 || (same &&
            (preferredHere != preferredBefore ? preferredHere :
             part.endTime - part.startTime != selected->endTime - selected->startTime
                ? part.endTime - part.startTime < selected->endTime - selected->startTime : part.id < selected->id))) {
            selected = &part; largest = overlap;
        }
    }
    return selected ? std::optional<ID>(selected->id) : std::nullopt;
}
std::optional<ID> regionOwnerForMedia(const Song& song, double start, double end,
                                    const std::optional<ID>& preferred) {
    if (!std::isfinite(start) || !std::isfinite(end) || end <= start) return regionOwnerAt(song, start);
    const auto rootID = regionMovementOwner(song, start, end, preferred);
    if (!rootID) return regionOwnerAt(song, start);
    const auto root = std::find_if(song.parts.begin(), song.parts.end(), [&](const auto& part) { return part.id == *rootID; });
    if (root == song.parts.end()) return regionOwnerAt(song, start);
    if (auto owner = dominantUnifiedOwner(song, *root, start, end, preferred)) return owner;
    return regionOwnerAt(song, start);
}
const Part* chordRegion(const Song& song, double position) {
    const auto id = regionOwnerAt(song, position);
    if (!id) return nullptr;
    for (const auto& part : song.parts)
        if (part.id == *id && part.startTime <= position && position < part.endTime) return &part;
    return nullptr;
}
const ChordMarker* chordAt(const Song& song, double position) {
    if (std::none_of(song.tracks.begin(), song.tracks.end(), [](const auto& track) {
        return track.role.id == "chords" && !track.chordMarkers.empty();
    })) return nullptr;
    const auto* region = chordRegion(song, position);
    if (!region) return nullptr;
    const auto offset = position - region->startTime;
    const ChordMarker* current = nullptr;
    for (const auto& track : song.tracks)
        if (track.role.id == "chords")
            for (const auto& marker : track.chordMarkers)
                if (marker.regionID == region->id && marker.offset <= offset && (!current || marker.offset > current->offset))
                    current = &marker;
    return current;
}
std::optional<ID> dominantUnifiedOwner(const Song& song, const Part& root, double start, double end,
                                      const std::optional<ID>& preferred) {
    std::vector<std::pair<double, const Part*>> children;
    for (const auto& part : song.parts) if (part.parentRegionID == root.id) {
        double boundary = part.startTime;
        if (song.markers) for (const auto& marker : *song.markers)
            if (marker.sourceRegionID == part.id && marker.unifiedRegionID == root.id) { boundary = marker.position; break; }
        children.emplace_back(boundary, &part);
    }
    std::sort(children.begin(), children.end(), [](const auto& a, const auto& b) {
        return a.first == b.first ? a.second->id < b.second->id : a.first < b.first;
    });
    const Part* winner = nullptr;
    double largest = 0;
    for (std::size_t i = 0; i < children.size(); ++i) {
        const double left = std::max(root.startTime, children[i].first);
        const double right = std::min(root.endTime, i + 1 < children.size() ? children[i + 1].first : root.endTime);
        const double overlap = std::max(0.0, std::min(end, right) - std::max(start, left));
        if (overlap > largest + 1e-9 || (overlap > 0 && std::abs(overlap - largest) <= 1e-9 && preferred == children[i].second->id)) {
            winner = children[i].second; largest = overlap;
        }
    }
    return winner ? std::optional<ID>(winner->id) : std::nullopt;
}
bool markerMovesWithRegion(const Song& song, const TimelineMarker& marker, const ID& root) {
    return marker.unifiedRegionID == root ||
        regionMovementOwner(song, marker.position, {}, marker.regionOwnerID ? marker.regionOwnerID : marker.sourceRegionID) == root;
}
void synchronizeRegionOwnership(Project& project, const Project* previous) {
    for (auto& song : project.songs) {
        const Song* old = nullptr;
        if (previous) for (const auto& candidate : previous->songs) if (candidate.id == song.id) { old = &candidate; break; }
        const bool initialize = !song.regionOwnershipInitialized;
        // Earlier documents persisted nil when an onset was a fraction of a
        // microsecond before its rounded region start. Repair only that narrow
        // old boundary case, once at load. Nil within a region remains loose;
        // subsequent loads must never acquire items covered by a region move.
        const bool repairRoundedBoundary = !old && !initialize && song.regionOwnershipVersion < 2;
        const bool repairUnifiedOverlap = !old && !initialize && song.regionOwnershipVersion < 3;
        const bool repairUnifiedMajority = !old && !initialize && song.regionOwnershipVersion < 4;
        const auto repairOverlap = [&](std::optional<ID>& owner, double position) {
            // Old placement preferred the shortest song, assigning incoming
            // onsets to an outgoing tail. Repair only that legacy choice among
            // siblings. Preserve loose items and explicit foreign ownership.
            if (!repairUnifiedOverlap || !owner || owner != resolveRegionOwner(song, position, {}, true)) return;
            const auto incoming = regionOwnerAt(song, position);
            if (!incoming || incoming == owner) return;
            const Part* from = nullptr;
            const Part* to = nullptr;
            for (const auto& part : song.parts) {
                if (part.id == *owner) from = &part;
                if (part.id == *incoming) to = &part;
            }
            if (from && to && from->parentRegionID && from->parentRegionID == to->parentRegionID &&
                to->startTime > from->startTime) owner = incoming;
        };
        const auto roundedBoundaryOwner = [&](double position) -> std::optional<ID> {
            if (!repairRoundedBoundary) return {};
            const auto owner = regionOwnerAt(song, position);
            if (!owner) return {};
            const auto part = std::find_if(song.parts.begin(), song.parts.end(), [&](const auto& value) { return value.id == *owner; });
            const double gap = part->startTime - position;
            return gap > 1e-8 && gap <= regionPlacementTolerance ? owner : std::nullopt;
        };
        const auto valid = [&](const std::optional<ID>& owner) { return !owner || std::any_of(song.parts.begin(), song.parts.end(), [&](const auto& part) { return part.id == *owner; }); };
        const auto regionMoved = [&](const std::optional<ID>& owner) {
            if (!old || !owner) return false;
            const auto a = std::find_if(old->parts.begin(), old->parts.end(), [&](const auto& p) { return p.id == *owner; });
            const auto b = std::find_if(song.parts.begin(), song.parts.end(), [&](const auto& p) { return p.id == *owner; });
            return a != old->parts.end() && b != song.parts.end() && (a->startTime != b->startTime || a->endTime != b->endTime);
        };
        std::unordered_map<ID, const AudioClip*> oldClips;
        std::unordered_map<ID, const TimelineMarker*> oldMarkers;
        Song created;
        if (old) {
            for (const auto& t : old->tracks) for (const auto& c : t.clips) oldClips[c.id] = &c;
            if (old->markers) for (const auto& m : *old->markers) oldMarkers[m.id] = &m;
            for (const auto& p : song.parts) if (!p.parentRegionID &&
                std::none_of(old->parts.begin(), old->parts.end(), [&](const auto& q) { return q.id == p.id; }) &&
                std::none_of(song.parts.begin(), song.parts.end(), [&](const auto& child) { return child.parentRegionID == p.id; })) created.parts.push_back(p);
        }
        for (auto& track : song.tracks) for (auto& clip : track.clips) {
            // Generated Timecode has an explicit owner even when its edges extend.
            if (track.role.id == "timecode" && !track.importedTimecodeItems) continue;
            // Splitting and trimming generated clicks must keep the enclosing
            // song, even when the new edge falls inside a unified child region.
            if (track.role.id == "generatedClick" && !clip.audioFile && clip.regionOwnerID && valid(clip.regionOwnerID)) continue;
            const auto priorEntry = oldClips.find(clip.id);
            const AudioClip* prior = priorEntry == oldClips.end() ? nullptr : priorEntry->second;
            const auto placementOwner = [&] { return (clip.audioFile || track.audioFile)
                ? regionOwnerForMedia(song, clip.startTime, clip.startTime + clip.duration, clip.regionOwnerID)
                : regionOwnerAt(song, clip.startTime); };
            if (initialize || (old && !prior)) clip.regionOwnerID = placementOwner();
            else if (prior && clip.startTime != prior->startTime && !regionMoved(prior->regionOwnerID)) clip.regionOwnerID = placementOwner();
            else if (!valid(clip.regionOwnerID)) clip.regionOwnerID.reset();
            else if (prior && !clip.regionOwnerID) clip.regionOwnerID = regionOwnerAt(created, clip.startTime);
            else if (!clip.regionOwnerID) clip.regionOwnerID = roundedBoundaryOwner(clip.startTime);
            repairOverlap(clip.regionOwnerID, clip.startTime);
            if (repairUnifiedMajority && (clip.audioFile || track.audioFile) && clip.regionOwnerID) {
                const auto dominant = regionOwnerForMedia(song, clip.startTime, clip.startTime + clip.duration, clip.regionOwnerID);
                if (dominant && dominant != clip.regionOwnerID) {
                    const auto member = std::find_if(song.parts.begin(), song.parts.end(), [&](const auto& part) { return part.id == *dominant; });
                    double incomingBoundary = member == song.parts.end() ? 0 : member->startTime;
                    if (member != song.parts.end() && song.markers) for (const auto& marker : *song.markers)
                        if (marker.sourceRegionID == member->id && marker.unifiedRegionID == member->parentRegionID) {
                            incomingBoundary = marker.position; break;
                        }
                    if (member != song.parts.end() && member->parentRegionID &&
                        clip.startTime < incomingBoundary - regionPlacementTolerance &&
                        regionOwns(song, *member->parentRegionID, clip.regionOwnerID))
                        clip.regionOwnerID = dominant;
                }
            }
        }
        if (song.markers) for (auto& marker : *song.markers) {
            const auto priorEntry = oldMarkers.find(marker.id);
            const TimelineMarker* prior = priorEntry == oldMarkers.end() ? nullptr : priorEntry->second;
            if (marker.unifiedRegionID) marker.regionOwnerID = marker.sourceRegionID ? marker.sourceRegionID : marker.unifiedRegionID;
            else if (initialize || (old && !prior)) marker.regionOwnerID = regionOwnerAt(song, marker.position);
            else if (prior && marker.position != prior->position && !regionMoved(prior->regionOwnerID)) marker.regionOwnerID = regionOwnerAt(song, marker.position);
            else if (!valid(marker.regionOwnerID)) marker.regionOwnerID.reset();
            else if (prior && !marker.regionOwnerID) marker.regionOwnerID = regionOwnerAt(created, marker.position);
            else if (!marker.regionOwnerID) marker.regionOwnerID = roundedBoundaryOwner(marker.position);
            if (!marker.unifiedRegionID) repairOverlap(marker.regionOwnerID, marker.position);
        }
        song.regionOwnershipInitialized = true;
        song.regionOwnershipVersion = std::max(song.regionOwnershipVersion, regionOwnershipVersion);
    }
}
void orderSpecialTracks(Project& project) {
    for (auto& song : project.songs) if (song.markers) {
        std::set<ID> endpoints;
        for (const auto& part : song.parts) for (const auto& loop : part.multiLoops) { endpoints.insert(loop.marker1); endpoints.insert(loop.marker2); }
        for (auto& marker : *song.markers) if (!marker.tempoBPM) {
            if (endpoints.count(marker.id)) { marker.section = true; marker.loopSection = true; }
            if (marker.section.value_or(false) && marker.loopSection.value_or(false)) marker.color = loopSectionColor;
        }
    }
    const auto rank = [](const Track& track) {
        return track.role.id == "programChange" ? -1 : track.role.id == "timecode" ? 0 : track.role.id == "teleprompt" ? 1 : track.role.id == "teleprompt2" ? 2 : track.role.id == "chords" ? 3 : track.role.id == "vinhetas" ? 4 : track.role.id == "generatedClick" ? 5 : track.role.id == "video" ? 6 : 7;
    };
    for (auto& song : project.songs) {
        for (auto& track : song.tracks) {
            if (track.role.id == "generatedClick" && track.name == "Click") track.name = "Metronome";
            if (track.instrumentIcon != "png:Sound Effects/glitch" && track.instrumentIcon != "png:Other/waveform") continue;
            if (track.role.id == "generatedClick") track.instrumentIcon = "png:Other/metronome";
            else if (track.role.id == "vinhetas" || !fixedTrackName(track.role).empty()) track.instrumentIcon.reset();
        }
        const auto earlier = [&](const Track& a, const Track& b) { return rank(a) < rank(b); };
        if (!std::is_sorted(song.tracks.begin(), song.tracks.end(), earlier))
            std::stable_sort(song.tracks.begin(), song.tracks.end(), earlier);
    }
}
void validateClipText(const std::string& text) {
    // Reject malformed UTF-8 without imposing a character limit.
    for (size_t index = 0; index < text.size();) {
        const auto first = static_cast<unsigned char>(text[index++]);
        unsigned value = first, continuation = 0, minimum = 0;
        if (first < 0x80) {}
        else if (first >= 0xc2 && first <= 0xdf) { value = first & 0x1f; continuation = 1; minimum = 0x80; }
        else if (first >= 0xe0 && first <= 0xef) { value = first & 0x0f; continuation = 2; minimum = 0x800; }
        else if (first >= 0xf0 && first <= 0xf4) { value = first & 0x07; continuation = 3; minimum = 0x10000; }
        else throw std::invalid_argument("Invalid text encoding");
        if (text.size() - index < continuation) throw std::invalid_argument("Invalid text encoding");
        for (unsigned byte = 0; byte < continuation; ++byte) {
            const auto next = static_cast<unsigned char>(text[index++]);
            if ((next & 0xc0) != 0x80) throw std::invalid_argument("Invalid text encoding");
            value = (value << 6) | (next & 0x3f);
        }
        if (value < minimum || value > 0x10ffff || (value >= 0xd800 && value <= 0xdfff)) throw std::invalid_argument("Invalid text encoding");
    }
}
void validateClipFXJSON(const std::string& json) {
    if (json.empty() || json.size() > 32 * 1024 * 1024) throw std::invalid_argument("Invalid item FX data");
    const auto settings = nlohmann::json::parse(json, nullptr, false);
    if (!settings.is_object()) throw std::invalid_argument("Invalid item FX data");
    const auto checkInstrument = [](const nlohmann::json& parameters, bool inserted) {
        const auto id = parameters.find("instrumentID");
        if (inserted) {
            if (id == parameters.end() || !id->is_string() || id->get_ref<const std::string&>().empty())
                throw std::invalid_argument("Invalid item instrument");
        } else if (id != parameters.end() || parameters.contains("instrumentParameters") || parameters.contains("instrumentBypassed")) {
            throw std::invalid_argument("Invalid item instrument");
        }
    };
    static const std::set<std::string> nativeKinds{
        "Instruments", "Drummer Pad 16", "Drummer Pad 48", "Arpeggiator", "EQ", "Compressor", "Pitch", "Delay", "Reverb", "Limiter", "CatLive Trigger", "Cat Gate", "CatStemSeparation 5"
    };
    auto available = nativeKinds;
    available.insert("Wave LFO"); // One amplitude envelope per item, stored directly in the chain.
    const auto registerEffects = [&](const char* field, const char* prefix) {
        const auto list = settings.find(field);
        if (list == settings.end()) return;
        if (!list->is_array()) throw std::invalid_argument("Invalid item FX selection");
        for (const auto& effect : *list) {
            if (!effect.is_object()) throw std::invalid_argument("Invalid item FX selection");
            const auto id = effect.find("id");
            if (id == effect.end() || !id->is_string() || id->get_ref<const std::string&>().empty() ||
                !available.insert(prefix + id->get_ref<const std::string&>()).second)
                throw std::invalid_argument("Invalid item FX selection");
            if (std::string_view(prefix) == "External:") {
                const auto path = effect.find("path");
                if (path == effect.end() || !path->is_string() || path->get_ref<const std::string&>().empty())
                    throw std::invalid_argument("Invalid item VST3 effect");
            } else {
                const auto kind = effect.find("kind");
                if (kind != effect.end() && (!kind->is_string() || !nativeKinds.count(kind->get_ref<const std::string&>())))
                    throw std::invalid_argument("Invalid native item FX");
                const auto parameters = effect.find("settings");
                const bool instrument = kind != effect.end() && *kind == "Instruments";
                if (parameters != effect.end()) checkInstrument(*parameters, instrument);
                else if (instrument) throw std::invalid_argument("Invalid item instrument");
            }
        }
    };
    registerEffects("externalPlugins", "External:");
    registerEffects("instances", "Native:");
    const auto inserted = settings.find("inserted");
    if (inserted == settings.end() || !inserted->is_array()) throw std::invalid_argument("Invalid item FX selection");
    std::set<std::string> used;
    for (const auto& effect : *inserted) {
        if (!effect.is_string()) throw std::invalid_argument("Invalid item FX selection");
        const auto& key = effect.get_ref<const std::string&>();
        if (!available.count(key) || !used.insert(key).second) throw std::invalid_argument("Invalid item FX selection");
    }
    checkInstrument(settings, used.count("Instruments") != 0);
}
void validateRegionSetlist(const Project& p, const RegionSetlist& state) {
    auto require = [](bool valid, const char* message) { if (!valid) throw std::invalid_argument(message); };
    require(!state.automaticSubplaySeconds || (std::isfinite(*state.automaticSubplaySeconds) && *state.automaticSubplaySeconds >= 1 && *state.automaticSubplaySeconds <= 5), "Automatic Subplay time must be between 1 and 5 seconds");
    require(!state.automaticSubplayBars || (*state.automaticSubplayBars >= 1 && *state.automaticSubplayBars <= 5), "Automatic Subplay bars must be between 1 and 5");
    std::set<ID> ids{p.id};
    for (const auto& song : p.songs) {
        ids.insert(song.id);
        for (const auto& track : song.tracks) {
            ids.insert(track.id);
            for (const auto& clip : track.clips) ids.insert(clip.id);
        }
        for (const auto& part : song.parts) ids.insert(part.id);
        if (song.markers) for (const auto& marker : *song.markers) ids.insert(marker.id);
    }
    for (const auto& list : p.setlists) ids.insert(list.id);
    auto unique = [&](const ID& id) { require(!id.empty() && ids.insert(id).second, "Duplicate or empty UUID"); };
        for (const auto& list : state.playlists) {
            unique(list.id);
            require(list.name.find_first_not_of(" \t\r\n") != std::string::npos, "Playlist needs a name and regions");
            auto song = std::find_if(p.songs.begin(), p.songs.end(), [&](const auto& s) { return s.id == list.songId; });
            require(song != p.songs.end(), "Unknown playlist grid");
            if (list.duplicates) for (const auto& duplicate : *list.duplicates) {
                unique(duplicate.id);
                require(list.containsEntry(duplicate.id) &&
                    std::any_of(song->parts.begin(), song->parts.end(), [&](const auto& r) { return r.id == duplicate.regionId && !r.parentRegionID; }),
                    "Invalid duplicate playlist region");
            }
            std::set<ID> seen;
            for (const auto& id : list.regionIds) {
                const auto physical = list.resolvedRegionId(id);
                require(seen.insert(id).second && std::any_of(song->parts.begin(), song->parts.end(), [&](const auto& r) { return r.id == physical; }), "Invalid playlist region");
            }
        }
        if (state.blocks) for (const auto& block : *state.blocks) {
            unique(block.id);
            require(block.name.find_first_not_of(" \t\r\n") != std::string::npos && block.color <= 0xffffff, "Invalid setlist block");
            auto song = std::find_if(p.songs.begin(),p.songs.end(),[&](const auto& s) { return s.id == block.songId; });
            require(song != p.songs.end(), "Unknown block grid");
            if (block.playlistId) {
                auto list = std::find_if(state.playlists.begin(),state.playlists.end(),[&](const auto& l) { return l.id == *block.playlistId && l.songId == block.songId; });
                require(list != state.playlists.end(), "Unknown block playlist");
                require(!block.beforeRegionId || std::find(list->regionIds.begin(),list->regionIds.end(),*block.beforeRegionId) != list->regionIds.end(), "Unknown block region");
            } else require(!block.beforeRegionId || std::any_of(song->parts.begin(),song->parts.end(),[&](const auto& part) { return part.id == *block.beforeRegionId; }), "Unknown block region");
        }
        require(!state.selectedId || std::any_of(state.playlists.begin(), state.playlists.end(), [&](const auto& l) { return l.id == *state.selectedId; }), "Unknown selected playlist");
}
void validateRouting(const Song& song) {
    std::set<ID> audio;
    for (const auto& t : song.tracks) if (fixedTrackName(t.role).empty()) audio.insert(t.id);
    std::map<ID, std::set<ID>> edges;
    auto link = [&](const ID& from, const ID& to) {
        if (from == to || !audio.count(from) || !audio.count(to)) throw std::invalid_argument("Invalid track routing");
        edges[from].insert(to);
    };
    for (const auto& t : song.tracks) {
        if (t.routing) {
            if (!audio.count(t.id)) throw std::invalid_argument("Invalid track routing");
            if (const auto main = t.routing->mainReceiveSlot)
                if (*main < 0 || static_cast<size_t>(*main) >= t.routing->receives.size() ||
                    t.routing->receives[static_cast<size_t>(*main)] || t.role.id == "vinhetas")
                    throw std::invalid_argument("Invalid Main receive");
            for (const auto& id : t.routing->receives) if (id) link(*id,t.id);
            for (const auto& id : t.routing->transmitters) if (id) link(t.id,*id);
        }
        if (t.parentTrackID) for (const auto& patch : t.outputPatches()) if (patch.firstChannel == -2) link(t.id,*t.parentTrackID);
    }
    std::set<ID> visiting, done;
    std::function<void(const ID&)> visit = [&](const ID& id) {
        if (done.count(id)) return;
        if (!visiting.insert(id).second) throw std::invalid_argument("This routing would create an audio feedback loop.");
        for (const auto& next : edges[id]) visit(next);
        visiting.erase(id);done.insert(id);
    };
    for (const auto& id : audio) visit(id);
}
void selectLineInput(Song& song, Track& track, OutputPatch input) {
    const auto assign = [](Track& row, OutputPatch patch) {
        row.inputPatch = patch;
        if (patch.firstChannel > 0) {
            row.midiInput.reset();
            if (row.recordingChannels == 0) row.recordingChannels = patch.channelCount;
        }
    };
    if (!track.stereoLinkPartner) {
        assign(track, input);
        return;
    }
    const auto offset = track.stereoLinkLeft ? 0 : 1;
    const auto first = std::clamp(input.firstChannel - offset, 1, 1023);
    assign(track, input.firstChannel < 0 ? input : OutputPatch{first + offset, 1});
    for (auto& partner : song.tracks) {
        if (partner.id == *track.stereoLinkPartner)
            assign(partner, input.firstChannel < 0 ? input : OutputPatch{first + 1 - offset, 1});
    }
}

void selectMIDIInput(Song& song, Track& track, std::optional<int> slot, bool clearLineInput) {
    if (slot || clearLineInput) selectLineInput(song, track, {-1, 2});
    track.midiInput = slot;
    if (slot && !track.receivesMain()) track.recordingChannels = 0;
}

void reconcileTrackInputs(Project& project) {
    for (auto& song : project.songs) for (auto& track : song.tracks) {
        if (!track.supportsMixerComponents() || !track.midiInput || !track.inputPatch || track.inputPatch->firstChannel <= 0) continue;
        if (track.recordingChannels == 0) selectMIDIInput(song, track, track.midiInput);
        else track.midiInput.reset();
    }
}

void validate(const Project& p) {
    auto require = [](bool valid, const char* message) { if (!valid) throw std::invalid_argument(message); };
    auto finite = [](double x) { return std::isfinite(x); };
    require(p.projectFormatVersion == 1 && p.minimumJarasVersion == "1.0.0", "Unsupported project version");
    require(!p.id.empty() && !p.name.empty(), "Missing project identity");
    auto validatePatch = [&](const OutputPatch& patch, bool masterAllowed, bool groupAllowed = false, bool noneAllowed = false) {
        require(patch.validSource(), "Invalid output patch source");
        if (patch.channelCount == 2 && ((noneAllowed && patch.firstChannel == -1) || (groupAllowed && patch.firstChannel == -2))) return;
        require(patch.firstChannel >= (masterAllowed ? 0 : 1) && patch.firstChannel <= 1024 &&
                patch.channelCount >= 1 && patch.channelCount <= 2 &&
                (patch.firstChannel != 0 || patch.channelCount == 2), "Invalid output patch");
    };
    require(!p.masterColor || *p.masterColor <= 0xffffff, "Invalid master color");
    require(!p.savedCursor || (finite(p.savedCursor->position) && p.savedCursor->position >= 0), "Invalid saved cursor position");
    require(finite(p.masterPan) && p.masterPan >= -1 && p.masterPan <= 1, "Invalid master pan");
    require(finite(p.masterVolume) && p.masterVolume >= 0 && p.masterVolume <= std::pow(10.0, 12.0 / 20.0), "Invalid master volume");
    if (p.masterPatch) validatePatch(*p.masterPatch, false, false, true);
    if (p.masterSecondaryPatch) validatePatch(*p.masterSecondaryPatch, false, false, true);
    if (p.masterOutputs) for (const auto& patch : *p.masterOutputs) validatePatch(patch, false, false, true);
    std::set<ID> ids{p.id}, songIds;
    int programChangeTracks = 0, timecodeTracks = 0, clickTracks = 0, vinhetasTracks = 0;
    auto unique = [&](const ID& id) { require(!id.empty() && ids.insert(id).second, "Duplicate or empty UUID"); };
    for (const auto& s : p.songs) {
        validateRouting(s);
        unique(s.id); songIds.insert(s.id);
        require(finite(s.duration) && s.duration > 0 && finite(s.bpm) && s.bpm > 0, "Invalid song timing");
        require(s.beatsPerBar >= 1 && s.beatsPerBar <= 32 && s.beatUnit >= 1 && s.beatUnit <= 64 && (s.beatUnit & (s.beatUnit - 1)) == 0, "Invalid time signature");
        require(!s.timeSettings || validProjectTimeSettings(*s.timeSettings), "Invalid project timebase");
        std::vector<ID> ancestors;
        std::set<ID> audioTracks;
        for (const auto& t : s.tracks) if (fixedTrackName(t.role).empty()) audioTracks.insert(t.id);
        for (const auto& t : s.tracks) {
            if (t.parentTrackID) {
                const auto parent = std::find(ancestors.begin(), ancestors.end(), *t.parentTrackID);
                require(parent != ancestors.end() && t.id != *t.parentTrackID && audioTracks.count(*t.parentTrackID), "Invalid track group");
                ancestors.erase(parent + 1, ancestors.end());
            } else ancestors.clear();
            ancestors.push_back(t.id);
            unique(t.id);
            const auto fixed = fixedTrackName(t.role);
            require(fixed.empty() || ((t.name == fixed || (t.role.id == "generatedClick" && t.name == "Metronome") || (t.role.id == "teleprompt" && t.name == "Teleprompter")) && (!t.solo || t.role.id == "video" || t.role.id == "generatedClick" || t.role.id == "programChange") && !t.parentTrackID), "Invalid special track");
            const bool textTrack = isTeleprompterRole(t.role) || t.role.id == "chords";
            if (textTrack || t.role.id == "video") {
                std::vector<const AudioClip*> ordered;
                // Teleprompter lyrics may stack; only its media layer is exclusive.
                for (int layer = isTeleprompterRole(t.role) ? 1 : 0; layer < (isTeleprompterRole(t.role) ? 2 : 1); ++layer) {
                ordered.clear();
                for (const auto& clip : t.clips) {
                    const bool media = clip.adjustedVideo || (clip.audioFile && clip.audioFile->path.rfind("Videos/", 0) == 0);
                    if (!isTeleprompterRole(t.role) || media == (layer == 1)) ordered.push_back(&clip);
                }
                std::sort(ordered.begin(), ordered.end(), [](const auto* a, const auto* b) { return a->startTime < b->startTime; });
                for (size_t index = 1; index < ordered.size(); ++index)
                    require(ordered[index-1]->startTime + ordered[index-1]->duration <= ordered[index]->startTime + 0.0000001,
                            "Teleprompter, Video and Chords items cannot overlap");
                }
            }
            require(!textTrack || (!t.mute && !t.fxJSON && !t.audioFile && !t.midiInput && !t.midiChannel && !t.recordingFormat && !t.recordingChannels), "Text tracks cannot contain audio controls");
            if (t.role.id == "vinhetas") require(++vinhetasTracks <= 1, "Only one VINHETAS-FX track is allowed");
            if (t.role.id == "programChange") {
                require(++programChangeTracks <= 1, "Only one Program Change track is allowed");
                require(t.clips.empty() && !t.audioFile && !t.fxJSON && !t.parentTrackID && !t.inputPatch && !t.recordingChannels,
                        "Program Change tracks accept only program markers");
                std::set<ID> ids;
                std::vector<double> positions;for(const auto &m:t.programChanges)positions.push_back(m.position);
                std::sort(positions.begin(),positions.end());double first=-std::numeric_limits<double>::infinity();int count=0;
                for(double at:positions){if(std::abs(at-first)>=.000001){first=at;count=0;}require(++count<=6,"Only six Program Change markers are allowed at the same position");}
                for (const auto &marker : t.programChanges)
                    require(!marker.id.empty() && finite(marker.position) && marker.position >= 0 && marker.program >= 0 && marker.program <= 127 &&
                            marker.channel >= 1 && marker.channel <= 16 && ids.insert(marker.id).second && (!marker.output || (*marker.output>=1 && *marker.output<=6)),
                            "Invalid Program Change marker");
            } else require(t.programChanges.empty() && !t.midiOutput, "Program Change settings require a Program Change track");
            if (!t.chordMarkers.empty()) {
                require(t.role.id == "chords", "Chord markers require a Chords track");
                std::set<ID> ids;
                for (const auto& marker : t.chordMarkers)
                    require(!marker.id.empty() && !marker.regionID.empty() && finite(marker.offset) && marker.offset >= 0 &&
                            !marker.name.empty() && ids.insert(marker.id).second, "Invalid chord marker");
            }
            if (t.midiOutputChannel)
                require(t.supportsMixerComponents() && *t.midiOutputChannel >= 1 && *t.midiOutputChannel <= 16,
                        "Invalid track MIDI output channel");
            if (t.midiOutputDevice)
                require(t.supportsMixerComponents() && !t.midiOutputDevice->identifier.empty() &&
                        t.midiOutputDevice->identifier.size() <= 4096 && t.midiOutputDevice->name.size() <= 4096,
                        "Invalid track MIDI output device");
            require(!t.midiOutput || (*t.midiOutput >= 1 && *t.midiOutput <= 6), "Invalid MIDI output");
            if (t.role.id == "timecode") require(++timecodeTracks <= 1, "Only one Timecode track is allowed");
            if (t.role.id == "generatedClick") {
                require(++clickTracks <= 1, "Only one Click track is allowed");
                require(!t.fxJSON && !t.audioFile && !t.midiInput && !t.midiChannel && !t.inputPatch && !t.recordingFormat && !t.recordingChannels, "Click tracks cannot record or contain FX");
            }
            if (t.timecode) {
                const auto& tc = *t.timecode;
                require((tc.mode == "mtc" || tc.mode == "ltc") && (tc.frameRate == 24 || tc.frameRate == 25 || tc.frameRate == 29.97 || tc.frameRate == 30) && finite(tc.offset) && tc.offset >= 0 && tc.offset < 86400, "Invalid timecode settings");
            }
            require(!t.color || *t.color <= 0xffffff, "Invalid track color");
            require(!t.heightScale || (finite(*t.heightScale) && *t.heightScale >= 0.1 && *t.heightScale <= 10), "Invalid track height");
            require(!t.midiChannel || (*t.midiChannel >= 1 && *t.midiChannel <= 16), "Invalid MIDI channel");
            require(!t.midiInput || (*t.midiInput >= 1 && *t.midiInput <= 6) || (t.role.id == "programChange" && *t.midiInput == -1), "Invalid MIDI input");
            if (t.inputPatch) validatePatch(*t.inputPatch, false, false, true);
            if (t.stereoLinkPartner) {
                const auto partner = std::find_if(s.tracks.begin(), s.tracks.end(), [&](const auto& other) { return other.id == *t.stereoLinkPartner; });
                require(fixed.empty() && partner != s.tracks.end() && partner->id != t.id && partner->stereoLinkPartner == t.id && partner->stereoLinkLeft != t.stereoLinkLeft, "Invalid linked tracks");
                require(std::none_of(s.tracks.begin(), s.tracks.end(), [&](const auto& child) { return child.parentTrackID == t.id; }), "Folder tracks cannot be linked");
                require(t.inputPatch && partner->inputPatch &&
                    ((t.inputPatch->firstChannel == -1 && partner->inputPatch->firstChannel == -1) ||
                     (t.inputPatch->channelCount == 1 && partner->inputPatch->channelCount == 1 && partner->inputPatch->firstChannel == t.inputPatch->firstChannel + (t.stereoLinkLeft ? 1 : -1))), "Linked tracks require consecutive mono inputs or None");
                require(t.volume == partner->volume && t.pan == -partner->pan, "Linked track controls must match");
            }
            require(!t.recordingChannels || (*t.recordingChannels >= 0 && *t.recordingChannels <= 2), "Invalid recording channel mode");
            require(!t.recordingFormat || *t.recordingFormat == "wav" || *t.recordingFormat == "wav32" || *t.recordingFormat == "mp3", "Invalid recording format");
            if (t.patch) validatePatch(*t.patch, true, t.parentTrackID.has_value(), true);
            if (t.secondaryPatch) validatePatch(*t.secondaryPatch, true, t.parentTrackID.has_value(), true);
            for (const auto& patch : t.outputPatches()) validatePatch(patch, true, t.parentTrackID.has_value(), true);
            require(finite(t.volume) && t.volume >= 0 && t.volume <= std::pow(10.0, 12.0 / 20.0), "Invalid volume");
            require(finite(t.pan) && t.pan >= -1 && t.pan <= 1 && t.output > 0, "Invalid routing");
            std::vector<AudioFile> files;
            if (t.audioFile) files.push_back(*t.audioFile);
            require(!t.clickSound || t.role.id == "generatedClick", "Custom click sound requires a Click track");
            if (t.clickSound) files.push_back(*t.clickSound);
            for (const auto& clip : t.clips) {
                require((clip.frozenMIDI != true && clip.renderedTiming != true && clip.renderedTempo != true) || (fixed.empty() && clip.audioFile && !clip.midi), "Printed timing requires an audio item");
                if(clip.midi) {
                    const auto& m=*clip.midi;
                    require(fixed.empty() && !clip.audioFile && !clip.text, "MIDI items require an instrument track");
                    require(finite(m.sourceBPM) && m.sourceBPM>=1 && m.sourceBPM<=1000 && m.notes.size()<=100000, "Invalid MIDI item");
                    require(m.division>=1 && m.division<=128 && (m.division&(m.division-1))==0 && finite(m.swing) && m.swing>=0 && m.swing<=.95, "Invalid MIDI grid");
                    require(m.mode=="straight" || m.mode=="triplet" || m.mode=="dotted" || m.mode=="swing", "Invalid MIDI grid mode");
                    std::set<ID> noteIDs;
                    for(const auto& n:m.notes) {
                        require(!n.id.empty() && noteIDs.insert(n.id).second && finite(n.start) && finite(n.length) && n.start>=0 && n.length>0 && n.start+n.length<=10000000 && n.pitch>=0 && n.pitch<=127 && n.velocity>=1 && n.velocity<=127 && n.channel>=1 && n.channel<=16, "Invalid MIDI note");
                    }
                }
                require(t.role.id != "generatedClick" || !clip.audioFile || clip.adjustedVideo || clip.audioFile->path.rfind("Videos/", 0) == 0, "Click items use the built-in sound");
                require(!clip.text || textTrack, "Text items require a Teleprompter or Chords track");
                if (clip.text) validateClipText(*clip.text);
                const bool media = clip.adjustedVideo || (clip.audioFile && clip.audioFile->path.rfind("Videos/", 0) == 0);
                // Text can retain source timing for its visual repeat seams, without audio.
                require(!textTrack || media || (!clip.audioFile && !clip.gain && !clip.muted && clip.waveform.empty() && clip.waveformChannels.empty() && (clip.loopLength || (clip.sourceOffset == 0 && !clip.loopStart))), "Text items cannot contain audio");
                require(!clip.fxJSON || fixed.empty() || media, "Item FX requires an audio item");
                require(!clip.fxBypassed || fixed.empty() || media, "Item FX requires an audio item");
                if (clip.fxJSON) validateClipFXJSON(*clip.fxJSON);
                if (clip.timecode) {
                    const auto& tc = *clip.timecode;
                    require(t.role.id == "timecode" && (tc.mode == "mtc" || tc.mode == "ltc") && (tc.frameRate == 24 || tc.frameRate == 25 || tc.frameRate == 29.97 || tc.frameRate == 30) && finite(tc.offset) && tc.offset >= 0 && tc.offset < 86400, "Invalid item timecode settings");
                }
                require(!clip.timecodeStartOffset || (finite(*clip.timecodeStartOffset) && t.role.id == "timecode"), "Invalid Timecode start span");
                require(!clip.timecodeEndOffset || (finite(*clip.timecodeEndOffset) && t.role.id == "timecode"), "Invalid Timecode end span");
                require(t.role.id != "timecode" || media || (!clip.loopStart && !clip.loopLength), "Timecode items cannot repeat their source");
                if (clip.audioFile) files.push_back(*clip.audioFile);
                if (clip.adjustedVideo) {
                    const auto& v=*clip.adjustedVideo;
                    require(clip.audioFile && !v.path.empty() && v.points.size()>=2 && v.points.front().time==0,"Invalid adjusted video");
                    double previous=-1,source=-1;
                    for(const auto& point:v.points){
                        require(finite(point.time) && finite(point.source) && point.time>previous && point.source>source && point.source>=0,"Invalid adjusted video clock");
                        previous=point.time;source=point.source;
                    }
                    require((!v.loopStart || (finite(*v.loopStart) && *v.loopStart>=0)) &&
                            (!v.loopLength || (finite(*v.loopLength) && *v.loopLength>0)),"Invalid adjusted video loop");
                    files.push_back({v.path,{}});
                }
                require(!clip.loopStart || (finite(*clip.loopStart) && *clip.loopStart >= 0), "Invalid loop start");
                require(!clip.loopLength || (finite(*clip.loopLength) && *clip.loopLength > 0), "Invalid loop length");
                require(!clip.pan || (finite(*clip.pan) && *clip.pan >= -1 && *clip.pan <= 1), "Invalid item pan");
                require(!clip.gain || (finite(*clip.gain) && *clip.gain >= 0), "Invalid clip gain");
                require(!clip.channelMode || (*clip.channelMode >= 0 && *clip.channelMode <= 4), "Invalid item channel mode");
                for (auto value : {clip.fadeInCurve, clip.fadeInSCurve, clip.fadeOutCurve, clip.fadeOutSCurve}) require(!value || (finite(*value) && *value >= -1 && *value <= 1), "Invalid fade curve");
                require((!clip.fadeIn || (finite(*clip.fadeIn) && *clip.fadeIn >= 0)) && (!clip.fadeOut || (finite(*clip.fadeOut) && *clip.fadeOut >= 0)), "Invalid item fade");
                require(!clip.pitchSemitones || (finite(*clip.pitchSemitones) && *clip.pitchSemitones >= -12 && *clip.pitchSemitones <= 12), "Invalid item pitch");
                require(!clip.normalizationGain || (finite(*clip.normalizationGain) && *clip.normalizationGain >= 0), "Invalid normalization gain");
                unique(clip.id);
                require(finite(clip.startTime) && finite(clip.duration) && clip.startTime >= 0 && clip.duration > 0 && clip.startTime + clip.duration <= s.duration, "Invalid clip interval");
                require(finite(clip.playbackRate) && clip.playbackRate >= 1.0/32 && clip.playbackRate <= 32, "Invalid clip playback rate");
                std::set<ID> tempoReferenceIDs;
                require(elastic::valid(clip.elasticPoints) && std::isfinite(clip.elasticSourceScale) && clip.elasticSourceScale > 0, "Invalid elastic points");
                for(const auto& reference:clip.tempoRateReferences)
                    require(!reference.markerID.empty() && tempoReferenceIDs.insert(reference.markerID).second && finite(reference.rate) && reference.rate>0,"Invalid item tempo reference");
                require(!clip.tempoBasePlaybackRate || (finite(*clip.tempoBasePlaybackRate) && *clip.tempoBasePlaybackRate >= 1.0/32 && *clip.tempoBasePlaybackRate <= 32), "Invalid tempo playback reference");
                require(finite(clip.sourceOffset) && clip.sourceOffset >= 0, "Invalid source offset");
                for (const auto& channel : clip.waveformChannels) for (double peak : channel) require(finite(peak) && peak >= 0 && peak <= 1, "Invalid channel waveform");
                for (double peak : clip.waveform) require(finite(peak) && peak >= 0 && peak <= 1, "Invalid waveform peak");
            }
            for (const auto& file : files) {
                const auto& path = file.path;
                require(!path.empty() && path.front() != '/' && path.find('\\') == std::string::npos && path.find(':') == std::string::npos, "Audio path must be relative");
                size_t start = 0;
                while (start <= path.size()) {
                    auto end = path.find('/', start);
                    auto component = path.substr(start, end == std::string::npos ? end : end - start);
                    require(component != ".." && component != "." && !component.empty(), "Unsafe audio path");
                    if (end == std::string::npos) break;
                    start = end + 1;
                }
            }
        }
        if (s.markers) for (const auto& marker : *s.markers) {
            require(!marker.automaticSectionRepeatCount || (*marker.automaticSectionRepeatCount >= 1 && *marker.automaticSectionRepeatCount <= 20), "Invalid automatic section repeat count");
            if (marker.tempoBPM) {
                const int unit = marker.tempoUnit.value_or(4);
                require(finite(*marker.tempoBPM) && *marker.tempoBPM >= 60 && *marker.tempoBPM <= 600 && marker.tempoBeats.value_or(4) >= 1 && marker.tempoBeats.value_or(4) <= 32 && (unit == 1 || unit == 2 || unit == 4 || unit == 8 || unit == 16 || unit == 32 || unit == 64) && !marker.unifiedRegionID && !marker.sourceRegionID, "Invalid tempo marker");
                require(!marker.tempoTimebase || *marker.tempoTimebase == "global" || *marker.tempoTimebase == "free" || *marker.tempoTimebase == "relative", "Invalid tempo marker timebase");
                require(!marker.tempoCurve || *marker.tempoCurve == "square" || *marker.tempoCurve == "linear", "Invalid tempo automation curve");
                require(!marker.tempoReferenceBPM || (finite(*marker.tempoReferenceBPM) && *marker.tempoReferenceBPM >= 60 && *marker.tempoReferenceBPM <= 600), "Invalid tempo reference");
                require(!marker.tempoPlaybackRate || (finite(*marker.tempoPlaybackRate) && *marker.tempoPlaybackRate > 0), "Invalid tempo playback rate");
            } else require(!marker.tempoBeats && !marker.tempoUnit && !marker.tempoTimebase && !marker.tempoReferenceBPM && !marker.tempoPlaybackRate && !marker.regionTempoAnchor && !marker.tempoCurve, "Invalid tempo marker");
            unique(marker.id);
            require(marker.name.find_first_not_of(" \t\r\n") != std::string::npos && marker.color <= 0xffffff && finite(marker.position) && marker.position >= 0 && marker.position <= s.duration, "Invalid marker");
        }
        std::vector<std::pair<double, int>> regionEdges;
        for (const auto& part : s.parts) {
            for (const auto& loop : part.multiLoops) {
                unique(loop.id);
                require(loop.name.find_first_not_of(" \t\r\n") != std::string::npos && loop.marker1 != loop.marker2 && finite(loop.fadeSeconds) && loop.fadeSeconds >= 1 && loop.fadeSeconds <= 5, "Invalid multiloop");
                std::set<ID> targets;
                for (const auto& track : loop.tracks) require(targets.insert(track.id).second && finite(track.gain) && track.gain >= 0 && track.gain <= std::pow(10.0, 12.0 / 20.0), "Invalid multiloop track");
            }
            require(!part.pitchSemitones || (*part.pitchSemitones >= -12 && *part.pitchSemitones <= 12), "Invalid region pitch");
            unique(part.id);
            if (!part.parentRegionID) { regionEdges.emplace_back(part.startTime, 1); regionEdges.emplace_back(part.endTime, -1); }
            else {
                const auto parent = std::find_if(s.parts.begin(), s.parts.end(), [&](const auto& candidate) { return candidate.id == *part.parentRegionID; });
                require(parent != s.parts.end() && !parent->parentRegionID && parent->id != part.id && part.startTime >= parent->startTime && part.endTime <= parent->endTime, "Invalid unified region");
            }
            require(!part.color || *part.color <= 0xFFFFFF, "Invalid region color");
            require(!part.subplayInitSeconds || (finite(*part.subplayInitSeconds) && *part.subplayInitSeconds >= 0 && *part.subplayInitSeconds <= Part::maxSubplayInitSeconds), "Invalid Config Init seconds");
            require(!part.subplayInitBars || (*part.subplayInitBars >= 1 && *part.subplayInitBars <= Part::maxSubplayInitBars), "Invalid Config Init bars");
            require(finite(part.startTime) && finite(part.endTime) && part.startTime >= 0 && part.endTime > part.startTime && part.endTime <= s.duration, "Invalid part interval");
        }
        std::sort(regionEdges.begin(), regionEdges.end());
        int regionOverlap = 0;
        for (const auto& edge : regionEdges) { regionOverlap += edge.second; require(regionOverlap <= 2, "At most two regions may overlap"); }
    }
    if (p.regionSetlist) validateRegionSetlist(p, *p.regionSetlist);
    for (const auto& setlist : p.setlists) {
        unique(setlist.id);
        std::set<ID> seen;
        for (const auto& id : setlist.songIds) require(songIds.count(id) && seen.insert(id).second, "Invalid setlist reference");
    }
}
void synchronizeTimecode(Project& project) {
    for (auto& song : project.songs) for (auto& track : song.tracks) if (track.role.id == "timecode") {
        if (track.importedTimecodeItems) continue;
        std::unordered_map<ID, AudioClip> previous;
        previous.reserve(track.clips.size());
        for (auto& clip : track.clips) { const auto id = clip.id; previous.emplace(id, std::move(clip)); }
        track.clips.clear();
        track.clips.reserve(song.parts.size() + previous.size());
        for (auto& entry : previous) if (entry.second.audioFile) track.clips.push_back(std::move(entry.second));
        for (const auto& part : song.parts) {
            if (part.parentRegionID) continue;
            ID id = part.id;
            // Stable UUID namespace distinct from its owning region.
            if (id.size() == 36) {
                const auto value = std::stoi(id.substr(0, 1), nullptr, 16) ^ 8;
                id[0] = "0123456789ABCDEF"[value];
            } else id += "-timecode";
            AudioClip clip;
            if (auto existing = previous.find(id); existing != previous.end() && !existing->second.audioFile) clip = std::move(existing->second);
            clip.id = std::move(id);
            clip.name = "TIMECODE";
            clip.regionOwnerID = part.id;
            clip.startTime = std::max(0.0, part.startTime + clip.timecodeStartOffset.value_or(0));
            const double end = std::max(clip.startTime + 0.01, part.endTime + clip.timecodeEndOffset.value_or(0));
            clip.duration = end - clip.startTime;
            song.duration = std::max(song.duration, end);
            track.clips.push_back(std::move(clip));
        }
    }
}

}
