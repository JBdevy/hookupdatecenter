#include "Export.h"
#include "MappingView.h"
#include "NkiMap.h"
#include "BridgeValue.h"
#include <juce_audio_devices/juce_audio_devices.h>
#include <juce_gui_extra/juce_gui_extra.h>
#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <iostream>
#include <stdexcept>
#include <thread>
#include <utility>

namespace bronze
{
namespace
{
const juce::Colour background(0xff151418), panel(0xff201e24), field(0xff2d2931),
                   outline(0xff40383f), ink(0xfff6ebe2), muted(0xffbdb0b3),
                   accent(0xffe3a36d), green(0xff8dd4af);

juce::String operator""_ui(const char* text, size_t bytes)
{
    return juce::String::fromUTF8(text, static_cast<int>(bytes));
}

juce::Font font(float size, bool bold = false)
{
    return juce::Font(juce::FontOptions(size, bold ? juce::Font::bold : juce::Font::plain));
}

class Theme final : public juce::LookAndFeel_V4
{
public:
    Theme()
    {
        setColour(juce::Label::textColourId, ink);
        setColour(juce::TextButton::buttonColourId, field);
        setColour(juce::TextButton::textColourOffId, ink);
        setColour(juce::TextButton::buttonOnColourId, juce::Colour(0xff493429));
        setColour(juce::TextButton::textColourOnId, accent);
        setColour(juce::TextEditor::backgroundColourId, field);
        setColour(juce::TextEditor::textColourId, ink);
        setColour(juce::TextEditor::outlineColourId, outline);
        setColour(juce::TextEditor::focusedOutlineColourId, accent);
        setColour(juce::ComboBox::backgroundColourId, field);
        setColour(juce::ComboBox::outlineColourId, outline);
        setColour(juce::ComboBox::textColourId, ink);
        setColour(juce::ComboBox::arrowColourId, accent);
        setColour(juce::ToggleButton::textColourId, ink);
        setColour(juce::ToggleButton::tickColourId, accent);
        setColour(juce::ListBox::backgroundColourId, panel);
        setColour(juce::ScrollBar::thumbColourId, accent.withAlpha(0.65f));
        setColour(juce::ProgressBar::backgroundColourId, field);
        setColour(juce::ProgressBar::foregroundColourId, accent);
    }

    void drawButtonBackground(juce::Graphics& g, juce::Button& button, const juce::Colour& colour,
                              bool over, bool pressed) override
    {
        auto fill = colour.withMultipliedAlpha(button.isEnabled() ? 1.0f : 0.35f);
        if (pressed)
            fill = fill.darker(0.18f);
        else if (over)
            fill = fill.brighter(0.12f);
        const auto bounds = button.getLocalBounds().toFloat().reduced(0.5f);
        g.setColour(fill);
        g.fillRoundedRectangle(bounds, 6.0f);
        g.setColour(button.hasKeyboardFocus(false) ? accent : outline);
        g.drawRoundedRectangle(bounds, 6.0f, 1.0f);
    }
};

class Preview final : private juce::AudioSource
{
public:
    explicit Preview(OutputMeter& meter) : outputMeter(meter) {}

    void setGain(float db)
    {
        gain.store(juce::Decibels::decibelsToGain(db), std::memory_order_relaxed);
    }

    ~Preview() override
    {
        stopInstrument();
        if (active)
            devices.removeAudioCallback(&player);
        player.setSource(nullptr);
    }

    juce::String monitor(Instrument& value)
    {
        {
            const juce::ScopedLock guard(lock);
            sample = nullptr;
            if (liveInstrument == &value)
                return liveAudioError;
        }

        stopInstrument();
        liveAudioError = openDevice();
        int rateNow = 44100;
        {
            const juce::ScopedLock guard(lock);
            if (outputIsReady())
                rateNow = juce::roundToInt(deviceRate);
        }
        try
        {
            value.prepare(rateNow, true);
            const int outputs = value.outputs();
            if (outputs < 1)
            {
                value.finish();
                return juce::String::fromUTF8("O plugin não ativou uma saída de áudio.");
            }
            const juce::ScopedLock guard(lock);
            monitorAudio.setSize(std::max(value.channels(), outputs), blockSize);
            monitorOutputs = outputs;
            monitorMidi.ensureSize(256);
            monitorFrame = 0;
            monitorCursor = blockSize;
            monitorRate = rateNow;
            clearNotePreview();
            liveInstrument = &value;
        }
        catch (const std::exception& error)
        {
            return juce::String::fromUTF8(error.what());
        }
        if (!outputIsReady())
            startSilentClock(rateNow);
        return liveAudioError;
    }

    void stopInstrument()
    {
        if (silentClock.joinable())
        {
            silentClock.request_stop();
            silentClock.join();
        }
        Instrument* previous = nullptr;
        {
            const juce::ScopedLock guard(lock);
            previous = std::exchange(liveInstrument, nullptr);
            monitorMidi.clear();
        }
        if (previous != nullptr)
            previous->finish();
    }

    juce::String outputName() const
    {
        const auto* output = devices.getCurrentAudioDevice();
        return output != nullptr ? output->getName() : juce::String {};
    }

    juce::var audioOutputs()
    {
        (void) openDevice();
        juce::Array<juce::var> outputs;
        for (auto* type : devices.getAvailableDeviceTypes())
        {
            type->scanForDevices();
            for (const auto& name : type->getDeviceNames(false))
                outputs.add(::bronze::record({ {"driver", type->getTypeName()}, {"device", name} }));
        }
        return ::bronze::record({ {"outputs", outputs},
            {"driver", devices.getCurrentAudioDeviceType()}, {"device", outputName()} });
    }

    juce::String setAudioOutput(const juce::String& driver, const juce::String& name)
    {
        const auto& types = devices.getAvailableDeviceTypes();
        const auto type = std::find_if(types.begin(), types.end(),
            [&](auto* entry) { return entry->getTypeName() == driver; });
        if (type == types.end() || !(*type)->getDeviceNames(false).contains(name))
            return "A saída escolhida não está disponível."_ui;
        if (outputIsReady() && driver == devices.getCurrentAudioDeviceType() && name == outputName())
            return {};

        Instrument* previousInstrument;
        {
            const juce::ScopedLock guard(lock);
            previousInstrument = liveInstrument;
        }
        stop();
        stopInstrument();
        const auto previousDriver = devices.getCurrentAudioDeviceType();
        const auto previousSetup = devices.getAudioDeviceSetup();
        devices.setCurrentAudioDeviceType(driver, false);
        juce::AudioDeviceManager::AudioDeviceSetup setup;
        setup.outputDeviceName = name;
        auto error = devices.setAudioDeviceSetup(setup, true);
        if (error.isEmpty() && !outputIsReady())
            error = "Não foi possível ativar a saída escolhida."_ui;
        if (error.isNotEmpty())
        {
            devices.setCurrentAudioDeviceType(previousDriver, false);
            if (previousSetup.outputDeviceName.isNotEmpty())
                (void) devices.setAudioDeviceSetup(previousSetup, false);
        }
        if (previousInstrument != nullptr)
        {
            const auto monitorError = monitor(*previousInstrument);
            if (error.isEmpty())
                error = monitorError;
        }
        return error;
    }

    void send(const juce::MidiMessage& message)
    {
        const juce::ScopedLock guard(lock);
        if (liveInstrument == nullptr)
            return;
        if (message.isNoteOn())
            clearNotePreview();
        monitorMidi.addEvent(message, 0);
    }

    // Auditions a note for the configured Hold and Release durations.
    void startNotePreview(int note, int velocity, double holdSeconds, double tailSeconds)
    {
        const juce::ScopedLock guard(lock);
        if (liveInstrument == nullptr)
            return;
        if (previewNote >= 0 && !previewGated)
            monitorMidi.addEvent(juce::MidiMessage::noteOff(1, previewNote), 0);
        previewNote = note;
        previewGated = false;
        previewOff = monitorFrame + juce::roundToInt(holdSeconds * monitorRate);
        previewEnd = previewOff + juce::roundToInt(tailSeconds * monitorRate);
        monitorMidi.addEvent(juce::MidiMessage::noteOn(1, note, static_cast<juce::uint8>(velocity)), 0);
    }

    void stopNotePreview()
    {
        const juce::ScopedLock guard(lock);
        if (previewNote < 0 || previewGated)
            return;
        previewOff = std::min(previewOff, monitorFrame);
        previewEnd = monitorFrame;
    }

    int notePreview() const
    {
        const juce::ScopedLock guard(lock);
        return previewNote >= 0 && !previewGated ? previewNote : -1;
    }

    juce::String play(const Sample& value, int sampleRate, bool keepInstrument)
    {
        if (!keepInstrument || !outputIsReady())
            stopInstrument();
        if (const auto error = openDevice(); error.isNotEmpty())
            return error;
        const juce::ScopedLock guard(lock);
        if (sample != &value || !paused)
        {
            position = 0;
            previewLoop = true;
        }
        sample = &value;
        rate = sampleRate;
        paused = false;
        return {};
    }

    void seek(const Sample& value, int sampleRate, int frame)
    {
        const juce::ScopedLock guard(lock);
        if (sample != &value)
            paused = true;
        sample = &value;
        rate = sampleRate;
        position = juce::jlimit(0, value.frames() - 1, frame);
        previewLoop = !value.loop || position < value.loop->end;
    }

    void pause()
    {
        const juce::ScopedLock guard(lock);
        if (sample != nullptr)
            paused = true;
    }

    juce::var transportFor(const Sample* selected)
    {
        const juce::ScopedLock guard(lock);
        const bool hasPosition = sample != nullptr && sample == selected;
        const auto loop = hasPosition && previewLoop && sample->loop && sample->validLoop(*sample->loop)
            ? sample->loop : std::nullopt;
        return ::bronze::record({ {"frame", hasPosition ? static_cast<int>(position) : -1},
            {"playing", hasPosition && !paused},
            {"repeatStart", loop ? loop->start : -1}, {"repeatEnd", loop ? loop->end : -1} });
    }

    void stop()
    {
        const juce::ScopedLock guard(lock);
        sample = nullptr;
    }

private:
    bool outputIsReady() const
    {
        auto* output = devices.getCurrentAudioDevice();
        return output != nullptr && output->isOpen() && !output->getActiveOutputChannels().isZero();
    }

    juce::String openDevice()
    {
        if (active && outputIsReady())
            return {};
        if (!outputIsReady())
            devices.initialiseWithDefaultDevices(0, 2);
        if (!outputIsReady())
        {
            for (auto* type : devices.getAvailableDeviceTypes())
            {
                if (type->getTypeName().containsIgnoreCase("exclusive"))
                    continue;
                type->scanForDevices();
                if (type->getDeviceNames(false).isEmpty())
                    continue;
                devices.setCurrentAudioDeviceType(type->getTypeName(), false);
                if (outputIsReady())
                    break;
                for (const auto& name : type->getDeviceNames(false))
                {
                    juce::AudioDeviceManager::AudioDeviceSetup setup;
                    setup.outputDeviceName = name;
                    devices.setAudioDeviceSetup(setup, false);
                    if (outputIsReady())
                        break;
                }
                if (outputIsReady())
                    break;
            }
        }

        if (!outputIsReady())
            return juce::String::fromUTF8("Nenhuma saída de áudio abriu para a escuta.");

        if (!active)
        {
            player.setSource(this);
            devices.addAudioCallback(&player);
            active = true;
        }
        return {};
    }

    void startSilentClock(int sampleRate)
    {
        silentClock = std::jthread([this, sampleRate](const std::stop_token stop)
        {
            using Clock = std::chrono::steady_clock;
            const auto blockTime = std::chrono::duration_cast<Clock::duration>(
                std::chrono::duration<double>(static_cast<double>(blockSize) / sampleRate));
            auto next = Clock::now();
            juce::AudioBuffer<float> sink(2, blockSize);
            while (!stop.stop_requested())
            {
                getNextAudioBlock({ &sink, 0, blockSize });
                next += blockTime;
                std::this_thread::sleep_until(next);
            }
        });
    }

    void prepareToPlay(int, double rateNow) override
    {
        const juce::ScopedLock guard(lock);
        deviceRate = rateNow;
    }

    void releaseResources() override {}

    void getNextAudioBlock(const juce::AudioSourceChannelInfo& target) override
    {
        target.clearActiveBufferRegion();
        const juce::ScopedLock guard(lock);
        if (liveInstrument != nullptr)
        {
            renderInstrument(target);
            target.buffer->applyGain(target.startSample, target.numSamples, gain.load(std::memory_order_relaxed));
        }
        if (sample != nullptr && !paused)
            renderSample(target);
        outputMeter.observe(*target.buffer, target.startSample, target.numSamples, target.buffer->getNumChannels());
    }

    void renderSample(const juce::AudioSourceChannelInfo& target)
    {
        const auto loop = previewLoop && sample->loop && sample->validLoop(*sample->loop)
            ? sample->loop : std::nullopt;
        const int limit = loop ? loop->end : sample->frames();
        const auto speed = rate / deviceRate;
        for (int i = 0; i < target.numSamples; ++i)
        {
            if (position >= limit)
            {
                if (!loop)
                {
                    sample = nullptr;
                    break;
                }
                position = loop->start + std::fmod(position - loop->start, loop->end - loop->start);
            }
            const int frame = static_cast<int>(position);
            const double fraction = position - frame;
            const int next = frame + 1 < limit ? frame + 1 : (loop ? loop->start : frame);
            for (int c = 0; c < target.buffer->getNumChannels(); ++c)
            {
                const auto channel = std::min(static_cast<size_t>(c), sample->channels.size() - 1);
                const auto x = sample->valueAt(channel, frame, loop.has_value());
                const auto y = sample->valueAt(channel, next, loop.has_value());
                target.buffer->addSample(c, target.startSample + i, static_cast<float>((x + (y - x) * fraction) / pcmScale));
            }
            position += speed;
        }
    }

    void renderInstrument(const juce::AudioSourceChannelInfo& target)
    {
        int written = 0;
        while (written < target.numSamples)
        {
            if (monitorCursor == blockSize)
            {
                monitorAudio.clear();
                const bool previewing = previewNote >= 0 && !previewGated;
                if (previewing && previewOff >= monitorFrame && previewOff < monitorFrame + blockSize)
                    monitorMidi.addEvent(juce::MidiMessage::noteOff(1, previewNote),
                                         static_cast<int>(previewOff - monitorFrame));
                liveInstrument->position(monitorFrame);
                liveInstrument->process(monitorAudio, monitorMidi);
                monitorMidi.clear();
                if (previewing && previewEnd < monitorFrame + blockSize)
                {
                    // Close the gate with a short fade, then silence the plugin.
                    const int cut = static_cast<int>(std::max<std::int64_t>(0, previewEnd - monitorFrame));
                    const int fade = std::min(blockSize - cut, 64);
                    for (int c = 0; c < monitorAudio.getNumChannels(); ++c)
                    {
                        if (fade > 0)
                            monitorAudio.applyGainRamp(c, cut, fade, 1.0f, 0.0f);
                        if (cut + fade < blockSize)
                            monitorAudio.clear(c, cut + fade, blockSize - cut - fade);
                    }
                    previewGated = true;
                    monitorMidi.addEvent(juce::MidiMessage::noteOff(1, previewNote), 0);
                    monitorMidi.addEvent(juce::MidiMessage::allSoundOff(1), 0);
                }
                else if (previewNote >= 0 && previewGated)
                    monitorAudio.clear();
                monitorCursor = 0;
                monitorFrame += blockSize;
            }
            const int length = std::min(blockSize - monitorCursor, target.numSamples - written);
            for (int channel = 0; channel < target.buffer->getNumChannels(); ++channel)
            {
                const int output = std::min(channel, monitorOutputs - 1);
                target.buffer->copyFrom(channel, target.startSample + written, monitorAudio,
                                        output, monitorCursor, length);
            }
            monitorCursor += length;
            written += length;
        }
    }

    OutputMeter& outputMeter;
    std::atomic<float> gain { 1.0f };
    juce::AudioDeviceManager devices;
    juce::AudioSourcePlayer player;
    Instrument* liveInstrument = nullptr;
    juce::AudioBuffer<float> monitorAudio;
    juce::MidiBuffer monitorMidi;
    std::jthread silentClock;
    juce::String liveAudioError;
    std::int64_t monitorFrame = 0, previewOff = 0, previewEnd = 0;
    int monitorCursor = blockSize, monitorOutputs = 0, monitorRate = 44100, previewNote = -1;
    bool previewGated = false;

    void clearNotePreview()
    {
        previewNote = -1;
        previewGated = false;
    }
    mutable juce::CriticalSection lock;
    const Sample* sample = nullptr;
    bool active = false, paused = false, previewLoop = true;
    int rate = 44100;
    double position = 0, deviceRate = 44100;
};

class Waveform final : public juce::Component
{
public:
    std::function<void(bool, int)> moveMarker;

    void show(const Sample* value, int sampleRate = 44100)
    {
        sample = value;
        rate = sampleRate;
        rebuild();
    }

    void resized() override { rebuild(); }

    void paint(juce::Graphics& g) override
    {
        g.setColour(background);
        g.fillRoundedRectangle(getLocalBounds().toFloat(), 7.0f);
        if (sample == nullptr)
        {
            g.setColour(muted);
            g.setFont(font(14.0f));
            g.drawText("A forma de onda aparece após a captura."_ui, getLocalBounds(), juce::Justification::centred);
            return;
        }

        const auto area = graph();
        g.setColour(outline);
        for (int i = 1; i < 8; ++i)
            g.drawVerticalLine(area.getX() + area.getWidth() * i / 8,
                               static_cast<float>(area.getY()), static_cast<float>(area.getBottom()));

        if (sample->loop && sample->validLoop(*sample->loop))
        {
            const int start = xAt(sample->loop->start);
            const int end = xAt(sample->loop->end);
            g.setColour(accent.withAlpha(0.16f));
            g.fillRect(start, area.getY(), end - start, area.getHeight());
        }
        const float band = static_cast<float>(area.getHeight()) / static_cast<float>(sample->channels.size());
        for (size_t c = 0; c < sample->channels.size(); ++c)
        {
            const float center = static_cast<float>(area.getY()) + band * (static_cast<float>(c) + 0.5f);
            g.setColour(outline);
            g.drawHorizontalLine(juce::roundToInt(center), static_cast<float>(area.getX()), static_cast<float>(area.getRight()));
            g.setColour(c == 0 ? accent : juce::Colour(0xffc58775));
            for (size_t x = 0; x < peaks[c].size(); ++x)
            {
                const auto [low, high] = peaks[c][x];
                const float scale = band * 0.47f;
                g.drawVerticalLine(area.getX() + static_cast<int>(x), center - high * scale,
                                   center - low * scale + 1.0f);
            }
        }
        g.setColour(muted);
        g.setFont(font(10.5f));
        const double seconds = static_cast<double>(sample->frames()) / rate;
        for (int tick = 0; tick <= 4; ++tick)
        {
            const int x = area.getX() + tick * area.getWidth() / 4;
            const auto alignment = tick == 0 ? juce::Justification::centredLeft
                                : tick == 4 ? juce::Justification::centredRight : juce::Justification::centred;
            const int labelStart = tick == 0 ? x : (tick == 4 ? x - 44 : x - 22);
            g.drawText(juce::String(seconds * tick / 4.0, 2).replaceCharacter('.', ',') + " s",
                       labelStart, area.getBottom() + 4, 44, 14, alignment);
        }
        if (sample->loop && sample->validLoop(*sample->loop))
        {
            drawMarker(g, sample->loop->start, true);
            drawMarker(g, sample->loop->end, false);
        }
    }

    void mouseDown(const juce::MouseEvent& event) override
    {
        dragging = false;
        if (sample == nullptr || !sample->loop || !sample->validLoop(*sample->loop) || !isEnabled())
            return;
        const auto startDistance = std::abs(xAt(sample->loop->start) - event.x);
        const auto endDistance = std::abs(xAt(sample->loop->end) - event.x);
        if (std::min(startDistance, endDistance) > 14)
            return;
        movingStart = startDistance <= endDistance;
        dragging = true;
    }

    void mouseDrag(const juce::MouseEvent& event) override
    {
        if (dragging && sample != nullptr && sample->loop && sample->validLoop(*sample->loop)
            && graph().getWidth() > 0)
        {
            const auto part = static_cast<double>(event.x - graph().getX()) / graph().getWidth();
            moveMarker(movingStart, juce::roundToInt(part * sample->frames()));
        }
    }

private:
    juce::Rectangle<int> graph() const { return getLocalBounds().reduced(14, 9).withTrimmedTop(13).withTrimmedBottom(17); }

    int xAt(int frame) const
    {
        return graph().getX() + juce::roundToInt(double(frame) / sample->frames() * graph().getWidth());
    }

    void drawMarker(juce::Graphics& g, int frame, bool start) const
    {
        const int x = xAt(frame);
        g.setColour(start ? accent : green);
        g.drawVerticalLine(x, 9.0f, static_cast<float>(graph().getBottom()));
        g.setFont(font(10.0f, true));
        const int left = juce::jlimit(2, std::max(2, getWidth() - 49), x + (start ? 4 : -47));
        g.drawText(start ? "INÍCIO"_ui : "FIM", left, 4, 45, 15,
                   start ? juce::Justification::centredLeft : juce::Justification::centredRight);
    }

    void rebuild()
    {
        for (auto& channel : peaks)
            channel.clear();
        if (sample != nullptr)
        {
            const auto width = graph().getWidth();
            for (size_t c = 0; c < sample->channels.size(); ++c)
            {
                const auto& channel = sample->channels[c];
                for (int x = 0; x < width; ++x)
                {
                    const auto first = x * static_cast<std::int64_t>(sample->frames()) / width;
                    const auto last = std::max(first + 1, (x + 1) * static_cast<std::int64_t>(sample->frames()) / width);
                    const auto [minimum, maximum] = std::minmax_element(channel.begin() + first, channel.begin() + last);
                    const double scale = sample->gain / pcmScale;
                    peaks[c].emplace_back(static_cast<float>(*minimum * scale), static_cast<float>(*maximum * scale));
                }
            }
        }
        repaint();
    }

    const Sample* sample = nullptr;
    std::array<std::vector<std::pair<float, float>>, 2> peaks;
    int rate = 44100;
    bool dragging = false, movingStart = true;
};

class EditorWindow final : public juce::DocumentWindow
{
public:
    EditorWindow(const juce::String& title, std::unique_ptr<juce::Component> editor, std::function<void()> close)
        : DocumentWindow(title, background, minimiseButton | closeButton), onClose(std::move(close))
    {
        setUsingNativeTitleBar(true);
        setContentOwned(editor.release(), true);
        centreOnScreen();
        setVisible(true);
        // No Mac o motor não tem ícone no Dock; sem ativar o processo a janela
        // do plugin abre atrás da interface do Electron.
        juce::Process::makeForegroundProcess();
        toFront(true);
        // Muitos plugins (no Windows principalmente) só acertam o tamanho do
        // editor depois de abertos; centraliza de novo quando assentarem.
        for (const int delay : { 0, 250, 1000 })
            juce::Timer::callAfterDelay(delay, [safe = juce::Component::SafePointer<EditorWindow>(this)]
            {
                if (safe != nullptr)
                    safe->fitToScreen();
                if (safe != nullptr && !safe->userMoved)
                    safe->centreOnScreen();
            });
    }

    ~EditorWindow() override { clearContentComponent(); }
    void closeButtonPressed() override { juce::MessageManager::callAsync(onClose); }

    // Centraliza na tela do botão que abriu o editor e reserva espaço no topo
    // para a barra de título continuar visível em plugins altos.
    void centreOnScreen()
    {
        const auto& displays = juce::Desktop::getInstance().getDisplays();
        const auto* display = displays.getDisplayForPoint(juce::Desktop::getMousePosition());
        if (display == nullptr)
            display = displays.getPrimaryDisplay();
        if (display == nullptr)
            return;
        const auto fullArea = display->userArea;
        const auto area = fullArea.withTrimmedTop(juce::jmin(titleBarClearance, fullArea.getHeight() / 8));
        auto bounds = getBounds();
        bounds.setSize(juce::jmin(bounds.getWidth(), area.getWidth()), juce::jmin(bounds.getHeight(), area.getHeight()));
        placing = true;
        setBounds(bounds.withCentre(area.getCentre()).constrainedWithin(area));
        placing = false;
    }

    // Em telas pequenas (1366×768) o editor de plugins como o Kontakt passa da
    // área útil e fica cortado. No Windows, pede ao plugin uma escala menor (VST3
    // com escala de conteúdo) para o editor caber inteiro. Só uma vez por janela.
    void fitToScreen()
    {
       #if JUCE_WINDOWS
        auto* editor = dynamic_cast<juce::AudioProcessorEditor*>(getContentComponent());
        if (editor == nullptr || scaledDown || editor->getWidth() <= 0 || editor->getHeight() <= 0)
            return;
        const auto& displays = juce::Desktop::getInstance().getDisplays();
        const auto* display = displays.getDisplayForRect(getScreenBounds());
        if (display == nullptr)
            display = displays.getPrimaryDisplay();
        if (display == nullptr)
            return;
        auto frame = juce::BorderSize<int>();
        if (auto* peer = getPeer())
            if (const auto size = peer->getFrameSizeIfPresent())
                frame = *size;
        const auto fullArea = display->userArea;
        const auto area = fullArea.withTrimmedTop(juce::jmin(titleBarClearance, fullArea.getHeight() / 8));
        const float fit = juce::jmin(
            static_cast<float>(area.getWidth() - frame.getLeftAndRight()) / static_cast<float>(editor->getWidth()),
            static_cast<float>(area.getHeight() - frame.getTopAndBottom()) / static_cast<float>(editor->getHeight()));
        if (fit >= 1.0f)
            return;
        scaledDown = true;
        placing = true;
        editor->setScaleFactor(juce::jmax(0.5f, fit));
        placing = false;
       #endif
    }

    // Reaberta: volta para o centro se o usuário não a tiver arrastado.
    void bringBack()
    {
        if (!userMoved || !isOnScreen())
            centreOnScreen();
        setVisible(true);
        juce::Process::makeForegroundProcess();
        toFront(true);
    }

private:
    bool isOnScreen() const
    {
        const auto* display = juce::Desktop::getInstance().getDisplays().getDisplayForRect(getBounds());
        return display != nullptr && display->userArea.contains(getBounds().getCentre());
    }

    void moved() override
    {
        DocumentWindow::moved();
        // Movimentos enquanto o plugin assenta o tamanho não são do usuário.
        if (!placing && isVisible() && juce::Time::getMillisecondCounter() - openedAt > 1500)
            userMoved = true;
    }

    // O plugin mudou o tamanho do editor: não deixa a janela crescer para fora da tela.
    void childBoundsChanged(juce::Component* child) override
    {
        DocumentWindow::childBoundsChanged(child);
        if (!placing)
            fitToScreen();
        if (!placing && (!userMoved || !isOnScreen()))
            centreOnScreen();
    }

    std::function<void()> onClose;
    static constexpr int titleBarClearance = 56;
    bool placing = false, userMoved = false, scaledDown = false;
    juce::uint32 openedAt = juce::Time::getMillisecondCounter();
};

class MappingWindow final : public juce::DocumentWindow
{
public:
    explicit MappingWindow(MappingView& content)
        : DocumentWindow("Mapa MIDI — Bronze Converter"_ui, background, allButtons)
    {
        setUsingNativeTitleBar(true);
        setContentNonOwned(&content, true);
        setResizable(true, false);
        setResizeLimits(840, 440, 3200, 1800);
        auto size = juce::Point<int>(1250, 670);
        if (const auto* display = juce::Desktop::getInstance().getDisplays().getPrimaryDisplay())
        {
            size.x = juce::jlimit(840, size.x, display->userArea.getWidth() - 24);
            size.y = juce::jlimit(440, size.y, display->userArea.getHeight() - 48);
        }
        centreWithSize(size.x, size.y);
    }

    ~MappingWindow() override { clearContentComponent(); }
    void closeButtonPressed() override { setVisible(false); }
};

class MainView final : public juce::Component, public juce::FileDragAndDropTarget,
                       private juce::ListBoxModel, private juce::Timer, private juce::MidiInputCallback
{
public:
    MainView() : list("Amostras", this), progressBar(progressValue)
    {
        setLookAndFeel(&theme);
        for (auto* component : std::initializer_list<juce::Component*> {
                 &pluginPath, &browse, &open, &editorButton, &status, &list, &wave, &mapButton,
                 &play, &stop, &detect, &removeLoop, &loopStart, &loopEnd, &applyButton, &progressBar,
                 &realtime, &record, &cancel, &destination, &chooseFolder,
                 &exportName, &format, &exportButton, &folderButton, &rate,
                 &low, &high, &step, &velocities, &hold, &tail })
            addAndMakeVisible(component);

        pluginPath.setTextToShowWhenEmpty("Selecione ou arraste um plugin", muted);
        pluginPath.setTitle("Caminho do plugin");
        low.setText("21"); high.setText("108"); step.setText("3");
        hold.setText("2,5"); tail.setText("0,75");
        low.setTitle("Nota MIDI inicial"); high.setTitle("Nota MIDI final");
        step.setTitle("Intervalo em semitons"); velocities.setTitle("Velocities");
        hold.setTitle("Duração da nota"_ui); tail.setTitle("Duração da cauda"_ui);
        loopStart.setTitle("Início do loop em frames"_ui);
        loopEnd.setTitle("Fim exclusivo do loop em frames");
        destination.setTitle("Pasta de exportação"_ui);
        exportName.setTitle("Nome do instrumento exportado");
        destination.setText(juce::File::getSpecialLocation(juce::File::userDocumentsDirectory).getFullPathName());
        exportName.setText("Instrumento");
        rate.addItem("44,1 kHz", 44100);
        rate.addItem("48 kHz", 48000);
        rate.addItem("96 kHz", 96000);
        rate.setSelectedId(44100);
        rate.setTitle("Taxa de amostragem");
        format.addItem("WAV + SF2", 1);
        format.addItem("Somente WAV", 2);
        format.addItem("Somente SF2", 3);
        format.addItem("WAV + SFZ", 4);
        format.addItem("WAV + SF2 + SFZ", 5);
        format.addItem("NKI", 6);
        format.addItem("Todos", 7);
        format.setSelectedId(1);
        format.setTitle("Formato de exportação"_ui);
        progressBar.setPercentageDisplay(false);
        status.setColour(juce::Label::textColourId, muted);
        status.setMinimumHorizontalScale(0.8f);
        list.setRowHeight(28);
        list.setOutlineThickness(0);

        mapping.defaultLayersChanged = [this](const auto& layers)
        {
            juce::StringArray values;
            for (const auto& layer : layers)
                values.add(juce::String(layer.trigger));
            velocities.setText(values.joinIntoString(", "), false);
        };
        mapping.defaultLayersChanged(Settings {}.layers);
        mapping.setLookAndFeel(&theme);
        mapping.showStatus = [this](const juce::String& text) { message(text); };
        mapping.rangeChanged = [this](int first, int last)
        {
            low.setText(juce::String(first), false);
            high.setText(juce::String(last), false);
        };
        mapping.audition = [this](int note, int velocity) -> juce::String
        {
            if (velocity == 0)
            {
                preview.send(juce::MidiMessage::noteOff(1, note));
                return {};
            }
            if (!instrument)
                return "Abra um instrumento para ouvir o teclado.";
            const auto error = preview.monitor(*instrument);
            preview.send(juce::MidiMessage::noteOn(1, note, static_cast<juce::uint8>(velocity)));
            return error;
        };
        for (auto* input : { &low, &high, &step, &velocities })
        {
            input->onTextChange = [this] { refreshMap(false); };
            input->onReturnKey = [this] { refreshMap(true); };
        }
        mapButton.onClick = [this] { if (refreshMap(true)) openMappingWindow(); };
        pluginPath.onReturnKey = [this] { loadPath(); };
        browse.onClick = [this] { choosePlugin(); };
        open.onClick = [this] { loadPath(); };
        editorButton.onClick = [this] { showEditor(); };
        record.onClick = [this] { startCapture(); };
        cancel.onClick = [this] { cancelled = true; message("Cancelando…"_ui); };
        chooseFolder.onClick = [this] { chooseDestination(); };
        exportButton.onClick = [this] { startExport(); };
        folderButton.onClick = [this] { lastExport.revealToUser(); };
        play.onClick = [this]
        {
            if (auto* sample = selected())
            {
                const auto error = preview.play(*sample, session.rate, midiInput != nullptr);
                if (error.isNotEmpty())
                    alert("Saída de áudio: "_ui + error);
            }
        };
        stop.onClick = [this] { preview.stop(); };
        detect.onClick = [this] { startDetection(); };
        removeLoop.onClick = [this] { removeLoops(sampleRows({})); };
        applyButton.onClick = loopStart.onReturnKey = loopEnd.onReturnKey = [this] { applyLoop(); };
        wave.moveMarker = [this](bool start, int frame)
        {
            if (auto* sample = selected(); sample != nullptr && sample->loop && sample->validLoop(*sample->loop))
            {
                auto points = *sample->loop;
                if (start)
                    points.start = juce::jlimit(8, points.end - 32, frame);
                else
                points.end = juce::jlimit(points.start + 32, std::min(sample->sustain, sample->frames() - 8), frame);
                preview.stop();
                sample->loop = points;
                refreshMarks();
            }
        };
        for (auto* button : { &record, &exportButton })
        {
            button->setColour(juce::TextButton::buttonColourId, accent);
            button->setColour(juce::TextButton::textColourOffId, juce::Colour(0xff221611));
        }
        setSize(1120, 780);
        updateControls();
        message("Abra um instrumento para começar."_ui);
        startTimerHz(20);
    }

    ~MainView() override
    {
        stopTimer();
        if (midiInput)
            midiInput->stop();
        midiInput.reset();
        cancelled = true;
        if (worker.joinable())
            worker.join();
        finishCapture();
        mappingWindow.reset();
        mapping.setLookAndFeel(nullptr);
        chooser.reset();
        pluginWindow.reset();
        preview.stopInstrument();
        preview.stop();
        list.setModel(nullptr);
        setLookAndFeel(nullptr);
    }

    void paint(juce::Graphics& g) override
    {
        g.fillAll(background);
        g.setColour(accent);
        g.fillRoundedRectangle(24.0f, 24.0f, 5.0f, 33.0f, 2.5f);
        g.setColour(ink);
        g.setFont(font(29.0f, true));
        g.drawText("Bronze Converter", 40, 19, 310, 38, juce::Justification::centredLeft);
        card(g, pluginCard, "Instrumento");
        card(g, captureCard, "Captura MIDI");
        card(g, exportCard, "Exportação"_ui);
        card(g, sampleCard, "Amostras");
        label(g, "Nota inicial", low); label(g, "Nota final", high);
        label(g, "Passo em semitons", step); label(g, "Taxa de áudio"_ui, rate);
        label(g, "Velocities (1–127, separadas por vírgula)"_ui, velocities);
        label(g, "Nota (s)", hold); label(g, "Cauda (s)", tail);
        label(g, "Pasta de destino", destination); label(g, "Nome", exportName);
        label(g, "Formato", format);
        g.setColour(muted);
        g.setFont(font(13.0f));
        g.drawText(pluginName, pluginCard.withTrimmedLeft(122).withTrimmedRight(17).withHeight(43),
                   juce::Justification::centredRight, true);
        label(g, "Início (frame)"_ui, loopStart); label(g, "Fim (exclusivo)", loopEnd);
        g.setColour(muted);
        g.setFont(font(13.0f));
        if (!session.samples.empty())
            g.drawText(juce::String(session.samples.size()) + " capturadas",
                       sampleCard.withTrimmedRight(155).withHeight(43), juce::Justification::centredRight);

        g.setColour(field);
        g.fillRoundedRectangle(sampleHeader.toFloat(), 5.0f);
        const auto positions = columns(sampleHeader);
        const std::array<const char*, 4> titles { "Nota", "Zona MIDI", "Velocity", "Loop" };
        g.setColour(muted);
        for (size_t i = 0; i < titles.size(); ++i)
            g.drawText(titles[i], positions[i], juce::Justification::centredLeft);
    }

    void resized() override
    {
        auto layout = getLocalBounds().reduced(24, 11);
        layout.removeFromTop(51);
        pluginCard = layout.removeFromTop(84);
        layout.removeFromTop(12);
        auto footer = layout.removeFromBottom(24);
        progressBar.setBounds(footer.removeFromRight(155).reduced(0, 8));
        status.setBounds(footer.withTrimmedRight(15));
        layout.removeFromBottom(5);

        exportCard = layout.removeFromBottom(98);
        layout.removeFromBottom(12);
        captureCard = layout.removeFromLeft(308);
        layout.removeFromLeft(13);
        sampleCard = layout;

        auto pluginRow = pluginCard.reduced(16, 0).withTrimmedTop(40).removeFromTop(32);
        right(pluginRow, editorButton, 134);
        right(pluginRow, open, 77);
        right(pluginRow, browse, 102);
        pluginPath.setBounds(pluginRow);

        auto capture = captureCard.reduced(16, 0).withTrimmedTop(57);
        pair(capture, low, high);
        pair(capture, step, rate);
        velocities.setBounds(capture.removeFromTop(30));
        capture.removeFromTop(20);
        pair(capture, hold, tail);
        realtime.setBounds(capture.removeFromTop(20));
        auto captureRow = capture.removeFromTop(32);
        right(captureRow, cancel, 89);
        record.setBounds(captureRow);

        auto exports = exportCard.reduced(16, 0).withTrimmedTop(54).removeFromTop(31);
        right(exports, folderButton, 88);
        right(exports, exportButton, 105);
        right(exports, format, 116);
        right(exports, exportName, juce::jlimit(124, 205, getWidth() / 6));
        right(exports, chooseFolder, 64);
        destination.setBounds(exports);

        auto heading = sampleCard.reduced(16, 0).withTrimmedTop(8).removeFromTop(28);
        mapButton.setBounds(heading.removeFromRight(126));
        auto details = sampleCard.reduced(16, 0).withTrimmedTop(45).withTrimmedBottom(13);
        auto loopRow = details.removeFromBottom(30);
        right(loopRow, loopEnd, 102);
        right(loopRow, loopStart, 102);
        right(loopRow, applyButton, 70);
        removeLoop.setBounds(loopRow.removeFromLeft(100));
        loopRow.removeFromLeft(7);
        detect.setBounds(loopRow.removeFromLeft(96));
        details.removeFromBottom(23);
        auto audition = details.removeFromBottom(31);
        play.setBounds(audition.removeFromLeft(85));
        audition.removeFromLeft(7);
        stop.setBounds(audition.removeFromLeft(76));
        details.removeFromBottom(9);
        wave.setBounds(details.removeFromBottom(juce::jlimit(118, 210, details.getHeight() / 2)));
        details.removeFromBottom(10);
        sampleHeader = details.removeFromTop(25);
        list.setBounds(details);
    }

    bool isInterestedInFileDrag(const juce::StringArray& files) override
    {
#if JUCE_WINDOWS
        const auto extensions = "dll;vst3";
#else
        const auto extensions = "vst3;component";
#endif
        return !busy() && files.size() == 1 && juce::File::isAbsolutePath(files[0])
            && juce::File(files[0]).hasFileExtension(extensions);
    }

    void filesDropped(const juce::StringArray& files, int, int) override
    {
        if (isInterestedInFileDrag(files))
        {
            pluginPath.setText(files[0], false);
            loadPath();
        }
    }

    juce::var bridgeRequest(const juce::String& command, const juce::var& args)
    {
        if (command == "meter")
        {
            const auto [left, right] = outputMeter.read();
            return ::bronze::record({ {"left", static_cast<double>(left)}, {"right", static_cast<double>(right)},
                {"gain", static_cast<double>(gainDb)}, {"hold", hold.getText()}, {"tail", tail.getText()},
                {"rate", rate.getSelectedId()}, {"format", format.getSelectedId()}, {"busy", busy()},
                {"channels", captureChannels}, {"bits", exportBits}, {"mode", captureMode},
                {"preview", preview.notePreview()} });
        }
        if (command == "notePreview")
        {
            if (!static_cast<bool>(args.getProperty("on", false)))
            {
                preview.stopNotePreview();
                return preview.notePreview();
            }
            if (busy())
                throw std::runtime_error("Aguarde o fim da captura ou exportação.");
            if (!instrument)
                throw std::runtime_error("Abra um plugin para ouvir o preview.");
            const int note = juce::jlimit(0, 127, static_cast<int>(args.getProperty("note", 60)));
            const int velocity = juce::jlimit(1, 127, static_cast<int>(args.getProperty("velocity", 100)));
            const auto error = preview.monitor(*instrument);
            if (error.isNotEmpty())
                alert("Saída de áudio: "_ui + error);
            preview.startNotePreview(note, velocity, juce::jlimit(0.1, 30.0, duration(hold.getText())),
                                     juce::jlimit(0.0, 15.0, duration(tail.getText())));
            return preview.notePreview();
        }
        if (command == "loadNkiMap")
        {
            if (busy())
                throw std::runtime_error("Aguarde o fim da captura ou exportação.");
            const auto path = args.getProperty("path", "").toString();
            if (!juce::File::isAbsolutePath(path) || !path.endsWithIgnoreCase(".nki"))
                throw std::runtime_error("Selecione um arquivo .nki.");
            mapping.importNkiMap(readNkiMap(juce::File(path)));
            return mapping.bridgeRequest({}, {});
        }
        if (command == "saveMap" || command == "loadMap")
        {
            if (busy())
                throw std::runtime_error("Aguarde o fim da captura ou exportação.");
            if (command == "saveMap")
            {
                const auto settings = mapSettings();
                const auto captureConfig = ::bronze::record({ {"hold", duration(hold.getText())},
                    {"release", duration(tail.getText())}, {"gain", static_cast<double>(gainDb)},
                    {"rate", rate.getSelectedId()}, {"format", format.getSelectedId()},
                    {"channels", captureChannels}, {"bits", exportBits},
                    {"realtime", realtime.getToggleState()}, {"autoLoop", false} });
                validateCaptureProject(captureConfig);
                const auto saved = mapping.saveProject(settings);
                return ::bronze::record({ {"type", "Bronze Converter"}, {"version", saved.hasProperty("mappedZones") ? 2 : 1},
                    {"zones", saved}, {"capture", captureConfig} });
            }

            const auto version = args.getProperty("version", 0);
            const auto saved = args.getProperty("zones", {});
            const auto supported = saved.hasProperty("mappedZones") ? juce::var(2) : juce::var(1);
            if (args.getProperty("type", "").toString() != "Bronze Converter" || version != supported)
                throw std::runtime_error("Este arquivo .Bz não é compatível com esta versão do Bronze.");
            const auto config = args.getProperty("capture", {});
            validateCaptureProject(config);
            const auto restored = mapping.loadProject(saved);
            low.setText(juce::String(restored.low), false);
            high.setText(juce::String(restored.high), false);
            step.setText(juce::String(restored.step), false);
            hold.setText(config.getProperty("hold", {}).toString(), false);
            tail.setText(config.getProperty("release", {}).toString(), false);
            setCaptureGain(static_cast<float>(config.getProperty("gain", 0.0)));
            rate.setSelectedId(static_cast<int>(config.getProperty("rate", 44100)), juce::dontSendNotification);
            format.setSelectedId(static_cast<int>(config.getProperty("format", 1)), juce::dontSendNotification);
            captureChannels = static_cast<int>(config.getProperty("channels", 2));
            exportBits = static_cast<int>(config.getProperty("bits", 16));
            realtime.setToggleState(static_cast<bool>(config.getProperty("realtime", false)), juce::dontSendNotification);
            message("Mapa .Bz importado.");
            return mapping.bridgeRequest({}, {});
        }
        if (command == "map")
        {
            const auto action = args.getProperty("action", "").toString();
            if (busy() && action.isNotEmpty())
                return mapping.bridgeRequest({}, {});
            return mapping.bridgeRequest(action, args);
        }
        if (command == "wave")
            return waveData();
        if (command == "loopDetail")
            return loopDetail();
        if (command == "state")
            return bridgeState();
        if (command == "audio")
        {
            if (busy())
                throw std::runtime_error("Aguarde o fim da captura ou exportação.");
            if (!args.hasProperty("device"))
                return preview.audioOutputs();
            const auto error = preview.setAudioOutput(args.getProperty("driver", "").toString(),
                                                      args.getProperty("device", "").toString());
            if (error.isNotEmpty())
                throw std::runtime_error(error.toStdString());
            return preview.outputName();
        }
        if (command == "midi")
        {
            juce::String warning;
            if (args.hasProperty("id"))
            {
                if (busy())
                    throw std::runtime_error("Aguarde o fim da operação para trocar o MIDI IN.");
                warning = setMidiInput(args.getProperty("id", "").toString());
            }
            juce::Array<juce::var> inputs;
            for (const auto& device : juce::MidiInput::getAvailableDevices())
                inputs.add(::bronze::record({ {"name", device.name}, {"id", device.identifier} }));
            return ::bronze::record({ {"inputs", inputs},
                {"id", midiInput ? midiInput->getIdentifier() : juce::String {}}, {"warning", warning} });
        }
        if (command == "cancel")
        {
            cancelled = true;
            return bridgeState();
        }
        if (busy())
            return bridgeState();

        if (command == "settings")
        {
            if (args.hasProperty("gain"))
                setCaptureGain(static_cast<float>(args.getProperty("gain", 0.0)));
            for (const auto& [key, text] : std::initializer_list<std::pair<const char*, juce::TextEditor*>> {
                {"low", &low}, {"high", &high}, {"step", &step}, {"velocities", &velocities},
                {"hold", &hold}, {"tail", &tail}, {"name", &exportName}, {"folder", &destination} })
            {
                if (args.hasProperty(key))
                    text->setText(args.getProperty(key, "").toString(), false);
            }
            if (args.hasProperty("rate"))
            {
                const int nextRate = static_cast<int>(args.getProperty("rate", 44100));
                if (nextRate == 44100 || nextRate == 48000 || nextRate == 96000)
                    rate.setSelectedId(nextRate, juce::dontSendNotification);
            }
            if (args.hasProperty("channels"))
                captureChannels = juce::jlimit(1, 2, static_cast<int>(args.getProperty("channels", 2)));
            if (args.hasProperty("mode"))
                captureMode = juce::jlimit<int>(Settings::standard, Settings::damper, static_cast<int>(args.getProperty("mode", 0)));
            if (args.hasProperty("bits"))
                exportBits = static_cast<int>(args.getProperty("bits", 16)) == 24 ? 24 : 16;
            if (args.hasProperty("format"))
                format.setSelectedId(static_cast<int>(args.getProperty("format", 1)), juce::dontSendNotification);
            if (args.hasProperty("realtime"))
                realtime.setToggleState(static_cast<bool>(args.getProperty("realtime", false)), juce::dontSendNotification);
            refreshMap(false);
        }
        else if (command == "plugin")
        {
            pluginPath.setText(args.getProperty("path", "").toString(), false);
            const bool openEditor = static_cast<bool>(args.getProperty("openEditor", false));
            if (loadPath())
            {
                if (openEditor)
                    showEditor();
            }
            else if (openEditor)
                throw std::runtime_error(status.getText().toStdString());
        }
        else if (command == "editor") showEditor();
        else if (command == "audioUnits") return listAudioUnits();
        else if (command == "capture") startCaptureFromFrontend(args);
        else if (command == "export")
        {
            if (args.hasProperty("format"))
            {
                const auto requested = args.getProperty("format", {});
                const int formatId = static_cast<int>(requested);
                if (!requested.isInt() || formatId < 1 || formatId > 7)
                    throw std::runtime_error("Escolha WAV, SF2, SFZ, NKI ou uma combinação deles.");
                format.setSelectedId(formatId, juce::dontSendNotification);
            }
            if (args.hasProperty("folder"))
                destination.setText(args.getProperty("folder", "").toString(), false);
            startExport();
        }
        else if (command == "reveal" && lastExport.exists()) lastExport.revealToUser();
        else if (command == "select") list.selectRow(static_cast<int>(args.getProperty("row", 0)));
        else if (command == "play") play.onClick();
        else if (command == "seek")
        {
            if (const auto* sample = selected(); sample != nullptr && sample->frames() > 0)
                preview.seek(*sample, session.rate, static_cast<int>(args.getProperty("frame", 0)));
        }
        else if (command == "setSampleEnd")
        {
            auto* sample = selected();
            const auto requested = args.getProperty("frame", {});
            const int frame = static_cast<int>(requested);
            if (sample == nullptr || !requested.isInt()
                || frame < std::min(32, sample->originalFrames()) || frame > sample->originalFrames())
                throw std::runtime_error("Escolha um fim válido dentro do áudio capturado.");
            preview.stop();
            sample->endFrame = frame == sample->originalFrames() ? 0 : frame;
            refreshMarks();
            message("Fim da amostra atualizado.");
        }
        else if (command == "pause") preview.pause();
        else if (command == "stop") preview.stop();
        else if (command == "detect")
        {
            const auto rows = sampleRows(args);
            if (const auto warning = shortHoldWarning(rows); warning.isNotEmpty())
                throw std::runtime_error(warning.toStdString());
            startDetection(rows);
        }
        else if (command == "removeLoop") removeLoops(sampleRows(args));
        else if (command == "setLoop")
        {
            loopStart.setText(args.getProperty("start", 0).toString(), false);
            loopEnd.setText(args.getProperty("end", 0).toString(), false);
            if (!applyLoop())
                throw std::runtime_error(status.getText().toStdString());
        }
        return bridgeState();
    }

private:
    enum class Job { none, capture, detect, exportFiles };
    bool openingPlugin = false;

    void handleIncomingMidiMessage(juce::MidiInput*, const juce::MidiMessage& message) override
    {
        preview.send(message);
    }

    juce::String setMidiInput(const juce::String& id)
    {
        if (midiInput && id == midiInput->getIdentifier())
            return instrument ? preview.monitor(*instrument) : juce::String {};
        std::unique_ptr<juce::MidiInput> next;
        if (id.isNotEmpty())
        {
            next = juce::MidiInput::openDevice(id, this);
            if (!next)
                throw std::runtime_error("Não foi possível abrir a entrada MIDI selecionada.");
        }
        if (midiInput)
        {
            midiInput->stop();
            for (int channel = 1; channel <= 16; ++channel)
            {
                preview.send(juce::MidiMessage::controllerEvent(channel, 64, 0));
                preview.send(juce::MidiMessage::allSoundOff(channel));
            }
        }
        midiInput = std::move(next);
        if (!midiInput)
            return {};
        const auto warning = instrument ? preview.monitor(*instrument) : juce::String {};
        midiInput->start();
        return warning;
    }

    void setCaptureGain(float value)
    {
        if (!std::isfinite(value) || value < -24.0f || value > 24.0f)
            throw std::runtime_error("O ganho deve estar entre -24 e +24 dB.");
        gainDb = value;
        preview.setGain(value);
    }

    static void validateCaptureProject(const juce::var& config)
    {
        const auto valid = [&](const char* key, double min, double max)
        {
            const auto value = config.getProperty(key, {});
            return (value.isInt() || value.isDouble()) && std::isfinite(static_cast<double>(value))
                && static_cast<double>(value) >= min && static_cast<double>(value) <= max;
        };
        const auto sampleRate = config.getProperty("rate", 0);
        const auto fileFormat = config.getProperty("format", 0);
        const auto channels = config.getProperty("channels", 2);
        const auto bits = config.getProperty("bits", 16);
        if (!valid("hold", 0.1, 30.0) || !valid("release", 0.0, 15.0) || !valid("gain", -24.0, 24.0)
            || !sampleRate.isInt() || (sampleRate != juce::var(44100) && sampleRate != juce::var(48000) && sampleRate != juce::var(96000))
            || !fileFormat.isInt() || !valid("format", 1, 7)
            || !channels.isInt() || (channels != juce::var(1) && channels != juce::var(2))
            || !bits.isInt() || (bits != juce::var(16) && bits != juce::var(24))
            || !config.getProperty("realtime", {}).isBool() || !config.getProperty("autoLoop", {}).isBool())
            throw std::runtime_error("O arquivo .Bz contém ajustes de captura inválidos.");
    }

    juce::var bridgeState()
    {
        juce::Array<juce::var> rows;
        int loops = 0;
        for (const auto& sample : session.samples)
        {
            const bool looped = sample.loop && sample.validLoop(*sample.loop);
            loops += looped ? 1 : 0;
            rows.add(::bronze::record({ {"note", noteName(sample.note)}, {"midi", sample.note},
                {"low", sample.keyLow}, {"high", sample.keyHigh}, {"velocity", sample.velocity},
                {"velocityLow", sample.velocityLow}, {"velocityHigh", sample.velocityHigh},
                {"endFrame", sample.frames()}, {"loop", looped},
                {"loopStart", looped ? sample.loop->start : -1},
                {"loopEnd", looped ? sample.loop->end : -1} }));
        }

        const auto config = ::bronze::record({ {"low", low.getText()}, {"high", high.getText()},
            {"step", step.getText()}, {"velocities", velocities.getText()}, {"hold", hold.getText()},
            {"tail", tail.getText()}, {"rate", rate.getSelectedId()}, {"name", exportName.getText()},
            {"folder", destination.getText()}, {"format", format.getSelectedId()},
            {"realtime", realtime.getToggleState()} });
        const int midi = captureMidi.load();
        return ::bronze::record({ {"status", status.getText()}, {"statusAlert", statusAlert}, {"busy", busy()}, {"progress", static_cast<double>(progress.load())},
                        {"plugin", pluginName}, {"pluginPath", pluginPath.getText()}, {"editorOpen", pluginWindow != nullptr},
                        {"settings", config},
                        {"loops", loops}, {"samples", rows}, {"selected", list.getSelectedRow()},
                        {"transport", preview.transportFor(selected())},
                        {"sampleName", session.bankName}, {"samplePrefix", session.samplePrefix},
                        {"capturing", job == Job::capture},
                        {"captureNote", midi >= 0 ? noteName(midi / 128) : juce::String {}},
                        {"captureVelocity", midi >= 0 ? midi % 128 : 0},
                        {"revision", sessionRevision}, {"lastExport", lastExport.getFullPathName()} });
    }

    juce::var waveData()
    {
        const auto* sample = selected();
        if (sample == nullptr)
            return {};
        const int count = sample->originalFrames();
        juce::Array<juce::var> waveChannels;
        for (const auto& channel : sample->channels)
        {
            juce::Array<juce::var> peaks;
            const int width = std::min(count, 1000);
            for (int x = 0; x < width; ++x)
            {
                const auto first = static_cast<std::int64_t>(x) * count / width;
                const auto end = static_cast<std::int64_t>(x + 1) * count / width;
                const auto [minimum, maximum] = std::minmax_element(channel.begin() + first, channel.begin() + end);
                const double scale = sample->gain / 256.0;
                peaks.add(static_cast<int>(std::floor(*minimum * scale)));
                peaks.add(static_cast<int>(std::floor(*maximum * scale)));
            }
            waveChannels.add(juce::var(peaks));
        }
        const bool looped = sample->loop && sample->validLoop(*sample->loop);
        return ::bronze::record({ {"frames", count}, {"endFrame", sample->frames()},
                        {"rate", session.rate}, {"sustain", sample->sustain},
                        {"start", looped ? sample->loop->start : -1},
                        {"end", looped ? sample->loop->end : -1}, {"peaks", waveChannels} });
    }

    juce::var loopDetail()
    {
        const auto* sample = selected();
        if (sample == nullptr || !sample->loop || !sample->validLoop(*sample->loop))
            return {};
        constexpr int radius = 192;
        juce::Array<juce::var> points;
        for (const int frame : { sample->loop->start, sample->loop->end })
        {
            const int first = std::max(0, frame - radius * 2);
            const int last = std::min(sample->frames(), frame + radius * 2 + 1);
            juce::Array<juce::var> channels;
            for (size_t channel = 0; channel < sample->channels.size(); ++channel)
            {
                juce::Array<juce::var> pcm;
                pcm.ensureStorageAllocated(last - first);
                for (int i = first; i < last; ++i)
                    pcm.add(static_cast<int>(std::floor(sample->valueAt(channel, i, false) / 256.0)));
                channels.add(juce::var(pcm));
            }
            points.add(::bronze::record({ {"frame", frame}, {"first", first}, {"channels", channels} }));
        }
        return ::bronze::record({ {"radius", radius}, {"points", points} });
    }

    void startCaptureFromFrontend(const juce::var& args)
    {
        const auto bankName = args.getProperty("sampleName", "").toString().trim();
        const auto prefix = args.getProperty("samplePrefix", "").toString().trim();
        if ((args.hasProperty("sampleName") || args.hasProperty("samplePrefix"))
            && (juce::File::createLegalFileName(bankName).trim().isEmpty()
                || juce::File::createLegalFileName(prefix).trim().isEmpty()))
            throw std::runtime_error("Informe o nome do sample e o nome das amostras.");
        if (args.hasProperty("realtime"))
            realtime.setToggleState(static_cast<bool>(args.getProperty("realtime", false)), juce::dontSendNotification);
        settingsFromFrontend = true;
        startCapture(bankName.substring(0, 75), prefix.substring(0, 55));
        settingsFromFrontend = false;
    }

    static void card(juce::Graphics& g, juce::Rectangle<int> area, const juce::String& title)
    {
        g.setColour(panel);
        g.fillRoundedRectangle(area.toFloat(), 9.0f);
        g.setColour(outline);
        g.drawRoundedRectangle(area.toFloat().reduced(0.5f), 9.0f, 1.0f);
        if (title.isNotEmpty())
        {
            g.setColour(ink);
            g.setFont(font(16.0f, true));
            g.drawText(title, area.withTrimmedLeft(16).withHeight(43), juce::Justification::centredLeft);
        }
    }

    static void label(juce::Graphics& g, const juce::String& text, const juce::Component& control)
    {
        const auto area = control.getBounds();
        g.setColour(muted);
        g.setFont(font(12.0f));
        g.drawText(text, area.getX(), area.getY() - 17, area.getWidth(), 16, juce::Justification::centredLeft, true);
    }

    static void right(juce::Rectangle<int>& line, juce::Component& component, int width)
    {
        component.setBounds(line.removeFromRight(width));
        line.removeFromRight(7);
    }

    static void pair(juce::Rectangle<int>& area, juce::Component& first, juce::Component& second)
    {
        auto line = area.removeFromTop(30);
        first.setBounds(line.removeFromLeft((line.getWidth() - 8) / 2));
        second.setBounds(line.withTrimmedLeft(8));
        area.removeFromTop(20);
    }

    static std::array<juce::Rectangle<int>, 4> columns(juce::Rectangle<int> line)
    {
        line = line.reduced(10, 0);
        const int width = line.getWidth();
        auto note = line.removeFromLeft(width * 23 / 100);
        auto range = line.removeFromLeft(width * 25 / 100);
        auto velocity = line.removeFromLeft(width * 30 / 100);
        return { note, range, velocity, line };
    }

    int getNumRows() override { return static_cast<int>(session.samples.size()); }

    void paintListBoxItem(int row, juce::Graphics& g, int width, int height, bool highlighted) override
    {
        if (!juce::isPositiveAndBelow(row, getNumRows()))
            return;
        const auto& sample = session.samples[static_cast<size_t>(row)];
        if (highlighted || row % 2 == 0)
            g.fillAll(highlighted ? juce::Colour(0xff43302a) : juce::Colour(0xff252229));
        g.setFont(font(13.0f, highlighted));
        const auto cell = columns({ 0, 0, width, height });
        g.setColour(ink);
        g.drawText(noteName(sample.note) + "  (" + juce::String(sample.note) + ")", cell[0],
                   juce::Justification::centredLeft, true);
        g.setColour(muted);
        g.drawText(juce::String(sample.keyLow) + "–"_ui + juce::String(sample.keyHigh), cell[1], juce::Justification::centredLeft);
        g.drawText(juce::String(sample.velocity) + "  (" + juce::String(sample.velocityLow) + "–"_ui
                   + juce::String(sample.velocityHigh) + ")", cell[2], juce::Justification::centredLeft);
        const bool looped = sample.loop && sample.validLoop(*sample.loop);
        g.setColour(looped ? green : muted);
        g.drawText(looped ? "Ativo" : "—"_ui, cell[3], juce::Justification::centredLeft);
    }

    void selectedRowsChanged(int) override
    {
        preview.stop();
        wave.show(selected(), session.rate);
        refreshMarks();
        updateControls();
    }

    void listBoxItemDoubleClicked(int, const juce::MouseEvent&) override { if (play.isEnabled()) play.triggerClick(); }
    void returnKeyPressed(int) override { if (play.isEnabled()) play.triggerClick(); }

    Sample* selected()
    {
        const auto index = list.getSelectedRow();
        return juce::isPositiveAndBelow(index, getNumRows()) ? &session.samples[static_cast<size_t>(index)] : nullptr;
    }

    void refreshMarks()
    {
        const auto* sample = selected();
        const auto points = sample == nullptr || !sample->loop || !sample->validLoop(*sample->loop)
            ? std::optional<Loop> {} : sample->loop;
        loopStart.setText(points ? juce::String(points->start) : juce::String {}, false);
        loopEnd.setText(points ? juce::String(points->end) : juce::String {}, false);
        wave.repaint();
        list.repaint();
    }

    static int integer(juce::String text, int minimum, int maximum)
    {
        text = text.trim();
        if (text.isEmpty() || !text.containsOnly("0123456789") || text.length() > 9
            || text.getIntValue() < minimum || text.getIntValue() > maximum)
            throw std::runtime_error("Confira os valores numéricos.");
        return text.getIntValue();
    }

    static double duration(juce::String text)
    {
        text = text.trim().replaceCharacter(',', '.');
        if (!text.containsAnyOf("0123456789") || !text.containsOnly("0123456789.")
            || text.indexOfChar('.') != text.lastIndexOfChar('.'))
            throw std::runtime_error("Digite uma duração em segundos.");
        return text.getDoubleValue();
    }

    bool applyLoop()
    {
        auto* sample = selected();
        if (sample == nullptr || busy())
            return false;
        try
        {
            const Loop points { integer(loopStart.getText(), 0, sample->frames()),
                                integer(loopEnd.getText(), 0, sample->frames()) };
            if (!sample->validLoop(points))
                throw std::runtime_error("O loop deve ter ao menos 32 frames e ficar na parte sustentada da nota.");
            preview.stop();
            sample->loop = points;
            refreshMarks();
            message("Loop atualizado.");
            return true;
        }
        catch (const std::exception& error) { alert(juce::String::fromUTF8(error.what())); }
        return false;
    }

    void choosePlugin()
    {
#if JUCE_WINDOWS
        const juce::File start("C:/Program Files/Common Files/VST3");
        const bool native = false;
        const juce::String extensions = "*.vst3;*.dll";
#else
        const juce::File start("/Library/Audio/Plug-Ins");
        const bool native = true;
        const juce::String extensions = "*.vst3;*.component";
#endif
        chooser = std::make_unique<juce::FileChooser>("Selecione um instrumento", start, extensions, native);
        chooser->launchAsync(juce::FileBrowserComponent::openMode | juce::FileBrowserComponent::canSelectFiles
                                | juce::FileBrowserComponent::canSelectDirectories,
            [this](const juce::FileChooser& source)
            {
                const auto path = source.getResult();
                if (path != juce::File())
                {
                    pluginPath.setText(path.getFullPathName(), false);
                    loadPath();
                }
            });
    }

    void chooseDestination()
    {
        auto current = juce::File::getSpecialLocation(juce::File::userDocumentsDirectory);
        if (juce::File::isAbsolutePath(destination.getText().trim()))
            current = juce::File(destination.getText().trim());
        chooser = std::make_unique<juce::FileChooser>("Pasta de exportação"_ui, current);
        chooser->launchAsync(juce::FileBrowserComponent::openMode | juce::FileBrowserComponent::canSelectDirectories,
            [this](const juce::FileChooser& source)
            {
                if (source.getResult().isDirectory())
                    destination.setText(source.getResult().getFullPathName(), false);
            });
    }

    bool loadPath()
    {
        if (busy())
            return false;
        const auto path = pluginPath.getText().trim().unquoted();
        try
        {
            // An AUv3 keeps the message loop running while it opens; other
            // requests see the view as busy until it finishes.
            const juce::ScopedValueSetter<bool> opening(openingPlugin, true);
            auto loaded = openInstrument(path);
            pluginWindow.reset();
            preview.stopInstrument();
            instrument = std::move(loaded);
            pluginName = instrument->name();
            // Samples from a completed capture keep their current export name.
            if (session.samples.empty())
                exportName.setText(pluginName);
            message("Instrumento carregado. Abra o editor para escolher um preset.");
            if (midiInput)
                if (const auto error = preview.monitor(*instrument); error.isNotEmpty())
                    alert(error);
            repaint(pluginCard);
            updateControls();
            return true;
        }
        catch (const std::exception& error) { alert(juce::String::fromUTF8(error.what())); }
        return false;
    }

    void showEditor()
    {
        if (!instrument || busy())
            return;
        if (pluginWindow)
        {
            pluginWindow->setMinimised(false);
            pluginWindow->bringBack();
            return;
        }
        if (const auto error = preview.monitor(*instrument); error.isNotEmpty())
            alert(error);
        else
            message("Áudio ativo em "_ui + preview.outputName() + ".");
        auto editor = instrument->editor();
        if (!editor)
        {
            alert("Este plugin não oferece um editor."_ui);
            return;
        }
        pluginWindow = std::make_unique<EditorWindow>(instrument->name(), std::move(editor),
            [safe = juce::Component::SafePointer<MainView>(this)]
            {
                if (safe != nullptr)
                    safe->pluginWindow.reset();
            });
    }

    void openMappingWindow()
    {
        preview.stop();
        if (!mappingWindow)
            mappingWindow = std::make_unique<MappingWindow>(mapping);
        mappingWindow->setVisible(true);
        juce::Process::makeForegroundProcess();
        mappingWindow->toFront(true);
    }

    Settings mapSettings()
    {
        Settings settings;
        settings.low = integer(low.getText(), 0, 127);
        settings.high = integer(high.getText(), settings.low, 127);
        settings.step = integer(step.getText(), 1, 127);

        std::vector<int> triggers;
        const auto values = juce::StringArray::fromTokens(velocities.getText(), ",", "");
        for (const auto& value : values)
            triggers.push_back(integer(value, 1, 127));
        std::sort(triggers.begin(), triggers.end());
        triggers.erase(std::unique(triggers.begin(), triggers.end()), triggers.end());
        mapping.setRange(settings.low, settings.high, settings.step);
        mapping.setDefaultLayers(makeLayers(triggers));
        mapping.copyLayersTo(settings);
        return settings;
    }

    bool refreshMap(bool reportError)
    {
        try
        {
            (void) mapSettings();
            return true;
        }
        catch (const std::exception& error)
        {
            if (reportError)
                alert(juce::String::fromUTF8(error.what()));
            return false;
        }
    }

    void startCapture(const juce::String& bankName = {}, const juce::String& prefix = {})
    {
        if (!instrument || busy())
            return;
        try
        {
            auto settings = mapSettings();
            if (makeZones(settings).empty())
            {
                if (!settingsFromFrontend)
                    openMappingWindow();
                alert("Marque uma nota no teclado ou use Preencher pelo passo.");
                return;
            }
            settings.hold = duration(hold.getText());
            settings.tail = duration(tail.getText());
            settings.gainDb = gainDb;
            settings.rate = rate.getSelectedId();
            settings.channels = captureChannels;
            settings.realtime = realtime.getToggleState();
            settings.mode = captureMode;
            pluginWindow.reset();
            preview.stopInstrument();
            instrument->prepare(settings.rate, settings.realtime);
            capturePrepared = true;
            captureMidi.store(-1);
            launch(Job::capture, "Preparando a captura…"_ui, [this, settings, bankName, prefix]
            {
                pendingSession = capture(*instrument, settings, onProgress(), onCancel(), outputMeter,
                    [this](int note, int velocity) { captureMidi.store(note * 128 + velocity); });
                pendingSession.bankName = bankName;
                pendingSession.samplePrefix = prefix;
            });
            if (busy())
                replaceSession({});
            else
            {
                finishCapture();
                if (midiInput)
                    (void) preview.monitor(*instrument);
            }
        }
        catch (const std::exception& error)
        {
            if (midiInput)
                (void) preview.monitor(*instrument);
            alert(juce::String::fromUTF8(error.what()));
        }
    }

    void finishCapture()
    {
        if (capturePrepared)
        {
            capturePrepared = false;
            instrument->finish();
        }
    }

    void startDetection()
    {
        if (selected() != nullptr)
            startDetection({ list.getSelectedRow() });
    }

    std::vector<int> sampleRows(const juce::var& args)
    {
        if (!args.hasProperty("rows"))
            return selected() != nullptr ? std::vector<int> { list.getSelectedRow() } : std::vector<int> {};

        const auto selection = args.getProperty("rows", {});
        const auto* rows = selection.getArray();
        if (rows == nullptr || rows->size() > getNumRows())
            throw std::runtime_error("Seleção de amostras inválida.");
        std::vector<int> indices;
        for (const auto& row : *rows)
        {
            const int index = static_cast<int>(row);
            if (!row.isInt() || !juce::isPositiveAndBelow(index, getNumRows()))
                throw std::runtime_error("Seleção de amostras inválida.");
            indices.push_back(index);
        }
        std::sort(indices.begin(), indices.end());
        indices.erase(std::unique(indices.begin(), indices.end()), indices.end());
        return indices;
    }

    void removeLoops(const std::vector<int>& rows)
    {
        if (busy() || rows.empty())
            return;
        preview.stop();
        size_t removed = 0;
        for (const int row : rows)
        {
            auto& loop = session.samples[static_cast<size_t>(row)].loop;
            removed += loop.has_value();
            loop.reset();
        }
        refreshMarks();
        message(removed == 1 ? "1 loop removido." : juce::String(removed) + " loops removidos.");
    }

    // Loop detection needs a long sustained region to find long, seamless loops.
    juce::String shortHoldWarning(const std::vector<int>& rows) const
    {
        constexpr double minimumHold = 9.0;
        double shortest = minimumHold;
        for (const int row : rows)
            shortest = std::min(shortest,
                static_cast<double>(session.samples[static_cast<size_t>(row)].sustain) / session.rate);
        if (shortest >= minimumHold - 0.01)
            return {};
        return "Para detectar loops, sampleie com Hold de no mínimo 9 s (a amostra mais curta tem "_ui
            + juce::String(shortest, 2).replaceCharacter('.', ',') + " s).";
    }

    void startDetection(std::vector<int> rows)
    {
        if (rows.empty() || busy())
            return;
        if (const auto warning = shortHoldWarning(rows); warning.isNotEmpty())
        {
            alert(warning);
            return;
        }
        detectionTotal = static_cast<int>(rows.size());
        launch(Job::detect, "Detectando loops…"_ui, [this, rows = std::move(rows)]
        {
            for (size_t i = 0; i < rows.size() && !cancelled.load(); ++i)
            {
                const int row = rows[i];
                if (const auto loop = findLoop(session.samples[static_cast<size_t>(row)], session.rate, onCancel()))
                    pendingLoops.emplace_back(row, *loop);
                progress.store(static_cast<float>(i + 1) / static_cast<float>(rows.size()));
            }
        });
    }

    void startExport()
    {
        const auto path = destination.getText().trim().unquoted();
        if (!juce::File::isAbsolutePath(path))
        {
            alert("Escolha uma pasta de destino.");
            return;
        }
        if (session.samples.empty())
            return;
        const auto name = session.bankName.isNotEmpty() ? session.bankName : exportName.getText();
        const int chosen = format.getSelectedId();
        const Output type { chosen != 3, chosen == 1 || chosen == 3 || chosen == 5 || chosen == 7,
                            chosen == 4 || chosen == 5 || chosen == 7, chosen == 6 || chosen == 7 };
        launch(Job::exportFiles, "Exportando os arquivos…"_ui, [this, path, name, type, bits = exportBits]
        {
            pendingFolder = exportSession(session, juce::File(path), name, type, bits, onProgress(), onCancel());
        });
    }

    Progress onProgress() { return [this](float value) { progress.store(value); }; }
    Cancel onCancel() { return [this] { return cancelled.load(); }; }

    void launch(Job action, const juce::String& description, std::function<void()> work)
    {
        if (busy())
            return;
        preview.stop();
        job = action;
        cancelled = false;
        finished = false;
        progress = 0;
        workError.clear();
        message(description);
        try
        {
            worker = std::thread([this, work = std::move(work)]
            {
                try { work(); }
                catch (const std::exception& error) { workError = juce::String::fromUTF8(error.what()); }
                catch (...) { workError = "Ocorreu um erro durante o processamento."; }
                finished.store(true);
            });
        }
        catch (const std::exception& error)
        {
            job = Job::none;
            alert(juce::String::fromUTF8(error.what()));
        }
        updateControls();
    }

    void timerCallback() override
    {
        progressValue = progress.load();
        if (!busy() || !finished.load())
            return;

        worker.join();
        const auto completedJob = job;
        if (completedJob == Job::capture)
        {
            finishCapture();
            captureMidi.store(-1);
            if (midiInput)
                (void) preview.monitor(*instrument);
        }
        job = Job::none;
        if (workError.isNotEmpty())
            alert(workError);
        else if (completedJob == Job::exportFiles && pendingFolder.exists())
        {
            lastExport = pendingFolder;
            message("Exportação concluída em "_ui + lastExport.getFullPathName());
        }
        else if (cancelled.load())
            message("Operação cancelada."_ui);
        else if (completedJob == Job::capture)
        {
            replaceSession(std::move(pendingSession));
            const auto loops = std::count_if(session.samples.begin(), session.samples.end(),
                                            [](const Sample& sample) { return sample.loop && sample.validLoop(*sample.loop); });
            const auto summary = juce::String(session.samples.size()) + " amostras capturadas";
            if (session.firstSilentLayer)
            {
                const auto [note, velocity] = *session.firstSilentLayer;
                alert(summary + " · "_ui + juce::String(session.silentLayers)
                      + " sem sinal · "_ui + noteName(note) + " V" + juce::String(velocity));
            }
            else
                message(summary + " · "_ui + juce::String(loops) + " com loop");
        }
        else if (completedJob == Job::detect)
        {
            for (const auto& [row, loop] : pendingLoops)
                session.samples[static_cast<size_t>(row)].loop = loop;
            refreshMarks();
            if (pendingLoops.empty())
                alert("Nenhum loop estável encontrado."_ui);
            else
                message("Loop detectado em "_ui + juce::String(pendingLoops.size()) + " de "
                    + juce::String(detectionTotal) + " amostras.");
        }
        pendingFolder = juce::File();
        pendingSession = {};
        pendingLoops.clear();
        updateControls();
        repaint();
    }

    void replaceSession(Session next)
    {
        preview.stop();
        wave.show(nullptr);
        list.deselectAllRows();
        session = std::move(next);
        ++sessionRevision;
        list.updateContent();
        if (!session.samples.empty())
            list.selectRow(0);
    }

    bool busy() const { return job != Job::none || openingPlugin; }
    void message(const juce::String& value)
    {
        statusAlert = false;
        status.setText(value, juce::dontSendNotification);
    }

    // A message that needs attention: an error, a warning or nothing found.
    void alert(const juce::String& value)
    {
        message(value);
        statusAlert = true;
    }

    bool statusAlert = false;

    void updateControls()
    {
        const bool idle = !busy();
        for (auto* component : std::initializer_list<juce::Component*> {
                 &pluginPath, &browse, &open, &low, &high, &step, &velocities, &hold, &tail,
                 &realtime, &rate, &list, &wave, &format, &mapping, &mapButton,
                 &destination, &chooseFolder, &exportName })
            component->setEnabled(idle);
        record.setEnabled(idle && instrument != nullptr);
        editorButton.setEnabled(idle && instrument != nullptr);
        cancel.setEnabled(!idle);
        const auto* sample = selected();
        for (auto* component : std::initializer_list<juce::Component*> {
                 &play, &stop, &detect, &removeLoop, &loopStart, &loopEnd, &applyButton })
            component->setEnabled(idle && sample != nullptr);
        exportButton.setEnabled(idle && !session.samples.empty());
        folderButton.setEnabled(idle && lastExport.exists());
        progressBar.setVisible(!idle);
    }

    Theme theme;
    Session session, pendingSession;
    OutputMeter outputMeter;
    Preview preview { outputMeter };
    float gainDb = 0.0f;
    std::unique_ptr<Instrument> instrument;
    std::unique_ptr<juce::MidiInput> midiInput;
    std::unique_ptr<EditorWindow> pluginWindow;
    std::unique_ptr<juce::FileChooser> chooser;
    juce::TextEditor pluginPath, low, high, step, velocities, hold, tail, destination, exportName, loopStart, loopEnd;
    juce::TextButton browse { "Procurar…"_ui }, open { "Abrir" }, editorButton { "Editor do plugin" };
    juce::TextButton record { "Capturar" }, cancel { "Cancelar" };
    juce::TextButton chooseFolder { "Pasta…"_ui }, exportButton { "Exportar" }, folderButton { "Ver saída"_ui };
    juce::TextButton play { "Ouvir" }, stop { "Parar" }, detect { "Buscar loop" },
                     removeLoop { "Remover loop" }, applyButton { "Aplicar" };
    juce::ToggleButton realtime { "Capturar em tempo real" };
    juce::ComboBox rate, format;
    int captureChannels = 2, exportBits = 16;
    int captureMode = Settings::standard; // Default, Noise or Damper (button beside Samplear)
    juce::Label status;
    juce::ListBox list;
    Waveform wave;
    MappingView mapping;
    juce::TextButton mapButton { "Abrir mapa MIDI" };
    std::unique_ptr<MappingWindow> mappingWindow;
    double progressValue = 0.0;
    juce::ProgressBar progressBar;
    juce::Rectangle<int> pluginCard, captureCard, exportCard, sampleCard, sampleHeader;
    juce::File pendingFolder, lastExport;
    juce::String pluginName, workError;
    std::vector<std::pair<int, Loop>> pendingLoops;
    std::thread worker;
    std::atomic<float> progress { 0.0f };
    std::atomic<int> captureMidi { -1 };
    std::atomic<bool> cancelled { false }, finished { false };
    Job job = Job::none;
    bool capturePrepared = false;
    int detectionTotal = 0;
    int sessionRevision = 0;
    bool settingsFromFrontend = false;
};

class MainWindow final : public juce::DocumentWindow
{
public:
    explicit MainWindow(bool visible = true) : DocumentWindow("Bronze Converter", background, allButtons)
    {
        setUsingNativeTitleBar(true);
        setContentOwned(new MainView(), true);
        setResizable(true, false);
        setResizeLimits(865, 652, 2200, 1500);
        auto size = juce::Point<int>(1120, 780);
        if (const auto* display = juce::Desktop::getInstance().getDisplays().getPrimaryDisplay())
        {
            size.x = juce::jlimit(865, size.x, display->userArea.getWidth() - 20);
            size.y = juce::jlimit(652, size.y, display->userArea.getHeight() - 55);
        }
        centreWithSize(size.x, size.y);
        setVisible(visible);
    }

    MainView* view() const { return static_cast<MainView*>(getContentComponent()); }
    void closeButtonPressed() override { juce::JUCEApplication::getInstance()->systemRequestedQuit(); }
};
}
}

class BronzeApplication final : public juce::JUCEApplication
{
public:
    const juce::String getApplicationName() override { return "Bronze Converter"; }
    const juce::String getApplicationVersion() override { return BRONZE_VERSION; }
    void initialise(const juce::String& commandLine) override
    {
        // Scanner: lê um VST3 (caminho em BRONZE_SCAN_PATH) num processo próprio,
        // para que um plugin que trave não derrube o motor nem a interface.
        if (commandLine.contains("--scan-vst3"))
        {
#if JUCE_MAC
            juce::Process::setDockIconVisible(false);
#endif
            const auto path = juce::SystemStats::getEnvironmentVariable("BRONZE_SCAN_PATH", {});
            try
            {
                std::cout << juce::JSON::toString(bronze::scanVst3(path), true).toStdString() << std::endl;
            }
            catch (const std::exception& error)
            {
                std::cout << juce::JSON::toString(bronze::record({ {"error", juce::String::fromUTF8(error.what())} }), true)
                    .toStdString() << std::endl;
            }
            quit();
            return;
        }
        const bool bridged = commandLine.contains("--electron-host");
        window = std::make_unique<bronze::MainWindow>(!bridged);
        if (bridged)
        {
            auto view = juce::Component::SafePointer<bronze::MainView>(window->view());
            bridge = std::thread([view]
            {
                for (std::string line; std::getline(std::cin, line);)
                {
                    const auto input = juce::JSON::parse(juce::String::fromUTF8(line.c_str()));
                    const auto command = input.getProperty("method", "").toString();
                    if (command == "shutdown")
                        break;
                    if (!input.isObject())
                        continue;
                    juce::MessageManager::callAsync([view, input, command]
                    {
                        if (view == nullptr)
                            return;
                        const auto id = input.getProperty("id", 0);
                        try
                        {
                            const auto result = view->bridgeRequest(command, input.getProperty("args", {}));
                            std::cout << juce::JSON::toString(bronze::record({ {"id", id}, {"result", result} }), true)
                                .toStdString() << std::endl;
                        }
                        catch (const std::exception& error)
                        {
                            std::cout << juce::JSON::toString(bronze::record({ {"id", id},
                                {"error", juce::String::fromUTF8(error.what())} }), true).toStdString() << std::endl;
                        }
                    });
                }
                juce::MessageManager::callAsync([] { juce::JUCEApplication::getInstance()->systemRequestedQuit(); });
            });
        }
    }

    void shutdown() override
    {
        if (bridge.joinable())
            bridge.join();
        window.reset();
    }

private:
    std::unique_ptr<bronze::MainWindow> window;
    std::thread bridge;
};

START_JUCE_APPLICATION(BronzeApplication)
