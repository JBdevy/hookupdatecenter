#pragma once
#include "../Utils/Identity.hpp"
#include <vector>
#include <optional>
#include <map>
#include <algorithm>
#include <cmath>
namespace jaras {
struct OutputPatch {
    enum Source { stereo, left, right };
    int firstChannel = 0;
    int channelCount = 2;
    int sourceChannel = stereo;
    bool validSource() const noexcept { return sourceChannel >= stereo && sourceChannel <= right; }
    const char* sourceTitle() const noexcept { return sourceChannel == left ? "L" : sourceChannel == right ? "R" : "L-R"; }
    int nextSource() const noexcept { return (sourceChannel + 1) % 3; }
    OutputPatch routedTo(OutputPatch destination) const noexcept {
        destination.sourceChannel = sourceChannel;
        return destination;
    }
    // Index of the input in a stereo destination. Mono L-R uses both inputs at half gain.
    int inputFor(int output) const noexcept {
        return sourceChannel == left ? 0 : sourceChannel == right ? 1 : output;
    }
};
enum class TrackSendTap { preFX, postFX, preFader, postFader };
inline const char *sendTapID(TrackSendTap tap) {
    switch (tap) {
        case TrackSendTap::preFX: return "preFX";
        case TrackSendTap::postFX: return "postFX";
        case TrackSendTap::preFader: return "preFader";
        case TrackSendTap::postFader: return "postFader";
    }
    return "postFader";
}
struct TrackRouting {
    std::vector<std::optional<ID>> receives{std::nullopt, std::nullopt}, transmitters{std::nullopt, std::nullopt};
    std::optional<int> mainReceiveSlot;
    std::map<ID, TrackSendTap> sendTaps;
    std::optional<int> mainSendOrder;
    std::map<ID, double> sendGains;
    /// Destination input pair of each send: "1+2" (default), "1", "2",
    /// "3+4" (sidechain), "3" or "4".
    std::map<ID, std::string> sendChannels;
    static bool validSendChannel(const std::string &channel) {
        return channel == "1" || channel == "2" || channel == "3+4" || channel == "3" || channel == "4";
    }
    std::string sendChannel(const ID &target) const {
        const auto found = sendChannels.find(target);
        return found == sendChannels.end() ? "1+2" : found->second;
    }
    void setSendChannel(const ID &target, const std::string &channel) {
        if (validSendChannel(channel)) sendChannels[target] = channel;
        else sendChannels.erase(target);
    }
    TrackSendTap sendTap(const ID &target) const {
        const auto found = sendTaps.find(target);
        return found == sendTaps.end() ? TrackSendTap::postFader : found->second;
    }
    double sendGain(const ID &target) const {
        const auto found = sendGains.find(target);
        return found == sendGains.end() || !std::isfinite(found->second) ? 1.0 : std::clamp(found->second, 0.0, 1.0);
    }
    void setSendGain(const ID &target, double gain) {
        if (!std::isfinite(gain)) return;
        if (gain >= 1.0) sendGains.erase(target);
        else sendGains[target] = std::max(0.0, gain);
    }
    void removeUnusedSendGains() {
        for (auto it = sendGains.begin(); it != sendGains.end();) {
            if (std::find(transmitters.begin(), transmitters.end(), std::optional<ID>(it->first)) == transmitters.end())
                it = sendGains.erase(it);
            else ++it;
        }
        for (auto it = sendChannels.begin(); it != sendChannels.end();) {
            if (std::find(transmitters.begin(), transmitters.end(), std::optional<ID>(it->first)) == transmitters.end())
                it = sendChannels.erase(it);
            else ++it;
        }
    }
};
struct TrackMIDIDevice { std::string identifier, name; };
struct TrackRole { std::string id = "other"; };
struct TimecodeSettings { std::string mode = "mtc"; double frameRate = 30, offset = 0; bool regionRelative = true; int midiDestination = 0; };
inline bool isTeleprompterRole(const TrackRole& role) { return role.id == "teleprompt" || role.id == "teleprompt2"; }
inline bool showsTrackInstrumentIcon(const TrackRole& role) {
    return !isTeleprompterRole(role) && role.id != "chords" && role.id != "programChange";
}
inline std::string fixedTrackName(const TrackRole& role) { return role.id == "programChange" ? "Program Change" : role.id == "generatedClick" ? "Click" : role.id == "timecode" ? "Timecode" : role.id == "video" ? "Video" : role.id == "teleprompt" ? "Teleprompter 1" : role.id == "teleprompt2" ? "Teleprompter 2" : role.id == "chords" ? "Chords" : ""; }
struct AudioFile { std::string path; std::optional<std::string> sha256; };
struct MIDINote { ID id; double start=0, length=1; int pitch=60, velocity=100, channel=1; };
struct MIDIItem { std::vector<MIDINote> notes; double sourceBPM=120; int division=16; std::string mode="straight"; double swing=.5; };
struct ItemTempoReference { ID markerID; double rate = 1; };
struct ElasticPoint {
    double position = 0, source = 0;
    // Slopes encode the start/end rate relative to the mean of the span.
    double slopeBefore = 0, slopeAfter = 0;
    bool operator==(const ElasticPoint &other) const {
        return position == other.position && source == other.source &&
               slopeBefore == other.slopeBefore && slopeAfter == other.slopeAfter;
    }
};
struct AdjustedVideoSource { struct Point { double time, source; }; std::string path; std::vector<Point> points; std::optional<double> loopStart, loopLength; };
struct AudioClip { static constexpr double maximumGainDecibels = 30; ID id; std::vector<ID> separatedStemTracks; std::string name; double startTime = 0, duration = 0, sourceOffset = 0; std::vector<double> waveform; std::optional<AudioFile> audioFile; std::optional<double> gain; std::optional<bool> phaseInverted; std::optional<double> pan; std::optional<double> normalizationGain; std::optional<double> fadeIn, fadeOut, fadeInCurve, fadeInSCurve, fadeOutCurve, fadeOutSCurve; std::optional<int> channelMode; std::vector<std::vector<double>> waveformChannels; bool muted = false; double playbackRate = 1; std::optional<int> recordingLane; std::optional<double> loopStart, loopLength; std::optional<std::string> fxJSON; std::optional<double> timecodeStartOffset, timecodeEndOffset; std::optional<bool> fxBypassed; std::optional<std::string> text; std::optional<MIDIItem> midi; std::optional<bool> frozenMIDI, renderedTiming; std::optional<double> pitchSemitones; std::optional<TimecodeSettings> timecode; std::optional<ID> regionOwnerID; std::optional<std::string> automationJSON; std::optional<double> tempoBasePlaybackRate; std::optional<bool> renderedTempo; std::optional<bool> clickDouble; std::vector<ItemTempoReference> tempoRateReferences; std::vector<ElasticPoint> elasticPoints; double elasticSourceScale = 1; std::optional<bool> fadeControlsEnabled; std::optional<AdjustedVideoSource> adjustedVideo; };
// On a special track only a movie, picture or audio file carries media of its own;
// its sound is edited like any other item, wherever the file is stored.
inline bool itemCarriesMedia(const AudioClip& clip) { return clip.adjustedVideo || clip.audioFile; }
struct ProgramChangeMarker { ID id; double position = 0; int program = 0, channel = 1; std::string name; std::optional<int> output; };
struct ChordMarker { ID id, regionID; double offset = 0; std::string name; };
struct ItemFreezeLink { ID originalID, renderID; bool wasMuted = false; };
struct Track {
    ID id; std::string name; TrackRole role;
    double volume = 1, pan = 0;
    bool mute = false, solo = false;
    int output = 1;
    std::optional<AudioFile> audioFile;
    std::vector<AudioClip> clips;
    std::optional<OutputPatch> patch;
    std::optional<unsigned> color;
    std::optional<OutputPatch> inputPatch;
    // I button: hear the input at any time.
    std::optional<bool> inputMonitoring;
    // Monitor On/Off in the track's Rec options: hear the input while armed.
    // Files older than this field used inputMonitoring = false for both.
    std::optional<bool> recordingMonitoring;
    bool monitorsRecording() const { return recordingMonitoring.value_or(inputMonitoring.value_or(true)); }
    std::optional<int> recordingChannels;
    std::optional<std::string> recordingFormat;
    std::optional<bool> recordingPostFader, recordingPostFX, recordingOutput;
    std::optional<std::string> fxJSON, automationJSON;
    std::optional<int> midiInput;
    std::optional<int> midiChannel;
    std::optional<int> midiOutput;
    std::optional<TrackMIDIDevice> midiOutputDevice;
    std::optional<int> midiOutputChannel;
    std::vector<ProgramChangeMarker> programChanges;
    std::vector<ChordMarker> chordMarkers;
    std::optional<ID> parentTrackID;
    std::optional<OutputPatch> secondaryPatch;
    std::optional<std::vector<OutputPatch>> outputs;
    std::vector<OutputPatch> outputPatches() const {
        if (outputs) return *outputs;
        std::vector<OutputPatch> result{patch.value_or(OutputPatch{parentTrackID ? -2 : 0, 2})};
        if (secondaryPatch) result.push_back(*secondaryPatch);
        return result;
    }
    std::optional<TimecodeSettings> timecode;
    bool importedTimecodeItems = false;
    std::optional<TrackRouting> routing;
    bool receivesMain() const { return routing && routing->mainReceiveSlot.has_value(); }
    std::optional<ID> stereoLinkPartner;
    bool stereoLinkLeft = false;
    std::optional<std::string> stereoLinkJSON;
    std::optional<bool> phaseInverted;
    std::optional<double> heightScale;
    std::optional<bool> stackedStems;
    std::optional<int> hiddenMixerComponents;
    enum ComponentMask { patchBit=1, fxBit=2, envelopeBit=4, recBit=8, inputBit=16, panBit=32, muteBit=64, soloBit=128, phaseBit=256, vuBit=512 };
    static constexpr int compactMask = patchBit | fxBit | envelopeBit | recBit | panBit;
    bool supportsMixerComponents() const { return fixedTrackName(role).empty() && role.id != "vinhetas"; }
    int applicableMixerComponentMask(int mask) const { return supportsMixerComponents() ? mask : (mask & vuBit); }
    bool showsComponent(int mask) const { return (hiddenMixerComponents.value_or(0) & applicableMixerComponentMask(mask)) == 0; }
    bool compactMixerControls() const { return supportsMixerComponents() && (hiddenMixerComponents.value_or(0) & compactMask) == compactMask; }
    std::optional<std::string> instrumentIcon = "png:Other/waveform";
    static constexpr const char* groupInstrumentIconID = "group";
    const std::optional<std::string>& displayedInstrumentIcon(bool group) const {
        static const std::optional<std::string> groupIcon{groupInstrumentIconID}, noIcon;
        if (group) return groupIcon;
        return instrumentIcon == groupIcon ? noIcon : instrumentIcon;
    }
    std::optional<AudioFile> clickSound;
    std::optional<std::string> freezeSourceJSON;
    std::vector<ItemFreezeLink> frozenItems;
};
}
