#pragma once
#include "Localization.h"
#include "Session.h"
#include "ModalSheet.h"
#include "ItemTextColors.h"
#include "ConfirmationPanel.h"
#include "TeleprompterChordHelp.h"
#include <utility>
namespace catlive {
class TextItemPanel final : public Component {
  public:
    TextItemPanel(String initial, std::function<void(String)> save, bool isColumn=false, bool outlineStanzas=false,
                  bool liveEditing=false, bool editable=true, bool focus=true)
        : commit(std::move(save)), embedded(isColumn), savesChanges(liveEditing), focusOnShow(editable && focus),
          showChordPreview(!isColumn || outlineStanzas) {
        const auto parts=ItemTextColors::columns(initial);twoColumns=!embedded && parts.size()==2;
        initial=parts[0];
        if(!embedded) {
            second=std::make_unique<TextItemPanel>(parts.size()==2?parts[1]:String{},[this](String){apply();},true);
            second->showChordPreview = true;
            second->updateChordPreview();
            addChildComponent(*second);second->setVisible(twoColumns);
            addAndMakeVisible(columnMode);columnMode.setButtonText(twoColumns?localization::translate("2 columns"):"Default");
            columnMode.onClick=[this]{toggleColumns();};
            addAndMakeVisible(chordHelp);
            chordHelp.onClick = [this] { TeleprompterChordHelp::open(*this); };
        }
        editor.outlineStanzas = outlineStanzas;
        addAndMakeVisible(editor);
        editor.setMultiLine(true, true);
        editor.setReturnKeyStartsNewLine(true);
        editor.setScrollbarsShown(true);
        editor.setFont(theme::font(14));
        if (savesChanges) editor.setColour(CaretComponent::caretColourId, theme::green);
        editor.setIndents(10, 10);
        for(const auto &run:ItemTextColors::runs(initial)) {
            editor.setColour(TextEditor::textColourId,run.color?Colour(0xff000000|*run.color):Colours::white);
            const int before=editor.getText().length();editor.insertTextAtCaret(run.text);
            for(int i=before;i<editor.getText().length();++i)colors.push_back(run.color);
        }
        if (!editable) {
            editor.setReadOnly(true);
            editor.setPopupMenuEnabled(false);
            editor.setWantsKeyboardFocus(false);
            editor.setMouseClickGrabsKeyboardFocus(false);
        }
        previous=editor.getText();
        editor.setCaretPosition(previous.length());
        editor.chooseColor=[this]{chooseColor();};
        editor.prepareInsertion=[this]{
            synchronize();const int at=editor.getHighlightedRegion().getStart();
            const auto color=at>0 && at<=(int)colors.size()?colors[(size_t)at-1]:std::optional<uint32>{};
            editor.setColour(TextEditor::textColourId,color?Colour(0xff000000|*color):Colours::white);
        };
        editor.apply = [this] { apply(); };
        editor.onEscapeKey = [this] { if (!savesChanges) ModalSheet::dismiss(*this); };
        editor.onTextChange = [this] { synchronize(); updateChordPreview(); if (savesChanges) apply(); repaint(); };
        updateChordPreview();
        addAndMakeVisible(cancel);
        addAndMakeVisible(confirm);
        cancel.onClick = [this] { ModalSheet::dismiss(*this); };
        confirm.onClick = [this] { apply(); };
        cancel.setVisible(!embedded);confirm.setVisible(!embedded);
        cancel.setWantsKeyboardFocus(false);
        confirm.setWantsKeyboardFocus(false);
        confirm.setColour(TextButton::buttonColourId, Colour(0xff4d825c));
        MessageManager::callAsync([safe = SafePointer<TextItemPanel>(this)] {
            if (safe && safe->focusOnShow && safe->isShowing())
                safe->editor.grabKeyboardFocus();
        });
    }
    String value() { return twoColumns ? ItemTextColors::encodeColumns(encoded(), second->encoded()) : encoded(); }
    void setChordSemitones(int semitones) {
        chordSemitones = semitones;
        updateChordPreview();
        repaint();
        if (second) second->setChordSemitones(semitones);
    }
    void paint(Graphics &g) override {
        g.fillAll(theme::panel);
        if (!previewBounds.isEmpty()) {
            const auto area = previewBounds.reduced(8, 3);
            g.setColour(theme::line);
            g.drawHorizontalLine(previewBounds.getY(), float(previewBounds.getX()), float(previewBounds.getRight()));
            g.setColour(theme::secondary);
            g.setFont(theme::font(11));
            g.drawText(String::fromUTF8("Prévia"), area.withHeight(14), Justification::centredLeft);
            ItemTextColors::draw(g, chordPreview, area.withTrimmedTop(15).toFloat(), theme::font(13),
                                 Colours::white, Justification::topLeft);
        }
        if(embedded)return;
        g.setColour(theme::secondary);
        g.setFont(theme::font(11));
        g.drawText(String(editor.getText().length()) + " caracteres", 18, 232, getWidth() - 36, 18,
                   Justification::centredRight);
        g.drawText("Ctrl+Enter para aplicar; Enter para uma nova linha.", 18, 254, getWidth() - 36,
                   20, Justification::centredLeft);
    }
    void resized() override {
        if(embedded){layoutEditor(getLocalBounds());return;}
        columnMode.setBounds(18,8,120,26);
        chordHelp.setBounds(146, 8, 100, 26);
        const int width=twoColumns?(getWidth()-48)/2:getWidth()-36;
        layoutEditor({18,44,width,180});
        if(second)second->setBounds(30+width,44,width,180);
        cancel.setBounds(18, getHeight() - 44, 82, 26);
        confirm.setBounds(getWidth() - 100, getHeight() - 44, 82, 26);
    }
    void visibilityChanged() override {
        if (focusOnShow && isShowing())
            editor.grabKeyboardFocus();
    }

  private:
    struct Notepad final : TextEditor {
        std::function<void()> apply,chooseColor,prepareInsertion;
        bool coloring=false, pasteHeld=false, outlineStanzas=false;
        juce_wchar pendingHighSurrogate = 0;
        void paintOverChildren(Graphics &g) override {
            TextEditor::paintOverChildren(g);
            if (!outlineStanzas) return;
            g.setColour(theme::secondary.withAlpha(.45f));
            Graphics::ScopedSaveState saved(g);
            g.reduceClipRegion(getLocalBounds().reduced(3));
            for (const auto &range : ItemTextColors::stanzaRanges(getText())) {
                const auto box = getTextBounds(range).getBounds();
                if (!box.isEmpty())
                    g.drawRoundedRectangle(juce::Rectangle<float>(4.f, float(box.getY()) - 2.f, float(getWidth() - 20), float(box.getHeight()) + 4.f), 4.f, 1.f);
            }
        }
        void insertTextAtCaret(const String &text) override {
            if(!coloring && prepareInsertion)prepareInsertion();
            TextEditor::insertTextAtCaret(text);
        }
        void mouseDown(const MouseEvent &event) override {
            if(event.mods.isPopupMenu() && !getHighlightedRegion().isEmpty()) {if(chooseColor)chooseColor();return;}
            TextEditor::mouseDown(event);
        }
        bool keyStateChanged(bool down) override {
            if(!down)pasteHeld=false;
            return TextEditor::keyStateChanged(down);
        }
        void focusLost(FocusChangeType cause) override {
            pasteHeld=false;
            pendingHighSurrogate=0;
            TextEditor::focusLost(cause);
        }
        bool keyPressed(const KeyPress &key) override {
            // Windows WM_CHAR sends supplementary characters as two UTF-16 units.
            const auto character = key.getTextCharacter();
            if (character >= 0xd800 && character <= 0xdbff) {
                pendingHighSurrogate = character;
                return true;
            }
            if (character >= 0xdc00 && character <= 0xdfff) {
                const auto high = std::exchange(pendingHighSurrogate, juce_wchar{});
                if (high != 0)
                    insertTextAtCaret(String::charToString(0x10000 + ((high - 0xd800) << 10) + (character - 0xdc00)));
                return true;
            }
            if (character != 0) pendingHighSurrogate = 0;
            const auto mods=key.getModifiers();
            const int code=key.getKeyCode();
            // Own both Windows representations here, before a parent can
            // retry the C0 event as another Ctrl+V. Rearm on key release.
            if(mods.isCtrlDown() && !mods.isAltDown() && (code=='V' || code=='v' || code==22)) {
                if(!pasteHeld){pasteHeld=true;pasteFromClipboard();}
                return true;
            }
            if (key.getModifiers().isCtrlDown() &&
                (key.getKeyCode() == KeyPress::returnKey || key.getKeyCode() == 10)) {
                if (apply)
                    apply();
                return true;
            }
            return TextEditor::keyPressed(key);
        }
    } editor;
    TextButton cancel{localization::translate("Cancelar")}, confirm{localization::translate("Aplicar")};
    std::function<void(String)> commit;
    std::vector<std::optional<uint32>> colors;
    String previous;
    bool embedded=false,twoColumns=false,savesChanges=false;
    const bool focusOnShow;
    bool showChordPreview;
    int chordSemitones = 0;
    String chordPreview;
    juce::Rectangle<int> previewBounds;
    TextButton columnMode;
    TextButton chordHelp{"Modo cifra"};
    std::unique_ptr<TextItemPanel> second;
    void updateChordPreview() {
        if (!showChordPreview) return;
        const bool hadPreview = chordPreview.isNotEmpty();
        chordPreview = previous.containsChar('{') ? ItemTextColors::renderChords(encoded(), chordSemitones, false) : String{};
        if (hadPreview != chordPreview.isNotEmpty()) resized();
    }
    void layoutEditor(juce::Rectangle<int> area) {
        previewBounds = chordPreview.isNotEmpty() ? area.removeFromBottom(std::min(57, area.getHeight() / 2)) : juce::Rectangle<int>{};
        editor.setBounds(area);
    }
    void toggleColumns() {
        if(twoColumns && ItemTextColors::plain(second->encoded()).isNotEmpty()) {
            auto panel=std::make_unique<ConfirmationPanel>(localization::translate("Return to Default?"),
                localization::translate("The text in the second column must be removed to continue."),
                localization::translate("Remove second column"),true,false,
                [safe=SafePointer<TextItemPanel>(this)]{if(safe){safe->second->editor.clear();safe->second->synchronize();safe->setColumns(false);}},[]{});
            const int height=panel->getHeight();
            ModalSheet::open(*getTopLevelComponent(),"",std::move(panel),confirmationStyle::width,height);
        } else setColumns(!twoColumns);
    }
    void setColumns(bool value) {
        twoColumns=value;second->setVisible(value);
        columnMode.setButtonText(value?localization::translate("2 columns"):"Default");resized();repaint();
    }
    void synchronize() {
        const auto now=editor.getText();if(now==previous)return;
        int first=0,lastOld=previous.length(),lastNew=now.length();
        while(first<lastOld && first<lastNew && previous[first]==now[first])++first;
        while(lastOld>first && lastNew>first && previous[lastOld-1]==now[lastNew-1]){--lastOld;--lastNew;}
        const auto inherited=first>0 && first<=(int)colors.size()?colors[(size_t)first-1]:std::optional<uint32>{};
        colors.erase(colors.begin()+first,colors.begin()+lastOld);
        colors.insert(colors.begin()+first,(size_t)(lastNew-first),inherited);
        previous=now;
    }
    struct Palette final : Component {
        std::function<void(uint32)> pick;
        std::array<TextButton,8> choices;
        TextButton cancel{localization::translate("Cancelar")};
        Palette(std::function<void(uint32)> callback):pick(std::move(callback)) {
            for(size_t i=0;i<choices.size();++i) {
                auto &button=choices[i];addAndMakeVisible(button);
                button.setColour(TextButton::buttonColourId,Colour(0xff000000|ItemTextColors::palette[i]));
                button.setColour(TextButton::buttonOnColourId,Colour(0xff000000|ItemTextColors::palette[i]));
                button.setTooltip("#"+String::toHexString((int)ItemTextColors::palette[i]).paddedLeft('0',6));
                button.onClick=[this,i]{auto callback=pick;const auto color=ItemTextColors::palette[i];ModalSheet::dismiss(*this);callback(color);};
            }
            addAndMakeVisible(cancel);cancel.onClick=[this]{ModalSheet::dismiss(*this);};
        }
        void resized() override {for(int i=0;i<8;++i)choices[(size_t)i].setBounds(18+i*40,18,30,38);cancel.setBounds(130,76,96,26);}
    };
    void chooseColor() {
        synchronize();const auto selected=editor.getHighlightedRegion();if(selected.isEmpty())return;
        auto panel=std::make_unique<Palette>([safe=SafePointer<TextItemPanel>(this),selected](uint32 color){
            if(!safe)return;safe->synchronize();
            if(selected.getEnd()>safe->editor.getText().length())return;
            for(int i=selected.getStart();i<selected.getEnd();++i)safe->colors[(size_t)i]=color;
            const auto value=safe->editor.getTextInRange(selected);
            safe->editor.setHighlightedRegion(selected);
            safe->editor.setColour(TextEditor::textColourId,Colour(0xff000000|color));
            safe->editor.coloring=true;safe->editor.insertTextAtCaret(value);safe->editor.coloring=false;
            safe->editor.setHighlightedRegion(selected);
            safe->editor.grabKeyboardFocus();
            if (safe->savesChanges) safe->apply();
        });
        auto *host=getTopLevelComponent();
        if(host)ModalSheet::open(*host,localization::translate("Text color"),std::move(panel),370,160,
            [safe=SafePointer<TextItemPanel>(this)] {
                // Restore the editor only after the palette has left the modal stack.
                if(!safe || !safe->isShowing())return;
                safe->getTopLevelComponent()->toFront(true);
                safe->editor.grabKeyboardFocus();
            });
    }
    String encoded() {
        synchronize();std::vector<ItemTextColors::Run> runs;
        for(int i=0;i<previous.length();++i) {
            const auto color=colors[(size_t)i];const auto character=String::charToString(previous[i]);
            if(!runs.empty() && runs.back().color==color)runs.back().text+=character;
            else runs.push_back({character,color});
        }
        return ItemTextColors::encode(runs);
    }
    void apply() {
        commit(value());
    }
};
} // namespace catlive
