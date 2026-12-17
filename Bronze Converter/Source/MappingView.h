#pragma once

#include "Sampling.h"

namespace bronze
{
class MappingView final : public juce::Component
{
public:
    MappingView();

    void setRange(int low, int high, int step);
    void setDefaultLayers(std::vector<VelocityLayer>);
    void copyLayersTo(Settings&) const;
    juce::var saveProject(const Settings&) const;
    Settings loadProject(const juce::var&);
    void importNkiMap(std::vector<KeyZone>);
    juce::var bridgeRequest(const juce::String& command, const juce::var& arguments);

    std::function<void(const std::vector<VelocityLayer>&)> defaultLayersChanged;
    std::function<void(const juce::String&)> showStatus;
    std::function<juce::String(int note, int velocity)> audition;
    std::function<void(int low, int high)> rangeChanged;

    void resized() override;
    void paint(juce::Graphics&) override;
    void mouseDown(const juce::MouseEvent&) override;
    void mouseUp(const juce::MouseEvent&) override;
    void visibilityChanged() override;

private:
    void rebuild(int preferredNote = -1);
    void toggleMark(int note);
    void markRange(int first, int last, bool marked);
    void finishMarking(int first, int last, bool marked);
    void endAudition();
    void refreshEditor();
    void apply();
    void add(int velocity);
    void remove();
    void resetToDefault();
    void replaceLayers(std::vector<VelocityLayer>, int velocity);
    void message(const juce::String&);

    bool customScope() const;
    int root() const;
    const KeyZone* zoneForNote(int) const;
    const std::vector<VelocityLayer>& currentLayers() const;
    int selectedIndex() const;
    juce::Rectangle<int> graph() const;
    juce::Rectangle<int> keyboard() const;
    std::pair<int, int> visibleKeys() const;
    int xAt(int note) const;
    int yAt(int edge) const;
    juce::Rectangle<int> keyBounds(int note) const;
    int noteAtKey(juce::Point<int>) const;
    void drawLayers(juce::Graphics&) const;
    void drawKeyboard(juce::Graphics&) const;
    static int readVelocity(const juce::TextEditor&);

    Settings settings;
    std::vector<KeyZone> zones;
    juce::ComboBox scope, rootNote, viewRange;
    juce::TextEditor triggerNote, minimum, maximum;
    juce::Label status;
    juce::TextButton applyButton { "Aplicar" }, addButton { "Adicionar" },
                     removeButton { "Remover" }, resetButton { "Reset" },
                     fillKeys { "Preencher pelo passo" }, clearKeys { "Limpar notas" };
    int selectedVelocity = 96;
    int soundingNote = -1;
};
}
