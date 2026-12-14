#include "RegionVideoExport.h"
#include "Localization.h"
#include "ProjectCodec.h"
#include "AudioExport.h"
#include "AudioFormats.h"
#include "MediaSource.h"
#include "ProjectionSelection.h"
#include "../../Core/Project/Models.hpp"
#include "../../Core/Tracks/ItemFade.hpp"
#include <mfapi.h>
#include <mfidl.h>
#include <mfreadwrite.h>
#include <wrl/client.h>
#include <cstdint>

namespace catlive::regionVideoExport {
namespace {
using Microsoft::WRL::ComPtr;
constexpr int audioRate = 48000;
constexpr double maximumDuration = 20 * 60;

struct Apartment {
    HRESULT result = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    ~Apartment() { if (SUCCEEDED(result)) CoUninitialize(); }
};
void check(HRESULT result, const char *step) {
    if (FAILED(result))
        throw std::runtime_error(std::string("Não foi possível gravar o vídeo (") + step + ", Windows " +
                                 std::to_string((unsigned long)result) + ").");
}
void stopIfCancelled(const std::atomic<bool> &cancel) {
    if (cancel.load()) throw std::runtime_error(utf8(localization::translate("Export canceled.")));
}

bool imagePath(const std::string &path) {
    const auto extension = text(path).fromLastOccurrenceOf(".", false, false).toLowerCase();
    return StringArray::fromTokens("png;jpg;jpeg;bmp;gif;tif;tiff", ";", {}).contains(extension);
}
bool isImage(const jaras::AudioClip &clip) {
    return (clip.audioFile || clip.adjustedVideo) && imagePath(projectionPath(clip));
}
bool belongs(const jaras::Song &song, const jaras::AudioClip &clip, const jaras::ID &root) {
    return jaras::regionOwns(song, root, song.regionOwnershipInitialized ? clip.regionOwnerID
                                                                         : jaras::regionOwnerAt(song, clip.startTime));
}

// The region's projection items. Images are left out when the user declines them.
jaras::Song visualSong(const jaras::Song &song, const jaras::Part &region, bool images) {
    auto copy = song;
    for (auto &track : copy.tracks)
        track.clips.erase(std::remove_if(track.clips.begin(), track.clips.end(), [&](const jaras::AudioClip &clip) {
            return clip.text || !projectionMedia(clip) || (!images && isImage(clip)) ||
                   clip.startTime >= region.endTime || clip.startTime + clip.duration <= region.startTime ||
                   !belongs(song, clip, region.id);
        }), track.clips.end());
    return copy;
}

struct Segment {
    double start = 0, end = 0;
    std::optional<jaras::AudioClip> clip; // the visual item on screen, or none for black
};

// Splits the region where the picture can change and asks the projection rule
// (firstProjectionItem: the first unmuted track from the top) what is on screen.
std::vector<Segment> segments(const jaras::Song &song, double start, double end) {
    std::vector<double> cuts{start, end};
    for (const auto &track : song.tracks)
        for (const auto &clip : track.clips) {
            cuts.push_back(clip.startTime);
            cuts.push_back(clip.startTime + clip.duration);
            if (clip.adjustedVideo)
                for (const auto &point : clip.adjustedVideo->points) cuts.push_back(clip.startTime + point.time);
        }
    std::sort(cuts.begin(), cuts.end());
    cuts.erase(std::remove_if(cuts.begin(), cuts.end(), [&](double t) { return t < start || t > end; }), cuts.end());
    cuts.erase(std::unique(cuts.begin(), cuts.end()), cuts.end());
    std::vector<Segment> result;
    for (size_t i = 0; i + 1 < cuts.size(); ++i) {
        const double a = cuts[i], b = cuts[i + 1];
        if (b - a <= 0.000001) continue;
        Segment segment{a, b, {}};
        const double middle = (a + b) / 2;
        if (const auto *found = firstProjectionItem(song, middle, "video")) {
            auto visual = *found;
            if (found->adjustedVideo) {
                // Same mapping as the projection window (Projection.cpp).
                const auto clock = projectionClock(*found, middle);
                visual.sourceOffset = clock.first - (middle - found->startTime) * clock.second;
                visual.playbackRate = clock.second;
                visual.loopStart = found->adjustedVideo->loopStart;
                visual.loopLength = found->adjustedVideo->loopLength;
            }
            segment.clip = std::move(visual);
        }
        result.push_back(std::move(segment));
    }
    return result;
}

// The source time on screen at a timeline position, with the item's loop.
double sourceTime(const jaras::AudioClip &clip, double position) {
    double source = clip.sourceOffset + (position - clip.startTime) * clip.playbackRate;
    if (clip.loopLength && *clip.loopLength > 0) {
        const double origin = clip.loopStart.value_or(clip.sourceOffset), length = *clip.loopLength;
        double phase = std::fmod(source - origin, length);
        if (phase < 0) phase += length;
        source = origin + phase;
    }
    return source;
}

juce::Rectangle<int> fitted(int width, int height, int boxWidth, int boxHeight) {
    if (width <= 0 || height <= 0) return {};
    const double scale = std::min(double(boxWidth) / width, double(boxHeight) / height);
    const int w = std::max(2, int(std::lround(width * scale)) / 2 * 2), h = std::max(2, int(std::lround(height * scale)) / 2 * 2);
    return {(boxWidth - w) / 2, (boxHeight - h) / 2, std::min(w, boxWidth), std::min(h, boxHeight)};
}

// The sound of whichever video is on screen, cut and timed like the picture.
// Images and gaps are silent.
void originalAudio(const std::vector<Segment> &parts, double regionStart, double duration, const File &media,
                   const File &output, std::atomic<bool> &cancel, const std::function<void(double)> &progress) {
    AudioFormatManager formats;
    registerAudioFormats(formats);
    std::map<String, std::unique_ptr<AudioFormatReader>> readers;
    WavAudioFormat wav;
    auto stream = std::make_unique<FileOutputStream>(output);
    if (!stream->openedOk()) throw std::runtime_error("Não foi possível criar o áudio temporário.");
    std::unique_ptr<AudioFormatWriter> writer(wav.createWriterFor(stream.get(), audioRate, 2, 16, {}, 0));
    if (!writer) throw std::runtime_error("Não foi possível criar o áudio temporário.");
    stream.release();
    const auto total = int64(std::llround(duration * audioRate));
    int64 written = 0;
    AudioBuffer<float> block(2, 4096);
    auto silence = [&](int64 until) {
        block.clear();
        while (written < until) {
            const int count = int(std::min<int64>(block.getNumSamples(), until - written));
            writer->writeFromAudioSampleBuffer(block, 0, count);
            written += count;
        }
    };
    AudioBuffer<float> input;
    for (const auto &part : parts) {
        stopIfCancelled(cancel);
        if (!part.clip || isImage(*part.clip)) continue;
        const auto &clip = *part.clip;
        const auto path = text(projectionPath(clip));
        auto &reader = readers[path];
        if (!reader) {
            try { reader.reset(formats.createReaderFor(ProjectCodec::resolveMedia(media, projectionPath(clip)))); }
            catch (...) {}
        }
        const double rate = clip.playbackRate;
        if (!reader || reader->sampleRate <= 0 || !(rate > 0)) continue;
        const double length = double(reader->lengthInSamples) / reader->sampleRate;
        for (double cursor = part.start; cursor < part.end - 0.000001;) {
            const double from = sourceTime(clip, cursor);
            double finish = part.end;
            if (clip.loopLength && *clip.loopLength > 0) {
                const double origin = clip.loopStart.value_or(clip.sourceOffset);
                finish = std::min(finish, cursor + std::max(0.000001, origin + *clip.loopLength - from) / rate);
            }
            if (from < 0) { cursor = std::min(finish, cursor + -from / rate); continue; }
            if (from >= length) { cursor = finish; continue; }
            const double to = std::min(length, from + (finish - cursor) * rate);
            const auto first = int64(std::llround((cursor - regionStart) * audioRate));
            const auto last = std::min(total, int64(std::llround((cursor + (to - from) / rate - regionStart) * audioRate)));
            silence(first);
            const double ratio = reader->sampleRate * rate / audioRate;
            LagrangeInterpolator interpolators[2];
            auto position = int64(std::floor(from * reader->sampleRate));
            while (written < last) {
                stopIfCancelled(cancel);
                const int count = int(std::min<int64>(block.getNumSamples(), last - written));
                const int needed = int(std::ceil(count * ratio)) + 8;
                input.setSize(2, needed, false, false, true);
                input.clear();
                reader->read(&input, 0, needed, position, true, true);
                if (reader->numChannels == 1) input.copyFrom(1, 0, input, 0, 0, needed);
                int used = 0;
                for (int channel = 0; channel < 2; ++channel)
                    used = interpolators[channel].process(ratio, input.getReadPointer(channel), block.getWritePointer(channel), count);
                position += used;
                writer->writeFromAudioSampleBuffer(block, 0, count);
                written += count;
                progress(double(written) / double(std::max<int64>(1, total)));
            }
            cursor = finish;
        }
    }
    silence(total);
}

// H.264 + AAC in an .mp4 through the Windows Media Foundation sink writer.
class MovieWriter {
    ComPtr<IMFSinkWriter> sink;
    DWORD videoStream = 0, audioStream = 0;
    int width, height, fps;
    bool finished = false;

    static ComPtr<IMFMediaType> videoType(GUID subtype, int width, int height, int fps) {
        ComPtr<IMFMediaType> type;
        check(MFCreateMediaType(&type), "video type");
        check(type->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video), "video type");
        check(type->SetGUID(MF_MT_SUBTYPE, subtype), "video type");
        check(type->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive), "video type");
        check(MFSetAttributeSize(type.Get(), MF_MT_FRAME_SIZE, UINT32(width), UINT32(height)), "video size");
        check(MFSetAttributeRatio(type.Get(), MF_MT_FRAME_RATE, UINT32(fps), 1), "frame rate");
        check(MFSetAttributeRatio(type.Get(), MF_MT_PIXEL_ASPECT_RATIO, 1, 1), "pixel aspect");
        return type;
    }
    static ComPtr<IMFMediaType> audioType(GUID subtype, UINT32 bytesPerSecond) {
        ComPtr<IMFMediaType> type;
        check(MFCreateMediaType(&type), "audio type");
        check(type->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Audio), "audio type");
        check(type->SetGUID(MF_MT_SUBTYPE, subtype), "audio type");
        check(type->SetUINT32(MF_MT_AUDIO_BITS_PER_SAMPLE, 16), "audio type");
        check(type->SetUINT32(MF_MT_AUDIO_SAMPLES_PER_SECOND, audioRate), "audio type");
        check(type->SetUINT32(MF_MT_AUDIO_NUM_CHANNELS, 2), "audio type");
        check(type->SetUINT32(MF_MT_AUDIO_AVG_BYTES_PER_SECOND, bytesPerSecond), "audio type");
        return type;
    }
    void write(DWORD stream, const void *bytes, DWORD size, LONGLONG time, LONGLONG duration) {
        ComPtr<IMFMediaBuffer> buffer;
        check(MFCreateMemoryBuffer(size, &buffer), "buffer");
        BYTE *data = nullptr;
        check(buffer->Lock(&data, nullptr, nullptr), "buffer");
        std::memcpy(data, bytes, size);
        buffer->Unlock();
        check(buffer->SetCurrentLength(size), "buffer");
        ComPtr<IMFSample> sample;
        check(MFCreateSample(&sample), "sample");
        check(sample->AddBuffer(buffer.Get()), "sample");
        check(sample->SetSampleTime(time), "sample");
        check(sample->SetSampleDuration(duration), "sample");
        check(sink->WriteSample(stream, sample.Get()), "write");
    }

public:
    MovieWriter(const File &file, int w, int h, int rate, bool withAudio) : width(w), height(h), fps(rate) {
        static const HRESULT startup = MFStartup(MF_VERSION);
        check(startup, "Media Foundation");
        ComPtr<IMFAttributes> attributes;
        check(MFCreateAttributes(&attributes, 2), "attributes");
        attributes->SetUINT32(MF_READWRITE_ENABLE_HARDWARE_TRANSFORMS, TRUE);
        attributes->SetGUID(MF_TRANSCODE_CONTAINERTYPE, MFTranscodeContainerType_MPEG4);
        check(MFCreateSinkWriterFromURL(file.getFullPathName().toWideCharPointer(), nullptr, attributes.Get(), &sink), "file");
        auto output = videoType(MFVideoFormat_H264, width, height, fps);
        check(output->SetUINT32(MF_MT_AVG_BITRATE, UINT32(std::min(60.e6, double(width) * height * fps * 0.15))), "bitrate");
        check(sink->AddStream(output.Get(), &videoStream), "H.264");
        auto input = videoType(MFVideoFormat_NV12, width, height, fps);
        input->SetUINT32(MF_MT_YUV_MATRIX, MFVideoTransferMatrix_BT709);
        input->SetUINT32(MF_MT_VIDEO_NOMINAL_RANGE, MFNominalRange_16_235);
        check(sink->SetInputMediaType(videoStream, input.Get(), nullptr), "H.264 input");
        if (withAudio) {
            check(sink->AddStream(audioType(MFAudioFormat_AAC, 24000).Get(), &audioStream), "AAC");
            auto pcm = audioType(MFAudioFormat_PCM, audioRate * 4);
            check(pcm->SetUINT32(MF_MT_AUDIO_BLOCK_ALIGNMENT, 4), "AAC input");
            check(sink->SetInputMediaType(audioStream, pcm.Get(), nullptr), "AAC input");
        }
        check(sink->BeginWriting(), "start");
    }
    ~MovieWriter() { if (!finished && sink) sink->Finalize(); }

    // BGRA picture to NV12 (BT.709, video range), then one H.264 frame.
    void frame(const Image &picture, int index) {
        std::vector<std::uint8_t> nv12(size_t(width) * height * 3 / 2);
        const Image::BitmapData pixels(picture, Image::BitmapData::readOnly);
        auto *luma = nv12.data();
        auto *chroma = nv12.data() + size_t(width) * height;
        for (int y = 0; y < height; y += 2) {
            for (int x = 0; x < width; x += 2) {
                int u = 0, v = 0;
                for (int dy = 0; dy < 2; ++dy)
                    for (int dx = 0; dx < 2; ++dx) {
                        const auto *p = pixels.getPixelPointer(x + dx, y + dy);
                        const int b = p[0], g = p[1], r = p[2];
                        luma[size_t(y + dy) * width + x + dx] = std::uint8_t(((47 * r + 157 * g + 16 * b + 128) >> 8) + 16);
                        u += ((-26 * r - 87 * g + 112 * b + 128) >> 8) + 128;
                        v += ((112 * r - 102 * g - 10 * b + 128) >> 8) + 128;
                    }
                chroma[size_t(y / 2) * width + x] = std::uint8_t(jlimit(0, 255, u / 4));
                chroma[size_t(y / 2) * width + x + 1] = std::uint8_t(jlimit(0, 255, v / 4));
            }
        }
        const auto start = LONGLONG(std::llround(index * 1e7 / fps)), next = LONGLONG(std::llround((index + 1) * 1e7 / fps));
        write(videoStream, nv12.data(), DWORD(nv12.size()), start, next - start);
    }
    void sound(const std::int16_t *interleaved, int frames, int64 first) {
        const auto start = LONGLONG(std::llround(first * 1e7 / audioRate)), next = LONGLONG(std::llround((first + frames) * 1e7 / audioRate));
        write(audioStream, interleaved, DWORD(frames * 4), start, next - start);
    }
    void finish() { check(sink->Finalize(), "finish"); finished = true; }
};
}

bool hasImages(const jaras::Song &song, const jaras::Part &region) {
    for (const auto &track : visualSong(song, region, true).tracks)
        for (const auto &clip : track.clips)
            if (isImage(clip)) return true;
    return false;
}

File run(const jaras::Project &project, const jaras::Song &song, const jaras::Part &region, const File &media,
         const File &destination, const Options &options, std::atomic<bool> &cancel,
         const std::function<void(double)> &progress) {
    const Apartment apartment;
    const double duration = region.endTime - region.startTime;
    if (!(duration > 0)) throw std::runtime_error(utf8(localization::translate("Invalid video duration.")));
    if (duration > maximumDuration)
        throw std::runtime_error(utf8(localization::translate("The maximum video duration is 20 minutes, including gaps.")));
    const auto parts = segments(visualSong(song, region, options.includeImages), region.startTime, region.endTime);
    if (std::none_of(parts.begin(), parts.end(), [](const Segment &part) { return part.clip.has_value(); }))
        throw std::runtime_error(utf8(localization::translate(options.includeImages ? "This region has no videos or images."
                                                                                    : "This region has no videos.")));
    if (!destination.isDirectory() && destination.createDirectory().failed())
        throw std::runtime_error("Não foi possível criar a pasta de destino.");
    const auto scratch = File::getSpecialLocation(File::tempDirectory).getChildFile("catlive-region-video-" + Uuid().toString());
    if (scratch.createDirectory().failed()) throw std::runtime_error("Não foi possível criar a pasta temporária.");
    struct Cleanup { File folder; ~Cleanup() { folder.deleteRecursively(); } } cleanup{scratch};

    // Sound first (up to 25%), then the picture.
    File sound;
    const double soundShare = options.audio == RegionVideoAudio::none ? 0 : 0.25;
    if (options.audio == RegionVideoAudio::region) {
        ExportRequest request;
        request.directory = scratch;
        ExportJob job;
        job.name = "mix.wav"; job.fileNameStem = "mix";
        job.start = region.startTime; job.end = region.endTime;
        if (region.parentRegionID) job.minimumClipStart = region.startTime;
        request.jobs = {job};
        request.encodings[0].format = "WAV"; request.encodings[0].bits = 16;
        request.encodings[0].rate = audioRate; request.encodings[0].channels = 2;
        audioExport::render(project, song, media, request, cancel, [&](double fraction) { progress(fraction * soundShare); });
        sound = scratch.getChildFile(job.name);
    } else if (options.audio == RegionVideoAudio::original) {
        sound = scratch.getChildFile("original.wav");
        originalAudio(parts, region.startTime, duration, media, sound, cancel, [&](double fraction) { progress(fraction * soundShare); });
    }
    stopIfCancelled(cancel);
    std::unique_ptr<AudioFormatReader> soundReader;
    if (sound.existsAsFile()) {
        WavAudioFormat wav;
        soundReader.reset(wav.createReaderFor(sound.createInputStream().release(), true));
    }

    // Open every video once; the fastest one sets the frame rate (24 to 60 fps).
    std::map<String, std::unique_ptr<ExportVideoFrames>> videos;
    std::map<String, Image> stills;
    double fastest = 0;
    for (const auto &part : parts) {
        if (!part.clip || isImage(*part.clip)) continue;
        const auto path = text(projectionPath(*part.clip));
        if (videos.count(path)) continue;
        try {
            auto reader = std::make_unique<ExportVideoFrames>(ProjectCodec::resolveMedia(media, projectionPath(*part.clip)));
            fastest = std::max(fastest, reader->frameRate());
            videos[path] = std::move(reader);
        } catch (const std::exception &) { videos[path] = nullptr; } // an unreadable video stays black
    }
    const int fps = fastest > 0 ? int(jlimit(24., 60., std::round(fastest))) : 30;
    const int width = std::max(2, options.width / 2 * 2), height = std::max(2, options.height / 2 * 2);

    auto output = destination.getNonexistentChildFile(File::createLegalFileName(text(region.name).trim().isEmpty() ? String("Video") : text(region.name).trim()), ".mp4");
    bool complete = false;
    struct Discard { File &file; bool &done; ~Discard() { if (!done) file.deleteFile(); } } discard{output, complete};
    {
        MovieWriter writer(output, width, height, fps, soundReader != nullptr);
        Image canvas(Image::ARGB, width, height, true, SoftwareImageType());
        const auto frames = std::max<int64>(1, int64(std::ceil(duration * fps - 0.000001)));
        const auto totalSamples = int64(std::llround(duration * audioRate));
        int64 samplesWritten = 0;
        AudioBuffer<float> soundBlock(2, 4800);
        std::vector<std::int16_t> interleaved;
        size_t index = 0;
        for (int64 frame = 0; frame < frames; ++frame) {
            stopIfCancelled(cancel);
            const double position = region.startTime + double(frame) / fps;
            while (index + 1 < parts.size() && position >= parts[index].end) ++index;
            canvas.clear(canvas.getBounds(), Colours::black);
            if (index < parts.size() && parts[index].clip) {
                const auto &clip = *parts[index].clip;
                const auto path = text(projectionPath(clip));
                if (isImage(clip)) {
                    auto &still = stills[path];
                    if (still.isNull()) {
                        try {
                            const auto image = ImageFileFormat::loadFrom(ProjectCodec::resolveMedia(media, projectionPath(clip)));
                            const auto area = fitted(image.getWidth(), image.getHeight(), width, height);
                            if (image.isValid() && !area.isEmpty()) {
                                still = Image(Image::ARGB, width, height, true, SoftwareImageType());
                                Graphics g(still);
                                g.fillAll(Colours::black);
                                g.setImageResamplingQuality(Graphics::highResamplingQuality);
                                g.drawImage(image, area.toFloat(), RectanglePlacement::stretchToFit);
                            }
                        } catch (...) {}
                    }
                    if (still.isValid()) { Graphics g(canvas); g.drawImageAt(still, 0, 0); }
                } else if (auto found = videos.find(path); found != videos.end() && found->second) {
                    const auto area = fitted(found->second->width(), found->second->height(), width, height);
                    found->second->draw(sourceTime(clip, position), canvas, area);
                }
                const double fade = jaras::itemFadeGain(clip, position);
                if (fade < 0.999) {
                    Graphics g(canvas);
                    g.setColour(Colours::black.withAlpha(float(jlimit(0., 1., 1 - fade))));
                    g.fillAll();
                }
            }
            writer.frame(canvas, int(frame));
            if (soundReader) {
                const auto until = std::min(totalSamples, int64(std::llround(double(frame + 1) / fps * audioRate)));
                while (samplesWritten < until) {
                    const int count = int(std::min<int64>(soundBlock.getNumSamples(), until - samplesWritten));
                    soundBlock.clear();
                    soundReader->read(&soundBlock, 0, count, samplesWritten, true, true);
                    interleaved.resize(size_t(count) * 2);
                    for (int i = 0; i < count; ++i)
                        for (int channel = 0; channel < 2; ++channel)
                            interleaved[size_t(i) * 2 + channel] = std::int16_t(std::lround(jlimit(-1.f, 1.f, soundBlock.getSample(channel, i)) * 32767));
                    writer.sound(interleaved.data(), count, samplesWritten);
                    samplesWritten += count;
                }
            }
            if (frame % 10 == 0) progress(soundShare + (1 - soundShare) * 0.98 * double(frame) / double(frames));
        }
        writer.finish();
    }
    complete = true;
    progress(1);
    return output;
}
}
