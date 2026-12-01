#pragma once
#include "Session.h"
#include "Localization.h"
#include "ModalSheet.h"
namespace catlive {
class TimelineLockPanel final : public Component, private Timer {
    Label title;
    std::array<ToggleButton, 6> options;
    std::function<int()> read;
    std::function<void(int)> commit;
    static constexpr int masks[] = {jaras::TimelineLocks::all, jaras::TimelineLocks::regions,
        jaras::TimelineLocks::itemPosition, jaras::TimelineLocks::itemVolume, jaras::TimelineLocks::itemPan,
        jaras::TimelineLocks::itemMute};
    void timerCallback() override {
        const int mask = read();
        for (size_t i=0;i<options.size();++i) options[i].setToggleState((mask & masks[i]) == masks[i], dontSendNotification);
    }
public:
    TimelineLockPanel(std::function<int()> current, std::function<void(int)> changed)
      : read(std::move(current)), commit(std::move(changed)) {
        title.setText(localization::translate(String::fromUTF8("Bloqueios da grade")), dontSendNotification);
        addAndMakeVisible(title);
        const char *labels[] = {"Bloquear tudo", "Regiões e marcadores", "Posição dos itens", "Volume dos itens", "Pan dos itens", "Mute dos itens"};
        for (size_t i=0;i<options.size();++i) {
            auto &button=options[i];
            button.setButtonText(localization::translate(String::fromUTF8(labels[i])));
            button.onClick=[this,i] {
                const int mask=read(), bit=masks[i];
                commit(options[i].getToggleState() ? mask | bit : mask & ~bit);
                timerCallback();
            };
            addAndMakeVisible(button);
        }
        setSize(320, 258); timerCallback(); startTimer(150);
    }
    void paint(Graphics &g) override { g.setColour(Colours::grey.withAlpha(.35f));g.drawHorizontalLine((float)options[0].getBottom() + 6, 14.f, (float)getWidth() - 14); }
    void resized() override {
        auto r=getLocalBounds().reduced(14);title.setBounds(r.removeFromTop(28));
        for(size_t i=0;i<options.size();++i) { if(i==1)r.removeFromTop(12);options[i].setBounds(r.removeFromTop(31)); }
    }
};
class ProjectSavePanel final : public Component {
    class ActionButton final : public TextButton {
        void paintButton(Graphics &g, bool, bool down) override {
            const auto opacity = isEnabled() ? 1.f : .45f;
            g.setColour(Colour(down ? 0xff555555 : 0xff454545).withAlpha(opacity));
            g.fillRoundedRectangle(getLocalBounds().toFloat(), 6.f);
            g.setColour(Colours::white.withAlpha(opacity));
            g.setFont(theme::semiboldFont(13));
            g.drawFittedText(getButtonText(), getLocalBounds().reduced(4, 0), Justification::centred, 1);
        }
    };
    Label title, error;
    TextEditor name;
    ActionButton save, portable, reduce;
    std::function<void(String)> rename;
    std::function<void()> shareAction, reduceAction;
    void saveName() {
        if (name.getText().trim().isEmpty()) return;
        try { rename(name.getText()); dismiss(); }
        catch (const std::exception &e) {
            error.setText(localization::translate(String::fromUTF8(e.what())), dontSendNotification);
            ModalSheet::resizeContent(*this, preferredHeight + 40);
        }
    }
    void dismiss() { ModalSheet::dismiss(*this); }
public:
    static constexpr int preferredWidth = 440;
    static constexpr int preferredHeight = 186;

    ProjectSavePanel(String current, std::function<void(String)> commit, std::function<void()> shareProject, std::function<void()> reduceProject)
      : rename(std::move(commit)), shareAction(std::move(shareProject)), reduceAction(std::move(reduceProject)) {
        setComponentID("project-save-options");
        getProperties().set("selfContainedSheet", true);
        getProperties().set("showSheetClose", true);
        title.setText(localization::translate("Project name"),dontSendNotification);
        title.setFont(theme::semiboldFont(14));
        title.setBorderSize(BorderSize<int>());
        name.setTitle(localization::translate("Project name"));
        name.setFont(theme::font(13));
        name.setColour(TextEditor::backgroundColourId, Colour(0xff181818));
        name.setJustification(Justification::centredLeft);
        name.setIndents(8, 0);
        name.setText(current, false);
        name.onReturnKey = [this] { saveName(); };
        name.onEscapeKey = [this] { dismiss(); };
        name.onTextChange = [this] { save.setEnabled(name.getText().trim().isNotEmpty()); };
        save.setButtonText(localization::translate("Save")); save.onClick=[this]{saveName();};
        save.setEnabled(current.trim().isNotEmpty());
        portable.setButtonText("Share");
        portable.onClick=[this]{auto action=shareAction; dismiss(); MessageManager::callAsync(std::move(action));};
        reduce.setButtonText(localization::translate(String::fromUTF8("Reduzir projeto")));
        reduce.onClick=[this]{auto action=reduceAction;dismiss();MessageManager::callAsync(std::move(action));};
        error.setColour(Label::textColourId, Colours::red);
        error.setFont(theme::font(12));
        error.setJustificationType(Justification::centredLeft);
        error.setBorderSize(BorderSize<int>());
        for(Component *c : std::initializer_list<Component*>{&title,&name,&save,&portable,&reduce,&error})addAndMakeVisible(c);
        MessageManager::callAsync([panel = SafePointer<ProjectSavePanel>(this)] {
            if (!panel || !panel->isShowing() || panel->isCurrentlyBlockedByAnotherModalComponent()) return;
            panel->name.grabKeyboardFocus();
            panel->name.selectAll();
        });
    }
    void paint(Graphics &g) override {
        const auto bounds = getLocalBounds().toFloat().reduced(.5f);
        g.setColour(Colour(0xff262626));
        g.fillRoundedRectangle(bounds, 16.f);
        g.setColour(Colour(0xff454545));
        g.drawRoundedRectangle(bounds, 16.f, 1.f);
        g.drawHorizontalLine(portable.getY() - 12, 16.f, (float)getWidth() - 16);
    }
    void resized() override {
        auto r = getLocalBounds().reduced(16);
        title.setBounds(r.removeFromTop(24).withTrimmedRight(32));
        r.removeFromTop(8);
        name.setBounds(r.removeFromTop(30));
        r.removeFromTop(10);
        save.setBounds(r.removeFromTop(30).removeFromLeft(88));
        error.setBounds(r.removeFromTop(error.getText().isEmpty() ? 0 : 40));
        r.removeFromTop(22);
        auto bottom = r.removeFromTop(30);
        portable.setBounds(bottom.removeFromLeft(88));
        bottom.removeFromLeft(8);
        reduce.setBounds(bottom);
    }
};
}
