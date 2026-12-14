#pragma once
// VST 2.x (.dll) plug-ins behind the same Processor/Editor API as VST3.
// Internal to the host library: callers use catlive::native::vst3 only.
#include "VST3Host.h"

namespace catlive::native::vst2 {
// VST2 class identifiers carry this prefix followed by the 8-digit hex unique ID.
constexpr const char *classPrefix = "VST2:";
bool isModule(const std::filesystem::path &);
std::vector<vst3::Description> scan(const std::filesystem::path &);
std::shared_ptr<void> retainModule(const std::filesystem::path &);

class PluginEditor;
class Plugin final {
public:
    Plugin(const vst3::Description &, const vst3::State &, double rate, int maximumFrames);
    ~Plugin();
    Plugin(const Plugin &) = delete;
    Plugin &operator=(const Plugin &) = delete;
    bool process(float *left, float *right, int frames, const vst3::Transport &,
                 const vst3::MIDIEvent *events, int eventCount, const float *const *sidechain) noexcept;
    bool processEditorSilence(int frames, const vst3::Transport &) noexcept;
    vst3::State state() const;
    std::map<int, std::uint32_t> parameterIDs() const;
    bool automate(std::uint32_t parameter, double value) noexcept;
    bool consumeEdited() noexcept;
    unsigned latency() const noexcept;
    std::uint32_t tail() const noexcept;
    bool isInstrument() const noexcept;
    std::unique_ptr<PluginEditor> openEditor(void *parentHWND, std::function<void(int, int)> resize);
    struct Impl;
private:
    std::unique_ptr<Impl> impl;
    friend class PluginEditor;
};
class PluginEditor final {
public:
    ~PluginEditor();
    int width() const noexcept;
    int height() const noexcept;
    void resize(int width, int height);
    void setVisible(bool);
    struct Impl;
    explicit PluginEditor(std::unique_ptr<Impl>);
private:
    std::unique_ptr<Impl> impl;
};
}
