#import "JarasCoreBridge.h"
#import <CoreText/CoreText.h>
// The sheet music PDF draws glyphs with CoreText. The test scripts link this file
// with plain clang++ and no framework list, so the object asks the linker itself.
__asm__(".linker_option \"-framework\", \"CoreText\"\n"
        ".linker_option \"-framework\", \"CoreGraphics\"");
#include "../../Core/Notation/SheetMusicPDF.hpp"
#include "../../Core/Transport/Engine.hpp"
#include "../../Core/ProjectSync/ProjectSyncArrangement.hpp"
#include "../../Core/Import/TrackTaxonomy.hpp"
#include "../../Core/Songs/RegionTempoAdjustment.hpp"
#define DR_WAV_IMPLEMENTATION
#include "../../Core/Audio/RegionTempoRender.hpp"
#undef DR_WAV_IMPLEMENTATION
#include <memory>
#include <map>
#include <set>
#include <stdexcept>
using namespace jaras;
static std::string str(id value) { if (![value isKindOfClass:NSString.class]) throw std::invalid_argument("Expected text"); return [value UTF8String]; }
static NSString* text(const std::string& s) { return [NSString stringWithUTF8String:s.c_str()] ?: @""; }
static NSArray* array(id value) { if (![value isKindOfClass:NSArray.class]) throw std::invalid_argument("Expected array"); return value; }
static NSDictionary* object(id value) { if (![value isKindOfClass:NSDictionary.class]) throw std::invalid_argument("Expected object"); return value; }
static double number(id value) { if (![value isKindOfClass:NSNumber.class]) throw std::invalid_argument("Expected number"); return [value doubleValue]; }
static MIDIItem readMIDIItem(id raw) {
    NSDictionary* d=object(raw); MIDIItem item;
    item.sourceBPM=number(d[@"sourceBPM"]);
    NSDictionary* grid=object(d[@"grid"]); item.division=(int)number(grid[@"division"]); item.mode=str(grid[@"mode"]); item.swing=number(grid[@"swing"]);
    NSArray* notes=array(d[@"notes"]); if(notes.count>100000) throw std::invalid_argument("Too many MIDI notes");
    for(id rawNote:notes) {
        NSDictionary* n=object(rawNote);
        double pitch=number(n[@"pitch"]), velocity=number(n[@"velocity"]), channel=number(n[@"channel"]);
        if(pitch!=floor(pitch)||velocity!=floor(velocity)||channel!=floor(channel)||pitch<0||pitch>127||velocity<1||velocity>127||channel<1||channel>16) throw std::invalid_argument("Invalid MIDI note");
        item.notes.push_back({str(n[@"id"]),number(n[@"start"]),number(n[@"length"]),(int)pitch,(int)velocity,(int)channel});
    }
    return item;
}
static NSDictionary* midiItemJSON(const MIDIItem& midi) {
    NSMutableArray* notes=[NSMutableArray new];
    for(const auto& n:midi.notes) [notes addObject:@{@"id":text(n.id),@"start":@(n.start),@"length":@(n.length),@"pitch":@(n.pitch),@"velocity":@(n.velocity),@"channel":@(n.channel)}];
    return @{@"notes":notes,@"sourceBPM":@(midi.sourceBPM),@"grid":@{@"division":@(midi.division),@"mode":text(midi.mode),@"swing":@(midi.swing)}};
}
static NSArray* multiLoopTracksJSON(const std::vector<MultiLoopTrack>& tracks, bool activeOnly = false) {
    NSMutableArray* result = [NSMutableArray new];
    for (const auto& t : tracks) if (!activeOnly || t.autoFader || t.mute || t.solo) [result addObject:@{@"id":text(t.id),@"gain":@(t.gain),@"autoFader":@(t.autoFader),@"mute":@(t.mute),@"solo":@(t.solo)}];
    return result;
}
static NSArray* multiLoopsJSON(const std::vector<MultiLoop>& loops) {
    NSMutableArray* result = [NSMutableArray new];
    for (const auto& l : loops) {
        NSMutableDictionary* value = [@{@"id":text(l.id),@"name":text(l.name),@"marker1":text(l.marker1),@"marker2":text(l.marker2),@"fadeSeconds":@(l.fadeSeconds),@"tracks":multiLoopTracksJSON(l.tracks)} mutableCopy];
        if (l.enabled) value[@"enabled"] = @(*l.enabled);
        if (l.mixerEnabled) value[@"mixerEnabled"] = @(*l.mixerEnabled);
        [result addObject:value];
    }
    return result;
}
static std::vector<MultiLoop> readMultiLoops(id value) {
    std::vector<MultiLoop> result;
    for (id raw : array(value)) {
        NSDictionary* d = object(raw); MultiLoop l;
        l.id=str(d[@"id"]); l.name=str(d[@"name"]); l.marker1=str(d[@"marker1"]); l.marker2=str(d[@"marker2"]); l.fadeSeconds=number(d[@"fadeSeconds"]);
        if (d[@"enabled"] && d[@"enabled"] != NSNull.null) l.enabled = number(d[@"enabled"]) != 0;
        if (d[@"mixerEnabled"] && d[@"mixerEnabled"] != NSNull.null) l.mixerEnabled = number(d[@"mixerEnabled"]) != 0;
        for (id rawTrack : array(d[@"tracks"])) {
            NSDictionary* t=object(rawTrack);
            l.tracks.push_back({str(t[@"id"]),number(t[@"gain"]),[t[@"autoFader"] boolValue]!=NO,[t[@"mute"] boolValue]!=NO,[t[@"solo"] boolValue]!=NO});
        }
        result.push_back(std::move(l));
    }
    return result;
}
static id multiLoopPlaybackJSON(const std::optional<MultiLoopPlayback>& value) {
    if (!value) return NSNull.null;
    const auto& l=*value;
    return @{@"id":text(l.id),@"start":@(l.start),@"end":@(l.end),@"amount":@(l.amount),@"gates":@(l.gates),@"released":@(l.released),@"tracks":multiLoopTracksJSON(l.config.tracks, true)};
}
static ProjectTimeSettings readTimeSettings(NSDictionary* value) {
    ProjectTimeSettings settings;
    double divisions = number(value[@"divisions"]);
    if (divisions != 0 && divisions != 2 && divisions != 4 && divisions != 8) throw std::invalid_argument("Invalid grid divisions");
    settings.divisions = (int)divisions;
    const auto timebase = str(value[@"timebase"]);
    if (timebase != "free" && timebase != "relative") throw std::invalid_argument("Invalid project timebase");
    settings.timebase = timebase == "free" ? ProjectTimebase::free : ProjectTimebase::relative;
    settings.affectsMIDIItems = [value[@"affectsMIDIItems"] boolValue];
    settings.affectsAutomationLength = [value[@"affectsAutomationLength"] boolValue];
    return settings;
}
static NSDictionary* timeSettingsJSON(const ProjectTimeSettings& settings) {
    return @{@"divisions":@(settings.divisions), @"timebase":settings.timebase == ProjectTimebase::free ? @"free" : @"relative",
        @"affectsMIDIItems":@(settings.affectsMIDIItems), @"affectsAutomationLength":@(settings.affectsAutomationLength)};
}
static bool clipFXBypass(id value) {
    if (![value isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)value) != CFBooleanGetTypeID()) throw std::invalid_argument("Expected boolean");
    return [value boolValue];
}
static std::string readClipText(id value) {
    if (![value isKindOfClass:NSString.class]) throw std::invalid_argument("Expected text");
    NSData* utf8 = [value dataUsingEncoding:NSUTF8StringEncoding];
    if (!utf8) throw std::invalid_argument("Invalid text encoding");
    std::string result((const char*)utf8.bytes, utf8.length);
    validateClipText(result); return result;
}
static NSString* clipTextJSON(const std::string& value) {
    NSString* result = [[NSString alloc] initWithBytes:value.data() length:value.size() encoding:NSUTF8StringEncoding];
    if (!result) throw std::invalid_argument("Invalid text encoding");
    return result;
}
static id optionalID(const std::optional<ID>& value) { return value ? (id)text(*value) : NSNull.null; }
static NSDictionary* patchJSON(const OutputPatch& p) {
    NSMutableDictionary* result=[@{@"firstChannel":@(p.firstChannel), @"channelCount":@(p.channelCount)} mutableCopy];
    if (p.sourceChannel != OutputPatch::stereo) result[@"sourceChannel"]=@(p.sourceChannel);
    return result;
}
static OutputPatch readPatch(id value) {
    NSDictionary* p=object(value);
    return {(int)number(p[@"firstChannel"]), (int)number(p[@"channelCount"]),
            p[@"sourceChannel"] ? (int)number(p[@"sourceChannel"]) : OutputPatch::stereo};
}
static NSArray* patchesJSON(const std::vector<OutputPatch>& patches) {
    NSMutableArray* result=[NSMutableArray new]; for (const auto& patch : patches) [result addObject:patchJSON(patch)]; return result;
}
static std::vector<OutputPatch> readPatches(id value) {
    std::vector<OutputPatch> result; for (id patch in array(value)) result.push_back(readPatch(patch)); return result;
}
static NSDictionary* timecodeJSON(const TimecodeSettings& tc) { return @{@"mode":text(tc.mode),@"frameRate":@(tc.frameRate),@"offset":@(tc.offset),@"regionRelative":@(tc.regionRelative),@"midiDestination":@(tc.midiDestination)}; }
static TimecodeSettings readTimecode(id value) { NSDictionary* d=object(value); return {str(d[@"mode"]),number(d[@"frameRate"]),number(d[@"offset"]),bool([d[@"regionRelative"] boolValue]),(int)number(d[@"midiDestination"])}; }
static std::string readClipFX(id value) {
    NSDictionary* settings = object(value);
    NSData* data = [NSJSONSerialization dataWithJSONObject:settings options:0 error:nil];
    if (!data) throw std::invalid_argument("Invalid item FX data");
    auto json = str([[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]);
    validateClipFXJSON(json); return json;
}
static TrackRouting readRouting(id value) {
    NSDictionary *d=object(value);TrackRouting r;r.receives.clear();r.transmitters.clear();
    for(id raw in array(d[@"receives"]))r.receives.push_back(raw==NSNull.null?std::nullopt:std::optional<ID>(str(raw)));
    for(id raw in array(d[@"transmitters"]))r.transmitters.push_back(raw==NSNull.null?std::nullopt:std::optional<ID>(str(raw)));
    NSDictionary *taps = [d[@"sendTaps"] isKindOfClass:NSDictionary.class] ? d[@"sendTaps"] : nil;
    for (NSString *key in taps) {
        const auto value = str(taps[key]);
        for (const auto tap : {TrackSendTap::preFX, TrackSendTap::postFX, TrackSendTap::preFader})
            if (value == sendTapID(tap)) r.sendTaps[str(key)] = tap;
    }
    NSDictionary *gains = [d[@"sendGains"] isKindOfClass:NSDictionary.class] ? d[@"sendGains"] : nil;
    for (NSString *key in gains)
        if ([gains[key] isKindOfClass:NSNumber.class]) r.setSendGain(str(key), [gains[key] doubleValue]);
    NSDictionary *channels = [d[@"sendChannels"] isKindOfClass:NSDictionary.class] ? d[@"sendChannels"] : nil;
    for (NSString *key in channels)
        if ([channels[key] isKindOfClass:NSString.class]) r.setSendChannel(str(key), str(channels[key]));
    if (d[@"mainReceiveSlot"] && d[@"mainReceiveSlot"] != NSNull.null) r.mainReceiveSlot=[d[@"mainReceiveSlot"] intValue];
    if (d[@"mainSendOrder"] && d[@"mainSendOrder"] != NSNull.null) r.mainSendOrder=[d[@"mainSendOrder"] intValue];
    return r;
}
static NSDictionary *routingJSON(const TrackRouting& r) {
    NSMutableArray *receives=[NSMutableArray new],*transmitters=[NSMutableArray new];
    for(const auto& id:r.receives)[receives addObject:optionalID(id)];
    for(const auto& id:r.transmitters)[transmitters addObject:optionalID(id)];
    NSMutableDictionary *result=[@{@"receives":receives,@"transmitters":transmitters} mutableCopy];
    NSMutableDictionary *taps = [NSMutableDictionary new], *gains = [NSMutableDictionary new], *channels = [NSMutableDictionary new];
    for (const auto &target : r.transmitters) {
        if (!target) continue;
        const auto tap = r.sendTap(*target);
        const auto gain = r.sendGain(*target);
        const auto channel = r.sendChannel(*target);
        if (gain != 1) gains[text(*target)] = @(gain);
        if (channel != "1+2") channels[text(*target)] = text(channel);
        if (tap != TrackSendTap::postFader)
            taps[[NSString stringWithUTF8String:target->c_str()]] = [NSString stringWithUTF8String:sendTapID(tap)];
    }
    if (taps.count) result[@"sendTaps"] = taps;
    if (gains.count) result[@"sendGains"] = gains;
    if (channels.count) result[@"sendChannels"] = channels;
    if(r.mainReceiveSlot) result[@"mainReceiveSlot"]=@(*r.mainReceiveSlot);
    if(r.mainSendOrder) result[@"mainSendOrder"]=@(*r.mainSendOrder);
    return result;
}
static NSDictionary* trackJSON(const Track& t, bool includeWaveforms = true) {
    NSMutableDictionary* d = [@{@"id":text(t.id), @"name":text(t.name), @"role":text(t.role.id), @"volume":@(t.volume), @"pan":@(t.pan), @"mute":@(t.mute), @"solo":@(t.solo), @"output":@(t.output)} mutableCopy];
    if(t.phaseInverted) d[@"phaseInverted"]=@(*t.phaseInverted);
    if(t.stackedStems) d[@"stackedStems"]=@(*t.stackedStems);
    if(t.hiddenMixerComponents) d[@"hiddenMixerComponents"]=@(*t.hiddenMixerComponents);
    if(t.heightScale) d[@"heightScale"]=@(*t.heightScale);
    if(t.instrumentIcon) d[@"instrumentIcon"]=text(*t.instrumentIcon);
    NSMutableArray* clips=[NSMutableArray new];
    for (const auto& clip:t.clips) {
        NSMutableArray* peaks=[NSMutableArray new];
        if(includeWaveforms) for(double peak:clip.waveform) [peaks addObject:@(peak)];
        NSMutableDictionary* item=[@{@"id":text(clip.id),@"name":text(clip.name),@"startTime":@(clip.startTime),@"duration":@(clip.duration),@"sourceOffset":@(clip.sourceOffset),@"playbackRate":@(clip.playbackRate),@"waveform":peaks} mutableCopy];
        if(clip.regionOwnerID) item[@"regionOwnerID"] = text(*clip.regionOwnerID);
        if(clip.audioFile) { NSMutableDictionary* file=[@{@"path":text(clip.audioFile->path)} mutableCopy]; if(clip.audioFile->sha256) file[@"sha256"]=text(*clip.audioFile->sha256); item[@"audioFile"]=file; }
        if(!clip.separatedStemTracks.empty()) {
            NSMutableArray* stems=[NSMutableArray new];
            for(const auto& id:clip.separatedStemTracks) [stems addObject:text(id)];
            item[@"separatedStemTracks"]=stems;
        }
        if(clip.loopStart) item[@"loopStart"]=@(*clip.loopStart);
        if(clip.loopLength) item[@"loopLength"]=@(*clip.loopLength);
        if(clip.recordingLane) item[@"recordingLane"]=@(*clip.recordingLane);
        if(clip.text) item[@"text"]=clipTextJSON(*clip.text);
        if(clip.midi) item[@"midi"]=midiItemJSON(*clip.midi);
        if(clip.frozenMIDI) item[@"frozenMIDI"]=@(*clip.frozenMIDI);
        if(clip.renderedTiming) item[@"renderedTiming"]=@(*clip.renderedTiming);
        if(clip.clickDouble) item[@"clickDouble"]=@(*clip.clickDouble); if(clip.renderedTempo) item[@"renderedTempo"]=@(*clip.renderedTempo);
        if(clip.tempoBasePlaybackRate) item[@"tempoBasePlaybackRate"]=@(*clip.tempoBasePlaybackRate);
        if (clip.elasticSourceScale != 1) item[@"elasticSourceScale"] = @(clip.elasticSourceScale);
        if (clip.adjustedVideo) {
            const auto& visual=*clip.adjustedVideo;NSMutableArray *points=[NSMutableArray new];
            for(const auto& p:visual.points)[points addObject:@{@"time":@(p.time),@"source":@(p.source)}];
            NSMutableDictionary *v=[@{@"path":text(visual.path),@"points":points} mutableCopy];
            if(visual.loopStart)v[@"loopStart"]=@(*visual.loopStart);
            if(visual.loopLength)v[@"loopLength"]=@(*visual.loopLength);
            item[@"adjustedVideo"]=v;
        }
        if (!clip.elasticPoints.empty()) {
            NSMutableArray* points = [NSMutableArray new];
            for (const auto& point : clip.elasticPoints) {
                NSMutableDictionary* value = [@{@"position":@(point.position),@"source":@(point.source)} mutableCopy];
                if (point.slopeBefore != 0) value[@"slopeBefore"] = @(point.slopeBefore);
                if (point.slopeAfter != 0) value[@"slopeAfter"] = @(point.slopeAfter);
                [points addObject:value];
            }
            item[@"elasticPoints"] = points;
        }
        if(!clip.tempoRateReferences.empty()){NSMutableArray* refs=[NSMutableArray new];for(const auto& r:clip.tempoRateReferences)[refs addObject:@{@"markerID":text(r.markerID),@"rate":@(r.rate)}];item[@"tempoRateReferences"]=refs;}
        if(clip.pitchSemitones) item[@"pitchSemitones"]=@(*clip.pitchSemitones);
        if(clip.gain) item[@"gain"]=@(*clip.gain);
        if(clip.phaseInverted) item[@"phaseInverted"]=@(*clip.phaseInverted);
        if(clip.pan) item[@"pan"]=@(*clip.pan);
        if(clip.channelMode) item[@"channelMode"]=@(*clip.channelMode);
        if(clip.fadeControlsEnabled) item[@"fadeControlsEnabled"]=@(*clip.fadeControlsEnabled);
        if(clip.fadeIn) item[@"fadeIn"]=@(*clip.fadeIn); if(clip.fadeOut) item[@"fadeOut"]=@(*clip.fadeOut); if(clip.fadeOutSCurve) item[@"fadeOutSCurve"]=@(*clip.fadeOutSCurve); if(clip.fadeOutCurve) item[@"fadeOutCurve"]=@(*clip.fadeOutCurve); if(clip.fadeInSCurve) item[@"fadeInSCurve"]=@(*clip.fadeInSCurve); if(clip.fadeInCurve) item[@"fadeInCurve"]=@(*clip.fadeInCurve);
        if(clip.normalizationGain) item[@"normalizationGain"]=@(*clip.normalizationGain);
        if(clip.fxBypassed) item[@"fxBypassed"]=@(*clip.fxBypassed);
        if(clip.timecode) item[@"timecode"]=timecodeJSON(*clip.timecode);
        if(clip.timecodeStartOffset) item[@"timecodeStartOffset"]=@(*clip.timecodeStartOffset);
        if(clip.timecodeEndOffset) item[@"timecodeEndOffset"]=@(*clip.timecodeEndOffset);
        if(clip.automationJSON) item[@"automation"]=[NSJSONSerialization JSONObjectWithData:[text(*clip.automationJSON) dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
        if(clip.fxJSON) item[@"fx"]=[NSJSONSerialization JSONObjectWithData:[text(*clip.fxJSON) dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
        if(!includeWaveforms) item[@"waveformChannels"]=@[];
        else if(!clip.waveformChannels.empty()) {
            NSMutableArray* channels=[NSMutableArray new];
            for(const auto& channel:clip.waveformChannels) { NSMutableArray* values=[NSMutableArray new]; for(double peak:channel) [values addObject:@(peak)]; [channels addObject:values]; }
            item[@"waveformChannels"]=channels;
        }
        if(clip.muted) item[@"muted"]=@YES;
        [clips addObject:item];
    }
    d[@"clips"]=clips;
    if(t.stereoLinkJSON) d[@"stereoLink"]=[NSJSONSerialization JSONObjectWithData:[text(*t.stereoLinkJSON) dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    if(t.parentTrackID) d[@"parentTrackID"]=text(*t.parentTrackID);
    if(t.midiInput) d[@"midiInput"]=@(*t.midiInput);
    if(t.midiChannel) d[@"midiChannel"]=@(*t.midiChannel);
    if(t.midiOutput) d[@"midiOutput"]=@(*t.midiOutput);
    if (t.midiOutputDevice) d[@"midiOutputDevice"] = @{@"identifier":text(t.midiOutputDevice->identifier), @"name":text(t.midiOutputDevice->name)};
    if (t.midiOutputChannel) d[@"midiOutputChannel"] = @(*t.midiOutputChannel);
    if(!t.programChanges.empty()) {
        NSMutableArray* cues=[NSMutableArray array];
        for(const auto& cue:t.programChanges) [cues addObject:@{@"id":text(cue.id),@"position":@(cue.position),@"program":@(cue.program),@"channel":@(cue.channel),@"name":text(cue.name),@"output":cue.output ? @(*cue.output) : [NSNull null]}];
        d[@"programChanges"]=cues;
    }
    if(!t.chordMarkers.empty()) {
        NSMutableArray* cues=[NSMutableArray array];
        for(const auto& cue:t.chordMarkers)
            [cues addObject:@{@"id":text(cue.id),@"regionID":text(cue.regionID),@"offset":@(cue.offset),@"name":text(cue.name)}];
        d[@"chordMarkers"]=cues;
    }
    if(t.inputPatch) d[@"inputPatch"]=patchJSON(*t.inputPatch);
    if(t.importedTimecodeItems) d[@"importedTimecodeItems"]=@YES;
    if(t.timecode) d[@"timecode"]=timecodeJSON(*t.timecode);
    if(t.automationJSON) d[@"automation"]=[NSJSONSerialization JSONObjectWithData:[text(*t.automationJSON) dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    if (!t.frozenItems.empty()) {
        NSMutableArray *links = [NSMutableArray array];
        for (const auto &link : t.frozenItems)
            [links addObject:@{@"originalID":text(link.originalID), @"renderID":text(link.renderID), @"wasMuted":@(link.wasMuted)}];
        d[@"frozenItems"] = links;
    }
    if (t.freezeSourceJSON) d[@"freezeSource"] = [NSJSONSerialization JSONObjectWithData:[text(*t.freezeSourceJSON) dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    if(t.fxJSON) d[@"fx"]=[NSJSONSerialization JSONObjectWithData:[text(*t.fxJSON) dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    if(t.inputMonitoring) d[@"inputMonitoring"]=@(*t.inputMonitoring);
    if(t.recordingMonitoring) d[@"recordingMonitoring"]=@(*t.recordingMonitoring);
    if(t.recordingChannels) d[@"recordingChannels"]=@(*t.recordingChannels);
    if(t.recordingFormat) d[@"recordingFormat"]=text(*t.recordingFormat);
    if(t.recordingPostFader) d[@"recordingPostFader"]=@(*t.recordingPostFader);
    if(t.recordingPostFX) d[@"recordingPostFX"]=@(*t.recordingPostFX);
    if(t.recordingOutput) d[@"recordingOutput"]=@(*t.recordingOutput);
    if(t.color) d[@"color"]=@(*t.color);
    if(t.patch) d[@"patch"]=patchJSON(*t.patch);
    if(t.routing) d[@"routing"]=routingJSON(*t.routing);
    if(t.secondaryPatch) d[@"secondaryPatch"]=patchJSON(*t.secondaryPatch);
    if(t.outputs) d[@"outputs"]=patchesJSON(*t.outputs);
    if (t.clickSound) { NSMutableDictionary* file = [@{@"path":text(t.clickSound->path)} mutableCopy]; if(t.clickSound->sha256) file[@"sha256"]=text(*t.clickSound->sha256); d[@"clickSound"]=file; }
    if (t.audioFile) { NSMutableDictionary* file = [@{@"path":text(t.audioFile->path)} mutableCopy]; if (t.audioFile->sha256) file[@"sha256"] = text(*t.audioFile->sha256); d[@"audioFile"] = file; }
    return d;
}
static NSDictionary* regionSetlistJSON(const RegionSetlist& state) {
    NSMutableArray* lists=[NSMutableArray new];
    for(const auto& list:state.playlists) {
        NSMutableArray* ids=[NSMutableArray new]; for(const auto& id:list.regionIds) [ids addObject:text(id)];
        NSMutableDictionary* value=[@{@"id":text(list.id),@"name":text(list.name),@"songId":text(list.songId),@"regionIds":ids} mutableCopy];
        if(list.duplicates) {
            NSMutableArray* duplicates=[NSMutableArray new];
            for(const auto& duplicate:*list.duplicates) [duplicates addObject:@{@"id":text(duplicate.id),@"regionId":text(duplicate.regionId)}];
            value[@"duplicates"]=duplicates;
        }
        [lists addObject:value];
    }
    NSMutableDictionary* result=[@{@"playlists":lists,@"autoAdvance":@(state.autoAdvance)} mutableCopy];
    if(state.autoUntilBlockEnd) result[@"autoUntilBlockEnd"]=@YES;
    if(state.liveEnabled) result[@"liveEnabled"]=@(*state.liveEnabled);
    if(state.playedLiveRegionIDs) {
        NSMutableArray* ids=[NSMutableArray new]; for(const auto& id:*state.playedLiveRegionIDs) [ids addObject:text(id)];
        result[@"playedLiveRegionIDs"]=ids;
    }
    if(state.subplayExclusiveTrackIDs) { NSMutableArray* ids=[NSMutableArray new]; for(const auto& id:*state.subplayExclusiveTrackIDs) [ids addObject:text(id)]; result[@"subplayExclusiveTrackIDs"]=ids; }
    if(state.automaticSubplay) result[@"automaticSubplay"]=@(*state.automaticSubplay);
    if(state.automaticSubplaySeconds) result[@"automaticSubplaySeconds"]=@(*state.automaticSubplaySeconds);
    if(state.automaticSubplayBars) result[@"automaticSubplayBars"]=@(*state.automaticSubplayBars);
    if(state.automaticSubplayNext) result[@"automaticSubplayNext"]=@(*state.automaticSubplayNext);
    if(state.prepareWithoutPlayback) result[@"prepareWithoutPlayback"]=@(*state.prepareWithoutPlayback);
    if(state.stopAtRegionEnd) result[@"stopAtRegionEnd"]=@(*state.stopAtRegionEnd);
    if(state.selectedId) result[@"selectedId"]=text(*state.selectedId);
    if(state.blocks) {
        NSMutableArray* blocks=[NSMutableArray new];
        for(const auto& block:*state.blocks) {
            NSMutableDictionary* value=[@{@"id":text(block.id),@"songId":text(block.songId),@"name":text(block.name),@"color":@(block.color)} mutableCopy];
            if(block.symbol) value[@"symbol"]=@(*block.symbol);
            if(block.playlistId) value[@"playlistId"]=text(*block.playlistId);
            if(block.beforeRegionId) value[@"beforeRegionId"]=text(*block.beforeRegionId);
            [blocks addObject:value];
        }
        result[@"blocks"]=blocks;
    }
    return result;
}
static RegionSetlist readRegionSetlist(NSDictionary* d) {
    RegionSetlist state; state.autoAdvance=number(d[@"autoAdvance"])!=0;
    if(d[@"autoUntilBlockEnd"] && d[@"autoUntilBlockEnd"]!=NSNull.null) state.autoUntilBlockEnd=clipFXBypass(d[@"autoUntilBlockEnd"]);
    if(d[@"liveEnabled"] && d[@"liveEnabled"]!=NSNull.null) state.liveEnabled=clipFXBypass(d[@"liveEnabled"]);
    if(d[@"playedLiveRegionIDs"] && d[@"playedLiveRegionIDs"]!=NSNull.null) {
        state.playedLiveRegionIDs=std::vector<ID>{};
        for(id value in array(d[@"playedLiveRegionIDs"])) state.playedLiveRegionIDs->push_back(str(value));
    }
    if(d[@"subplayExclusiveTrackIDs"] && d[@"subplayExclusiveTrackIDs"]!=NSNull.null) { state.subplayExclusiveTrackIDs=std::vector<ID>{}; for(id value in array(d[@"subplayExclusiveTrackIDs"])) state.subplayExclusiveTrackIDs->push_back(str(value)); }
    if(d[@"automaticSubplay"] && d[@"automaticSubplay"]!=NSNull.null) state.automaticSubplay=clipFXBypass(d[@"automaticSubplay"]);
    if(d[@"automaticSubplaySeconds"] && d[@"automaticSubplaySeconds"]!=NSNull.null) state.automaticSubplaySeconds=std::clamp(number(d[@"automaticSubplaySeconds"]),1.0,5.0);
    if(d[@"automaticSubplayBars"] && d[@"automaticSubplayBars"]!=NSNull.null) state.automaticSubplayBars=std::clamp(int(number(d[@"automaticSubplayBars"])),1,5);
    if(d[@"automaticSubplayNext"] && d[@"automaticSubplayNext"]!=NSNull.null) state.automaticSubplayNext=clipFXBypass(d[@"automaticSubplayNext"]);
    if(d[@"prepareWithoutPlayback"] && d[@"prepareWithoutPlayback"]!=NSNull.null) state.prepareWithoutPlayback=clipFXBypass(d[@"prepareWithoutPlayback"]);
    if(d[@"stopAtRegionEnd"] && d[@"stopAtRegionEnd"]!=NSNull.null) state.stopAtRegionEnd=clipFXBypass(d[@"stopAtRegionEnd"]);
    if(d[@"blocks"] && d[@"blocks"]!=NSNull.null) {
        state.blocks=std::vector<SetlistBlock>{};
        for(id raw in array(d[@"blocks"])) {
            NSDictionary* value=object(raw); SetlistBlock block;
            if(value[@"symbol"] && value[@"symbol"] != NSNull.null) block.symbol = number(value[@"symbol"]) != 0;
            block.id=str(value[@"id"]); block.songId=str(value[@"songId"]); block.name=str(value[@"name"]); block.color=(unsigned)number(value[@"color"]);
            if(value[@"playlistId"] && value[@"playlistId"]!=NSNull.null) block.playlistId=str(value[@"playlistId"]);
            if(value[@"beforeRegionId"] && value[@"beforeRegionId"]!=NSNull.null) block.beforeRegionId=str(value[@"beforeRegionId"]);
            state.blocks->push_back(std::move(block));
        }
    }
    if(d[@"selectedId"] && d[@"selectedId"]!=NSNull.null) state.selectedId=str(d[@"selectedId"]);
    for(id raw in array(d[@"playlists"])) {
        NSDictionary* p=object(raw); RegionPlaylist list; list.id=str(p[@"id"]); list.name=str(p[@"name"]); list.songId=str(p[@"songId"]);
        for(id region in array(p[@"regionIds"])) list.regionIds.push_back(str(region));
        if(p[@"duplicates"] && p[@"duplicates"] != NSNull.null) {
            list.duplicates=std::vector<RegionPlaylistDuplicate>{};
            for(id rawDuplicate in array(p[@"duplicates"])) {
                NSDictionary* duplicate=object(rawDuplicate);
                list.duplicates->push_back({str(duplicate[@"id"]),str(duplicate[@"regionId"])});
            }
        }
        state.playlists.push_back(std::move(list));
    }
    return state;
}
static NSDictionary* projectJSON(const Project& p, bool includeWaveforms = true) {
    NSMutableArray *songs = [NSMutableArray new], *setlists = [NSMutableArray new];
    for (const auto& s : p.songs) {
        NSMutableArray *tracks = [NSMutableArray new], *parts = [NSMutableArray new];
        for (const auto& t : s.tracks) [tracks addObject:trackJSON(t,includeWaveforms)];
        for (const auto& part : s.parts) {
            NSMutableDictionary* region = [@{@"id":text(part.id),@"name":text(part.name),@"startTime":@(part.startTime),@"endTime":@(part.endTime)} mutableCopy];
            if (part.color) region[@"color"] = @(*part.color);
            if (part.uppercaseName) region[@"uppercaseName"] = @(*part.uppercaseName);
            if (part.subplayInitSeconds) region[@"subplayInitSeconds"] = @(*part.subplayInitSeconds);
            if (part.subplayInitBars) region[@"subplayInitBars"] = @(*part.subplayInitBars);
            if (part.parentRegionID) region[@"parentRegionID"] = text(*part.parentRegionID);
            if (part.pitchSemitones) region[@"pitchSemitones"] = @(*part.pitchSemitones);
            if (part.pitchTrackIDs) { NSMutableArray* ids = [NSMutableArray new]; for (const auto& id : *part.pitchTrackIDs) [ids addObject:text(id)]; region[@"pitchTrackIDs"] = ids; }
            if (part.pitchGroupIDs) { NSMutableArray* ids = [NSMutableArray new]; for (const auto& id : *part.pitchGroupIDs) [ids addObject:text(id)]; region[@"pitchGroupIDs"] = ids; }
            if (!part.multiLoops.empty()) region[@"multiLoops"] = multiLoopsJSON(part.multiLoops);
            if (part.totalLoop) region[@"totalLoop"] = @(*part.totalLoop);
            [parts addObject:region];
        }
        NSMutableDictionary* song=[@{@"id":text(s.id),@"name":text(s.name),@"duration":@(s.duration),@"bpm":@(s.bpm),@"beatsPerBar":@(s.beatsPerBar),@"beatUnit":@(s.beatUnit),@"tracks":tracks,@"parts":parts} mutableCopy];
        song[@"regionOwnershipInitialized"] = @(s.regionOwnershipInitialized);
        song[@"regionOwnershipVersion"] = @(s.regionOwnershipVersion);
        if (s.timeSettings) song[@"timeSettings"] = timeSettingsJSON(*s.timeSettings);
        if (s.markers) {
            NSMutableArray* markers=[NSMutableArray new];
            for (const auto& marker:*s.markers) {
                NSMutableDictionary* value = [@{@"id":text(marker.id),@"name":text(marker.name),@"position":@(marker.position),@"color":@(marker.color)} mutableCopy];
                if (marker.regionOwnerID) value[@"regionOwnerID"] = text(*marker.regionOwnerID);
                if (marker.unifiedRegionID) value[@"unifiedRegionID"] = text(*marker.unifiedRegionID);
                if (marker.section) value[@"section"] = @(*marker.section);
                if (marker.loopSection) value[@"loopSection"] = @(*marker.loopSection);
                if (marker.automaticSectionTargetID) value[@"automaticSectionTargetID"] = text(*marker.automaticSectionTargetID);
                if (marker.automaticSectionRepeatCount) value[@"automaticSectionRepeatCount"] = @(*marker.automaticSectionRepeatCount);
                if (marker.sourceRegionID) value[@"sourceRegionID"] = text(*marker.sourceRegionID);
                if (marker.tempoBPM) value[@"tempoBPM"] = @(*marker.tempoBPM);
                if (marker.tempoBeats) value[@"tempoBeats"] = @(*marker.tempoBeats);
                if (marker.tempoUnit) value[@"tempoUnit"] = @(*marker.tempoUnit);
                if (marker.tempoTimebase) value[@"tempoTimebase"] = text(*marker.tempoTimebase);
                if (marker.tempoReferenceBPM) value[@"tempoReferenceBPM"] = @(*marker.tempoReferenceBPM); if(marker.tempoPlaybackRate) value[@"tempoPlaybackRate"]=@(*marker.tempoPlaybackRate);
                if (marker.regionTempoAnchor) value[@"regionTempoAnchor"] = @(*marker.regionTempoAnchor);
                if (marker.tempoCurve) value[@"tempoCurve"] = text(*marker.tempoCurve);
                [markers addObject:value];
            }
            song[@"markers"]=markers;
        }
        [songs addObject:song];
    }
    for (const auto& s : p.setlists) { NSMutableArray* ids = [NSMutableArray new]; for (const auto& id : s.songIds) [ids addObject:text(id)]; [setlists addObject:@{@"id":text(s.id),@"name":text(s.name),@"songIds":ids}]; }
    NSMutableDictionary* result=[@{@"id":text(p.id),@"name":text(p.name),@"projectFormatVersion":@(p.projectFormatVersion),@"minimumJarasVersion":text(p.minimumJarasVersion),@"createdAt":text(p.createdAt),@"updatedAt":text(p.updatedAt),@"songs":songs,@"setlists":setlists} mutableCopy];
    if(p.importedTimeline) result[@"importedTimeline"]=@(*p.importedTimeline);
    if(p.timelineMovementLocked) result[@"timelineMovementLocked"]=@(*p.timelineMovementLocked);
    if(p.timelineLockOptions) result[@"timelineLockOptions"]=@(*p.timelineLockOptions);
    if(p.savedCursor) result[@"savedCursor"]=@{@"songID":text(p.savedCursor->songID), @"position":@(p.savedCursor->position)};
    if(p.projectSyncID) result[@"projectSyncID"]=text(*p.projectSyncID);
    if(p.partialImportIDs) { NSMutableArray* ids = [NSMutableArray new]; for(const auto& id : *p.partialImportIDs) [ids addObject:text(id)]; result[@"partialImportIDs"] = ids; }
    if(p.masterPan != 0) result[@"masterPan"]=@(p.masterPan);
    if(p.masterVolume != 1) result[@"masterVolume"]=@(p.masterVolume);
    if(p.masterMute) result[@"masterMute"]=@YES;
    if(p.masterMono) result[@"masterMono"]=@YES;
    if(p.masterPhaseInverted) result[@"masterPhaseInverted"]=@(*p.masterPhaseInverted);
    if(p.masterSolo) result[@"masterSolo"]=@YES;
    if(p.masterColor) result[@"masterColor"]=@(*p.masterColor);
    if(p.masterAutomationJSON) result[@"masterAutomation"]=[NSJSONSerialization JSONObjectWithData:[text(*p.masterAutomationJSON) dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    if(p.reductionDraftJSON) result[@"reductionDraft"]=[NSJSONSerialization JSONObjectWithData:[text(*p.reductionDraftJSON) dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    if(p.resolumeJSON) result[@"resolume"]=[NSJSONSerialization JSONObjectWithData:[text(*p.resolumeJSON) dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    if(p.masterFXJSON) result[@"masterFX"]=[NSJSONSerialization JSONObjectWithData:[text(*p.masterFXJSON) dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    if(p.masterPatch) result[@"masterPatch"]=patchJSON(*p.masterPatch);
    if(p.masterSecondaryPatch) result[@"masterSecondaryPatch"]=patchJSON(*p.masterSecondaryPatch);
    if(p.masterOutputs) result[@"masterOutputs"]=patchesJSON(*p.masterOutputs);
    if(p.regionSetlist) result[@"regionSetlist"]=regionSetlistJSON(*p.regionSetlist);
    return result;
}
static Track readTrack(NSDictionary* td) {
 Track t; if(td[@"phaseInverted"] && td[@"phaseInverted"]!=NSNull.null)t.phaseInverted=[td[@"phaseInverted"] boolValue]; if(td[@"routing"] && td[@"routing"]!=NSNull.null)t.routing=readRouting(td[@"routing"]);t.id=str(td[@"id"]); t.name=str(td[@"name"]); t.role={str(td[@"role"])}; t.volume=number(td[@"volume"]); t.pan=number(td[@"pan"]); t.mute=number(td[@"mute"])!=0; t.solo=number(td[@"solo"])!=0; t.output=number(td[@"output"]);
 if([td[@"stackedStems"] isKindOfClass:NSNumber.class])t.stackedStems=[td[@"stackedStems"] boolValue];
 if([td[@"hiddenMixerComponents"] isKindOfClass:NSNumber.class])t.hiddenMixerComponents=[td[@"hiddenMixerComponents"] intValue];
 if(td[@"heightScale"] && td[@"heightScale"]!=NSNull.null)t.heightScale=number(td[@"heightScale"]);
 if([td[@"instrumentIcon"] isKindOfClass:NSString.class])t.instrumentIcon=str(td[@"instrumentIcon"]); else t.instrumentIcon.reset();
            if (td[@"clickSound"] && td[@"clickSound"] != NSNull.null) { NSDictionary* f=object(td[@"clickSound"]); AudioFile file; file.path=str(f[@"path"]); if(f[@"sha256"] && f[@"sha256"]!=NSNull.null) file.sha256=str(f[@"sha256"]); t.clickSound=file; }
            if (td[@"audioFile"] && td[@"audioFile"] != NSNull.null) { NSDictionary* f=object(td[@"audioFile"]); AudioFile file; file.path=str(f[@"path"]); if (f[@"sha256"] && f[@"sha256"]!=NSNull.null) file.sha256=str(f[@"sha256"]); t.audioFile=file; }
            for (id rawClip in array(td[@"clips"])) { NSDictionary* cd=object(rawClip); AudioClip clip;
                if(NSDictionary *v=cd[@"adjustedVideo"]; [v isKindOfClass:NSDictionary.class]) {
                    AdjustedVideoSource visual;visual.path=str(v[@"path"]);
                    for(NSDictionary *p in array(v[@"points"]))visual.points.push_back({number(p[@"time"]),number(p[@"source"])});
                    if(v[@"loopStart"])visual.loopStart=number(v[@"loopStart"]);
                    if(v[@"loopLength"])visual.loopLength=number(v[@"loopLength"]);
                    clip.adjustedVideo=std::move(visual);
                }
                clip.id=str(cd[@"id"]); if(cd[@"regionOwnerID"] && cd[@"regionOwnerID"]!=NSNull.null) clip.regionOwnerID=str(cd[@"regionOwnerID"]); for(id stem in array(cd[@"separatedStemTracks"] ?: @[])) clip.separatedStemTracks.push_back(str(stem)); clip.name=str(cd[@"name"]); clip.startTime=number(cd[@"startTime"]); clip.duration=number(cd[@"duration"]); clip.sourceOffset=number(cd[@"sourceOffset"]); clip.playbackRate=cd[@"playbackRate"] && cd[@"playbackRate"]!=NSNull.null ? number(cd[@"playbackRate"]) : 1; for(id peak in array(cd[@"waveform"])) clip.waveform.push_back(number(peak)); if(cd[@"audioFile"] && cd[@"audioFile"]!=NSNull.null) { NSDictionary* f=object(cd[@"audioFile"]); AudioFile file; file.path=str(f[@"path"]); if(f[@"sha256"] && f[@"sha256"]!=NSNull.null) file.sha256=str(f[@"sha256"]); clip.audioFile=file; } if(cd[@"text"] && cd[@"text"]!=NSNull.null) clip.text=readClipText(cd[@"text"]); if(cd[@"midi"] && cd[@"midi"]!=NSNull.null) clip.midi=readMIDIItem(cd[@"midi"]); if(cd[@"frozenMIDI"] && cd[@"frozenMIDI"]!=NSNull.null) clip.frozenMIDI=clipFXBypass(cd[@"frozenMIDI"]); if(cd[@"renderedTiming"] && cd[@"renderedTiming"]!=NSNull.null) clip.renderedTiming=clipFXBypass(cd[@"renderedTiming"]); if(cd[@"clickDouble"] && cd[@"clickDouble"]!=NSNull.null) clip.clickDouble=clipFXBypass(cd[@"clickDouble"]); if(cd[@"renderedTempo"] && cd[@"renderedTempo"]!=NSNull.null) clip.renderedTempo=clipFXBypass(cd[@"renderedTempo"]); if(cd[@"tempoBasePlaybackRate"] && cd[@"tempoBasePlaybackRate"]!=NSNull.null) clip.tempoBasePlaybackRate=number(cd[@"tempoBasePlaybackRate"]); clip.elasticSourceScale=number(cd[@"elasticSourceScale"] ?: @1); for(id rawPoint in array(cd[@"elasticPoints"] ?: @[])){NSDictionary* point=object(rawPoint);clip.elasticPoints.push_back({number(point[@"position"]),number(point[@"source"]),number(point[@"slopeBefore"] ?: @0),number(point[@"slopeAfter"] ?: @0)});} for(id rawReference in array(cd[@"tempoRateReferences"] ?: @[])){NSDictionary* reference=object(rawReference);clip.tempoRateReferences.push_back({str(reference[@"markerID"]),number(reference[@"rate"])});} if(cd[@"pitchSemitones"] && cd[@"pitchSemitones"]!=NSNull.null) clip.pitchSemitones=number(cd[@"pitchSemitones"]); if(cd[@"gain"] && cd[@"gain"]!=NSNull.null) clip.gain=number(cd[@"gain"]); if(cd[@"phaseInverted"] && cd[@"phaseInverted"]!=NSNull.null) clip.phaseInverted=clipFXBypass(cd[@"phaseInverted"]); if(cd[@"pan"] && cd[@"pan"]!=NSNull.null) clip.pan=number(cd[@"pan"]); if(cd[@"fadeControlsEnabled"] && cd[@"fadeControlsEnabled"]!=NSNull.null) clip.fadeControlsEnabled=clipFXBypass(cd[@"fadeControlsEnabled"]); if(cd[@"fadeIn"] && cd[@"fadeIn"]!=NSNull.null) clip.fadeIn=number(cd[@"fadeIn"]); if(cd[@"fadeOut"] && cd[@"fadeOut"]!=NSNull.null) clip.fadeOut=number(cd[@"fadeOut"]); if(cd[@"fadeOutSCurve"] && cd[@"fadeOutSCurve"]!=NSNull.null) clip.fadeOutSCurve=number(cd[@"fadeOutSCurve"]); if(cd[@"fadeOutCurve"] && cd[@"fadeOutCurve"]!=NSNull.null) clip.fadeOutCurve=number(cd[@"fadeOutCurve"]); if(cd[@"fadeInSCurve"] && cd[@"fadeInSCurve"]!=NSNull.null) clip.fadeInSCurve=number(cd[@"fadeInSCurve"]); if(cd[@"fadeInCurve"] && cd[@"fadeInCurve"]!=NSNull.null) clip.fadeInCurve=number(cd[@"fadeInCurve"]); if(cd[@"normalizationGain"] && cd[@"normalizationGain"]!=NSNull.null) clip.normalizationGain=number(cd[@"normalizationGain"]); if(cd[@"channelMode"] && cd[@"channelMode"]!=NSNull.null) clip.channelMode=(int)number(cd[@"channelMode"]); if(cd[@"fxBypassed"] && cd[@"fxBypassed"]!=NSNull.null) clip.fxBypassed=clipFXBypass(cd[@"fxBypassed"]); if(cd[@"timecode"] && cd[@"timecode"]!=NSNull.null) clip.timecode=readTimecode(cd[@"timecode"]); if(cd[@"timecodeStartOffset"] && cd[@"timecodeStartOffset"]!=NSNull.null) clip.timecodeStartOffset=number(cd[@"timecodeStartOffset"]); if(cd[@"timecodeEndOffset"] && cd[@"timecodeEndOffset"]!=NSNull.null) clip.timecodeEndOffset=number(cd[@"timecodeEndOffset"]); if(cd[@"fx"] && cd[@"fx"]!=NSNull.null) clip.fxJSON=readClipFX(cd[@"fx"]); if(cd[@"automation"] && cd[@"automation"]!=NSNull.null) clip.automationJSON=str([[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:object(cd[@"automation"]) options:0 error:nil] encoding:NSUTF8StringEncoding]); for(id channel in array(cd[@"waveformChannels"] ?: @[])) { std::vector<double> values; for(id peak in array(channel)) values.push_back(number(peak)); clip.waveformChannels.push_back(std::move(values)); } if(cd[@"loopStart"] && cd[@"loopStart"]!=NSNull.null) clip.loopStart=number(cd[@"loopStart"]); if(cd[@"loopLength"] && cd[@"loopLength"]!=NSNull.null) clip.loopLength=number(cd[@"loopLength"]); if(cd[@"recordingLane"] && cd[@"recordingLane"]!=NSNull.null) clip.recordingLane=(int)number(cd[@"recordingLane"]); clip.muted=[cd[@"muted"] respondsToSelector:@selector(boolValue)] && [cd[@"muted"] boolValue]; t.clips.push_back(std::move(clip)); }
            t.importedTimecodeItems=[td[@"importedTimecodeItems"] boolValue];
            if(td[@"timecode"] && td[@"timecode"]!=NSNull.null) t.timecode=readTimecode(td[@"timecode"]);
            if(td[@"automation"] && td[@"automation"]!=NSNull.null) t.automationJSON=str([[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:object(td[@"automation"]) options:0 error:nil] encoding:NSUTF8StringEncoding]);
            for (NSDictionary *link in array(td[@"frozenItems"] ?: @[]))
                t.frozenItems.push_back({str(link[@"originalID"]), str(link[@"renderID"]), [link[@"wasMuted"] boolValue] != NO});
            if ([td[@"freezeSource"] isKindOfClass:NSDictionary.class]) t.freezeSourceJSON = str([[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:td[@"freezeSource"] options:0 error:nil] encoding:NSUTF8StringEncoding]);
            if(td[@"fx"] && td[@"fx"]!=NSNull.null) t.fxJSON=str([[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:object(td[@"fx"]) options:0 error:nil] encoding:NSUTF8StringEncoding]);
            if(td[@"stereoLink"] && td[@"stereoLink"] != NSNull.null) {
                NSDictionary* link=object(td[@"stereoLink"]);
                t.stereoLinkPartner=str(link[@"partner"]); t.stereoLinkLeft=[link[@"left"] boolValue];
                t.stereoLinkJSON=str([[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:link options:0 error:nil] encoding:NSUTF8StringEncoding]);
            }
            if(td[@"inputPatch"] && td[@"inputPatch"] != NSNull.null) t.inputPatch=readPatch(td[@"inputPatch"]);
            if(td[@"inputMonitoring"] && td[@"inputMonitoring"] != NSNull.null) t.inputMonitoring=[td[@"inputMonitoring"] boolValue];
            if(td[@"recordingMonitoring"] && td[@"recordingMonitoring"] != NSNull.null) t.recordingMonitoring=[td[@"recordingMonitoring"] boolValue];
            if(td[@"recordingChannels"] && td[@"recordingChannels"] != NSNull.null) t.recordingChannels=[td[@"recordingChannels"] intValue];
            if(td[@"recordingFormat"] && td[@"recordingFormat"] != NSNull.null) t.recordingFormat=str(td[@"recordingFormat"]);
            if(td[@"recordingPostFader"] && td[@"recordingPostFader"] != NSNull.null) t.recordingPostFader=[td[@"recordingPostFader"] boolValue];
            if(td[@"recordingPostFX"] && td[@"recordingPostFX"] != NSNull.null) t.recordingPostFX=[td[@"recordingPostFX"] boolValue];
            if(td[@"recordingOutput"] && td[@"recordingOutput"] != NSNull.null) t.recordingOutput=[td[@"recordingOutput"] boolValue];
            if(td[@"color"] && td[@"color"] != NSNull.null) t.color=(unsigned)number(td[@"color"]);
            if(td[@"parentTrackID"] && td[@"parentTrackID"] != NSNull.null) t.parentTrackID=str(td[@"parentTrackID"]);
            if(td[@"midiInput"] && td[@"midiInput"] != NSNull.null) t.midiInput=int(number(td[@"midiInput"]));
            if(td[@"midiChannel"] && td[@"midiChannel"] != NSNull.null) t.midiChannel=int(number(td[@"midiChannel"]));
            if ([td[@"midiOutputDevice"] isKindOfClass:NSDictionary.class]) {
                NSDictionary *device = td[@"midiOutputDevice"];
                t.midiOutputDevice = TrackMIDIDevice{str(device[@"identifier"]), str(device[@"name"])};
            }
            if(td[@"midiOutputChannel"] && td[@"midiOutputChannel"] != NSNull.null) t.midiOutputChannel=int(number(td[@"midiOutputChannel"]));
            if(td[@"midiOutput"] && td[@"midiOutput"] != NSNull.null) t.midiOutput=int(number(td[@"midiOutput"]));
            for(NSDictionary* cue in array(td[@"programChanges"] ?: @[])) t.programChanges.push_back({str(cue[@"id"]),number(cue[@"position"]),(int)number(cue[@"program"]),(int)number(cue[@"channel"]),str(cue[@"name"] ?: @""), cue[@"output"] && cue[@"output"] != [NSNull null] ? std::optional<int>((int)number(cue[@"output"])) : std::nullopt});
            for(NSDictionary* cue in array(td[@"chordMarkers"] ?: @[]))
                t.chordMarkers.push_back({str(cue[@"id"]),str(cue[@"regionID"]),number(cue[@"offset"]),str(cue[@"name"])});
            if(td[@"secondaryPatch"] && td[@"secondaryPatch"]!=NSNull.null) t.secondaryPatch=readPatch(td[@"secondaryPatch"]);
            if(td[@"patch"] && td[@"patch"] != NSNull.null) t.patch=readPatch(td[@"patch"]);
            if(td[@"outputs"] && td[@"outputs"] != NSNull.null) t.outputs=readPatches(td[@"outputs"]);
    return t;
}
static Project readProject(NSDictionary* d) {
    Project p; p.id=str(d[@"id"]); p.name=str(d[@"name"]); p.projectFormatVersion=number(d[@"projectFormatVersion"]); p.minimumJarasVersion=str(d[@"minimumJarasVersion"]); p.createdAt=str(d[@"createdAt"]); p.updatedAt=str(d[@"updatedAt"]);
    if(d[@"projectSyncID"] && d[@"projectSyncID"] != NSNull.null) p.projectSyncID=str(d[@"projectSyncID"]);
    if(d[@"partialImportIDs"] && d[@"partialImportIDs"] != NSNull.null) { p.partialImportIDs.emplace(); for(id value in array(d[@"partialImportIDs"])) p.partialImportIDs->push_back(str(value)); }
    if(d[@"importedTimeline"] && d[@"importedTimeline"] != NSNull.null) p.importedTimeline=number(d[@"importedTimeline"])!=0;
    if(d[@"timelineMovementLocked"] && d[@"timelineMovementLocked"] != NSNull.null) p.timelineMovementLocked=number(d[@"timelineMovementLocked"])!=0;
    if(d[@"timelineLockOptions"] && d[@"timelineLockOptions"] != NSNull.null) p.timelineLockOptions=jaras::TimelineLocks::normalize((int)number(d[@"timelineLockOptions"]));
    if(d[@"savedCursor"] && d[@"savedCursor"] != NSNull.null) {
        NSDictionary* cursor=object(d[@"savedCursor"]);
        p.savedCursor=SavedProjectCursor{str(cursor[@"songID"]), number(cursor[@"position"])};
    }
    for (id rawSong in array(d[@"songs"])) {
        NSDictionary* sd=object(rawSong); Song s; s.id=str(sd[@"id"]); s.name=str(sd[@"name"]); s.duration=number(sd[@"duration"]); s.bpm=number(sd[@"bpm"]); s.beatsPerBar=sd[@"beatsPerBar"] ? number(sd[@"beatsPerBar"]) : 4; s.beatUnit=sd[@"beatUnit"] ? number(sd[@"beatUnit"]) : 4;
        s.regionOwnershipInitialized = [sd[@"regionOwnershipInitialized"] respondsToSelector:@selector(boolValue)] && [sd[@"regionOwnershipInitialized"] boolValue];
        if (sd[@"regionOwnershipVersion"] && sd[@"regionOwnershipVersion"] != NSNull.null) {
            const double version = number(sd[@"regionOwnershipVersion"]);
            if (version < 0 || version > 1000000 || version != std::floor(version)) throw std::invalid_argument("Invalid region ownership version");
            s.regionOwnershipVersion = static_cast<int>(version);
        }
        if (sd[@"timeSettings"] && sd[@"timeSettings"] != NSNull.null) s.timeSettings = readTimeSettings(object(sd[@"timeSettings"]));
        for (id rawTrack in array(sd[@"tracks"])) s.tracks.push_back(readTrack(object(rawTrack)));
        for (id rawPart in array(sd[@"parts"])) { NSDictionary* part=object(rawPart); s.parts.push_back({str(part[@"id"]),str(part[@"name"]),number(part[@"startTime"]),number(part[@"endTime"])}); if (part[@"subplayInitSeconds"] && part[@"subplayInitSeconds"] != NSNull.null) s.parts.back().subplayInitSeconds = number(part[@"subplayInitSeconds"]); if (part[@"subplayInitBars"] && part[@"subplayInitBars"] != NSNull.null) s.parts.back().subplayInitBars = int(number(part[@"subplayInitBars"])); if (part[@"multiLoops"] && part[@"multiLoops"] != NSNull.null) s.parts.back().multiLoops = readMultiLoops(part[@"multiLoops"]); if (part[@"totalLoop"] && part[@"totalLoop"] != NSNull.null) s.parts.back().totalLoop = [part[@"totalLoop"] boolValue]; if (part[@"color"] && part[@"color"] != NSNull.null) { double color = number(part[@"color"]); if (color < 0 || color > 0xFFFFFF || color != (unsigned)color) throw std::invalid_argument("Invalid region color"); s.parts.back().color = (unsigned)color; } if (part[@"uppercaseName"] && part[@"uppercaseName"] != NSNull.null) s.parts.back().uppercaseName = [part[@"uppercaseName"] boolValue]; if (part[@"parentRegionID"] && part[@"parentRegionID"] != NSNull.null) s.parts.back().parentRegionID = str(part[@"parentRegionID"]); if (part[@"pitchSemitones"] && part[@"pitchSemitones"] != NSNull.null) { double value = number(part[@"pitchSemitones"]); if (value != std::round(value) || value < -12 || value > 12) throw std::invalid_argument("Invalid region pitch"); s.parts.back().pitchSemitones = (int)value; } for (NSString* key in @[@"pitchTrackIDs", @"pitchGroupIDs"]) if (part[key] && part[key] != NSNull.null) { std::vector<ID> ids; for (id value in array(part[key])) ids.push_back(str(value)); if ([key isEqualToString:@"pitchTrackIDs"]) s.parts.back().pitchTrackIDs = std::move(ids); else s.parts.back().pitchGroupIDs = std::move(ids); } }
        if (sd[@"markers"] && sd[@"markers"] != NSNull.null) {
            s.markers.emplace();
            for (id raw in array(sd[@"markers"])) {
                NSDictionary* marker=object(raw);
                s.markers->push_back({str(marker[@"id"]),str(marker[@"name"]),number(marker[@"position"]),(unsigned)number(marker[@"color"])});
                if (marker[@"regionOwnerID"] && marker[@"regionOwnerID"] != NSNull.null) s.markers->back().regionOwnerID = str(marker[@"regionOwnerID"]);
                if (marker[@"unifiedRegionID"] && marker[@"unifiedRegionID"] != NSNull.null) s.markers->back().unifiedRegionID = str(marker[@"unifiedRegionID"]);
                if (marker[@"tempoBPM"] && marker[@"tempoBPM"] != NSNull.null) s.markers->back().tempoBPM = number(marker[@"tempoBPM"]);
                if (marker[@"tempoBeats"] && marker[@"tempoBeats"] != NSNull.null) { double n = number(marker[@"tempoBeats"]); if (n != std::round(n) || n < 1 || n > 32) throw std::invalid_argument("Invalid tempo meter"); s.markers->back().tempoBeats = (int)n; }
                if (marker[@"tempoUnit"] && marker[@"tempoUnit"] != NSNull.null) { double n = number(marker[@"tempoUnit"]); if (n != std::round(n) || n < 1 || n > 64) throw std::invalid_argument("Invalid tempo meter"); s.markers->back().tempoUnit = (int)n; }
                if (marker[@"tempoTimebase"] && marker[@"tempoTimebase"] != NSNull.null) s.markers->back().tempoTimebase = str(marker[@"tempoTimebase"]);
                if (marker[@"tempoReferenceBPM"] && marker[@"tempoReferenceBPM"] != NSNull.null) s.markers->back().tempoReferenceBPM = number(marker[@"tempoReferenceBPM"]); if(marker[@"tempoPlaybackRate"] && marker[@"tempoPlaybackRate"]!=NSNull.null) s.markers->back().tempoPlaybackRate=number(marker[@"tempoPlaybackRate"]);
                if ([marker[@"regionTempoAnchor"] isKindOfClass:NSNumber.class]) s.markers->back().regionTempoAnchor = [marker[@"regionTempoAnchor"] boolValue];
                if ([marker[@"tempoCurve"] isKindOfClass:NSString.class]) s.markers->back().tempoCurve = str(marker[@"tempoCurve"]);
                if (marker[@"section"] && marker[@"section"] != NSNull.null) s.markers->back().section = [marker[@"section"] boolValue];
                if (marker[@"loopSection"] && marker[@"loopSection"] != NSNull.null) s.markers->back().loopSection = [marker[@"loopSection"] boolValue];
                if (marker[@"automaticSectionTargetID"] && marker[@"automaticSectionTargetID"] != NSNull.null) s.markers->back().automaticSectionTargetID = str(marker[@"automaticSectionTargetID"]);
                if (marker[@"automaticSectionRepeatCount"] && marker[@"automaticSectionRepeatCount"] != NSNull.null) {
                    const double count = number(marker[@"automaticSectionRepeatCount"]);
                    if (count < 1 || count > 20 || count != std::floor(count)) throw std::invalid_argument("Invalid automatic section repeat count");
                    s.markers->back().automaticSectionRepeatCount = int(count);
                }
                if (marker[@"sourceRegionID"] && marker[@"sourceRegionID"] != NSNull.null) s.markers->back().sourceRegionID = str(marker[@"sourceRegionID"]);
            }
        }
        p.songs.push_back(std::move(s));
    }
    for (id rawSet in array(d[@"setlists"])) { NSDictionary* sd=object(rawSet); Setlist s; s.id=str(sd[@"id"]); s.name=str(sd[@"name"]); for (id songId in array(sd[@"songIds"])) s.songIds.push_back(str(songId)); p.setlists.push_back(std::move(s)); }
    if(d[@"masterPan"] && d[@"masterPan"] != NSNull.null) p.masterPan=number(d[@"masterPan"]);
    if(d[@"masterVolume"] && d[@"masterVolume"] != NSNull.null) p.masterVolume=number(d[@"masterVolume"]);
    p.masterMute=[d[@"masterMute"] respondsToSelector:@selector(boolValue)] && [d[@"masterMute"] boolValue];
    if(d[@"masterPhaseInverted"] && d[@"masterPhaseInverted"]!=NSNull.null)p.masterPhaseInverted=[d[@"masterPhaseInverted"] boolValue];
    p.masterMono=[d[@"masterMono"] respondsToSelector:@selector(boolValue)] && [d[@"masterMono"] boolValue];
    p.masterSolo=[d[@"masterSolo"] respondsToSelector:@selector(boolValue)] && [d[@"masterSolo"] boolValue];
    if(d[@"masterColor"] && d[@"masterColor"] != NSNull.null) {
        double color=number(d[@"masterColor"]);
        if(color < 0 || color > 0xffffff || color != std::round(color)) throw std::invalid_argument("Invalid master color");
        p.masterColor=(unsigned)color;
    }
    if(d[@"masterAutomation"] && d[@"masterAutomation"]!=NSNull.null) p.masterAutomationJSON=str([[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:object(d[@"masterAutomation"]) options:0 error:nil] encoding:NSUTF8StringEncoding]);
    if(d[@"reductionDraft"] && d[@"reductionDraft"]!=NSNull.null) p.reductionDraftJSON=str([[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:object(d[@"reductionDraft"]) options:0 error:nil] encoding:NSUTF8StringEncoding]);
    if(d[@"resolume"] && d[@"resolume"]!=NSNull.null) p.resolumeJSON=str([[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:object(d[@"resolume"]) options:0 error:nil] encoding:NSUTF8StringEncoding]);
    if(d[@"masterFX"] && d[@"masterFX"]!=NSNull.null) p.masterFXJSON=str([[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:object(d[@"masterFX"]) options:0 error:nil] encoding:NSUTF8StringEncoding]);
    if(d[@"masterPatch"] && d[@"masterPatch"] != NSNull.null) p.masterPatch=readPatch(d[@"masterPatch"]);
    if(d[@"masterOutputs"] && d[@"masterOutputs"] != NSNull.null) p.masterOutputs=readPatches(d[@"masterOutputs"]);
    if(d[@"masterSecondaryPatch"] && d[@"masterSecondaryPatch"] != NSNull.null) p.masterSecondaryPatch=readPatch(d[@"masterSecondaryPatch"]);
    if(d[@"regionSetlist"] && d[@"regionSetlist"]!=NSNull.null) p.regionSetlist=readRegionSetlist(object(d[@"regionSetlist"]));
    return p;
}
static void report(NSError** error, const std::exception& e) { if (error) *error = [NSError errorWithDomain:@"JarasLiveCore" code:1 userInfo:@{NSLocalizedDescriptionKey:text(e.what())}]; }
@implementation JarasCoreBridge {
    std::unique_ptr<Engine> _engine; TrackTaxonomy _taxonomy;
    NSDictionary<NSString*,NSDictionary<NSString*,NSDictionary*>*>* _snapshotTracks;
    uint64_t _snapshotRevision;
}
- (instancetype)init { if ((self=[super init])) _engine=std::make_unique<Engine>(); return self; }
+ (NSData*)regionTempoPlan:(NSData*)metadata region:(NSString*)identifier target:(double)bpm clickBeats:(NSArray<NSNumber*>*)beats error:(NSError**)error {
    NSDictionary *dict=[NSJSONSerialization JSONObjectWithData:metadata options:0 error:error];
    if (!dict) return nil;
    try {
        Project project=readProject(dict);
        if(project.songs.empty()) throw std::invalid_argument("Region not found.");
        auto& song=project.songs.front();
        auto region=std::find_if(song.parts.begin(),song.parts.end(),[&](const Part& p){return p.id==str(identifier);});
        if(region==song.parts.end()) throw std::invalid_argument("Region not found.");
        regionTempo::Plan plan(song,*region,bpm);
        std::vector<double> onsets;
        onsets.reserve(beats.count);
        for (NSNumber *at in beats) onsets.push_back(at.doubleValue);
        plan.alignToClick(std::move(onsets));
        NSMutableArray *output=[NSMutableArray new], *source=[NSMutableArray new];
        for(double edge:plan.edges){[source addObject:@(edge)];[output addObject:@(plan.time.position(edge))];}
        plan.apply(project,song,*region,[]{return str(NSUUID.UUID.UUIDString);});
        NSDictionary *mapped=[projectJSON(project, false)[@"songs"] firstObject];
        return [NSJSONSerialization dataWithJSONObject:@{@"region":identifier,@"targetBPM":@(bpm),@"source":source,@"output":output,@"parts":mapped[@"parts"],@"markers":mapped[@"markers"]} options:0 error:error];
    } catch(const std::exception& e){report(error,e);return nil;}
}
+ (BOOL)renderFixedTempo:(NSURL*)input to:(NSURL*)output source:(NSArray<NSNumber*>*)source outputTimes:(NSArray<NSNumber*>*)times progress:(BOOL (^)(double))progress error:(NSError**)error {
    try {
        if(source.count!=times.count)throw std::invalid_argument("Invalid tempo map.");
        std::vector<catlive::regionTempo::Anchor> anchors;
        for(NSUInteger i=0;i<source.count;++i)anchors.push_back({source[i].doubleValue,times[i].doubleValue});
        catlive::regionTempo::render(input.fileSystemRepresentation, output.fileSystemRepresentation, anchors,
            [&](double value){return bool(progress(value));});
        return YES;
    } catch(const std::exception& e){report(error,e);return NO;}
}
- (BOOL)applyProjectEditData:(NSData*)data error:(NSError**)error {
    id decoded=[NSJSONSerialization JSONObjectWithData:data options:0 error:error]; if (!decoded) return NO;
    try { _engine->applyProjectEdit(readProject(object(decoded))); return YES; } catch(const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)applyProjectMetadataEditData:(NSData*)data preservingWaveforms:(NSArray<NSString*>*)identifiers error:(NSError**)error {
    id decoded=[NSJSONSerialization JSONObjectWithData:data options:0 error:error]; if(!decoded) return NO;
    try {
        std::map<ID,const AudioClip*> existing;
        for(const auto& song:_engine->project().songs) for(const auto& track:song.tracks) for(const auto& clip:track.clips) existing.emplace(clip.id,&clip);
        std::set<ID> pending;
        for(id identifier:array(identifiers)) {
            const auto key=str(identifier);
            if(!pending.insert(key).second || existing.find(key)==existing.end()) throw std::invalid_argument("Unknown or duplicate preserved waveform ID");
        }
        Project project=readProject(object(decoded));
        for(auto& song:project.songs) for(auto& track:song.tracks) for(auto& clip:track.clips) {
            if(!pending.erase(clip.id)) continue;
            if(!clip.waveform.empty() || !clip.waveformChannels.empty()) throw std::invalid_argument("Preserved waveform data must be omitted");
            const auto previous=existing.at(clip.id);
            clip.waveform=previous->waveform; clip.waveformChannels=previous->waveformChannels;
        }
        if(!pending.empty()) throw std::invalid_argument("Preserved waveform item is missing from the edit");
        _engine->applyProjectEdit(std::move(project)); return YES;
    } catch(const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)applyTrackStructureEditData:(NSData*)data trackOrders:(NSDictionary<NSString*,NSArray<NSString*>*>*)orders preservingWaveforms:(NSDictionary<NSString*,NSString*>*)identifiers error:(NSError**)error {
    id decoded=[NSJSONSerialization JSONObjectWithData:data options:0 error:error]; if(!decoded) return NO;
    try {
        Project project=readProject(object(decoded));
        if(orders.count!=project.songs.size()) throw std::invalid_argument("Incomplete track order");
        for(auto& song:project.songs) {
            NSArray* order=orders[text(song.id)];
            if(![order isKindOfClass:NSArray.class]) throw std::invalid_argument("Missing track order");
            const auto& songs=_engine->project().songs;
            const auto previous=std::find_if(songs.begin(),songs.end(),[&](const Song& old){ return old.id==song.id; });
            std::map<ID,const Track*> unchanged;
            if(previous!=songs.end()) for(const auto& track:previous->tracks) unchanged.emplace(track.id,&track);
            std::map<ID,Track> changed;
            for(auto& track:song.tracks) if(!changed.emplace(track.id,std::move(track)).second) throw std::invalid_argument("Duplicate changed track");
            std::vector<Track> tracks; tracks.reserve(order.count);
            std::set<ID> seen;
            for(id identifier:order) {
                const auto key=str(identifier);
                if(!seen.insert(key).second) throw std::invalid_argument("Duplicate track order ID");
                const auto edited=changed.find(key);
                if(edited!=changed.end()) { tracks.push_back(std::move(edited->second)); changed.erase(edited); }
                else {
                    const auto kept=unchanged.find(key);
                    if(kept==unchanged.end()) throw std::invalid_argument("Unknown retained track");
                    tracks.push_back(*kept->second);
                }
            }
            if(!changed.empty()) throw std::invalid_argument("Changed track missing from order");
            song.tracks=std::move(tracks);
        }
        std::map<ID,const AudioClip*> existing;
        for(const auto& song:_engine->project().songs) for(const auto& track:song.tracks) for(const auto& clip:track.clips) existing.emplace(clip.id,&clip);
        std::map<ID,ID> pending;
        for(id identifier in identifiers) {
            const auto key=str(identifier), source=str(identifiers[identifier]);
            if(!pending.emplace(key,source).second || existing.find(source)==existing.end()) throw std::invalid_argument("Unknown or duplicate preserved waveform ID");
        }
        for(auto& song:project.songs) for(auto& track:song.tracks) for(auto& clip:track.clips) {
            const auto found=pending.find(clip.id);
            if(found==pending.end()) continue;
            if(!clip.waveform.empty() || !clip.waveformChannels.empty()) throw std::invalid_argument("Preserved waveform data must be omitted");
            const auto previous=existing.at(found->second);
            clip.waveform=previous->waveform; clip.waveformChannels=previous->waveformChannels;
            pending.erase(found);
        }
        if(!pending.empty()) throw std::invalid_argument("Preserved waveform item is missing from the edit");
        _engine->applyProjectEdit(std::move(project)); return YES;
    } catch(const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)loadProjectData:(NSData*)data error:(NSError**)error {
    id decoded=[NSJSONSerialization JSONObjectWithData:data options:0 error:error]; if (!decoded) return NO;
    try { _engine->loadProject(readProject(object(decoded))); return YES; } catch(const std::exception& e) { report(error,e); return NO; }
}
// This bridge is in-process: both sides use the host's native IEEE Double
// representation. Validate the entire detached project before replacing it.
- (BOOL)loadProjectData:(NSData*)data waveforms:(NSDictionary<NSString*,NSArray<NSData*>*>*)waveforms error:(NSError**)error {
    id decoded=[NSJSONSerialization JSONObjectWithData:data options:0 error:error]; if(!decoded) return NO;
    try {
        auto project=readProject(object(decoded));
        std::set<std::string> pending;
        for(NSString* key in object(waveforms)) pending.insert(str(key));
        auto readPeaks=[](id raw) {
            if(![raw isKindOfClass:NSData.class]) throw std::invalid_argument("Expected waveform bytes");
            NSData* bytes=raw;
            if(bytes.length % sizeof(double)) throw std::invalid_argument("Invalid waveform byte length");
            std::vector<double> values(bytes.length/sizeof(double));
            if(bytes.length) [bytes getBytes:values.data() length:bytes.length];
            return values;
        };
        for(auto& song:project.songs) for(auto& track:song.tracks) for(auto& clip:track.clips) {
            if(!pending.erase(clip.id)) throw std::invalid_argument("Missing or duplicate waveform item");
            if(!clip.waveform.empty() || !clip.waveformChannels.empty()) throw std::invalid_argument("Inline waveform data must be omitted");
            NSArray* channels=array(waveforms[text(clip.id)]);
            if(channels.count==0) throw std::invalid_argument("Missing waveform channel buffer");
            clip.waveform=readPeaks(channels[0]);
            for(NSUInteger index=1;index<channels.count;++index) clip.waveformChannels.push_back(readPeaks(channels[index]));
        }
        if(!pending.empty()) throw std::invalid_argument("Unknown waveform item");
        _engine->loadProject(std::move(project)); return YES;
    } catch(const std::exception& e) { report(error,e); return NO; }
}
+ (void)setProjectSyncPaired:(BOOL)value { projectSync::paired=value; }
- (NSData*)projectSyncArrangementWithError:(NSError**)error {
    try {
        auto song=_engine->currentSong();
        if(!song)throw std::invalid_argument("No current arrangement");
        auto bytes=projectSync::encodeArrangement(projectSync::describe(_engine->project(),*song));
        return [NSData dataWithBytes:bytes.data() length:bytes.size()];
    } catch(const std::exception &e) { report(error,e);return nil; }
}
- (NSDictionary<NSString*,id>*)translateProjectSync:(NSData*)data arrangement:(NSData*)routing focus:(NSString*)focus error:(NSError**)error {
    try {
        const auto source=projectSync::decodeArrangement(routing.bytes,routing.length);
        auto frame=projectSync::decode(data.bytes,data.length);
        auto song=_engine->currentSong();
        if(!song || !frame.transport.songId || !projectSync::sameID(source.song,*frame.transport.songId))throw std::invalid_argument("Invalid Project Sync arrangement");
        const auto mapping=projectSync::match(source,_engine->project(),*song);
        projectSync::translate(frame,mapping,_engine->project(),*song,_engine->transport());
        auto bytes=projectSync::encode(std::move(frame));
        NSMutableDictionary *result=[@{@"data":[NSData dataWithBytes:bytes.data() length:bytes.size()]} mutableCopy];
        if(focus)if(auto mapped=mapping.focus(str(focus)))result[@"focused"]=text(*mapped);
        NSMutableArray *missing=[NSMutableArray array];
        for(auto &name:mapping.missing)[missing addObject:text(name)];
        result[@"missing"]=missing;
        return result;
    } catch(const std::exception &e) { report(error,e);return nil; }
}
+ (void)setProjectSyncFollowing:(BOOL)following { projectSync::following=following; }
- (void)setProjectSyncID:(NSString*)identifier { _engine->setProjectSyncID(str(identifier)); }
- (NSData*)projectSyncFrameWithError:(NSError**)error {
    try { auto bytes=projectSync::encode(_engine->projectSyncFrame()); return [NSData dataWithBytes:bytes.data() length:bytes.size()]; }
    catch(const std::exception& e) { report(error,e); return nil; }
}
- (NSData*)applyProjectSyncData:(NSData*)data elapsed:(double)elapsed first:(BOOL)first error:(NSError**)error {
    try {
        auto frame=projectSync::decode(data.bytes,data.length);
        bool mixerChanged=false;
        _engine->applyProjectSync(frame,elapsed,first,&mixerChanged);
        NSData* playback=[self playbackSnapshotWithError:error]; if(!playback) return nil;
        NSMutableDictionary* result=[[NSJSONSerialization JSONObjectWithData:playback options:0 error:error] mutableCopy];
        if(frame.setlist) result[@"syncSetlist"]=regionSetlistJSON(*frame.setlist);
        if (!frame.heights.empty()) {
            NSMutableArray *heights = [NSMutableArray array];
            for (const auto& h : frame.heights)
                [heights addObject:@{@"id":text(h.id), @"scale":h.scale ? @(*h.scale) : NSNull.null}];
            result[@"syncHeights"] = heights;
        }
        if (!frame.tunings.empty()) {
            auto targetIDs = [](const std::optional<std::vector<ID>>& list) -> id {
                if (!list) return NSNull.null;
                NSMutableArray *ids = [NSMutableArray array];
                for (const auto& value : *list) [ids addObject:text(value)];
                return ids;
            };
            NSMutableArray *tunings = [NSMutableArray array];
            for (const auto& t : frame.tunings)
                [tunings addObject:@{@"id":text(t.id), @"steps":t.biasedSteps ? @(*t.biasedSteps - 12) : NSNull.null,
                                     @"tracks":targetIDs(t.tracks), @"groups":targetIDs(t.groups)}];
            result[@"syncTunings"] = tunings;
        }
        if(mixerChanged || first) {
            const auto &m=frame.mixer; NSMutableArray *tracks=[NSMutableArray array];
            for(const auto &t:m.tracks) [tracks addObject:@{@"id":text(t.id),@"volume":@(t.volume),@"pan":@(t.pan),@"mute":@(t.mute),@"solo":@(t.solo)}];
            result[@"syncMixer"]=@{@"masterVolume":@(m.masterVolume),@"masterPan":@(m.masterPan),@"masterMute":@(m.masterMute),@"masterSolo":@(m.masterSolo),@"tracks":tracks};
        }
        return [NSJSONSerialization dataWithJSONObject:result options:0 error:error];
    } catch(const std::exception& e) { report(error,e); return nil; }
}
- (BOOL)executeAutomation:(NSString*)command target:(NSString*)target value:(double)value error:(NSError**)error {
    projectSync::Internal internal;
    return [self executeCommand:command target:target value:value error:error];
}
- (double)subplayPreparationPosition { return _engine->subplayPreparationPosition(); }
- (BOOL)executeCommand:(NSString*)command target:(NSString*)target value:(double)value error:(NSError**)error {
    static const std::map<std::string,CommandKind> commands={{"toggleMultiLoopBypass",CommandKind::toggleMultiLoopBypass},{"queueSection",CommandKind::queueSection},{"cancelSection",CommandKind::cancelSection},{"clipFadeIn",CommandKind::clipFadeIn},{"clipFadeOut",CommandKind::clipFadeOut},{"clipFadeInCurve",CommandKind::clipFadeInCurve},{"clipFadeInSCurve",CommandKind::clipFadeInSCurve},{"clipFadeOutCurve",CommandKind::clipFadeOutCurve},{"clipFadeOutSCurve",CommandKind::clipFadeOutSCurve},{"phase",CommandKind::phase},{"loopStart",CommandKind::loopStart},{"loopEnd",CommandKind::loopEnd},{"escape",CommandKind::escape},{"masterMono",CommandKind::masterMono},{"ignoreNext",CommandKind::ignoreNext},{"tempo",CommandKind::tempo},{"beatsPerBar",CommandKind::beatsPerBar},{"beatUnit",CommandKind::beatUnit},{"selectRegion",CommandKind::selectRegion},{"queueRegion",CommandKind::queueRegion},{"clipMute",CommandKind::clipMute},{"clipGain",CommandKind::clipGain},{"clipPhase",CommandKind::clipPhase},{"clipPan",CommandKind::clipPan},{"clipChannelMode",CommandKind::clipChannelMode},{"clipNormalization",CommandKind::clipNormalization},{"clipPitch",CommandKind::clipPitch},{"pause",CommandKind::pause},{"play",CommandKind::play},{"stop",CommandKind::stop},{"next",CommandKind::next},{"previous",CommandKind::previous},{"queue",CommandKind::queue},{"select",CommandKind::select},{"toggleLoop",CommandKind::toggleLoop},{"seek",CommandKind::seek},{"editSeek",CommandKind::editSeek},{"queueBeatSeek",CommandKind::queueBeatSeek},{"queueBarSeek",CommandKind::queueBarSeek},{"queueMarkerSeek",CommandKind::queueMarkerSeek},{"queuePartSeek",CommandKind::queuePartSeek},{"cancelBeatSeek",CommandKind::cancelBeatSeek},{"subPlay",CommandKind::subPlay},{"subStop",CommandKind::subStop},{"subSeek",CommandKind::subSeek},{"stopAll",CommandKind::stopAll},{"volume",CommandKind::volume},{"pan",CommandKind::pan},{"mute",CommandKind::mute},{"solo",CommandKind::solo}};
    try { auto found=commands.find(str(command)); if(found==commands.end()) throw std::invalid_argument("Unknown command"); _engine->execute({found->second,target?str(target):"",value}); return YES; } catch(const std::exception& e) { report(error,e); return NO; }
}
- (NSData*)snapshotWithError:(NSError**)error {
    NSData* playback=[self playbackSnapshotWithError:error]; if(!playback) return nil;
    NSMutableDictionary* data=[[NSJSONSerialization JSONObjectWithData:playback options:0 error:error] mutableCopy];
    data[@"project"]=projectJSON(_engine->project());
    return [NSJSONSerialization dataWithJSONObject:data options:0 error:error];
}
- (NSData*)metadataSnapshotWithError:(NSError**)error {
    NSData* playback=[self playbackSnapshotWithError:error]; if(!playback) return nil;
    NSMutableDictionary* data=[[NSJSONSerialization JSONObjectWithData:playback options:0 error:error] mutableCopy];
    data[@"project"]=projectJSON(_engine->project(),false);
    return [NSJSONSerialization dataWithJSONObject:data options:0 error:error];
}
- (NSData*)trackMetadataSnapshotWithRevision:(uint64_t)revision error:(NSError**)error {
    NSData* playback=[self playbackSnapshotWithError:error]; if(!playback) return nil;
    NSMutableDictionary* data=[[NSJSONSerialization JSONObjectWithData:playback options:0 error:error] mutableCopy];
    NSMutableDictionary* project=[projectJSON(_engine->project(),false) mutableCopy];
    NSMutableArray* songs=[NSMutableArray new];
    NSMutableDictionary* orders=[NSMutableDictionary new];
    NSMutableDictionary* next=[NSMutableDictionary new];
    const bool reuse=revision!=0 && revision==_snapshotRevision;
    for(NSDictionary* original in project[@"songs"]) {
        NSMutableDictionary* song=[original mutableCopy];
        NSString* songID=song[@"id"];
        NSDictionary* previous=reuse ? _snapshotTracks[songID] : nil;
        NSMutableDictionary* retained=[NSMutableDictionary new];
        NSMutableArray* changed=[NSMutableArray new];
        NSMutableArray* order=[NSMutableArray new];
        for(NSDictionary* track in song[@"tracks"]) {
            NSString* trackID=track[@"id"];
            [order addObject:trackID]; retained[trackID]=track;
            // Compare the complete canonical metadata, including changes made
            // by native normalization. Never infer sameness from UI revisions.
            if(![track isEqualToDictionary:previous[trackID]]) [changed addObject:track];
        }
        song[@"tracks"]=changed; [songs addObject:song];
        orders[songID]=order; next[songID]=retained;
    }
    project[@"songs"]=songs; data[@"project"]=project;
    const uint64_t nextRevision=_snapshotRevision==UINT64_MAX ? 1 : _snapshotRevision+1;
    NSData* result=[NSJSONSerialization dataWithJSONObject:@{@"snapshot":data,@"trackOrders":orders,@"revision":@(nextRevision)} options:0 error:error];
    // A stale caller token falls back to a full read. A failed serialization
    // does not advance either cache, so retries cannot omit unseen tracks.
    if(result) { _snapshotTracks=next; _snapshotRevision=nextRevision; }
    return result;
}
- (NSData*)playbackSnapshotWithError:(NSError**)error {
    const auto& t=_engine->transport();
    NSDictionary* transport=@{@"exclusivePlaybackRegionId":optionalID(t.exclusivePlaybackRegionId),@"subExclusivePlaybackRegionId":optionalID(t.subExclusivePlaybackRegionId),@"playbackStartRegionId":optionalID(t.playbackStartRegionId),@"subPlaybackStartRegionId":optionalID(t.subPlaybackStartRegionId),@"multiLoopsBypassed":@(t.multiLoopsBypassed),@"queuedSectionMarkerId":optionalID(t.queuedSectionMarkerId),@"automaticSectionTriggerId":optionalID(t.automaticSectionTriggerId),@"sectionQueueStartedAt":@(t.sectionQueueStartedAt),@"sectionJumpSerial":@(t.sectionJumpSerial),@"repeatWrapSerial":@(t.repeatWrapSerial),@"beatSeek":(t.beatSeek ? (id)@{@"boundary":@(t.beatSeek->boundary),@"destination":@(t.beatSeek->destination)} : NSNull.null),@"multiLoop":multiLoopPlaybackJSON(t.multiLoop),@"ignoreNextAfter":t.ignoreNextAfter ? (id)@(*t.ignoreNextAfter) : NSNull.null,@"ignoreNextEnd":t.ignoreNextEnd ? (id)@(*t.ignoreNextEnd) : NSNull.null,@"ignoreNextRegionId":optionalID(t.ignoreNextRegionId),@"subPlayPromotion":@(t.subPlayPromotion),@"regionId":optionalID(t.regionId),@"queuedRegionId":optionalID(t.queuedRegionId),@"playlistEntryId":optionalID(t.playlistEntryId),@"queuedPlaylistEntryId":optionalID(t.queuedPlaylistEntryId),@"queueStartedAt":@(t.queueStartedAt),@"paused":@(t.paused),@"playing":@(t.playing),@"songId":optionalID(t.songId),@"position":@(t.position),@"editPosition":@(t.editPosition),@"queue":@{@"songId":optionalID(t.queue.songId)},@"loop":@{@"enabled":@(t.loop.enabled),@"start":t.loop.start ? (id)@(*t.loop.start) : NSNull.null,@"end":t.loop.end ? (id)@(*t.loop.end) : NSNull.null},@"subPlay":@{@"playing":@(t.subPlay.playing),@"position":@(t.subPlay.position)}};
    NSMutableDictionary* presentedTransport = [transport mutableCopy];
    if (t.automaticSectionNotice) presentedTransport[@"automaticSectionNotice"] = text(*t.automaticSectionNotice);
    return [NSJSONSerialization dataWithJSONObject:@{@"transport":presentedTransport,@"nextSongId":optionalID(_engine->nextSongId())} options:0 error:error];
}
- (BOOL)configureRegionSetlistData:(NSData*)data error:(NSError**)error {
    id decoded=[NSJSONSerialization JSONObjectWithData:data options:0 error:error]; if(!decoded) return NO;
    try { _engine->configureRegionSetlist(readRegionSetlist(object(decoded))); return YES; } catch(const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)addTrackWithId:(NSString*)identifier name:(NSString*)name role:(NSString*)role error:(NSError**)error {
    try { _engine->addTrack(str(identifier),str(name),{str(role)}); return YES; } catch(const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)resizeRegion:(NSString*)identifier start:(double)start end:(double)end error:(NSError**)error {
    try { _engine->resizeRegion(str(identifier), start, end); return YES; } catch(const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)moveRegion:(NSString*)identifier start:(double)start error:(NSError**)error {
    try { _engine->moveRegion(str(identifier), start); return YES; } catch(const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)setTimecode:(NSString*)track data:(NSData*)data error:(NSError**)error {
    id decoded=[NSJSONSerialization JSONObjectWithData:data options:0 error:error]; if(!decoded) return NO;
    try { _engine->setTimecode(str(track), readTimecode(decoded)); return YES; } catch(const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)setFX:(NSString *)track data:(NSData *)data error:(NSError **)error {
    try { object([NSJSONSerialization JSONObjectWithData:data options:0 error:error]); _engine->setFX(str(track),str([[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding])); return YES; } catch(const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)setClipFX:(NSString *)clip data:(NSData *)data error:(NSError **)error {
    id decoded = [NSJSONSerialization JSONObjectWithData:data options:0 error:error]; if (!decoded) return NO;
    try { _engine->setClipFX(str(clip), readClipFX(decoded)); return YES; } catch(const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)setClipFXBypass:(NSString *)clip bypassed:(BOOL)bypassed error:(NSError **)error {
    try { _engine->setClipFXBypass(str(clip), bypassed); return YES; } catch(const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)setItemsGain:(NSArray<NSString *> *)clips gain:(double)gain error:(NSError **)error {
    try {
        std::set<ID> ids;
        for (NSString *clip in clips) ids.insert(str(clip));
        _engine->setItemsGain(ids, gain);
        return YES;
    } catch (const std::exception& e) { report(error, e); return NO; }
}
- (BOOL)setItemsMuted:(NSArray<NSString *> *)clips muted:(BOOL)muted error:(NSError **)error {
    try {
        std::set<ID> ids;
        for (NSString *clip in clips) ids.insert(str(clip));
        _engine->setItemsMuted(ids, muted);
        return YES;
    } catch (const std::exception& e) { report(error, e); return NO; }
}
- (BOOL)setClipName:(NSString *)clip name:(NSString *)value error:(NSError **)error {
    try { _engine->setClipName(str(clip), str(value)); return YES; } catch(const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)setClipText:(NSString *)clip text:(NSString *)value error:(NSError **)error {
    try { _engine->setClipText(str(clip), readClipText(value)); return YES; } catch(const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)setMIDIInput:(NSString*)track slot:(int)slot error:(NSError**)error {
    try { _engine->setMIDIInput(str(track), slot); return YES; } catch(const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)setMIDIChannel:(NSString*)track channel:(int)channel error:(NSError**)error {
    try { _engine->setMIDIChannel(str(track), channel); return YES; } catch(const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)setRecordingMonitoring:(NSString*)track enabled:(BOOL)enabled error:(NSError**)error {
    try { _engine->setRecordingMonitoring(str(track), enabled); return YES; } catch(const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)setInputMonitoring:(NSString*)track enabled:(BOOL)enabled error:(NSError**)error {
    try { _engine->setInputMonitoring(str(track), enabled); return YES; } catch(const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)setRecordingChannels:(NSString*)track channel:(int)channel error:(NSError**)error {
    try { _engine->setRecordingChannels(str(track), channel); return YES; } catch(const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)setRecording:(NSString*)track first:(int)first count:(int)count format:(NSString*)format error:(NSError**)error {
    try { _engine->setRecording(str(track), first, count, str(format)); return YES; } catch(const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)pasteItems:(NSData*)data song:(NSString*)song moving:(BOOL)moving error:(NSError**)error {
    id decoded=[NSJSONSerialization JSONObjectWithData:data options:0 error:error]; if (!decoded) return NO;
    try {
        std::vector<Track> tracks;
        for (id raw in array(decoded)) tracks.push_back(readTrack(object(raw)));
        _engine->pasteItems(str(song), std::move(tracks), moving); return YES;
    } catch(const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)insertAudioTracks:(NSData*)data song:(NSString*)song error:(NSError**)error {
    try {
        id decoded=[NSJSONSerialization JSONObjectWithData:data options:0 error:error]; if (!decoded) return NO;
        std::vector<Track> tracks;
        for (id raw in array(decoded)) tracks.push_back(readTrack(object(raw)));
        _engine->insertAudioTracks(str(song), std::move(tracks)); return YES;
    } catch(const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)addRecordedClip:(NSData*)data track:(NSString*)track error:(NSError**)error {
    try {
        NSDictionary* d=object([NSJSONSerialization JSONObjectWithData:data options:0 error:error]);
        AudioClip clip; if(d[@"loopStart"] && d[@"loopStart"]!=NSNull.null) clip.loopStart=number(d[@"loopStart"]); if(d[@"loopLength"] && d[@"loopLength"]!=NSNull.null) clip.loopLength=number(d[@"loopLength"]); if(d[@"recordingLane"] && d[@"recordingLane"]!=NSNull.null) clip.recordingLane=(int)number(d[@"recordingLane"]); clip.id=str(d[@"id"]); if(d[@"regionOwnerID"] && d[@"regionOwnerID"]!=NSNull.null) clip.regionOwnerID=str(d[@"regionOwnerID"]); clip.name=str(d[@"name"]); clip.startTime=number(d[@"startTime"]); clip.duration=number(d[@"duration"]); clip.sourceOffset=number(d[@"sourceOffset"]); clip.playbackRate=d[@"playbackRate"] && d[@"playbackRate"]!=NSNull.null ? number(d[@"playbackRate"]) : 1;
        if(d[@"audioFile"] && d[@"audioFile"]!=NSNull.null) {
            NSDictionary* source = object(d[@"audioFile"]);
            clip.audioFile=AudioFile{str(source[@"path"]),{}};
            if(source[@"sha256"] && source[@"sha256"]!=NSNull.null) clip.audioFile->sha256=str(source[@"sha256"]);
        }
        for(id stem in array(d[@"separatedStemTracks"] ?: @[])) clip.separatedStemTracks.push_back(str(stem));
        if(d[@"text"] && d[@"text"]!=NSNull.null) clip.text=readClipText(d[@"text"]);
        if(d[@"midi"] && d[@"midi"]!=NSNull.null) clip.midi=readMIDIItem(d[@"midi"]);
        if(d[@"frozenMIDI"] && d[@"frozenMIDI"]!=NSNull.null) clip.frozenMIDI=clipFXBypass(d[@"frozenMIDI"]); if(d[@"renderedTiming"] && d[@"renderedTiming"]!=NSNull.null) clip.renderedTiming=clipFXBypass(d[@"renderedTiming"]); if(d[@"clickDouble"] && d[@"clickDouble"]!=NSNull.null) clip.clickDouble=clipFXBypass(d[@"clickDouble"]); if(d[@"renderedTempo"] && d[@"renderedTempo"]!=NSNull.null) clip.renderedTempo=clipFXBypass(d[@"renderedTempo"]); if(d[@"tempoBasePlaybackRate"] && d[@"tempoBasePlaybackRate"]!=NSNull.null) clip.tempoBasePlaybackRate=number(d[@"tempoBasePlaybackRate"]); clip.elasticSourceScale=number(d[@"elasticSourceScale"] ?: @1); for(id rawPoint in array(d[@"elasticPoints"] ?: @[])){NSDictionary* point=object(rawPoint);clip.elasticPoints.push_back({number(point[@"position"]),number(point[@"source"]),number(point[@"slopeBefore"] ?: @0),number(point[@"slopeAfter"] ?: @0)});} for(id rawReference in array(d[@"tempoRateReferences"] ?: @[])){NSDictionary* reference=object(rawReference);clip.tempoRateReferences.push_back({str(reference[@"markerID"]),number(reference[@"rate"])});} if(d[@"pitchSemitones"] && d[@"pitchSemitones"]!=NSNull.null) clip.pitchSemitones=number(d[@"pitchSemitones"]);
        if(d[@"gain"] && d[@"gain"]!=NSNull.null) clip.gain=number(d[@"gain"]); if(d[@"fadeControlsEnabled"] && d[@"fadeControlsEnabled"]!=NSNull.null) clip.fadeControlsEnabled=clipFXBypass(d[@"fadeControlsEnabled"]); if(d[@"fadeIn"] && d[@"fadeIn"]!=NSNull.null) clip.fadeIn=number(d[@"fadeIn"]); if(d[@"fadeOut"] && d[@"fadeOut"]!=NSNull.null) clip.fadeOut=number(d[@"fadeOut"]); if(d[@"fadeOutSCurve"] && d[@"fadeOutSCurve"]!=NSNull.null) clip.fadeOutSCurve=number(d[@"fadeOutSCurve"]); if(d[@"fadeOutCurve"] && d[@"fadeOutCurve"]!=NSNull.null) clip.fadeOutCurve=number(d[@"fadeOutCurve"]); if(d[@"fadeInSCurve"] && d[@"fadeInSCurve"]!=NSNull.null) clip.fadeInSCurve=number(d[@"fadeInSCurve"]); if(d[@"fadeInCurve"] && d[@"fadeInCurve"]!=NSNull.null) clip.fadeInCurve=number(d[@"fadeInCurve"]); if(d[@"normalizationGain"] && d[@"normalizationGain"]!=NSNull.null) clip.normalizationGain=number(d[@"normalizationGain"]); if(d[@"channelMode"] && d[@"channelMode"]!=NSNull.null) clip.channelMode=(int)number(d[@"channelMode"]);
        if(d[@"fxBypassed"] && d[@"fxBypassed"]!=NSNull.null) clip.fxBypassed=clipFXBypass(d[@"fxBypassed"]);
        if(d[@"timecode"] && d[@"timecode"]!=NSNull.null) clip.timecode=readTimecode(d[@"timecode"]);
        if(d[@"timecodeStartOffset"] && d[@"timecodeStartOffset"]!=NSNull.null) clip.timecodeStartOffset=number(d[@"timecodeStartOffset"]);
        if(d[@"timecodeEndOffset"] && d[@"timecodeEndOffset"]!=NSNull.null) clip.timecodeEndOffset=number(d[@"timecodeEndOffset"]);
        if(d[@"fx"] && d[@"fx"]!=NSNull.null) clip.fxJSON=readClipFX(d[@"fx"]);
        if(d[@"automation"] && d[@"automation"]!=NSNull.null) clip.automationJSON=str([[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:object(d[@"automation"]) options:0 error:nil] encoding:NSUTF8StringEncoding]);
        clip.muted=[d[@"muted"] respondsToSelector:@selector(boolValue)] && [d[@"muted"] boolValue];
        for(id value in array(d[@"waveform"])) clip.waveform.push_back(number(value));
        for(id channel in array(d[@"waveformChannels"] ?: @[])) { std::vector<double> values; for(id value in array(channel)) values.push_back(number(value)); clip.waveformChannels.push_back(std::move(values)); }
        _engine->addRecordedClip(str(track), std::move(clip)); return YES;
    } catch(const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)replaceAudioClip:(NSData*)data track:(NSString*)track error:(NSError**)error {
    try {
        NSDictionary* d=object([NSJSONSerialization JSONObjectWithData:data options:0 error:error]);
        AudioClip clip; if(d[@"loopStart"] && d[@"loopStart"]!=NSNull.null) clip.loopStart=number(d[@"loopStart"]); if(d[@"loopLength"] && d[@"loopLength"]!=NSNull.null) clip.loopLength=number(d[@"loopLength"]); if(d[@"recordingLane"] && d[@"recordingLane"]!=NSNull.null) clip.recordingLane=(int)number(d[@"recordingLane"]); clip.id=str(d[@"id"]); if(d[@"regionOwnerID"] && d[@"regionOwnerID"]!=NSNull.null) clip.regionOwnerID=str(d[@"regionOwnerID"]); clip.name=str(d[@"name"]); clip.startTime=number(d[@"startTime"]); clip.duration=number(d[@"duration"]); clip.sourceOffset=number(d[@"sourceOffset"]); clip.playbackRate=d[@"playbackRate"] && d[@"playbackRate"]!=NSNull.null ? number(d[@"playbackRate"]) : 1;
        if(d[@"audioFile"] && d[@"audioFile"]!=NSNull.null) {
            NSDictionary* source = object(d[@"audioFile"]);
            clip.audioFile=AudioFile{str(source[@"path"]),{}};
            if(source[@"sha256"] && source[@"sha256"]!=NSNull.null) clip.audioFile->sha256=str(source[@"sha256"]);
        }
        for(id stem in array(d[@"separatedStemTracks"] ?: @[])) clip.separatedStemTracks.push_back(str(stem));
        if(d[@"text"] && d[@"text"]!=NSNull.null) clip.text=readClipText(d[@"text"]);
        if(d[@"midi"] && d[@"midi"]!=NSNull.null) clip.midi=readMIDIItem(d[@"midi"]);
        if(d[@"frozenMIDI"] && d[@"frozenMIDI"]!=NSNull.null) clip.frozenMIDI=clipFXBypass(d[@"frozenMIDI"]); if(d[@"renderedTiming"] && d[@"renderedTiming"]!=NSNull.null) clip.renderedTiming=clipFXBypass(d[@"renderedTiming"]); if(d[@"clickDouble"] && d[@"clickDouble"]!=NSNull.null) clip.clickDouble=clipFXBypass(d[@"clickDouble"]); if(d[@"renderedTempo"] && d[@"renderedTempo"]!=NSNull.null) clip.renderedTempo=clipFXBypass(d[@"renderedTempo"]); if(d[@"tempoBasePlaybackRate"] && d[@"tempoBasePlaybackRate"]!=NSNull.null) clip.tempoBasePlaybackRate=number(d[@"tempoBasePlaybackRate"]); clip.elasticSourceScale=number(d[@"elasticSourceScale"] ?: @1); for(id rawPoint in array(d[@"elasticPoints"] ?: @[])){NSDictionary* point=object(rawPoint);clip.elasticPoints.push_back({number(point[@"position"]),number(point[@"source"]),number(point[@"slopeBefore"] ?: @0),number(point[@"slopeAfter"] ?: @0)});} for(id rawReference in array(d[@"tempoRateReferences"] ?: @[])){NSDictionary* reference=object(rawReference);clip.tempoRateReferences.push_back({str(reference[@"markerID"]),number(reference[@"rate"])});} if(d[@"pitchSemitones"] && d[@"pitchSemitones"]!=NSNull.null) clip.pitchSemitones=number(d[@"pitchSemitones"]);
        if(d[@"gain"] && d[@"gain"]!=NSNull.null) clip.gain=number(d[@"gain"]); if(d[@"fadeControlsEnabled"] && d[@"fadeControlsEnabled"]!=NSNull.null) clip.fadeControlsEnabled=clipFXBypass(d[@"fadeControlsEnabled"]); if(d[@"fadeIn"] && d[@"fadeIn"]!=NSNull.null) clip.fadeIn=number(d[@"fadeIn"]); if(d[@"fadeOut"] && d[@"fadeOut"]!=NSNull.null) clip.fadeOut=number(d[@"fadeOut"]); if(d[@"fadeOutSCurve"] && d[@"fadeOutSCurve"]!=NSNull.null) clip.fadeOutSCurve=number(d[@"fadeOutSCurve"]); if(d[@"fadeOutCurve"] && d[@"fadeOutCurve"]!=NSNull.null) clip.fadeOutCurve=number(d[@"fadeOutCurve"]); if(d[@"fadeInSCurve"] && d[@"fadeInSCurve"]!=NSNull.null) clip.fadeInSCurve=number(d[@"fadeInSCurve"]); if(d[@"fadeInCurve"] && d[@"fadeInCurve"]!=NSNull.null) clip.fadeInCurve=number(d[@"fadeInCurve"]); if(d[@"normalizationGain"] && d[@"normalizationGain"]!=NSNull.null) clip.normalizationGain=number(d[@"normalizationGain"]); if(d[@"channelMode"] && d[@"channelMode"]!=NSNull.null) clip.channelMode=(int)number(d[@"channelMode"]);
        if(d[@"fxBypassed"] && d[@"fxBypassed"]!=NSNull.null) clip.fxBypassed=clipFXBypass(d[@"fxBypassed"]);
        if(d[@"timecode"] && d[@"timecode"]!=NSNull.null) clip.timecode=readTimecode(d[@"timecode"]);
        if(d[@"timecodeStartOffset"] && d[@"timecodeStartOffset"]!=NSNull.null) clip.timecodeStartOffset=number(d[@"timecodeStartOffset"]);
        if(d[@"timecodeEndOffset"] && d[@"timecodeEndOffset"]!=NSNull.null) clip.timecodeEndOffset=number(d[@"timecodeEndOffset"]);
        if(d[@"fx"] && d[@"fx"]!=NSNull.null) clip.fxJSON=readClipFX(d[@"fx"]);
        if(d[@"automation"] && d[@"automation"]!=NSNull.null) clip.automationJSON=str([[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:object(d[@"automation"]) options:0 error:nil] encoding:NSUTF8StringEncoding]);
        clip.muted=[d[@"muted"] respondsToSelector:@selector(boolValue)] && [d[@"muted"] boolValue];
        for(id value in array(d[@"waveform"])) clip.waveform.push_back(number(value));
        for(id channel in array(d[@"waveformChannels"] ?: @[])) { std::vector<double> values; for(id value in array(channel)) values.push_back(number(value)); clip.waveformChannels.push_back(std::move(values)); }
        _engine->addRecordedClip(str(track), std::move(clip), true); return YES;
    } catch(const std::exception& e) { report(error,e); return NO; }
}
- (NSDictionary<NSString*, NSNumber*>*)randomizeTrackColors:(NSString*)song tracks:(NSArray<NSString*>*)tracks error:(NSError**)error {
    try {
        std::set<ID> ids;
        for (NSString* track in tracks) ids.insert(str(track));
        auto colors = _engine->randomTrackColors(str(song), ids);
        NSMutableDictionary* selected = [NSMutableDictionary dictionaryWithCapacity:colors.size()];
        for (const auto& [track, color] : colors) selected[text(track)] = @(*color);
        _engine->exchangeTrackColors(str(song), colors);
        return selected;
    } catch (const std::exception& e) { report(error, e); return nil; }
}
- (BOOL)setTrackMixerComponents:(NSString*)song masks:(NSDictionary<NSString*, NSNumber*>*)masks error:(NSError**)error {
    try {
        std::map<ID, int> values;
        for (NSString* track in masks) values.emplace(str(track), masks[track].intValue);
        _engine->setTrackMixerComponents(str(song), values);
        return YES;
    } catch (const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)setTrackHeights:(NSString*)song scales:(NSDictionary<NSString*, NSNumber*>*)scales error:(NSError**)error {
    try {
        std::map<ID,double> values;
        for (NSString* track in scales) values.emplace(str(track), scales[track].doubleValue);
        _engine->setTrackHeights(str(song), values);
        return YES;
    } catch (const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)setTrackHeight:(NSString *)song track:(NSString *)track scale:(double)scale error:(NSError **)error {
    try { _engine->setTrackHeight(str(song), track ? std::optional<ID>(str(track)) : std::nullopt, scale); return YES; }
    catch (const std::exception& e) { report(error, e); return NO; }
}
- (BOOL)setTimelineLocks:(BOOL)locked options:(int)options error:(NSError**)error {
    try { _engine->setTimelineLocks(locked, options); return YES; }
    catch (const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)editMasterColor:(unsigned int)color error:(NSError**)error {
    try { _engine->editMasterColor(color); return YES; } catch(const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)editTrack:(NSString*)identifier name:(NSString*)name color:(unsigned int)color error:(NSError**)error {
    try { _engine->editTrack(str(identifier), str(name), color); return YES; } catch(const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)renameTrack:(NSString*)identifier name:(NSString*)name error:(NSError**)error {
    try { _engine->editTrack(str(identifier), str(name), std::nullopt); return YES; } catch(const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)soloTrackExclusively:(NSString*)identifier error:(NSError**)error {
    try { _engine->soloTrackExclusively(str(identifier)); return YES; } catch (const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)muteTrackExclusively:(NSString*)identifier error:(NSError**)error {
    try { _engine->setTrackSwitchExclusively(str(identifier), jaras::CommandKind::mute); return YES; } catch (const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)setRegionInit:(NSString*)identifier count:(int)count bars:(BOOL)bars error:(NSError**)error {
    try { _engine->setRegionInit(str(identifier), count, bars); return YES; } catch(const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)setRegionPitch:(NSString*)identifier semitones:(int)semitones tracks:(NSArray<NSString*>*)tracks groups:(NSArray<NSString*>*)groups error:(NSError**)error {
    try { std::vector<ID> t, g; for (NSString* id in tracks) t.push_back(str(id)); for (NSString* id in groups) g.push_back(str(id)); _engine->setRegionPitch(str(identifier), semitones, std::move(t), std::move(g)); return YES; } catch(const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)editRegion:(NSString*)identifier name:(NSString*)name color:(unsigned int)color uppercaseName:(BOOL)uppercaseName error:(NSError**)error {
    try { _engine->editRegion(str(identifier), str(name), color, uppercaseName); return YES; } catch(const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)setTimelineNames:(NSString*)song regions:(NSDictionary<NSString*,NSString*>*)regions markers:(NSDictionary<NSString*,NSString*>*)markers error:(NSError**)error {
    try {
        std::map<jaras::ID,std::string> partNames, markerNames;
        for (NSString *key in regions) partNames.emplace(str(key), str(regions[key]));
        for (NSString *key in markers) markerNames.emplace(str(key), str(markers[key]));
        _engine->exchangeTimelineNames(str(song), partNames, markerNames);
        return YES;
    } catch (const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)moveClip:(NSString*)clipId start:(double)start track:(NSString*)trackId error:(NSError**)error {
    try { _engine->moveClip(str(clipId), start, str(trackId)); return YES; } catch(const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)deleteManualMarker:(NSString*)identifier error:(NSError**)error {
    try { _engine->deleteManualMarker(str(identifier)); return YES; } catch(const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)setProjectTiming:(double)bpm beats:(int)beats unit:(int)unit settings:(NSData*)settings error:(NSError**)error {
    try {
        id value = [NSJSONSerialization JSONObjectWithData:settings options:0 error:nil];
        _engine->setProjectTiming(bpm, beats, unit, readTimeSettings(object(value))); return YES;
    } catch (const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)setTempoMarkers:(NSData*)data error:(NSError**)error {
    return [self setTempoMarkers:data removing:@[] error:error];
}
- (BOOL)retimeTempoMarkers:(NSData*)data error:(NSError**)error {
    return [self setTempoMarkers:data removing:@[] retime:YES error:error];
}
- (BOOL)setTempoMarkers:(NSData*)data removing:(NSArray<NSString*>*)identifiers error:(NSError**)error {
    return [self setTempoMarkers:data removing:identifiers retime:NO error:error];
}
- (BOOL)setTempoMarkers:(NSData*)data removing:(NSArray<NSString*>*)identifiers retime:(BOOL)retime error:(NSError**)error {
    try {
        id decoded = [NSJSONSerialization JSONObjectWithData:data options:0 error:error]; if (!decoded) return NO;
        std::vector<TimelineMarker> markers;
        for (id raw in array(decoded)) {
            NSDictionary* d = object(raw);
            TimelineMarker marker{str(d[@"id"]), "TEMPO", number(d[@"position"]), 0x999999};
            marker.tempoBPM = number(d[@"tempoBPM"]); marker.tempoBeats = (int)number(d[@"tempoBeats"]); marker.tempoUnit = (int)number(d[@"tempoUnit"]);
            marker.tempoTimebase = d[@"tempoTimebase"] ? str(d[@"tempoTimebase"]) : "global";
            if (d[@"tempoReferenceBPM"] && d[@"tempoReferenceBPM"] != NSNull.null) marker.tempoReferenceBPM = number(d[@"tempoReferenceBPM"]); if(d[@"tempoPlaybackRate"] && d[@"tempoPlaybackRate"]!=NSNull.null) marker.tempoPlaybackRate=number(d[@"tempoPlaybackRate"]);
            if ([d[@"regionTempoAnchor"] isKindOfClass:NSNumber.class]) marker.regionTempoAnchor = [d[@"regionTempoAnchor"] boolValue];
            if ([d[@"tempoCurve"] isKindOfClass:NSString.class]) marker.tempoCurve = str(d[@"tempoCurve"]);
            markers.push_back(std::move(marker));
        }
        std::vector<ID> removing;
        for (NSString* identifier in identifiers) removing.push_back(str(identifier));
        _engine->setMarkers(markers, removing, retime); return YES;
    } catch(const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)setTempoMarker:(NSString*)identifier position:(double)position bpm:(double)bpm beats:(int)beats unit:(int)unit timebase:(NSString*)timebase error:(NSError**)error {
    try { _engine->setMarker(str(identifier), "TEMPO", position, 0x999999, bpm, beats, unit, str(timebase)); return YES; } catch(const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)setTempoMarker:(NSString*)identifier position:(double)position bpm:(double)bpm beats:(int)beats unit:(int)unit timebase:(NSString*)timebase curve:(NSString*)curve error:(NSError**)error {
    try { _engine->setMarker(str(identifier), "TEMPO", position, 0x999999, bpm, beats, unit, str(timebase), {}, {}, str(curve)); return YES; }
    catch (const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)setSectionMarker:(NSString*)identifier name:(NSString*)name position:(double)position color:(unsigned int)color loop:(BOOL)loop error:(NSError**)error {
    try { _engine->setMarker(str(identifier),str(name),position,color,{},{},{},{},true,static_cast<bool>(loop)); return YES; } catch(const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)setMarker:(NSString*)identifier name:(NSString*)name position:(double)position color:(unsigned int)color error:(NSError**)error {
    try { _engine->setMarker(str(identifier),str(name),position,color,{},{},{},{},false,false); return YES; } catch(const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)regionsFromClips:(NSArray<NSString*>*)clips identifiers:(NSArray<NSString*>*)identifiers error:(NSError**)error {
    try {
        if (clips.count != identifiers.count) throw std::invalid_argument("Invalid region batch");
        std::vector<std::pair<ID,ID>> items;
        for (NSUInteger i=0; i<clips.count; ++i) items.emplace_back(str(clips[i]),str(identifiers[i]));
        _engine->regionsFromClips(items); return YES;
    } catch(const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)regionFromClip:(NSString*)clipId identifier:(NSString*)identifier error:(NSError**)error {
    try { _engine->regionFromClip(str(clipId), str(identifier)); return YES; } catch(const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)setTrackRouting:(NSData *)data error:(NSError **)error {
    id decoded=[NSJSONSerialization JSONObjectWithData:data options:0 error:error];if(!decoded)return NO;
    try {std::vector<std::pair<ID,TrackRouting>> routes;NSDictionary *d=object(decoded);for(NSString *key in d)routes.push_back({str(key),readRouting(d[key])});_engine->setTrackRouting(routes);return YES;}catch(const std::exception& e){report(error,e);return NO;}
}
- (BOOL)setOutputPatches:(NSString*)track data:(NSData*)data error:(NSError**)error {
    id decoded=[NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingFragmentsAllowed error:error]; if (!decoded) return NO;
    try { _engine->setOutputPatches(str(track), readPatches(decoded)); return YES; } catch(const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)setOutputPatch:(NSString*)track first:(int)first count:(int)count slot:(int)slot error:(NSError**)error {
    try { _engine->setOutputPatch(str(track), first, count, slot); return YES; } catch(const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)groupTracks:(NSArray<NSString*>*)identifiers error:(NSError**)error {
    try { std::vector<ID> ids; for (NSString* identifier in identifiers) ids.push_back(str(identifier)); _engine->groupTracks(ids); return YES; }
    catch(const std::exception& e) { report(error,e); return NO; }
}
- (BOOL)reorderTrack:(NSString*)track before:(NSString*)before error:(NSError**)error {
    try { _engine->reorderTrack(str(track), str(before)); return YES; } catch(const std::exception& e) { report(error,e); return NO; }
}
- (void)advance:(double)elapsed { _engine->advance(elapsed); }
- (void)finishCurrentSong:(BOOL)enabled { _engine->finishCurrentSong(enabled); }
- (NSString*)classifyFilename:(NSString*)filename { return text(_taxonomy.classify(str(filename)).id); }
@end

#include <array>
#include <atomic>
@implementation JarasMeterBank {
    std::array<std::atomic<float>, 2> _peaks;
}
- (instancetype)init { if ((self = [super init])) for(auto& peak : _peaks) peak.store(0); return self; }
- (void)recordPeak:(float)value slot:(NSUInteger)slot {
    if(slot >= _peaks.size()) return;
    float old = _peaks[slot].load(std::memory_order_relaxed);
    while(value > old && !_peaks[slot].compare_exchange_weak(old, value, std::memory_order_relaxed)) {}
}
- (float)takePeak:(NSUInteger)slot { return slot < _peaks.size() ? _peaks[slot].exchange(0, std::memory_order_relaxed) : 0; }
@end

// Clefs come from the system's music symbols font; the rest of the score is
// drawn by the shared engine.
static bool jarasSheetGlyph(char32_t codepoint, std::vector<catlive::notation::PathOp> &ops) {
    using catlive::notation::PathOp;
    NSString *text = [[NSString alloc] initWithBytes:&codepoint length:4 encoding:NSUTF32LittleEndianStringEncoding];
    if (!text.length) return false;
    CTFontRef base = CTFontCreateWithName(CFSTR("Apple Symbols"), 100, nullptr);
    CTFontRef font = CTFontCreateForString(base, (__bridge CFStringRef)text, CFRangeMake(0, text.length));
    UniChar units[2] = {}; [text getCharacters:units range:NSMakeRange(0, MIN(text.length, (NSUInteger)2))];
    CGGlyph glyphs[2] = {};
    CGPathRef path = CTFontGetGlyphsForCharacters(font, units, glyphs, MIN(text.length, (NSUInteger)2)) && glyphs[0]
        ? CTFontCreatePathForGlyph(font, glyphs[0], nullptr) : nullptr;
    if (path) {
        __block CGPoint current = CGPointZero, start = CGPointZero;
        CGPathApplyWithBlock(path, ^(const CGPathElement *element) {
            PathOp op; const CGPoint *p = element->points;
            switch (element->type) {
            case kCGPathElementMoveToPoint: op.kind = PathOp::move; op.x1 = p[0].x; op.y1 = p[0].y; current = start = p[0]; break;
            case kCGPathElementAddLineToPoint: op.kind = PathOp::line; op.x1 = p[0].x; op.y1 = p[0].y; current = p[0]; break;
            case kCGPathElementAddQuadCurveToPoint:
                op.kind = PathOp::curve;
                op.x1 = current.x + 2.0 / 3 * (p[0].x - current.x); op.y1 = current.y + 2.0 / 3 * (p[0].y - current.y);
                op.x2 = p[1].x + 2.0 / 3 * (p[0].x - p[1].x); op.y2 = p[1].y + 2.0 / 3 * (p[0].y - p[1].y);
                op.x3 = p[1].x; op.y3 = p[1].y; current = p[1]; break;
            case kCGPathElementAddCurveToPoint:
                op.kind = PathOp::curve; op.x1 = p[0].x; op.y1 = p[0].y; op.x2 = p[1].x; op.y2 = p[1].y; op.x3 = p[2].x; op.y3 = p[2].y;
                current = p[2]; break;
            case kCGPathElementCloseSubpath: op.kind = PathOp::close; current = start; break;
            }
            ops.push_back(op);
        });
        CGPathRelease(path);
    }
    CFRelease(font); CFRelease(base);
    return !ops.empty();
}
@implementation JarasSheetMusic
+ (NSData *)pdfWithNotes:(NSArray<NSDictionary<NSString *, NSNumber *> *> *)notes title:(NSString *)title
                   tempo:(double)tempo numerator:(int)numerator denominator:(int)denominator {
    std::vector<catlive::notation::Note> values; values.reserve(notes.count);
    for (NSDictionary<NSString *, NSNumber *> *note in notes)
        values.push_back({note[@"start"].doubleValue, note[@"length"].doubleValue, note[@"pitch"].intValue});
    catlive::notation::Options options;
    options.title = title.UTF8String ?: "";
    options.tempo = tempo; options.numerator = numerator; options.denominator = denominator;
    try {
        const auto pdf = catlive::notation::sheetMusicPDF(std::move(values), options, jarasSheetGlyph);
        return pdf.empty() ? nil : [NSData dataWithBytes:pdf.data() length:pdf.size()];
    } catch (...) { return nil; }
}
@end
