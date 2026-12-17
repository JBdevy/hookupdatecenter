#include "Sampling.h"
#include <vst.h>
#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstring>
#include <stdexcept>

namespace bronze
{
namespace
{
constexpr double tempo = 120.0;

// Hosts VST3 and Audio Unit instances through JUCE.
class HostedInstrument final : public Instrument, private juce::AudioPlayHead
{
public:
    explicit HostedInstrument(std::unique_ptr<juce::AudioPluginInstance> instance)
        : plugin(std::move(instance))
    {
        // As saídas extras ficam como o plugin define: o Keyscape continua escrevendo
        // nas 9 saídas e derruba o motor quando o host desliga as auxiliares.
        plugin->setPlayHead(this);
    }

    juce::String name() const override { return plugin->getName(); }
    int inputs() const override { return plugin->getTotalNumInputChannels(); }
    int latencySamples() const override { return plugin->getLatencySamples(); }
    int outputs() const override
    {
        const int main = plugin->getMainBusNumOutputChannels();
        return main > 0 ? main : plugin->getTotalNumOutputChannels();
    }
    int channels() const override
    {
        return std::max(plugin->getTotalNumInputChannels(), plugin->getTotalNumOutputChannels());
    }

    void prepare(int sampleRate, bool realtime) override
    {
        rate.store(sampleRate);
        plugin->setNonRealtime(!realtime);
        plugin->setRateAndBufferSizeDetails(sampleRate, blockSize);
        plugin->prepareToPlay(sampleRate, blockSize);
    }

    void finish() override { plugin->releaseResources(); }
    void position(std::int64_t frame) override { currentFrame.store(frame); }

    void process(juce::AudioBuffer<float>& audio, juce::MidiBuffer& midi) override
    {
        plugin->processBlock(audio, midi);
    }

    std::unique_ptr<juce::Component> editor() override
    {
        if (auto* panel = plugin->createEditorIfNeeded())
            return std::unique_ptr<juce::Component>(panel);
        return std::make_unique<juce::GenericAudioProcessorEditor>(*plugin);
    }

private:
    juce::Optional<PositionInfo> getPosition() const override
    {
        PositionInfo info;
        const auto frame = currentFrame.load();
        const auto seconds = static_cast<double>(frame) / rate.load();
        const auto beat = seconds * tempo / 60.0;
        info.setTimeInSamples(frame);
        info.setTimeInSeconds(seconds);
        info.setBpm(tempo);
        info.setPpqPosition(beat);
        info.setPpqPositionOfLastBarStart(std::floor(beat / 4.0) * 4.0);
        info.setTimeSignature(TimeSignature { 4, 4 });
        info.setIsPlaying(true);
        return info;
    }

    std::atomic<int> rate { 44100 };
    std::atomic<std::int64_t> currentFrame { 0 };
    std::unique_ptr<juce::AudioPluginInstance> plugin;
};

// These structures are passed across the legacy plug-in ABI.
struct LegacyEvents
{
    std::int32_t count = 0;
    std::intptr_t reserved = 0;
    std::array<vst_event_t*, 8> events {};
};

struct LegacyTime
{
    double samplePosition, sampleRate, nanoseconds, quarterPosition, bpm, barStart, cycleStart, cycleEnd;
    std::int32_t numerator, denominator, smpteOffset, smpteRate, samplesToClock, flags;
};

class LegacyInstrument;

class LegacyEditor final : public juce::Component, private juce::Timer
{
public:
    explicit LegacyEditor(LegacyInstrument&);
    ~LegacyEditor() override;
    void visibilityChanged() override { tryOpen(); }
    void parentHierarchyChanged() override { tryOpen(); }

private:
    void tryOpen();
    void timerCallback() override;
    LegacyInstrument& owner;
    bool opened = false;
};

class LegacyInstrument final : public Instrument
{
public:
    explicit LegacyInstrument(const juce::File& path)
        : label(path.getFileNameWithoutExtension()), directory(path.getParentDirectory())
    {
        const auto binary = binaryFor(path);
        if (!library.open(binary.getFullPathName()))
            throw std::runtime_error("Não foi possível abrir o VST2. Confira a arquitetura e as dependências do plugin.");

        using Entry = vst_effect_t* (VST_FUNCTION_INTERFACE*)(vst_host_callback_t);
        auto entry = reinterpret_cast<Entry>(library.getFunction("VSTPluginMain"));
        if (entry == nullptr)
        {
#if JUCE_MAC
            entry = reinterpret_cast<Entry>(library.getFunction("main_macho"));
#else
            entry = reinterpret_cast<Entry>(library.getFunction("main"));
#endif
        }
        if (entry == nullptr)
            throw std::runtime_error("O arquivo não tem uma entrada de plugin VST2.");
        effect = entry(&callback);
        if (effect == nullptr || effect->magic_number != VST_MAGICNUMBER || effect->control == nullptr)
            throw std::runtime_error("O plugin VST2 recusou a inicialização.");

        effect->host_internal = this;
        dispatch(VST_EFFECT_OPCODE_INITIALIZE);
        inCount = effect->num_inputs;
        outCount = effect->num_outputs;
        const bool hasMidi = (effect->flags & VST_EFFECT_FLAG_INSTRUMENT) != 0
            || dispatch(VST_EFFECT_OPCODE_SUPPORTS, 0, 0, midiCapability) > 0;
        if (!hasMidi || inCount < 0 || inCount > 128 || outCount < 1 || outCount > 128
            || (effect->process_float == nullptr && effect->process == nullptr))
        {
            dispatch(VST_EFFECT_OPCODE_DESTROY);
            throw std::runtime_error("Selecione um instrumento VST2 com saída de áudio e entrada MIDI.");
        }

        std::array<char, 256> text {};
        if (dispatch(VST_EFFECT_OPCODE_NAME, 0, 0, text.data()) != 0 && text.front() != 0)
            label = juce::String::fromUTF8(text.data());
        dispatch(VST_EFFECT_OPCODE_SET_SAMPLE_RATE, 0, 0, nullptr, 44100.0f);
        dispatch(VST_EFFECT_OPCODE_SET_BLOCK_SIZE, 0, blockSize);
    }

    ~LegacyInstrument() override { dispatch(VST_EFFECT_OPCODE_DESTROY); }

    juce::String name() const override { return label; }
    int inputs() const override { return inCount; }
    int outputs() const override { return outCount; }
    int latencySamples() const override { return effect->delay; }

    void prepare(int sampleRate, bool realtime) override
    {
        rate.store(sampleRate);
        processLevel.store(realtime ? VST_HOST_ACTIVE_THREAD_AUDIO : 4);
        silentInput.setSize(inCount, blockSize);
        silentInput.clear();
        for (int i = 0; i < inCount; ++i)
            inputPointers[static_cast<size_t>(i)] = silentInput.getReadPointer(i);
        dispatch(VST_EFFECT_OPCODE_SET_SAMPLE_RATE, 0, 0, nullptr, static_cast<float>(sampleRate));
        dispatch(VST_EFFECT_OPCODE_SET_BLOCK_SIZE, 0, blockSize);
        dispatch(VST_EFFECT_OPCODE_PAUSE_UNPAUSE, 0, 1);
        dispatch(VST_EFFECT_OPCODE_PROCESS_BEGIN);
        processing.store(true);
    }

    void finish() override
    {
        dispatch(VST_EFFECT_OPCODE_PROCESS_END);
        dispatch(VST_EFFECT_OPCODE_PAUSE_UNPAUSE);
        processing.store(false);
    }

    void position(std::int64_t frame) override { currentFrame.store(frame); }

    void process(juce::AudioBuffer<float>& audio, juce::MidiBuffer& midi) override
    {
        LegacyEvents list;
        std::array<vst_event_midi_t, 8> events {};
        for (const auto metadata : midi)
        {
            if (metadata.numBytes > 3 || list.count >= static_cast<int>(list.events.size()))
                continue;
            auto& event = events[static_cast<size_t>(list.count)];
            event.event.type = VST_EVENT_TYPE_MIDI;
            event.event.size = sizeof(vst_event_midi_t) - 2 * sizeof(std::int32_t);
            event.event.offset = metadata.samplePosition;
            std::memcpy(event.midi.data, metadata.data, static_cast<size_t>(metadata.numBytes));
            list.events[static_cast<size_t>(list.count++)] = &event.event;
        }
        if (list.count != 0)
            dispatch(VST_EFFECT_OPCODE_EVENT, 0, 0, &list);
        const auto processFloat = effect->process_float != nullptr ? effect->process_float : effect->process;
        std::array<float*, 128> outputPointers {};
        std::copy_n(audio.getArrayOfWritePointers(), outCount, outputPointers.begin());
        processFloat(effect, inputPointers.data(), outputPointers.data(), audio.getNumSamples());
    }

    std::unique_ptr<juce::Component> editor() override
    {
        if ((effect->flags & VST_EFFECT_FLAG_EDITOR) == 0)
            return {};
        return std::make_unique<LegacyEditor>(*this);
    }

    std::intptr_t dispatch(int opcode, int index = 0, std::intptr_t value = 0,
                           void* data = nullptr, float option = 0.0f)
    {
        return effect->control(effect, opcode, index, value, data, option);
    }

    LegacyEditor* openEditor = nullptr;

private:
    static juce::File binaryFor(const juce::File& file)
    {
#if JUCE_MAC
        const auto folder = file.getChildFile("Contents/MacOS");
        const auto named = folder.getChildFile(file.getFileNameWithoutExtension());
        if (named.existsAsFile())
            return named;
        const auto executables = folder.findChildFiles(juce::File::findFiles, false);
        if (executables.size() == 1)
            return executables[0];
        throw std::runtime_error("O pacote VST2 não contém um executável reconhecível.");
#else
        return file;
#endif
    }

    static std::intptr_t VST_FUNCTION_INTERFACE callback(vst_effect_t* instance, std::int32_t opcode,
        std::int32_t index, std::int64_t value, const char* data, float)
    {
        auto* self = instance == nullptr ? nullptr : static_cast<LegacyInstrument*>(instance->host_internal);
        switch (opcode)
        {
            case VST_HOST_OPCODE_VST_VERSION: return VST_VERSION_2_4_0_0;
            case VST_HOST_OPCODE_GET_SAMPLE_RATE: return self == nullptr ? 44100 : self->rate.load();
            case VST_HOST_OPCODE_GET_BLOCK_SIZE: return blockSize;
            case VST_HOST_OPCODE_GET_ACTIVE_THREAD:
                return self != nullptr && self->processing.load()
                    ? self->processLevel.load() : VST_HOST_ACTIVE_THREAD_INTERFACE;
            case VST_HOST_OPCODE_VENDOR_VERSION: return 1000;
            case VST_HOST_OPCODE_LANGUAGE: return 1;
            case VST_HOST_OPCODE_VENDOR_NAME:
            case VST_HOST_OPCODE_PRODUCT_NAME:
                if (data != nullptr)
                    std::memcpy(const_cast<char*>(data), "Bronze Converter", sizeof("Bronze Converter"));
                return 1;
            case VST_HOST_OPCODE_GET_EFFECT_DIRECTORY:
                return self == nullptr ? 0 : reinterpret_cast<std::intptr_t>(self->directory.getFullPathName().toRawUTF8());
            case VST_HOST_OPCODE_EDITOR_RESIZE:
                if (self != nullptr && self->openEditor != nullptr && index > 0 && index <= 8192
                    && value > 0 && value <= 8192
                    && juce::MessageManager::getInstance()->isThisTheMessageThread())
                {
                    self->openEditor->setSize(index, static_cast<int>(value));
                    return 1;
                }
                return 0;
            case VST_HOST_OPCODE_SUPPORTS:
                if (data == nullptr)
                    return 0;
                for (const char* capability : { "sendVstEvents", "sendVstMidiEvent", "sendVstTimeInfo",
                                                "sizeWindow" })
                    if (std::strcmp(data, capability) == 0)
                        return 1;
#if JUCE_MAC
                if (std::strcmp(data, "hasCockosViewAsConfig") == 0)
                    return 0xbeef0000;
#endif
                return 0;
            case 7: // audioMasterGetTime
            {
                thread_local LegacyTime time {};
                const auto frame = self == nullptr ? 0 : self->currentFrame.load();
                const auto rateNow = self == nullptr ? 44100 : self->rate.load();
                const auto beat = static_cast<double>(frame) / rateNow * tempo / 60.0;
                time = { static_cast<double>(frame), static_cast<double>(rateNow), 0.0, beat, tempo,
                         std::floor(beat / 4.0) * 4.0, 0.0, 0.0, 4, 4, 0, 0, 0, 0x2e02 };
                return reinterpret_cast<std::intptr_t>(&time);
            }
            default: return 0;
        }
    }

    inline static char midiCapability[] = "receiveVstMidiEvent";
    juce::DynamicLibrary library;
    juce::String label;
    juce::File directory;
    vst_effect_t* effect = nullptr;
    int inCount = 0, outCount = 0;
    juce::AudioBuffer<float> silentInput;
    std::array<const float*, 128> inputPointers {};
    std::atomic<int> rate { 44100 };
    std::atomic<std::int64_t> currentFrame { 0 };
    std::atomic<int> processLevel { 4 };
    std::atomic<bool> processing { false };
};

LegacyEditor::LegacyEditor(LegacyInstrument& instrument) : owner(instrument)
{
    setSize(420, 280);
}

LegacyEditor::~LegacyEditor()
{
    stopTimer();
    if (opened)
        owner.dispatch(VST_EFFECT_OPCODE_EDITOR_CLOSE);
    owner.openEditor = nullptr;
}

void LegacyEditor::tryOpen()
{
    auto* handle = getWindowHandle();
    if (opened || handle == nullptr || !isShowing())
        return;

    opened = true;
    owner.openEditor = this;
    vst_rect_t* area = nullptr;
    owner.dispatch(VST_EFFECT_OPCODE_EDITOR_GET_RECT, 0, 0, &area);
    owner.dispatch(VST_EFFECT_OPCODE_EDITOR_OPEN, 0, 0, handle);
    owner.dispatch(VST_EFFECT_OPCODE_EDITOR_GET_RECT, 0, 0, &area);
    if (area != nullptr && area->right > area->left && area->bottom > area->top)
        setSize(area->right - area->left, area->bottom - area->top);
    startTimerHz(30);
}

void LegacyEditor::timerCallback()
{
    owner.dispatch(VST_EFFECT_OPCODE_EDITOR_KEEP_ALIVE);
}

std::unique_ptr<HostedInstrument> openVst3(const juce::File& path)
{
    juce::VST3PluginFormat format;
    juce::OwnedArray<juce::PluginDescription> descriptions;
    format.findAllTypesForFile(descriptions, path.getFullPathName());
    const auto found = std::find_if(descriptions.begin(), descriptions.end(),
                                   [](auto* description) { return description->isInstrument; });
    if (found == descriptions.end())
        throw std::runtime_error("Nenhum instrumento VST3 encontrado. Confira a arquitetura do plugin.");

    juce::AudioPluginFormatManager manager;
    manager.addFormat(new juce::VST3PluginFormat());
    juce::String error;
    auto instance = manager.createPluginInstance(**found, 44100.0, blockSize, error);
    if (instance == nullptr)
        throw std::runtime_error(error.isNotEmpty() ? error.toStdString() : "O instrumento VST3 não abriu.");
    return std::make_unique<HostedInstrument>(std::move(instance));
}

#if JUCE_MAC
bool isAudioUnitInstrument(const juce::String& identifier)
{
    // Only instruments (aumu); music effects (aumf) such as EQs also take MIDI.
    return identifier.startsWith("AudioUnit:Synths/aumu,");
}

std::unique_ptr<HostedInstrument> openAudioUnit(const juce::String& fileOrIdentifier)
{
    juce::AudioUnitPluginFormat format;
    if (!format.fileMightContainThisPluginType(fileOrIdentifier))
        throw std::runtime_error("Audio Unit não encontrado. Confira se ele está instalado neste Mac.");

    juce::PluginDescription description;
    description.pluginFormatName = format.getName();
    description.fileOrIdentifier = fileOrIdentifier;
    description.name = format.getNameOfPluginFromIdentifier(fileOrIdentifier);

    // AUv3 instantiates asynchronously and needs a free message loop, so the
    // loop keeps running until the plugin answers.
    struct Result
    {
        bool done = false;
        std::unique_ptr<juce::AudioPluginInstance> instance;
        juce::String error;
    };
    auto result = std::make_shared<Result>();
    format.createPluginInstanceAsync(description, 44100.0, blockSize,
        [result](std::unique_ptr<juce::AudioPluginInstance> created, const juce::String& message)
        {
            result->instance = std::move(created);
            result->error = message;
            result->done = true;
        });
    const auto deadline = juce::Time::getMillisecondCounter() + 60000;
    while (!result->done && juce::Time::getMillisecondCounter() < deadline)
        juce::MessageManager::getInstance()->runDispatchLoopUntil(20);
    if (!result->done)
        throw std::runtime_error("O Audio Unit não respondeu ao abrir.");
    auto instance = std::move(result->instance);
    if (instance == nullptr)
        throw std::runtime_error(result->error.isNotEmpty() ? result->error.toStdString() : "O Audio Unit não abriu.");
    if (!instance->getPluginDescription().isInstrument && !instance->acceptsMidi())
        throw std::runtime_error("Selecione um instrumento Audio Unit com entrada MIDI.");
    if (instance->getTotalNumOutputChannels() < 1)
        throw std::runtime_error("O Audio Unit não tem saída de áudio.");
    return std::make_unique<HostedInstrument>(std::move(instance));
}
#endif
}

std::unique_ptr<Instrument> openInstrument(const juce::String& fileOrIdentifier)
{
#if JUCE_MAC
    if (fileOrIdentifier.startsWith("AudioUnit:"))
        return openAudioUnit(fileOrIdentifier);
#endif
    if (!juce::File::isAbsolutePath(fileOrIdentifier))
        throw std::runtime_error("Selecione ou informe o caminho completo do plugin.");
    const juce::File path(fileOrIdentifier);

#if JUCE_WINDOWS
    if (path.hasFileExtension("dll"))
        return std::make_unique<LegacyInstrument>(path);
#endif
#if JUCE_MAC
    if (path.hasFileExtension("component") && path.isDirectory())
        return openAudioUnit(path.getFullPathName());
    if (!path.hasFileExtension("vst3") || !path.exists())
        throw std::runtime_error("No Mac, selecione um instrumento VST3 (.vst3) ou Audio Unit (.component).");
#else
    if (!path.hasFileExtension("vst3") || !path.exists())
        throw std::runtime_error("Selecione um arquivo ou pacote de plugin compatível.");
#endif
    return openVst3(path);
}

juce::var scanVst3(const juce::String& path)
{
    juce::VST3PluginFormat format;
    juce::OwnedArray<juce::PluginDescription> descriptions;
    format.findAllTypesForFile(descriptions, path);
    if (descriptions.isEmpty())
        throw std::runtime_error("O VST3 não informou nenhum plugin.");
    const auto instrument = std::find_if(descriptions.begin(), descriptions.end(),
                                        [](auto* description) { return description->isInstrument; });
    const auto* chosen = instrument != descriptions.end() ? *instrument : descriptions.getFirst();
    auto* result = new juce::DynamicObject();
    result->setProperty("name", chosen->name);
    result->setProperty("vendor", chosen->manufacturerName);
    result->setProperty("instrument", instrument != descriptions.end());
    return juce::var(result);
}

juce::var listAudioUnits()
{
    juce::Array<juce::var> entries;
#if JUCE_MAC
    juce::AudioUnitPluginFormat format;
    for (const auto& identifier : format.searchPathsForPlugins({}, false, true))
    {
        if (!isAudioUnitInstrument(identifier))
            continue;
        auto* entry = new juce::DynamicObject();
        entry->setProperty("name", format.getNameOfPluginFromIdentifier(identifier));
        entry->setProperty("identifier", identifier);
        entries.add(juce::var(entry));
    }
    std::sort(entries.begin(), entries.end(), [](const juce::var& a, const juce::var& b)
    {
        return a["name"].toString().compareNatural(b["name"].toString()) < 0;
    });
#endif
    return entries;
}
}
