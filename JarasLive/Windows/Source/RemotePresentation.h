#pragma once
#include "RemoteProtocol.h"
#include "Session.h"
#include "StageState.h"
#include "StageContent.h"
#include "PlaylistOccurrences.h"
#include "RegionEditing.h"
#include "TempoEditing.h"
#include "RegionPitch.h"
#include "PartsPresentation.h"
#include "ClipTempo.h"
#include "WaveformCache.h"
#include "ProjectCodec.h"
namespace catlive::remote {
class Presentation final {
  public:
    Presentation(Session &value, StageState &stageValue) : session(value), stage(stageValue) {}
    std::function<void()> save;
    std::function<void(bool)> fadeout;
    ID fadeoutCommand;
    static std::optional<int> desktopBatteryPercent() {
        #if JUCE_WINDOWS
        static double sampledAt = -60000.;
        static std::optional<int> percent;
        const double now = Time::getMillisecondCounterHiRes();
        if (now - sampledAt >= 60000.) {
            sampledAt = now;
            SYSTEM_POWER_STATUS status{};
            percent.reset();
            if (::GetSystemPowerStatus(&status) && status.BatteryFlag != 255 &&
                (status.BatteryFlag & 128) == 0 && status.BatteryLifePercent <= 100)
                percent = int(status.BatteryLifePercent);
        }
        return percent;
        #else
        return {};
        #endif
    }
    int patchOutputChannels() const {
        auto* device = session.audio.devices.getCurrentAudioDevice();
        return device ? std::min(1024, device->getOutputChannelNames().size()) : 0;
    }
    static std::vector<jaras::OutputPatch> masterOutputRoutes(const jaras::Project &project) {
        if (project.masterOutputs) return *project.masterOutputs;
        std::vector<jaras::OutputPatch> routes{project.masterPatch.value_or(jaras::OutputPatch{1, 2})};
        if (project.masterSecondaryPatch) routes.push_back(*project.masterSecondaryPatch);
        return routes;
    }
    static var outputRoutes(const std::vector<jaras::OutputPatch> &routes) {
        Array<var> result;
        for (const auto &route : routes) {
            auto value = object();
            put(value, "firstChannel", route.firstChannel);
            put(value, "channelCount", route.channelCount);
            if (route.sourceChannel != jaras::OutputPatch::stereo) put(value, "sourceChannel", route.sourceChannel);
            result.add(value);
        }
        return result;
    }
    std::function<var()> prepareWaveformPage(const var &request) {
        const auto revision = str(request, "revision");
        const auto offsetField = get(request, "offset");
        const auto *song = session.song();
        if (revision.isEmpty() || revision.compareIgnoreCase(waveformRevision) != 0 || !song ||
            session.revision != waveformSessionRevision || song->id != waveformSong ||
            (!offsetField.isInt() && !offsetField.isInt64())) return {};
        constexpr int pageSize = 32, maximumItems = 65536;
        const auto offset = (int64)offsetField;
        if (offset < 0 || offset >= maximumItems || offset % pageSize != 0) return {};
        struct Item { jaras::AudioClip clip; std::string path; };
        std::vector<Item> items;
        size_t count = 0;
        for (const auto &track : song->tracks) {
            if (!jaras::fixedTrackName(track.role).empty()) continue;
            const size_t beginning = (size_t)offset > count ? (size_t)offset - count : 0;
            const size_t limit = (size_t)offset + pageSize;
            const size_t end = count < limit ? std::min(track.clips.size(), limit - count) : 0;
            for (size_t i = beginning; i < end; ++i) {
                const auto &clip = track.clips[i];
                if (clip.duration <= 0 || !std::isfinite(clip.duration) || clip.midi || clip.text) continue;
                const auto &audio = clip.audioFile ? clip.audioFile : track.audioFile;
                if (audio || !clip.waveform.empty()) items.push_back({clip, audio ? audio->path : std::string()});
            }
            count += track.clips.size();
        }
        jaras::Song timing;
        timing.id = song->id; timing.bpm = song->bpm; timing.duration = song->duration;
        timing.parts = song->parts; timing.markers = song->markers; timing.timeSettings = song->timeSettings;
        timing.beatsPerBar = song->beatsPerBar; timing.beatUnit = song->beatUnit;
        timing.regionOwnershipInitialized = song->regionOwnershipInitialized;
        timing.regionOwnershipVersion = song->regionOwnershipVersion;
        return [items = std::move(items), timing = std::move(timing), directory = session.mediaDirectory, revision, offset,
                finished = count <= (size_t)offset + pageSize] {
            constexpr int bins = 256;
            Array<var> entries;
            std::map<std::string, std::shared_ptr<const WaveformCache::Data>> sources;
            for (const auto &item : items) {
                const auto &clip = item.clip;
                auto insertion = sources.try_emplace(item.path);
                auto &source = insertion.first->second;
                if (!item.path.empty() && insertion.second) {
                    const auto file = ProjectCodec::resolveMedia(directory, item.path);
                    source = WaveformCache::cachedMetadata(file);
                    if (!source && file.existsAsFile()) {
                        WaveformCache::preload(file);
                        source = WaveformCache::cachedMetadata(file);
                    }
                }
                if (!source && clip.waveform.empty()) continue;
                std::array<uint8_t, bins> peaks{};
                if (source) {
                    const auto peak = [&](double start, double end) {
                        float amplitude = 0;
                        for (int channel = 0; channel < source->storedChannels; ++channel) {
                            const auto range = source->range(channel, start, end);
                            amplitude = std::max({amplitude, std::abs(range.first), std::abs(range.second)});
                        }
                        return amplitude;
                    };
                    for (const auto &span : ClipTempo(clip, &timing).spans) {
                        const double seconds = clip.duration / bins;
                        const int first = (int)jlimit(0., (double)bins, std::floor((span.start - clip.startTime) / seconds));
                        const int last = (int)jlimit(0., (double)bins, std::ceil((span.end - clip.startTime) / seconds));
                        for (int i = first; i < last; ++i) {
                            const double start = std::max(span.start, clip.startTime + i * seconds);
                            const double end = std::min(span.end, clip.startTime + (i + 1) * seconds);
                            const double length = (end - start) * span.rate;
                            if (length <= 0 || !std::isfinite(length)) continue;
                            const double position = span.source + (start - span.start) * span.rate;
                            float amplitude;
                            if (const auto loop = clip.loopLength.value_or(0.); loop > 0) {
                                const auto origin = clip.loopStart.value_or(0.);
                                const auto remainder = std::fmod(position - origin, loop);
                                const auto phase = remainder < 0 ? remainder + loop : remainder;
                                const auto tail = std::min(length, loop - phase);
                                amplitude = length >= loop ? peak(origin, origin + loop) :
                                    std::max(peak(origin + phase, origin + phase + tail), peak(origin, origin + length - tail));
                            } else amplitude = peak(position, position + length);
                            peaks[(size_t)i] = std::max(peaks[(size_t)i], (uint8_t)std::lround(jlimit(0.f, 1.f, amplitude) * 255));
                        }
                    }
                } else {
                    for (size_t i = 0; i < peaks.size(); ++i) {
                        const auto first = i * clip.waveform.size() / peaks.size();
                        const auto last = std::max(first + 1, (i + 1) * clip.waveform.size() / peaks.size());
                        double maximum = 0;
                        for (size_t j = first; j < last; ++j)
                            if (std::isfinite(clip.waveform[j])) maximum = std::max(maximum, clip.waveform[j]);
                        peaks[i] = (uint8_t)std::lround(jlimit(0., 1., maximum) * 255);
                    }
                }
                auto entry = object();
                put(entry, "id", wireID(clip.id));
                put(entry, "peaks", Base64::toBase64(peaks.data(), peaks.size()));
                entries.add(entry);
            }
            auto page = object();
            put(page, "revision", revision); put(page, "offset", offset);
            put(page, "finished", finished); put(page, "entries", entries);
            return page;
        };
    }
    var snapshot(int panel) {
        const auto &p = session.project();
        const auto *song = session.song();
        const auto t = session.presentationTransport();
        auto result = object();
        put(result, "sequence", (int64)0);
        put(result, "project", wireID(p.id));
        put(result, "projectName", text(p.name));
        if (const auto battery = desktopBatteryPercent()) put(result, "desktopBatteryPercent", *battery);
        if (const auto notice = session.liveCapacityWarning(); notice.isNotEmpty()) put(result, "footerInformation", notice);
        else if(t.automaticSectionNotice) put(result, "footerInformation", text(*t.automaticSectionNotice));
        if (song) {
            put(result, "song", wireID(song->id));
            if (waveformRevision.isEmpty() || waveformSessionRevision != session.revision || waveformSong != song->id) {
                waveformSessionRevision = session.revision;
                waveformSong = song->id;
                const auto fingerprint = waveformFingerprint(p.id, *song);
                if (waveformRevision.isEmpty() || waveformContent != fingerprint) {
                    waveformRevision = Uuid().toDashedString().toUpperCase();
                    waveformContent = fingerprint;
                }
            }
            put(result, "waveformRevision", waveformRevision);
        }
        put(result, "songName", song ? text(song->name) : String());
        Array<var> songs, tracks, regions, allRegions, playlists, markers;
        for (const auto &item : p.songs) {
            auto v = object();
            put(v, "id", wireID(item.id));
            put(v, "name", text(item.name));
            songs.add(v);
        }
        const auto setlist = p.regionSetlist.value_or(jaras::RegionSetlist{});
        const jaras::RegionPlaylist *selected = nullptr;
        for (const auto &item : setlist.playlists)
            if (song && item.songId == song->id) {
                auto v = object();
                put(v, "id", wireID(item.id));
                put(v, "name", text(item.name));
                playlists.add(v);
                if (setlist.selectedId == item.id)
                    selected = &item;
            }
        if (selected)
            put(result, "selectedPlaylist", wireID(selected->id));
        if (song) {
            for (const auto &track : song->tracks) {
                if (!jaras::fixedTrackName(track.role).empty()) continue;
                auto v = object();
                put(v, "id", wireID(track.id));
                put(v, "name", text(track.name));
                put(v, "color", (int)(theme::track(track).getARGB() & 0xffffff));
                put(v, "volume", track.volume);
                put(v, "pan", track.pan);
                put(v, "mute", track.mute);
                put(v, "solo", track.solo);
                put(v, "heightScale", track.heightScale.value_or(1));
                put(v, "role", text(track.role.id));
                put(v, "outputRoutes", outputRoutes(track.outputPatches()));
                if (track.instrumentIcon)
                    put(v, "instrumentIcon", text(*track.instrumentIcon));
                if (track.parentTrackID)
                    put(v, "parentTrack", wireID(*track.parentTrackID));
                if (track.stereoLinkPartner)
                    put(v, "linkedTrack", wireID(*track.stereoLinkPartner));
                Array<var> clips;
                for (const auto &clip : track.clips) {
                    auto c = object();
                    put(c, "id", wireID(clip.id));
                    put(c, "name", text(clip.name));
                    put(c, "start", clip.startTime);
                    put(c, "duration", clip.duration);
                    put(c, "gain", clip.gain.value_or(1));
                    put(c, "muted", clip.muted);
                    put(c, "lane", clip.recordingLane.value_or(0));
                    clips.add(c);
                }
                put(v, "clips", clips);
                tracks.add(v);
            }
            for (const auto &part : song->parts) {
                auto v = object();
                put(v, "id", wireID(part.id));
                put(v, "name", text(part.name));
                put(v, "start", part.startTime);
                put(v, "end", part.endTime);
                put(v, "initSelection", part.subplayInitBars ? jlimit(1,5,*part.subplayInitBars)*2 :
                    (part.subplayInitSeconds == 0 ? 0 : 2*jlimit(1,10,int(part.subplayInitSeconds.value_or(1)))-1));
                put(v, "color", (int)part.color.value_or(0x64b64a));
                put(v, "nameColor",
                    (int)(stage.preferences
                              .setlistColour(selected != nullptr, part.parentRegionID.has_value())
                              .getARGB() &
                          0xffffff));
                if (part.parentRegionID)
                    put(v, "parentRegion", wireID(*part.parentRegionID));
                allRegions.add(v);
            }
            if (selected) {
                for (const auto &id : selected->regionIds)
                    for (const auto &region : allRegions)
                        if (str(region, "id") == wireID(selected->resolvedRegionId(id))) {
                            auto row=region.clone();
                            put(row,"id",wireID(id));
                            if(selected->isDuplicate(id)) put(row,"sourceRegionId",wireID(selected->resolvedRegionId(id)));
                            regions.add(row);
                        }
            } else
                for (const auto &region : allRegions)
                    if (get(region, "parentRegion").isVoid())
                        regions.add(region);
            if (song->markers)
                for (const auto &marker : *song->markers) {
                    auto v = object();
                    put(v, "id", wireID(marker.id));
                    put(v, "name", text(marker.name));
                    put(v, "position", marker.position);
                    put(v, "color", (int)marker.color);
                    put(v, "section", marker.section.value_or(false));
                    put(v, "loopSection", marker.section.value_or(false) && marker.loopSection.value_or(false) && !marker.tempoBPM);
                    markers.add(v);
                }
        }
        put(result, "songs", songs);
        put(result, "tracks", tracks);
        put(result, "regions", regions);
        put(result, "timelineRegions", allRegions);
        put(result, "playlists", playlists);
        put(result, "markers", markers);
        if (t.regionId) {
            put(result, "currentRegion", wireID(*t.regionId));
        }
        if (session.focusedRegion) put(result,"focusedRegion",wireID(*session.focusedRegion));
        if (t.queuedRegionId)
            put(result, "queuedRegion", wireID(*t.queuedRegionId));
        if (t.playlistEntryId) put(result,"currentPlaylistEntryId",wireID(*t.playlistEntryId));
        if (t.queuedPlaylistEntryId) put(result,"queuedPlaylistEntryId",wireID(*t.queuedPlaylistEntryId));
        put(result, "position", t.position);
        put(result, "editPosition", t.editPosition);
        put(result, "subPlayPosition", t.subPlay.position);
        // Preserve the same audible region/trigger used by Parts, including
        // a queued section whose destination is in another song.
        auto section = object();
        put(section, "position", t.playing ? t.position : t.editPosition);
        if (song) {
            auto primary = t; if (!t.playing) primary.position = t.editPosition;
            const auto *part = partsPresentation::region(*song, primary);
            if (part) {
                put(section, "currentRegion", wireID(part->id));
                put(section, "currentEnd", partsPresentation::end(*part, t));
                if (t.queuedSectionMarkerId)
                    if (const auto trigger = partsPresentation::trigger(*song, *part, t))
                        put(section, "nextTrigger", *trigger);
            }
            if (t.subPlay.playing) {
                auto secondary=t;secondary.position=t.subPlay.position;secondary.ignoreNextEnd.reset();secondary.ignoreNextRegionId.reset();
                if (const auto *part=partsPresentation::region(*song,secondary)) put(section,"secondaryRegion",wireID(part->id));
                put(section,"secondaryPosition",t.subPlay.position);
            } else if (t.queuedRegionId) put(section,"secondaryRegion",wireID(*t.queuedRegionId));
        }
        if (t.queuedSectionMarkerId) {
            put(section, "queuedMarker", wireID(*t.queuedSectionMarkerId));
            put(section, "queueStartedAt", t.sectionQueueStartedAt);
        }
        put(result, "sectionPlayback", section);

        put(result, "duration", song ? song->duration : 0);
        put(result, "bpm", session.tempoBPM());
        if (const auto *part = song ? regionPitch::target(*song, session.transport()) : nullptr) {
            put(result, "pitchRegion", wireID(part->id));
            put(result, "pitchSemitones", part->pitchSemitones.value_or(0));
        }
        const auto *tempoRegion = song ? tempoEditing::region(*song, session.transport()) : nullptr;
        const ID songID = song ? song->id : ID{}, regionID = tempoRegion ? tempoRegion->id : ID{};
        if (tempoRevision != session.revision || tempoSong != songID || tempoRegionID != regionID) {
            tempoRevision = session.revision;
            tempoSong = songID;
            tempoRegionID = regionID;
            tempoNeedsRender = song && tempoEditing::needsRender(*song, tempoRegion);
        }
        put(result, "tempoNeedsRender", tempoNeedsRender);
        put(result, "playing", t.playing);
        put(result, "paused", t.paused);
        put(result, "subPlaying", t.subPlay.playing);
        put(result, "loop", t.loop.enabled);
        if (t.loop.start)
            put(result, "loopStart", *t.loop.start);
        if (t.loop.end)
            put(result, "loopEnd", *t.loop.end);
        put(result, "masterVolume", p.masterVolume);
        put(result, "masterColor", int(theme::mixerStripeSurface.getARGB() & 0xffffffu));
        put(result, "masterPan", p.masterPan);
        put(result, "patchOutputChannels", patchOutputChannels());
        put(result, "masterOutputRoutes", outputRoutes(masterOutputRoutes(p)));
        put(result, "masterMute", p.masterMute);
        put(result, "masterSolo", p.masterSolo);
        put(result, "masterMono", p.masterMono);
        put(result, "pendingSave", session.dirty);
        put(result, "saving", session.busy || session.isSaving());
        put(result, "message", String());
        put(result, "multiLoopsBypassed", t.multiLoopsBypassed);
        put(result, "setlistLiveEnabled", setlist.liveEnabled.value_or(false));
        put(result, "regionAuto", setlist.autoAdvance);
        put(result, "regionAutoUntilBlockEnd", setlist.autoUntilBlockEnd);
        put(result, "automaticSubplay", setlist.automaticSubplay.value_or(false));
        put(result, "subplayLead", setlist.automaticSubplayNext.value_or(false) ? 11 : setlist.automaticSubplayBars ?
            2*jlimit(1,5,*setlist.automaticSubplayBars) : 2*jlimit(1,5,int(setlist.automaticSubplaySeconds.value_or(1)))-1);
        Array<var> subplayChoices;
        if (song) for (const auto& candidate : song->tracks) {
            if (!jaras::fixedTrackName(candidate.role).empty() && candidate.role.id != "generatedClick") continue;
            auto choice = object();
            put(choice, "id", wireID(candidate.id));
            put(choice, "name", text(candidate.name));
            subplayChoices.add(choice);
        }
        put(result, "subplayChoices", subplayChoices);
        Array<var> subplayTracks;
        if (setlist.subplayExclusiveTrackIDs) for (const auto& id : *setlist.subplayExclusiveTrackIDs) subplayTracks.add(wireID(id));
        put(result, "subplayTracks", subplayTracks);
        put(result, "prepareOnly", setlist.prepareWithoutPlayback.value_or(false));
        put(result, "setlistFontStyle", stage.preferences.fontStyle());
        Array<var> played;
        if (setlist.playedLiveRegionIDs)
            for (const auto &id : *setlist.playedLiveRegionIDs)
                played.add(wireID(id));
        put(result, "playedLiveRegionIDs", played);
        Array<var> blocks;
        if (setlist.blocks && song)
            for (const auto &block : *setlist.blocks)
                if (block.songId == song->id && block.playlistId == setlist.selectedId) {
                    auto v = object();
                    put(v, "id", wireID(block.id));
                    put(v, "name", text(block.name));
                    put(v, "nameColor", (int)(stage.preferences.colour("jaras.setlist.blockTextColor", 0x69ed91).getARGB() & 0xffffff));
                    put(v, "color", (int)block.color);
                    put(v, "symbol", (bool)stage.preferences.value("jaras.blocks.symbol", true));
                    if (block.beforeRegionId)
                        put(v, "beforeRegion", wireID(*block.beforeRegionId));
                    blocks.add(v);
                }
        put(result, "setlistBlocks", blocks);
        auto fade = object();
        if (session.transportFadeoutActive()) put(fade, "runID", wireID(session.transportFadeoutRunID()));
        put(fade, "duration", session.transportFadeoutDuration());
        put(fade, "remaining", session.transportFadeoutActive() ? std::clamp(session.transportFadeoutRemaining(), 0., session.transportFadeoutDuration()) : 0.);
        if (!fadeoutCommand.empty()) put(fade, "lastCommandID", wireID(fadeoutCommand));
        put(result, "fadeout", fade);
        put(result, "recording", session.audio.isRecording());
        put(result, "tunerLocked", !session.tunerInputAllowed());
        put(result, "previewActive", stage.preview);
        put(result, "previewPage", stage.previewPage);
        put(result, "previewSlots", stage.previewSlots());
        if (timerTarget != stage.target || timerProgressive != stage.progressive || timerRunning != stage.running ||
            timerStarted != stage.started) {
            timerProgressive = stage.progressive;
            timerTarget = stage.target;
            timerRunning = stage.running;
            timerStarted = stage.started;
            timerRevision = uuid();
        }
        auto timer = object();
        put(timer, "revision", wireID(timerRevision));
        put(timer, "mode", stage.progressive ? "progressive" : "countdown");
        put(timer, "targetSeconds", stage.target);
        put(timer, "running", stage.running);
        put(timer, "remainingSeconds", stage.seconds());
        if (!timerCommand.empty())
            put(timer, "commandID", wireID(timerCommand));
        put(result, "timer", timer);
        if (panel != 0)
            put(result, "notices", notices());
        if (panel == 1 || panel == 2) {
            Array<var> tp;
            tp.add(teleprompter(panel));
            put(result, "teleprompters", tp);
        }
        return result;
    }
    bool apply(const Command &c) {
        if (wireID(c.project) != wireID(session.project().id))
            return false;
        const auto a = c.action;
        if (a == "toggleRecord") { session.toggleRecording(); return true; }
        if (a == "browseRegion") {
            if (session.song() && std::any_of(session.song()->parts.begin(), session.song()->parts.end(), [&](const auto& part) { return wireID(part.id) == wireID(c.target); })) {
                session.focusedRegion = c.target;
                if (!session.transport().playing) session.command(jaras::CommandKind::selectRegion, c.target);
            }
            return true;
        }
        if (a == "togglePreview") {
            stage.preview = !stage.preview;
            return true;
        }
        if (a == "setPreviewFollow") { stage.setPreviewFollow((int)c.value); return true; }
        if (a == "selectPreviewPage") {
            stage.selectPreviewPage((int)c.value);
            return true;
        }
        if (a == "timerStart" || a == "timerStartProgressive" || a == "timerSetMode" || a == "timerStop") {
            timerCommand = c.id;
            timerRevision = uuid();
            if (a == "timerSetMode") { stage.setProgressive(c.value == 0); return true; }
            stage.reset(a == "timerStop");
            if (a == "timerStartProgressive") { stage.setProgressive(true); stage.start(); }
            if (a == "timerStart") {
                stage.setProgressive(false);
                stage.target = (int)c.value;
                stage.saveTimer();
                stage.start();
            }
            return true;
        }
        if (a == "noticeSend" || a == "noticePinStopped") {
            if (a == "noticePinStopped" && !c.enabled.value_or(false)) {
                stage.setPinWhenStopped(false);
                return true;
            }
            Image image;
            if (c.value >= 0) {
                MemoryBlock bytes;
                if (bytes.fromBase64Encoding(
                        stage.preferences.value("jaras.notices.image." + String((int)c.value))
                            .toString()))
                    image = ImageFileFormat::loadFrom(bytes.getData(), bytes.getSize());
            }
            if (c.message.trim().isEmpty() && !image.isValid())
                return false;
            if (a == "noticePinStopped") {
                // Capture the selected draft and image now, independently of later template edits.
                stage.observe(session.presentationTransport());
                stage.setPinWhenStopped(true, c.message, image);
            } else
                stage.sendNotice(c.message, image);
            return true;
        }
        if (a == "noticeClear") {
            stage.clearNotice();
            return true;
        }
        if (a == "noticePin") {
            if (stage.pinned != (c.value == 1))
                stage.togglePin();
            return true;
        }
        if (a == "noticeDestination") {
            auto value = stage.preferences.value("jaras.notices.appearance", object()).clone();
            put(value, Identifier("window" + String((int)c.value)), *c.enabled);
            return stage.preferences.set("jaras.notices.appearance", value).wasOk();
        }
        if (a == "noticeSaveTemplate") {
            auto templates = list(stage.preferences.value("jaras.notices.templates"));
            while (templates.size() < 3)
                templates.add("");
            templates.set((int)c.value, c.message);
            return stage.preferences.set("jaras.notices.templates", templates).wasOk();
        }
        const auto *song = session.song();
        if (session.busy || !song || wireID(c.song) != wireID(song->id))
            return false;
        if (a == "transportFadeout") {
            if (fadeoutCommand != c.id && fadeout) { fadeoutCommand = c.id; fadeout(c.enabled.value_or(false)); }
            return true;
        }
        const auto track =
            std::find_if(song->tracks.begin(), song->tracks.end(),
                         [&](const auto &v) { return wireID(v.id) == wireID(c.target); });
        if (a == "setOutputRoutes") {
            if (!c.target.empty() && (track == song->tracks.end() || !jaras::fixedTrackName(track->role).empty())) return false;
            const int channels = patchOutputChannels();
            const auto current = c.target.empty() ? masterOutputRoutes(session.project()) : track->outputPatches();
            for (const auto &patch : c.outputRoutes) {
                if (patch.firstChannel == -2 && (track == song->tracks.end() || !track->parentTrackID)) return false;
                if (patch.firstChannel > 0 && patch.firstChannel + patch.channelCount - 1 > channels &&
                    std::none_of(current.begin(), current.end(), [&](const auto &route) {
                        return route.firstChannel == patch.firstChannel && route.channelCount == patch.channelCount;
                    })) return false;
            }
            const ID trackID = c.target.empty() ? ID{} : track->id;
            session.editOutputRouting([&](jaras::Project &project) {
                if (trackID.empty()) {
                    project.masterOutputs = c.outputRoutes;
                    project.masterPatch.reset();
                    project.masterSecondaryPatch.reset();
                } else for (auto &item : project.songs) if (item.id == song->id)
                    for (auto &candidate : item.tracks) if (candidate.id == trackID) {
                        candidate.outputs = c.outputRoutes;
                        candidate.patch.reset();
                        candidate.secondaryPatch.reset();
                    }
            });
            return true;
        }
        const jaras::RegionPlaylist *selected=nullptr;
        if(session.project().regionSetlist)for(const auto &entry:session.project().regionSetlist->playlists)
            if(entry.id==session.project().regionSetlist->selectedId && entry.songId==song->id) selected=&entry;
        ID occurrence=c.target;
        if(selected)for(const auto &entry:selected->regionIds)if(wireID(entry)==wireID(c.target))occurrence=entry;
        const auto source=selected?selected->resolvedRegionId(occurrence):occurrence;
        const auto region =
            std::find_if(song->parts.begin(), song->parts.end(),
                         [&](const auto &v) { return wireID(v.id) == wireID(source); });
        if (StringArray{"volume", "pan", "mute", "solo", "resetMeterPeak"}.contains(a) &&
            !c.target.empty() && track == song->tracks.end())
            return false;
        ID target = c.target;
        if (track != song->tracks.end())
            target = track->id;
        if (region != song->parts.end())
            target = a=="selectRegion" && selected && selected->containsEntry(occurrence) ? occurrence : region->id;
        if (a == "clipGain" || a == "clipMute") {
            bool found = false;
            for (const auto &t : song->tracks)
                if (jaras::fixedTrackName(t.role).empty())
                    for (const auto &clip : t.clips)
                        if (wireID(clip.id) == wireID(c.target)) {
                            target = clip.id;
                            found = true;
                        }
            if (!found)
                return false;
        }
        if (a == "selectRegion" || a == "pitch" || a == "editRegion")
            if (region == song->parts.end())
                return false;
        if (a=="duplicateRegion" || (a=="deleteRegion" && !c.playlist.empty())) {
            if(!selected || wireID(selected->id)!=wireID(c.playlist) || !selected->containsEntry(occurrence) || region==song->parts.end() || region->parentRegionID) return false;
            auto state=*session.project().regionSetlist;
            if(a=="duplicateRegion") return !session.duplicatePlaylistRegion(selected->id,occurrence).empty();
            else playlistOccurrences::remove(state,selected->id,{occurrence});
            session.configureSetlist(std::move(state));return true;
        }
        if (a=="deleteRegion") {
            if(region==song->parts.end() || (selected && selected->isDuplicate(occurrence))) return false;
            const auto sourceID=region->id,songID=song->id;
            session.editTimeline([&](auto &project){regionEditing::erase(project,songID,{sourceID},true);});return true;
        }
        if (a == "save") {
            if (save)
                save();
            return true;
        }
        if (a == "tapTempo") {
            if (c.target.empty()) session.tapTempo();
            else session.tapTempo(c.value, c.target);
            return true;
        }
        if (a == "tempo") {
            session.setTempo(c.value);
            return true;
        }
        if (a == "pitch") {
            if (!session.tunerInputAllowed()) return false;
            const auto *part = regionPitch::target(*song, session.transport());
            // A delayed Remote packet must not transpose a previously selected
            // song after the host has advanced to another region.
            if (!part || wireID(part->id) != wireID(c.target)) return false;
            session.setRegionPitch(part->id, (int)c.value,
                part->pitchTrackIDs.value_or(regionPitch::defaults(*song, false)),
                part->pitchGroupIDs.value_or(regionPitch::defaults(*song, true)));
            return true;
        }
        if (a == "editRegion") {
            const auto sid = song->id;
            session.edit([&](jaras::Project &p) {
                for (auto &s : p.songs)
                    if (s.id == sid)
                        for (auto &part : s.parts)
                            if (part.id == target) {
                                part.name = utf8(c.message.trim());
                                part.color = (unsigned)c.value;
                            }
            });
            return true;
        }
        if (a == "setRegionInit") {
            if (region == song->parts.end()) return false;
            const auto songID = song->id, partID = region->id;
            const int value = int(c.value);
            session.edit([&](jaras::Project& project) {
                for (auto& targetSong : project.songs) if (targetSong.id == songID)
                    for (auto& part : targetSong.parts) if (part.id == partID) {
                        if (value && value % 2 == 0) { part.subplayInitBars = value/2; part.subplayInitSeconds.reset(); }
                        else { part.subplayInitBars.reset(); part.subplayInitSeconds = (value+1)/2; }
                    }
            });
            return true;
        }
        if (a == "setQueueBlockEnd" || a == "setPrepareOnly" || a == "setAutoSubplay" || a == "setSubplayTrack" || a == "setSubplayLead" || a == "selectPlaylist" || a == "toggleRegionAuto" || a == "toggleSetlistLive" ||
            a == "renamePlaylist" || a == "duplicatePlaylist" || a == "deletePlaylist") {
            auto state = session.project().regionSetlist.value_or(jaras::RegionSetlist{});
            auto playlist =
                std::find_if(state.playlists.begin(), state.playlists.end(), [&](const auto &v) {
                    return v.songId == song->id && wireID(v.id) == wireID(c.target);
                });
            if (a == "setQueueBlockEnd") state.autoUntilBlockEnd = c.value == 1;
            else if (a == "setPrepareOnly") state.prepareWithoutPlayback = c.value == 1;
            else if (a == "setAutoSubplay") state.automaticSubplay = c.value == 1;
            else if (a == "setSubplayLead") {
                const int value = int(c.value);
                state.automaticSubplayNext = value == 11;
                if (value != 11) {
                    if (value%2) { state.automaticSubplayBars.reset(); state.automaticSubplaySeconds = (value+1)/2; }
                    else state.automaticSubplayBars = value/2;
                }
            } else if (a == "setSubplayTrack") {
                if (track == song->tracks.end() || (!jaras::fixedTrackName(track->role).empty() && track->role.id != "generatedClick")) return false;
                auto ids = state.subplayExclusiveTrackIDs.value_or(std::vector<ID>{});
                ids.erase(std::remove(ids.begin(),ids.end(),track->id),ids.end());
                if (c.value == 1) ids.push_back(track->id);
                state.subplayExclusiveTrackIDs = std::move(ids);
            } else if (a == "toggleRegionAuto")
                state.autoAdvance = !state.autoAdvance;
            else if (a == "toggleSetlistLive") {
                state.liveEnabled = !state.liveEnabled.value_or(false);
                if(!state.liveEnabled.value_or(false)) state.playedLiveRegionIDs=std::vector<ID>{};
            }
            else {
                if (!c.target.empty() && playlist == state.playlists.end())
                    return false;
                if (a == "selectPlaylist")
                    state.selectedId = c.target.empty() ? std::optional<ID>() : playlist->id;
                else if (a == "renamePlaylist")
                    playlist->name = utf8(c.message.trim());
                else if (a == "duplicatePlaylist") {
                    auto copy = *playlist;
                    copy.id = uuid();
                    const auto remapped=playlistOccurrences::reidentifyCopies(copy,[]{return uuid();});
                    copy.name += " (cópia)";
                    if (state.blocks) {
                        auto blocks = *state.blocks;
                        for (auto block : blocks)
                            if (block.playlistId == playlist->id) {
                                block.id = uuid();
                                block.playlistId = copy.id;
                                if(block.beforeRegionId)if(auto at=remapped.find(*block.beforeRegionId);at!=remapped.end())block.beforeRegionId=at->second;
                                state.blocks->push_back(block);
                            }
                    }
                    state.selectedId = copy.id;
                    state.playlists.push_back(copy);
                } else if (a == "deletePlaylist") {
                    const auto id = playlist->id;
                    state.playlists.erase(playlist);
                    if (state.selectedId == id)
                        state.selectedId.reset();
                    if (state.blocks)
                        state.blocks->erase(
                            std::remove_if(state.blocks->begin(), state.blocks->end(),
                                           [&](const auto &v) { return v.playlistId == id; }),
                            state.blocks->end());
                }
            }
            session.configureSetlist(state);
            return true;
        }
        if (a == "selectSong") {
            const auto &songs = session.project().songs;
            const auto found = std::find_if(songs.begin(), songs.end(), [&](const auto &s) {
                return wireID(s.id) == wireID(c.target);
            });
            if (found == songs.end())
                return false;
            target = found->id;
        }
        static const std::map<String, jaras::CommandKind> commands{
            {"play", jaras::CommandKind::play},
            {"pause", jaras::CommandKind::pause},
            {"stop", jaras::CommandKind::stop},
            {"toggleLoop", jaras::CommandKind::toggleLoop},
            {"seek", jaras::CommandKind::seek},
            {"queueSection", jaras::CommandKind::queueSection},
            {"cancelSection", jaras::CommandKind::cancelSection},
            {"toggleMultiLoopBypass", jaras::CommandKind::toggleMultiLoopBypass},
            {"volume", jaras::CommandKind::volume},
            {"pan", jaras::CommandKind::pan},
            {"mute", jaras::CommandKind::mute},
            {"solo", jaras::CommandKind::solo},
            {"masterMono", jaras::CommandKind::masterMono},
            {"selectRegion", jaras::CommandKind::selectRegion},
            {"selectSong", jaras::CommandKind::select},
            {"clipGain", jaras::CommandKind::clipGain},
            {"clipMute", jaras::CommandKind::clipMute}};
        const auto found = commands.find(a);
        if (found == commands.end())
            return false;
        // Region taps use the same selection path as the desktop: while playing
        // they arm the next song and must not seek the currently running audio.
        const auto kind = a == "selectRegion" && (session.transport().playing || (selected && selected->isDuplicate(occurrence)))
                              ? jaras::CommandKind::queueRegion : found->second;
        session.command(kind, target, c.value);
        return true;
    }
    Bytes image(const Command &c) {
        if (wireID(c.project) != wireID(session.project().id))
            return {};
        Image image;
        if (wireID(c.target) == wireID(noticeImageID) && stage.noticeActive())
            image = stage.noticeImage;
        else if (const auto *song = session.song())
            for (const auto &track : song->tracks)
                if (jaras::isTeleprompterRole(track.role))
                    for (const auto &clip : track.clips)
                        if (wireID(clip.id) == wireID(c.target) && clip.audioFile) {
                            const auto file = ProjectCodec::resolveMedia(session.mediaDirectory,
                                                                         clip.audioFile->path);
                            if (file.hasFileExtension("png;jpg;jpeg;bmp;gif") &&
                                file.getSize() <= 10 * 1024 * 1024)
                                image = ImageFileFormat::loadFrom(file);
                        }
        Bytes result{0x4a, 0x4c, 2, 4};
        const Uuid project(wireID(c.project)), id(wireID(c.target));
        append(result, project.getRawData(), 16);
        append(result, id.getRawData(), 16);
        if (image.isValid()) {
            const auto scale = std::min(1., 1920. / std::max(image.getWidth(), image.getHeight()));
            image = image.rescaled(std::max(1, (int)(image.getWidth() * scale)),
                                   std::max(1, (int)(image.getHeight() * scale)));
            MemoryOutputStream output;
            JPEGImageFormat format;
            format.setQuality(.8f);
            format.writeImageToStream(image, output);
            if (output.getDataSize() <= 1572864)
                append(result, output.getData(), output.getDataSize());
        }
        return result;
    }

  private:
    size_t waveformFingerprint(const ID &project, const jaras::Song &song) const {
        size_t hash = 0;
        auto add = [&](const auto &value) {
            hash ^= std::hash<std::decay_t<decltype(value)>>{}(value) + 0x9e3779b9 + (hash << 6) + (hash >> 2);
        };
        add(project); add(song.id); add(utf8(session.mediaDirectory.getFullPathName())); add(song.bpm);
        add(song.regionOwnershipVersion);
        add(song.timeSettings && song.timeSettings->timebase == jaras::ProjectTimebase::relative);
        for (const auto &part : song.parts) {
            add(part.id); add(part.startTime); add(part.endTime); add(part.parentRegionID);
        }
        if (song.markers) for (const auto &marker : *song.markers) if (marker.tempoBPM) {
            add(marker.id); add(marker.position); add(marker.tempoBPM); add(marker.regionOwnerID);
            add(marker.tempoTimebase); add(marker.tempoReferenceBPM); add(marker.tempoPlaybackRate);
        }
        for (const auto &track : song.tracks) {
            if (!jaras::fixedTrackName(track.role).empty()) continue;
            for (const auto &clip : track.clips) {
                add(clip.id); add(clip.startTime); add(clip.duration); add(clip.sourceOffset); add(clip.playbackRate);
                add(clip.loopStart); add(clip.loopLength); add(clip.regionOwnerID); add(clip.midi.has_value());
                add(clip.renderedTempo); add(clip.renderedTiming); add(clip.frozenMIDI);
                const auto &audio = clip.audioFile ? clip.audioFile : track.audioFile;
                if (audio) { add(audio->path); add(audio->sha256); }
                else for (double peak : clip.waveform) add(peak);
                for (const auto &ref : clip.tempoRateReferences) { add(ref.markerID); add(ref.rate); }
                for (const auto &point : clip.elasticPoints) {
                    add(point.position); add(point.source); add(point.slopeBefore); add(point.slopeAfter);
                }
                add(clip.elasticSourceScale);
            }
        }
        return hash;
    }
    size_t waveformContent = 0;
    uint64 waveformSessionRevision = 0;
    ID waveformSong;
    String waveformRevision;
    Session &session;
    StageState &stage;
    uint64_t tempoRevision = ~uint64_t{0};
    ID tempoSong, tempoRegionID;
    bool tempoNeedsRender = false;
    ID timerRevision = uuid(), timerCommand, noticeImageID = uuid();
    int timerTarget = -1;
    bool timerRunning = false, timerProgressive = false;
    double timerStarted = -1, noticeSent = -1;
    var notices() {
        auto result = object();
        auto templates = list(stage.preferences.value("jaras.notices.templates"));
        while (templates.size() < 3)
            templates.add("");
        while (templates.size() > 3)
            templates.removeLast();
        Array<var> slots;
        for (int i = 0; i < 3; ++i)
            slots.add(stage.preferences.value("jaras.notices.image." + String(i))
                          .toString()
                          .isNotEmpty());
        const auto settings = stage.preferences.value("jaras.notices.appearance", object());
        put(result, "templates", templates);
        put(result, "imageSlots", slots);
        put(result, "message", stage.notice);
        put(result, "active", stage.noticeActive());
        put(result, "pinned", stage.pinned);
        put(result, "pinWhenStopped", stage.pinWhenStopped);
        put(result, "stoppedNoticeActive", stage.stoppedNoticeActive);
        put(result, "remaining", jlimit(0, 20, (int)std::ceil(stage.remaining())));
        put(result, "window1", flag(settings, "window1", true));
        put(result, "window2", flag(settings, "window2", true));
        put(result, "textColor", (int)num(settings, "text", 0xffffff));
        put(result, "backgroundColor", (int)num(settings, "background", 0));
        put(result, "flashColor", (int)num(settings, "flash", 0xffdc52));
        put(result, "font", str(settings, "font", "Arial"));
        put(result, "scale", num(settings, "scale", 100));
        put(result, "emoji",
            flag(settings, "emojiEnabled") ? str(settings, "emoji", String::fromUTF8("⚠️"))
                                           : String());
        put(result, "cleanDisplay", flag(settings, "cleanDisplay", true));
        put(result, "sentAt", stage.noticeSent);
        if (noticeSent != stage.noticeSent) {
            noticeSent = stage.noticeSent;
            noticeImageID = uuid();
        }
        if (stage.noticeImage.isValid() && stage.noticeActive())
            put(result, "imageID", wireID(noticeImageID));
        return result;
    }
    var teleprompter(int index) {
        auto result = StageContent::make(session,stage,index,true).payload;
        if (auto cue = get(result, "lyricScroll"); cue.isObject()) {
            put(cue, "id", wireID(str(cue, "id").toStdString()));
        }
        const auto settings=stage.settings(index);
        auto style = object();
        for (auto key : {"textColor", "chordColor", "clockColor", "localClockColor", "borderColor",
                         "textBoxColor", "progressColor"})
            put(style, key, get(settings, key, 0xffffff));
        put(style, "songColor", get(settings, "songNameColor", 0x00ff55));
        put(style, "queueColor", get(settings, "queueNameColor", 0xffea00));
        put(style, "font", str(settings, "fontFamily", "system"));
        put(style, "chordFont", str(settings, "chordFontFamily", "system"));
        put(style, "textAlignment", str(settings, "textAlignment", "center"));
        put(style, "textScale", num(settings, "textScale", 100));
        put(style, "chordScale", num(settings, "chordScale", 50));
        for (auto item :
             {std::pair<const char *, const char *>{"windowBorder", "windowBorderEnabled"},
              {"textBox", "textBoxEnabled"},
              {"songEnabled", "songNameEnabled"},
              {"queueEnabled", "queueNameEnabled"},
              {"clockEnabled", "clockEnabled"},
              {"localClockEnabled", "localClockEnabled"},
              {"chordsEnabled", "chordsEnabled"},
              {"progressEnabled", "progressEnabled"}})
            put(style, item.first, flag(settings, item.second));
        for (auto item : {std::pair<const char *, const char *>{"clockPosition", "clockPosition"},
                          {"songPosition", "songNamePosition"},
                          {"queuePosition", "queueNamePosition"},
                          {"chordPosition", "chordPosition"},
                          {"progressPosition", "progressPosition"}})
            put(style, item.first, str(settings, item.second, "top"));
        put(result, "style", style);
        put(result, "settings", settings);
        return result;
    }
};
} // namespace catlive::remote
