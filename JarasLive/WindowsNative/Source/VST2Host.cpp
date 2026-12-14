#include "VST2Host.h"
#include "../../Core/Include/VST2Interface.h"
#include <windows.h>
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cwctype>
#include <map>
#include <mutex>
#include <stdexcept>

namespace catlive::native::vst2 {
using namespace abi;
using vst3::Description;
using vst3::MIDIEvent;
using vst3::State;
using vst3::Transport;

namespace {
struct Library {
    HMODULE handle = nullptr;
    EntryPoint entry = nullptr;
    explicit Library(const std::filesystem::path &path) {
        if (!path.is_absolute() || !std::filesystem::is_regular_file(path))
            throw std::runtime_error("The VST2 module was not found.");
        handle = LoadLibraryExW(path.c_str(), nullptr, LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_DEFAULT_DIRS);
        if (!handle) {
            if (GetLastError() == ERROR_BAD_EXE_FORMAT)
                throw std::runtime_error("This is a 32-bit VST2 plug-in; CatLive loads 64-bit plug-ins only.");
            throw std::runtime_error("Could not load this VST2 module.");
        }
        entry = reinterpret_cast<EntryPoint>(GetProcAddress(handle, "VSTPluginMain"));
        if (!entry) entry = reinterpret_cast<EntryPoint>(GetProcAddress(handle, "main"));
    }
    ~Library() { if (handle) FreeLibrary(handle); }
    Library(const Library &) = delete;
    Library &operator=(const Library &) = delete;
};

std::shared_ptr<Library> loadLibrary(const std::filesystem::path &path) {
    // One module per DLL, shared by every instance and the scanner. Windows
    // reference-counts LoadLibrary too, so a late release cannot unload it early.
    static std::mutex mutex;
    static std::map<std::wstring, std::weak_ptr<Library>> loaded;
    auto key = std::filesystem::weakly_canonical(path).wstring();
    std::transform(key.begin(), key.end(), key.begin(), [](wchar_t c) { return wchar_t(std::towlower(c)); });
    std::lock_guard<std::mutex> lock(mutex);
    if (auto existing = loaded[key].lock()) return existing;
    auto library = std::make_shared<Library>(std::filesystem::weakly_canonical(path));
    loaded[key] = library;
    return library;
}

// A shell DLL (one file, many plug-ins) asks for the wanted ID while it is
// being created; instantiation happens on one thread at a time per call.
thread_local std::int32_t requestedShellID = 0;

std::string formatID(std::int32_t id) {
    char text[16]{};
    std::snprintf(text, sizeof text, "%08X", unsigned(id));
    return std::string(classPrefix) + text;
}
std::int32_t parseID(const std::string &classID) {
    const std::string prefix = classPrefix;
    if (classID.compare(0, prefix.size(), prefix) != 0) return 0;
    return std::int32_t(std::strtoul(classID.c_str() + prefix.size(), nullptr, 16));
}
std::string categoryName(std::intptr_t category, bool synth) {
    if (synth) return "Instrument";
    switch (category) {
    case abi::category::analysis: return "Fx|Analyzer";
    case abi::category::mastering: return "Fx|Mastering";
    case abi::category::spatial: case abi::category::surround: return "Fx|Spatial";
    case abi::category::room: return "Fx|Reverb";
    case abi::category::restoration: return "Fx|Restoration";
    case abi::category::generator: return "Fx|Generator";
    default: return "Fx";
    }
}
std::intptr_t hostCallback(Effect *, std::int32_t, std::int32_t, std::intptr_t, void *, float);
Effect *instantiate(const Library &library) {
    if (!library.entry) throw std::runtime_error("This DLL is not a VST2 plug-in.");
    Effect *effect = library.entry(hostCallback);
    if (!effect || effect->magic != effectMagic) throw std::runtime_error("This DLL did not create a VST2 plug-in.");
    return effect;
}
struct ShellRequest {
    explicit ShellRequest(std::int32_t id) { requestedShellID = id; }
    ~ShellRequest() { requestedShellID = 0; }
};
constexpr char chunkTag[8] = {'C','L','V','2','C','H','N','K'};
constexpr char parameterTag[8] = {'C','L','V','2','P','R','M','S'};
constexpr std::size_t maximumState = 256u * 1024u * 1024u;
constexpr int eventCapacity = 4096;
} // namespace

struct Plugin::Impl {
    std::shared_ptr<Library> library;
    Effect *effect = nullptr;
    double rate = 48000;
    int maximumFrames = 4096, paramCount = 0;
    bool instrument = false, opened = false, resumed = false, wasPlaying = false;
    std::vector<std::vector<float>> storage;
    std::vector<float *> inputs, outputs;
    TimeInfo time{};
    std::vector<unsigned char> eventBlock;
    std::unique_ptr<MidiEvent[]> midi;
    Events *events = nullptr;
    std::unique_ptr<std::atomic<float>[]> pending;
    std::unique_ptr<std::atomic<bool>[]> dirty;
    std::atomic<bool> parametersChanged{false}, edited{false}, ioChanged{false}, inProcess{false};
    std::atomic<unsigned> latencySamples{0}, visibleEditors{0};
    std::atomic<std::uint32_t> tailSamples{0};
    bool renderedSinceEditorIdle = false, editorIdle = false; // audio thread
    std::vector<float> idleLeft, idleRight;
    std::vector<std::uint8_t> restoredChunk;
    bool heldNotes[16][128]{};
    PluginEditor::Impl *editor = nullptr; // UI thread

    std::intptr_t dispatch(std::int32_t opcode, std::int32_t index = 0, std::intptr_t value = 0,
                           void *ptr = nullptr, float opt = 0) const {
        return effect->dispatcher(effect, opcode, index, value, ptr, opt);
    }
    std::uint32_t reportedTail() const {
        // 0 means "not reported" and 1 means "no tail" in VST2.
        const auto samples = dispatch(op::getTailSize);
        return samples <= 1 ? 0u : std::uint32_t(std::min<std::intptr_t>(samples, 0xfffffffe));
    }
    Impl(const Description &description, const State &state, double sampleRate, int maxFrames)
        : rate(sampleRate), maximumFrames(maxFrames) { try {
        if (!std::isfinite(rate) || rate < 8000 || rate > 384000 || maxFrames < 1 || maxFrames > 32768)
            throw std::runtime_error("Invalid VST2 audio format.");
        idleLeft.resize(size_t(maxFrames)); idleRight.resize(size_t(maxFrames));
        library = loadLibrary(description.path);
        {
            ShellRequest shell(parseID(description.classID));
            effect = instantiate(*library);
            effect->hostReserved1 = reinterpret_cast<std::intptr_t>(this);
            dispatch(op::open); opened = true;
        }
        if (dispatch(op::getPlugCategory) == category::shell)
            throw std::runtime_error("This VST2 shell did not create the selected plug-in.");
        instrument = (effect->flags & flags::isSynth) || dispatch(op::getPlugCategory) == category::synth ||
                     description.category.find("Instrument") != std::string::npos;
        if (effect->numInputs < 0 || effect->numInputs > 64 || effect->numOutputs < 1 || effect->numOutputs > 64)
            throw std::runtime_error("This VST2 plug-in has an unsupported audio layout.");
        dispatch(op::setSampleRate, 0, 0, nullptr, float(rate));
        dispatch(op::setBlockSize, 0, maxFrames);
        dispatch(op::setProcessPrecision, 0, 0); // 32-bit float
        for (int c = 0; c < effect->numInputs + effect->numOutputs; ++c) storage.emplace_back(size_t(maxFrames), 0.f);
        for (int c = 0; c < effect->numInputs; ++c) inputs.push_back(storage[size_t(c)].data());
        for (int c = 0; c < effect->numOutputs; ++c) outputs.push_back(storage[size_t(effect->numInputs + c)].data());
        paramCount = std::clamp(effect->numParams, 0, 65536);
        pending = std::make_unique<std::atomic<float>[]>(size_t(std::max(1, paramCount)));
        dirty = std::make_unique<std::atomic<bool>[]>(size_t(std::max(1, paramCount)));
        for (int i = 0; i < paramCount; ++i) { pending[i] = 0; dirty[i] = false; }
        eventBlock.assign(sizeof(Events) + sizeof(Event *) * eventCapacity, 0);
        events = reinterpret_cast<Events *>(eventBlock.data());
        midi = std::make_unique<MidiEvent[]>(eventCapacity);
        for (int i = 0; i < eventCapacity; ++i) events->events[i] = reinterpret_cast<Event *>(&midi[i]);
        restore(state.component);
        dispatch(op::mainsChanged, 0, 1); resumed = true;
        dispatch(op::startProcess);
        latencySamples = unsigned(std::max(0, effect->initialDelay));
        tailSamples = reportedTail();
    } catch (...) { close(); throw; } }
    ~Impl() { close(); }
    void close() {
        if (!effect) return;
        if (resumed) { dispatch(op::stopProcess); dispatch(op::mainsChanged, 0, 0); resumed = false; }
        if (opened) { dispatch(op::close); opened = false; } // the plug-in deletes itself
        effect = nullptr;
    }
    void restore(const std::vector<std::uint8_t> &bytes) {
        if (bytes.empty()) return;
        if (bytes.size() > maximumState || bytes.size() < sizeof chunkTag) throw std::runtime_error("Invalid VST2 state.");
        if (std::memcmp(bytes.data(), chunkTag, sizeof chunkTag) == 0) {
            // Some plug-ins keep reading the buffer after setChunk returns.
            restoredChunk.assign(bytes.begin() + sizeof chunkTag, bytes.end());
            dispatch(op::setChunk, 0, std::intptr_t(restoredChunk.size()), restoredChunk.data());
            return;
        }
        if (std::memcmp(bytes.data(), parameterTag, sizeof parameterTag) != 0 || bytes.size() < 16)
            throw std::runtime_error("Invalid VST2 state.");
        std::int32_t program = 0, count = 0;
        std::memcpy(&program, bytes.data() + 8, 4); std::memcpy(&count, bytes.data() + 12, 4);
        if (count < 0 || bytes.size() < 16 + size_t(count) * 4) throw std::runtime_error("Invalid VST2 state.");
        if (program >= 0 && program < effect->numPrograms) dispatch(op::setProgram, 0, program);
        for (int i = 0; i < std::min(count, paramCount); ++i) {
            float value = 0; std::memcpy(&value, bytes.data() + 16 + size_t(i) * 4, 4);
            if (std::isfinite(value)) effect->setParameter(effect, i, std::clamp(value, 0.f, 1.f));
        }
    }
    State state() const {
        std::vector<std::uint8_t> bytes(std::begin(chunkTag), std::end(chunkTag));
        if (effect->flags & flags::programChunks) {
            void *data = nullptr;
            const auto size = dispatch(op::getChunk, 0, 0, &data);
            if (size > 0 && data && size_t(size) <= maximumState) {
                bytes.insert(bytes.end(), static_cast<const std::uint8_t *>(data), static_cast<const std::uint8_t *>(data) + size);
                return {std::move(bytes), {}, {}};
            }
        }
        bytes.assign(std::begin(parameterTag), std::end(parameterTag));
        const auto append = [&](const void *data, size_t size) {
            bytes.insert(bytes.end(), static_cast<const std::uint8_t *>(data), static_cast<const std::uint8_t *>(data) + size);
        };
        const std::int32_t program = std::int32_t(dispatch(op::getProgram)), count = paramCount;
        append(&program, 4); append(&count, 4);
        for (int i = 0; i < paramCount; ++i) { const float value = effect->getParameter(effect, i); append(&value, 4); }
        return {std::move(bytes), {}, {}};
    }
    void addEvent(int &count, int offset, std::uint8_t status, std::uint8_t data1, std::uint8_t data2) {
        if (count >= eventCapacity) return;
        auto &event = midi[count++];
        event = {};
        event.type = midiEventType; event.byteSize = sizeof(MidiEvent); event.deltaFrames = offset; event.flags = 1;
        event.midiData[0] = char(status); event.midiData[1] = char(data1); event.midiData[2] = char(data2);
    }
    bool render(float *left, float *right, int count, const Transport &transport, const MIDIEvent *messages,
                int messageCount, const float *const *sidechain) {
        if (!effect || !left || !right || count < 0 || count > maximumFrames || messageCount < 0 || (!messages && messageCount))
            return false;
        if (count == 0) return true;
        if (parametersChanged.exchange(false, std::memory_order_acq_rel))
            for (int i = 0; i < paramCount; ++i)
                if (dirty[i].exchange(false, std::memory_order_acq_rel)) effect->setParameter(effect, i, pending[i].load());
        const int inputCount = int(inputs.size());
        for (int c = 0; c < inputCount; ++c) {
            float *destination = inputs[size_t(c)];
            if (inputCount == 1) for (int f = 0; f < count; ++f) destination[f] = .5f * (left[f] + right[f]);
            else if (c < 2) std::copy_n(c ? right : left, count, destination);
            else if (c < 4 && sidechain) std::copy_n(sidechain[c - 2], count, destination); // track 3+4
            else std::fill_n(destination, count, 0.f);
        }
        for (auto *output : outputs) std::fill_n(output, count, 0.f);
        time.samplePos = std::max(0.0, transport.seconds * rate);
        time.sampleRate = rate;
        time.ppqPos = transport.quarterNotes; time.tempo = transport.tempo; time.barStartPos = transport.barStartQuarterNotes;
        time.timeSigNumerator = transport.numerator; time.timeSigDenominator = transport.denominator;
        time.flags = abi::time::ppqValid | abi::time::tempoValid | abi::time::barsValid | abi::time::timeSigValid |
                     (transport.playing ? abi::time::playing : 0) | (transport.playing != wasPlaying ? abi::time::changed : 0);
        wasPlaying = transport.playing;
        int eventCount = 0;
        for (int i = 0; i < messageCount; ++i) {
            const auto &message = messages[i];
            if (message.offset < 0 || message.offset >= count) continue;
            const int kind = message.status & 0xf0, channel = message.status & 15;
            if (kind == 0x90 || kind == 0x80) {
                if (message.data1 > 127) continue;
                heldNotes[channel][message.data1] = kind == 0x90 && message.data2 > 0;
            } else if (kind == 0xb0 && (message.data1 == 120 || message.data1 == 123)) {
                // Not every VST2 instrument honours All Notes Off: release them explicitly.
                for (int pitch = 0; pitch < 128; ++pitch)
                    if (heldNotes[channel][pitch]) {
                        addEvent(eventCount, message.offset, std::uint8_t(0x80 | channel), std::uint8_t(pitch), 0);
                        heldNotes[channel][pitch] = false;
                    }
            }
            addEvent(eventCount, message.offset, message.status, message.data1, message.data2);
        }
        if (eventCount > 0) { events->numEvents = eventCount; dispatch(op::processEvents, 0, 0, events); }
        inProcess.store(true, std::memory_order_relaxed);
        if (effect->processReplacing && ((effect->flags & flags::canReplacing) || !effect->processAccumulating))
            effect->processReplacing(effect, inputs.data(), outputs.data(), count);
        else if (effect->processAccumulating)
            effect->processAccumulating(effect, inputs.data(), outputs.data(), count);
        inProcess.store(false, std::memory_order_relaxed);
        for (int c = 0; c < 2; ++c) {
            float *destination = c ? right : left;
            const float *result = outputs[size_t(std::min(c, int(outputs.size()) - 1))];
            for (int f = 0; f < count; ++f) {
                const float value = std::isfinite(result[f]) ? result[f] : 0.f;
                destination[f] = (instrument ? destination[f] : 0.f) + value;
            }
        }
        return true;
    }
    bool sizeWindow(int width, int height);
};

struct PluginEditor::Impl {
    Plugin::Impl *owner = nullptr;
    std::function<void(int, int)> resizeOwner;
    int w = 0, h = 0;
    bool visible = false, open = false;
    UINT_PTR timer = 0;
    static std::map<UINT_PTR, Impl *> &timers() { static std::map<UINT_PTR, Impl *> value; return value; }
    static void CALLBACK idle(HWND, UINT, UINT_PTR id, DWORD) {
        const auto found = timers().find(id);
        if (found != timers().end() && found->second->owner && found->second->open) found->second->owner->dispatch(op::editIdle);
    }
    void setVisible(bool value) {
        if (visible == value || !owner) return;
        visible = value;
        if (value) owner->visibleEditors.fetch_add(1, std::memory_order_relaxed);
        else owner->visibleEditors.fetch_sub(1, std::memory_order_relaxed);
    }
    ~Impl() {
        setVisible(false);
        if (timer) { KillTimer(nullptr, timer); timers().erase(timer); }
        if (owner) {
            if (open) owner->dispatch(op::editClose);
            if (owner->editor == this) owner->editor = nullptr;
        }
    }
};

bool Plugin::Impl::sizeWindow(int width, int height) {
    if (!editor || width <= 0 || height <= 0) return false;
    editor->w = width; editor->h = height;
    if (editor->resizeOwner) editor->resizeOwner(width, height);
    return true;
}

namespace {
std::intptr_t hostCallback(Effect *effect, std::int32_t opcode, std::int32_t index, std::intptr_t value, void *ptr, float) {
    auto *self = effect ? reinterpret_cast<Plugin::Impl *>(effect->hostReserved1) : nullptr;
    switch (opcode) {
    case host::version: return 2400;
    case host::currentId: return requestedShellID ? requestedShellID : (effect ? effect->uniqueID : 0);
    case host::wantMidi: return 1;
    case host::getTime: return self ? reinterpret_cast<std::intptr_t>(&self->time) : 0;
    case host::automate:
    case host::endEdit:
        if (self) self->edited = true;
        return 0;
    case host::updateDisplay:
        if (self) self->edited = true;
        return 1;
    case host::ioChanged:
        if (self) { self->ioChanged = true; self->edited = true; }
        return 1;
    case host::sizeWindow: return self && self->sizeWindow(index, int(value)) ? 1 : 0;
    case host::getSampleRate: return self ? std::intptr_t(self->rate) : 0;
    case host::getBlockSize: return self ? self->maximumFrames : 0;
    case host::getCurrentProcessLevel: return self && self->inProcess.load(std::memory_order_relaxed) ? 2 : 1;
    case host::getAutomationState: return 1;
    case host::getVendorString: if (ptr) std::strcpy(static_cast<char *>(ptr), "Hook Developer"); return 1;
    case host::getProductString: if (ptr) std::strcpy(static_cast<char *>(ptr), "CatLive"); return 1;
    case host::getVendorVersion: return 1;
    case host::getLanguage: return 1;
    case host::canDo: {
        if (!ptr) return 0;
        static const char *const supported[] = {"sendVstEvents", "sendVstMidiEvent", "sendVstTimeInfo",
            "receiveVstEvents", "receiveVstMidiEvent", "sizeWindow", "startStopProcess", "shellCategory"};
        for (const auto *name : supported) if (std::strcmp(static_cast<const char *>(ptr), name) == 0) return 1;
        return 0;
    }
    default: return 0;
    }
}
} // namespace

bool isModule(const std::filesystem::path &path) {
    auto extension = path.extension().wstring();
    std::transform(extension.begin(), extension.end(), extension.begin(), [](wchar_t c) { return wchar_t(std::towlower(c)); });
    return extension == L".dll";
}
std::shared_ptr<void> retainModule(const std::filesystem::path &path) { return loadLibrary(path); }

std::vector<Description> scan(const std::filesystem::path &path) {
    auto library = loadLibrary(path);
    if (!library->entry) return {}; // a support DLL next to the plug-ins
    Effect *effect = instantiate(*library);
    struct Closer { Effect *effect; ~Closer() { effect->dispatcher(effect, op::close, 0, 0, nullptr, 0); } };
    effect->dispatcher(effect, op::open, 0, 0, nullptr, 0);
    Closer closer{effect};
    const auto text = [&](std::int32_t opcode) {
        char value[256]{};
        effect->dispatcher(effect, opcode, 0, 0, value, 0);
        value[255] = 0;
        return std::string(value);
    };
    const auto vendor = text(op::getVendorString);
    const auto kind = effect->dispatcher(effect, op::getPlugCategory, 0, 0, nullptr, 0);
    std::vector<Description> result;
    if (kind == category::shell) {
        for (int guard = 0; guard < 65536; ++guard) {
            char name[256]{};
            const auto id = std::int32_t(effect->dispatcher(effect, op::shellGetNextPlugin, 0, 0, name, 0));
            if (id == 0) break;
            name[255] = 0;
            Description description;
            description.path = path; description.classID = formatID(id);
            description.name = std::string(name[0] ? name : "VST2 Plug-in") + " (VST2)";
            description.vendor = vendor; description.category = categoryName(0, false);
            result.push_back(std::move(description));
        }
        return result;
    }
    Description description;
    description.path = path; description.classID = formatID(effect->uniqueID);
    auto name = text(op::getEffectName);
    if (name.empty()) name = text(op::getProductString);
    if (name.empty()) { const auto stem = path.stem().u8string(); name.assign(stem.begin(), stem.end()); }
    description.name = name + " (VST2)";
    description.vendor = vendor;
    description.category = categoryName(kind, (effect->flags & flags::isSynth) || kind == category::synth);
    result.push_back(std::move(description));
    return result;
}

Plugin::Plugin(const Description &description, const State &state, double rate, int maximumFrames)
    : impl(std::make_unique<Impl>(description, state, rate, maximumFrames)) {}
Plugin::~Plugin() = default;
bool Plugin::process(float *left, float *right, int frames, const Transport &transport, const MIDIEvent *events,
                     int eventCount, const float *const *sidechain) noexcept {
    impl->renderedSinceEditorIdle = true; impl->editorIdle = false;
    try { return impl->render(left, right, frames, transport, events, eventCount, sidechain); } catch (...) { return false; }
}
bool Plugin::processEditorSilence(int frames, const Transport &transport) noexcept {
    const bool rendered = impl->renderedSinceEditorIdle; impl->renderedSinceEditorIdle = false;
    if (rendered || !impl->visibleEditors.load(std::memory_order_relaxed) || frames < 1 || frames > impl->maximumFrames) return false;
    std::fill_n(impl->idleLeft.data(), frames, 0.f); std::fill_n(impl->idleRight.data(), frames, 0.f);
    MIDIEvent stopNotes[16];
    for (int channel = 0; channel < 16; ++channel) stopNotes[channel] = {0, std::uint8_t(0xb0 | channel), 123, 0};
    const int count = impl->editorIdle ? 0 : 16; impl->editorIdle = true;
    try { return impl->render(impl->idleLeft.data(), impl->idleRight.data(), frames, transport, stopNotes, count, nullptr); }
    catch (...) { return false; }
}
State Plugin::state() const { return impl->state(); }
std::map<int, std::uint32_t> Plugin::parameterIDs() const {
    std::map<int, std::uint32_t> result;
    for (int i = 0; i < impl->paramCount; ++i) result.emplace(i, std::uint32_t(i));
    return result;
}
bool Plugin::automate(std::uint32_t parameter, double value) noexcept {
    if (parameter >= std::uint32_t(impl->paramCount) || !std::isfinite(value)) return false;
    impl->pending[parameter].store(float(std::clamp(value, 0., 1.)));
    impl->dirty[parameter].store(true, std::memory_order_release);
    impl->parametersChanged.store(true, std::memory_order_release);
    return true;
}
bool Plugin::consumeEdited() noexcept {
    const bool edited = impl->edited.exchange(false);
    if (impl->ioChanged.exchange(false)) impl->latencySamples = unsigned(std::max(0, impl->effect->initialDelay));
    if (edited) impl->tailSamples = impl->reportedTail();
    return edited;
}
unsigned Plugin::latency() const noexcept { return impl->latencySamples.load(); }
std::uint32_t Plugin::tail() const noexcept { return impl->tailSamples.load(); }
bool Plugin::isInstrument() const noexcept { return impl->instrument; }

std::unique_ptr<PluginEditor> Plugin::openEditor(void *parent, std::function<void(int, int)> resize) {
    if (!(impl->effect->flags & flags::hasEditor) || !parent) throw std::runtime_error("This VST2 does not provide a native editor.");
    if (impl->editor) throw std::runtime_error("This VST2 editor is already open.");
    auto editor = std::make_unique<PluginEditor::Impl>();
    editor->owner = impl.get(); editor->resizeOwner = std::move(resize);
    const auto bounds = [&] {
        Rect *rect = nullptr;
        impl->dispatch(op::editGetRect, 0, 0, &rect);
        if (rect && rect->right > rect->left && rect->bottom > rect->top) {
            editor->w = rect->right - rect->left; editor->h = rect->bottom - rect->top; return true;
        }
        return false;
    };
    if (!bounds()) { editor->w = 740; editor->h = 560; }
    editor->resizeOwner(editor->w, editor->h);
    impl->editor = editor.get();
    // Many plug-ins return 0 here even when the editor opened.
    impl->dispatch(op::editOpen, 0, 0, parent);
    editor->open = true;
    if (bounds()) editor->resizeOwner(editor->w, editor->h);
    editor->timer = SetTimer(nullptr, 0, 30, &PluginEditor::Impl::idle);
    if (editor->timer) PluginEditor::Impl::timers()[editor->timer] = editor.get();
    editor->setVisible(true);
    return std::make_unique<PluginEditor>(std::move(editor));
}
PluginEditor::PluginEditor(std::unique_ptr<Impl> value) : impl(std::move(value)) {}
PluginEditor::~PluginEditor() = default;
int PluginEditor::width() const noexcept { return impl->w; }
int PluginEditor::height() const noexcept { return impl->h; }
// VST2 has no host-driven resize; the plug-in keeps its own size.
void PluginEditor::resize(int, int) {}
void PluginEditor::setVisible(bool value) { impl->setVisible(value); }
} // namespace catlive::native::vst2
