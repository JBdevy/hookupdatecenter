#pragma once

#include <juce_audio_processors/juce_audio_processors.h>
#include <algorithm>
#include <array>
#include <atomic>
#include <cstdint>
#include <functional>
#include <optional>
#include <map>
#include <span>
#include <vector>

namespace bronze
{
constexpr int blockSize = 256;
constexpr int pcmScale = 1 << 23;
constexpr size_t maxExplicitZones = 128 * 127;

struct Loop
{
    int start = 0;
    int end = 0; // exclusive
};

struct Sample
{
    int note = 60;
    int keyLow = 60, keyHigh = 60;
    int velocity = 96, velocityLow = 1, velocityHigh = 127;
    int sustain = 0;
    int endFrame = 0; // zero keeps the complete captured audio available
    std::vector<std::span<const std::int32_t>> channels;
    std::optional<Loop> loop;
    // Playback and export gain, applied without changing the captured PCM.
    double gain = 1.0;

    int originalFrames() const { return channels.empty() ? 0 : static_cast<int>(channels.front().size()); }
    int frames() const { return endFrame > 0 ? std::min(endFrame, originalFrames()) : originalFrames(); }
    bool validLoop(Loop points) const;
    // Frames before the loop end that fade into the audio before the loop start,
    // so the jump back is continuous even when the two points are not identical.
    int loopFade() const;
    double valueAt(size_t channel, int frame, bool crossfade = true) const;
    int at(size_t channel, int frame) const;
};

struct VelocityLayer
{
    int trigger = 96;
    int low = 1;
    int high = 127;
};

struct KeyZone
{
    int root = 60;
    int low = 60;
    int high = 60;
    std::vector<VelocityLayer> layers;
};

struct Settings
{
    int low = 21, high = 108, step = 3, rate = 44100;
    int channels = 2;
    std::vector<VelocityLayer> layers { VelocityLayer {} };
    std::map<int, std::vector<VelocityLayer>> individualLayers;
    std::optional<std::vector<int>> markedNotes;
    std::map<int, std::pair<int, int>> keyRanges;
    std::optional<std::vector<KeyZone>> explicitZones;
    double hold = 2.5, tail = 0.75;
    float gainDb = 0.0f;
    bool realtime = false;
    // Default: note on, Hold, note off, Release, with early cutoff below -80 dBFS.
    // Noise: the 2 s after note off. Damper: pedal down and up, each until -60 dB.
    enum Mode { standard = 0, noise = 1, damper = 2 };
    int mode = standard;
};

struct CapturedAudio
{
    explicit CapturedAudio(const juce::File& directory)
        : temporary(directory.getChildFile("bronze-capture.pcm")) {}

    juce::TemporaryFile temporary;
    std::unique_ptr<juce::MemoryMappedFile> mapping;
};

struct Session
{
    std::unique_ptr<CapturedAudio> audio;
    int rate = 44100;
    std::vector<Sample> samples;
    size_t silentLayers = 0;
    std::optional<std::pair<int, int>> firstSilentLayer;
    juce::String bankName, samplePrefix;
};

class Instrument
{
public:
    virtual ~Instrument() = default;
    virtual juce::String name() const = 0;
    virtual void prepare(int rate, bool realtime) = 0;
    virtual void finish() = 0;
    virtual int inputs() const = 0;
    // Canais lidos como saída: o par principal do instrumento.
    virtual int outputs() const = 0;
    virtual int latencySamples() const = 0;
    // Canais que o buffer de processamento precisa ter (todas as entradas e saídas ativas).
    virtual int channels() const { return std::max(inputs(), outputs()); }
    virtual void position(std::int64_t frame) = 0;
    virtual void process(juce::AudioBuffer<float>&, juce::MidiBuffer&) = 0;
    virtual std::unique_ptr<juce::Component> editor() = 0;
};

using Progress = std::function<void(float)>;
using CaptureNote = std::function<void(int note, int velocity)>;
using Cancel = std::function<bool()>;

class OutputMeter
{
public:
    void observe(const juce::AudioBuffer<float>&, int start, int length, int channels, float gain = 1.0f);
    std::array<float, 2> read();

private:
    std::array<std::atomic<float>, 2> levels {};
};

std::vector<VelocityLayer> makeLayers(const std::vector<int>& triggers);
bool validLayers(const std::vector<VelocityLayer>&);
std::vector<KeyZone> makeZones(const Settings&);
// Path of a plugin file/bundle, or an Audio Unit identifier ("AudioUnit:...") on macOS.
std::unique_ptr<Instrument> openInstrument(const juce::String& fileOrIdentifier);
// Installed Audio Unit instruments (AUv2 and AUv3) as [{ name, identifier }]; empty off macOS.
juce::var listAudioUnits();
// Reads one VST3 in a scanner process: { name, vendor, instrument }.
juce::var scanVst3(const juce::String& path);
std::optional<Loop> findLoop(const Sample&, int rate, const Cancel& cancelled);
// Set up and release the instrument on the UI thread around the worker's capture.
Session capture(Instrument&, const Settings&, const Progress&, const Cancel&, OutputMeter&, const CaptureNote&);
juce::String noteName(int note);
}
