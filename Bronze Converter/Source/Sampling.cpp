#include "Sampling.h"
#include "LoopFinder.h"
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

int Sample::loopFade() const
{
    if (!loop || !validLoop(*loop))
        return 0;
    return std::max(0, std::min({ (loop->end - loop->start) / 4, loop->start - 8, 4096 }));
}

double Sample::valueAt(size_t channel, int frame, bool crossfade) const
{
    const auto& data = channels[channel];
    double value = data[static_cast<size_t>(frame)];
    const int fade = crossfade ? loopFade() : 0;
    if (fade > 0 && frame >= loop->end - fade && frame < loop->end)
    {
        // Reaches the frame just before the loop start at the last frame of the loop.
        const double weight = static_cast<double>(frame - (loop->end - fade) + 1) / fade;
        const double early = data[static_cast<size_t>(frame - (loop->end - loop->start))];
        value += (early - value) * weight;
    }
    return value * gain;
}

int Sample::at(size_t channel, int frame) const
{
    return static_cast<int>(juce::jlimit<double>(-pcmScale, pcmScale - 1, std::round(valueAt(channel, frame))));
}

juce::String noteName(int note)
{
    return juce::MidiMessage::getMidiNoteName(note, true, true, 3);
}

std::optional<Loop> findLoop(const Sample& sample, int rate, const Cancel& cancelled)
{
    const auto points = loopfinder::find(sample.channels, sample.sustain, sample.frames(), rate,
                                         static_cast<double>(pcmScale), [&] { return cancelled(); });
    if (!points)
        return {};
    const Loop loop { points->first, points->second };
    return sample.validLoop(loop) ? std::optional<Loop>(loop) : std::nullopt;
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

    if (config.explicitZones)
    {
        const auto& imported = *config.explicitZones;
        if (imported.size() > maxExplicitZones)
            throw std::runtime_error("O mapa contém zonas demais.");
        for (const auto& zone : imported)
        {
            if (zone.root < 0 || zone.root > 127 || zone.low < 0 || zone.high > 127 || zone.low > zone.high
                || zone.layers.size() != 1)
                throw std::runtime_error("O mapa contém uma zona MIDI inválida.");
            const auto& layer = zone.layers.front();
            if (layer.low < 1 || layer.high > 127 || layer.trigger < layer.low || layer.trigger > layer.high)
                throw std::runtime_error("O mapa contém uma faixa de velocity inválida.");
        }
        return imported;
    }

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
        || !std::isfinite(config.gainDb) || config.gainDb < -24.0f || config.gainDb > 24.0f
        || config.mode < Settings::standard || config.mode > Settings::damper)
        throw std::runtime_error("Confira os valores da captura.");

    const auto zones = makeZones(config);
    if (zones.empty())
        throw std::runtime_error("Marque pelo menos uma tecla no Mapa MIDI ou preencha pelo passo.");
    const auto secondDamperZone = std::find_if(std::next(zones.begin()), zones.end(),
        [&](const auto& zone) { return zone.root != zones.front().root; });
    if (config.mode == Settings::damper && secondDamperZone == zones.end())
        throw std::runtime_error("No modo Damper marque duas teclas: a primeira recebe o pedal descendo e a segunda o pedal subindo.");
    const int hold = juce::roundToInt(config.hold * config.rate);
    // Damper records until the sound fades below -60 dB, at most 30 s (Noise: 2 s).
    const int total = config.mode == Settings::standard
        ? hold + juce::roundToInt(config.tail * config.rate) : 30 * config.rate;
    const float gain = juce::Decibels::decibelsToGain(config.gainDb);
    size_t count = 0;
    if (config.mode == Settings::damper)
        count = 2;
    else
        for (const auto& zone : zones)
            count += zone.layers.size();
    const int channels = config.channels;

    const int outputs = instrument.outputs();
    const int latency = std::max(0, instrument.latencySamples());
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
    // Channel-major work buffer; each sample is written with only its own frames.
    const auto channelFrames = static_cast<size_t>(total);
    std::vector<std::int32_t> pcmBuffer(channelFrames * static_cast<size_t>(channels));
    std::vector<int> lengths;
    session.samples.reserve(count);
    using Clock = std::chrono::steady_clock;
    auto deadline = Clock::now();
    const auto blockTime = std::chrono::duration_cast<Clock::duration>(
        std::chrono::duration<double>(double(blockSize) / config.rate));
    // Render the first 200 ms after each trigger at playback speed so plugins
    // have time to start loading the voice before Fast renders the rest.
    const auto fastPacedFrames = (config.rate / 5 + blockSize - 1) / blockSize * blockSize;
    std::int64_t position = 0, paceUntil = 0;
    bool retrying = false;
    const auto paceTrigger = [&]
    {
        if (!config.realtime)
        {
            deadline = Clock::now();
            paceUntil = position + fastPacedFrames;
        }
    };
    const auto process = [&](bool waitingForAttack = false)
    {
        audio.clear();
        instrument.position(position);
        instrument.process(audio, midi);
        position += blockSize;
        if (config.realtime || retrying || waitingForAttack || position <= paceUntil)
        {
            deadline += blockTime;
            std::this_thread::sleep_until(deadline);
        }
    };
    // Keep peaks above 0 dBFS until each sample is normalized.
    constexpr double captureLimit = (1 << 30) - 1;
    const auto store = [&](int frame, int offset, int length)
    {
        if (channels == 1 && outputs > 1)
        {
            audio.addFrom(0, offset, audio, 1, offset, length);
            audio.applyGain(0, offset, length, 0.5f);
        }
        meter.observe(audio, offset, length, std::min(channels, outputs), gain);
        int peak = 0;
        for (int c = 0; c < channels; ++c)
        {
            for (int i = 0; i < length; ++i)
            {
                const auto value = static_cast<double>(audio.getSample(std::min(c, outputs - 1), offset + i)) * gain;
                const int pcm = std::isfinite(value)
                    ? static_cast<int>(std::lround(std::clamp(value * pcmScale, -captureLimit, captureLimit))) : 0;
                pcmBuffer[static_cast<size_t>(c) * channelFrames + static_cast<size_t>(frame + i)] = pcm;
                peak = std::max(peak, std::abs(pcm));
            }
        }
        return peak;
    };
    // The plugin's latency can cut across a block boundary. Keep exactly the
    // requested number of frames, starting at the first compensated frame.
    const auto storeCompensatedBlock = [&](std::int64_t rendered, int frames)
    {
        const auto offset = std::max<std::int64_t>(0, latency - rendered);
        const auto frame = std::max<std::int64_t>(0, rendered - latency);
        const auto length = std::min(blockSize - offset, frames - frame);
        if (length <= 0)
            return std::pair { 0, 0 };
        const int count = static_cast<int>(length);
        return std::pair { count, store(static_cast<int>(frame), static_cast<int>(offset), count) };
    };
    const auto keep = [&](Sample&& sample, int length)
    {
        for (int c = 0; c < channels; ++c)
            if (!pcmFile->write(pcmBuffer.data() + static_cast<size_t>(c) * channelFrames,
                                static_cast<size_t>(length) * sizeof(std::int32_t)))
                throw std::runtime_error("Falha ao gravar a captura temporária. Confira o espaço livre no disco.");
        // Write each sample through to disk now. Unwritten capture data would
        // otherwise pile up in RAM (gigabytes per instrument) and compete with
        // the hosted plugin's own sample memory; written pages are freed at once.
        pcmFile->flush();
        if (pcmFile->getStatus().failed())
            throw std::runtime_error("Falha ao gravar a captura temporária. Confira o espaço livre no disco.");
        lengths.push_back(length);
        session.samples.push_back(std::move(sample));
    };
    const auto trailingQuietStart = [&](int frame, int length, int threshold)
    {
        // A peak met the threshold. Find its last frame across all channels.
        int lastAudible = frame - 1;
        for (int channel = 0; channel < channels; ++channel)
        {
            const auto base = static_cast<size_t>(channel) * channelFrames;
            int last = frame + length - 1;
            while (last > lastAudible && std::abs(pcmBuffer[base + static_cast<size_t>(last)]) < threshold)
                --last;
            lastAudible = last;
        }
        return lastAudible + 1;
    };
    const auto silenceAll = [&]
    {
        midi.clear();
        midi.addEvent(juce::MidiMessage::allSoundOff(1), 0);
        midi.addEvent(juce::MidiMessage::controllerEvent(1, 64, 0), 0);
        process();
    };
    // Records from now until the output stays below -60 dB for 100 ms. The sample ends
    // where it fell below. Returns -1 when cancelled and 0 when nothing sounded at all.
    const int damperThreshold = juce::roundToInt(juce::Decibels::decibelsToGain(-60.0f) * pcmScale);
    const int cutoffThreshold = static_cast<int>(std::ceil(juce::Decibels::decibelsToGain(-80.0) * pcmScale));
    const int quietFrames = config.rate / 10;
    const int releaseQuietFrames = juce::roundToInt(config.rate * 0.3);
    constexpr int minimumRecordedPeak = 2;
    const auto recordUntilSilence = [&](const std::function<void(juce::MidiBuffer&)>& firstEvents)
    {
        int frame = 0, quietSince = -1;
        bool heard = false;
        paceTrigger();
        for (std::int64_t rendered = 0; frame < total; rendered += blockSize)
        {
            if (cancelled())
                return -1;
            midi.clear();
            if (rendered == 0)
                firstEvents(midi);
            process();
            const auto [length, peak] = storeCompensatedBlock(rendered, total);
            if (length == 0)
                continue;
            if (peak >= damperThreshold)
            {
                heard = true;
                quietSince = trailingQuietStart(frame, length, damperThreshold);
            }
            else if (quietSince < 0)
                quietSince = frame;
            frame += length;
            // Nothing in the first second: this key or pedal makes no sound.
            if (quietSince >= 0 && (heard ? frame - quietSince >= quietFrames : frame >= config.rate))
                break;
        }
        if (!heard)
            return 0;
        return quietSince >= 0 ? std::max(1, quietSince) : frame;
    };

    size_t completed = 0;
    const auto completeLayer = [&](Sample&& sample, int length)
    {
        if (length > 0)
            keep(std::move(sample), length);
        else
        {
            ++session.silentLayers;
            if (!session.firstSilentLayer)
                session.firstSilentLayer.emplace(sample.note, sample.velocity);
        }
        progress(static_cast<float>(++completed) / static_cast<float>(count));
    };
    if (config.mode == Settings::damper)
    {
        // First marked key: the pedal going down; second: the pedal coming up.
        const std::array<std::pair<int, const KeyZone*>, 2> steps { { { 127, &zones[0] }, { 0, &*secondDamperZone } } };
        deadline = Clock::now();
        silenceAll();
        for (const auto& [value, zone] : steps)
        {
            if (cancelled())
                return {};
            currentNote(zone->root, 127);
            Sample sample;
            sample.note = zone->root;
            sample.keyLow = zone->low;
            sample.keyHigh = zone->high;
            sample.velocity = 127;
            sample.velocityLow = 1;
            sample.velocityHigh = 127;
            sample.sustain = 0;
            const int length = recordUntilSilence([&](juce::MidiBuffer& events)
            {
                events.addEvent(juce::MidiMessage::controllerEvent(1, 64, value), 0);
            });
            if (length < 0)
                return {};
            completeLayer(std::move(sample), length);
        }
    }
    else
    {
        // Noise: the key is held for two seconds (not recorded) before the note off,
        // then exactly two seconds are recorded starting at the note off.
        const int pressFrames = (2 * config.rate + blockSize - 1) / blockSize * blockSize;
        const int noiseFrames = 2 * config.rate;
        const auto renderLayer = [&](Sample& sample)
        {
            sample.sustain = config.mode == Settings::noise ? 0 : hold;
            deadline = Clock::now();
            midi.clear();
            midi.addEvent(juce::MidiMessage::allSoundOff(1), 0);
            process();
            if (retrying)
            {
                // Process half a second of silence at playback speed before
                // reissuing the same MIDI note to a sampler that is still loading.
                midi.clear();
                for (int frame = 0; frame < config.rate / 2; frame += blockSize)
                {
                    if (cancelled())
                        return -1;
                    process();
                }
            }

            paceTrigger();
            if (config.mode == Settings::noise)
            {
                for (int frame = 0; frame < pressFrames; frame += blockSize)
                {
                    if (cancelled())
                        return -1;
                    midi.clear();
                    if (frame == 0)
                        midi.addEvent(juce::MidiMessage::noteOn(1, sample.note,
                                      static_cast<juce::uint8>(sample.velocity)), 0);
                    process();
                    meter.observe(audio, 0, blockSize, std::min(channels, outputs), gain);
                }
                int peak = 0;
                paceTrigger();
                for (std::int64_t frame = 0; frame < std::int64_t(noiseFrames) + latency; frame += blockSize)
                {
                    if (cancelled())
                        return -1;
                    midi.clear();
                    if (frame == 0)
                        midi.addEvent(juce::MidiMessage::noteOff(1, sample.note), 0);
                    process(peak <= minimumRecordedPeak && frame < config.rate);
                    peak = std::max(peak, storeCompensatedBlock(frame, noiseFrames).second);
                }
                return peak > minimumRecordedPeak ? noiseFrames : 0;
            }

            int peak = 0, recorded = 0, audibleEnd = 0, previousPeak = 0;
            // Fast renders faster than some plugins stream from disk (Keyscape
            // went silent 1.7 s into held notes). A held note never loses 30 dB
            // between two blocks, so that is a dropout: redo the layer at
            // playback speed instead of keeping a hole.
            const bool paced = config.realtime || retrying;
            const int dropoutFloor = juce::roundToInt(juce::Decibels::decibelsToGain(-50.0) * pcmScale);
            const int settleFrames = juce::roundToInt(config.rate * 0.3);
            // Process the note-off even when the user requests no release audio.
            const auto renderFrames = std::max(std::int64_t(total) + latency, std::int64_t(hold) + 1);
            for (std::int64_t frame = 0; frame < renderFrames; frame += blockSize)
            {
                if (cancelled())
                    return -1;
                midi.clear();
                if (frame == 0)
                    midi.addEvent(juce::MidiMessage::noteOn(1, sample.note,
                                  static_cast<juce::uint8>(sample.velocity)), 0);
                if (hold >= frame && hold < frame + blockSize)
                {
                    midi.addEvent(juce::MidiMessage::noteOff(1, sample.note), static_cast<int>(hold - frame));
                    paceTrigger();
                }
                // Give a late attack up to a second at playback speed, within
                // the chosen duration. Once it sounds, resume normal Fast pacing.
                process(audibleEnd == 0 && frame < config.rate);
                const auto [length, blockPeak] = storeCompensatedBlock(frame, total);
                peak = std::max(peak, blockPeak);
                if (!paced && length > 0 && recorded > settleFrames && recorded + length <= hold
                    && previousPeak >= dropoutFloor && static_cast<double>(blockPeak) * 31.6 < previousPeak)
                {
                    midi.clear();
                    midi.addEvent(juce::MidiMessage::noteOff(1, sample.note), 0);
                    process();
                    return 0;
                }
                if (length > 0)
                    previousPeak = blockPeak;
                // Only the release can end early: a plugin that goes quiet for a
                // moment while the key is held (still streaming the sample from
                // disk, for example) must not cut the note. After the note off,
                // confirm 300 ms below -80 dBFS and keep audio through the last
                // frame that cleared the threshold.
                if (blockPeak >= cutoffThreshold)
                    audibleEnd = trailingQuietStart(recorded, length, cutoffThreshold);
                recorded += length;
                const int releaseQuietStart = std::max(audibleEnd, hold);
                if (audibleEnd > 0 && recorded - releaseQuietStart >= releaseQuietFrames)
                {
                    recorded = releaseQuietStart;
                    sample.sustain = std::min(hold, recorded);
                    break;
                }
            }
            return peak > minimumRecordedPeak ? recorded : 0;
        };

        // Kontakt with more than one instrument can still be loading one of them
        // when the capture starts: the first note then holds only the others and
        // is kept, because it is not silent. Play the first note at playback speed
        // (not recorded) until two takes in a row peak within 1 dB of each other.
        {
            const auto& zone = zones.front();
            const int velocity = zone.layers.empty() ? 127 : zone.layers.back().high;
            const int noteFrames = std::min(hold, config.rate);
            const int takeFrames = noteFrames + config.rate / 2;
            float previous = 0.0f;
            for (int attempt = 0; attempt < 10; ++attempt)
            {
                deadline = Clock::now();
                midi.clear();
                midi.addEvent(juce::MidiMessage::allSoundOff(1), 0);
                process(true);
                float peak = 0.0f;
                for (int frame = 0; frame < takeFrames; frame += blockSize)
                {
                    if (cancelled())
                        return {};
                    midi.clear();
                    if (frame == 0)
                        midi.addEvent(juce::MidiMessage::noteOn(1, zone.root, static_cast<juce::uint8>(velocity)), 0);
                    if (noteFrames >= frame && noteFrames < frame + blockSize)
                        midi.addEvent(juce::MidiMessage::noteOff(1, zone.root), noteFrames - frame);
                    process(true);
                    for (int c = 0; c < outputs; ++c)
                        peak = std::max(peak, audio.getMagnitude(c, 0, blockSize));
                }
                if (peak > 0.0f && previous > 0.0f && peak <= previous * 1.122f)
                    break;
                previous = peak;
            }
            midi.clear();
            midi.addEvent(juce::MidiMessage::allSoundOff(1), 0);
            midi.addEvent(juce::MidiMessage::controllerEvent(1, 64, 0), 0);
            process(true);
        }

        for (const auto& zone : zones)
        {
            for (const auto& layer : zone.layers)
            {
                if (cancelled())
                    return {};
                // Each cell of the map is captured at its top velocity, the line
                // drawn above it, so the softest layer is not recorded far below it.
                currentNote(zone.root, layer.high);
                Sample sample;
                sample.note = zone.root;
                sample.keyLow = zone.low;
                sample.keyHigh = zone.high;
                sample.velocity = layer.high;
                sample.velocityLow = layer.low;
                sample.velocityHigh = layer.high;
                // Some plugins drop more than one trigger while starting up.
                const int maxAttempts = session.samples.empty() ? 3 : 2;
                int length = 0;
                for (int attempt = 0; attempt < maxAttempts && length == 0; ++attempt)
                {
                    if (cancelled())
                        return {};
                    retrying = attempt > 0;
                    length = renderLayer(sample);
                }
                retrying = false;
                if (length < 0 || cancelled())
                    return {};
                completeLayer(std::move(sample), length);
            }
        }
    }
    if (session.samples.empty())
        throw std::runtime_error(config.mode == Settings::damper
            ? "O plugin não gerou som com o pedal sustain. Confira se o preset tem ruído de pedal."
            : config.mode == Settings::noise
                ? "O plugin não gerou som depois do note off. Confira se o preset tem ruído de soltura."
                : "O plugin não gerou áudio. Carregue um preset e confira a faixa de notas.");
    if (cancelled())
        return {};
    pcmFile->flush();
    if (pcmFile->getStatus().failed())
        throw std::runtime_error("Falha ao gravar a captura temporária. Confira o espaço livre no disco.");
    pcmFile.reset();

    size_t expected = 0;
    for (const int length : lengths)
        expected += static_cast<size_t>(length) * static_cast<size_t>(channels) * sizeof(std::int32_t);
    session.audio->mapping = std::make_unique<juce::MemoryMappedFile>(temporary, juce::MemoryMappedFile::readOnly, true);
    const auto* pcm = static_cast<const std::int32_t*>(session.audio->mapping->getData());
    if (pcm == nullptr || session.audio->mapping->getSize() != expected)
        throw std::runtime_error("Não foi possível abrir os dados gravados da captura.");
    const auto targetPeak = juce::Decibels::decibelsToGain(-0.4) * pcmScale;
    for (size_t i = 0; i < session.samples.size(); ++i)
    {
        if (cancelled())
            return {};
        auto& sample = session.samples[i];
        const auto length = static_cast<size_t>(lengths[i]);
        std::int32_t peak = 0;
        for (int channel = 0; channel < channels; ++channel, pcm += length)
        {
            sample.channels.emplace_back(pcm, length);
            const auto [low, high] = std::minmax_element(pcm, pcm + length);
            peak = std::max({ peak, std::abs(*low), std::abs(*high) });
        }
        // Both channels receive the same gain so stereo balance is preserved.
        if (peak > 0)
            sample.gain = targetPeak / peak;
    }
    return session;
}
}
