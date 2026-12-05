#include "MediaSource.h"
#include "AudioFormats.h"
#include "Common.h"
#include "../../WindowsNative/Source/AudioFile.h"
#include "../../Core/Audio/SequentialMediaFile.hpp"
#include <array>
#include <filesystem>

namespace catlive {
namespace {
class SequentialWavStream final : public InputStream {
public:
    explicit SequentialWavStream(const File& file) : input(file.getFullPathName().toWideCharPointer()) {}
    int64 getTotalLength() override { return int64(input.size()); }
    int64 getPosition() override { return position; }
    bool setPosition(int64 value) override {
        if (value < 0) return false;
        position = value;
        return true;
    }
    bool isExhausted() override { return position >= getTotalLength(); }
    int read(void *destination, int maximum) override {
        if (maximum <= 0) return 0;
        // A header probe or a seek needs one small window. Contiguous pulls
        // grow the same window up to the normal streaming size.
        const auto count = input.readAt(position, destination, std::size_t(maximum),
                                        [] { return false; }, 16 * 1024, true, true);
        position += int64(count);
        return int(count);
    }
private:
    audio::SequentialMediaFile input;
    int64 position = 0;
};
class GaplessMP3Reader final : public AudioFormatReader {
  public:
    explicit GaplessMP3Reader(std::unique_ptr<native::AudioFile> file)
        : AudioFormatReader(nullptr, "MP3"), audio(std::move(file)) {
        const auto &info = audio->info();
        sampleRate = info.sampleRate;
        numChannels = info.channels;
        lengthInSamples = (int64)info.frameCount;
        bitsPerSample = 32;
        usesFloatingPointData = true;
    }
    bool readSamples(int *const *destination, int channels, int offset,
                     int64 first, int count) override {
        return readCancellable(destination, channels, offset, first, count, {});
    }
    bool readCancellable(int *const *destination, int channels, int offset, int64 first, int count,
                         const std::function<bool()>& cancelled) {
        clearSamplesBeyondAvailableLength(destination, channels, offset, first, count, lengthInSamples);
        if (count <= 0) return true;
        if (first < 0 || channels < 1 || channels > 128) return false;
        std::array<float *, 128> planes{};
        for (int i = 0; i < channels; ++i)
            if (destination[i]) planes[(size_t)i] = reinterpret_cast<float *>(destination[i]) + offset;
        try {
            audio->readFrames((uint64)first, planes.data(), (size_t)channels, (size_t)count, cancelled);
            return true;
        } catch (...) {
            for (int i = 0; i < channels; ++i)
                if (planes[(size_t)i]) std::fill_n(planes[(size_t)i], count, 0.f);
            return false;
        }
    }
  private:
    std::unique_ptr<native::AudioFile> audio;
};
class GaplessMP3Format final : public AudioFormat {
  public:
    GaplessMP3Format() : AudioFormat("MP3 gapless", ".mp3") {}
    Array<int> getPossibleSampleRates() override { return {8000, 11025, 12000, 16000, 22050, 24000, 32000, 44100, 48000}; }
    Array<int> getPossibleBitDepths() override { return {}; }
    bool canDoStereo() override { return true; }
    bool canDoMono() override { return true; }
    bool isCompressed() override { return true; }
    AudioFormatReader *createReaderFor(InputStream *stream, bool deleteIfInvalid) override {
        if (auto *file = dynamic_cast<FileInputStream *>(stream)) {
            if (file->getFile().hasFileExtension("mp3")) try {
                auto audio = std::make_unique<native::AudioFile>(
                    std::filesystem::path(file->getFile().getFullPathName().toWideCharPointer()));
                if (audio->info().format == native::AudioFileFormat::mp3) {
                    auto reader = std::make_unique<GaplessMP3Reader>(std::move(audio));
                    reader->input = stream;
                    return reader.release();
                }
            } catch (...) {}
        }
        if (deleteIfInvalid) delete stream;
        return nullptr;
    }
    std::unique_ptr<AudioFormatWriter> createWriterFor(std::unique_ptr<OutputStream>&,
                                                      const AudioFormatWriterOptions&) override { return {}; }
};
}
bool metersFileReads(const juce::AudioFormatReader &reader) {
    return dynamic_cast<const GaplessMP3Reader*>(&reader) != nullptr ||
        dynamic_cast<const SequentialWavStream*>(reader.input) != nullptr;
}
juce::AudioFormatReader *openStreamingAudio(juce::AudioFormatManager &formats, const juce::File &file,
                                           const std::function<bool()>& cancelled) {
    return openStreamingAudio(formats, file, cancelled, {});
}
juce::AudioFormatReader *openStreamingAudio(juce::AudioFormatManager &formats, const juce::File &file,
                                           const std::function<bool()>& cancelled,
                                           std::shared_ptr<const native::MP3Preparation> prepared) {
    if (cancelled && cancelled()) return nullptr;
    if ((prepared || cancelled) && file.hasFileExtension("mp3")) {
        try {
            auto audio = std::make_unique<native::AudioFile>(
                std::filesystem::path(file.getFullPathName().toWideCharPointer()), cancelled, std::move(prepared));
            if (audio->info().format == native::AudioFileFormat::mp3) return new GaplessMP3Reader(std::move(audio));
        } catch (...) { if (cancelled && cancelled()) return nullptr; }
    }
    if (file.hasFileExtension("wav;wave")) {
        try {
            if (auto *reader = formats.createReaderFor(std::make_unique<SequentialWavStream>(file)))
                return reader;
        } catch (...) { /* Preserve existing decoder fallback for other containers. */ }
    }
    return formats.createReaderFor(file);
}
bool readStreamingAudio(juce::AudioFormatReader &reader, juce::AudioBuffer<float> &pcm, long long first,
                        const std::function<bool()>& cancelled) {
    const auto count = pcm.getNumSamples();
    if (!cancelled) return reader.read(&pcm, 0, count, first, true, true);
    if (auto *mp3 = dynamic_cast<GaplessMP3Reader*>(&reader)) {
        std::array<int *, 128> channels{};
        if (size_t(pcm.getNumChannels()) > channels.size()) return false;
        for (int ch = 0; ch < pcm.getNumChannels(); ++ch)
            channels[size_t(ch)] = reinterpret_cast<int *>(pcm.getWritePointer(ch));
        return !cancelled() && mp3->readCancellable(channels.data(), pcm.getNumChannels(), 0, first, count, cancelled);
    }
    for (int offset = 0; offset < count;) {
        const int amount = std::min(4096, count - offset);
        if (cancelled() || !reader.read(&pcm, offset, amount, first + offset, true, true)) return false;
        offset += amount;
    }
    return !cancelled();
}
void registerAudioFormats(juce::AudioFormatManager &formats) {
    formats.registerFormat(new GaplessMP3Format(), false);
    formats.registerBasicFormats();
    registerMediaSourceFormat(formats);
}
}
