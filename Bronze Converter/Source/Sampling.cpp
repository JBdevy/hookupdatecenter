#include "Sampling.h"
#include <algorithm>
#include <chrono>
#include <cmath>
#include <stdexcept>
#include <thread>

namespace bronze
{
void OutputMeter::observe(const juce::AudioBuffer<float>& audio, int start, int length, int channels, float gain)
{
    if (length <= 0 || channels <= 0)
        return;
    for (int channel = 0; channel < 2; ++channel)
    {
        const float peak = std::min(audio.getMagnitude(std::min(channel, channels - 1), start, length) * gain, 16.0f);
        auto& level = levels[static_cast<size_t>(channel)];
        auto previous = level.load(std::memory_order_relaxed);
        while (peak > previous && !level.compare_exchange_weak(previous, peak, std::memory_order_relaxed)) {}
    }
}

std::array<float, 2> OutputMeter::read()
{
    return { levels[0].exchange(0.0f), levels[1].exchange(0.0f) };
}

bool Sample::validLoop(Loop points) const
{
    return points.start >= 8 && points.end >= points.start + 32
        && points.end <= std::min(sustain, frames() - 8);
}

juce::String noteName(int note)
{
    return juce::MidiMessage::getMidiNoteName(note, true, true, 3);
}

std::optional<Loop> findLoop(const Sample& sample, int rate, const Cancel& cancelled)
{
    const int available = std::min(sample.sustain, sample.frames() - 8);
    const int window = rate / 100;
    const int searchStart = std::max(window + 8, available / 4);
    const int separation = rate / 8;
    const int endLimit = available - 8;
    if (endLimit - searchStart < separation + window)
        return {};

    const auto error = [&](int start, int end, int stride)
    {
        double worst = 0.0;
        for (const auto& channel : sample.channels)
        {
            double delta = 0, energy = 0, first = 0, second = 0;
            for (int offset = -window; offset < 0; offset += stride)
            {
                const double a = channel[static_cast<size_t>(start + offset)];
                const double b = channel[static_cast<size_t>(end + offset)];
                delta += (a - b) * (a - b);
                first += a * a;
                second += b * b;
            }
            energy = first + second;
            constexpr double noiseFloor = 45.0 * (pcmScale / 32768);
            if (energy > noiseFloor * noiseFloor * (window / stride))
            {
                const double jump = static_cast<double>(channel[static_cast<size_t>(start)])
                                  - channel[static_cast<size_t>(end)];
                worst = std::max(worst, delta / energy
                    + 0.2 * jump * jump / (energy * stride / window));
            }
        }
        return worst;
    };

    struct Candidate { double score; Loop points; };
    std::vector<Candidate> candidates;
    const int startStep = std::max(1, available / 45);
    const int endStep = std::max(1, rate / 12000);
    for (int start = searchStart; start + separation < endLimit; start += startStep)
    {
        if (cancelled())
            return {};
        bool audible = false;
        for (const auto& channel : sample.channels)
        {
            for (int i = start - window; i < start; i += 4)
                audible |= std::abs(channel[static_cast<size_t>(i)]) > 96 * (pcmScale / 32768);
        }
        if (!audible)
            continue;

        const int firstEnd = std::max(start + separation, endLimit - rate);
        for (int end = firstEnd; end <= endLimit; end += endStep)
        {
            const auto score = error(start, end, 12);
            if (candidates.size() < 12 || score < candidates.back().score)
            {
                candidates.push_back({ score, { start, end } });
                std::sort(candidates.begin(), candidates.end(),
                          [](const auto& a, const auto& b) { return a.score < b.score; });
                if (candidates.size() > 12)
                    candidates.pop_back();
            }
        }
    }

    double best = 0.08;
    std::optional<Loop> result;
    for (const auto& candidate : candidates)
    {
        for (int end = candidate.points.end - endStep + 1;
             end <= std::min(candidate.points.end + endStep - 1, endLimit); ++end)
        {
            const Loop points { candidate.points.start, end };
            if (points.end - points.start < separation)
                continue;
            const auto score = error(points.start, points.end, 1);
            if (score < best)
            {
                best = score;
                result = points;
            }
        }
    }
    return result;
}

std::vector<VelocityLayer> makeLayers(const std::vector<int>& triggers)
{
    if (triggers.empty() || triggers.front() < 1 || triggers.back() > 127
        || !std::is_sorted(triggers.begin(), triggers.end())
        || std::adjacent_find(triggers.begin(), triggers.end()) != triggers.end())
        throw std::runtime_error("Use velocidades MIDI entre 1 e 127.");

    std::vector<VelocityLayer> layers;
    int low = 1;
    for (size_t i = 0; i < triggers.size(); ++i)
    {
        const int high = i + 1 == triggers.size() ? 127 : (triggers[i] + triggers[i + 1]) / 2;
        layers.push_back({ triggers[i], low, high });
        low = high + 1;
    }
    return layers;
}

bool validLayers(const std::vector<VelocityLayer>& layers)
{
    int low = 1;
    for (const auto& layer : layers)
    {
        if (layer.low != low || layer.high > 127 || layer.trigger < layer.low || layer.trigger > layer.high)
            return false;
        low = layer.high + 1;
    }
    return low == 128;
}

std::vector<KeyZone> makeZones(const Settings& config)
{
    if (config.low < 0 || config.high > 127 || config.low > config.high
        || config.step < 1 || config.step > 127 || !validLayers(config.layers))
        throw std::runtime_error("Confira a faixa MIDI e as camadas.");

    std::vector<int> notes;
    if (config.markedNotes)
    {
        for (const int note : *config.markedNotes)
            if (note >= config.low && note <= config.high)
                notes.push_back(note);
        std::sort(notes.begin(), notes.end());
        notes.erase(std::unique(notes.begin(), notes.end()), notes.end());
    }
    else
    {
        for (int note = config.low; note <= config.high; note += config.step)
            notes.push_back(note);
        if (notes.back() != config.high)
            notes.push_back(config.high);
    }

    std::vector<KeyZone> zones;
    std::vector<bool> limited;
    zones.reserve(notes.size());
    limited.reserve(notes.size());
    for (size_t n = 0; n < notes.size(); ++n)
    {
        const int root = notes[n];
        const int low = n == 0 ? config.low : (notes[n - 1] + root) / 2 + 1;
        const int high = n + 1 == notes.size() ? config.high : (root + notes[n + 1]) / 2;
        const auto custom = config.individualLayers.find(root);
        const auto& layers = custom == config.individualLayers.end() ? config.layers : custom->second;
        if (!validLayers(layers))
            throw std::runtime_error("As camadas devem cobrir as velocidades de 1 a 127 sem sobreposição.");
        const auto range = config.keyRanges.find(root);
        limited.push_back(range != config.keyRanges.end());
        if (range == config.keyRanges.end())
            zones.push_back({ root, low, high, layers });
        else
            zones.push_back({ root, std::clamp(range->second.first, config.low, root),
                              std::clamp(range->second.second, root, config.high), layers });
    }
    for (size_t i = 1; i < zones.size(); ++i)
    {
        // Edited ranges are allowed to leave gaps but never overlap.
        auto& previous = zones[i - 1];
        auto& current = zones[i];
        if (previous.high >= current.low)
        {
            // A zona com limite ajustado pelo usuário mantém a largura; a vizinha
            // automática é que cede.
            const bool keepPrevious = limited[i - 1] && !limited[i];
            const int boundary = std::clamp(keepPrevious ? previous.high + 1 : current.low,
                                            previous.root + 1, current.root);
            previous.high = boundary - 1;
            current.low = boundary;
        }
    }
    return zones;
}

Session capture(Instrument& instrument, const Settings& config,
                const Progress& progress, const Cancel& cancelled, OutputMeter& meter, const CaptureNote& currentNote)
{
    if ((config.rate != 44100 && config.rate != 48000 && config.rate != 96000)
        || !std::isfinite(config.hold) || config.hold < 0.1 || config.hold > 30.0
        || !std::isfinite(config.tail) || config.tail < 0.0 || config.tail > 15.0
        || !std::isfinite(config.gainDb) || config.gainDb < -24.0f || config.gainDb > 24.0f)
        throw std::runtime_error("Confira os valores da captura.");

    const auto zones = makeZones(config);
    if (zones.empty())
        throw std::runtime_error("Marque pelo menos uma tecla no Mapa MIDI ou preencha pelo passo.");
    const int hold = juce::roundToInt(config.hold * config.rate);
    const int total = hold + juce::roundToInt(config.tail * config.rate);
    const float gain = juce::Decibels::decibelsToGain(config.gainDb);
    size_t count = 0;
    for (const auto& zone : zones)
        count += zone.layers.size();
    const int channels = config.channels;

    const int outputs = instrument.outputs();
    if (outputs < 1)
        throw std::runtime_error("O instrumento não disponibilizou uma saída de áudio.");
    juce::AudioBuffer<float> audio(std::max(instrument.channels(), outputs), blockSize);
    juce::MidiBuffer midi;
    midi.ensureSize(128);
    const auto configuredDirectory = juce::SystemStats::getEnvironmentVariable("BRONZE_CAPTURE_DIR", {});
    const auto directory = configuredDirectory.isNotEmpty() ? juce::File(configuredDirectory)
        : juce::File::getSpecialLocation(juce::File::tempDirectory);
    Session session;
    session.rate = config.rate;
    session.audio = std::make_unique<CapturedAudio>(directory);
    const auto& temporary = session.audio->temporary.getFile();
    auto pcmFile = temporary.createOutputStream();
    if (!pcmFile || !pcmFile->openedOk())
        throw std::runtime_error("Não foi possível criar o arquivo temporário da captura.");
    const auto channelFrames = static_cast<size_t>(total);
    std::vector<std::int32_t> pcmBuffer(channelFrames * static_cast<size_t>(channels));
    const auto sampleBytes = pcmBuffer.size() * sizeof(std::int32_t);
    session.samples.reserve(count);
    using Clock = std::chrono::steady_clock;
    auto deadline = Clock::now();
    const auto blockTime = std::chrono::duration_cast<Clock::duration>(
        std::chrono::duration<double>(double(blockSize) / config.rate));
    std::int64_t position = 0;
    const auto process = [&]
    {
        audio.clear();
        instrument.position(position);
        instrument.process(audio, midi);
        position += blockSize;
        if (config.realtime)
        {
            deadline += blockTime;
            std::this_thread::sleep_until(deadline);
        }
    };

    size_t completed = 0;
    for (const auto& zone : zones)
    {
        for (const auto& layer : zone.layers)
        {
            if (cancelled())
                return {};
            currentNote(zone.root, layer.trigger);
            Sample sample;
            sample.note = zone.root;
            sample.keyLow = zone.low;
            sample.keyHigh = zone.high;
            sample.velocity = layer.trigger;
            sample.velocityLow = layer.low;
            sample.velocityHigh = layer.high;
            sample.sustain = hold;
            deadline = Clock::now();
            midi.clear();
            midi.addEvent(juce::MidiMessage::allSoundOff(1), 0);
            process();

            int peak = 0;
            // Process the note-off even when the user requests no release audio.
            const int renderFrames = std::max(total, hold + 1);
            for (int frame = 0; frame < renderFrames; frame += blockSize)
            {
                if (cancelled())
                    return {};
                midi.clear();
                if (frame == 0)
                    midi.addEvent(juce::MidiMessage::noteOn(1, sample.note,
                                  static_cast<juce::uint8>(sample.velocity)), 0);
                if (hold >= frame && hold < frame + blockSize)
                    midi.addEvent(juce::MidiMessage::noteOff(1, sample.note), hold - frame);
                process();

                const int length = std::min(blockSize, total - frame);
                if (channels == 1 && outputs > 1)
                {
                    audio.addFrom(0, 0, audio, 1, 0, length);
                    audio.applyGain(0, 0, length, 0.5f);
                }
                meter.observe(audio, 0, length, std::min(channels, outputs), gain);
                for (int c = 0; c < channels; ++c)
                {
                    for (int i = 0; i < length; ++i)
                    {
                        const auto value = audio.getSample(std::min(c, outputs - 1), i) * gain;
                        const int pcm = std::isfinite(value)
                            ? juce::jlimit(-pcmScale, pcmScale - 1,
                                juce::roundToInt(juce::jlimit(-1.0f, 1.0f, value) * pcmScale)) : 0;
                        pcmBuffer[static_cast<size_t>(c) * channelFrames + static_cast<size_t>(frame + i)] = pcm;
                        peak = std::max(peak, std::abs(pcm));
                    }
                }
            }
            if (peak > 2)
            {
                if (!pcmFile->write(pcmBuffer.data(), sampleBytes))
                    throw std::runtime_error("Falha ao gravar a captura temporária. Confira o espaço livre no disco.");
                session.samples.push_back(std::move(sample));
            }
            progress(static_cast<float>(++completed) / static_cast<float>(count));
        }
    }
    if (session.samples.empty())
        throw std::runtime_error("O plugin não gerou áudio. Carregue um preset e confira a faixa de notas.");
    if (cancelled())
        return {};
    pcmFile->flush();
    if (pcmFile->getStatus().failed())
        throw std::runtime_error("Falha ao gravar a captura temporária. Confira o espaço livre no disco.");
    pcmFile.reset();

    session.audio->mapping = std::make_unique<juce::MemoryMappedFile>(temporary, juce::MemoryMappedFile::readOnly, true);
    const auto* pcm = static_cast<const std::int32_t*>(session.audio->mapping->getData());
    if (pcm == nullptr || session.audio->mapping->getSize() != sampleBytes * session.samples.size())
        throw std::runtime_error("Não foi possível abrir os dados gravados da captura.");
    for (auto& sample : session.samples)
        for (int channel = 0; channel < channels; ++channel, pcm += channelFrames)
            sample.channels.emplace_back(pcm, channelFrames);
    return session;
}
}
