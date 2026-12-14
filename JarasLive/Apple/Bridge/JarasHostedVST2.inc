// VST 2.x bundles (.vst) in the same insert buffer as VST3 and Audio Units.
// The binary interface is CatLive's own declaration (Core/Include/VST2Interface.h).
namespace vst2abi = catlive::native::vst2::abi;
NSString *const vst2ClassPrefix = @"VST2:";

struct VST2Bundle { CFBundleRef bundle = nullptr; vst2abi::EntryPoint entry = nullptr; };

static bool vst2BundleRunsHere(CFBundleRef bundle) {
    CFArrayRef architectures = CFBundleCopyExecutableArchitectures(bundle);
    if (!architectures) return false;
#if defined(__arm64__)
    const int wanted = kCFBundleExecutableArchitectureARM64;
#else
    const int wanted = kCFBundleExecutableArchitectureX86_64;
#endif
    bool found = false;
    for (CFIndex index = 0; index < CFArrayGetCount(architectures); ++index) {
        int value = 0;
        CFNumberGetValue((CFNumberRef)CFArrayGetValueAtIndex(architectures, index), kCFNumberIntType, &value);
        found |= value == wanted;
    }
    CFRelease(architectures);
    return found;
}

// Bundles stay loaded for the rest of the process: Cocoa editors, timers and
// notifications created by a plug-in can outlive its last instance.
static VST2Bundle loadVST2Bundle(NSString *path) {
    static std::mutex mutex;
    static std::map<std::string, VST2Bundle> loaded;
    NSString *canonical = path.stringByStandardizingPath.stringByResolvingSymlinksInPath;
    const std::string key = canonical.UTF8String ?: "";
    std::lock_guard<std::mutex> lock(mutex);
    if (auto found = loaded.find(key); found != loaded.end()) return found->second;
    CFBundleRef bundle = CFBundleCreate(kCFAllocatorDefault, (__bridge CFURLRef)[NSURL fileURLWithPath:canonical]);
    if (!bundle) throw std::runtime_error("The VST2 plug-in was not found.");
    if (!vst2BundleRunsHere(bundle)) {
        CFRelease(bundle);
        throw std::runtime_error("This VST2 plug-in was not built for this Mac's processor.");
    }
    if (!CFBundleLoadExecutable(bundle)) {
        CFRelease(bundle);
        throw std::runtime_error("Could not load this VST2 plug-in.");
    }
    auto entry = (vst2abi::EntryPoint)CFBundleGetFunctionPointerForName(bundle, CFSTR("VSTPluginMain"));
    if (!entry) entry = (vst2abi::EntryPoint)CFBundleGetFunctionPointerForName(bundle, CFSTR("main_macho"));
    const VST2Bundle value{bundle, entry};
    loaded[key] = value;
    return value;
}

static NSString *vst2FormatID(int32_t id) { return [NSString stringWithFormat:@"%@%08X", vst2ClassPrefix, unsigned(id)]; }
static int32_t vst2ParseID(NSString *classID) {
    if (![classID hasPrefix:vst2ClassPrefix]) return 0;
    return int32_t(strtoul([classID substringFromIndex:vst2ClassPrefix.length].UTF8String, nullptr, 16));
}
static NSString *vst2CategoryName(std::intptr_t category, bool synth) {
    if (synth) return @"Instrument";
    switch (category) {
    case vst2abi::category::analysis: return @"Fx|Analyzer";
    case vst2abi::category::mastering: return @"Fx|Mastering";
    case vst2abi::category::spatial: case vst2abi::category::surround: return @"Fx|Spatial";
    case vst2abi::category::room: return @"Fx|Reverb";
    case vst2abi::category::restoration: return @"Fx|Restoration";
    case vst2abi::category::generator: return @"Fx|Generator";
    default: return @"Fx";
    }
}

// Project paths belong to the machine that saved them, possibly Windows
// (a .dll). VST2 unique IDs are the same on both systems, so resolve the
// plug-in locally through the catalog first, then by bundle name.
static NSString *resolveVST2Path(NSString *path, NSString *classID) {
    auto files = NSFileManager.defaultManager;
    if ([files fileExistsAtPath:path]) return path;
    auto defaults = NSUserDefaults.standardUserDefaults;
    NSData *catalogData = [defaults dataForKey:@"jaras.plugins.catalog"];
    id catalog = catalogData ? [NSJSONSerialization JSONObjectWithData:catalogData options:0 error:nil] : nil;
    if ([catalog isKindOfClass:NSArray.class]) for (id entry in catalog) {
        if (![entry isKindOfClass:NSDictionary.class]) continue;
        NSString *candidate = entry[@"path"], *identifier = entry[@"classID"];
        if ([identifier isKindOfClass:NSString.class] && [candidate isKindOfClass:NSString.class] &&
            [identifier caseInsensitiveCompare:classID] == NSOrderedSame && [files fileExistsAtPath:candidate]) return candidate;
    }
    NSString *name = [[[path stringByReplacingOccurrencesOfString:@"\\" withString:@"/"] lastPathComponent]
                      stringByDeletingPathExtension];
    NSMutableArray<NSString *> *roots = [NSMutableArray arrayWithArray:[defaults stringArrayForKey:@"jaras.plugins.paths"] ?: @[]];
    [roots addObjectsFromArray:@[@"/Library/Audio/Plug-Ins/VST", [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Audio/Plug-Ins/VST"]]];
    for (NSString *root in roots) {
        NSString *candidate = [[root.stringByExpandingTildeInPath stringByAppendingPathComponent:name] stringByAppendingPathExtension:@"vst"];
        if ([files fileExistsAtPath:candidate]) return candidate;
    }
    return path;
}

class HostedVST2;
// A shell bundle (one file, many plug-ins) asks for the wanted ID while it is created.
thread_local int32_t vst2RequestedShellID = 0;
static std::intptr_t vst2HostCallback(vst2abi::Effect *, int32_t, int32_t, std::intptr_t, void *, float);

static vst2abi::Effect *instantiateVST2(const VST2Bundle &bundle) {
    if (!bundle.entry) throw std::runtime_error("This bundle is not a VST2 plug-in.");
    vst2abi::Effect *effect = bundle.entry(vst2HostCallback);
    if (!effect || effect->magic != vst2abi::effectMagic) throw std::runtime_error("This bundle did not create a VST2 plug-in.");
    return effect;
}

class HostedVST2 {
public:
    vst2abi::Effect *effect = nullptr;
    const double rate;
    const bool instrument, offline;
    static constexpr unsigned capacity = 4096;
    static constexpr int eventCapacity = 4096;
    int paramCount = 0;
    std::atomic<bool> edited{false}, inProcess{false}, ioChanged{false}, parametersChanged{false};
    std::atomic<unsigned> latencySamples{0};
    std::atomic<uint32_t> tailSamples{0};
    vst2abi::TimeInfo time{};
    std::function<void(int, int)> resizeEditor; // main thread

    HostedVST2(NSString *path, NSString *classID, double sampleRate, bool isInstrument, bool isOffline, NSString *state)
        : rate(sampleRate), instrument(isInstrument), offline(isOffline) { try {
        const auto bundle = loadVST2Bundle(resolveVST2Path(path, classID));
        {
            struct ShellRequest {
                explicit ShellRequest(int32_t id) { vst2RequestedShellID = id; }
                ~ShellRequest() { vst2RequestedShellID = 0; }
            } shell(vst2ParseID(classID));
            effect = instantiateVST2(bundle);
            effect->hostReserved1 = reinterpret_cast<std::intptr_t>(this);
            dispatch(vst2abi::op::open); opened = true;
        }
        if (dispatch(vst2abi::op::getPlugCategory) == vst2abi::category::shell)
            throw std::runtime_error("This VST2 shell did not create the selected plug-in.");
        if (effect->numInputs < 0 || effect->numInputs > 64 || effect->numOutputs < 1 || effect->numOutputs > 64)
            throw std::runtime_error("This VST2 plug-in has an unsupported audio layout.");
        dispatch(vst2abi::op::setSampleRate, 0, 0, nullptr, float(rate));
        dispatch(vst2abi::op::setBlockSize, 0, capacity);
        dispatch(vst2abi::op::setProcessPrecision, 0, 0); // 32-bit float
        for (int c = 0; c < effect->numInputs + effect->numOutputs; ++c) storage.emplace_back(capacity, 0.f);
        for (int c = 0; c < effect->numInputs; ++c) inputs.push_back(storage[size_t(c)].data());
        for (int c = 0; c < effect->numOutputs; ++c) outputs.push_back(storage[size_t(effect->numInputs + c)].data());
        paramCount = std::clamp(effect->numParams, 0, 65536);
        pending = std::make_unique<std::atomic<float>[]>(size_t(std::max(1, paramCount)));
        dirty = std::make_unique<std::atomic<bool>[]>(size_t(std::max(1, paramCount)));
        for (int i = 0; i < paramCount; ++i) { pending[i] = 0; dirty[i] = false; }
        eventBlock.assign(sizeof(vst2abi::Events) + sizeof(vst2abi::Event *) * eventCapacity, 0);
        events = reinterpret_cast<vst2abi::Events *>(eventBlock.data());
        midi = std::make_unique<vst2abi::MidiEvent[]>(eventCapacity);
        for (int i = 0; i < eventCapacity; ++i) events->events[i] = reinterpret_cast<vst2abi::Event *>(&midi[i]);
        restore(state);
        dispatch(vst2abi::op::mainsChanged, 0, 1); resumed = true;
        dispatch(vst2abi::op::startProcess);
        latencySamples = unsigned(std::max(0, effect->initialDelay));
        tailSamples = reportedTail();
    } catch (...) { close(); throw; } }
    ~HostedVST2() { close(); }
    HostedVST2(const HostedVST2 &) = delete;
    HostedVST2 &operator=(const HostedVST2 &) = delete;

    std::intptr_t dispatch(int32_t opcode, int32_t index = 0, std::intptr_t value = 0, void *ptr = nullptr, float opt = 0) const {
        return effect->dispatcher(effect, opcode, index, value, ptr, opt);
    }
    // Audio thread: collected for the next process() call of this block.
    void send(unsigned offset, const MIDI &message) {
        const int kind = message.status & 0xf0, channel = message.status & 15;
        if (kind == 0x90 || kind == 0x80) {
            if (message.data1 > 127) return;
            held[channel][message.data1] = kind == 0x90 && message.data2 > 0;
        } else if (kind == 0xb0 && (message.data1 == 120 || message.data1 == 123)) {
            // Not every VST2 instrument honours All Notes Off: release them explicitly.
            for (int pitch = 0; pitch < 128; ++pitch)
                if (held[channel][pitch]) { add(offset, uint8(0x80 | channel), uint8(pitch), 0); held[channel][pitch] = false; }
        }
        add(offset, message.status, message.data1, message.data2);
    }
    void process(AudioBufferList *buffer, unsigned count, const jaras::PluginTransport &position, bool replaceInput = false,
                 const float *const *sidechain = nullptr) {
        if (!effect || !count || count > capacity) { eventCount = 0; return; }
        if (parametersChanged.exchange(false, std::memory_order_acq_rel))
            for (int i = 0; i < paramCount; ++i)
                if (dirty[i].exchange(false, std::memory_order_acq_rel)) effect->setParameter(effect, i, pending[i].load());
        const auto channel = [&](unsigned index) -> const float * {
            return !replaceInput && index < buffer->mNumberBuffers ? static_cast<const float *>(buffer->mBuffers[index].mData) : nullptr;
        };
        const int inputCount = int(inputs.size());
        for (int c = 0; c < inputCount; ++c) {
            float *destination = inputs[size_t(c)];
            const float *left = channel(0), *right = channel(1) ?: left;
            if (inputCount == 1) {
                if (left) for (unsigned f = 0; f < count; ++f) destination[f] = .5f * (left[f] + right[f]);
                else std::fill_n(destination, count, 0.f);
            } else if (c < 2) {
                const float *source = c ? right : left;
                if (source) std::copy_n(source, count, destination); else std::fill_n(destination, count, 0.f);
            } else if (c < 4 && sidechain) std::copy_n(sidechain[c - 2], count, destination); // track 3+4
            else std::fill_n(destination, count, 0.f);
        }
        for (auto *output : outputs) std::fill_n(output, count, 0.f);
        time.samplePos = std::max(0.0, position.seconds * rate);
        time.sampleRate = rate;
        time.ppqPos = position.quarterNotes; time.tempo = position.tempo; time.barStartPos = position.barStartQuarterNotes;
        time.timeSigNumerator = position.numerator; time.timeSigDenominator = position.denominator;
        time.flags = vst2abi::time::ppqValid | vst2abi::time::tempoValid | vst2abi::time::barsValid | vst2abi::time::timeSigValid |
                     (position.playing ? vst2abi::time::playing : 0) | (position.playing != wasPlaying ? vst2abi::time::changed : 0);
        wasPlaying = position.playing;
        if (eventCount > 0) {
            for (int i = 0; i < eventCount; ++i) midi[i].deltaFrames = std::min(midi[i].deltaFrames, int32_t(count - 1));
            events->numEvents = eventCount;
            dispatch(vst2abi::op::processEvents, 0, 0, events);
            eventCount = 0;
        }
        inProcess.store(true, std::memory_order_relaxed);
        if (effect->processReplacing && ((effect->flags & vst2abi::flags::canReplacing) || !effect->processAccumulating))
            effect->processReplacing(effect, inputs.data(), outputs.data(), int32_t(count));
        else if (effect->processAccumulating)
            effect->processAccumulating(effect, inputs.data(), outputs.data(), int32_t(count));
        inProcess.store(false, std::memory_order_relaxed);
        for (unsigned c = 0; c < buffer->mNumberBuffers && c < 2; ++c) {
            auto destination = static_cast<float *>(buffer->mBuffers[c].mData);
            if (!destination) continue;
            const float *result = outputs[std::min<size_t>(c, outputs.size() - 1)];
            for (unsigned f = 0; f < count; ++f) {
                const float value = std::isfinite(result[f]) ? result[f] : 0.f;
                destination[f] = (instrument ? destination[f] : 0.f) + value;
            }
        }
    }
    NSDictionary *state() const {
        NSMutableData *bytes = [NSMutableData data];
        if (effect->flags & vst2abi::flags::programChunks) {
            void *data = nullptr;
            const auto size = dispatch(vst2abi::op::getChunk, 0, 0, &data);
            if (size > 0 && data && size_t(size) <= maximumState) {
                [bytes appendBytes:chunkTag length:sizeof chunkTag];
                [bytes appendBytes:data length:size_t(size)];
                return @{@"componentState": [bytes base64EncodedStringWithOptions:0]};
            }
        }
        [bytes appendBytes:parameterTag length:sizeof parameterTag];
        const int32_t program = int32_t(dispatch(vst2abi::op::getProgram)), count = paramCount;
        [bytes appendBytes:&program length:4]; [bytes appendBytes:&count length:4];
        for (int i = 0; i < paramCount; ++i) { const float value = effect->getParameter(effect, i); [bytes appendBytes:&value length:4]; }
        return @{@"componentState": [bytes base64EncodedStringWithOptions:0]};
    }
    NSString *parameterName(int index) const {
        char name[256]{};
        dispatch(vst2abi::op::getParamName, index, 0, name);
        name[255] = 0;
        NSString *value = [NSString stringWithUTF8String:name] ?: [NSString stringWithCString:name encoding:NSISOLatin1StringEncoding];
        return value.length ? value : [NSString stringWithFormat:@"Parameter %d", index + 1];
    }
    double parameterValue(int index) const { return index >= 0 && index < paramCount ? effect->getParameter(effect, index) : 0; }
    void setParameter(int index, double value) {
        if (index < 0 || index >= paramCount || !std::isfinite(value)) return;
        pending[index].store(float(std::clamp(value, 0., 1.)));
        dirty[index].store(true, std::memory_order_release);
        parametersChanged.store(true, std::memory_order_release);
    }
    bool hasEditor() const { return effect->flags & vst2abi::flags::hasEditor; }
    bool editorSize(NSSize &size) const {
        vst2abi::Rect *rect = nullptr;
        dispatch(vst2abi::op::editGetRect, 0, 0, &rect);
        if (!rect || rect->right <= rect->left || rect->bottom <= rect->top) return false;
        size = NSMakeSize(rect->right - rect->left, rect->bottom - rect->top);
        return true;
    }
    bool consumeEdited() {
        const bool changed = edited.exchange(false);
        if (ioChanged.exchange(false)) latencySamples = unsigned(std::max(0, effect->initialDelay));
        if (changed) tailSamples = reportedTail();
        return changed;
    }
    double latencySeconds() const { return latencySamples.load() / rate; }
    double tailSeconds() const { return tailSamples.load() / rate; }
    bool sizeWindow(int width, int height) {
        if (!resizeEditor || width <= 0 || height <= 0) return false;
        resizeEditor(width, height);
        return true;
    }
    static NSArray<NSDictionary *> *scan(NSString *path) {
        const auto bundle = loadVST2Bundle(path);
        if (!bundle.entry) return @[];
        vst2abi::Effect *effect = instantiateVST2(bundle);
        effect->dispatcher(effect, vst2abi::op::open, 0, 0, nullptr, 0);
        struct Closer { vst2abi::Effect *effect; ~Closer() { effect->dispatcher(effect, vst2abi::op::close, 0, 0, nullptr, 0); } } closer{effect};
        const auto text = [&](int32_t opcode) -> NSString * {
            char value[256]{};
            effect->dispatcher(effect, opcode, 0, 0, value, 0);
            value[255] = 0;
            return [NSString stringWithUTF8String:value] ?: [NSString stringWithCString:value encoding:NSISOLatin1StringEncoding] ?: @"";
        };
        NSString *vendor = text(vst2abi::op::getVendorString);
        const auto kind = effect->dispatcher(effect, vst2abi::op::getPlugCategory, 0, 0, nullptr, 0);
        NSMutableArray *result = [NSMutableArray array];
        if (kind == vst2abi::category::shell) {
            for (int guard = 0; guard < 65536; ++guard) {
                char name[256]{};
                const auto id = int32_t(effect->dispatcher(effect, vst2abi::op::shellGetNextPlugin, 0, 0, name, 0));
                if (id == 0) break;
                name[255] = 0;
                NSString *title = [NSString stringWithUTF8String:name] ?: @"VST2 Plug-in";
                [result addObject:@{@"classID": vst2FormatID(id), @"name": [title stringByAppendingString:@" (VST2)"],
                                    @"path": path, @"vendor": vendor, @"category": vst2CategoryName(0, false)}];
            }
            return result;
        }
        NSString *name = text(vst2abi::op::getEffectName);
        if (!name.length) name = text(vst2abi::op::getProductString);
        if (!name.length) name = path.lastPathComponent.stringByDeletingPathExtension;
        const bool synth = (effect->flags & vst2abi::flags::isSynth) || kind == vst2abi::category::synth;
        [result addObject:@{@"classID": vst2FormatID(effect->uniqueID), @"name": [name stringByAppendingString:@" (VST2)"],
                            @"path": path, @"vendor": vendor, @"category": vst2CategoryName(kind, synth)}];
        return result;
    }

private:
    static constexpr char chunkTag[8] = {'C','L','V','2','C','H','N','K'};
    static constexpr char parameterTag[8] = {'C','L','V','2','P','R','M','S'};
    static constexpr size_t maximumState = 256u * 1024u * 1024u;
    bool opened = false, resumed = false, wasPlaying = false;
    std::vector<std::vector<float>> storage;
    std::vector<float *> inputs, outputs;
    std::vector<unsigned char> eventBlock;
    std::unique_ptr<vst2abi::MidiEvent[]> midi;
    vst2abi::Events *events = nullptr;
    int eventCount = 0;
    bool held[16][128]{};
    std::unique_ptr<std::atomic<float>[]> pending;
    std::unique_ptr<std::atomic<bool>[]> dirty;
    std::vector<uint8_t> restoredChunk;

    uint32_t reportedTail() const {
        // 0 means "not reported" and 1 means "no tail" in VST2.
        const auto samples = dispatch(vst2abi::op::getTailSize);
        return samples <= 1 ? 0u : uint32_t(std::min<std::intptr_t>(samples, 0xfffffffe));
    }
    void add(unsigned offset, uint8 status, uint8 data1, uint8 data2) {
        if (eventCount >= eventCapacity) return;
        auto &event = midi[eventCount++];
        event = {};
        event.type = vst2abi::midiEventType; event.byteSize = sizeof(vst2abi::MidiEvent);
        event.deltaFrames = int32_t(std::min(offset, capacity - 1)); event.flags = 1;
        event.midiData[0] = char(status); event.midiData[1] = char(data1); event.midiData[2] = char(data2);
    }
    void restore(NSString *encoded) {
        NSData *data = encoded.length ? [[NSData alloc] initWithBase64EncodedString:encoded options:0] : nil;
        if (!data.length) return;
        const auto *bytes = static_cast<const uint8_t *>(data.bytes);
        const size_t size = data.length;
        if (size > maximumState || size < sizeof chunkTag) throw std::runtime_error("Invalid VST2 state.");
        if (memcmp(bytes, chunkTag, sizeof chunkTag) == 0) {
            // Some plug-ins keep reading the buffer after setChunk returns.
            restoredChunk.assign(bytes + sizeof chunkTag, bytes + size);
            dispatch(vst2abi::op::setChunk, 0, std::intptr_t(restoredChunk.size()), restoredChunk.data());
            return;
        }
        if (memcmp(bytes, parameterTag, sizeof parameterTag) != 0 || size < 16) throw std::runtime_error("Invalid VST2 state.");
        int32_t program = 0, count = 0;
        memcpy(&program, bytes + 8, 4); memcpy(&count, bytes + 12, 4);
        if (count < 0 || size < 16 + size_t(count) * 4) throw std::runtime_error("Invalid VST2 state.");
        if (program >= 0 && program < effect->numPrograms) dispatch(vst2abi::op::setProgram, 0, program);
        for (int i = 0; i < std::min(count, paramCount); ++i) {
            float value = 0; memcpy(&value, bytes + 16 + size_t(i) * 4, 4);
            if (std::isfinite(value)) effect->setParameter(effect, i, std::clamp(value, 0.f, 1.f));
        }
    }
    void close() {
        if (!effect) return;
        if (resumed) { dispatch(vst2abi::op::stopProcess); dispatch(vst2abi::op::mainsChanged, 0, 0); resumed = false; }
        if (opened) { dispatch(vst2abi::op::close); opened = false; } // the plug-in deletes itself
        effect = nullptr;
    }
};

static std::intptr_t vst2HostCallback(vst2abi::Effect *effect, int32_t opcode, int32_t index, std::intptr_t value, void *ptr, float) {
    auto *self = effect ? reinterpret_cast<HostedVST2 *>(effect->hostReserved1) : nullptr;
    namespace host = vst2abi::host;
    switch (opcode) {
    case host::version: return 2400;
    case host::currentId: return vst2RequestedShellID ? vst2RequestedShellID : (effect ? effect->uniqueID : 0);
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
    case host::sizeWindow:
        if (!self || !NSThread.isMainThread) return 0;
        return self->sizeWindow(index, int(value)) ? 1 : 0;
    case host::getSampleRate: return self ? std::intptr_t(self->rate) : 0;
    case host::getBlockSize: return HostedVST2::capacity;
    case host::getCurrentProcessLevel:
        if (self && self->offline) return 4;
        return self && self->inProcess.load(std::memory_order_relaxed) ? 2 : 1;
    case host::getAutomationState: return 1;
    case host::getVendorString: if (ptr) strcpy(static_cast<char *>(ptr), "Hook Developer"); return 1;
    case host::getProductString: if (ptr) strcpy(static_cast<char *>(ptr), "CatLive"); return 1;
    case host::getVendorVersion: return 1;
    case host::getLanguage: return 1;
    case host::canDo: {
        if (!ptr) return 0;
        static const char *const supported[] = {"sendVstEvents", "sendVstMidiEvent", "sendVstTimeInfo",
            "receiveVstEvents", "receiveVstMidiEvent", "sizeWindow", "startStopProcess", "shellCategory"};
        for (const auto *name : supported) if (strcmp(static_cast<const char *>(ptr), name) == 0) return 1;
        return 0;
    }
    default: return 0;
    }
}
