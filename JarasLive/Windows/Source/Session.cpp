#include "FXChain.h"
#include "PlaylistOccurrences.h"
#include "Localization.h"
#include "Session.h"
#include "LinkedStemMedia.h"
#include "MediaSource.h"
#include "MIDIItemImport.h"
#include "ProjectionSelection.h"
#include "RegionBPM.h"
#include "AudioSeparation.h"
#include "MultitrackExport.h"
#include "ItemLayout.h"
#include "../../Core/Tracks/GridItemNames.hpp"
#include "Appearance.h"
#include "TrackTree.h"
#include "MediaCleanup.h"
#include "ClickTempo.h"
#include "SelectionTempoAnalysis.h"
#include "TempoEditing.h"
#include "RecordingProject.h"
#include "TrackEditing.h"
#include "TimelineMovementLock.h"
#include "TimelineRegionLabels.h"
#include "FXPresets.h"
#include "FXDefaults.h"
#include "VST3Catalog.h"
#include "FXSchema.h"
#include "WaveformCache.h"
#include "../../WindowsNative/Source/AudioFile.h"
#include <atomic>
#include <chrono>
#include <filesystem>
#include <thread>
#include "ProjectMediaRecovery.h"
#include "ProjectBackups.h"
#include "ClipEditing.h"
#include "AudioQuantize.h"
#include "FinishedSetlistSelection.h"
namespace catlive {
namespace {
jaras::Song emptySong(const String &name) {
    jaras::Song s;
    s.id = uuid();
    s.name = utf8(name);
    s.duration = 120;
    s.bpm = 120;
    return s;
}
std::vector<double> waveform(AudioFormatReader &reader) {
    const auto samples = reader.lengthInSamples;
    const int bins = (int)std::min<int64>(4096, std::max<int64>(1, samples / 128));
    std::vector<double> peaks((size_t)bins, 0);
    AudioBuffer<float> buffer((int)std::min(2u, reader.numChannels), 32768);
    for (int64 pos = 0; pos < samples; pos += buffer.getNumSamples()) {
        int count = (int)std::min<int64>(buffer.getNumSamples(), samples - pos);
        buffer.clear();
        if (!reader.read(&buffer, 0, count, pos, true, true))
            throw std::runtime_error("Could not analyse audio.");
        for (int n = 0; n < count; ++n) {
            auto bin = (size_t)std::min<int64>(bins - 1, (pos + n) * bins / samples);
            for (int ch = 0; ch < buffer.getNumChannels(); ++ch) {
                // Match the Mac overview: decoded MP3 and floating-point PCM
                // may exceed full scale. Bound the drawing, never the audio.
                const double peak = std::abs((double)buffer.getSample(ch, n));
                if (std::isfinite(peak))
                    peaks[bin] = std::max(peaks[bin], std::min(1., peak));
            }
        }
    }
    return peaks;
}
} // namespace
Session::Session(std::shared_ptr<AudioDeviceManager> host) : audio(48000, false, std::move(host)) {
    newProject();
    startTimerHz(8);
}
Session::~Session() {
    stopTimer();
    cancelBPMDetection();
    exportCancelled = true;
    if(loadCancellation)loadCancellation->store(true);
    if(graphCancellation)graphCancellation->store(true);
    alive.reset();
    saveWorker.removeAllJobs(true, -1);
    worker.removeAllJobs(true, 30000);
    bpmWorker.removeAllJobs(true, -1);
}
void Session::cleanupReplacedTemporary() {
    if (!temporarySession || isTemporary()) return;
    try { temporarySession->clear(); temporarySession.reset(); }
    catch (const std::exception &e) { message = String::fromUTF8(e.what()); }
}
void Session::notify() {
    ++revision;
    if (changed)
        changed();
}
void Session::notifyTiming(bool geometry) {
    ++revision;
    if (timingChanged) timingChanged(geometry);
    else if (changed) changed();
}
void Session::notifyMixer() {
    ++revision;
    if(mixerChanged)mixerChanged();
    else if(changed)changed();
}
jaras::Project Session::makeEmptyProject(String name) {
    jaras::Project p;
    p.id = uuid();
    p.masterColor = jaras::Project::defaultMasterColor;
    p.name = utf8(name.trim().isEmpty() ? "Untitled" : name.trim());
    p.createdAt = p.updatedAt = utf8(Time::getCurrentTime().toISO8601(true));
    p.songs.push_back(emptySong("Timeline"));
    p.setlists.push_back({uuid(), p.name, {p.songs.front().id}});
    return p;
}
void Session::newProject(String name) {
    if (activeSave) throw std::runtime_error("Aguarde o projeto terminar de salvar antes de criar outro.");
    if(jaras::projectSync::readOnly() && (transport().playing || transport().subPlay.playing)) return;
    jaras::projectSync::Internal initialProject;
    if (busy)
        return;
    if (audio.isRecording())
        throw std::runtime_error("Pare a gravação antes de criar outro projeto.");
    cancelBPMDetection();
    core.execute({jaras::CommandKind::stopAll});
    auto p = makeEmptyProject(name);
    focusedRegion.reset(); ++setlistFocusRevision;
    core.loadProject(std::move(p));
    original = var();
    observedMedia.clear();
    projectReadWarnings.clear();
    document = File();
    mediaDirectory = File::getSpecialLocation(File::userApplicationDataDirectory)
                         .getChildFile("Hook Developer/CatLive/Unsaved/" + text(project().id));
    mediaDirectory.createDirectory();
    undoHistory.clear();
    redoHistory.clear();
    recordingItems.clear(); recordingActiveTracks.clear(); recordingFinalizing = false; recordingResume = RecordingResume::none;
    recordArms.clear();
    recordSelections.clear(); endMixerGesture();
    dirty = false;
    message.clear();
    prepare();
    cleanupReplacedTemporary();
    notify();
}
void Session::createRecordingProject(String name, int channels, const File &target) {
    if (busy || audio.isRecording())
        throw std::runtime_error("Conclua a gravação e aguarde antes de criar um projeto.");
    if (target.existsAsFile())
        throw std::runtime_error("Já existe um projeto neste local. Escolha outro nome.");
    auto project = makeRecordingProject(name, channels);
    // Build and write before replacing the open session. Failure leaves it intact.
    const auto raw = ProjectCodec::encode(project);
    ProjectCodec::write(target, raw);
    load(target);
    for (const auto &track : song()->tracks)
        recordArms[track.id] = 1;
    updateRecordArms();
    notify();
}
void Session::prepare() {
    if (song() && preparedSong == song()->id &&
        (transport().playing || transport().subPlay.playing || (!inspection && audio.hasLiveDevice()))) {
        // Criar ou apagar pistas não reconstrói o grafo: as outras pistas
        // mantêm plugins e leitores, sem Buffering.
        if (!graphCancellation && audio.refreshTrackSet(*song(), &project()) && audio.refreshItemPresence(*song())) {
            audio.refreshTiming(*song());
            audio.setMixer(project(), *song());
            updateRecordArms();
            publishTransport(false, true);
            return;
        }
        prepareLiveGraph();
        return;
    }
    if (graphCancellation) graphCancellation->store(true);
    graphCancellation.reset();
    presentationQueues.reset();
    fadeoutRequested = false;
    fadeoutTracks.clear();
    audio.cancelTrackFadeout();
    if (auto *current = song()) {
        audio.prepareSong(*current, mediaDirectory,
                          project().masterFXJSON ? JSON::parse(text(*project().masterFXJSON))
                                                 : var(),
                          &project());
        audio.setMixer(project(), *current);
        updateRecordArms();
        preparedSong = current->id;
        publishTransport();
        if (!audio.missingFiles.isEmpty())
            message = String::fromUTF8("Mídias ausentes: ") + String(audio.missingFiles.size()) +
                      ". Religue a pasta original antes do show.";
        else if (!audio.unsupported.isEmpty())
            message =
                String::fromUTF8(
                    "Este projeto contém processamento Apple que ainda precisa ser convertido: ") +
                audio.unsupported.joinIntoString(", ");
    }
}
void Session::load(const File &file) {
    if (activeSave) throw std::runtime_error("Aguarde o projeto terminar de salvar antes de abrir outro.");
    if (busy || audio.isRecording())
        throw std::runtime_error("Conclua a gravação antes de abrir outro projeto.");
    auto raw = ProjectCodec::read(file);
    auto project = ProjectCodec::decode(raw);
    const auto document = file.hasFileExtension("bkjl") ? projectBackups::restore(file, project) : file;
    loadPrepared(document, raw, std::move(project));
}
void Session::loadPrepared(const File &file, var raw, jaras::Project p) {
    cancelBPMDetection();
    auto previous = snapshot();
    auto previousFile = document, previousMedia = mediaDirectory;
    try {
        core.execute({jaras::CommandKind::stopAll});
    focusedRegion.reset(); ++setlistFocusRevision;
        core.loadProject(p);
        if (p.savedCursor && std::any_of(p.songs.begin(), p.songs.end(), [&](const auto &song) {
                return song.id == p.savedCursor->songID;
            })) {
            core.execute({jaras::CommandKind::select, p.savedCursor->songID});
            core.execute({jaras::CommandKind::seek, {}, p.savedCursor->position});
            core.execute({jaras::CommandKind::editSeek, {}, p.savedCursor->position});
        }
        document = file;
        mediaDirectory = file.getParentDirectory();
        original = raw;
        message.clear();
        prepare();
    } catch (...) {
        document = previousFile;
        mediaDirectory = previousMedia;
        restoreSnapshot(previous);
        throw;
    }
    undoHistory.clear();
    redoHistory.clear();
    observedMedia = mediaCleanup::references(project());
    cleanupReplacedTemporary();
    dirty = false;
    notify();
}
// Shared preparation work owns all of its inputs and never dereferences a
// Session outside a live message-thread callback. Closing the browser/app can
// cancel it without joining a worker that is waiting for a VST3 UI constructor.
struct ProjectPreparationQueue {
    std::atomic<bool> closing{false};
    ThreadPool jobs{1};
    ~ProjectPreparationQueue() { closing=true; jobs.removeAllJobs(true,-1); }
    bool addJob(std::function<void()> operation) {
        if(closing.load())return false;
        jobs.addJob(std::move(operation));return true;
    }
};
static ProjectPreparationQueue &projectPreparationQueue() {
    static ProjectPreparationQueue queue;
    return queue;
}
void Session::prepareLiveGraph() {
    if (!song()) return;
    if (graphCancellation) graphCancellation->store(true);
    const auto cancellation = std::make_shared<std::atomic<bool>>(false);
    graphCancellation = cancellation;
    const auto weak = std::weak_ptr<int>(alive);
    auto source = std::make_shared<jaras::Project>(project());
    const auto songID = song()->id;
    const auto directory = mediaDirectory;
    const auto rate = audio.sampleRate();
    const auto offline = audio.preparesOffline();
    const auto state = audio.state();
    const auto signatureFor = [](jaras::Project &metadata) {
        for (auto &song : metadata.songs) for (auto &track : song.tracks) for (auto &clip : track.clips) {
            clip.waveform.clear(); clip.waveformChannels.clear();
        }
        return JSON::toString(ProjectCodec::encode(metadata));
    };
    // The active graph stays connected. Construction, decoding and destruction
    // of the retired graph never run on the callback or the message thread.
    auto prepared = std::shared_ptr<AudioEngine>(new AudioEngine(rate, offline), [](AudioEngine *value) {
        if (!projectPreparationQueue().addJob([value] { delete value; })) delete value;
    });
    projectPreparationQueue().addJob([this, weak, cancellation, prepared, source, songID,
                                      directory, signatureFor, state, offline] {
        String error, signature;
        const auto checkpoint = [weak, cancellation] {
            if (weak.expired() || cancellation->load()) throw NativeFX::PreparationCancelled();
        };
        try {
            AudioEngine::PreparationControl control;
            control.checkpoint = checkpoint;
            control.pluginDispatcher = [checkpoint, weak, cancellation](std::function<void()> operation) {
                checkpoint();
                struct Result { WaitableEvent done; std::exception_ptr error; };
                auto result = std::make_shared<Result>();
                if (!MessageManager::callAsync([weak, cancellation, result, operation = std::move(operation)] {
                    try {
                        if (weak.expired() || cancellation->load()) throw NativeFX::PreparationCancelled();
                        operation();
                    } catch (...) { result->error = std::current_exception(); }
                    result->done.signal();
                })) throw NativeFX::PreparationCancelled();
                while (!result->done.wait(10)) checkpoint();
                checkpoint();
                if (result->error) std::rethrow_exception(result->error);
            };
            checkpoint();
            const auto &projectCopy = *source;
            const auto selected = std::find_if(projectCopy.songs.begin(), projectCopy.songs.end(),
                [&](const auto &entry) { return entry.id == songID; });
            if (selected == projectCopy.songs.end()) throw std::runtime_error("Unknown recording song");
            prepared->prepareSong(*selected, directory,
                projectCopy.masterFXJSON ? JSON::parse(text(*projectCopy.masterFXJSON)) : var(),
                &projectCopy, &control);
            prepared->setMixer(projectCopy, *selected);
            if (offline) prepared->setOffline(true);
            prepared->transport(state);
            checkpoint();
            signature = signatureFor(*source);
        } catch (const std::exception &e) { error = String::fromUTF8(e.what()); }
        catch (...) { error = String::fromUTF8("Não foi possível atualizar o áudio do projeto."); }
        // Verify on the preparation queue too. Encoding thousands of items on
        // the message thread stalled the transport display when a take ended.
        using Commit = std::function<void(std::optional<uint64>, bool, String)>;
        auto commit = std::make_shared<Commit>();
        const std::weak_ptr<Commit> weakCommit = commit;
        *commit = [this, weak, cancellation, prepared, signature, signatureFor, weakCommit]
                  (std::optional<uint64> verifiedRevision, bool matches, String error) {
            if (weak.expired() || cancellation->load() || graphCancellation != cancellation) return;
            const auto retry = weakCommit.lock();
            if (!retry) return;
            if (audio.isRecording()) {
                Timer::callAfterDelay(50, [retry, error] { (*retry)({}, false, error); });
                return;
            }
            try {
                if (error.isNotEmpty()) throw std::runtime_error(utf8(error));
                syncClock();
                if (cancellation->load() || graphCancellation != cancellation) return;
                if (audio.sampleRate() != prepared->sampleRate() ||
                    audio.preparesOffline() != prepared->preparesOffline()) {
                    prepareLiveGraph();
                    return;
                }
                if (!verifiedRevision || *verifiedRevision != revision) {
                    const auto version = revision;
                    auto current = std::make_shared<jaras::Project>(project());
                    projectPreparationQueue().addJob([current, version, cancellation, signature, signatureFor, retry] {
                        if (cancellation->load()) return;
                        bool same = false;
                        String failure;
                        try { same = signatureFor(*current) == signature; }
                        catch (const std::exception& e) { failure = String::fromUTF8(e.what()); }
                        MessageManager::callAsync([retry, version, same, failure] { (*retry)(version, same, failure); });
                    });
                    return;
                }
                if (!matches) {
                    prepareLiveGraph();
                    return;
                }
                audio.adoptPreparedSong(*prepared, true);
                if (song()) audio.setMixer(project(), *song());
                updateRecordArms();
                publishTransport(true, true);
            } catch (const std::exception &e) {
                message = String::fromUTF8(e.what());
                recordingFinalizing = false; recordingResume = RecordingResume::none;
            }
            if (graphCancellation == cancellation) graphCancellation.reset();
            if (error.isNotEmpty()) { recordingFinalizing = false; recordingResume = RecordingResume::none; }
            if (tick) tick();
            resumeAfterRecordingPreparation();
        };
        MessageManager::callAsync([commit, error] { (*commit)({}, false, error); });
    });
}
void Session::loadAsync(const File &file, std::function<void(String, double)> progress,
                        std::function<void()> beforeCommit, std::function<void(String)> completed,
                        std::function<void(StringArray)> missingMedia) {
    if (activeSave) {
        const auto weak = std::weak_ptr<int>(alive);
        waitForSave([this, weak, file, progress, beforeCommit, completed, missingMedia](String error) {
            if (weak.expired()) return;
            if (error.isNotEmpty()) { if (completed) completed(error); return; }
            loadAsync(file, progress, beforeCommit, completed, missingMedia);
        });
        return;
    }
    if (busy) return; // Single flight, including queued clicks on Recent Projects.
    if (audio.isRecording())
        throw std::runtime_error("Conclua a gravação antes de abrir outro projeto.");
    cancelBPMDetection();
    busy = true; exportCancelled = false;
    const auto cancellation=std::make_shared<std::atomic<bool>>(false);
    loadCancellation=cancellation;
    message = localization::translate(String::fromUTF8("Carregando projeto…")); importProgress = 0;
    if (progress) progress(message, -1);
    const auto weak = std::weak_ptr<int>(alive);
    const auto sampleRate=audio.sampleRate();
    const auto offline=audio.preparesOffline();
    const bool multiLoopsBypassed=transport().multiLoopsBypassed;
    struct PreparedLoad {
        jaras::Engine core;
        std::unique_ptr<AudioEngine> audio;
        var raw;
        File document,mediaDirectory;
        std::set<std::string> observedMedia;
        std::deque<HistoryEntry> undoHistory,redoHistory;
        ID song;
        String warning;
        StringArray mediaWarnings;
    };
    // The old document, histories, DSP, SF2 banks and decoders are also retired
    // here after the swap, rather than being destroyed in the UI callback.
    auto prepared=std::shared_ptr<PreparedLoad>(new PreparedLoad,[](PreparedLoad *value) {
        if(!projectPreparationQueue().addJob([value]{delete value;}))delete value;
    });
    prepared->document=file;prepared->mediaDirectory=projectBackups::mediaDirectory(file);
    projectPreparationQueue().addJob([this, weak, cancellation, prepared, sampleRate, offline, multiLoopsBypassed, progress, beforeCommit, completed, missingMedia] {
        String failure;
        const auto checkpoint=[weak,cancellation] {
            if(weak.expired()||cancellation->load())throw NativeFX::PreparationCancelled();
        };
        const auto report = [this, weak, cancellation, progress](String text, double amount) {
            MessageManager::callAsync([this, weak, cancellation, progress, text, amount] {
                if(weak.expired()||loadCancellation!=cancellation||cancellation->load())return;
                message = text; importProgress = amount;
                if (progress) progress(text, amount);
            });
        };
        try {
            checkpoint();
            prepared->raw = ProjectCodec::read(prepared->document);
            auto incoming=ProjectCodec::decode(prepared->raw);
            checkpoint();
            if (missingMedia) {
                auto paths = projectMediaRecovery::missingPaths(incoming, prepared->mediaDirectory);
                if (!paths.isEmpty()) {
                    MessageManager::callAsync([this, weak, cancellation, paths, missingMedia, completed] {
                        if (weak.expired() || loadCancellation != cancellation) return;
                        busy = false; loadCancellation.reset();
                        if (cancellation->load()) {
                            if (completed) completed(String::fromUTF8("Abertura cancelada."));
                            return;
                        }
                        message.clear(); notify();
                        missingMedia(paths);
                    });
                    return;
                }
            }
            const bool openingBackup = prepared->document.hasFileExtension("bkjl");
            if (openingBackup) {
                prepared->document = projectBackups::restore(prepared->document, incoming,
                    [&](int done, int total, const String &name) {
                        report(localization::translate(String::fromUTF8("Restoring backup…")) + " " + name,
                               0.6 * double(done) / std::max(1, total));
                    }, checkpoint);
                prepared->mediaDirectory = prepared->document.getParentDirectory();
                checkpoint();
            }
            // Validate and establish the saved selection on an isolated core.
            // No encode/snapshot of the live project's opaque FX states is needed.
            if (!openingBackup) report(localization::translate("Opening project…"), 0.10);
            const auto savedCursor=incoming.savedCursor;
            jaras::projectSync::Internal preparingSavedProject;
            prepared->core.loadProject(std::move(incoming));
            if(multiLoopsBypassed)prepared->core.execute({jaras::CommandKind::toggleMultiLoopBypass});
            const auto &project=prepared->core.project();
            if(savedCursor&&std::any_of(project.songs.begin(),project.songs.end(),[&](const auto &song){return song.id==savedCursor->songID;})) {
                prepared->core.execute({jaras::CommandKind::select,savedCursor->songID});
                prepared->core.execute({jaras::CommandKind::seek,{},savedCursor->position});
                prepared->core.execute({jaras::CommandKind::editSeek,{},savedCursor->position});
            }
            std::set<String> files;
            for (const auto &song : project.songs) for (const auto &track : song.tracks)
                for (const auto &clip : track.clips) {
                    const auto source = clip.audioFile ? clip.audioFile : track.audioFile;
                    if (source && !clip.midi && !projectionMedia(clip) && track.role.id != "video" && !jaras::isTeleprompterRole(track.role))
                        files.insert(ProjectCodec::mediaInput(prepared->mediaDirectory, source->path).getFullPathName());
                }
            AudioEngine::PreparationControl control;
            int done = 0; const auto total = (int)files.size();
            report(localization::translate(String::fromUTF8("Preparing waveforms…")) + " " + "0/" + String(total),
                   openingBackup ? (total ? 0.6 : 0.8) : (total ? 0.15 : 0.65));
            for (const auto &path : files) {
                checkpoint();
                const auto result = WaveformCache::preload(File(path), cancellation.get());
                if (result.issue.isNotEmpty())
                    prepared->mediaWarnings.addIfNotAlreadyThere(path + "\n" + localization::translate(result.issue));
                if (result.unavailable) control.unavailableMediaPaths.insert(path);
                checkpoint();
                ++done;
                report(localization::translate(String::fromUTF8("Preparing waveforms…")) + " " + String(done) + "/" + String(total),
                       (openingBackup ? 0.6 : 0.15) + (openingBackup ? 0.2 : 0.5) * double(done) / total);
            }
            checkpoint();
            // A jump in an MP3 without its seek index decodes the file from the
            // start (seconds per stem on a USB drive). Index every song's MP3s
            // now, as the Mac does, so the show is not usable before its jumps
            // are ready. The index is stored per file: later openings only read it.
            {
                std::vector<std::filesystem::path> pending;
                for (const auto &path : files) {
                    if (control.unavailableMediaPaths.count(path)) continue;
                    const auto file = existingMediaPath(File(path));
                    if (!file.hasFileExtension("mp3")) continue;
                    std::filesystem::path media(file.getFullPathName().toWideCharPointer());
                    if (!native::AudioFile::hasStoredMP3Index(media)) pending.push_back(std::move(media));
                }
                if (!pending.empty()) {
                    std::atomic<size_t> next{0}, finished{0};
                    std::atomic<bool> stop{false};
                    const auto work = [&] {
                        for (size_t index; !stop.load() && (index = next.fetch_add(1)) < pending.size(); ++finished) {
                            std::shared_ptr<const native::MP3Preparation> preparation;
                            try { (void)native::AudioFile::inspectForStreaming(pending[index], preparation); }
                            catch (...) {} // Preparing the song reports unreadable media.
                        }
                    };
                    // Two at a time: more concurrent whole-file reads slow a USB drive.
                    std::vector<std::thread> workers;
                    for (size_t i = 0; i < std::min<size_t>(pending.size(), 2); ++i) workers.emplace_back(work);
                    const auto indexReport = [&](size_t count) {
                        report(localization::translate(String::fromUTF8("Preparing audio…")) + " " + String((int)count) + "/" + String((int)pending.size()),
                               openingBackup ? 0.8 : 0.65);
                    };
                    try {
                        indexReport(0);
                        for (size_t reported = 0; reported < pending.size();) {
                            std::this_thread::sleep_for(std::chrono::milliseconds(50));
                            checkpoint();
                            if (const auto done = finished.load(); done != reported) indexReport(reported = done);
                        }
                    } catch (...) { stop = true; for (auto &worker : workers) worker.join(); throw; }
                    for (auto &worker : workers) worker.join();
                }
            }
            prepared->audio=std::make_unique<AudioEngine>(sampleRate,offline);
            control.checkpoint=checkpoint;
            double lastReport=-1;
            control.progress=[&](int count,int totalWork) {
                const auto now=Time::getMillisecondCounterHiRes();
                if(count==0||count==totalWork||now-lastReport>=25) {
                    lastReport=now;
                    report(localization::translate(String::fromUTF8("Preparing audio…")) + " "+String(count)+"/"+String(totalWork),
                           (openingBackup ? 0.8 : 0.65) + (openingBackup ? 0.2 : 0.33) * double(count) / std::max(1, totalWork));
                }
            };
            control.pluginDispatcher=[checkpoint,weak,cancellation](std::function<void()> operation) {
                checkpoint();
                struct Result { WaitableEvent done; std::exception_ptr error; };
                auto result=std::make_shared<Result>();
                if(!MessageManager::callAsync([weak,cancellation,result,operation=std::move(operation)] {
                    try {
                        if(weak.expired()||cancellation->load())throw NativeFX::PreparationCancelled();
                        operation();
                    } catch(...) {result->error=std::current_exception();}
                    result->done.signal();
                }))throw NativeFX::PreparationCancelled();
                while(!result->done.wait(10))checkpoint();
                checkpoint();
                if(result->error)std::rethrow_exception(result->error);
            };
            if(const auto *song=prepared->core.currentSong()) {
                prepared->song=song->id;
                prepared->audio->prepareSong(*song,prepared->mediaDirectory,
                    project.masterFXJSON?JSON::parse(text(*project.masterFXJSON)):var(),&project,&control);
                if(offline)prepared->audio->setOffline(true);
            }
            prepared->observedMedia=mediaCleanup::references(project);
            if(!prepared->audio->missingFiles.isEmpty())
                prepared->warning=String::fromUTF8("Mídias ausentes: ")+String(prepared->audio->missingFiles.size())+". Religue a pasta original antes do show.";
            else if(!prepared->audio->unsupported.isEmpty())
                prepared->warning=String::fromUTF8("Este projeto contém processamento Apple que ainda precisa ser convertido: ")+prepared->audio->unsupported.joinIntoString(", ");
            checkpoint();
        } catch (const std::exception &e) { failure = String::fromUTF8(e.what()); }
        catch (...) { failure=String::fromUTF8("Não foi possível preparar o áudio do projeto."); }
        MessageManager::callAsync([this, weak, cancellation, prepared, failure, beforeCommit, completed]() mutable {
            if(weak.expired()||loadCancellation!=cancellation)return;
            String error=failure;
            try {
                if(cancellation->load())throw NativeFX::PreparationCancelled();
                if(error.isEmpty()) {
                    if(audio.isRecording())
                        throw std::runtime_error("Conclua a gravação antes de abrir outro projeto.");
                    if(audio.sampleRate()!=prepared->audio->sampleRate()||audio.preparesOffline()!=prepared->audio->preparesOffline())
                        throw std::runtime_error("A configuração de áudio mudou durante a abertura. Abra o projeto novamente.");
                    if(beforeCommit)beforeCommit(); // Native editors still own the outgoing graph until here.
                    if(cancellation->load())throw NativeFX::PreparationCancelled();
                    if (graphCancellation) graphCancellation->store(true);
                    graphCancellation.reset();
                    audio.adoptPreparedSong(*prepared->audio);
                    static_assert(std::is_nothrow_move_constructible_v<jaras::Engine> && std::is_nothrow_move_assignable_v<jaras::Engine>);
                    std::swap(core,prepared->core);std::swap(original,prepared->raw);
                    std::swap(document,prepared->document);std::swap(mediaDirectory,prepared->mediaDirectory);
                    observedMedia.swap(prepared->observedMedia);
                    undoHistory.swap(prepared->undoHistory);redoHistory.swap(prepared->redoHistory);
                    preparedSong.swap(prepared->song);
                    focusedRegion.reset();++setlistFocusRevision;
                    presentationQueues.reset();fadeoutRequested=false;fadeoutTracks.clear();
                    updateRecordArms();publishTransport();
                    dirty=false;message=prepared->warning;importProgress=1;
                    projectReadWarnings.swapWith(prepared->mediaWarnings);
                }
            } catch(const std::exception &e) {error=String::fromUTF8(e.what());}
            prepared.reset();
            cleanupReplacedTemporary();
            busy=false;loadCancellation.reset();
            if(error.isNotEmpty())message=error;
            notify();
            if(completed)completed(error);
        });
    });
}
static void captureExternalProjectState(const AudioEngine &audio,jaras::Project &p) {
    auto capture=[&](const ID &id,std::optional<std::string> &json){
        if(!json)return;auto settings=JSON::parse(text(*json));audio.captureExternalEffects(id,settings);
        json=utf8(JSON::toString(settings,true,17));
    };
    capture({},p.masterFXJSON);
    for(auto &song:p.songs)for(auto &track:song.tracks){
        capture(track.id,track.fxJSON);
        for(auto &clip:track.clips)capture(clip.id,clip.fxJSON);
    }
}
var Session::snapshot() const {
    auto p=project();captureExternalProjectState(audio,p);
    return ProjectCodec::encode(p, original);
}
void Session::renameProject(String value) {
    jaras::projectSync::requireWritable();
    if (busy || activeSave || audio.isRecording()) throw std::runtime_error("Finish the current operation before renaming the project.");
    const auto name = value.trim(), stem = name.upToFirstOccurrenceOf(".", false, false).toUpperCase();
    StringArray reserved {"CON", "PRN", "AUX", "NUL"};
    for (int i=1;i<=9;++i) { reserved.add("COM"+String(i)); reserved.add("LPT"+String(i)); }
    if (name.isEmpty() || name.length()>180 || name.endsWithChar('.') || name.containsAnyOf("<>:\"/\\|?*") ||
        reserved.contains(stem) || std::any_of(name.begin(),name.end(),[](juce_wchar c){return c<32;}))
        throw std::runtime_error("Enter a valid project name.");
    const auto previous = document;
    const auto destination = previous == File() ? File() : previous.getSiblingFile(name+".jl");
    if (destination != previous && destination.exists()) throw std::runtime_error("A project with this name already exists.");
    edit([&](jaras::Project &p){p.name=utf8(name);},false);
    if (previous != File()) {
        save(previous);
        if (destination != previous && !previous.moveFileTo(destination)) throw std::runtime_error("Could not rename the project file.");
        document=destination;
        notify();
    }
}
struct Session::ProjectSave {
    jaras::Project project;
    var original, encoded;
    File target, sourceDocument, sourceDirectory;
    mediaCleanup::Paths remembered, references;
    uint64 revision = 0;
    bool changesDirectory = false, promoting = false;
    std::map<std::string, std::string> renamedMedia;
    CriticalSection progressLock;
    SaveProgress progress;
    std::vector<std::function<void(String)>> completions;
};
std::optional<Session::SaveProgress> Session::saveProgress() const {
    if (!activeSave) return {};
    const ScopedLock guard(activeSave->progressLock);
    return activeSave->progress;
}
String Session::suggestedSaveName() const {
    if (isTemporary() && document.getFileName() == "Temporary.jl") return "Untitled";
    const auto name = File::createLegalFileName(text(project().name)).trim();
    return name.isEmpty() ? String("Untitled") : name;
}
std::shared_ptr<Session::ProjectSave> Session::captureSave(const File &file) {
    jaras::projectSync::requireWritable();
    if (audio.isRecording())
        throw std::runtime_error("Conclua a gravação antes de salvar o projeto.");
    if (busy)
        throw std::runtime_error("Aguarde a operação atual terminar.");
    auto operation = std::make_shared<ProjectSave>();
    operation->target = file.withFileExtension("jl");
    operation->sourceDocument = document;
    operation->sourceDirectory = mediaDirectory;
    operation->changesDirectory = operation->target.getParentDirectory() != mediaDirectory;
    operation->project = project();
    auto &p = operation->project;
    operation->promoting = isTemporary() && operation->changesDirectory;
    if (operation->promoting) p.name = utf8(operation->target.getFileNameWithoutExtension());
    if (!p.projectSyncID) p.projectSyncID = utf8(Uuid().toDashedString().toUpperCase());
    if (transport().songId)
        p.savedCursor = jaras::SavedProjectCursor{*transport().songId, transport().editPosition};
    p.updatedAt = utf8(Time::getCurrentTime().toISO8601(true));
    // VST state capture belongs to the message thread. Everything after this
    // point owns a detached snapshot and can serialize/write away from the UI.
    captureExternalProjectState(audio, p);
    operation->original = original;
    if (!operation->changesDirectory) operation->remembered = observedMedia;
    return operation;
}
namespace {
void updateSavedMediaPaths(jaras::Project &project, const std::map<std::string, std::string> &paths) {
    if (paths.empty()) return;
    const auto update = [&](std::optional<jaras::AudioFile> &file) {
        if (file) if (const auto found = paths.find(file->path); found != paths.end()) file->path = found->second;
    };
    for (auto &song : project.songs) for (auto &track : song.tracks) {
        update(track.audioFile);
        update(track.clickSound);
        for (auto &clip : track.clips) update(clip.audioFile);
    }
}
// Items draw from the project's Stems/WF peak files (as on the Mac). The .jl
// keeps its own copy of an item's waveform only while that file is missing or
// stale, so a show with hundreds of stems does not save megabytes of peaks.
void omitStoredWaveforms(var &document, const File &directory) {
    std::map<String, bool> stored;
    for (const auto &song : list(get(document, "songs")))
        for (const auto &track : list(get(song, "tracks")))
            for (const auto &clip : list(get(track, "clips"))) {
                auto *item = clip.getDynamicObject();
                const auto file = get(clip, "audioFile");
                if (!item || !file.isObject() || (list(get(clip, "waveform")).isEmpty() && list(get(clip, "waveformChannels")).isEmpty())) continue;
                const auto path = get(file, "path").toString();
                auto found = stored.find(path);
                if (found == stored.end()) {
                    bool current = false;
                    try { current = path.isNotEmpty() && WaveformCache::hasProjectCache(ProjectCodec::mediaInput(directory, utf8(path))); }
                    catch (...) {}
                    found = stored.emplace(path, current).first;
                }
                if (!found->second) continue;
                item->setProperty("waveform", Array<var>());
                item->removeProperty("waveformChannels");
            }
}
using CopyBytesCallback = std::function<void(int64)>;
DWORD CALLBACK reportCopyBytes(LARGE_INTEGER, LARGE_INTEGER transferred, LARGE_INTEGER, LARGE_INTEGER,
                                DWORD, DWORD, HANDLE, HANDLE, LPVOID context) {
    (*static_cast<CopyBytesCallback *>(context))(transferred.QuadPart);
    return PROGRESS_CONTINUE;
}
}
void Session::writeSave(ProjectSave &operation) {
    auto &p = operation.project;
    const auto &target = operation.target;
    const auto targetDir = target.getParentDirectory();
    const bool savingCurrentDocument = target == operation.sourceDocument;
    if (targetDir.createDirectory().failed())
        throw std::runtime_error("Não foi possível criar a pasta do projeto.");
    for (const auto &other : targetDir.findChildFiles(File::findFiles, false, "*.jl"))
        if (other != target && !ProjectCodec::isMacMetadata(other) && !(savingCurrentDocument && target.existsAsFile()))
            throw std::runtime_error("Escolha uma pasta separada para cada projeto CatLive.");
    // The same media set as the Mac Project.mediaPaths policy, including legacy
    // track-level sources and custom Click samples. A Save As carries all of it.
    std::set<std::string> paths;
    for (const auto &song : p.songs)
        for (const auto &track : song.tracks) {
            if (track.audioFile)
                paths.insert(track.audioFile->path);
            if (track.clickSound)
                paths.insert(track.clickSound->path);
            for (const auto &clip : track.clips)
                if (clip.audioFile)
                    paths.insert(clip.audioFile->path);
        }
    std::set<std::string> effectPaths;
    dynamicsAssets::collect(p, effectPaths);
    paths.insert(effectPaths.begin(), effectPaths.end());
    struct Asset { File source, destination; int64 bytes; };
    std::vector<Asset> assets;
    auto addAsset = [&](const File &source, const File &dest) {
        if (!source.existsAsFile())
            throw std::runtime_error(utf8(String::fromUTF8("Mídia ausente: ") + source.getFileName()));
        if (source != dest) assets.push_back({source, dest, source.getSize()});
    };
    for (const auto &id : instrumentAssets::identities(p)) {
        auto source = instrumentAssets::resolve(id, operation.sourceDirectory);
        if (!source.existsAsFile())
            throw std::runtime_error(utf8(String::fromUTF8("Instrumento ausente: ") + instrumentAssets::name(id)));
        addAsset(source, targetDir.getChildFile("Instruments/" + id + ".sf2"));
    }
    if (operation.changesDirectory) {
        // Earlier temporary imports used the owning item's ID as the on-disk basename.
        // Only recover those known generated paths, and leave effect-owned paths intact.
        std::map<std::string, String> legacyNames;
        if (operation.promoting) for (const auto &song : p.songs) for (const auto &track : song.tracks)
            for (const auto &clip : track.clips) {
                if (!clip.audioFile || clip.name.empty()) continue;
                const auto &path = clip.audioFile->path;
                if (path.rfind("Stems/", 0) != 0 || effectPaths.count(path)) continue;
                const auto source = operation.sourceDirectory.getChildFile(text(path));
                if (source.getFileNameWithoutExtension().equalsIgnoreCase(text(clip.id))) {
                    const auto name = File::createLegalFileName(text(clip.name));
                    if (name.isNotEmpty()) legacyNames.emplace(path, name);
                }
            }
        std::set<String> reserved;
        for (const auto &path : paths) if (!legacyNames.count(path)) reserved.insert(text(path).toLowerCase());
        for (const auto &path : paths) {
            auto source = ProjectCodec::resolveMedia(operation.sourceDirectory, path);
            if (LinkedStemMedia::isReference(text(path)) && !source.isAChildOf(operation.sourceDirectory)) continue;
            std::string relative = path;
            if (const auto legacy = legacyNames.find(path); legacy != legacyNames.end()) {
                const auto base = "Stems/" + legacy->second, ext = source.getFileExtension();
                String candidate = base + ext;
                for (int suffix = 2; reserved.count(candidate.toLowerCase()) || targetDir.getChildFile(candidate).exists(); ++suffix)
                    candidate = base + " (" + String(suffix) + ")" + ext;
                reserved.insert(candidate.toLowerCase());
                relative = utf8(candidate);
                operation.renamedMedia.emplace(path, relative);
            }
            addAsset(source, ProjectCodec::resolveMedia(targetDir, relative, false));
        }
    }
    int64 totalBytes = 0, finishedBytes = 0;
    for (const auto &asset : assets) totalBytes += asset.bytes;
    for (size_t index = 0; index < assets.size(); ++index) {
        const auto &asset = assets[index];
        {
            const ScopedLock guard(operation.progressLock);
            operation.progress.phase = SaveProgress::Phase::copying;
            operation.progress.filename = asset.destination.getFileName();
            operation.progress.fileIndex = int(index + 1);
            operation.progress.fileCount = int(assets.size());
        }
        CopyBytesCallback report = [&](int64 transferred) {
            const ScopedLock guard(operation.progressLock);
            operation.progress.fraction = .99 * double(finishedBytes + std::min(transferred, asset.bytes)) /
                                          double(std::max<int64>(1, totalBytes));
        };
        if (asset.destination.existsAsFile()) {
            FileInputStream a(asset.source), b(asset.destination);
            if (!a.openedOk() || !b.openedOk() || SHA256(a) != SHA256(b))
                throw std::runtime_error("Já existe uma mídia diferente na pasta de destino.");
        } else {
            if (asset.destination.getParentDirectory().createDirectory().failed())
                throw std::runtime_error("Não foi possível criar a pasta de mídia.");
            TemporaryFile partial(asset.destination);
            const auto temp = partial.getFile().getFullPathName();
            if (!CopyFileExW(asset.source.getFullPathName().toWideCharPointer(), temp.toWideCharPointer(),
                             reportCopyBytes, &report, nullptr, COPY_FILE_FAIL_IF_EXISTS) ||
                !MoveFileW(temp.toWideCharPointer(), asset.destination.getFullPathName().toWideCharPointer()))
                throw std::runtime_error(utf8(String::fromUTF8("Não foi possível copiar a mídia: ") + asset.destination.getFileName()));
        }
        report(asset.bytes);
        finishedBytes += asset.bytes;
    }
    {
        const ScopedLock guard(operation.progressLock);
        operation.progress.phase = SaveProgress::Phase::writing;
        operation.progress.filename = target.getFileName();
        operation.progress.fraction = assets.empty() ? -1 : .99;
    }
    updateSavedMediaPaths(p, operation.renamedMedia);
    operation.encoded = ProjectCodec::encode(p, operation.original);
    omitStoredWaveforms(operation.encoded, target.getParentDirectory());
    operation.references = mediaCleanup::references(p);
    mediaCleanup::remember(p, target, operation.remembered);
    ProjectCodec::saveWithBackup(target, operation.encoded, savingCurrentDocument);
}
void Session::save(const File &file) {
    if (activeSave) throw std::runtime_error("Aguarde o projeto terminar de salvar.");
    auto operation = captureSave(file);
    writeSave(*operation);
    core.applyProjectEdit(std::move(operation->project));
    original = std::move(operation->encoded);
    document = operation->target;
    mediaDirectory = document.getParentDirectory();
    observedMedia = std::move(operation->references);
    dirty = false;
    message = localization::translate("Salvo") + String::fromUTF8(" · ") + Time::getCurrentTime().formatted("%d/%m/%Y %H:%M");
    notify();
}
void Session::waitForSave(std::function<void(String)> completed) {
    if (!completed) return;
    if (activeSave) activeSave->completions.push_back(std::move(completed));
    else completed({});
}
void Session::setReductionDraft(const var &draft) {
    const auto encoded = utf8(JSON::toString(draft, true));
    if (project().reductionDraftJSON == encoded) return;
    auto next = project(); next.reductionDraftJSON = encoded;
    core.applyProjectEdit(std::move(next));
    dirty = true; ++revision;
    // Reduction preferences do not alter the playback graph or timeline.
    if (tick) tick();
}
void Session::saveReductionDraft() {
    if (!dirty || !document.existsAsFile()) return;
    if (isSaving()) {
        const auto weak = std::weak_ptr<int>(alive);
        const auto projectID = project().id; const auto file = document;
        waitForSave([this, weak, projectID, file](String error) {
            if (weak.expired() || error.isNotEmpty() || project().id != projectID || document != file) return;
            saveReductionDraft();
        });
        return;
    }
    try { saveAsync(document); }
    catch (const std::exception &error) { message = String::fromUTF8(error.what()); }
}
void Session::saveAsync(const File &file, std::function<void(String)> completed) {
    const auto target = file.withFileExtension("jl");
    if (activeSave) {
        if (activeSave->target != target)
            throw std::runtime_error("Aguarde o projeto terminar de salvar antes de escolher outro destino.");
        waitForSave(std::move(completed));
        return;
    }
    auto operation = captureSave(target);
    if (completed) operation->completions.push_back(std::move(completed));
    activeSave = operation;
    // Save As moves the media root. Hold media edits until the new root is
    // complete; a regular Save keeps editing and transport available.
    if (operation->changesDirectory) busy = true;
    message = localization::translate(String::fromUTF8("Salvando…"));
    operation->revision = revision;
    if (tick) tick(); else if (changed) changed();
    const auto weak = std::weak_ptr<int>(alive);
    saveWorker.addJob([this, weak, operation] {
        String failure;
        try { writeSave(*operation); }
        catch (const std::exception &e) { failure = String::fromUTF8(e.what()); }
        MessageManager::callAsync([this, weak, operation, failure]() mutable {
            if (weak.expired()) return;
            if (activeSave != operation) return;
            const bool sameDocument = project().id == operation->project.id &&
                document == operation->sourceDocument && mediaDirectory == operation->sourceDirectory;
            if (failure.isEmpty() && sameDocument) {
                // Never restore the old project snapshot here: the user may
                // have edited, moved the cursor, or queued another song meanwhile.
                if (operation->project.projectSyncID)
                    core.setProjectSyncID(*operation->project.projectSyncID);
                if (operation->promoting) {
                    auto current = project();
                    current.name = operation->project.name;
                    updateSavedMediaPaths(current, operation->renamedMedia);
                    core.applyProjectEdit(std::move(current));
                }
                original = std::move(operation->encoded);
                document = operation->target;
                mediaDirectory = document.getParentDirectory();
                if (operation->changesDirectory) observedMedia = std::move(operation->references);
                else observedMedia.insert(operation->references.begin(), operation->references.end());
                if (revision == operation->revision) dirty = false;
                message = localization::translate("Salvo") + String::fromUTF8(" · ") + Time::getCurrentTime().formatted("%d/%m/%Y %H:%M");
            } else if (failure.isEmpty()) {
                failure = String::fromUTF8("O projeto foi salvo, mas outra sessão foi aberta durante a gravação do arquivo.");
            }
            if (operation->changesDirectory) busy = false;
            activeSave.reset();
            if (failure.isNotEmpty()) message = failure;
            if (failure.isEmpty() && operation->changesDirectory) notify();
            else if (tick) tick(); else if (changed) changed();
            for (auto &completion : operation->completions) if (completion) completion(failure);
        });
    });
}
void Session::cleanTimelineMedia(std::function<void(String, bool)> completed) {
    if (busy || audio.isRecording())
        throw std::runtime_error("Conclua a gravação antes de limpar as mídias.");
    if (!document.existsAsFile())
        throw std::runtime_error("Salve o projeto antes de limpar as mídias.");
    save(document);
    const auto projectCopy = project();
    const auto raw = snapshot();
    const auto file = document;
    const auto known = observedMedia;
    const auto activeFiles = audio.activeMediaPaths();
    busy = true;
    importProgress = 0;
    message = String::fromUTF8("Limpando mídias excluídas da timeline…");
    notify();
    const auto weak = std::weak_ptr<int>(alive);
    worker.addJob([this, weak, projectCopy, raw, file, known, activeFiles, completed] {
        String failure;
        int removed = 0;
        StringArray retained;
        bool changedOnDisk = false;
        try {
            removed = mediaCleanup::removeDeleted(
                projectCopy, raw, file, known, [this, weak](double progress) {
                    MessageManager::callAsync([this, weak, progress] {
                        if (!weak.expired()) {
                            importProgress = progress;
                            notify();
                        }
                    });
                }, activeFiles, &retained, &changedOnDisk);
        } catch (const std::exception &e) {
            failure = String::fromUTF8(e.what());
        }
        MessageManager::callAsync([this, weak, removed, retained, changedOnDisk, failure, completed] {
            if (weak.expired())
                return;
            busy = false;
            importProgress = 0;
            if (changedOnDisk || (failure.isEmpty() && retained.isEmpty())) { undoHistory.clear(); redoHistory.clear(); }
            if (failure.isEmpty()) {
                message = String(removed) + String::fromUTF8(" arquivo(s) removido(s).");
                if (retained.isEmpty()) message += String::fromUTF8(" Backups antigos excluídos.");
                else message += " " + String(retained.size()) + String::fromUTF8(" arquivo(s) em uso, mantido(s), incluindo ") +
                    retained[0] + String::fromUTF8(". Feche quem estiver usando esses arquivos e repita a limpeza.");
            } else { message = failure; }
            notify();
            if (completed)
                completed(failure.isEmpty() && !retained.isEmpty() ? message : failure, failure.isNotEmpty());
        });
    });
}
jaras::TransportState Session::presentationTransport() const {
    auto value = transport();
    // The core/UI state is sampled at 8 Hz. The running needle and viewport
    // must use the device's sample clock even when no plugin adds latency.
    if ((!value.playing && !value.subPlay.playing) || audio.transportClockPending() ||
        (audio.presentationLatencyFrames() == 0 && !audio.hasLiveDevice())) return value;
    const auto audible = audio.presentationState();
    value.position = audible.position;
    if (audible.subPlaying) value.subPlay.position = audible.subPosition;
    value.playing = audible.playing;
    value.subPlay.playing = audible.subPlaying;
    presentationQueues.apply(value);
    if (value.playing && song()) {
        const jaras::Part *current = nullptr;
        for (const auto &part : song()->parts)
            if (value.position >= part.startTime && value.position < part.endTime &&
                (!current || part.endTime - part.startTime < current->endTime - current->startTime)) current = &part;
        value.regionId = current ? std::optional<ID>(current->id) : std::nullopt;
    }
    return value;
}
void Session::reconcileSetlistSelectionAfterAdvance(const jaras::TransportState &before) {
    if(clearFinishedSetlistSelection(project(),focusedRegion,before,transport())) {
        focusedRegion.reset(); ++setlistFocusRevision;
        if(selectionChanged) selectionChanged();
    }
    const auto &after=transport();
    if(before.playing && !after.playing && !after.paused && !after.subPlay.playing && after.regionId &&
       (before.queuedRegionId == after.regionId ||
        (project().regionSetlist && project().regionSetlist->autoAdvance && project().regionSetlist->autoUntilBlockEnd &&
         (before.regionId != after.regionId || before.playlistEntryId != after.playlistEntryId)))) {
        focusSetlistRegion(after.playlistEntryId ? after.playlistEntryId : after.regionId, true);
        if(selectionChanged) selectionChanged();
        return;
    }
    if(before.playing && !after.playing && !after.paused && !after.subPlay.playing &&
       !before.queuedRegionId && !after.queuedRegionId && before.songId==after.songId && focusedRegion) {
        core.execute({jaras::CommandKind::selectRegion,*focusedRegion});
        ++setlistFocusRevision;
        if(selectionChanged) selectionChanged();
    }
}
void Session::syncClock() {
    // A prepared seek is not applied until the next device callback. Do not
    // advance the core with samples from the old head or resend that seek in
    // this interval. The callback resets elapsed at the actual commit boundary.
    if(audio.transportClockPending())return;
    auto elapsed = audio.takeElapsed();
    if (elapsed <= 0)
        return;
    // Compare clocks from the same observation, before advancing the model.
    // Region/scope resolution can outlast a device block; reading the audio
    // head afterwards mistakes that valid progress for drift and rewinds it.
    const auto actual = audio.state();
    const auto before = transport();
    const auto old = before.songId;
    const auto oldJump = before.sectionJumpSerial;
    const auto oldPromotion = before.subPlayPromotion;
    const auto markedCount=[](const auto &project) -> size_t {
        return project.regionSetlist && project.regionSetlist->playedLiveRegionIDs
            ? project.regionSetlist->playedLiveRegionIDs->size() : 0;
    };
    const auto liveMarksBefore=markedCount(project());
    core.advance(elapsed);
    if (before.songId != transport().songId || (!transport().playing && !transport().subPlay.playing && !transport().paused))
        zoomFollowsPlayback = false;
    reconcileSetlistSelectionAfterAdvance(before);
    if(markedCount(project())!=liveMarksBefore) { dirty=true; ++revision; }
    presentationQueues.advance(elapsed, audio.presentationLatencyFrames() / audio.sampleRate(),
                               before, transport());
    if (old != transport().songId && song())
        prepare();
    else {
        const auto &expected = transport();
        auto *device = audio.devices.getCurrentAudioDevice();
        double tolerance =
            device
                ? std::max(.003, device->getCurrentBufferSizeSamples() / audio.sampleRate() * 1.5)
                : .003;
        const bool aligned = expected.playing == actual.playing &&
            expected.subPlay.playing == actual.subPlaying &&
            std::abs(expected.position - actual.position) <= tolerance &&
            (!expected.subPlay.playing || std::abs(expected.subPlay.position - actual.subPosition) <= tolerance);
        const bool transition = oldJump != expected.sectionJumpSerial || oldPromotion != expected.subPlayPromotion;
        // Parts can arm a loop while advancing into its first marker. Send
        // its bounds immediately, before the first wrap, so the callback owns
        // that jump just as it owns every subsequent lap.
        const bool loopChanged=before.loop.enabled!=expected.loop.enabled ||
            before.loop.start!=expected.loop.start || before.loop.end!=expected.loop.end;
        if (!aligned || transition || loopChanged || before.queuedSectionMarkerId != expected.queuedSectionMarkerId || before.exclusivePlaybackRegionId!=expected.exclusivePlaybackRegionId || before.subExclusivePlaybackRegionId!=expected.subExclusivePlaybackRegionId)
            // Loops already wrap at a sample boundary inside the audio engine.
            // Acknowledge the core's loop event without replaying its onset.
            publishTransport(transition, aligned, !transition && before.playing && expected.playing &&
                !before.subPlay.playing && expected.subPlay.playing);
    }
}
void Session::publishTransport(bool preserveLatency, bool routingOnly, bool followMainClock) {
    const auto &t = transport();
    if (tempoInputAllowed()) liveTempoEdits.reset();
    else resetTapTempo();
    audio.setLoopMixer(t.multiLoop);
    AudioEngine::State state;
    state.preserveLatency = preserveLatency;
    state.followMainClock = followMainClock;
    state.promotion = t.subPlayPromotion;
    state.playThroughSongEnd = core.playsThroughEmptyTail();
    state.position = t.position;
    state.timecodePreferred = audio.timecodePreferred(t.regionId);
    state.playing = t.playing;
    state.subPosition = t.subPlay.position;
    state.subPlaying = t.subPlay.playing;
    if (song()) {
        state.scope[0] = jaras::playbackScope(*song(), t);
        state.scope[1] = jaras::playbackScope(*song(), t, true);
        state.exclusiveScope[0]=jaras::exclusiveSubplayScope(*song(),t);
        state.exclusiveScope[1]=jaras::exclusiveSubplayScope(*song(),t,true);
    }
    state.end = t.ignoreNextEnd.value_or(std::numeric_limits<double>::infinity());
    state.loop = t.loop.enabled;
    state.loopStart = t.loop.start.value_or(0);
    state.loopEnd = t.loop.end.value_or(song() ? song()->duration : 0);
    if (t.regionId && state.loop && song())
        for (const auto &p : song()->parts)
            if (p.id == *t.regionId && !t.loop.start && !t.loop.end) {
                state.loopStart = p.startTime;
                state.loopEnd = p.endTime;
            }
    if (routingOnly) audio.updateTransportRouting(state);
    else if(!inspection && audio.hasLiveDevice())audio.transportAsync(state);
    else audio.transport(state);
    if(!inspection && audio.hasLiveDevice()) {
        std::optional<AudioEngine::State> destination;
        if(song() && t.playing) {
            std::optional<double> at;
            if (t.beatSeek) at = t.beatSeek->destination;
            else if(t.queuedSectionMarkerId) {
                // A region ID is the virtual INICIO section, just as in the
                // shared transport. It has no physical timeline marker.
                for(const auto &part:song()->parts)if(part.id==*t.queuedSectionMarkerId)at=part.startTime;
                if(!at && song()->markers)
                    for(const auto &marker:*song()->markers)if(marker.id==*t.queuedSectionMarkerId)at=marker.position;
            }
            if(!at && t.queuedRegionId)
                for(const auto &part:song()->parts)if(part.id==*t.queuedRegionId)at=jaras::playbackRegionStart(*song(),part);
            if(at) {
                auto future=t;future.position=*at;future.playbackStartRegionId=jaras::playbackEntryRegion(*song(),*at);
                future.ignoreNextAfter.reset();
                destination.emplace();
                destination->playing = true;
                // A quantized timeline seek moves only the main head. Preparing
                // the same target on Subplay competes with its current stream.
                destination->subPlaying = !t.beatSeek.has_value();
                destination->position=*at;destination->subPosition=*at;
                destination->scope[0]=destination->scope[1]=jaras::playbackScope(*song(),future);
            }
        }
        audio.prewarmTransportDestination(destination);
    }
}
void Session::warnTransportFadeout(String warning) {
    if (transportFadeoutWarning) transportFadeoutWarning(warning);
    else message = warning;
}
void Session::toggleTransportFadeout(bool enabled, const std::set<ID> &tracks, double seconds) {
    if (jaras::projectSync::readOnly()) return;
    if (fadeoutRequested) { cancelTransportFadeout(); return; }
    if (!transport().playing) return;
    if (!enabled) { warnTransportFadeout(String::fromUTF8("Ative o Fadeout no menu de clique direito do botão Fadeout.")); return; }
    if (transport().subPlay.playing) { warnTransportFadeout("Pare o Subplay antes de iniciar o Fadeout."); return; }
    if (busy || !song()) return;
    if (!std::isfinite(seconds) || seconds < 1 || seconds > 5) {
        warnTransportFadeout(String::fromUTF8("Escolha uma duração de 1 a 5 segundos.")); return;
    }
    if (!inspection && !audio.devices.getCurrentAudioDevice()) {
        warnTransportFadeout(String::fromUTF8("Selecione um dispositivo de áudio antes de iniciar o Fadeout.")); return;
    }
    std::set<ID> selected;
    for (const auto &track : song()->tracks) if (tracks.count(track.id) &&
        !jaras::isTeleprompterRole(track.role) && track.role.id != "video" &&
        track.role.id != "timecode" && track.role.id != "chords") selected.insert(track.id);
    if (selected.empty()) { warnTransportFadeout("Escolha pelo menos uma pista para o Fadeout."); return; }
    audio.startTrackFadeout(selected, seconds);
    fadeoutTracks = std::move(selected); fadeoutDuration = seconds; fadeoutRunID = uuid(); fadeoutRequested = true;
    if (tick) tick();
}
void Session::cancelTransportFadeout() {
    audio.cancelTrackFadeout(); fadeoutRequested = false; fadeoutTracks.clear();
    if (tick) tick();
}
bool Session::trackFaderLocked(const ID &id) const {
    if (!fadeoutRequested) return false;
    if (fadeoutTracks.count(id)) return true;
    if (const auto *current = song())
        for (const auto &track : current->tracks)
            if (track.id == id && track.stereoLinkPartner && fadeoutTracks.count(*track.stereoLinkPartner))
                return true;
    return false;
}
void Session::updateTransportFadeout() {
    if (!fadeoutRequested) return;
    if (!transport().playing || !audio.trackFadeoutActive()) { cancelTransportFadeout(); return; }
    if (!busy && audio.trackFadeoutComplete()) {
        // Keep zero in the audio path while stopped, including FX tails. The
        // visible/saved faders return immediately; the next Play releases it.
        const ScopedValueSetter<bool> completing(completingFadeout, true);
        command(jaras::CommandKind::stop);
        fadeoutRequested = false; fadeoutTracks.clear();
        if (tick) tick();
    }
}
std::optional<std::pair<double,double>> Session::selectedTimeRange() const {
    if (!timeSelection || timeSelection->project != project().id || !song() || timeSelection->song != song()->id) return {};
    return std::pair<double,double>{timeSelection->start,timeSelection->end};
}
void Session::clearTimeRange() {
    if (jaras::projectSync::readOnly()) return; timeSelection.reset(); }
void Session::selectTimeRange(double from, double to) {
    if (jaras::projectSync::readOnly()) return;
    if (busy || !song() || !std::isfinite(from) || !std::isfinite(to)) return;
    if (audio.isRecording()) throw std::runtime_error("Conclua a gravação antes de alterar a área de loop.");
    const double start=std::max(0.,std::min(from,to)), end=std::max(0.,std::max(from,to));
    if (end<=start) { clearTimeRange(); return; }
    timeSelection=TimeSelection{project().id,song()->id,start,end};
    if (transport().loop.enabled && !transport().multiLoop) {
        syncClock();
        core.execute({jaras::CommandKind::loopStart,{},start});
        core.execute({jaras::CommandKind::loopEnd,{},end});
        publishTransport(true);
    }
}
bool Session::controlAllowedDuringSave(jaras::CommandKind kind) const {
    if (!activeSave || !activeSave->changesDirectory) return false;
    switch (kind) {
        case jaras::CommandKind::play: case jaras::CommandKind::stop:
        case jaras::CommandKind::stopAll: case jaras::CommandKind::pause:
        case jaras::CommandKind::subPlay: case jaras::CommandKind::subStop:
        case jaras::CommandKind::seek: case jaras::CommandKind::editSeek:
        case jaras::CommandKind::subSeek: case jaras::CommandKind::cancelSection:
        case jaras::CommandKind::escape: case jaras::CommandKind::toggleLoop:
        case jaras::CommandKind::volume: case jaras::CommandKind::pan:
        case jaras::CommandKind::mute: case jaras::CommandKind::solo:
        case jaras::CommandKind::phase: case jaras::CommandKind::masterMono:
            return true;
        default: return false;
    }
}
void Session::command(jaras::CommandKind kind, const ID &target, double value) {
    if (kind == jaras::CommandKind::clipPitch && !tunerInputAllowed()) return;
    if ((kind == jaras::CommandKind::clipGain && timelineGrid::itemVolumeLocked(project())) ||
        (kind == jaras::CommandKind::clipPan && timelineGrid::itemPanLocked(project())) ||
        (kind == jaras::CommandKind::clipMute && timelineGrid::itemMuteLocked(project()))) return;
    if (jaras::projectSync::readOnly()) return;
    if (recordingFinalizing) {
        if (kind == jaras::CommandKind::play) { recordingResume = RecordingResume::play; return; }
        if (kind == jaras::CommandKind::stop || kind == jaras::CommandKind::stopAll || kind == jaras::CommandKind::pause)
            recordingResume = RecordingResume::none;
    }
    if (fadeoutRequested && kind == jaras::CommandKind::subPlay) {
        warnTransportFadeout(String::fromUTF8("Subplay indisponível enquanto o Fadeout está acontecendo.")); return;
    }
    if (countingIn && (kind == jaras::CommandKind::stop || kind == jaras::CommandKind::stopAll ||
        kind == jaras::CommandKind::pause || kind == jaras::CommandKind::play ||
        kind == jaras::CommandKind::editSeek || kind == jaras::CommandKind::seek))
        cancelRecordingCountIn();
    if (kind == jaras::CommandKind::volume && trackFaderLocked(target)) return;
    const bool stopsFinalizingPlayback = recordingFinalizing &&
        (kind == jaras::CommandKind::stop || kind == jaras::CommandKind::stopAll || kind == jaras::CommandKind::pause);
    if (busy && !controlAllowedDuringSave(kind) && !stopsFinalizingPlayback)
        return;
    if (audio.isRecording() &&
        (kind == jaras::CommandKind::stopAll || kind == jaras::CommandKind::stop ||
         kind == jaras::CommandKind::pause)) {
        toggleRecording(true);
        if (fadeoutRequested && !completingFadeout) cancelTransportFadeout();
        return;
    }
    // Repeat stays available while recording, as on macOS: the timer ends the
    // take when the repeat changes the recorded cycle (stopRecordingAtLoopChange).
    if (audio.isRecording() && kind != jaras::CommandKind::play && kind != jaras::CommandKind::toggleLoop &&
        kind != jaras::CommandKind::volume && kind != jaras::CommandKind::pan &&
        kind != jaras::CommandKind::mute && kind != jaras::CommandKind::solo &&
        kind != jaras::CommandKind::phase && kind != jaras::CommandKind::masterMono)
        throw std::runtime_error("Conclua a gravação antes de mudar a posição ou a música.");
    syncClock();
    const bool armingPart = kind == jaras::CommandKind::queueSection && transport().playing &&
                            transport().queuedSectionMarkerId != std::optional<ID>(target);
    if (kind == jaras::CommandKind::toggleLoop && !transport().loop.enabled && rejectOverCapacity({}, true)) return;
    if (jaras::queuesTimelineSeek(kind) && transport().playing && rejectOverCapacity(value)) return;
    if (armingPart && rejectOverCapacity()) return;
    if (armingPart && song() && song()->markers)
        for (const auto &marker : *song()->markers)
            if (marker.id == target && marker.section.value_or(false) && rejectOverCapacity(marker.position)) return;
    const bool start = kind == jaras::CommandKind::play || kind == jaras::CommandKind::subPlay;
    if (start) {
        const auto unavailable=audio.outputAvailabilityError();
        if (unavailable.isNotEmpty()) throw std::runtime_error(utf8(unavailable));
    }
    if (start && canPlay && !canPlay()) {
        message = String::fromUTF8("Faça login ou ative o trial para reproduzir.");
        notify();
        return;
    }
    auto old = transport().songId;
    const bool wasPlaying = transport().playing;
    const bool cancellingTransport = transport().loop.enabled || transport().queuedSectionMarkerId ||
                                     transport().queuedRegionId || transport().queue.songId ||
                                     (project().regionSetlist && project().regionSetlist->autoAdvance);
    if (kind == jaras::CommandKind::toggleLoop && !transport().loop.enabled)
        if (const auto range=selectedTimeRange()) {
            core.execute({jaras::CommandKind::loopStart,{},range->first});
            core.execute({jaras::CommandKind::loopEnd,{},range->second});
        }
    const auto beforeCommand = transport();
    core.execute({kind, target, value});
    using Kind = jaras::CommandKind;
    const auto &afterCommand = transport();
    if (kind == Kind::editSeek || kind == Kind::cancelBeatSeek || kind == Kind::stop || kind == Kind::stopAll ||
        beforeCommand.songId != afterCommand.songId || (kind == Kind::play && !beforeCommand.paused && !beforeCommand.playing))
        zoomFollowsPlayback = false;
    else if (kind == Kind::seek || kind == Kind::queueBeatSeek || kind == Kind::subSeek || kind == Kind::selectRegion)
        zoomFollowsPlayback = afterCommand.playing || afterCommand.subPlay.playing;
    presentationQueues.command(kind, beforeCommand, afterCommand);
    if (kind == jaras::CommandKind::toggleLoop && !beforeCommand.loop.enabled && transport().loop.enabled &&
        song() && transport().loop.start && transport().loop.end)
        timeSelection=TimeSelection{project().id,song()->id,*transport().loop.start,*transport().loop.end};
    if (beforeCommand.loop.enabled && !transport().loop.enabled) clearTimeRange();
    if (kind == jaras::CommandKind::escape && !cancellingTransport) clearTimeRange();
    if (old != transport().songId) clearTimeRange();
    if (start && (transport().playing || transport().subPlay.playing) &&
        !fadeoutRequested && audio.trackFadeoutComplete())
        audio.cancelTrackFadeout();
    if (old != transport().songId)
        prepare();
    if (old != transport().songId) { focusedRegion.reset(); ++setlistFocusRevision; }
    if (kind == jaras::CommandKind::queueRegion && beforeCommand.playing &&
        beforeCommand.queuedRegionId && !transport().queuedRegionId)
        focusSetlistRegion(std::nullopt, true);
    else if (kind == jaras::CommandKind::selectRegion || kind == jaras::CommandKind::queueRegion)
        focusSetlistRegion(target, true);
    else if (kind == jaras::CommandKind::editSeek || jaras::queuesTimelineSeek(kind) ||
             (kind == jaras::CommandKind::queueSection && !transport().playing))
        focusTimelineRegion(transport().editPosition);
    else if (kind == jaras::CommandKind::play && !wasPlaying && transport().playlistEntryId)
        focusSetlistRegion(transport().playlistEntryId, true);
    else if (kind == jaras::CommandKind::seek || (kind == jaras::CommandKind::play && !wasPlaying))
        focusTimelineRegion(transport().position, true);
    const bool mixer = kind == jaras::CommandKind::volume || kind == jaras::CommandKind::pan ||
                       kind == jaras::CommandKind::mute || kind == jaras::CommandKind::solo ||
                       kind == jaras::CommandKind::phase || kind == jaras::CommandKind::masterMono;
    if (mixer) {
        dirty = true;
        if (song())
            audio.setMixer(project(), *song());
    } else {
        const auto &afterCommand = transport();
        const bool unchangedHeads = beforeCommand.songId == afterCommand.songId &&
            beforeCommand.position == afterCommand.position &&
            (beforeCommand.subPlay.position == afterCommand.subPlay.position ||
             (!beforeCommand.subPlay.playing && !afterCommand.subPlay.playing)) &&
            beforeCommand.playing == afterCommand.playing &&
            beforeCommand.subPlay.playing == afterCommand.subPlay.playing;
        // Queueing a section/region changes routing, not the running source
        // clocks. Do not re-prime and restart every stem merely to arm a jump.
        publishTransport(unchangedHeads, unchangedHeads);
    }
    startTimerHz(transport().playing || transport().subPlay.playing ? 60 : 8);
    if (fadeoutRequested && !completingFadeout && !transport().playing) cancelTransportFadeout();
    const bool stoppedAtQueuedSelection = (kind == jaras::CommandKind::stop || kind == jaras::CommandKind::stopAll) &&
        !transport().playing && (beforeCommand.regionId != transport().regionId ||
            beforeCommand.playlistEntryId != transport().playlistEntryId || beforeCommand.editPosition != transport().editPosition);
    if(stoppedAtQueuedSelection) focusSetlistRegion(transport().playlistEntryId ? transport().playlistEntryId : transport().regionId,true);
    if(mixer) notifyMixer();
    else if ((kind == jaras::CommandKind::selectRegion || stoppedAtQueuedSelection) && old == transport().songId && selectionChanged)
        selectionChanged();
    else if (old == transport().songId && transportChanged &&
             (kind == jaras::CommandKind::queueRegion || kind == jaras::CommandKind::queueSection ||
              kind == jaras::CommandKind::cancelSection || kind == jaras::CommandKind::play ||
              kind == jaras::CommandKind::stop || kind == jaras::CommandKind::stopAll ||
              kind == jaras::CommandKind::pause || kind == jaras::CommandKind::subPlay ||
              kind == jaras::CommandKind::subStop || kind == jaras::CommandKind::subSeek ||
              kind == jaras::CommandKind::seek || kind == jaras::CommandKind::editSeek ||
              jaras::queuesTimelineSeek(kind) || kind == jaras::CommandKind::cancelBeatSeek ||
              kind == jaras::CommandKind::ignoreNext || kind == jaras::CommandKind::toggleLoop)) {
        ++revision;transportChanged();
    }
    else
        notify();
}
void Session::focusTimelineRegion(double position, bool force) {
    const auto *current = song();
    if (!current) return;
    const jaras::Part *root = nullptr;
    for (const auto &part : current->parts)
        if (!part.parentRegionID && position >= part.startTime && position < part.endTime &&
            (!root || part.endTime - part.startTime < root->endTime - root->startTime)) root = &part;
    std::optional<ID> next;
    if (root) {
        const jaras::Part *child = nullptr;
        for (const auto &part : current->parts)
            if (part.parentRegionID == root->id && position >= part.startTime && position < part.endTime &&
                (!child || part.startTime > child->startTime || (part.startTime == child->startTime && part.endTime > child->endTime))) child = &part;
        next = child ? child->id : root->id;
    }
    focusSetlistRegion(std::move(next), force);
}
void Session::focusSetlistRegion(std::optional<ID> next, bool force) {
    smkPart.reset(); smkPartPanel.clear();
    const auto *current = song();
    if (!current) return;
    if (next) {
        auto state = project().regionSetlist.value_or(jaras::RegionSetlist{});
        const jaras::RegionPlaylist *selected = nullptr;
        for (const auto &playlist : state.playlists)
            if (state.selectedId == playlist.id && playlist.songId == current->id) selected = &playlist;
        const auto source = selected ? selected->resolvedRegionId(*next) : *next;
        const auto part = std::find_if(current->parts.begin(), current->parts.end(),
                                       [&](const auto &part) { return part.id == source; });
        if (part == current->parts.end()) return;
        const auto listedID = part->parentRegionID.value_or(part->id);
        if (selected && !selected->containsEntry(*next)) {
            const auto occurrence = std::find_if(selected->regionIds.begin(), selected->regionIds.end(),
                [&](const auto &id) { return selected->resolvedRegionId(id) == listedID; });
            if (occurrence == selected->regionIds.end()) {
                state.selectedId.reset();
                auto before = snapshot();
                core.configureRegionSetlist(std::move(state));
                undoHistory.push_back(std::move(before));
                if (undoHistory.size() > 40) undoHistory.erase(undoHistory.begin());
                redoHistory.clear(); dirty = true; force = true;
            } else if (selected->isDuplicate(*occurrence) && !part->parentRegionID) next = *occurrence;
        }
    }
    if (focusedRegion != next || force) { focusedRegion = next; ++setlistFocusRevision; }
}
void Session::updateRecordArms() {
    if (const auto *current = song())
        for (const auto &track : current->tracks)
            audio.armTrack(track.id, recordingArmed(track.id));
}
void Session::setRecordingSelection(const ID &id, const std::set<ID> &targets) {
    const auto selected = id.empty() ? std::set<ID>{} : targets.count(id) ? targets : std::set<ID>{id};
    if (recordSelections == selected)
        return;
    std::set<ID> affected;
    for (const auto &track : recordSelections)
        if (!selected.count(track) && recordArm(track) == 2) affected.insert(track);
    for (const auto &track : selected)
        if (!recordSelections.count(track) && recordArm(track) == 2) affected.insert(track);
    const auto previous = std::exchange(recordSelections, selected);
    if (affected.empty()) return;
    try {
        if (audio.isRecording()) updateRecordingTargets();
    } catch (const std::exception &failure) {
        recordSelections = previous;
        message = String::fromUTF8(failure.what());
        if (tick) tick();
        return;
    }
    for (const auto &track : affected) audio.armTrack(track, recordingArmed(track));
    if (recordArmsChanged) recordArmsChanged(affected);
}
namespace {
// The other side of a linked stereo pair, only when the link points both ways.
std::optional<ID> linkedPartner(const jaras::Song &song, const ID &id) {
    for (const auto &track : song.tracks)
        if (track.id == id && track.stereoLinkPartner)
            for (const auto &partner : song.tracks)
                if (partner.id == *track.stereoLinkPartner && partner.stereoLinkPartner == id) return partner.id;
    return std::nullopt;
}
// A linked stereo pair moves together: S, M, I and Rec follow the touched side.
std::set<ID> withLinkedPartners(const jaras::Song &song, std::set<ID> ids) {
    for (const auto &id : std::set<ID>(ids))
        if (const auto partner = linkedPartner(song, id)) ids.insert(*partner);
    return ids;
}
}
void Session::cycleRecordArm(const ID &id, const std::set<ID> &targets, bool automatic) {
    if (jaras::projectSync::readOnly() || !song()) return;
    const int next = automatic ? 2 : (recordArm(id) == 0 ? 1 : 0);
    std::set<ID> affected;
    const auto previous = recordArms;
    const auto wanted = withLinkedPartners(*song(), targets.count(id) ? targets : std::set<ID>{id});
    for (const auto &track : song()->tracks) {
        if (!wanted.count(track.id) ||
            !jaras::fixedTrackName(track.role).empty() || recordArm(track.id) == next) continue;
        affected.insert(track.id);
        if (next == 0) recordArms.erase(track.id);
        else recordArms[track.id] = next;
    }
    if (affected.empty()) return;
    try { if (audio.isRecording()) updateRecordingTargets(); }
    catch (...) { recordArms = previous; throw; }
    for (const auto &track : affected) audio.armTrack(track, recordingArmed(track));
    if (recordArmsChanged) recordArmsChanged(affected);
    else if (changed) changed();
}
void Session::mixerCommand(jaras::CommandKind kind, const ID &id, const std::set<ID> &selection, double value, bool clearAll) {
    if (jaras::projectSync::readOnly()) return;
    if ((busy && !controlAllowedDuringSave(kind)) || !song()) return;
    // These commands change scalar controls only. Never copy the arrangement's
    // item peaks/plugin state just to toggle M/S or move a fader.
    const auto& tracks = mixerGestureSource == id && mixerGestureProject == project().id && mixerGestureKind == kind ? mixerGestureTracks : song()->tracks;
    const auto source = std::find_if(tracks.begin(), tracks.end(), [&](const auto &t) { return t.id == id; });
    if (source == tracks.end()) return;
    if (clearAll && (kind == jaras::CommandKind::mute || kind == jaras::CommandKind::solo)) {
        // Ctrl-click clears the current song, independent of selection. Batch the
        // audio/UI update so clearing hundreds of tracks does not rebuild them.
        std::vector<ID> targets;
        for (const auto &track : song()->tracks)
            if (kind == jaras::CommandKind::mute ? track.mute : track.solo)
                targets.push_back(track.id);
        if (targets.empty()) return;
        for (const auto &target : targets) core.execute({kind, target});
        dirty = true; audio.setMixer(project(), *song()); notifyMixer();
        return;
    }
    const bool volume = kind == jaras::CommandKind::volume, pan = kind == jaras::CommandKind::pan;
    auto state = [&](const auto &t) { return kind == jaras::CommandKind::mute ? t.mute : kind == jaras::CommandKind::solo ? t.solo : t.phaseInverted.value_or(false); };
    const bool desired = !state(*source);
    const double sourceVolume=source->volume,sourcePan=source->pan;
    std::vector<ID> order{id};
    if (!jaras::isTeleprompterRole(source->role))
        for (const auto &t : tracks) if (selection.count(id) && selection.count(t.id) && t.id != id) order.push_back(t.id);
    // Mute and solo of a linked stereo pair follow the touched side (volume and pan
    // are mirrored by the engine itself).
    if (kind == jaras::CommandKind::mute || kind == jaras::CommandKind::solo)
        for (const auto &partner : withLinkedPartners(*song(), std::set<ID>(order.begin(), order.end())))
            if (std::find(order.begin(), order.end(), partner) == order.end()) order.push_back(partner);
    std::set<ID> applied;
    for (const auto &target : order) {
        if (applied.count(target) || (volume && trackFaderLocked(target))) continue;
        const auto at = std::find_if(tracks.begin(), tracks.end(), [&](const auto &t) { return t.id == target; });
        if (at == tracks.end()) continue;
        const bool teleprompterVolume = volume && target == id && jaras::isTeleprompterRole(at->role);
        if (jaras::fixedTrackName(at->role).size() && at->role.id != "generatedClick" && at->role.id != "timecode" && !teleprompterVolume) continue;
        if (volume || pan) {
            const double next = volume ? jlimit(0., std::pow(10., 12./20), sourceVolume <= 0 || value <= 0 ? value : at->volume * value / sourceVolume)
                                       : jlimit(-1., 1., at->pan + value - sourcePan);
            core.execute({kind, target, next});
        } else if (state(*at) != desired) core.execute({kind, target});
        applied.insert(target);
        if ((volume || pan) && at->stereoLinkPartner) applied.insert(*at->stereoLinkPartner);
    }
    dirty = true; audio.setMixer(project(), *song()); notifyMixer();
}
void Session::soloTrackExclusively(const ID &id) {
    setTrackSwitchExclusively(jaras::CommandKind::solo, id);
}
void Session::setTrackSwitchExclusively(jaras::CommandKind kind, const ID &id) {
    if (jaras::projectSync::readOnly() || (busy && !controlAllowedDuringSave(kind)) ||
        !core.setTrackSwitchExclusively(id, kind)) return;
    // The other side of a linked pair keeps the same state as the touched one.
    if (song()) if (const auto partner = linkedPartner(*song(), id)) {
        const auto state = [&](const ID &target) {
            for (const auto &track : song()->tracks)
                if (track.id == target) return kind == jaras::CommandKind::mute ? track.mute : track.solo;
            return false;
        };
        if ((kind == jaras::CommandKind::mute || kind == jaras::CommandKind::solo) && state(*partner) != state(id))
            core.execute({kind, *partner});
    }
    dirty = true;
    audio.setMixer(project(), *song());
    notifyMixer();
}
void Session::toggleRecording(bool stopPlayback) {
    if (jaras::projectSync::readOnly()) return;
    if (countingIn) { cancelRecordingCountIn(); notify(); return; }
    if (!audio.isRecording() && (recordingFinalizing || graphCancellation)) {
        recordingResume = recordingResume == RecordingResume::record ? RecordingResume::none : RecordingResume::record;
        return;
    }
    if (audio.isRecording()) {
        auto capture = audio.detachTrackRecording();
        recordingActiveTracks.clear();
        if (stopPlayback) {
            core.execute({jaras::CommandKind::stopAll});
            publishTransport();
        }
        const auto directory = mediaDirectory;
        const auto projectID = project().id, songID = recordingSong;
        const auto start = recordingStart;
        const auto previews = recordingItems;
        const auto loop = recordingLoop;
        const double captureRate = audio.sampleRate();
        const std::weak_ptr<int> lifetime = alive;
        busy = true;
        recordingFinalizing = true;
        message = String::fromUTF8("Finalizando gravação…");
        if (tick) tick();
        worker.addJob([this, lifetime, directory, projectID, songID, start, previews, loop, captureRate,
                       capture = std::move(capture)]() mutable {
            std::vector<std::pair<ID, jaras::AudioClip>> clips;
            StringArray failures;
            std::vector<TrackCapture::Take> takes;
            uint64 drops = 0;
            if (capture) {
                try { takes = capture->finish(); }
                catch (const std::exception& failure) { failures.add(String::fromUTF8(failure.what())); }
                drops = capture->overflows();
                capture.reset();
            }
            AudioFormatManager formats;
            registerAudioFormats(formats);
            for (auto &take : takes) {
                if (take.duration <= 0) continue;
                if (take.encodedFile != File()) {
                    try { TrackCapture::finalizeEncoding(take); }
                    catch (const std::exception &failure) {
                        failures.add(String::fromUTF8("MP3 não concluído; take WAV preservado: ") +
                                     take.file.getFullPathName() + " (" + String::fromUTF8(failure.what()) + ")");
                        continue; // Preserve raw capture; never present failed MP3 as a successful WAV take.
                    }
                }
                jaras::AudioClip clip;
                clip.id = uuid();
                for (const auto &item : previews) if (item.clip.id == take.clip) {
                    clip.id = item.clip.id;
                    clip.recordingLane = item.clip.recordingLane;
                    clip.name = item.clip.name;
                    break;
                }
                clip.startTime = start + take.startOffset;
                clip.duration = take.duration;
                if (clip.name.empty()) clip.name = utf8(take.file == File() ? String("MIDI take")
                                                     : take.file.getFileNameWithoutExtension());
                if (take.midi) clip.midi = std::move(take.midi);
                else if (take.file != File{}) {
                    clip.audioFile = jaras::AudioFile{
                        utf8(take.file.getRelativePathFrom(directory).replaceCharacter('\\', '/')), {}};
                    try {
                        if (auto reader = std::unique_ptr<AudioFormatReader>(formats.createReaderFor(take.file)))
                            WaveformCache::preload(take.file);
                        else failures.add(String::fromUTF8("Não foi possível analisar o take: ") + take.file.getFileName());
                    } catch (const std::exception &failure) {
                        failures.add(String::fromUTF8(failure.what()));
                    }
                }
                if (!loop) {
                    clips.emplace_back(take.track, std::move(clip));
                    continue;
                }
                const double period = loop->second - loop->first;
                if (clip.startTime >= loop->second)
                    clip.startTime = loop->first + std::fmod(clip.startTime-loop->first, period);
                const auto midi = std::move(clip.midi);
                clip.midi.reset();
                const auto original = clip;
                const double framesPerSecond = captureRate;
                const double tolerance = .5 / framesPerSecond;
                for (double offset = 0; offset + tolerance < original.duration;) {
                    auto pass = original;
                    pass.startTime = offset == 0 ? original.startTime : loop->first;
                    pass.duration = std::min(original.duration-offset, loop->second-pass.startTime);
                    if (offset > 0) pass.id = uuid();
                    if (midi) {
                        pass.midi = jaras::MIDIItem{};
                        pass.midi->sourceBPM = midi->sourceBPM;
                        const double begin = offset * midi->sourceBPM / 60;
                        const double end = (offset+pass.duration) * midi->sourceBPM / 60;
                        for (auto note : midi->notes) {
                            const auto a = std::max(begin,note.start), b = std::min(end,note.start+note.length);
                            if (b <= a) continue;
                            if (note.start < begin) note.id = uuid();
                            note.start = a-begin; note.length = b-a;
                            pass.midi->notes.push_back(std::move(note));
                        }
                    } else if (pass.audioFile) pass.sourceOffset += offset;
                    clips.emplace_back(take.track,std::move(pass));
                    offset += clips.back().second.duration;
                }
            }
            MessageManager::callAsync([this, lifetime, projectID, songID, drops,
                                       clips = std::move(clips), failures, loop]() mutable {
                if (lifetime.expired()) return;
                audio.recordingCompleted(drops);
                busy = false;
                std::set<ID> affected;
                for (const auto& preview : recordingItems) affected.insert(preview.track);
                for (const auto& take : clips) affected.insert(take.first);
                recordingItems.clear();
                if (project().id != projectID) { recordingFinalizing = false; recordingResume = RecordingResume::none; notify(); return; }
                bool timelineUpdated = false;
                try {
                    if (!clips.empty()) insertRecordedTakes(songID, clips, loop.has_value(), affected);
                    timelineUpdated = !clips.empty();
                    message = !failures.isEmpty()
                        ? String::fromUTF8("A gravação não foi concluída em todas as pistas.")
                        : drops ? String::fromUTF8("Gravação concluída com perda de blocos. Verifique os takes antes de usar.")
                                : clips.empty() ? String::fromUTF8("Gravação encerrada.") : String::fromUTF8("Gravação adicionada às pistas armadas.");
                    if (!failures.isEmpty()) message += " " + failures.joinIntoString(String::fromUTF8(" · "));
                } catch (const std::exception &failure) {
                    message = String::fromUTF8(failure.what());
                    recordingFinalizing = false; recordingResume = RecordingResume::none;
                }
                if (!timelineUpdated) notify();
                else if (tick) tick();
                resumeAfterRecordingPreparation();
            });
        });
        return;
    }
    if (busy)
        return;
    if (canPlay && !canPlay())
        throw std::runtime_error("Valide sua licença para gravar.");
    if (!song())
        return;
    if (transport().subPlay.playing)
        throw std::runtime_error("Pare o Sub Play antes de gravar.");
    syncClock();
    recordingLoop.reset();
    const auto &loop = transport().loop;
    if (loop.enabled) {
        if (!loop.start || !loop.end || *loop.end <= *loop.start || transport().multiLoop)
            throw std::runtime_error("Selecione uma área da timeline para gravar em loop.");
        recordingLoop.emplace(*loop.start, *loop.end);
    }
    recordingStart = transport().playing ? transport().position : transport().editPosition;
    if (recordingLoop && recordingStart >= recordingLoop->second) {
        recordingStart = recordingLoop->first;
        command(jaras::CommandKind::seek, {}, recordingStart);
        if (!transport().playing) command(jaras::CommandKind::editSeek, {}, recordingStart);
    }
    if (!transport().playing && recordingStart <= .000001 && audio.hasLiveDevice() &&
        (!recordingCountsIn || recordingCountsIn())) {
        const auto meter = ClickProgram::meterAt(*song(),recordingStart);
        if (!audio.startRecordingCountIn(meter.bpm,meter.beats,meter.unit))
            throw std::runtime_error("Unable to play the recording count-in.");
        resetTapTempo();
        countingIn = true;
        busy = true;
        startTimerHz(60);
        notify();
        return;
    }
    startRecording();
}
void Session::cancelRecordingCountIn() {
    if (!countingIn) return;
    audio.stopRecordingCountIn();
    countingIn = false;
    busy = false;
}
void Session::startRecording() {
    recordingSong = song()->id;
    updateRecordingTargets(true);
    try {
        if (!transport().playing) command(jaras::CommandKind::play);
    } catch (...) {
        audio.stopTrackRecording(); recordingItems.clear(); recordingActiveTracks.clear(); ++revision;
        throw;
    }
    message = String::fromUTF8("Gravando áudio · clique em REC ou Stop para concluir");
    if (recordingItemsChanged) recordingItemsChanged(recordingActiveTracks);
    else if (changed) changed();
}
void Session::insertRecordedTakes(const ID& songID, std::vector<std::pair<ID, jaras::AudioClip>>& takes, bool loop,
                                  const std::set<ID>& affected) {
    syncClock();
    auto updated = project();
    const auto destination = std::find_if(updated.songs.begin(), updated.songs.end(),
        [&](const auto& row) { return row.id == songID; });
    if (destination == updated.songs.end()) throw std::runtime_error("Recording song no longer exists");
    for (auto& [trackID, clip] : takes) {
        const auto row = std::find_if(destination->tracks.begin(), destination->tracks.end(),
            [&](const auto& track) { return track.id == trackID; });
        if (row == destination->tracks.end()) throw std::runtime_error("Recording track no longer exists");
        if (loop) {
            auto refs = ItemLanes::references(*row);
            refs.push_back(&clip);
            clip.recordingLane = ItemLanes(std::move(refs)).lane(clip.id);
        }
        destination->duration = std::max(destination->duration, clip.startTime + clip.duration);
        row->clips.push_back(std::move(clip));
    }
    if (timelineGrid::changesLockedGeometry(project(), updated))
        throw std::runtime_error("Desbloqueie o cadeado para alterar regiões e marcadores.");
    TimelineHistory before{core.exchangeProjectEdit(std::move(updated))};
    undoHistory.emplace_back(std::move(before));
    if (undoHistory.size() > 40) undoHistory.pop_front();
    redoHistory.clear();
    dirty = true;
    // These takes have new source files. Keep the active graph running while
    // preparing them, without diffing the timing and routing of every old item.
    if (song() && song()->id == songID) {
        prepareLiveGraph();
        audio.refreshARATimelines(*song());
    }
    if (recordingItemsChanged && song() && song()->id == songID) {
        ++revision;
        recordingItemsChanged(affected);
    } else notifyTiming(true);
}
void Session::resumeAfterRecordingPreparation() {
    if (busy || graphCancellation || audio.isRecording()) return;
    recordingFinalizing = false;
    const auto resume = std::exchange(recordingResume, RecordingResume::none);
    try {
        if (resume == RecordingResume::play) command(jaras::CommandKind::play);
        else if (resume == RecordingResume::record) toggleRecording();
    } catch (const std::exception &failure) { message = String::fromUTF8(failure.what()); notify(); }
}
void Session::updateRecordingTargets(bool starting) {
    if (!song()) return;
    Appearance settings;
    const auto advancedFormat = utf8(settings.value("jaras.media.record.format", "WAV").toString());
    const int bits = (int)settings.value("jaras.media.record.bits", 24);
    const int bitrate = (int)settings.value("jaras.media.record.bitrate", 320);
    std::set<ID> active;
    for (const auto &track : song()->tracks)
        if (recordingArmed(track.id) && jaras::fixedTrackName(track.role).empty()) active.insert(track.id);
    if (!starting && active == recordingActiveTracks) return;
    std::vector<TrackCapture::Target> targets;
    std::vector<RecordingItem> previews;
    std::set<String> recordingNames;
    for (const auto &s : project().songs) for (const auto &t : s.tracks) for (const auto &clip : t.clips)
        recordingNames.insert(text(clip.name).toLowerCase());
    for (const auto &item : recordingItems) recordingNames.insert(text(item.clip.name).toLowerCase());
    const auto stemsFolder = mediaDirectory.getChildFile("Stems");
    const auto nameExists = [&](const String &name) {
        if (recordingNames.count(name.toLowerCase())) return true;
        for (const auto *extension : {".wav", ".aiff", ".aif", ".mp3", ".mid"})
            if (stemsFolder.getChildFile(name + extension).exists()) return true;
        return false;
    };
    const auto allocateName = [&](String track) {
        track = File::createLegalFileName(track.trim()); if (track.isEmpty()) track = "Track";
        auto name = track;
        for (int index = 1; nameExists(name); ++index)
            name = track + " - " + String(index).paddedLeft('0', 3);
        recordingNames.insert(name.toLowerCase()); return name;
    };
    for (const auto &track : song()->tracks)
        if (active.count(track.id) && (starting || !recordingActiveTracks.count(track.id))) {
            TrackCapture::Target target;
            target.track = track.id;
            target.main = track.receivesMain();
            target.output = target.main || track.role.id == "vinhetas" || track.recordingOutput.value_or(false);
            target.midi = !target.main && track.recordingChannels == 0 && track.role.id != "vinhetas";
            target.channels = track.recordingChannels.value_or(2);
            if (target.midi || target.channels == 0)
                target.channels = 2;
            target.bus = target.output || (track.fxJSON &&
                         !instrumentAssets::settings(JSON::parse(text(*track.fxJSON))).empty());
            target.input = track.inputPatch ? std::max(1, track.inputPatch->firstChannel) : 1;
            target.silent = !target.midi && !target.bus && (track.midiInput || !track.inputPatch ||
                !audio.hasRecordingInputs(track.inputPatch->firstChannel, target.channels));
            const auto encoding = recordingEncoding::resolve(track.recordingFormat, advancedFormat, bits, bitrate);
            const auto takeName = allocateName(text(track.name));
            if (!target.midi && !target.silent)
                target.file = mediaDirectory.getChildFile("Stems").getChildFile(takeName + text(encoding.extension));
            target.bits = encoding.bits;
            target.floatingPoint = encoding.floatingPoint;
            target.bitrate = encoding.bitrate;
            target.outputPostFader = track.recordingPostFader.value_or(true);
            target.outputPostFX = track.recordingPostFX.value_or(true);
            // Output taps already contain the chosen stages. Inputs are always dry.
            target.postFader = false;
            target.postFX = false;
            target.gain = (float)track.volume;
            target.mediaDirectory = mediaDirectory;
            target.effects = track.fxJSON ? JSON::parse(text(*track.fxJSON)) : var{};
            if (target.postFX) audio.captureExternalEffects(track.id, target.effects);
            RecordingItem item;
            item.track = track.id;
            item.clip.id = uuid();
            target.clip = item.clip.id;
            item.clip.name = utf8(takeName);
            item.clip.startTime = recordingStart;
            // Start at the actual capture length. A later item must not shrink
            // this take until recording really reaches it.
            item.clip.duration = 1. / audio.sampleRate();
            int lane = ItemLanes(track).count;
            for (const auto &previous : recordingItems) if (previous.track == track.id)
                lane = std::max(lane, previous.clip.recordingLane.value_or(0) + 1);
            item.clip.recordingLane = lane;
            item.preview = std::make_shared<RecordingPreview>(audio.sampleRate(), target.channels);
            target.preview = item.preview;
            previews.push_back(std::move(item));
            targets.push_back(std::move(target));
        }
    double offset = 0;
    if (starting) {
        audio.startTrackRecording(targets, bits, song()->bpm); recordingItems.clear();
        recordingWrapSerial = transport().repeatWrapSerial;
    }
    else offset = audio.changeRecordingTargets(targets, active, bits);
    for (auto &item : previews) {
        item.captureOffset = offset;
        item.clip.startTime = recordingStart + offset;
        if (recordingLoop) {
            const auto [lo,hi] = *recordingLoop;
            if (item.clip.startTime >= hi) item.clip.startTime = lo + std::fmod(item.clip.startTime-lo,hi-lo);
            item.passLimit = hi-item.clip.startTime;
        }
        recordingItems.push_back(std::move(item));
    }
    recordingActiveTracks = std::move(active);
    ++revision;
}
std::optional<Session::RecordingPianoFrame> Session::recordingPianoFrame() const {
    if (!audio.isRecording()) return {};
    const double elapsed = audio.recordedSamples() / audio.sampleRate();
    if (!recordingLoop || elapsed < recordingLoop->second - recordingStart)
        return RecordingPianoFrame{recordingStart + elapsed, elapsed, 0};
    const auto [start,end] = *recordingLoop;
    const double withinPass = std::fmod(elapsed - (end - recordingStart), end - start);
    return RecordingPianoFrame{start + withinPass, elapsed, elapsed - withinPass};
}
// Matches macOS TrackRecording: a take recorded in a cycle ends when Repeat is
// turned off or its range changes; a take started without Repeat ends, kept,
// at the first wrap of a Repeat switched on mid-take. Playback keeps running.
bool Session::stopRecordingAtLoopChange() {
    if (!audio.isRecording()) return false;
    const auto &loop = transport().loop;
    const bool cycleChanged = recordingLoop &&
        (!loop.enabled || loop.start != recordingLoop->first || loop.end != recordingLoop->second);
    const bool wrapped = !recordingLoop && transport().repeatWrapSerial != recordingWrapSerial;
    if (!cycleChanged && !wrapped) return false;
    toggleRecording(false);
    if (wrapped) message = String::fromUTF8("A gravação parou no salto da timeline. O take foi preservado.");
    notify();
    return true;
}
bool Session::extendRecordingLoops() {
    if (!recordingLoop || !audio.isRecording()) return false;
    bool changed = false;
    std::set<RecordingPreview *> handled;
    // The last item for a physical take is the only one that can grow.
    for (size_t i = recordingItems.size(); i-- > 0;) {
        auto last = recordingItems[i];
        if (!handled.insert(last.preview.get()).second) continue;
        const auto seconds = last.preview->frames.load(std::memory_order_acquire) / last.preview->rate;
        while (seconds > last.clip.sourceOffset + last.passLimit + .5 / last.preview->rate) {
            last.clip.sourceOffset += last.passLimit;
            last.clip.id = uuid();
            last.clip.startTime = recordingLoop->first;
            last.clip.duration = 1 / last.preview->rate;
            last.passLimit = recordingLoop->second-recordingLoop->first;
            last.clip.recordingLane = last.clip.recordingLane.value_or(0)+1;
            recordingItems.push_back(last);
            changed = true;
        }
    }
    return changed;
}
void Session::cancelBPMDetection() {
    if (!bpmCancellation) return;
    bpmCancellation->store(true);
    bpmCancellation.reset();
    if (message.startsWith(String::fromUTF8("Detectando BPM"))) message.clear();
}
Session::MarkerHistory Session::markerHistory(const ID &id) const {
    for (const auto &song : project().songs) if (song.id == id) return {id, song.markers};
    throw std::runtime_error("A música foi removida do projeto.");
}
void Session::applyMarkerHistory(const MarkerHistory &state, bool recordHistory) {
    syncClock();
    auto before = markerHistory(state.song);
    auto updated = project();
    for (auto &song : updated.songs) if (song.id == state.song) song.markers = state.markers;
    // Tempo detection adds absolute/global markers; no clip geometry changes.
    // Preserve live plugin instances/state and the decoder graph, also on Undo.
    core.applyProjectEdit(std::move(updated));
    if (song() && song()->id == state.song) audio.refreshTiming(*song());
    publishTransport(false,true);
    if (recordHistory) {
        undoHistory.emplace_back(std::move(before));
        if (undoHistory.size() > 40) undoHistory.erase(undoHistory.begin());
        redoHistory.clear();
    }
    dirty = true;
    notify();
}
void Session::detectSelectionBPM(double start, double end, std::shared_ptr<std::atomic<double>> progress,
                                 std::function<void(String)> result) {
    if (busy || isDetectingBPM() || !song() || !std::isfinite(start) || !std::isfinite(end) || end <= start) return;
    auto lanes = selectionTempo::plan(*song(), {start,end});
    const auto cancelled = std::make_shared<std::atomic<bool>>(false);
    bpmCancellation = cancelled;
    const auto projectID = project().id, songID = song()->id;
    const auto directory = mediaDirectory;
    std::weak_ptr<int> lifetime = alive;
    bpmWorker.addJob([this,lifetime,projectID,songID,directory,lanes=std::move(lanes),cancelled,progress,result=std::move(result)] {
        String output;
        try {
            const auto bpm = selectionTempo::analyse(lanes,directory,*cancelled,*progress);
            output = bpm ? String(*bpm,*bpm == std::round(*bpm) ? 0 : 2) + " BPM"
                         : String("No stable tempo found in the selection.");
        } catch (const std::exception& e) { output = String::fromUTF8(e.what()); }
        MessageManager::callAsync([this,lifetime,projectID,songID,cancelled,result,output] {
            if (lifetime.expired() || bpmCancellation != cancelled) return;
            bpmCancellation.reset();
            if (!cancelled->load() && project().id == projectID && song() && song()->id == songID && result)
                result(localization::translate(output));
        });
    });
}

void Session::detectRegionBPM(std::set<ID> ids) {
    if (busy || isDetectingBPM() || !song() || ids.empty()) return;
    if (audio.isRecording())
        throw std::runtime_error("Conclua a gravação antes de detectar o BPM.");
    const auto sourceSong = *song(); const auto projectID = project().id;
    const auto signature = clickTempo::inputSignature(sourceSong, ids);
    const auto directory = mediaDirectory; const std::weak_ptr<int> lifetime = alive;
    const auto cancelled = std::make_shared<std::atomic<bool>>(false);
    bpmCancellation = cancelled;
    message = localization::translate(String::fromUTF8("Detectando BPM…")); notify();
    // Analysis never owns Session::busy: cursor, selection and Click controls
    // remain interactive, and opening a project does not wait in this queue.
    bpmWorker.addJob([this, sourceSong, signature, projectID, directory, ids, lifetime, cancelled] {
        struct Stamp { File file; int64 size, modified; };
        std::vector<Stamp> sources;
        std::map<ID, std::vector<jaras::TimelineMarker>> detected;
        std::map<std::string, std::vector<clickTempo::Transient>> cached;
        StringArray failures;
        try {
            for (const auto &part : sourceSong.parts) if (ids.count(part.id)) {
                if (lifetime.expired() || cancelled->load()) break;
                try {
                    auto values = clickTempo::markers(sourceSong, part, [&](const auto &file) {
                        auto found = cached.find(file.path);
                        if (found == cached.end()) {
                            const auto path = ProjectCodec::resolveMedia(directory, file.path);
                            if (path.existsAsFile()) sources.push_back({path, path.getSize(), path.getLastModificationTime().toMilliseconds()});
                            found = cached.emplace(file.path, clickTempo::transients(path, cancelled.get())).first;
                        }
                        return found->second;
                    }, cancelled.get());
                    if (cancelled->load()) break;
                    if (values.empty()) failures.add(text(part.name) + String::fromUTF8(": Nenhum andamento estável encontrado na pista Click."));
                    else detected.emplace(part.id, std::move(values));
                } catch (const std::exception &e) {
                    if (!cancelled->load()) failures.add(text(part.name) + ": " + String::fromUTF8(e.what()));
                }
            }
        } catch (const std::exception &e) { failures.add(String::fromUTF8(e.what())); }
        catch (...) { failures.add(String::fromUTF8("Não foi possível concluir a detecção de BPM.")); }
        MessageManager::callAsync([this, lifetime, projectID, songID=sourceSong.id, signature, ids, cancelled,
                                   detected=std::move(detected), sources=std::move(sources), failures] {
            if (lifetime.expired() || bpmCancellation != cancelled) return;
            bpmCancellation.reset();
            if (busy || project().id != projectID || !song() || song()->id != songID) {
                if (message.startsWith(String::fromUTF8("Detectando BPM"))) message.clear();
                notify(); return;
            }
            if (cancelled->load()) { message.clear(); notify(); return; }
            const bool sourceChanged = std::any_of(sources.begin(), sources.end(), [](const auto &source) {
                return !source.file.existsAsFile() || source.file.getSize() != source.size ||
                       source.file.getLastModificationTime().toMilliseconds() != source.modified;
            });
            if (sourceChanged || clickTempo::inputSignature(*song(), ids) != signature) {
                message = String::fromUTF8("A região ou o áudio Click mudou durante a análise. Detecte o BPM novamente.");
                notify(); return;
            }
            // Recording may have started while the worker was analysing.
            if (audio.isRecording()) {
                message = String::fromUTF8("Conclua a gravação e detecte o BPM novamente."); notify(); return;
            }
            try {
                if (!detected.empty()) {
                    auto updated = *song();
                    for (const auto &part : updated.parts)
                        if (auto at = detected.find(part.id); at != detected.end()) clickTempo::insert(updated, part, at->second);
                    applyMarkerHistory({songID, std::move(updated.markers)}, true);
                }
                message = failures.joinIntoString(String::fromUTF8(" · "));
            } catch (const std::exception &e) { message = String::fromUTF8(e.what()); }
            notify();
        });
    });
}
ID Session::duplicatePlaylistRegion(const ID &playlistID, const ID &entryID) {
    if (busy || jaras::projectSync::readOnly() || !song()) return {};
    auto state=project().regionSetlist.value_or(jaras::RegionSetlist{});
    if(state.selectedId!=playlistID)return {};
    for(auto &playlist:state.playlists)if(playlist.id==playlistID && playlist.songId==song()->id && playlist.containsEntry(entryID)) {
        const auto source=playlist.resolvedRegionId(entryID);
        const auto part=std::find_if(song()->parts.begin(),song()->parts.end(),[&](const auto &part){return part.id==source && !part.parentRegionID;});
        if(part==song()->parts.end())return {};
        const auto copy=uuid();
        if(!playlistOccurrences::duplicate(playlist,entryID,copy))return {};
        configureSetlist(std::move(state));return copy;
    }
    return {};
}
void Session::configureSetlist(jaras::RegionSetlist state) {
    if (jaras::projectSync::readOnly() || busy) return;
    applySetlistHistory({std::move(state)}, true);
}
void Session::applySetlistHistory(const SetlistHistory &state, bool recordHistory) {
    syncClock();
    SetlistHistory before{project().regionSetlist};
    const auto beforeTransport=transport();
    core.configureRegionSetlist(state.state.value_or(jaras::RegionSetlist{}));
    if (!state.state) { auto p=project(); p.regionSetlist.reset(); core.applyProjectEdit(std::move(p)); }
    const auto exclusive=[](const auto &value) { return value && value->subplayExclusiveTrackIDs
        ? *value->subplayExclusiveTrackIDs : std::vector<ID>{}; };
    const bool mixerRoutingChanged=exclusive(before.state)!=exclusive(project().regionSetlist);
    if (recordHistory) {
        undoHistory.emplace_back(std::move(before));
        if (undoHistory.size()>40) undoHistory.erase(undoHistory.begin());
        redoHistory.clear();
    }
    if(song() && mixerRoutingChanged) audio.setMixer(project(),*song());
    const auto &afterTransport=transport();
    const bool sameHeads=beforeTransport.songId==afterTransport.songId &&
        beforeTransport.position==afterTransport.position && beforeTransport.playing==afterTransport.playing &&
        (beforeTransport.subPlay.position==afterTransport.subPlay.position ||
         (!beforeTransport.subPlay.playing && !afterTransport.subPlay.playing)) &&
        beforeTransport.subPlay.playing==afterTransport.subPlay.playing;
    // Playlist membership, selection and Stop/Auto policies update routing;
    // they do not replay the last UI-clock snapshot on the audio callback.
    dirty=true; publishTransport(sameHeads,sameHeads); ++revision;
    if (setlistChanged) setlistChanged(); else if (changed) changed();
}
void Session::moveMarker(const ID &id, double position) {
    if (jaras::projectSync::readOnly() || busy || !song() || !song()->markers) return;
    const auto at=std::find_if(song()->markers->begin(),song()->markers->end(),[&](const auto &m){return m.id==id;});
    if(at==song()->markers->end() || at->position==position) return;
    auto moved=*at; moved.position=position;
    auto before=markerHistory(song()->id);
    syncClock(); core.setMarkers({moved},{},false);
    audio.refreshTiming(*song()); publishTransport(false,true);
    undoHistory.emplace_back(std::move(before));
    if(undoHistory.size()>40) undoHistory.erase(undoHistory.begin());
    redoHistory.clear(); dirty=true; notify();
}
std::vector<ID> Session::duplicateTracks(const std::set<ID> &targets, const var *copiedDocument,
                                       const std::map<ID, ID> &insertingAfter, std::map<ID, ID> *createdMapping) {
    if (busy || !song() || targets.empty()) return {};
    const auto result = trackEditing::duplicateDocument(snapshot(), song()->id, targets, uuid, copiedDocument, insertingAfter);
    if (result.trackIDs.empty()) return {};
    edit([&](jaras::Project &p) { p = ProjectCodec::decode(result.document); });
    original = result.document;
    notify();
    if (createdMapping) *createdMapping = result.trackIDMap;
    return result.trackIDs;
}
void Session::setTrackInputMonitoring(const ID &id, bool enabled) {
    if (busy || id.empty()) return;
    editTrackSettings([&](jaras::Project &project) {
        for (auto &song : project.songs) {
            const auto pair = withLinkedPartners(song, {id});
            for (auto &track : song.tracks)
                if (pair.count(track.id) && jaras::fixedTrackName(track.role).empty() && !track.receivesMain()) {
                    track.recordingMonitoring = track.monitorsRecording();
                    track.inputMonitoring = enabled;
                }
        }
    });
}
void Session::resizeItem(const ID &id, double start, double end) {
    resizeItems({{id, {start, end}}});
}
void Session::resizeItems(const std::map<ID, std::pair<double, double>> &frames) {
    if (frames.empty() || jaras::projectSync::readOnly() || busy || !song()) return;
    if (audio.isRecording())
        throw std::runtime_error("Conclua a gravação antes de alterar a estrutura do projeto.");
    syncClock();
    std::map<ID, double> durations;
    for (const auto &track : song()->tracks) for (const auto &clip : track.clips) {
        if (!frames.count(clip.id) || clip.midi || clip.loopLength) continue;
        const auto source = clip.audioFile ? clip.audioFile : track.audioFile;
        if (!source) continue;
        const auto file = ProjectCodec::resolveMedia(mediaDirectory, source->path);
        if (file.hasFileExtension("png;jpg;jpeg;gif;heic;heif;tif;tiff;bmp;webp;avif")) continue;
        try {
            AudioFormatManager formats;
            registerAudioFormats(formats);
            if (auto reader = std::unique_ptr<AudioFormatReader>(formats.createReaderFor(file)))
                durations[clip.id] = double(reader->lengthInSamples) / reader->sampleRate;
            else durations[clip.id] = inspectMediaSource(file).duration;
        } catch (...) {} // Missing media retains its existing editable geometry.
    }
    const auto resize = [&](jaras::Project &project) {
        for (const auto &[id, edges] : frames) {
            const auto duration = durations.find(id);
            clipEditing::resize(project, id, edges.first, edges.second,
                duration == durations.end() ? std::nullopt : std::optional<double>(duration->second));
        }
    };
    if (frames.size() > 1) {
        editTimeline(resize);
        return;
    }
    auto project = core.project();
    resize(project);
    if (timelineGrid::changesLockedGeometry(core.project(), project))
        throw std::runtime_error("Desbloqueie o cadeado para mover ou redimensionar itens, regiões e marcadores.");
    commitItemTiming(std::move(project), frames.begin()->first, true);
}
void Session::resizeSharedItemBoundary(const ID &left,const ID &right,double position,std::optional<double> leftSource,std::optional<double> rightSource) {
    editTimeline([&](jaras::Project &project) {
        for(auto &song:project.songs)for(auto &track:song.tracks) {
            auto a=std::find_if(track.clips.begin(),track.clips.end(),[&](const auto &c){return c.id==left;});
            auto b=std::find_if(track.clips.begin(),track.clips.end(),[&](const auto &c){return c.id==right;});
            if(a==track.clips.end()||b==track.clips.end())continue;
            const auto pair=clipEditing::sharedBoundary(song,track,*a,*b,position,leftSource,rightSource);
            if(!pair)throw std::runtime_error("Os itens não compartilham mais a mesma borda.");
            auto remaining=track;remaining.clips.erase(std::remove_if(remaining.clips.begin(),remaining.clips.end(),[&](const auto &c){return c.id==left||c.id==right;}),remaining.clips.end());
            clipEditing::requireSpace(remaining,pair->first,pair->first.startTime,pair->first.startTime+pair->first.duration);
            clipEditing::requireSpace(remaining,pair->second,pair->second.startTime,pair->second.startTime+pair->second.duration);
            *a=pair->first;*b=pair->second;return;
        }
        throw std::runtime_error("Os itens não existem mais na mesma pista.");
    });
}
void Session::resizeTeleprompterBoundary(const std::set<ID> &selected,const ID &left,const ID &right,double position) {
    edit([&](jaras::Project &project) {
        for(auto &song:project.songs)for(auto &track:song.tracks) {
            if(auto result=jaras::teleprompterBoundary(track,selected,left,right,position)) {
                for(auto &clip:track.clips)for(const auto &changed:*result)if(clip.id==changed.id){clip=changed;break;}
                return;
            }
        }
        throw std::runtime_error("Selecione textos adjacentes na mesma pista de teleprompter.");
    },false);
}
Session::ItemTimingHistory Session::itemTimingHistory(const ID &id) const {
    for (const auto &song : project().songs) for (const auto &track : song.tracks)
        for (const auto &clip : track.clips) if (clip.id == id) return {song.id, clip, song.duration};
    throw std::runtime_error("O item não existe mais.");
}
void Session::applyItemTiming(const ItemTimingHistory &history, bool recordHistory) {
    syncClock();
    auto project = core.project();
    for (auto &song : project.songs) if (song.id == history.song)
        for (auto &track : song.tracks) for (auto &clip : track.clips) if (clip.id == history.clip.id) {
            const auto &saved = history.clip;
            clip.startTime = saved.startTime; clip.duration = saved.duration;
            clip.sourceOffset = saved.sourceOffset; clip.loopStart = saved.loopStart; clip.loopLength = saved.loopLength;
            clip.timecodeStartOffset = saved.timecodeStartOffset; clip.timecodeEndOffset = saved.timecodeEndOffset;
            song.duration = history.songDuration;
        }
    commitItemTiming(std::move(project), history.clip.id, recordHistory);
}
void Session::commitItemTiming(jaras::Project project, const ID &id, bool recordHistory) {
    const auto before = itemTimingHistory(id);
    auto next = core;
    // Run the same ownership/timecode normalization and validation as any edit
    // before publishing timing to the live graph.
    next.applyProjectEdit(std::move(project));
    const auto *updated = next.currentSong();
    if (!updated) return;
    const jaras::AudioClip *item = nullptr;
    for (const auto &track : updated->tracks)
        for (const auto &clip : track.clips) if (clip.id == id) item = &clip;
    if (!item) throw std::runtime_error("O item não existe mais.");
    audio.refreshItemTiming(*updated, *item);
    // Do not call prepare() or publishTransport(): neither transport head nor
    // an unrelated reader, instrument, FX instance or delay history changed.
    core.applyProjectEdit(next.project());
    if (recordHistory) {
        undoHistory.emplace_back(before);
        if (undoHistory.size() > 40) undoHistory.erase(undoHistory.begin());
        redoHistory.clear();
    }
    dirty = true;
    if (song()) audio.refreshARATimelines(*song());
    notify();
}
Session::TrackHierarchyHistory Session::trackHierarchyHistory(const ID &id) const {
    TrackHierarchyHistory result;result.song=id;
    for(const auto &song:project().songs)if(song.id==id)for(const auto &t:song.tracks)
        result.rows.push_back({t.id,t.parentTrackID,t.patch,t.secondaryPatch,t.outputs});
    return result;
}
void Session::editTrackHierarchy(const ID &id,const std::function<void(jaras::Song &)> &change) {
    if(busy||jaras::projectSync::readOnly())return;
    if(audio.isRecording())throw std::runtime_error("Conclua a gravação antes de mover pistas.");
    auto p=project();
    for(auto &song:p.songs)if(song.id==id){
        change(song);
        TrackHierarchyHistory result;result.song=id;
        for(const auto &t:song.tracks)result.rows.push_back({t.id,t.parentTrackID,t.patch,t.secondaryPatch,t.outputs});
        applyTrackHierarchy(result,true);return;
    }
}
void Session::applyTrackHierarchy(const TrackHierarchyHistory &history,bool recordHistory) {
    const auto before=trackHierarchyHistory(history.song);auto p=project();
    for(auto &song:p.songs)if(song.id==history.song){
        if(song.tracks.size()!=history.rows.size())throw std::runtime_error("Track hierarchy changed.");
        std::vector<jaras::Track> ordered;ordered.reserve(song.tracks.size());std::set<ID> seen;
        for(const auto &row:history.rows){
            auto found=std::find_if(song.tracks.begin(),song.tracks.end(),[&](const auto &t){return t.id==row.id;});
            if(found==song.tracks.end()||!seen.insert(row.id).second)throw std::runtime_error("Track hierarchy changed.");
            auto track=std::move(*found);track.parentTrackID=row.parent;track.patch=row.patch;track.secondaryPatch=row.secondary;track.outputs=row.outputs;
            ordered.push_back(std::move(track));
        }
        song.tracks=std::move(ordered);
    }
    syncClock();auto next=core;next.applyProjectEdit(std::move(p));
    bool prepared=true;
    if(next.currentSong()&&next.currentSong()->id==history.song)
        prepared=!graphCancellation&&audio.refreshTrackRouting(*next.currentSong());
    core.applyProjectEdit(next.project());
    if(!prepared)prepareLiveGraph();
    if(recordHistory){undoHistory.emplace_back(before);if(undoHistory.size()>40)undoHistory.erase(undoHistory.begin());redoHistory.clear();}
    dirty=true;notify();
}
void Session::editTimeline(const std::function<void(jaras::Project &)> &change, bool allowTimingEdit) {
    if (busy || jaras::projectSync::readOnly()) return;
    if (audio.isRecording()) throw std::runtime_error("Conclua a gravação antes de alterar a estrutura do projeto.");
    auto updated = project();
    change(updated);
    if (!allowTimingEdit && timelineGrid::changesLockedGeometry(project(), updated))
        throw std::runtime_error("Desbloqueie o cadeado para alterar regiões e marcadores.");
    applyTimelineHistory({std::move(updated)}, true);
}
void Session::editTrackSettings(const std::function<void(jaras::Project &)> &change, bool routing) {
    if (busy || jaras::projectSync::readOnly()) return;
    if (routing && audio.isRecording()) throw std::runtime_error("Conclua a gravação antes de alterar o roteamento.");
    auto updated = project(); change(updated);
    applyTimelineHistory({std::move(updated), false, false, true, routing}, true);
}
void Session::editOutputRouting(const std::function<void(jaras::Project &)> &change) {
    if (busy || jaras::projectSync::readOnly()) return;
    if (audio.isRecording()) throw std::runtime_error("Conclua a gravação antes de alterar o roteamento.");
    auto updated = project();
    change(updated);
    applyTimelineHistory({std::move(updated), false, false, true, true, true}, true);
}
void Session::refreshStemPreferences() {
    if (song()) prepareLiveGraph();
    notify();
}
void Session::refreshProjectionAudio() {
    if (song() && std::any_of(song()->tracks.begin(), song()->tracks.end(), [](const auto &track) {
            const bool trackMediaIsProjection = track.audioFile && projectionMediaPath(track.audioFile->path);
            return std::any_of(track.clips.begin(), track.clips.end(), [&](const auto &clip) {
                return projectionMedia(clip) || (!clip.audioFile && trackMediaIsProjection);
            });
        }))
        prepareLiveGraph();
}
void Session::editItemControls(const std::function<void(jaras::Project &)> &change) {
    if (busy || jaras::projectSync::readOnly()) return;
    auto updated = project();
    change(updated);
    if (timelineGrid::changesLockedGeometry(project(), updated)) return;
    applyTimelineHistory({std::move(updated),false,true}, true);
}
void Session::applyTimelineHistory(const TimelineHistory &state, bool recordHistory) {
    if (state.tempo) {
        syncClock();
        auto before = core.timingSnapshot();
        const auto previous = std::find_if(before.songs.begin(), before.songs.end(), [&](const auto& s) { return song() && s.id == song()->id; });
        core.restoreTimingSnapshot(state.project);
        if (song() && previous != before.songs.end()) {
            if (graphCancellation) prepareLiveGraph();
            else { audio.refreshTempo(*previous, *song()); publishTransport(true, true); }
        }
        if (recordHistory) {
            undoHistory.emplace_back(TimelineHistory{std::move(before), true});
            if (undoHistory.size() > 40) undoHistory.pop_front();
            redoHistory.clear();
        }
        dirty = true; notifyTiming(true); return;
    }
    jaras::validate(state.project);
    syncClock();
    TimelineHistory before{project(), state.tempo, state.itemControls, state.mixerControls, state.routingControls, state.outputRouting};
    const auto oldSong = song() ? std::optional<jaras::Song>(*song()) : std::nullopt;
    core.applyProjectEdit(state.project);
    if (song()) {
        if (state.mixerControls) {
            if (state.outputRouting && !graphCancellation) {
                try {
                    if (!audio.refreshTrackRouting(*song(), &project())) prepareLiveGraph();
                } catch (...) {
                    core.applyProjectEdit(std::move(before.project));
                    throw;
                }
            } else if (state.routingControls || graphCancellation) prepareLiveGraph();
            else { audio.setMixer(project(), *song()); updateRecordArms(); }
        } else if (state.itemControls && !graphCancellation && oldSong) {
            bool muteChanged = false;
            std::map<ID,const jaras::AudioClip*> previous;
            for(const auto &track:oldSong->tracks)for(const auto &clip:track.clips)previous.emplace(clip.id,&clip);
            for(const auto &track:song()->tracks)for(const auto &clip:track.clips) {
                const auto found=previous.find(clip.id);if(found==previous.end())continue;
                const auto &old=*found->second;
                if(std::tie(old.gain,old.pan,old.muted,old.phaseInverted,old.normalizationGain,old.fxBypassed,
                            old.fadeIn,old.fadeOut,old.fadeInCurve,old.fadeInSCurve,old.fadeOutCurve,old.fadeOutSCurve)==
                   std::tie(clip.gain,clip.pan,clip.muted,clip.phaseInverted,clip.normalizationGain,clip.fxBypassed,
                            clip.fadeIn,clip.fadeOut,clip.fadeInCurve,clip.fadeInSCurve,clip.fadeOutCurve,clip.fadeOutSCurve))continue;
                muteChanged = muteChanged || old.muted != clip.muted;
                if(clip.midi && !clip.frozenMIDI.value_or(false))audio.previewMIDIItem(*song(),clip);
                else audio.setItemControls(clip);
            }
            if (muteChanged) audio.refreshOverlapEnvelopes(*song());
        } else if (graphCancellation) prepareLiveGraph();
        else if (state.tempo && oldSong) {
            audio.refreshTempo(*oldSong, *song());
            publishTransport(true, true);
        } else {
            // A moved/trimmed item on its existing track keeps its reader and
            // FX. Refresh only its time mapping before reconciling presence.
            if(oldSong) {
                std::map<ID,std::pair<ID,const jaras::AudioClip*>> previous;
                for(const auto &track:oldSong->tracks)for(const auto &clip:track.clips)
                    previous.emplace(clip.id,std::make_pair(track.id,&clip));
                for(const auto &track:song()->tracks)for(const auto &clip:track.clips) {
                    const auto found=previous.find(clip.id);
                    if(found==previous.end() || found->second.first!=track.id)continue;
                    const auto &old=*found->second.second;
                    if(std::tie(old.startTime,old.duration,old.sourceOffset,old.playbackRate,old.loopStart,old.loopLength)!=
                       std::tie(clip.startTime,clip.duration,clip.sourceOffset,clip.playbackRate,clip.loopStart,clip.loopLength) ||
                       old.elasticPoints != clip.elasticPoints || old.elasticSourceScale != clip.elasticSourceScale)
                        audio.refreshItemTiming(*song(),clip);
                }
            }
            // Pistas apagadas (ou novas e vazias) saem/entram sem reconstruir o grafo.
            const bool trackSetChanged = audio.refreshTrackSet(*song(), &project());
            if (audio.refreshItemPresence(*song())) {
                if (trackSetChanged) { audio.setMixer(project(), *song()); updateRecordArms(); }
                audio.refreshTiming(*song());
                // A document edit does not seek either running head. The
                // callback can advance while the item/region mapping is being
                // prepared; republishing the core's sampled position here
                // replays that elapsed audio on mouse-up (also for text/video).
                publishTransport(false, true);
            } else prepareLiveGraph();
        }
    }
    if (recordHistory) {
        undoHistory.emplace_back(std::move(before));
        if (undoHistory.size() > 40) undoHistory.erase(undoHistory.begin());
        redoHistory.clear();
    }
    dirty = true;
    if (song()) audio.refreshARATimelines(*song());
    if (state.mixerControls) notifyMixer(); else notify();
}
void Session::edit(const std::function<void(jaras::Project &)> &change, bool rebuild, bool allowTimingEdit, bool regionOperation) {
    if (jaras::projectSync::readOnly()) return;
    if (busy)
        return;
    if (rebuild && audio.isRecording())
        throw std::runtime_error("Conclua a gravação antes de alterar a estrutura do projeto.");
    syncClock();
        auto before = snapshot();
    auto p = ProjectCodec::decode(before);
    change(p);
    const bool lockingItemMix = (p.effectiveTimelineLocks() & ~project().effectiveTimelineLocks() &
        (jaras::TimelineLocks::itemVolume | jaras::TimelineLocks::itemPan | jaras::TimelineLocks::itemMute)) != 0;
    if (!allowTimingEdit && timelineGrid::changesLockedGeometry(project(), p, regionOperation))
        throw std::runtime_error("Desbloqueie o cadeado para mover ou redimensionar itens, regiões e marcadores.");
    jaras::validate(p);
    const auto beforeMedia = mediaCleanup::references(project()),
               afterMedia = mediaCleanup::references(p);
    observedMedia.insert(beforeMedia.begin(), beforeMedia.end());
    observedMedia.insert(afterMedia.begin(), afterMedia.end());
    core.applyProjectEdit(std::move(p));
    audio.setLoopMixer(transport().multiLoop);
    undoHistory.push_back(before);
    if (undoHistory.size() > 40)
        undoHistory.erase(undoHistory.begin());
    redoHistory.clear();
    dirty = true;
    if (rebuild)
        prepare();
    else if (song()) {
        audio.setMixer(project(), *song());
        if (lockingItemMix) for (const auto &track : song()->tracks) for (const auto &clip : track.clips) {
            if (clip.midi) audio.previewMIDIItem(*song(), clip);
            else audio.setItemControls(clip);
        }
    }
    notify();
}
Session::TrackHeightHistory Session::applyTrackHeights(const TrackHeightHistory& entry) {
    for (const auto& grid : project().songs) if (grid.id == entry.song) {
        std::map<ID,double> existing;
        for (const auto& row : grid.tracks) if (auto it=entry.scales.find(row.id); it!=entry.scales.end()) existing.insert(*it);
        return {entry.song,core.setTrackHeights(entry.song,existing)};
    }
    return {entry.song,{}};
}
void Session::notifyTrackHeight() {
    dirty = true;
    ++revision;
    if (trackHeightChanged) trackHeightChanged();
    else if (changed) changed();
}
void Session::setSelectedTrackHeights(const ID& songID, const std::map<ID,double>& scales, bool continueGesture) {
    if (scales.empty() || busy || jaras::projectSync::readOnly() || !song() || song()->id != songID) return;
    auto previous=core.setTrackHeights(songID,scales);
    if (previous.empty()) return;
    if (continueGesture && !undoHistory.empty() && undoHistory.back().heights && undoHistory.back().heights->song==songID) {
        auto& original=undoHistory.back().heights->scales;
        original.insert(previous.begin(),previous.end());
    } else {
        undoHistory.emplace_back(TrackHeightHistory{songID,std::move(previous)});
        if (undoHistory.size()>40) undoHistory.pop_front();
    }
    redoHistory.clear();
    notifyTrackHeight();
}
void Session::setTrackHeight(const ID& songID, const std::optional<ID>& track, double scale) {
    const auto* grid = song();
    if (busy || jaras::projectSync::readOnly() || !grid || grid->id != songID) return;
    TrackHeightHistory previous{songID, {}};
    for (const auto& row : grid->tracks) {
        if ((!track || row.id == *track) && row.heightScale != (scale == 1 ? std::nullopt : std::optional<double>(scale)))
            previous.scales.emplace(row.id, row.heightScale.value_or(1.));
    }
    if (previous.scales.empty()) return;
    core.setTrackHeight(songID, track, scale);
    undoHistory.emplace_back(std::move(previous));
    if (undoHistory.size() > 40) undoHistory.pop_front();
    redoHistory.clear();
    notifyTrackHeight();
}
Session::TrackMixerComponentsHistory Session::applyTrackMixerComponents(const TrackMixerComponentsHistory &entry) {
    return {entry.song, core.setTrackMixerComponents(entry.song, entry.masks)};
}
void Session::notifyTrackMixerComponents() {
    dirty = true;
    ++revision;
    if (trackMixerComponentsChanged) trackMixerComponentsChanged();
    else if (changed) changed();
}
void Session::restoreTrackColors(TrackColorHistory& entry) {
    core.exchangeTrackColors(entry.song, entry.colors);
    dirty = true;
}
void Session::randomizeTrackColors(const std::set<ID>& targets) {
    if (busy || jaras::projectSync::readOnly() || !song() || targets.empty()) return;
    TrackColorHistory entry{song()->id, core.randomTrackColors(song()->id, targets)};
    if (entry.colors.empty()) return;
    restoreTrackColors(entry);
    undoHistory.emplace_back(std::move(entry));
    if (undoHistory.size() > 40) undoHistory.pop_front();
    redoHistory.clear();
    notifyMixer();
}
void Session::setTrackMixerComponents(const std::map<ID, int> &masks) {
    if (busy || jaras::projectSync::readOnly() || !song() || masks.empty()) return;
    auto previous = applyTrackMixerComponents({song()->id, masks});
    if (previous.masks.empty()) return;
    undoHistory.emplace_back(std::move(previous));
    if (undoHistory.size() > 40) undoHistory.pop_front();
    redoHistory.clear();
    notifyTrackMixerComponents();
}
void Session::setTrackInstrumentIcon(const std::set<ID> &ids, std::optional<std::string> icon) {
    if (busy || jaras::projectSync::readOnly() || ids.empty() || icon == jaras::Track::groupInstrumentIconID) return;
    if (icon && icon->empty()) icon.reset();
    auto p = project();
    std::set<ID> updatedIcons;
    for (auto &song : p.songs) {
        for (size_t index = 0; index < song.tracks.size(); ++index) {
            auto &track = song.tracks[index];
            if (ids.count(track.id) && !trackTree::isGroupMain(song, index) && track.instrumentIcon != icon) {
                track.instrumentIcon = icon;
                updatedIcons.insert(track.id);
            }
        }
    }
    if (updatedIcons.empty()) return;
    syncClock();core.applyProjectEdit(std::move(p));
    // Icons are project metadata outside Undo, including existing redo snapshots.
    auto rebase=[&](auto &history) {
        for(auto &entry:history) {
            if(entry.timeline)
                for(auto &song:entry.timeline->project.songs) for(auto &track:song.tracks)
                    if(updatedIcons.count(track.id)) track.instrumentIcon=icon;
            if(entry.project.isObject()) {
                entry.project=entry.project.clone();
                for(auto song:list(get(entry.project,"songs"))) for(auto track:list(get(song,"tracks")))
                    if(updatedIcons.count(utf8(str(track,"id")))) {
                        if(icon) put(track,"instrumentIcon",text(*icon));
                        else if(auto *object=track.getDynamicObject()) object->removeProperty("instrumentIcon");
                    }
            }
        }
    };
    rebase(undoHistory);rebase(redoHistory);
    dirty=true;notify();
}
std::optional<int> Session::firstAvailableMIDIInputSlot() {
    if (inspection) return std::nullopt;
    const auto devices = MidiInput::getAvailableDevices();
    if (devices.isEmpty()) return std::nullopt;
    Appearance preferences;
    int free = 0;
    for (int slot = 1; slot <= 6; ++slot) {
        const auto key = "catlive.midi.slot" + String(slot);
        const auto saved = preferences.value(key).toString();
        if (saved.isEmpty() && !free) free = slot;
        const auto identifier = midiDeviceCompatibility::resolve(saved, true);
        if (identifier.isNotEmpty() && std::any_of(devices.begin(), devices.end(), [&](const auto &device) {
                return device.identifier == identifier;
            })) return slot;
    }
    if (!free) return std::nullopt;
    const auto identifier = devices.getFirst().identifier;
    if (!preferences.set("catlive.midi.slot" + String(free), identifier).wasOk()) return std::nullopt;
    audio.setMIDISlot(free - 1, identifier);
    return free;
}

void Session::configureEffects(const ID &id, const var &settings) {
    if (jaras::projectSync::readOnly()) return;
    configureEffects(std::map<ID, var>{{id, settings}});
}
std::map<ID, var> Session::currentEffects(const std::map<ID, var> &targets, bool capturingRemoval) const {
    std::map<ID, var> result;
    for (const auto &[id, ignored] : targets) {
        if (id.empty()) result[id] = project().masterFXJSON ? JSON::parse(text(*project().masterFXJSON)) : var();
        else for (const auto &song : project().songs) for (const auto &track : song.tracks) {
            if (track.id == id) result[id] = track.fxJSON ? JSON::parse(text(*track.fxJSON)) : var();
            for (const auto &clip : track.clips)
                if (clip.id == id) result[id] = clip.fxJSON ? JSON::parse(text(*clip.fxJSON)) : var();
        }
    }
    for (auto &[id, settings] : result) {
        StringArray skip;
        if (capturingRemoval) {
            const auto retained = list(get(targets.at(id), "inserted"));
            for (const auto &plugin : list(get(settings, "externalPlugins"))) {
                const auto key = "External:" + str(plugin, "id");
                if ((VST3Catalog::isARA(plugin) || str(plugin,"araState").isNotEmpty()) && !retained.contains(var(key)))
                    skip.add(key);
            }
        }
        audio.captureExternalEffects(id, settings, skip);
    }
    return result;
}
void Session::configureEffects(const std::map<ID, var> &changes) {
    if (jaras::projectSync::readOnly()) return;
    auto live=changes;
    for(auto &[id,settings]:live){settings=settings.clone();fxchain::maintainStripBypass(settings);audio.captureExternalEffects(id,settings);}
    applyEffects(live, true);
}
bool Session::applyExternalEffectPreset(const ID &id, const String &effect, const var &preset) {
    if (busy || jaras::projectSync::readOnly() || !effect.startsWith("External:")) return false;
    auto captured = currentEffects({{id, var()}});
    const auto target = captured.find(id);
    if (target == captured.end() || !list(get(target->second, "inserted")).contains(var(effect))) return false;
    for (auto plugin : list(get(target->second, "externalPlugins"))) {
        if (effect != "External:" + str(plugin, "id")) continue;
        fxpresets::apply("External", plugin, preset);
        applyEffects(captured, true);
        return true;
    }
    return false;
}
namespace {
String insertEffectCopy(var &result, const var &original, const String &effect,
                        const String &before, bool master, bool preserveStripBypass = false) {
    auto chain = list(get(result, "inserted"));
    if (!list(get(original, "inserted")).contains(var(effect)) ||
        (before.isNotEmpty() && !chain.contains(var(before)))) return {};
    String key;
    for (auto plugin : list(get(original, "externalPlugins"))) {
        if ("External:" + str(plugin, "id") != effect) continue;
        if (fxschema::usesARA(plugin) && !fxschema::araEffects(result).isEmpty())
            throw std::runtime_error("This FX chain already has an ARA2 plug-in");
        plugin = plugin.clone(); put(plugin, "id", text(uuid()));
        auto plugins = list(get(result, "externalPlugins")); plugins.add(plugin); put(result, "externalPlugins", plugins);
        key = "External:" + str(plugin, "id"); break;
    }
    if (key.isEmpty()) {
        String kind = effect; var parameters = original;
        for (const auto &instance : list(get(original, "instances"))) {
            if (effect != "Native:" + str(instance, "id") && effect != "Instance:" + str(instance, "id")) continue;
            kind = str(instance, "kind"); parameters = get(instance, "settings"); break;
        }
        if (master && (kind == "Instruments" || kind == "Wave LFO")) return {};
        auto isolated = fxschema::defaults();
        if (kind == "Wave LFO" || kind == "CatStemSeparation 5") {
            if (chain.contains(var(kind)))
                throw std::runtime_error(utf8(String::fromUTF8("Esta pista já possui ") + kind + "."));
            for (const auto &property : fxpresets::fields(kind))
                if (!get(parameters, Identifier(property)).isVoid())
                    put(result, Identifier(property), get(parameters, Identifier(property)).clone());
            key = kind;
        } else {
            if (fxpresets::fields(kind).isEmpty()) return {};
            for (const auto &property : fxpresets::fields(kind))
                if (!get(parameters, Identifier(property)).isVoid()) put(isolated, Identifier(property), get(parameters, Identifier(property)).clone());
            put(isolated, "inserted", Array<var>{kind});
            auto instance = object(); const auto identifier = text(uuid());
            put(instance, "id", identifier); put(instance, "kind", kind); put(instance, "settings", isolated);
            auto instances = list(get(result, "instances")); instances.add(instance); put(result, "instances", instances);
            key = "Native:" + identifier;
        }
    }
    chain.insert(key == "Wave LFO" ? 0 : before.isEmpty() ? chain.size() : chain.indexOf(var(before)), key);
    put(result, "inserted", chain);
    fxschema::pinARA(result);
    if (preserveStripBypass && fxchain::stripBypassed(original))
        fxchain::setEnabled(result, key, list(get(original, "mixerBypassRestore")).contains(var(effect)));
    return key;
}
bool mixerFXTrack(const jaras::Song *song, const ID &id) {
    return song && std::any_of(song->tracks.begin(), song->tracks.end(), [&](const auto &track) {
        return track.id == id && track.supportsMixerComponents();
    });
}
}
String Session::copyEffect(const ID &source, const String &effect, const ID &destination, const String &before) {
    if (busy || !song()) return {};
    const auto valid = [&](const ID &id) {
        return id.empty() || std::any_of(song()->tracks.begin(), song()->tracks.end(), [&](const auto &track) {
            return track.id == id && jaras::fixedTrackName(track.role).empty();
        });
    };
    if (!valid(source) || !valid(destination)) return {};
    // Read the live VST3 component and controller state before cloning it.
    const auto captured = currentEffects({{source, var()}, {destination, var()}});
    auto result = captured.at(destination).clone();
    if (!result.isObject()) result = fxschema::defaults();
    const auto key = insertEffectCopy(result, captured.at(source), effect, before, destination.empty());
    if (key.isNotEmpty()) configureEffects(destination, result);
    return key;
}
void Session::copyMixerFX(const ID &source) {
    if (busy || jaras::projectSync::readOnly() || !mixerFXTrack(song(), source)) return;
    const auto captured = currentEffects({{source, var()}}).at(source);
    const auto chain = list(get(captured, "inserted"));
    if (std::any_of(chain.begin(), chain.end(), [](const var &key) { return key.toString() != "CatStemSeparation 5"; }))
        mixerFXClipboard = std::make_pair(project().id, captured);
}
void Session::pasteMixerFX(const ID &destination) {
    if (busy || jaras::projectSync::readOnly() || !mixerFXClipboard ||
        mixerFXClipboard->first != project().id || !mixerFXTrack(song(), destination)) return;
    const auto &copied = mixerFXClipboard->second;
    const auto ara = fxschema::araEffects(copied);
    auto result = currentEffects({{destination, var()}}).at(destination);
    if (!result.isObject()) result = fxschema::defaults();
    for (const auto &effect : list(get(copied, "inserted"))) {
        const auto key = effect.toString();
        if (key == "CatStemSeparation 5") continue;
        if (ara.contains(key) && !fxschema::araEffects(result).isEmpty()) continue;
        if (insertEffectCopy(result, copied, key, {}, false, true).isEmpty())
            throw std::runtime_error(utf8(String::fromUTF8("Não foi possível copiar o efeito ") + key + "."));
    }
    configureEffects(destination, result);
}
String Session::insertLibraryEffect(const ID &destination, const String &identity, const String &presetID,
                                    const String &before, bool itemTarget) {
    if (busy || !song() || jaras::projectSync::readOnly()) return {};
    const bool araInsert = identity.startsWith("ara2:");
    if (araInsert && !itemTarget) return {};
    const auto track = std::find_if(song()->tracks.begin(), song()->tracks.end(), [&](const auto &value) {
        return value.id == destination && jaras::fixedTrackName(value.role).empty();
    });
    if (itemTarget) {
        const bool valid = std::any_of(song()->tracks.begin(), song()->tracks.end(), [&](const auto &row) {
            return std::any_of(row.clips.begin(), row.clips.end(), [&](const auto &clip) {
                return clip.id == destination && (!araInsert || (jaras::fixedTrackName(row.role).empty() &&
                    !clip.midi && !clip.text && (clip.audioFile || row.audioFile) && !projectionMedia(clip)));
            });
        });
        if (!valid) return {};
    } else if (!destination.empty() && track == song()->tracks.end()) return {};
    const bool vinhetas = !itemTarget && track != song()->tracks.end() && track->role.id == "vinhetas";
    auto result = currentEffects({{destination, var()}}).at(destination);
    if (!result.isObject()) result = fxschema::defaults();
    auto chain = list(get(result, "inserted"));
    const int index = before.isEmpty() ? chain.size() : chain.indexOf(var(before));
    if (index < 0) return {};
    var preset;
    if (!araInsert) {
        const auto presets = fxpresets::Store().read();
        const auto selected = presetID.isNotEmpty() ? presetID : str(get(presets, "defaults"), Identifier(identity));
        if (selected.isNotEmpty()) {
            for (const auto &entry : fxpresets::Store::entries(presets, identity))
                if (str(entry, "id") == selected) { preset = entry; break; }
            if (preset.isVoid()) throw std::runtime_error("Preset not found for this plugin.");
        }
    }
    String key;
    if (identity.startsWith("vst3:") || araInsert) {
        var plugin;
        for (const auto &entry : VST3Catalog::shared().plugins)
            if (str(entry, "classID").equalsIgnoreCase(identity.substring(5))) { plugin = entry.clone(); break; }
        if (!plugin.isObject()) throw std::runtime_error("The VST3 plugin is unavailable.");
        if (VST3Catalog::isARA(plugin) != araInsert) return {};
        if (araInsert) {
            for (const auto &existing : list(get(result, "externalPlugins"))) {
                const auto existingKey = "External:" + str(existing, "id");
                if (VST3Catalog::isARA(existing) && chain.contains(var(existingKey)))
                    return str(existing, "classID").equalsIgnoreCase(str(plugin, "classID")) ? existingKey : String{};
            }
            put(plugin, "supportsARA", true);
        }
        if (str(plugin, "category").containsIgnoreCase("Instrument") && vinhetas) return {};
        put(plugin, "id", text(uuid()));
        put(plugin, "bypassed", false);
        if (!preset.isVoid()) fxpresets::apply("External", plugin, preset);
        auto plugins = list(get(result, "externalPlugins"));
        plugins.add(plugin); put(result, "externalPlugins", plugins);
        key = "External:" + str(plugin, "id");
    } else if (identity.startsWith("native:")) {
        const auto identifier = identity.substring(7);
        const auto kind = identifier.upToFirstOccurrenceOf(":", false, false);
        if (fxpresets::fields(kind).isEmpty()) return {};
        if (kind == "Wave LFO") {
            bool eligible = !itemTarget && track != song()->tracks.end();
            if (itemTarget) for (const auto& row : song()->tracks) {
                if (!jaras::fixedTrackName(row.role).empty()) continue;
                for (const auto& clip : row.clips)
                    if (clip.id == destination && WaveLFOParameters::supports(clip, row)) eligible = true;
            }
            if (!eligible) return {};
            if (chain.contains(var(kind)) && preset.isVoid()) return kind;
            chain.removeAllInstancesOf(var(kind));
            put(result, "waveLFO", WaveLFOParameters{}.json());
            fxui::enable(kind, result, true);
            if (!preset.isVoid()) fxpresets::apply(kind, result, preset);
            key = kind;
        } else if (kind == "CatStemSeparation 5") {
            if (chain.contains(var(kind))) return {};
            fxui::enable(kind, result, true);
            put(result, "stemMix", object());
            if (!preset.isVoid()) fxpresets::apply(kind, result, preset);
            key = kind;
        } else {
            auto parameters = object();
            fxui::defaults(parameters);
            fxui::enable(kind, parameters, true);
            if (kind == "Instruments") {
                if (vinhetas) return {};
                const auto instrument = identifier.fromFirstOccurrenceOf(":", false, false);
                const auto bank = instrumentAssets::resolve(instrument, mediaDirectory);
                if (!instrumentAssets::validBank(bank)) throw std::runtime_error("Download the instrument before applying it.");
                const auto target = mediaDirectory.getChildFile("Instruments/" + instrument + ".sf2");
                if (bank != target && (!target.getParentDirectory().createDirectory().wasOk() || !bank.copyFileTo(target)))
                    throw std::runtime_error("Could not copy the instrument to the project.");
                put(parameters, "instrumentID", instrument);
                put(parameters, "instrumentParameters", fxui::instrumentParameters(instrument));
            }
            if (!preset.isVoid()) fxpresets::apply(kind, parameters, preset);
            put(parameters, "inserted", Array<var>{kind});
            const auto id = text(uuid());
            auto instance = object();
            put(instance, "id", id); put(instance, "kind", kind); put(instance, "settings", parameters);
            auto instances = list(get(result, "instances"));
            instances.add(instance); put(result, "instances", instances);
            key = "Native:" + id;
        }
    } else return {};
    chain.insert(araInsert || key == "Wave LFO" ? 0 : index, key);
    put(result, "inserted", chain);
    configureEffects(destination, result);
    return key;
}
void Session::applyEffects(const std::map<ID, var> &changes, bool recordHistory) {
    if (busy || changes.empty())
        return;
    syncClock();
    auto before = currentEffects(changes, true);
    auto p = project();
    auto canonical = changes;
    std::optional<var> beforeInputChanges;
    std::optional<int> midiSlot;
    bool needsRoutingUpdate = false;
    for (auto &[id, settings] : canonical) {
        settings = fxschema::complete(settings);
        const auto ara = fxschema::araEffects(settings);
        if (!recordHistory || ara.size() <= 1) continue;
        const auto previous = fxschema::araEffects(before.at(id));
        if (std::any_of(ara.begin(), ara.end(), [&](const auto &effect) { return !previous.contains(effect); }))
            throw std::runtime_error("This FX chain already has an ARA2 plug-in");
    }
    for (const auto &[id, settings] : canonical) {
        const std::optional<std::string> json = settings.isVoid() ? std::nullopt : std::optional<std::string>(utf8(JSON::toString(settings, true, 17)));
        bool found = id.empty();
        if (id.empty()) p.masterFXJSON = json;
        else for (auto &song : p.songs) for (auto &track : song.tracks) {
            if (track.id == id) {
                if (recordHistory && track.supportsMixerComponents() && fxchain::addsInstrument(before.at(id), settings)) {
                    if (!beforeInputChanges) {
                        beforeInputChanges = snapshot();
                        midiSlot = firstAvailableMIDIInputSlot();
                    }
                    needsRoutingUpdate |= track.inputPatch && track.inputPatch->firstChannel > 0;
                    jaras::selectMIDIInput(song, track, midiSlot, true);
                }
                track.fxJSON = json;
                found = true;
            }
            for (auto &clip : track.clips)
                if (clip.id == id) { clip.fxJSON = json; found = true; }
        }
        if (!found) throw std::runtime_error("A faixa deste efeito não existe mais.");
    }
    jaras::validate(p);
    std::set<ID> arpeggios;
    for (const auto &[id, settings] : canonical) {
        const auto previous = before.find(id);
        if (previous != before.end() && midiArpeggio(settings) != midiArpeggio(previous->second))
            arpeggios.insert(id);
    }
    const auto activeSong = song() ? song()->id : ID{};
    const auto updatedSong = std::find_if(p.songs.begin(),p.songs.end(),[&](const auto &row){return row.id==activeSong;});
    try {
        for (const auto &[id, settings] : canonical)
            audio.setEffects(id, settings, updatedSong==p.songs.end() ? nullptr : &*updatedSong);
        if (!arpeggios.empty()) for (const auto &updated : p.songs)
            if (updated.id == activeSong) audio.refreshMIDIArpeggiators(updated, arpeggios);
    } catch (...) {
        const auto failure = std::current_exception();
        bool restored = true;
        // Preparation may reuse a live processor. Restore every destination,
        // including the one that failed, before keeping the old project/Undo.
        for (const auto &[id, settings] : before)
            try { audio.setEffects(id, settings, song()); } catch (...) { restored = false; }
        if (!arpeggios.empty() && song())
            try { audio.refreshMIDIArpeggiators(*song(), arpeggios); } catch (...) { restored = false; }
        if (!restored) {
            core.execute({jaras::CommandKind::stopAll});
            publishTransport();
            throw std::runtime_error("Não foi possível aplicar os efeitos nem restaurar todo o áudio. A reprodução foi parada; reabra o projeto salvo.");
        }
        std::rethrow_exception(failure);
    }
    core.applyProjectEdit(std::move(p));
    if (beforeInputChanges && song()) {
        if (needsRoutingUpdate) prepareLiveGraph();
        else { audio.setMixer(project(), *song()); updateRecordArms(); }
    }
    if (recordHistory) {
        if (beforeInputChanges) undoHistory.emplace_back(std::move(*beforeInputChanges));
        else undoHistory.emplace_back(std::move(before));
        if (undoHistory.size() > 40) undoHistory.erase(undoHistory.begin());
        redoHistory.clear();
    }
    dirty = true;
    notify();
}
Session::ItemPitchHistory Session::itemPitchHistory(const ID &id) const {
    for (const auto &song : project().songs) for (const auto &track : song.tracks)
        for (const auto &clip : track.clips) if (clip.id == id) return {song.id, id, clip.pitchSemitones};
    throw std::runtime_error("Unknown item");
}
void Session::applyItemPitchHistory(ItemPitchHistory state, bool recordHistory) {
    syncClock();
    const auto before = itemPitchHistory(state.item);
    if (before.semitones == state.semitones) return;
    core.setClipPitchState(state.item, state.semitones);
    try {
        if (song() && song()->id == state.song) {
            if (graphCancellation) prepareLiveGraph();
            else audio.refreshItemPitch(*song(), state.item);
        }
    } catch (...) { core.setClipPitchState(before.item, before.semitones); throw; }
    if (recordHistory) {
        undoHistory.emplace_back(before);
        if (undoHistory.size() > 40) undoHistory.pop_front();
        redoHistory.clear();
    }
    dirty = true; message.clear(); notifyTiming(false);
}
void Session::setItemPitch(const ID &id, double semitones) {
    if (!tunerInputAllowed() || busy || jaras::projectSync::readOnly()) return;
    auto state = itemPitchHistory(id); state.semitones = semitones;
    applyItemPitchHistory(std::move(state), true);
}
Session::PitchHistory Session::pitchHistory(const ID& id) const {
    if (song()) for (const auto& part : song()->parts) if (part.id == id)
        return {id, part.pitchSemitones, part.pitchTrackIDs, part.pitchGroupIDs};
    throw std::runtime_error("Unknown region");
}
void Session::applyPitchHistory(PitchHistory state, bool recordHistory) {
    syncClock();
    const auto before = pitchHistory(state.region);
    if (before.semitones == state.semitones && before.tracks == state.tracks && before.groups == state.groups) return;
    core.setRegionPitchState(state.region, state.semitones, std::move(state.tracks), std::move(state.groups));
    try {
        if (graphCancellation) prepareLiveGraph();
        else audio.refreshRegionPitch(*song(), state.region);
    }
    catch (...) { core.setRegionPitchState(before.region, before.semitones, before.tracks, before.groups); throw; }
    if (recordHistory) {
        undoHistory.emplace_back(before);
        if (undoHistory.size() > 40) undoHistory.pop_front();
        redoHistory.clear();
    }
    dirty = true; message.clear(); notifyTiming(false);
}
void Session::setRegionPitch(const ID &id, int semitones, std::vector<ID> tracks, std::vector<ID> groups) {
    if (!tunerInputAllowed() || busy || !song() || jaras::projectSync::readOnly()) return;
    applyPitchHistory({id, semitones, std::move(tracks), std::move(groups)}, true);
}
double Session::tempoBPM() const {
    return song() ? tempoEditing::bpm(*song(), tempoEditing::referencePosition(*song(), transport())) : 120;
}
std::pair<int, int> Session::transportMeter() const {
    const auto *current = song();
    if (!current) return {4, 4};
    if (const auto *marker = tempoEditing::active(*current, tempoEditing::cursorPosition(transport())))
        return {marker->tempoBeats.value_or(4), marker->tempoUnit.value_or(4)};
    return {current->beatsPerBar, current->beatUnit};
}
bool Session::meterInputAllowed() const {
    const auto *current = song();
    if (!current || busy || jaras::projectSync::readOnly()) return false;
    const auto position = tempoEditing::cursorPosition(transport());
    return !current->markers || std::none_of(current->markers->begin(), current->markers->end(),
        [position](const auto &marker) { return marker.tempoBPM && position - marker.position < .000001; });
}
void Session::setMeter(int beats, int unit) {
    if (!meterInputAllowed()) return;
    syncClock();
    if (!meterInputAllowed() || transportMeter() == std::make_pair(beats, unit)) return;
    const auto before = snapshot();
    const auto *current = song();
    if (current->markers && std::any_of(current->markers->begin(), current->markers->end(),
                                      [](const auto &marker) { return marker.tempoBPM.has_value(); })) {
        const auto position = tempoEditing::cursorPosition(transport());
        if (std::any_of(current->markers->begin(), current->markers->end(),
                        [position](const auto &marker) { return std::abs(marker.position - position) < .000001; }))
            throw std::invalid_argument(utf8(localization::translate("A marker already exists at this position.")));
        auto marker = tempoEditing::boundary(*current, position);
        marker.tempoBeats = beats; marker.tempoUnit = unit;
        core.setMarkers({marker});
    } else {
        core.setProjectTiming(current->bpm, beats, unit, current->timeSettings);
    }
    audio.refreshTiming(*song()); publishTransport(false,true);
    undoHistory.emplace_back(before);
    if (undoHistory.size() > 40) undoHistory.erase(undoHistory.begin());
    redoHistory.clear(); dirty = true; message.clear(); notify();
}
bool Session::rejectOverCapacity(std::optional<double> position, bool assumingPlayback) {
    bool exceeded = false;
    if (song()) {
        auto candidate = transport();
        if (assumingPlayback && !candidate.playing) { candidate.playing = true; candidate.position = candidate.editPosition; }
        if (position) {
            candidate.position = *position;
            candidate.playbackStartRegionId = jaras::playbackEntryRegion(*song(), *position);
            candidate.exclusivePlaybackRegionId.reset();
        }
        exceeded = jaras::playbackCapacity::exceeded(*song(), candidate,
            project().regionSetlist && project().regionSetlist->subplayExclusiveTrackIDs ?
                *project().regionSetlist->subplayExclusiveTrackIDs : std::vector<ID>{});
    }
    if (!exceeded) return false;
    capacityWarning = localization::translate(String::fromUTF8(jaras::playbackCapacity::notice));
    capacityWarningUntil = Time::getMillisecondCounterHiRes() + 2000;
    notify();
    return true;
}
void Session::tapTempo(double time, const ID& source) {
    if (!tempoInputAllowed() || countingIn || audio.isRecording()) return;
    if (auto bpm = tempoTaps.tap(time, source)) setTempo(*bpm);
}
Session::FreeTempoHistory Session::applyFreeTempo(const FreeTempoHistory& change) {
    FreeTempoHistory previous{change.song, core.setFreeTempo(change.song, change.bpm)};
    if (song() && song()->id == change.song) audio.refreshTempoClock(*song());
    dirty = true;
    message.clear();
    ++revision;
    if (tempoClockChanged) tempoClockChanged();
    else if (changed) changed();
    return previous;
}
void Session::setTempo(double value) {
    if(jaras::projectSync::paired && (transport().playing || transport().subPlay.playing))return;
    if (jaras::projectSync::readOnly()) return;
    if (busy || !song() || !std::isfinite(value)) return;
    if (audio.isRecording()) throw std::runtime_error("Conclua a gravação antes de alterar o andamento.");
    syncClock();
    const bool freeClockOnly = jaras::playbackCapacity::tempoChangesClockOnly(*song());
    if (!freeClockOnly && !tempoInputAllowed() && rejectOverCapacity()) return;
    const auto now = tempoEditClock();
    const auto requested = jlimit(60., 600., value);
    if (std::abs(requested - tempoBPM()) < 1e-9) return;
    if (!liveTempoEdits.accept(!tempoInputAllowed(), now)) return;
    const auto profile=SystemStats::getEnvironmentVariable("CATLIVE_PROFILE_TEMPO",{});
    auto measurements=object();auto stage=Time::getMillisecondCounterHiRes();
    const auto mark=[&](const char* name){if(profile.isNotEmpty()){const auto now=Time::getMillisecondCounterHiRes();put(measurements,name,now-stage);stage=now;}};
    value = jlimit(60., 600., value);
    if (std::abs(value - tempoBPM()) < .0000001) return;
    const auto& current = *song();
    if (freeClockOnly) {
        auto previous = applyFreeTempo({current.id, value});
        undoHistory.emplace_back(std::move(previous));
        if (undoHistory.size() > 40) undoHistory.pop_front();
        redoHistory.clear();
        mark("freeTempoClock");
        if(profile.isNotEmpty()) File(profile).appendText(JSON::toString(measurements,true)+"\n");
        return;
    }
    TimelineHistory before{core.timingSnapshot(), true};
    // Timing history owns metadata only; peak samples stay in the live document.
    const auto &oldSong = *std::find_if(before.project.songs.begin(), before.project.songs.end(),
                                     [&](const auto &candidate) { return candidate.id == song()->id; });mark("historyAndSongCopy");
    if (const auto *part = tempoEditing::region(oldSong, transport())) {
        const auto targets = tempoEditing::regionChange(oldSong, *part, value - tempoBPM());
        if (targets.empty()) return;
        core.setMarkers(targets, {}, true);
    } else if (const auto *active = tempoEditing::active(oldSong, tempoEditing::position(oldSong, transport()))) {
        auto marker = *active; marker.tempoBPM = value;
        core.setMarkers({marker}, {}, true);
    } else core.setProjectTiming(value, oldSong.beatsPerBar, oldSong.beatUnit, oldSong.timeSettings);
    mark("coreTiming");
    const auto &updated = *song();
    // A structural edit in flight still owns a graph replacement. Otherwise
    // retime the running voices without recreating readers, FX or FFT state.
    if (graphCancellation) prepareLiveGraph();
    else {
        audio.refreshTempo(oldSong, updated);mark("audioTiming");
        publishTransport(true, true);mark("publishTransport");
    }
    undoHistory.emplace_back(std::move(before));
    if (undoHistory.size() > 40) undoHistory.erase(undoHistory.begin());
    redoHistory.clear(); dirty = true; message.clear();mark("historyCommit");notifyTiming(true);mark("workspace");
    if(profile.isNotEmpty())File(profile).appendText(JSON::toString(measurements,true)+"\n");
}
void Session::configureTiming(double bpm, int beats, int unit,
                              jaras::ProjectTimeSettings settings) {
    if (jaras::projectSync::readOnly()) return;
    if (busy || audio.isRecording())
        throw std::runtime_error("Conclua a gravação antes de alterar o tempo do projeto.");
    auto before = snapshot();
    core.setProjectTiming(bpm, beats, unit, settings);
    undoHistory.push_back(std::move(before));
    if (undoHistory.size() > 40)
        undoHistory.erase(undoHistory.begin());
    redoHistory.clear();
    dirty = true;
    prepare();
    notify();
}
void Session::restoreSnapshot(const var &raw) {
    auto p = ProjectCodec::decode(raw);
    if (p.id != project().id) core.execute({jaras::CommandKind::stopAll});
    if (p.id == project().id) core.applyProjectEdit(std::move(p));
    else core.loadProject(std::move(p));
    original = raw;
    prepare();
    dirty = true;
    notify();
}
void Session::undo() {
    if (jaras::projectSync::readOnly()) return;
    if (!canUndo() || busy)
        return;
    if (audio.isRecording())
        throw std::runtime_error("Pare para desfazer alterações.");
    if (!tunerInputAllowed() && (undoHistory.back().pitch || undoHistory.back().itemPitch)) return;
    auto value = undoHistory.back();
    if (value.names) {
        auto &names = *value.names;
        core.exchangeTimelineNames(names.song, names.regions, names.markers);
        redoHistory.emplace_back(std::move(names));
        undoHistory.pop_back();
        dirty = true;
        notify();
        return;
    }
    if (value.colors) {
        restoreTrackColors(*value.colors);
        redoHistory.emplace_back(std::move(*value.colors));
        undoHistory.pop_back();
        notifyMixer();
        return;
    }
    if (value.freeTempo) {
        redoHistory.emplace_back(applyFreeTempo(*value.freeTempo));
        undoHistory.pop_back();
        return;
    }
    if (value.heights) {
        redoHistory.emplace_back(applyTrackHeights(*value.heights));
        undoHistory.pop_back();
        notifyTrackHeight();
        return;
    }
    if (value.components) {
        redoHistory.emplace_back(applyTrackMixerComponents(*value.components));
        undoHistory.pop_back();
        notifyTrackMixerComponents();
        return;
    }
    if (value.timeline) redoHistory.emplace_back(TimelineHistory{value.timeline->tempo ? core.timingSnapshot() : project(), value.timeline->tempo, value.timeline->itemControls, value.timeline->mixerControls, value.timeline->routingControls, value.timeline->outputRouting});
    else if (value.pitch) redoHistory.emplace_back(pitchHistory(value.pitch->region));
    else if (value.itemPitch) redoHistory.emplace_back(itemPitchHistory(value.itemPitch->item));
    else if (value.setlist) redoHistory.emplace_back(SetlistHistory{project().regionSetlist});
    else if (value.effects) redoHistory.emplace_back(currentEffects(*value.effects));
    else if (value.markers) redoHistory.emplace_back(markerHistory(value.markers->song));
    else if (value.itemTiming) redoHistory.emplace_back(itemTimingHistory(value.itemTiming->clip.id));
    else if (value.items) redoHistory.emplace_back(itemHistory(*value.items));
    else if (value.hierarchy) redoHistory.emplace_back(trackHierarchyHistory(value.hierarchy->song));
    else redoHistory.emplace_back(snapshot());
    undoHistory.pop_back();
    if (value.timeline) applyTimelineHistory(*value.timeline, false);
    else if (value.pitch) applyPitchHistory(*value.pitch, false);
    else if (value.itemPitch) applyItemPitchHistory(*value.itemPitch, false);
    else if (value.setlist) applySetlistHistory(*value.setlist, false);
    else if (value.effects) applyEffects(*value.effects, false);
    else if (value.markers) applyMarkerHistory(*value.markers, false);
    else if (value.itemTiming) applyItemTiming(*value.itemTiming, false);
    else if (value.items) applyItemHistory(*value.items, false);
    else if (value.hierarchy) applyTrackHierarchy(*value.hierarchy, false);
    else restoreSnapshot(value.project);
}
void Session::redo() {
    if (jaras::projectSync::readOnly()) return;
    if (!canRedo() || busy)
        return;
    if (audio.isRecording())
        throw std::runtime_error("Pare para refazer alterações.");
    if (!tunerInputAllowed() && (redoHistory.back().pitch || redoHistory.back().itemPitch)) return;
    auto value = redoHistory.back();
    if (value.names) {
        auto &names = *value.names;
        core.exchangeTimelineNames(names.song, names.regions, names.markers);
        undoHistory.emplace_back(std::move(names));
        redoHistory.pop_back();
        dirty = true;
        notify();
        return;
    }
    if (value.colors) {
        restoreTrackColors(*value.colors);
        undoHistory.emplace_back(std::move(*value.colors));
        redoHistory.pop_back();
        notifyMixer();
        return;
    }
    if (value.freeTempo) {
        undoHistory.emplace_back(applyFreeTempo(*value.freeTempo));
        redoHistory.pop_back();
        return;
    }
    if (value.heights) {
        undoHistory.emplace_back(applyTrackHeights(*value.heights));
        redoHistory.pop_back();
        notifyTrackHeight();
        return;
    }
    if (value.components) {
        undoHistory.emplace_back(applyTrackMixerComponents(*value.components));
        redoHistory.pop_back();
        notifyTrackMixerComponents();
        return;
    }
    if (value.timeline) undoHistory.emplace_back(TimelineHistory{value.timeline->tempo ? core.timingSnapshot() : project(), value.timeline->tempo, value.timeline->itemControls, value.timeline->mixerControls, value.timeline->routingControls, value.timeline->outputRouting});
    else if (value.pitch) undoHistory.emplace_back(pitchHistory(value.pitch->region));
    else if (value.itemPitch) undoHistory.emplace_back(itemPitchHistory(value.itemPitch->item));
    else if (value.setlist) undoHistory.emplace_back(SetlistHistory{project().regionSetlist});
    else if (value.effects) undoHistory.emplace_back(currentEffects(*value.effects));
    else if (value.markers) undoHistory.emplace_back(markerHistory(value.markers->song));
    else if (value.itemTiming) undoHistory.emplace_back(itemTimingHistory(value.itemTiming->clip.id));
    else if (value.items) undoHistory.emplace_back(itemHistory(*value.items));
    else if (value.hierarchy) undoHistory.emplace_back(trackHierarchyHistory(value.hierarchy->song));
    else undoHistory.emplace_back(snapshot());
    redoHistory.pop_back();
    if (value.timeline) applyTimelineHistory(*value.timeline, false);
    else if (value.pitch) applyPitchHistory(*value.pitch, false);
    else if (value.itemPitch) applyItemPitchHistory(*value.itemPitch, false);
    else if (value.setlist) applySetlistHistory(*value.setlist, false);
    else if (value.effects) applyEffects(*value.effects, false);
    else if (value.markers) applyMarkerHistory(*value.markers, false);
    else if (value.itemTiming) applyItemTiming(*value.itemTiming, false);
    else if (value.items) applyItemHistory(*value.items, false);
    else if (value.hierarchy) applyTrackHierarchy(*value.hierarchy, false);
    else restoreSnapshot(value.project);
}
void Session::importAudio(const Array<File> &files, double at) { importMedia(files,at,{},MediaDropLayout::separateTracks,0); }
void Session::importMedia(const Array<File> &files,double at,ID targetTrack,MediaDropLayout layout,double gap,
                          std::function<void(String)> completion, bool deferWaveform, std::vector<ID> gridTracks) {
    if(busy||files.isEmpty())return;
    if(audio.isRecording())throw std::runtime_error("Conclua a gravação antes de importar mídia.");
    if(!song()||!std::isfinite(at)||at<0||!std::isfinite(gap)||gap<0||gap>60)throw std::runtime_error("Posição ou intervalo de importação inválido.");
    auto songID=song()->id,projectID=project().id;auto directory=mediaDirectory;
    auto target=std::find_if(song()->tracks.begin(),song()->tracks.end(),[&](auto &t){return t.id==targetTrack;});
    if(!targetTrack.empty()&&target==song()->tracks.end())throw std::runtime_error("A pista de destino não existe mais.");
    const auto targetRole=target==song()->tracks.end()?jaras::TrackRole{}:target->role;
    if(targetRole.id=="programChange")throw std::runtime_error("A pista Program Change aceita apenas comandos MIDI Program Change.");
    auto weak=std::weak_ptr<int>(alive);busy=true;importProgress=0;message=String::fromUTF8("Importando mídia…");notify();
    worker.addJob([this,weak,files,at,targetTrack,layout,gap,songID,projectID,directory,targetRole,completion,deferWaveform,
                   gridTracks=std::move(gridTracks)]{
        struct Source {File file;double duration;bool projection;std::optional<jaras::MIDIItem> midi;};
        std::vector<Source> sources;std::vector<jaras::Track> tracks;Array<File> copied;String error;
        try {
            AudioFormatManager formats;registerAudioFormats(formats);
            // Validate the whole batch before copying any media.
            for(const auto &file:files) {
                if (file.isDirectory()) continue;
                if (!file.existsAsFile()) throw std::runtime_error("Arquivo de mídia não encontrado: " + utf8(file.getFileName()));
                if (std::any_of(sources.begin(), sources.end(), [&](const auto &s) { return s.file == file; })) continue;
                if (!file.createInputStream()) throw std::runtime_error("Não foi possível ler: " + utf8(file.getFileName()));
                double duration = 0;
                bool projection = false;
                std::optional<jaras::MIDIItem> midi;
                if (file.hasFileExtension("mid;midi")) {
                    try {
                        auto item = readMIDIItem(file);
                        duration = item.duration;
                        midi = std::move(item.midi);
                    } catch (const std::runtime_error &) { continue; }
                } else if (file.hasFileExtension("png;jpg;jpeg;bmp;gif;tif;tiff")) {
                    if (!ImageFileFormat::loadFrom(file).isValid()) continue;
                    duration = 10; projection = true;
                } else if (file.hasFileExtension(videoMediaExtensions)) {
                    MediaSourceInfo info;
                    try { info = inspectMediaSource(file); } catch (const std::runtime_error &) { continue; }
                    if (!info.audio && !info.video) continue;
                    if (info.audio && !std::unique_ptr<AudioFormatReader>(formats.createReaderFor(file))) continue;
                    duration = info.duration; projection = info.video;
                } else {
                    std::unique_ptr<AudioFormatReader> reader(formats.createReaderFor(file));
                    if (!reader || reader->sampleRate <= 0) continue;
                    duration = reader->lengthInSamples / reader->sampleRate;
                }
                if (!std::isfinite(duration) || duration <= 0) continue;
                if((!projection||layout==MediaDropLayout::stacked)&&!jaras::fixedTrackName(targetRole).empty())throw std::runtime_error("Solte arquivos de áudio em uma pista padrão.");
                sources.push_back({file,duration,projection,std::move(midi)});
            }
            double cursor=at;
            for(size_t i=0;i<sources.size();++i) {
                auto &source=sources[i];jaras::AudioClip clip;clip.id=uuid();clip.name=utf8(source.file.getFileNameWithoutExtension());clip.startTime=layout==MediaDropLayout::sameTrack?cursor:at;clip.duration=source.duration;
                if (source.midi) {
                    clip.midi = std::move(source.midi);
                } else {
                    const String container = source.projection ? "Videos" : "Stems";
                    const auto folder = directory.getChildFile(container);
                    if (folder.createDirectory().failed()) throw std::runtime_error("Não foi possível criar a pasta de mídia.");
                    auto destination = folder.getChildFile(source.file.getFileName());
                    const bool shared = source.file == destination ||
                        (destination.existsAsFile() && source.file.hasIdenticalContentTo(destination));
                    while (!shared) {
                        destination = folder.getNonexistentChildFile(source.file.getFileNameWithoutExtension(), source.file.getFileExtension(), true);
                        if (CopyFileW(source.file.getFullPathName().toWideCharPointer(), destination.getFullPathName().toWideCharPointer(), TRUE)) break;
                        const auto error = GetLastError();
                        if (error != ERROR_FILE_EXISTS && error != ERROR_ALREADY_EXISTS)
                            throw std::runtime_error("Não foi possível copiar a mídia para o projeto.");
                    }
                    if (!shared) copied.add(destination);
                    const auto relative = container + "/" + destination.getFileName();
                    clip.audioFile=jaras::AudioFile{utf8(relative),{}};
                    if(!source.projection&&!deferWaveform){std::unique_ptr<AudioFormatReader> reader(formats.createReaderFor(source.file));if(!reader)throw std::runtime_error("Não foi possível ler o áudio.");clip.waveform=waveform(*reader);}
                }
                if (layout == MediaDropLayout::separateTracks || tracks.empty()) {
                    jaras::Track track;
                    track.id = i < gridTracks.size() ? gridTracks[i]
                        : i == 0 && !targetTrack.empty() ? targetTrack : uuid();
                    track.name = clip.name;
                    track.role.id = i == 0 && !targetTrack.empty() ? targetRole.id : "other";
                    track.color = 0x828282;
                    tracks.push_back(std::move(track));
                }
                tracks.back().clips.push_back(std::move(clip));cursor+=source.duration+gap;
                MessageManager::callAsync([this,weak,i,total=sources.size()]{if(!weak.expired()){importProgress=double(i+1)/total;if(changed)changed();}});
            }
        }catch(const std::exception &e){error=String::fromUTF8(e.what());}
        MessageManager::callAsync([this,weak,tracks=std::move(tracks),copied,songID,projectID,targetTrack,layout,error,completion,gridTracks]()mutable{
            if(weak.expired()){for(auto &f:copied)f.deleteFile();return;}
            busy=false;
            try {
                if(error.isNotEmpty())throw std::runtime_error(utf8(error));
                if (tracks.empty()) {
                    importProgress = 0; message.clear(); notify();
                    if (!weak.expired() && completion) completion({});
                    return;
                }
                if(project().id!=projectID)throw std::runtime_error("O projeto mudou durante a importação.");
                edit([&](jaras::Project &project){
                    auto song=std::find_if(project.songs.begin(),project.songs.end(),[&](auto &s){return s.id==songID;});
                    if(song==project.songs.end())throw std::runtime_error("O grid de destino não existe mais.");
                    if(!targetTrack.empty()&&std::none_of(song->tracks.begin(),song->tracks.end(),[&](auto &t){return t.id==targetTrack;}))throw std::runtime_error("A pista de destino não existe mais.");
                    for (auto i = size_t{1}; i < std::min(gridTracks.size(), tracks.size()); ++i)
                        if (std::none_of(song->tracks.begin(), song->tracks.end(), [&](const auto &track) { return track.id == gridTracks[i]; }))
                            throw std::runtime_error("Uma das pistas de destino não existe mais.");
                    jaras::GridItemNames names(song->tracks);
                    jaras::TempoEditMap::PlaybackRates tempo(*song);
                    const auto adoptRate = [&](jaras::AudioClip& clip) {
                        clip.regionOwnerID = jaras::regionOwnerAt(*song, clip.startTime);
                        tempo.preserveImportedRate(clip);
                    };
                    for(auto &imported:tracks){
                        for (auto &clip : imported.clips) names.assign(clip.name);
                        auto found=std::find_if(song->tracks.begin(),song->tracks.end(),[&](auto &t){return t.id==imported.id;});
                        if(found==song->tracks.end()){
                            for (auto& clip : imported.clips) adoptRate(clip);
                            song->tracks.push_back(std::move(imported));found=std::prev(song->tracks.end());
                        }
                        else {
                            // Move the batch as a unit past existing material, preserving
                            // the user's sequence and interval. Stacked import explicitly keeps
                            // simultaneous items in separate visual lanes on the same track.
                            double shift=0;bool collision=gridTracks.empty()&&layout!=MediaDropLayout::stacked;
                            while(collision){collision=false;for(const auto &clip:imported.clips)for(const auto &existing:found->clips){
                                const bool sameLayer=!jaras::isTeleprompterRole(found->role)||bool(clip.audioFile)==bool(existing.audioFile);
                                if(sameLayer&&clip.startTime+shift<existing.startTime+existing.duration-1e-8&&clip.startTime+shift+clip.duration>existing.startTime+1e-8){shift=existing.startTime+existing.duration-clip.startTime;collision=true;}
                            }}
                            for(auto &clip:imported.clips){
                                clip.startTime+=shift;adoptRate(clip);found->clips.push_back(std::move(clip));
                            }
                        }
                        for(const auto &clip:found->clips)song->duration=std::max(song->duration,clip.startTime+clip.duration);
                        std::stable_sort(found->clips.begin(),found->clips.end(),[](auto &a,auto &b){return a.startTime<b.startTime;});
                    }
                });
                message=String::fromUTF8("Mídia importada.");
            }catch(const std::exception &e){for(auto &f:copied)f.deleteFile();error=String::fromUTF8(e.what());message=error;}
            notify();
            if(!weak.expired()&&completion)completion(error);
        });
    });
}
void Session::addTrack(String name, String role) {
    auto id = song() ? song()->id : ID{};
    edit([&](jaras::Project &p) {
        for (auto &s : p.songs)
            if (s.id == id) {
                jaras::Track t;
                t.id = uuid();
                t.name = utf8(name);
                t.role.id = utf8(role);
                s.tracks.push_back(t);
            }
    });
}
void Session::exportMix(const File &destination, int bits) {
    if (!song())
        return;
    ExportRequest request;
    request.directory = destination.getParentDirectory();
    request.encodings[0].bits = bits;
    ExportJob job;
    job.name = destination.getFileName();
    job.end = song()->duration;
    request.jobs = {job};
    exportAudio(std::move(request));
}
void Session::adjustRegionBPM(ID id,double bpm,std::function<void(String)> done) {
    if(busy || !song() || !tunerInputAllowed() || jaras::projectSync::readOnly())
        throw std::runtime_error("Stop playback and wait for the project to finish loading.");
    if(canPlay && !canPlay())throw std::runtime_error("Valide sua licença para renderizar áudio.");
    if(!mediaDirectory.isDirectory())throw std::runtime_error("Salve o projeto antes de renderizar itens.");
    jaras::regionTempo::Plan plan(*song(),regionBPM::region(*song(),id),bpm);
    auto source=project();captureExternalProjectState(audio,source);
    const auto songID=song()->id;const auto directory=mediaDirectory;
    exportCancelled=false;busy=true;importProgress=0;message="Adjust BPM";notify();
    const auto weak=std::weak_ptr<int>(alive);
    worker.addJob([this,weak,source=std::move(source),songID,id,directory,plan=std::move(plan),done=std::move(done)]() mutable {
        auto result=std::make_shared<regionBPM::Rendered>();String error;
        try {
            auto song=std::find_if(source.songs.begin(),source.songs.end(),[&](const auto& s){return s.id==songID;});
            *result=regionBPM::render(source,*song,id,std::move(plan),directory,exportCancelled,waveform,[this,weak](double value,String file){
                MessageManager::callAsync([this,weak,value,file]{if(!weak.expired() && busy){importProgress=value;message=file;}});
            });
        }catch(const std::exception& e){error=String::fromUTF8(e.what());}
        MessageManager::callAsync([this,weak,result,error,projectID=source.id,songID,done]() mutable {
            if(weak.expired()){result->discard();return;}
            busy=false;
            const bool cancelled=exportCancelled.load();
            if(error.isEmpty() && (cancelled || project().id!=projectID || !song() || song()->id!=songID || !tunerInputAllowed()))
                error="Operation cancelled.";
            if(error.isEmpty())try{
                const auto cursor=transport().editPosition;
                edit([&](jaras::Project& p){
                    auto s=std::find_if(p.songs.begin(),p.songs.end(),[&](const auto& value){return value.id==songID;});
                    *s=std::move(result->song);
                    jaras::automationTiming::map(p.masterAutomationJSON,[&](double t){return result->time.position(t);});
                    if(p.savedCursor && p.savedCursor->songID==songID)p.savedCursor->position=result->time.position(p.savedCursor->position);
                },true,true);
                command(jaras::CommandKind::editSeek,{},result->time.position(cursor));
            }catch(const std::exception& e){error=String::fromUTF8(e.what());}
            if(error.isNotEmpty())result->discard();
            message=cancelled?String():error;importProgress=error.isEmpty()?1:0;notify();if(done)done(message);
        });
    });
}
void Session::toggleTrackFreeze(const ID &id) {
    if (busy || !song() || jaras::projectSync::readOnly()) return;
    const auto at = trackTree::index(*song(), id);
    if (at == song()->tracks.size()) return;
    const auto &track = song()->tracks[at];
    if (!track.supportsMixerComponents() || track.role.id == "vinhetas" || trackTree::end(*song(), at) > at + 1) return;
    if (!track.freezeSourceJSON) {
        renderItems({}, false, 2, {}, id);
        return;
    }
    const auto songID = song()->id;
    edit([&](jaras::Project &p) {
        for (auto &entry : p.songs) if (entry.id == songID)
            for (auto &row : entry.tracks) if (row.id == id) ProjectCodec::unfreeze(row);
    });
}

String Session::itemFreezeTitle(const ID &clip) const {
    return song() ? itemRender::freezeItemTitle(*song(), clip) : String();
}
void Session::unfreezeItems(const std::set<ID> &ids) {
    if (!song() || busy || jaras::projectSync::readOnly()) return;
    const auto active = song()->id;
    edit([&](jaras::Project &p) {
        for (auto &entry : p.songs) if (entry.id == active) itemRender::unfreezeItems(entry, ids);
    });
}

void Session::renderItems(std::set<ID> ids, bool glue, int midiChannels, std::function<void(std::set<ID>)> completed,
                          std::optional<ID> freezeTrack, bool freezeItems) {
    if (busy || !song() || (ids.empty() && !freezeTrack)) return;
    if(audio.isRecording())throw std::runtime_error("Conclua a gravação antes de renderizar itens.");
    if(canPlay && !canPlay())throw std::runtime_error("Valide sua licença para renderizar áudio.");
    if(!mediaDirectory.isDirectory() || document==File{})throw std::runtime_error("Salve o projeto antes de renderizar itens.");
    auto source=project();captureExternalProjectState(audio,source);
    const auto selectedSong=song()->id;
    const auto sourceSong=*std::find_if(source.songs.begin(),source.songs.end(),[&](const auto &s){return s.id==selectedSong;});
    const auto directory=mediaDirectory;
    var originalClips;
    if (freezeTrack) {
        for (const auto &entry : list(get(original, "songs"))) if (str(entry, "id").equalsIgnoreCase(text(selectedSong)))
            for (const auto &row : list(get(entry, "tracks"))) if (str(row, "id").equalsIgnoreCase(text(*freezeTrack)))
                originalClips = get(row, "clips");
    }
    exportCancelled=false;busy=true;importProgress=0;
    message = freezeTrack ? String::fromUTF8("Congelando pista…") : freezeItems ? String::fromUTF8("Congelando itens…") : String::fromUTF8(glue?"Unificando itens…":"Renderizando itens…");
    notify();
    const auto sourceRevision = revision;
    auto weak=std::weak_ptr<int>(alive);
    worker.addJob([this,weak,source,sourceSong,directory,ids,glue,midiChannels,completed,freezeTrack,freezeItems,originalClips,sourceRevision] {
        std::vector<itemRender::Replacement> replacements;String error;
        std::optional<std::string> archive;
        try {
            auto progress = [this,weak](double value) {
                MessageManager::callAsync([this,weak,value] { if(!weak.expired()){importProgress=value;if(changed)changed();} });
            };
            if (freezeTrack) {
                const auto index = trackTree::index(sourceSong, *freezeTrack);
                if (index == sourceSong.tracks.size()) throw std::runtime_error("Pista indisponível.");
                const auto &track = sourceSong.tracks[index];
                replacements.push_back(itemRender::freeze(source, sourceSong, track, directory, exportCancelled, progress));
                archive = utf8(JSON::toString(ProjectCodec::freezeSource(track, replacements.front().clip.id, originalClips), true, 17));
            } else if (freezeItems) {
                std::set<ID> blocked;
                for (const auto &track : sourceSong.tracks) for (const auto &link : track.frozenItems) {
                    blocked.insert(link.originalID); blocked.insert(link.renderID);
                }
                for (const auto &track : sourceSong.tracks) for (const auto &clip : track.clips) {
                    if (!ids.count(clip.id) || blocked.count(clip.id) || !itemRender::eligible(track, clip)) continue;
                    if (exportCancelled.load()) throw std::runtime_error("Operação cancelada.");
                    auto result = itemRender::freezeItem(source, sourceSong, track, clip, directory, exportCancelled,
                        [&](double p) { progress((replacements.size() + p) / ids.size()); });
                    result.originals.insert(clip.id);
                    replacements.push_back(std::move(result));
                }
                if (replacements.empty()) throw std::runtime_error("Selecione itens de áudio ou MIDI.");
            } else {
                replacements=itemRender::render(source,sourceSong,directory,ids,glue,midiChannels,exportCancelled,progress);
            }
            AudioFormatManager formats;registerAudioFormats(formats);for(auto &r:replacements)if(r.generated.existsAsFile()){std::unique_ptr<AudioFormatReader> reader(formats.createReaderFor(r.generated));if(!reader)throw std::runtime_error("Não foi possível ler o item renderizado.");r.clip.waveform=waveform(*reader);}
        }catch(const std::exception &e){error=String::fromUTF8(e.what());}
        MessageManager::callAsync([this,weak,source,sourceSong,replacements=std::move(replacements),error,completed,
                                   archive=std::move(archive),sourceRevision,freezeItems]() mutable {
            auto discard=[&]{for(const auto &r:replacements)if(r.generated!=File{})r.generated.deleteFile();};
            if(weak.expired()){discard();return;}busy=false;
            if(error.isEmpty() && (project().id!=source.id || !song() || song()->id!=sourceSong.id || exportCancelled.load()))error=String::fromUTF8("Operação cancelada.");
            if ((archive || freezeItems) && (revision != sourceRevision || jaras::projectSync::readOnly()))
                error = String::fromUTF8("O projeto mudou durante o congelamento.");
            if(error.isEmpty())try {
                edit([&](jaras::Project &p) {
                    for(auto &s:p.songs) if(s.id==sourceSong.id) {
                        if (freezeItems) { itemRender::installFrozenItems(s, replacements); continue; }
                        for(auto &t:s.tracks) for(const auto &r:replacements) if(t.id==r.track) {
                            if (archive) {
                                t.freezeSourceJSON = archive;
                                t.audioFile.reset();
                                t.fxJSON.reset();
                                itemRender::retainAutomation(t, false);
                                t.clips = {r.clip};
                            } else {
                                t.clips.erase(std::remove_if(t.clips.begin(),t.clips.end(),[&](const auto &c){return r.originals.count(c.id)>0;}),t.clips.end());
                                t.clips.push_back(r.clip);
                                std::stable_sort(t.clips.begin(),t.clips.end(),[](const auto &a,const auto &b){return a.startTime<b.startTime;});
                            }
                        }
                    }
                });
            }
            catch(const std::exception &e){error=String::fromUTF8(e.what());}
            if(error.isNotEmpty())discard();importProgress=error.isEmpty()?1:0;message=error;notify();
            if(error.isEmpty() && completed){std::set<ID> rendered;for(const auto &r:replacements)rendered.insert(r.clip.id);completed(std::move(rendered));}
        });
    });
}
void Session::separateAudioItem(ID id,std::function<void(std::set<ID>)> completed,std::set<int> instruments) {
    if(busy||!song())return;
    if(audio.isRecording())throw std::runtime_error("Conclua a gravação antes de separar áudio.");
    if(canPlay&&!canPlay())throw std::runtime_error("Valide sua licença para separar áudio.");
    if(document==File{}||!mediaDirectory.isDirectory())throw std::runtime_error("Salve o projeto antes de separar áudio.");
    const auto source=project();const auto sourceSong=*song();const auto directory=mediaDirectory;
    for(const auto &track:sourceSong.tracks)for(const auto &clip:track.clips)if(clip.id==id) {
        if(!audioSeparation::eligible(track,clip))throw std::runtime_error("Selecione apenas um item de áudio.");
        exportCancelled=false;busy=true;importProgress=0;message=String::fromUTF8("Preparando a separação de áudio…");notify();
        auto weak=std::weak_ptr<int>(alive);
        worker.addJob([this,weak,source,sourceSong,directory,track,clip,completed,instruments] {
            audioSeparation::Result result;String error;
            try {
                result=audioSeparation::render(source,sourceSong,track,clip,directory,exportCancelled,[this,weak](double value,String text) {
                    MessageManager::callAsync([this,weak,value,text]{if(!weak.expired()){importProgress=value;message=text;if(changed)changed();}});
                },instruments);
                AudioFormatManager formats;registerAudioFormats(formats);
                for(size_t row=0;row<result.tracks.size();++row) {
                    std::unique_ptr<AudioFormatReader> reader(formats.createReaderFor(result.files[row]));
                    if(!reader)throw std::runtime_error("Não foi possível ler o áudio separado.");
                    result.tracks[row].clips[0].waveform=waveform(*reader);
                }
            }catch(const std::exception &failure){error=String::fromUTF8(failure.what());}
            MessageManager::callAsync([this,weak,source,sourceSong,track,clip,result=std::move(result),error,completed]() mutable {
                auto discard=[&]{for(const auto &file:result.files)file.deleteFile();};
                if(weak.expired()){discard();return;}busy=false;
                if(error.isEmpty()&&(project().id!=source.id||!song()||song()->id!=sourceSong.id||exportCancelled.load()||jaras::projectSync::readOnly()))error=String::fromUTF8("Separação cancelada.");
                if(error.isEmpty())try{edit([&](jaras::Project &project){audioSeparation::commit(project,sourceSong.id,track.id,clip,result.tracks);});}
                catch(const std::exception &failure){error=String::fromUTF8(failure.what());}
                if(error.isNotEmpty())discard();
                importProgress=error.isEmpty()?1:importProgress;message=error.isEmpty()?String::fromUTF8("Separação concluída. O original foi preservado e silenciado."):error;notify();
                if(error.isEmpty()&&completed){std::set<ID> ids;for(const auto &stem:result.tracks)ids.insert(stem.clips[0].id);completed(std::move(ids));}
            });
        });return;
    }
    throw std::runtime_error("O item de áudio não está mais disponível.");
}
void Session::exportMultitrack(std::vector<MultitrackExportProject> projects, std::function<void()> onCompleted) {
    if (busy || !song()) return;
    if (audio.isRecording()) throw std::runtime_error("Conclua a gravação antes de exportar.");
    if (canPlay && !canPlay()) throw std::runtime_error("Valide sua licença para exportar áudio.");
    exportCancelled = false;
    exportFailed = false;
    busy = true;
    importProgress = 0;
    message = String::fromUTF8("Preparando exportação…");
    notify();
    auto weak = std::weak_ptr<int>(alive);
    worker.addJob([this, weak, projects = std::move(projects), onCompleted = std::move(onCompleted)] {
        String error;
        try {
            multitrackExport::run(projects, exportCancelled, [this, weak](double fraction, String detail) {
                MessageManager::callAsync([this, weak, fraction, detail] {
                    if (!weak.expired()) { importProgress = fraction; message = detail; }
                });
            });
        } catch (const std::exception &failure) { error = String::fromUTF8(failure.what()); }
        MessageManager::callAsync([this, weak, error, onCompleted] {
            if (weak.expired()) return;
            busy = false;
            exportFailed = error.isNotEmpty();
            if (!exportFailed) importProgress = 1;
            message = exportFailed ? error : localization::translate("Multitrack export completed.");
            notify();
            if (error.isEmpty() && onCompleted) onCompleted();
        });
    });
}
void Session::exportAudio(ExportRequest request) {
    if (busy || !song())
        return;
    if (audio.isRecording())
        throw std::runtime_error("Conclua a gravação antes de exportar.");
    if (canPlay && !canPlay())
        throw std::runtime_error("Valide sua licença para exportar áudio.");
    const auto projectCopy = project();
    const auto songCopy = *song();
    const auto directory = mediaDirectory;
    exportCancelled = false; exportFailed = false;
    { const ScopedLock guard(exportProgressLock); exportPreview = {}; exportPreview.total = int(request.jobs.size()); }
    busy = true;
    importProgress = 0;
    message = String::fromUTF8("Renderizando áudio…");
    notify();
    auto weak = std::weak_ptr<int>(alive);
    worker.addJob([this, weak, projectCopy, songCopy, directory, request = std::move(request)] {
        String error;
        try {
            audioExport::render(projectCopy, songCopy, directory, request, exportCancelled, {},
                [this](const AudioExportProgress &progress) {
                    // The export panel polls this small snapshot. Do not rebuild
                    // the entire workspace for each rendered waveform update.
                    const ScopedLock guard(exportProgressLock); exportPreview = progress;
                });
        } catch (const std::exception &e) {
            error = String::fromUTF8(e.what());
        }
        MessageManager::callAsync([this, weak, error, count = (int)request.jobs.size()] {
            if (weak.expired())
                return;
            busy = false; exportFailed = error.isNotEmpty();
            if (!exportFailed) importProgress = 1;
            message = error.isEmpty()
                          ? String::fromUTF8("Exportação concluída: ") + String(count) + " arquivos"
                          : error;
            notify();
        });
    });
}
void Session::addSong(String name) {
    edit([&](jaras::Project &p) {
        auto s = emptySong(name);
        if (!p.setlists.empty())
            p.setlists.front().songIds.push_back(s.id);
        p.songs.push_back(s);
    });
}
void Session::renameTrack(ID id, String name) {
    edit(
        [&](jaras::Project &p) {
            for (auto &s : p.songs)
                for (auto &t : s.tracks)
                    if (t.id == id)
                        t.name = utf8(name);
        },
        false);
}
void Session::cancelProgramChangeScan() {
    programChangeScanTrack.clear();
    programChangeScanProject.clear();
    programChangeScanBaseline = 0;
}
void Session::toggleProgramChangeScan(const ID &id) {
    if (scanningProgramChange(id)) {
        cancelProgramChangeScan();
        return;
    }
    if (busy || jaras::projectSync::readOnly() || !song()) return;
    for (const auto &track : song()->tracks) {
        if (track.id != id || track.role.id != "programChange") continue;
        programChangeScanBaseline = audio.latestProgramChange(track.midiInput.value_or(0));
        programChangeScanProject = project().id;
        programChangeScanTrack = id;
        return;
    }
}
std::optional<jaras::ProgramChangeMarker> Session::pendingProgramChange(const ID &id) const {
    if (busy || jaras::projectSync::readOnly() || !scanningProgramChange(id) || !song()) return {};
    for (const auto &track : song()->tracks) {
        if (track.id != id || track.role.id != "programChange") continue;
        const auto packet = audio.latestProgramChange(track.midiInput.value_or(0));
        if (!packet || packet == programChangeScanBaseline) return {};
        return jaras::ProgramChangeMarker{uuid(), transport().editPosition, int(packet & 127),
            int((packet >> 7) & 15) + 1, {}, track.midiOutput.value_or(0)};
    }
    return {};
}
ID Session::insertProgramChange(const ID &track, jaras::ProgramChangeMarker marker) {
    if(busy || jaras::projectSync::readOnly() || !song())return {};
    const auto found=std::find_if(song()->tracks.begin(),song()->tracks.end(),[&](const auto &t){return t.id==track && t.role.id=="programChange";});
    if(found==song()->tracks.end())return {};
    marker.name=utf8(text(marker.name).trim().substring(0,12));
    if(marker.name.empty())return {};
    if(std::count_if(found->programChanges.begin(),found->programChanges.end(),[&](const auto &m){return std::abs(m.position-marker.position)<.000001;})>=6)
        throw std::runtime_error("O limite é de 6 marcadores de timbre no mesmo ponto.");
    if(!marker.output)marker.output=found->midiOutput;
    if(!marker.output || *marker.output<1 || *marker.output>6)throw std::runtime_error("Escolha uma saída MIDI no Patch.");
    marker.id=uuid();
    editTrackSettings([&](auto &p){for(auto &song:p.songs)for(auto &t:song.tracks)if(t.id==track) {
        t.programChanges.push_back(marker);
        std::stable_sort(t.programChanges.begin(),t.programChanges.end(),[](const auto&a,const auto&b){return a.position<b.position;});
        song.duration=std::max(song.duration,marker.position+1);
    }},false);
    selectedProgramChange=marker.id;
    return marker.id;
}
const jaras::ProgramChangeMarker *Session::selectedProgramMarker() const {
    if(song())for(const auto &t:song()->tracks)for(const auto &m:t.programChanges)if(m.id==selectedProgramChange)return &m;
    return nullptr;
}
bool Session::copyProgramChange() {
    const auto *marker=selectedProgramMarker();if(!marker)return false;
    programChangeClipboard=*marker;programChangePasteReady=true;return true;
}
bool Session::pasteProgramChange() {
    if(!programChangeClipboard || !song())return false;
    for(const auto &track:song()->tracks)if(track.role.id=="programChange") {
        auto marker=*programChangeClipboard;marker.position=transport().editPosition;
        return !insertProgramChange(track.id,marker).empty();
    }
    return false;
}
void Session::removeProgramChange(const ID &track, const ID &marker) {
    if(selectedProgramChange==marker)selectedProgramChange.clear();
    editTrackSettings([&](auto &p){for(auto &song:p.songs)for(auto &t:song.tracks)if(t.id==track)
        t.programChanges.erase(std::remove_if(t.programChanges.begin(),t.programChanges.end(),[&](const auto &m){return m.id==marker;}),t.programChanges.end());},false);
}
void Session::removeTrack(ID id) {
    removeTracks({id});
}
void Session::removeTracks(const std::set<ID> &ids) {
    if (ids.empty() || busy || jaras::projectSync::readOnly()) return;
    if (audio.isRecording()) throw std::runtime_error("Conclua a gravação antes de apagar pistas.");
    auto updated = project();
    for (auto &song : updated.songs) for (const auto &id : ids) trackTree::remove(song, id);
    if (timelineGrid::changesLockedGeometry(project(), updated))
        throw std::runtime_error("Desbloqueie o cadeado para apagar pistas.");
    // The history owns native models, not a JSON round trip of every waveform.
    // Capture only processors that will disappear, preserving their Undo state.
    TimelineHistory before{project()};
    std::set<ID> retained;
    for (const auto &song : updated.songs) for (const auto &track : song.tracks) retained.insert(track.id);
    auto capture=[&](const ID &id, std::optional<std::string> &json) {
        if(!json)return;
        auto settings=JSON::parse(text(*json)); audio.captureExternalEffects(id,settings);
        json=utf8(JSON::toString(settings,true,17));
    };
    bool removed=false;
    for(auto &song:before.project.songs)for(auto &track:song.tracks)if(!retained.count(track.id)) {
        removed=true; capture(track.id,track.fxJSON);
        for(auto &clip:track.clips)capture(clip.id,clip.fxJSON);
    }
    if(!removed)return;
    const auto owned=mediaCleanup::references(project()); observedMedia.insert(owned.begin(),owned.end());
    applyTimelineHistory({std::move(updated)},false);
    undoHistory.emplace_back(std::move(before));
    if(undoHistory.size()>40)undoHistory.pop_front();
    redoHistory.clear();
}
Session::ItemHistory Session::itemHistory(const ItemHistory &targets) const {
    ItemHistory result;
    for (const auto &song : project().songs) for (const auto &track : song.tracks) {
        const auto target = targets.tracks.find(track.id);
        if (target == targets.tracks.end()) continue;
        auto clips = track.clips;
        std::set<ID> retained;
        for (const auto &clip : target->second) retained.insert(clip.id);
        // Capture only plugins belonging to items being removed. Their Undo
        // remains complete even if a later structural edit retires the cache.
        for (auto &clip : clips) if (!retained.count(clip.id) && clip.fxJSON) {
            auto settings = JSON::parse(text(*clip.fxJSON));
            audio.captureExternalEffects(clip.id, settings);
            clip.fxJSON = utf8(JSON::toString(settings, true, 17));
        }
        result.tracks.emplace(track.id, std::move(clips));
    }
    return result;
}
void Session::applyItemHistory(const ItemHistory &state, bool recordHistory, const std::map<ID, ID> &splitSources) {
    syncClock();
    auto before = recordHistory ? itemHistory(state) : ItemHistory{};
    auto updated = project();
    for (auto &song : updated.songs) for (auto &track : song.tracks)
        if (const auto found = state.tracks.find(track.id); found != state.tracks.end()) track.clips = found->second;
    if (timelineGrid::changesLockedGeometry(project(), updated))
        throw std::runtime_error("Desbloqueie o cadeado para apagar ou restaurar itens.");
    auto next = core;
    next.applyProjectEdit(updated);
    // Preserve media ownership, including files referenced only by this Undo.
    const auto owned = mediaCleanup::references(project());
    observedMedia.insert(owned.begin(), owned.end());
    bool refreshed = false;
    if (!graphCancellation && song() && next.currentSong() && preparedSong == song()->id &&
        audio.cacheSplitItems(*next.currentSong(), splitSources))
        refreshed = audio.refreshItemPresence(*next.currentSong());
    core.applyProjectEdit(std::move(updated));
    if (!refreshed) prepareLiveGraph();
    if (recordHistory) {
        undoHistory.emplace_back(std::move(before));
        if (undoHistory.size() > 40) undoHistory.erase(undoHistory.begin());
        redoHistory.clear();
    }
    dirty = true;
    notify();
}
std::set<ID> Session::splitClips(const std::set<ID> &ids, double at) {
    if (jaras::projectSync::readOnly() || busy || !song() || !std::isfinite(at)) return {};
    if (audio.isRecording()) throw std::runtime_error("Conclua a gravação antes de cortar itens.");
    auto edited = *song();
    std::map<ID, ID> sources;
    clipEditing::splitSelected(edited, ids, at, &sources);
    if (sources.empty()) return {};
    ItemHistory next;
    for (const auto &track : edited.tracks)
        if (std::any_of(track.clips.begin(), track.clips.end(), [&](const auto &clip) { return sources.count(clip.id); }))
            next.tracks.emplace(track.id, track.clips);
    applyItemHistory(next, true, sources);
    std::set<ID> rightItems;
    for (const auto &source : sources) rightItems.insert(source.first);
    return rightItems;
}
std::set<ID> Session::quantizeAudioItems(const std::set<ID> &ids, const std::vector<double> &transients,
                                         const audioQuantize::Settings &settings) {
    if (jaras::projectSync::readOnly() || busy || !song() || ids.empty()) return {};
    if (audio.isRecording()) throw std::runtime_error("Conclua a gravação antes de mover itens.");
    if (timelineGrid::itemsLocked(project()))
        throw std::runtime_error("Desbloqueie o cadeado para mover ou redimensionar itens, regiões e marcadores.");
    const auto songID = song()->id;
    auto edited = *song();
    const auto pieces = audioQuantize::quantize(edited, ids, transients, settings);
    if (pieces.empty() || !audioQuantize::changed(*song(), edited, pieces)) return {};
    // The edit can stretch items with elastic points and lengthen the song.
    editTimeline([&](jaras::Project &project) {
        for (auto &candidate : project.songs)
            if (candidate.id == songID) candidate = edited;
    });
    return pieces;
}
std::set<ID> Session::cutAudioItemsAtTransients(const std::set<ID> &ids, const std::vector<double> &transients,
                                                const audioQuantize::Settings &settings) {
    if (jaras::projectSync::readOnly() || busy || !song() || ids.empty()) return {};
    if (audio.isRecording()) throw std::runtime_error("Conclua a gravação antes de cortar itens.");
    if (timelineGrid::itemsLocked(project()))
        throw std::runtime_error("Desbloqueie o cadeado para mover ou redimensionar itens, regiões e marcadores.");
    auto edited = *song();
    std::map<ID, ID> sources;
    const auto pieces = audioQuantize::cutAtTransients(edited, ids, transients, settings, &sources);
    if (pieces.empty() || sources.empty()) return {};
    ItemHistory next;
    for (const auto &track : edited.tracks)
        if (std::any_of(track.clips.begin(), track.clips.end(), [&](const auto &clip) { return pieces.count(clip.id); }))
            next.tracks.emplace(track.id, track.clips);
    applyItemHistory(next, true, sources);
    return pieces;
}
void Session::removeClip(ID id) { removeClips({id}); }
void Session::removeClips(const std::set<ID> &ids) {
    if (jaras::projectSync::readOnly() || busy || ids.empty()) return;
    if (audio.isRecording()) throw std::runtime_error("Conclua a gravação antes de apagar itens.");
    ItemHistory next;
    for (const auto &song : project().songs) for (const auto &track : song.tracks) {
        if (std::none_of(track.clips.begin(), track.clips.end(), [&](const auto &clip) { return ids.count(clip.id); })) continue;
        auto clips = track.clips;
        clips.erase(std::remove_if(clips.begin(), clips.end(), [&](const auto &clip) { return ids.count(clip.id); }), clips.end());
        next.tracks.emplace(track.id, std::move(clips));
    }
    if (!next.tracks.empty()) applyItemHistory(next, true);
}
void Session::renameTimelineLabel(const ID &id, bool region, String name) {
    const auto *grid = song();
    name = name.trim();
    if (!grid || name.isEmpty() || busy || jaras::projectSync::readOnly()) return;
    TimelineNameHistory names{grid->id, {}, {}};
    const auto value = utf8(name);
    auto regionID = region ? std::optional<ID>(id) : std::nullopt;
    if (!region && grid->markers) {
        for (const auto &marker : *grid->markers) {
            if (marker.id != id || !timelineRegionLabels::isNavigationMarker(marker)) continue;
            regionID = marker.sourceRegionID;
            if (!regionID) {
                const auto limited = utf8(name.substring(0, 256));
                if (marker.name != limited) names.markers[id] = limited;
            }
            break;
        }
    }
    if (regionID) {
        const auto part = std::find_if(grid->parts.begin(), grid->parts.end(), [&](const auto& p) { return p.id == *regionID; });
        if (part == grid->parts.end()) return;
        if (part->name != value) names.regions[*regionID] = value;
        if (grid->markers) for (const auto &linked : *grid->markers)
            if (linked.sourceRegionID == regionID && linked.name != value) names.markers[linked.id] = value;
    }
    if (names.regions.empty() && names.markers.empty()) return;
    core.exchangeTimelineNames(names.song, names.regions, names.markers);
    undoHistory.emplace_back(std::move(names));
    if (undoHistory.size() > 40) undoHistory.pop_front();
    redoHistory.clear();
    dirty = true;
    notify();
}
void Session::addMarker(String name, double position, bool section) {
    auto id = song() ? song()->id : ID{};
    edit([&](jaras::Project &p) {
        for (auto &s : p.songs)
            if (s.id == id) {
                if (!s.markers)
                    s.markers.emplace();
                jaras::TimelineMarker m;
                m.id = uuid();
                m.name = utf8(name);
                m.position = jlimit(0.0, s.duration, position);
                m.color = 0xffdc52;
                m.section = section;
                s.markers->push_back(m);
            }
    });
}
void Session::addRegion(String name, double start, double end) {
    if (!song() || !std::isfinite(start) || !std::isfinite(end) || start < 0.0 || end <= start) return;
    const auto id = song()->id;
    editTimeline([&](jaras::Project &p) {
        for (auto &s : p.songs)
            if (s.id == id) {
                if (std::any_of(s.parts.begin(), s.parts.end(), [&](const auto &part) {
                    return std::abs(part.startTime - start) < .000001;
                })) throw std::runtime_error("Já existe uma região começando nesta posição.");
                jaras::Part part;
                part.id = uuid();
                part.name = utf8(name);
                part.startTime = start;
                part.endTime = end;
                part.color = 0x66556a;
                s.duration = std::max(s.duration, end);
                s.parts.push_back(part);
            }
    });
}
void Session::reorderTrack(ID id, ID before) {
    edit([&](jaras::Project &p) {
        for (auto &s : p.songs)
            trackTree::move(s, id, before);
    });
}
void Session::reorderSong(ID id, int direction) {
    edit([&](jaras::Project &p) {
        auto it = std::find_if(p.songs.begin(), p.songs.end(), [&](auto &s) { return s.id == id; });
        if (it == p.songs.end())
            return;
        auto i = (int)std::distance(p.songs.begin(), it), next = i + direction;
        if (next < 0 || next >= (int)p.songs.size())
            return;
        std::iter_swap(it, p.songs.begin() + next);
        if (!p.setlists.empty()) {
            p.setlists[0].songIds.clear();
            for (auto &s : p.songs)
                p.setlists[0].songIds.push_back(s.id);
        }
    });
}
void Session::timerCallback() {
    try {
        if (countingIn && !audio.recordingCountInPlaying()) {
            cancelRecordingCountIn();
            if (audio.outputAvailabilityError().isEmpty() && song()) startRecording();
            else notify();
        }
        if ((transport().playing || transport().subPlay.playing) && audio.outputAvailabilityError().isNotEmpty()) {
            core.execute({jaras::CommandKind::stopAll}); publishTransport(); cancelTransportFadeout();
            message="Audio device disconnected. Playback stopped.";
            if(audioOutputWarning) audioOutputWarning(message);
            notify();
        }
        if (audio.isRecording() && audio.recordedSamples() > 0 && !audio.transportClockPending() && !audio.state().playing) {
            toggleRecording(true);
            return;
        }
        syncClock();
        if (stopRecordingAtLoopChange()) return;
        audio.setLoopMixer(transport().multiLoop);
        // Auto/region endings can stop playback without going through command().
        // Return those sessions to the idle rate, including hidden project tabs.
        const int hz = countingIn || transport().playing || transport().subPlay.playing ? 60 : 8;
        if (getTimerInterval() != 1000 / hz) startTimerHz(hz);
        updateTransportFadeout();
        if (playbackUpdate || timedPresentation) {
            const auto presentation=presentationTransport();
            if (playbackUpdate) playbackUpdate(presentation);
            if (timedPresentation) timedPresentation(presentation);
        }
        if (!timedPresentation && tick) tick();
    } catch (const std::exception &e) {
        message = String::fromUTF8(e.what());
        core.execute({jaras::CommandKind::stopAll});
        publishTransport();
        cancelTransportFadeout();
        notify();
    }
}
void Session::makeInspectionProject(bool withAudioFixture) {
    // Explicit visual fixture only; the regular launch always opens a real empty project.
    inspection = true;
    newProject(String::fromUTF8("CatLive · Visual inspection"));
    if (withAudioFixture) {
        auto file = mediaDirectory.getChildFile("Stems/Inspection.wav");
        file.getParentDirectory().createDirectory();
        auto stream = file.createOutputStream();
        if (!stream)
            throw std::runtime_error("Could not create inspection audio.");
        WavAudioFormat wav;
        std::unique_ptr<AudioFormatWriter> writer(
            wav.createWriterFor(stream.get(), 48000, 1, 24, {}, 0));
        if (!writer)
            throw std::runtime_error("Could not create inspection WAV writer.");
        stream.release();
        AudioBuffer<float> tone(1, 96000);
        for (int i = 0; i < tone.getNumSamples(); ++i)
            tone.setSample(0, i,
                           .5f * (float)std::sin(i * MathConstants<double>::twoPi * 997 / 48000.));
        if (!writer->writeFromAudioSampleBuffer(tone, 0, tone.getNumSamples()))
            throw std::runtime_error("Could not write inspection audio.");
    }
    edit([withAudioFixture](jaras::Project &p) {
        auto &song = p.songs.front();
        song.name = "SHOW AO VIVO";
        song.duration = 240;
        song.bpm = 124;
        for (int i = 0; i < 32; ++i) {
            const StringArray names{
                "Click",   "Guia",     "Drums",         String::fromUTF8("Percussão"),
                "Bass",    "Guitar L", "Guitar R",      "Keys",
                "Strings", "Sanfona",  "Backing Vocal", "FX"};
            const StringArray roles{"click", "guide",     "drums",        "drums",
                                    "bass",  "guitar",    "guitar",       "keys",
                                    "keys",  "accordion", "backingVocal", "fx"};
            jaras::Track t;
            t.id = uuid();
            t.name = utf8(names[i % 12] + (i >= 12 ? " " + String(i / 12 + 1) : String()));
            t.role.id = utf8(roles[i % 12]);
            for (int section = 0; section < 4; ++section) {
                jaras::AudioClip c;
                c.id = uuid();
                c.name = t.name;
                c.startTime = section * 60.;
                c.duration = 58;
                if (withAudioFixture && i == 0 && section == 0)
                    c.audioFile = jaras::AudioFile{"Stems/Inspection.wav", {}};
                for (int j = 0; j < 512; ++j)
                    c.waveform.push_back(.08 + .65 * std::abs(std::sin(j * .63 + i)) *
                                                   std::abs(std::sin(j * .027 + section)));
                t.clips.push_back(c);
            }
            song.tracks.push_back(t);
        }
        for (int i = 0; i < 4; ++i)
            song.parts.push_back(
                {uuid(),
                 utf8(StringArray{"INTRO", "VERSO", String::fromUTF8("REFRÃO"), "FINAL"}[i]),
                 i * 60., (i + 1) * 60., (unsigned)(i % 2 ? 0x77515b : 0x605061)});
        for (int i = 0; i < 24; ++i) {
            song.parts.push_back(
                {uuid(), utf8(String::fromUTF8("Música ") + String(i + 1).paddedLeft('0', 2)),
                 240.0 + i * 60, 300.0 + i * 60, (unsigned)(0x7799aa + i * 111)});
        }
        song.duration = 1680;
        song.markers.emplace();
        for (int part = 0; part < 4; ++part)
            for (int section = 0; section < 2; ++section) {
                jaras::TimelineMarker marker;
                marker.id = uuid();
                marker.name = section == 0 ? "VERSO" : "REFRÃO";
                marker.position = part * 60. + (section + 1) * 20.;
                marker.section = true;
                song.markers->push_back(marker);
            }
        for (int i = 0; i < 24; ++i) {
            auto extra = emptySong(String::fromUTF8("Música ") + String(i + 1).paddedLeft('0', 2));
            p.setlists[0].songIds.push_back(extra.id);
            p.songs.push_back(extra);
        }
    });
    dirty = false;
    message = String::fromUTF8("VISUAL TEST · NO AUDIO");
    notify();
}
} // namespace catlive

namespace catlive {
void Session::applyProjectSync(const jaras::projectSync::Frame &frame, double elapsed, bool first, std::optional<ID> focused) {
    if(canPlay && !canPlay()) throw std::runtime_error("Project Sync: playback access is unavailable.");
    syncClock();
    const auto oldSong=transport().songId;
    const auto oldRegion=transport().regionId;
    const auto oldExclusiveTracks=project().regionSetlist ? project().regionSetlist->subplayExclusiveTrackIDs : std::nullopt;
    bool mixerChanged=false;
    const bool changed=core.applyProjectSync(frame, elapsed, first, &mixerChanged);
    const auto exclusiveTracks=project().regionSetlist ? project().regionSetlist->subplayExclusiveTrackIDs : std::nullopt;
    if(mixerChanged || oldExclusiveTracks!=exclusiveTracks) {dirty=true;if(song())audio.setMixer(project(),*song());}
    if(focused) {
        auto source=*focused;
        if(project().regionSetlist) for(const auto &playlist:project().regionSetlist->playlists)
            if(playlist.id==project().regionSetlist->selectedId) source=playlist.resolvedRegionId(source);
        if(!song() || !std::any_of(song()->parts.begin(),song()->parts.end(),[&](const auto &part){return part.id==source;})) focused.reset();
    }
    const bool focusChanged=focusedRegion!=focused;
    if(focusChanged) {focusedRegion=focused;++setlistFocusRevision;}
    if(changed) {
        if(oldSong!=transport().songId) { prepare(); }
        publishTransport();
    }
    if(oldSong!=transport().songId || oldRegion!=transport().regionId) {
        if(selectionChanged) selectionChanged();
    }
    const bool displayEdited = !frame.heights.empty() || !frame.tunings.empty();
    if (displayEdited) {
        dirty = true;
        ++revision;
        if (!frame.tunings.empty() && song()) {
            if (graphCancellation) prepareLiveGraph();
            else for (const auto& t : frame.tunings) audio.refreshRegionPitch(*song(), t.id);
        }
    }
    if(mixerChanged || focusChanged || displayEdited || first) notify();
    if(playbackUpdate) playbackUpdate(transport());
    if(tick) tick();
}
}
