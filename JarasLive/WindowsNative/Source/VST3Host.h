#pragma once
#include <cstdint>
#include "../../Core/Transport/PluginTransport.hpp"
#include <filesystem>
#include <functional>
#include <memory>
#include <map>
#include <string>
#include <vector>

namespace catlive::native::vst2 { class Plugin; class PluginEditor; }
namespace catlive::native::vst3 {
struct Description {
    std::filesystem::path path;
    std::string classID, name, vendor, category;
    bool supportsARA = false;
};
struct State { std::vector<std::uint8_t> component, controller, ara; };
struct ARAClip {
    std::filesystem::path file;
    std::string id, name, sourcePath;
    double start = 0, duration = 0, offset = 0, rate = 1;
};
struct ARATimeline {
    std::string name;
    std::vector<ARAClip> clips;
    std::vector<jaras::PluginTempoMap::Point> tempo;
    bool rendersTrack = false;
    bool itemScoped = false;
};
struct MIDIEvent { int offset = 0; std::uint8_t status = 0, data1 = 0, data2 = 0; };
using Transport = jaras::PluginTransport;
// Scan in a child process: third-party DLL entry points may crash or hang.
// A .dll path is a VST2 plug-in; its classes use the "VST2:" prefix.
std::vector<Description> scan(const std::filesystem::path &);
// Keep the factory/module loaded for a complete scan/validation session, including
// destroy-and-restore checks. DLL unload/reload is not a processor state round trip.
std::shared_ptr<void> retainModule(const std::filesystem::path &);
class Editor;
// No JUCE dependency. Control methods and destruction belong to the UI thread;
// process() belongs to one audio thread and never acquires locks or allocates.
class Processor final {
public:
    Processor(const Description &, const State &, double rate, int maximumFrames = 4096,
              const ARATimeline *timeline = nullptr);
    ~Processor();
    Processor(const Processor &) = delete;
    Processor &operator=(const Processor &) = delete;
    // sidechain: two channels routed to this track's 3+4; null is silence.
    bool process(float *left, float *right, int frames, const Transport &,
                 const MIDIEvent *events = nullptr, int eventCount = 0, bool renderARA = true,
                 const float *const *sidechain = nullptr) noexcept;
    // Audio-thread only, once after the normal item render for this callback.
    // Advances a visible, otherwise idle editor with silence; output is discarded.
    bool processEditorSilence(int frames, const Transport &) noexcept;
    State state() const;
    std::map<int, std::uint32_t> parameterIDs() const;
    // Audio/control safe: queues atomics only; no controller calls or allocations.
    bool automate(std::uint32_t parameter, double value) noexcept;
    bool consumeEdited() noexcept;
    unsigned latency() const noexcept;
    // Samples the plug-in keeps sounding after silence; 0xffffffff is infinite.
    std::uint32_t tail() const noexcept;
    float gainReduction() const noexcept;
    bool isInstrument() const noexcept;
    bool hasARA() const noexcept;
    std::unique_ptr<Editor> openEditor(void *parentHWND, std::function<void(int,int)> resize);
private:
    struct Impl;
    std::unique_ptr<Impl> impl;
    std::unique_ptr<vst2::Plugin> legacy; // a VST2 .dll instead of impl
    friend class Editor;
};
// Must be destroyed before its Processor; the native plug-in view is attached
// directly to an HWND, never substituted with generic parameter sliders.
class Editor final {
public:
    ~Editor();
    int width() const noexcept;
    int height() const noexcept;
    void resize(int width, int height);
    void setVisible(bool);
private:
    struct Impl;
    explicit Editor(std::unique_ptr<Impl>);
    explicit Editor(std::unique_ptr<vst2::PluginEditor>);
    std::unique_ptr<Impl> impl;
    std::unique_ptr<vst2::PluginEditor> legacy;
    friend class Processor;
};
}
