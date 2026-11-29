#pragma once
#include "Common.h"
#include "Localization.h"
#include "ModalSheet.h"
#include "TextItemPanel.h"

namespace catlive {
class FullLyricsPanel final : public Component {
    TextItemPanel editor{{}, [this](String value) { submit(value); }, true, true};
    Label song, instructions, warning;
    TextButton cancel{localization::translate("Cancel")}, create{localization::translate("Create items")};
    TextButton chordHelp{"Modo cifra"};
    std::function<String(String)> apply;
public:
    FullLyricsPanel(String name, std::function<String(String)> save, int semitones = 0) : apply(std::move(save)) {
        for (auto *view : std::vector<Component *>{&song, &instructions, &editor, &warning, &cancel, &create, &chordHelp}) addAndMakeVisible(view);
        song.setText(name, dontSendNotification); song.setFont(theme::font(16));
        instructions.setText(localization::translate("Separate each stanza with two blank lines. Items will fill the whole song equally."), dontSendNotification);
        instructions.setFont(theme::font(12)); instructions.setColour(Label::textColourId, theme::secondary);
        editor.setName("Add Lyrics");
        editor.setChordSemitones(semitones);
        warning.setFont(theme::font(12)); warning.setColour(Label::textColourId, Colours::orange);
        cancel.onClick = [this] { ModalSheet::dismiss(*this); };
        create.setColour(TextButton::buttonColourId, theme::green);
        create.onClick = [this] { submit(editor.value()); };
        chordHelp.onClick = [this] { TeleprompterChordHelp::open(*this); };
    }
    void submit(const String &draft) {
        const auto error = apply(draft);
        if (error.isEmpty()) ModalSheet::dismiss(*this);
        else warning.setText(error, dontSendNotification);
    }
    void resized() override {
        auto area = getLocalBounds().reduced(18);
        auto header = area.removeFromTop(26);
        chordHelp.setBounds(header.removeFromRight(100));
        song.setBounds(header.withTrimmedRight(8));
        instructions.setBounds(area.removeFromTop(42));
        auto buttons = area.removeFromBottom(30);
        cancel.setBounds(buttons.removeFromLeft(90)); create.setBounds(buttons.removeFromRight(130));
        warning.setBounds(area.removeFromBottom(36)); editor.setBounds(area.reduced(0, 6));
    }
    void paint(Graphics &g) override { g.fillAll(theme::panel); }
};
}
