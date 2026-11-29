#pragma once

#include "ModalSheet.h"

namespace catlive {
class TeleprompterChordHelp final : public Component {
    TextLayout instructions;
    TextButton close{String::fromUTF8("Fechar")};
    static constexpr int width = 490;
    static constexpr int padding = 20;
    static constexpr int buttonHeight = 30;

public:
    explicit TeleprompterChordHelp() {
        AttributedString body(String::fromUTF8(
            "Escreva as notas entre chaves, no meio da letra ou na pista de cifras. Use C, D, E, F, G, A ou B, "
            "com # ou b quando precisar, e separe as notas por espaços.\n\n"
            "{C# D# G}    {Db Eb Gb}\n\n"
            "O Teleprompter mostra as notas sem as chaves e segue o Tuner da região. Com +1, D# vira E. "
            "Com −2, G vira F. Quando a nota transposta precisa de um acidente, uma cifra escrita com # usa "
            "sustenidos e uma cifra escrita com b usa bemóis.\n\n"
            "O texto salvo mantém as cifras originais."));
        body.setFont(theme::font(14));
        body.setColour(Colours::white);
        instructions.createLayout(body, width - 2 * padding);
        addAndMakeVisible(close);
        close.onClick = [this] { ModalSheet::dismiss(*this); };
        setSize(width, 3 * padding + (int)std::ceil(instructions.getHeight()) + buttonHeight);
    }

    static void open(Component &editor) {
        auto panel = std::make_unique<TeleprompterChordHelp>();
        const auto height = panel->getHeight();
        ModalSheet::open(*editor.getTopLevelComponent(), "Sistema de cifras", std::move(panel), width, height);
    }

    void paint(Graphics &g) override {
        g.fillAll(theme::panel);
        instructions.draw(g, getLocalBounds().reduced(padding).toFloat());
    }

    void resized() override {
        auto area = getLocalBounds().reduced(padding);
        close.setBounds(area.removeFromBottom(buttonHeight).removeFromRight(100));
    }
};
}
