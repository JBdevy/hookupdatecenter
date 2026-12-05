#pragma once
#include "../../Core/Project/Models.hpp"
#include <algorithm>
#include <array>
#include <cstdint>
#include <map>
#include <set>

namespace catlive {
enum class HozMixerScope { all, tracks, groups };

struct HozMixerView {
    enum class Signal { all = 15, audio = 1, midi = 2, sends = 4, bus = 8 };
    static constexpr std::array<Signal, 5> signalOrder{Signal::all, Signal::audio, Signal::midi, Signal::sends, Signal::bus};
    static Signal savedSignal(int value) {
        const auto signal = static_cast<Signal>(value);
        return std::find(signalOrder.begin(), signalOrder.end(), signal) != signalOrder.end() ? signal : Signal::all;
    }
    enum ComponentBit { patch = 1, fx = 2, envelope = 4, rec = 8, inputMonitor = 16, pan = 32,
        mute = 64, solo = 128, phase = 256, vu = 512, fader = 1024, peak = 2048,
        sendSlots = 4096, outputs = 8192, icon = 16384, insert = 32768 };
    static constexpr int nonConfigurableControls = patch | envelope | rec | phase | insert;
    static constexpr const char *componentTitles[]{ "Patch", "Plugins", "Envelope", "Rec", "Input Monitor", "Pan",
        "M", "S", "Phase", "VU Meter", "Fader", "Peak", "Sends", "Output", "Track Icon", "Insert" };
    HozMixerScope scope = HozMixerScope::all;
    static constexpr const char *visibilityKey = "catlive.barMixer.visibleSignals";
    Signal signal = Signal::all;
    bool wide = false;
    int hiddenComponents = 0;
    std::map<jaras::ID, std::uint32_t> trackOverrides;

    bool verticallyPinned = true;
    static constexpr const char *verticalPinKey = "catlive.barMixer.verticalPinned";

    int componentMask(const jaras::ID &track) const {
        const auto found = trackOverrides.find(track);
        if (found == trackOverrides.end()) return hiddenComponents;
        const auto chosen = found->second >> 16;
        return int((hiddenComponents & ~chosen) | (found->second & chosen));
    }

    void toggleComponent(const jaras::ID &track, int bit) {
        const int value = componentMask(track) ^ bit;
        const auto flag = std::uint32_t(bit) << 16;
        auto &choice = trackOverrides[track];
        if ((value & bit) == (hiddenComponents & bit)) choice &= ~(flag | bit);
        else choice = (choice & ~std::uint32_t(bit)) | (value & bit) | flag;
        if (choice == 0) trackOverrides.erase(track);
    }
};

class HozMixerTrackFilter {
public:
    HozMixerTrackFilter(const jaras::Song &song, const HozMixerView &view) : scope(view.scope), signal(view.signal) {
        if (scope != HozMixerScope::all)
            for (const auto &track : song.tracks) if (track.parentTrackID) groups.insert(*track.parentTrackID);
        if (signal != Signal::sends && signal != Signal::bus) return;
        forEachConnection(song, [&](const jaras::Track &source, const jaras::ID &destination) {
            routed.insert(signal == Signal::sends ? source.id : destination);
        });
        if (signal == Signal::bus) {
            for (const auto &track : song.tracks)
                if (track.parentTrackID && routesToParent(track)) routed.insert(*track.parentTrackID);
        }
    }

    static bool routesToParent(const jaras::Track &track) {
        const auto outputs = track.outputPatches();
        return std::any_of(outputs.begin(), outputs.end(), [](const auto &patch) { return patch.firstChannel == -2; });
    }

    template<class Visitor>
    static void forEachConnection(const jaras::Song &song, Visitor &&visit) {
        std::map<jaras::ID, const jaras::Track *> tracks;
        for (const auto &track : song.tracks) tracks.emplace(track.id, &track);
        const auto add = [&](const jaras::Track &source, const jaras::ID &destination) {
            if (source.id == destination || tracks.find(destination) == tracks.end()) return;
            if (source.parentTrackID == destination && routesToParent(source)) return;
            visit(source, destination);
        };
        for (const auto &track : song.tracks) if (track.routing) {
            for (const auto &destination : track.routing->transmitters)
                if (destination) add(track, *destination);
            for (const auto &source : track.routing->receives) if (source) {
                const auto found = tracks.find(*source);
                if (found != tracks.end()) add(*found->second, track.id);
            }
        }
    }

    bool includes(const jaras::Track &track) const {
        if (!jaras::fixedTrackName(track.role).empty() && track.role.id != "generatedClick") return false;
        if (scope != HozMixerScope::all && (groups.count(track.id) != 0) != (scope == HozMixerScope::groups))
            return false;
        switch (signal) {
            case Signal::all: return true;
            case Signal::audio: return track.inputPatch && track.inputPatch->firstChannel > 0;
            case Signal::midi: return track.midiInput.value_or(0) > 0 || track.midiOutput.value_or(0) > 0;
            case Signal::sends:
            case Signal::bus: return routed.count(track.id) != 0;
        }
        return false;
    }
private:
    using Signal = HozMixerView::Signal;
    HozMixerScope scope;
    Signal signal;
    std::set<jaras::ID> groups, routed;
};
} // namespace catlive
