#pragma once
// CatLive's own declaration of the binary interface that VST 2.x plug-in
// DLLs export. Written from the publicly documented ABI (structure layout,
// opcode numbers and flags); it contains no code from the Steinberg SDK.
// Only the parts CatLive uses are declared.
#include <cstdint>

namespace catlive::native::vst2::abi {

struct Effect;
using HostCallback = std::intptr_t (*)(Effect *, std::int32_t opcode, std::int32_t index,
                                       std::intptr_t value, void *ptr, float opt);
using Dispatcher = std::intptr_t (*)(Effect *, std::int32_t opcode, std::int32_t index,
                                     std::intptr_t value, void *ptr, float opt);
using ProcessFloat = void (*)(Effect *, float **inputs, float **outputs, std::int32_t frames);
using ProcessDouble = void (*)(Effect *, double **inputs, double **outputs, std::int32_t frames);
using SetParameter = void (*)(Effect *, std::int32_t index, float value);
using GetParameter = float (*)(Effect *, std::int32_t index);
using EntryPoint = Effect *(*)(HostCallback);

constexpr std::int32_t effectMagic = 0x56737450; // 'VstP'

struct Effect {
    std::int32_t magic;
    Dispatcher dispatcher;
    ProcessFloat processAccumulating; // legacy, adds into the outputs
    SetParameter setParameter;
    GetParameter getParameter;
    std::int32_t numPrograms;
    std::int32_t numParams;
    std::int32_t numInputs;
    std::int32_t numOutputs;
    std::int32_t flags;
    std::intptr_t hostReserved1; // CatLive stores its plug-in owner here
    std::intptr_t hostReserved2;
    std::int32_t initialDelay;   // latency in samples
    std::int32_t realQualities;
    std::int32_t offQualities;
    float ioRatio;
    void *object;
    void *user;
    std::int32_t uniqueID;
    std::int32_t version;
    ProcessFloat processReplacing;
    ProcessDouble processDoubleReplacing;
    char future[56];
};

namespace flags {
constexpr std::int32_t hasEditor = 1 << 0;
constexpr std::int32_t canReplacing = 1 << 4;
constexpr std::int32_t programChunks = 1 << 5;
constexpr std::int32_t isSynth = 1 << 8;
}

namespace op { // host -> plug-in
constexpr std::int32_t open = 0, close = 1, setProgram = 2, getProgram = 3,
    getParamName = 8, setSampleRate = 10, setBlockSize = 11, mainsChanged = 12,
    editGetRect = 13, editOpen = 14, editClose = 15, editIdle = 19,
    getChunk = 23, setChunk = 24, processEvents = 25, canBeAutomated = 26,
    getPlugCategory = 35, getEffectName = 45, getVendorString = 47, getProductString = 48,
    canDo = 51, getTailSize = 52, getVstVersion = 58, shellGetNextPlugin = 70,
    startProcess = 71, stopProcess = 72, setProcessPrecision = 77;
}

namespace host { // plug-in -> host
constexpr std::int32_t automate = 0, version = 1, currentId = 2, idle = 3,
    wantMidi = 6, getTime = 7, processEvents = 8, ioChanged = 13, sizeWindow = 15,
    getSampleRate = 16, getBlockSize = 17, getCurrentProcessLevel = 23,
    getAutomationState = 24, getVendorString = 32, getProductString = 33,
    getVendorVersion = 34, canDo = 37, getLanguage = 38, updateDisplay = 42,
    beginEdit = 43, endEdit = 44;
}

namespace category {
constexpr std::int32_t effect = 1, synth = 2, analysis = 3, mastering = 4, spatial = 5,
    room = 6, surround = 7, restoration = 8, offline = 9, shell = 10, generator = 11;
}

struct Rect { std::int16_t top, left, bottom, right; };

struct Event {
    std::int32_t type, byteSize, deltaFrames, flags;
    char data[16];
};
constexpr std::int32_t midiEventType = 1;
struct MidiEvent {
    std::int32_t type;        // midiEventType
    std::int32_t byteSize;    // sizeof(MidiEvent)
    std::int32_t deltaFrames;
    std::int32_t flags;
    std::int32_t noteLength, noteOffset;
    char midiData[4];
    char detune, noteOffVelocity, reserved1, reserved2;
};
static_assert(sizeof(MidiEvent) == 32);

// Variable-length: events[] holds numEvents pointers.
struct Events {
    std::int32_t numEvents;
    std::intptr_t reserved;
    Event *events[2];
};

struct TimeInfo {
    double samplePos, sampleRate, nanoSeconds, ppqPos, tempo, barStartPos, cycleStartPos, cycleEndPos;
    std::int32_t timeSigNumerator, timeSigDenominator, smpteOffset, smpteFrameRate, samplesToNextClock, flags;
};
namespace time {
constexpr std::int32_t changed = 1, playing = 1 << 1, ppqValid = 1 << 9, tempoValid = 1 << 10,
    barsValid = 1 << 11, timeSigValid = 1 << 13;
}

#if defined(_WIN64)
static_assert(sizeof(Effect) == 192, "VST2 effect layout");
#endif
}
