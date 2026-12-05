#pragma once
#include "StageState.h"

namespace catlive {
class StagePreviewPanel final : public Component {
  public:
    explicit StagePreviewPanel(StageState &value) : state(value) {
        for (int i = 0; i < 6; ++i) {
            auto &button = pages[i];
            button.setColour(TextButton::buttonColourId, Colours::transparentBlack);
            button.setColour(TextButton::buttonOnColourId, Colour(0xff606060));
            button.setColour(TextButton::textColourOnId, Colours::white);
            button.getProperties().set("flat", true);
            button.getProperties().set("fontSize", 12.f);
            button.onClick = [this, i] { state.selectPreviewPage(i); refresh(); };
            button.context = [this, i](Point<int>) { state.advancePreviewSlot(i); refresh(); };
            addAndMakeVisible(button);
        }
        for (int i=0; i<2; ++i) {
            follow[i].setButtonText(localization::translate(i ? "Selected block and next" : "Selected block and previous"));
            follow[i].onClick = [this,i] { state.setPreviewFollow(state.previewFollow==i+1 ? 0 : i+1); refresh(); };
            addAndMakeVisible(follow[i]);
        }
        refresh();
        setSize(430, 154);
    }
    void paint(Graphics &g) override {
        g.setColour(Colours::white);
        g.setFont(theme::semiboldFont(14));
        g.drawText("Preview", 16, 12, getWidth() - 32, 22, Justification::centredLeft);
        g.setColour(Colour(0xff303030));
        g.fillRoundedRectangle(16, 44, getWidth() - 32.f, 28, 5);
    }
    void resized() override {
        const int width = getWidth() - 36;
        for (int i=0; i<2; ++i) follow[i].setBounds(18, 79+31*i, width, 27);
        for (int i = 0; i < 6; ++i) {
            const int left = 18 + width * i / 6;
            const int right = 18 + width * (i + 1) / 6;
            pages[i].setBounds(left, 46, right - left, 24);
        }
    }
  private:
    StageState &state;
    QuietButton pages[6];
    ToggleButton follow[2];
    void refresh() {
        for (int i=0; i<2; ++i) follow[i].setToggleState(state.previewFollow==i+1,dontSendNotification);
        for (int i = 0; i < 6; ++i) {
            pages[i].setButtonText(state.previewLabel(i));
            pages[i].setToggleState(state.previewFollow == 0 && state.previewPage == i, dontSendNotification);
        }
    }
};
} // namespace catlive
