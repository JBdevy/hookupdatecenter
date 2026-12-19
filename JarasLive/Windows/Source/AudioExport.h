#pragma once
#include "AudioEngine.h"
#include "MP3Writer.h"
#include "AiffFloatWriter.h"
#include "ProjectionSelection.h"
#include <filesystem>
namespace catlive {
struct ExportEncoding {
    String format = "WAV";
    int bits = 24, channels = 2, bitrate = 320;
    double rate = 48000;
    bool floatingPoint = false;
};
struct ExportJob {
    String name;
    double start = 0, end = 0;
    ID track, clip;
    int output = 0;
    std::optional<double> minimumClipStart;
    String fileNameStem;
};
struct ExportRequest {
    File directory;
    std::vector<ExportJob> jobs;
    ExportEncoding encodings[2];
    bool preProcessingItems = false;
    std::set<String> replaceExistingFiles;
    std::function<void(var)> diagnostics;
};
struct AudioExportProgress {
    String fileName;
    int completed = 0, total = 0;
    double fraction = 0, overall = 0;
    float peak = 0;
    // Picos por canal do áudio renderizado: waveform = L, waveformRight = R
    // (no mono os dois são iguais). A tela mostra L em cima e R embaixo.
    std::array<float, 600> waveform{}, waveformRight{};
};
namespace audioExport {
inline File preserveExportForReplacement(const File& destination) {
    const std::filesystem::path source(destination.getFullPathName().toWideCharPointer());
    for (;;) {
        // A short sibling also fits when the user's export folder is near MAX_PATH.
        const auto backup = destination.getSiblingFile(text(uuid()).substring(0, 8) + ".bak");
        std::error_code error;
        if (std::filesystem::copy_file(source, backup.getFullPathName().toWideCharPointer(),
                                       std::filesystem::copy_options::none, error))
            return backup;
        if (error != std::errc::file_exists)
            throw std::runtime_error("Não foi possível preservar o arquivo existente.");
    }
}
// The selected item's soundtrack is available even when video playback is muted.
inline bool canExportItem(const jaras::Track &track, const jaras::AudioClip &clip) {
    const auto &media = clip.audioFile ? clip.audioFile : track.audioFile;
    if (!media || clip.midi) return false;
    const auto file = File::getCurrentWorkingDirectory().getChildFile(text(media->path));
    if (file.hasFileExtension("png;jpg;jpeg;gif;heic;heif;tif;tiff;bmp;webp;avif;ico;svg")) return false;
    return jaras::fixedTrackName(track.role).empty() || projectionMedia(clip) ||
           (track.role.id == "video" && file.hasFileExtension("mov;mp4;m4v;avi;mkv;webm;mpg;mpeg;wmv;mts;m2ts"));
}
// Work on a render copy: the document, sources and selected time interval stay intact.
inline jaras::Song itemProcessingSong(jaras::Song song,bool preProcessing) {
    if(!preProcessing)return song;
    for(auto &track:song.tracks) {
        track.volume=1;track.pan=0;track.mute=false;track.solo=false;
        track.phaseInverted.reset();track.fxJSON.reset();track.automationJSON.reset();
        for(auto &clip:track.clips) {
            clip.gain.reset();clip.pan.reset();clip.muted=false;clip.phaseInverted.reset();
            clip.normalizationGain.reset();clip.fadeIn.reset();clip.fadeOut.reset();
            clip.fadeInCurve.reset();clip.fadeInSCurve.reset();clip.fadeOutCurve.reset();clip.fadeOutSCurve.reset();
            clip.fxJSON.reset();clip.fxBypassed.reset();clip.automationJSON.reset();clip.channelMode.reset();
        }
    }
    return song;
}
// Mirrors Application/Export/AudioExportPlan.swift. IDs and timing remain in the shared model.
inline std::vector<ExportJob> plan(const jaras::Project &project, const jaras::Song &song,
                                   int source, int bounds, const String &pattern,
                                   const std::set<ID> &tracks, const std::set<ID> &clips,
                                   const std::set<ID> &regions,
                                   std::optional<std::pair<double, double>> area,
                                   const ExportEncoding &encoding) {
    std::vector<ExportJob> result;
    std::set<String> used;
    auto append = [&](const jaras::Track *track, const jaras::AudioClip *clip,
                      const jaras::Part *region, double start, double end) {
        if (!std::isfinite(start) || !std::isfinite(end) || end <= start)
            return;
        const std::map<String, String> tokens{
            {"%project", text(project.name)},
            {"%track", track ? text(track->name) : "Master"},
            {"%stem", clip    ? File(text(clip->name)).getFileNameWithoutExtension()
                      : track ? text(track->name)
                              : "Master"},
            {"%region", region ? text(region->name) : text(song.name)}};
        String raw;
        for (int i = 0; i < pattern.length();) {
            bool matched = false;
            for (const auto &token : tokens)
                if (pattern.substring(i).startsWith(token.first)) {
                    raw += token.second;
                    i += token.first.length();
                    matched = true;
                    break;
                }
            if (!matched)
                raw += pattern.substring(i, i + 1), ++i;
        }
        auto base = File::createLegalFileName(raw.replaceCharacters("/\\:\r\n", "_____ ").trim())
                        .substring(0, 100);
        if (base.isEmpty())
            base = "Export";
        for (auto extension : {".wav", ".aiff", ".aif", ".mp3"})
            if (base.endsWithIgnoreCase(extension))
                base = base.dropLastCharacters((int)std::strlen(extension));
        const auto upper = base.upToFirstOccurrenceOf(".", false, false).toUpperCase();
        if (StringArray{"CON",  "PRN",  "AUX",  "NUL",  "COM1", "COM2", "COM3", "COM4",
                        "COM5", "COM6", "COM7", "COM8", "COM9", "LPT1", "LPT2", "LPT3",
                        "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9"}
                .contains(upper))
            base = "_" + base;
        if (!track && source == 2 && base != "Master" && !base.endsWith(" Master"))
            base += " Master";
        auto name = base + "." + encoding.format.toLowerCase();
        int suffix = 1;
        while (!used.insert(name.toLowerCase()).second)
            name = base + " - " + String(suffix++).paddedLeft('0', 3) + "." + encoding.format.toLowerCase();
        ExportJob job;
        job.name = name;
        job.fileNameStem = base;
        job.start = start;
        job.end = end;
        if (track)
            job.track = track->id;
        if (clip)
            job.clip = clip->id;
        if (region && region->parentRegionID)
            job.minimumClipStart = region->startTime;
        result.push_back(std::move(job));
    };
    if (source == 3) {
        for (const auto &track : song.tracks)
            for (const auto &clip : track.clips)
                if (clips.count(clip.id) && canExportItem(track, clip)) {
                    const jaras::Part *region = nullptr;
                    for (const auto &part : song.parts)
                        if (clip.startTime >= part.startTime && clip.startTime < part.endTime) {
                            region = &part;
                            break;
                        }
                    append(&track, &clip, region, clip.startTime,
                           clip.startTime + clip.duration);
                }
    } else {
        auto range = [&](const jaras::Part *region, double start, double end) {
            if (source != 1)
                append(nullptr, nullptr, region, start, end);
            if (source != 0)
                for (const auto &track : song.tracks)
                    if (tracks.count(track.id) && jaras::fixedTrackName(track.role).empty())
                        append(&track, nullptr, region, start, end);
        };
        if (bounds == 0) {
            double lastAudioEnd = 0;
            for (const auto &track : song.tracks)
                if (jaras::fixedTrackName(track.role).empty())
                    for (const auto &clip : track.clips)
                        if (clip.audioFile || track.audioFile)
                            lastAudioEnd = std::max(lastAudioEnd, clip.startTime + clip.duration);
            range(nullptr, 0, lastAudioEnd);
        } else if (bounds == 1 && area)
            range(nullptr, area->first, area->second);
        else
            for (const auto &region : song.parts)
                if (bounds == 2 ? regions.count(region.id) : !region.parentRegionID)
                    range(&region, region.startTime, region.endTime);
    }
    return result;
}
inline void appendSecondary(std::vector<ExportJob> &primary, std::vector<ExportJob> secondary) {
    std::set<String> names;
    for (const auto &job : primary)
        names.insert(job.name.toLowerCase());
    for (auto &job : secondary) {
        const auto file = File(job.name);
        const auto base = job.fileNameStem.isNotEmpty() ? job.fileNameStem : file.getFileNameWithoutExtension();
        const auto extension = file.getFileExtension();
        int suffix = 1;
        while (!names.insert(job.name.toLowerCase()).second)
            job.name = base + " - " + String(suffix++).paddedLeft('0', 3) + extension;
        job.output = 1;
        primary.push_back(std::move(job));
    }
}
inline void render(const jaras::Project &project, const jaras::Song &original, const File &media,
                   const ExportRequest &request, std::atomic<bool> &cancel,
                   const std::function<void(double)> &progress,
                   const std::function<void(const AudioExportProgress &)> &preview = {}) {
    if (request.jobs.empty() || request.jobs.size() > 10000)
        throw std::runtime_error("Nenhum arquivo selecionado para exportar.");
    if (request.directory.createDirectory().failed())
        throw std::runtime_error("Não foi possível criar o diretório de saída.");
    for (const auto &job : request.jobs) {
        if (job.name != File(job.name).getFileName() || job.output < 0 || job.output > 1 ||
            !std::isfinite(job.start) || !std::isfinite(job.end) || job.start < 0 ||
            job.end <= job.start)
            throw std::runtime_error("Plano de exportação inválido.");
        if (request.directory.getChildFile(job.name).exists() && !request.replaceExistingFiles.count(job.name))
            throw std::runtime_error(
                "Já existe um arquivo com este nome. Escolha outro nome ou diretório.");
    }
    std::vector<File> published;
    std::vector<std::unique_ptr<TemporaryFile>> staged;
    std::vector<std::pair<File, File>> backups;
    try {
        for (size_t jobIndex = 0; jobIndex < request.jobs.size(); ++jobIndex) {
        if (cancel.load())
            throw std::runtime_error("Exportação cancelada.");
        const auto &job = request.jobs[jobIndex];
        const auto &encoding = request.encodings[job.output];
        if ((encoding.channels != 1 && encoding.channels != 2) ||
            (encoding.bits != 16 && encoding.bits != 24 && encoding.bits != 32) ||
            (encoding.rate != 44100 && encoding.rate != 48000) ||
            (encoding.bitrate != 128 && encoding.bitrate != 160 &&
             encoding.bitrate != 192 && encoding.bitrate != 224 &&
             encoding.bitrate != 256 && encoding.bitrate != 320))
            throw std::runtime_error("Formato de exportação inválido.");
        AudioExportProgress update;
        update.fileName = job.name; update.completed = int(jobIndex); update.total = int(request.jobs.size());
        update.overall = double(jobIndex) / request.jobs.size();
        if (progress) progress(update.overall);
        if (preview) preview(update);
        auto lastPreview = Time::getMillisecondCounterHiRes();
        auto song = itemProcessingSong(original,request.preProcessingItems && !job.clip.empty());
        auto renderProject=project;
        if(!job.clip.empty())renderProject.masterFXJSON.reset();
        const auto prerollStart = std::max(0.0, job.start - 4096.0 / encoding.rate);
        for (auto &track : song.tracks) {
            const bool hadItems = !track.clips.empty();
            track.clips.erase(std::remove_if(track.clips.begin(), track.clips.end(),
                                             [&](const auto &clip) {
                                                 return clip.startTime >= job.end ||
                                                        clip.startTime + clip.duration <= prerollStart ||
                                                        (!job.clip.empty() &&
                                                         clip.id != job.clip) ||
                                                        (job.minimumClipStart &&
                                                         clip.startTime < *job.minimumClipStart);
                                             }),
                              track.clips.end());
            // An emptied clip list must not revive legacy track-level media.
            if ((hadItems && track.clips.empty()) || (!job.clip.empty() && track.id != job.track))
                track.audioFile.reset();
        }
        AudioEngine engine;
        engine.prepareOffline(encoding.rate);
        engine.prepareSong(song, media,
                           renderProject.masterFXJSON ? JSON::parse(text(*renderProject.masterFXJSON)) : var(),
                           &renderProject, nullptr, job.clip);
        engine.setOffline(true);
        engine.setMixer(renderProject, song);
        engine.setExportCapture(job.track);
        engine.extendOfflineDuration(job.end + engine.exportLatencyFrames()/encoding.rate);
        engine.waitForStems();
        if (!engine.missingFiles.isEmpty() || !engine.unsupported.isEmpty())
            throw std::runtime_error(
                "Corrija as mídias ausentes e os efeitos incompatíveis antes de exportar.");
        const auto destination = request.directory.getChildFile(job.name);
        staged.push_back(std::make_unique<TemporaryFile>(destination));
        auto &temporary = *staged.back();
        std::unique_ptr<AudioFormatWriter> writer;
        std::unique_ptr<MP3Writer> mp3;
        std::unique_ptr<AiffFloatWriter> aiffFloat;
        if (encoding.format == "MP3")
            mp3 = std::make_unique<MP3Writer>(temporary.getFile(), (int)encoding.rate,
                                              encoding.channels, encoding.bitrate);
        else if(encoding.format == "AIFF" && encoding.floatingPoint && encoding.bits == 32)
            aiffFloat = std::make_unique<AiffFloatWriter>(temporary.getFile(),encoding.rate,encoding.channels,(int64)std::llround((job.end-job.start)*encoding.rate));
        else {
            auto stream = std::make_unique<FileOutputStream>(temporary.getFile());
            if (!stream->openedOk())
                throw std::runtime_error("Não foi possível abrir o arquivo de saída.");
            WavAudioFormat wav;
            RecordingAiffFormat aiff;
            AudioFormat *format = encoding.format == "WAV"    ? static_cast<AudioFormat *>(&wav)
                                  : encoding.format == "AIFF" ? static_cast<AudioFormat *>(&aiff)
                                                              : nullptr;
            if (!format)
                throw std::runtime_error("Formato de saída desconhecido.");
            if (encoding.floatingPoint && encoding.bits == 32) {
                std::unique_ptr<OutputStream> output(std::move(stream));
                const auto options = AudioFormatWriterOptions{}.withSampleRate(encoding.rate)
                    .withNumChannels(encoding.channels).withBitsPerSample(32)
                    .withSampleFormat(AudioFormatWriterOptions::SampleFormat::floatingPoint);
                writer = format->createWriterFor(output, options);
            } else {
                writer.reset(format->createWriterFor(
                    stream.get(), encoding.rate, (unsigned)encoding.channels, encoding.bits, {}, 0));
                if (writer) stream.release();
            }
            if (!writer)
                throw std::runtime_error("Não foi possível iniciar a codificação.");
        }
        AudioEngine::State state;
        state.playing = true;
        state.position = prerollStart;
        engine.transport(state);
        constexpr int blockSize = 4096;
        AudioBuffer<float> buffer(2, blockSize);
        const int64 warmup = (int64)std::llround((job.start - prerollStart) * encoding.rate) + engine.exportLatencyFrames();
        for (int64 at = 0; at < warmup; at += blockSize) {
            if (cancel.load())
                throw std::runtime_error("Exportação cancelada.");
            engine.render(buffer.getArrayOfWritePointers(), 2,
                          (int)std::min<int64>(blockSize, warmup - at));
        }
        const int64 frames = (int64)std::llround((job.end - job.start) * encoding.rate);
        for (int64 at = 0; at < frames; at += blockSize) {
            if (cancel.load())
                throw std::runtime_error("Exportação cancelada.");
            const int count = (int)std::min<int64>(blockSize, frames - at);
            engine.render(buffer.getArrayOfWritePointers(), 2, count);
            engine.checkStemErrors();
            for (int n = 0; n < count; ++n) {
                if (!std::isfinite(buffer.getSample(0, n)) ||
                    !std::isfinite(buffer.getSample(1, n)))
                    throw std::runtime_error("A renderização produziu áudio inválido.");
                if (encoding.channels == 1)
                    buffer.setSample(0, n, (buffer.getSample(0, n) + buffer.getSample(1, n)) * .5f);
            }
            // Bins are measured from the actual post-processing output, not
            // the source waveform. Include clipping and the mono downmix.
            for (int offset = 0; offset < count;) {
                const int bin = std::min(599, int((at + offset) * 600 / frames));
                const int length = int(std::min<int64>(count - offset, std::max<int64>(1, ((bin + 1) * frames + 599) / 600 - at - offset)));
                const float left = buffer.getMagnitude(0, offset, length);
                const float right = encoding.channels == 1 ? left : buffer.getMagnitude(1, offset, length);
                update.waveform[size_t(bin)] = std::max(update.waveform[size_t(bin)], left);
                update.waveformRight[size_t(bin)] = std::max(update.waveformRight[size_t(bin)], right);
                update.peak = std::max({update.peak, left, right});
                offset += length;
            }
            if (mp3)
                mp3->write(buffer, count);
            else if(aiffFloat) aiffFloat->write(buffer,count);
            else if (!writer->writeFromAudioSampleBuffer(buffer, 0, count))
                throw std::runtime_error("Falha ao gravar o áudio.");
            const auto now = Time::getMillisecondCounterHiRes();
            if (now - lastPreview >= 50 || at + count == frames) {
                update.fraction = double(at + count) / frames;
                update.overall = (jobIndex + update.fraction) / request.jobs.size();
                if (progress) progress(update.overall);
                if (preview) preview(update);
                lastPreview = now;
            }
        }
        if (mp3)
            mp3->finish();
        if(aiffFloat) aiffFloat->finish();
        aiffFloat.reset();
        writer.reset();
        mp3.reset();
        if (request.diagnostics) {
            auto measured=object();put(measured,"preparation",engine.preparationDiagnostics);
            if (!job.clip.empty()) put(measured, "item", text(job.clip));
            put(measured,"render",engine.callbackMetrics.snapshot());request.diagnostics(measured);
        }
        if (engine.getUnderruns())
            throw std::runtime_error("Falha na leitura das mídias durante a exportação.");
        update.completed = int(jobIndex + 1);
        if (preview) preview(update);
        }
        // Finish every render before publishing. Keep originals for rollback
        // if cancellation or a later output fails, including secondary formats.
        if (cancel.load()) throw std::runtime_error("Exportação cancelada.");
        for (size_t i = 0; i < request.jobs.size(); ++i) {
            const auto &job = request.jobs[i];
            const auto destination = request.directory.getChildFile(job.name);
            if (destination.exists()) {
                if (!request.replaceExistingFiles.count(job.name) || !destination.existsAsFile())
                    throw std::runtime_error("O arquivo de saída já existe. Confirme a substituição.");
                backups.emplace_back(destination, preserveExportForReplacement(destination));
            }
            if (!staged[i]->overwriteTargetFileWithTemporary())
                throw std::runtime_error("Não foi possível concluir o arquivo de saída.");
            published.push_back(destination);
        }
    } catch (...) {
        for (const auto &file : published) file.deleteFile();
        // If restoration fails (e.g. disk removed), retain the backup on disk.
        for (const auto &backup : backups) backup.second.moveFileTo(backup.first);
        throw;
    }
    for (const auto &backup : backups) backup.second.deleteFile();
    if (progress)
        progress(1);
}
} // namespace audioExport
} // namespace catlive
