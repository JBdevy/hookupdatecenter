#pragma once
#include "AudioExport.h"
#include "MIDIPlayback.h"
#include "TrackTree.h"
#include "../../Core/Tracks/GridItemNames.hpp"
namespace catlive::itemRender {
struct Replacement { ID track; std::set<ID> originals; jaras::AudioClip clip; File generated; };
inline void retainAutomation(jaras::Track &track, bool effects) {
    if (!track.automationJSON) return;
    auto automation = JSON::parse(text(*track.automationJSON));
    Array<var> retained;
    for (const auto &envelope : list(get(automation, "envelopes"))) {
        const auto kind = str(get(envelope, "target"), "kind");
        if ((kind == "nativeFX" || kind == "externalFX") == effects) retained.add(envelope);
    }
    put(automation, "envelopes", retained);
    track.automationJSON = utf8(JSON::toString(automation, true, 17));
}

inline Replacement freeze(const jaras::Project &project, const jaras::Song &song, const jaras::Track &track,
                          const File &directory, std::atomic<bool> &cancel, const std::function<void(double)> &progress) {
    if (track.clips.empty()) throw std::runtime_error("A pista não tem itens para congelar.");
    auto start = track.clips.front().startTime, end = start;
    for (const auto &clip : track.clips) {
        start = std::min(start, clip.startTime);
        end = std::max(end, clip.startTime + clip.duration);
    }
    auto stem = track;
    stem.volume = 1; stem.pan = 0; stem.mute = false; stem.solo = false; stem.phaseInverted = false;
    stem.parentTrackID.reset(); stem.stereoLinkPartner.reset(); stem.routing.reset();
    stem.patch = jaras::OutputPatch{0, 2}; stem.secondaryPatch.reset(); stem.outputs.reset();
    retainAutomation(stem, true);
    auto source = song;
    source.tracks = {std::move(stem)};
    auto id = uuid();
    auto name = "Freeze-" + text(id) + ".wav";
    ExportRequest request;
    request.directory = directory.getChildFile("Stems");
    if (request.directory.createDirectory().failed()) throw std::runtime_error("Não foi possível criar a pasta Stems.");
    request.encodings[0].channels = 2;
    request.encodings[0].bits = 32;
    request.encodings[0].floatingPoint = true;
    request.jobs.push_back({name, start, end, track.id, {}});
    auto output = request.directory.getChildFile(name);
    try {
        auto neutral = project;
        neutral.masterFXJSON.reset(); neutral.masterAutomationJSON.reset();
        neutral.masterVolume = 1; neutral.masterPan = 0; neutral.masterMute = false; neutral.masterSolo = false; neutral.masterMono = false;
        audioExport::render(neutral, source, directory, request, cancel, progress);
        if (cancel.load()) throw std::runtime_error("Operação cancelada.");
        Replacement result;
        result.track = track.id; result.generated = output;
        result.clip.id = id; result.clip.name = track.name;
        result.clip.startTime = start; result.clip.duration = end - start;
        result.clip.audioFile = jaras::AudioFile{utf8("Stems/" + name), {}};
        result.clip.renderedTiming = true; result.clip.renderedTempo = true;
        return result;
    } catch (...) {
        output.deleteFile();
        throw;
    }
}

inline Replacement freezeItem(const jaras::Project &project, const jaras::Song &song, const jaras::Track &track,
                              const jaras::AudioClip &clip, const File &directory, std::atomic<bool> &cancel,
                              const std::function<void(double)> &progress) {
    auto source = track;
    source.clips = {clip};
    source.clips.front().muted = false;
    return freeze(project, song, source, directory, cancel, progress);
}

inline bool eligible(const jaras::Track &track, const jaras::AudioClip &clip) {
    return track.supportsMixerComponents() && !track.freezeSourceJSON && clip.duration > 0 && !clip.text
        && !projectionMedia(clip) && (clip.midi || audioExport::canExportItem(track, clip));
}
inline String freezeItemTitle(const jaras::Song &song, const ID &id) {
    for (const auto &track : song.tracks) if (!track.freezeSourceJSON)
        for (const auto &link : track.frozenItems)
            if (link.originalID == id || link.renderID == id) return "Unfreeze Item";
    for (const auto &track : song.tracks) for (const auto &clip : track.clips)
        if (clip.id == id && eligible(track, clip)) return "Freeze Item";
    return {};
}

inline void installFrozenItems(jaras::Song &song, const std::vector<Replacement> &results) {
    jaras::GridItemNames names(song.tracks);
    std::map<ID, std::vector<const Replacement *>> groups;
    for (const auto &result : results) groups[result.track].push_back(&result);
    for (size_t i = song.tracks.size(); i-- > 0;) {
        auto &source = song.tracks[i];
        const auto group = groups.find(source.id);
        if (group == groups.end()) continue;
        jaras::Track proxy;
        proxy.id = uuid(); proxy.name = source.name + " (Freeze)";
        proxy.volume = source.volume; proxy.pan = source.pan; proxy.mute = source.mute; proxy.solo = source.solo;
        proxy.phaseInverted = source.phaseInverted; proxy.parentTrackID = source.parentTrackID;
        proxy.output = source.output; proxy.patch = source.patch; proxy.secondaryPatch = source.secondaryPatch;
        proxy.outputs = source.outputs; proxy.color = source.color; proxy.heightScale = source.heightScale;
        proxy.stackedStems = source.stackedStems; proxy.instrumentIcon = source.instrumentIcon;
        proxy.automationJSON = source.automationJSON;
        retainAutomation(proxy, false);
        if (proxy.automationJSON) {
            auto mix = JSON::parse(text(*proxy.automationJSON));
            for (auto envelope : list(get(mix, "envelopes"))) {
                put(envelope, "id", text(uuid()));
                for (auto point : list(get(envelope, "points"))) put(point, "id", text(uuid()));
            }
            proxy.automationJSON = utf8(JSON::toString(mix, true, 17));
        }
        auto sends = source.routing.value_or(jaras::TrackRouting{});
        sends.receives.clear(); sends.mainReceiveSlot.reset();
        for (auto &target : song.tracks) {
            const bool sendsToTarget = std::find(sends.transmitters.begin(), sends.transmitters.end(), target.id) != sends.transmitters.end();
            const bool receivesSource = target.routing && std::find(target.routing->receives.begin(), target.routing->receives.end(), source.id) != target.routing->receives.end();
            if (!sendsToTarget && !receivesSource) continue;
            if (!sendsToTarget) sends.transmitters.push_back(target.id);
            if (!target.routing) target.routing.emplace();
            auto &receives = target.routing->receives;
            size_t slot = 0;
            while (slot < receives.size() && (receives[slot] || target.routing->mainReceiveSlot == int(slot))) ++slot;
            if (slot == receives.size()) receives.emplace_back(proxy.id); else receives[slot] = proxy.id;
        }
        if (std::any_of(sends.transmitters.begin(), sends.transmitters.end(), [](const auto &id){ return id.has_value(); }))
            proxy.routing = std::move(sends);
        for (const auto *result : group->second) {
            const auto clip = std::find_if(source.clips.begin(), source.clips.end(), [&](const auto &c){ return result->originals.count(c.id); });
            if (clip == source.clips.end()) throw std::runtime_error("O item mudou durante o congelamento.");
            auto printed = result->clip;
            printed.name = clip->name + " (Freeze)"; names.assign(printed.name);
            printed.recordingLane = clip->recordingLane; printed.regionOwnerID = clip->regionOwnerID; printed.muted = clip->muted;
            proxy.frozenItems.push_back({clip->id, printed.id, clip->muted});
            clip->muted = true;
            proxy.clips.push_back(std::move(printed));
        }
        const auto insert = trackTree::end(song, i);
        song.tracks.insert(song.tracks.begin() + insert, std::move(proxy));
    }
}

inline void unfreezeItems(jaras::Song &song, const std::set<ID> &ids) {
    std::map<ID, bool> restore;
    std::set<ID> rendered, empty, parents;
    for (const auto &track : song.tracks) {
        if (track.parentTrackID) parents.insert(*track.parentTrackID);
        if (track.freezeSourceJSON) continue;
        for (const auto &link : track.frozenItems) if (ids.count(link.originalID) || ids.count(link.renderID)) {
            restore.emplace(link.originalID, link.wasMuted);
            rendered.insert(link.renderID);
        }
    }
    if (rendered.empty()) throw std::runtime_error("O item original não está disponível.");
    for (auto &track : song.tracks) {
        auto &clips = track.clips;
        clips.erase(std::remove_if(clips.begin(), clips.end(), [&](const auto &c){ return rendered.count(c.id); }), clips.end());
        for (auto &clip : clips) if (const auto it = restore.find(clip.id); it != restore.end()) {
            clip.muted = it->second;
            restore.erase(it);
        }
        auto &links = track.frozenItems;
        const auto oldSize = links.size();
        links.erase(std::remove_if(links.begin(), links.end(), [&](const auto &link){ return rendered.count(link.renderID); }), links.end());
        if (links.size() != oldSize && links.empty() && clips.empty() && !parents.count(track.id)) empty.insert(track.id);
    }
    if (!restore.empty()) throw std::runtime_error("O item original não está disponível.");
    for (const auto &id : empty) trackTree::remove(song, id);
}

inline std::vector<Replacement> render(const jaras::Project &project,const jaras::Song &song,
    const File &directory,const std::set<ID> &ids,bool glue,int midiChannels,
    std::atomic<bool> &cancel,const std::function<void(double)> &progress) {
    std::vector<Replacement> replacements; std::vector<File> created;
    try {
        for(const auto &track:song.tracks) {
            std::vector<jaras::AudioClip> selected;
            for(const auto &clip:track.clips)if(ids.count(clip.id))selected.push_back(clip);
            if(selected.empty())continue;
            if(!jaras::fixedTrackName(track.role).empty() && track.role.id!="video")continue;
            std::sort(selected.begin(),selected.end(),[](const auto &a,const auto &b){return a.startTime<b.startTime;});
            std::vector<std::vector<jaras::AudioClip>> groups;
            if(glue)groups.push_back(selected);else for(const auto &clip:selected)groups.push_back({clip});
            for(auto clips:groups) {
                if(cancel.load())throw std::runtime_error("Operação cancelada.");
                const bool allMIDI=std::all_of(clips.begin(),clips.end(),[](const auto &c){return c.midi.has_value();});
                const bool anyMIDI=std::any_of(clips.begin(),clips.end(),[](const auto &c){return c.midi.has_value();});
                const bool allMuted=std::all_of(clips.begin(),clips.end(),[](const auto &c){return c.muted;});
                const double start=clips.front().startTime,end=std::max_element(clips.begin(),clips.end(),[](const auto &a,const auto &b){return a.startTime+a.duration<b.startTime+b.duration;})->startTime +
                    std::max_element(clips.begin(),clips.end(),[](const auto &a,const auto &b){return a.startTime+a.duration<b.startTime+b.duration;})->duration;
                Replacement replacement;replacement.track=track.id;for(const auto &c:clips)replacement.originals.insert(c.id);
                auto result=clips.front();if(glue)result.id=uuid();
                if(glue && allMIDI) {
                    if(clips.size()>1) {
                        for(const auto &c:clips)if(c.fxJSON || c.automationJSON || c.pan.value_or(0)!=0 || c.phaseInverted.value_or(false) || c.normalizationGain.value_or(1)!=1 || c.channelMode.value_or(0)!=0 || c.fadeIn.value_or(0)!=0 || c.fadeOut.value_or(0)!=0 || c.pitchSemitones.value_or(0)!=0)
                            throw std::runtime_error("Estes itens MIDI possuem processamento individual. Converta-os em áudio antes de unificar para preservar o som.");
                        result={};result.id=uuid();result.name=clips.front().name;result.startTime=start;result.duration=end-start;result.muted=allMuted;result.recordingLane=clips.front().recordingLane;result.midi.emplace();
                        result.midi->sourceBPM=120;result.midi->division=clips.front().midi->division;result.midi->mode=clips.front().midi->mode;result.midi->swing=clips.front().midi->swing;
                        ClipTempo target(result,&song);auto sourceTrack=track;sourceTrack.clips=clips;if(allMuted)for(auto &c:sourceTrack.clips)c.muted=false;
                        auto neutral=song;for(auto &part:neutral.parts)part.pitchSemitones=0;
                        for(const auto &n:playbackNotes(sourceTrack,&neutral)){const auto begin=target.sourceAt(n.start)*2,finish=target.sourceAt(n.end)*2;if(finish>begin)result.midi->notes.push_back({uuid(),begin,finish-begin,n.pitch,n.velocity,n.channel});}
                    }
                } else {
                    auto source=song;auto sourceTrack=track;sourceTrack.role.id="other";sourceTrack.clips=clips;
                    const bool printTrackFX=anyMIDI || (glue && std::any_of(clips.begin(),clips.end(),[](const auto &c){return c.frozenMIDI.value_or(false);}) && !std::all_of(clips.begin(),clips.end(),[](const auto &c){return c.frozenMIDI.value_or(false);}));
                    if(!printTrackFX)sourceTrack.fxJSON.reset();
                    sourceTrack.automationJSON.reset();sourceTrack.parentTrackID.reset();sourceTrack.routing.reset();sourceTrack.stereoLinkPartner.reset();sourceTrack.volume=1;sourceTrack.pan=0;sourceTrack.mute=false;sourceTrack.solo=false;sourceTrack.phaseInverted=false;
                    sourceTrack.patch=jaras::OutputPatch{0,2};sourceTrack.outputs.reset();sourceTrack.secondaryPatch.reset();
                    if(!glue || allMuted)for(auto &c:sourceTrack.clips)c.muted=false;
                    source.tracks={sourceTrack};if(!glue && !anyMIDI)for(auto &part:source.parts)part.pitchSemitones=0;
                    auto folder=directory.getChildFile("Stems");if(folder.createDirectory().failed())throw std::runtime_error("Não foi possível criar a pasta Stems.");
                    auto stem=File::createLegalFileName(File(text(clips.front().name)).getFileNameWithoutExtension()).substring(0,80);if(stem.isEmpty())stem="Item";
                    auto destination=folder.getNonexistentChildFile(stem,".wav");
                    if(glue) {
                        int latest=0;
                        for(;;) {
                            const int dash=stem.lastIndexOfChar('-');if(dash<0)break;
                            const auto number=stem.substring(dash+1).trim();
                            if(number.length()!=3 || !number.containsOnly("0123456789"))break;
                            latest=std::max(latest,number.getIntValue());stem=stem.substring(0,dash).trimEnd();
                        }
                        const auto family=stem+"-";
                        for(const auto& file:folder.findChildFiles(File::findFiles,true,"*.wav")) {
                            const auto name=file.getFileNameWithoutExtension();
                            if(!name.startsWithIgnoreCase(family))continue;
                            const auto number=name.substring(family.length());
                            if(number.length()>=3 && number.containsOnly("0123456789"))latest=std::max(latest,number.getIntValue());
                        }
                        do {destination=folder.getChildFile(stem+"-"+String(++latest).paddedLeft('0',3)+".wav");}while(destination.exists());
                    }
                    ExportRequest request;request.directory=folder;request.encodings[0].channels=midiChannels==1?1:2;
                    request.jobs.push_back({destination.getFileName(),start,end,track.id,{}});
                    auto neutralProject=project;neutralProject.masterFXJSON.reset();neutralProject.masterAutomationJSON.reset();neutralProject.masterVolume=1;neutralProject.masterPan=0;neutralProject.masterMute=false;neutralProject.masterSolo=false;neutralProject.masterMono=false;
                    audioExport::render(neutralProject,source,directory,request,cancel,progress);created.push_back(destination);
                    result={};result.id=glue?uuid():clips.front().id;result.name=utf8(destination.getFileNameWithoutExtension());result.startTime=start;result.duration=end-start;result.audioFile=jaras::AudioFile{utf8("Stems/"+destination.getFileName()),{}};result.muted=allMuted;result.recordingLane=clips.front().recordingLane;result.regionOwnerID=clips.front().regionOwnerID;result.renderedTiming=glue || anyMIDI;result.renderedTempo=true;
                    if(printTrackFX || std::all_of(clips.begin(),clips.end(),[](const auto &c){return c.frozenMIDI.value_or(false);}))result.frozenMIDI=true;
                    replacement.generated=destination;
                }
                replacement.clip=std::move(result);replacements.push_back(std::move(replacement));
            }
        }
        if(replacements.empty())throw std::runtime_error("Selecione itens de áudio ou MIDI.");
        if(cancel.load())throw std::runtime_error("Operação cancelada.");
        return replacements;
    }catch(...){for(const auto &file:created)file.deleteFile();throw;}
}
}
