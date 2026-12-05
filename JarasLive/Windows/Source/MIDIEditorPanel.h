#pragma once
#include "Localization.h"
#include "Session.h"
#include "MIDIEditing.h"
#include "MIDIPlayback.h"
#include "TimelineGrid.h"
#include "Appearance.h"
#include "EditorShortcuts.h"
#include "ClickProgram.h"
#include "LibraryMIDIChords.h"
namespace catlive {
inline void drawPianoNoteLabel(Graphics& g, juce::Rectangle<float> bounds, int pitch, int velocity) {
    if (bounds.getWidth() <= 14 || bounds.getHeight() < 11) return;
    static constexpr const char* names[]{"C","C#","D","D#","E","F","F#","G","G#","A","A#","B"};
    static std::map<int,std::pair<String,float>> labels;
    const int key = pitch * 128 + velocity;
    auto at = labels.find(key);
    const auto font = theme::font(10);
    if (at == labels.end()) {
        const String text = String(names[jlimit(0,127,pitch) % 12]) + String(pitch / 12 - 1) + " - " + String(velocity);
        at = labels.emplace(key,std::make_pair(text,std::ceil(GlyphArrangement::getStringWidth(font,text)))).first;
    }
    if (bounds.getWidth() < at->second.second + 6) return;
    Graphics::ScopedSaveState save(g);
    g.setColour(Colours::black);
    g.setFont(font);
    g.drawText(at->second.first,bounds.reduced(3,0),Justification::centredLeft,false);
}
class MIDIStaffCanvas final : public Component {
    struct Measure {
        int64_t number;
        int beats, unit;
        double start, end, quarter;
        std::vector<PlaybackNote> notes;
    };
    std::vector<Measure> measures;
    std::vector<int> rowOffsets;
    int columns = 1;
    static int step(int pitch) {
        static constexpr int diatonic[]{0,0,1,1,2,3,3,4,4,5,5,6};
        return pitch / 12 * 7 + diatonic[pitch % 12] - 37;
    }
    struct Range { int below = 0, above = 0; };
    Range range(size_t first, size_t last) const {
        Range result;
        for (size_t i = first; i < last; ++i)
            for (const auto& note : measures[i].notes) {
                const int position = step(note.pitch);
                result.below = std::max(result.below, -position * 4);
                result.above = std::max(result.above, (position - 8) * 4);
            }
        return result;
    }
public:
    void setScore(const jaras::Song* song, const jaras::Track* track, const jaras::AudioClip* clip, int channel) {
        measures.clear();
        if (!song || !track || !clip || clip->duration <= 0) return;
        const double end = clip->startTime + clip->duration;
        const auto sections = timelineGrid::rulerSections(*song, end);
        const auto notes = takePlaybackNotes(*track, *clip, *song, true);
        size_t next = 0;
        int64_t number = 1;
        for (const auto& section : sections) {
            const double bar = section.barSeconds();
            const auto count = std::max<int64_t>(1, int64_t(std::ceil((section.end - section.start) / bar - 1e-9)));
            const auto first = std::max<int64_t>(0, int64_t(std::floor((clip->startTime - section.start) / bar)));
            for (auto index = first; index < count; ++index) {
                const auto start = section.start + index * bar, limit = std::min(section.end, start + bar);
                if (start >= end || limit <= clip->startTime) continue;
                Measure measure{number + index, section.beats, section.unit, start, limit, 60. / section.bpm, {}};
                while (next < notes.size() && notes[next].start < limit - 1e-9) {
                    if (channel == 0 || notes[next].channel == channel) measure.notes.push_back(notes[next]);
                    ++next;
                }
                measures.push_back(std::move(measure));
            }
            number += count;
        }
    }
    void fit(int width, int minimumHeight) {
        columns = jlimit(1, 4, width / 155);
        rowOffsets.clear();
        rowOffsets.push_back(8);
        for (size_t i = 0; i < measures.size(); i += size_t(columns)) {
            const auto pitches = range(i, std::min(i + size_t(columns), measures.size()));
            rowOffsets.push_back(rowOffsets.back() + 86 + pitches.below + pitches.above);
        }
        setSize(std::max(1, width), std::max(minimumHeight, rowOffsets.back()));
        repaint();
    }
    void paint(Graphics& g) override {
        g.fillAll(theme::background);
        if (measures.empty()) {
            g.setColour(theme::secondary); g.setFont(theme::font(13));
            g.drawText("Nenhum item MIDI", getLocalBounds().withHeight(80), Justification::centred);
            return;
        }
        const auto clip = g.getClipBounds();
        const auto first = std::upper_bound(rowOffsets.begin(), rowOffsets.end(), clip.getY());
        size_t row = first == rowOffsets.begin() ? 0 : size_t(first - rowOffsets.begin()) - 1;
        const float barWidth = std::max(12.f, (getWidth() - 48.f) / columns);
        for (; row + 1 < rowOffsets.size() && rowOffsets[row] < clip.getBottom(); ++row) {
            const size_t start = row * size_t(columns), end = std::min(start + size_t(columns), measures.size());
            const float top = float(rowOffsets[row] + 25 + range(start, end).above), bottom = top + 32.f;
            const auto right = 38.f + float(end - start) * barWidth;
            g.setColour(theme::secondary);
            for (int line = 0; line < 5; ++line) g.drawLine(4.f, top + line * 8, right, top + line * 8, .8f);
            g.setColour(Colours::white);
            g.setFont(Font(FontOptions("Segoe UI Symbol", 38.f, Font::plain)));
            g.drawText(String::charToString(0x1d11e), 2.f, top - 9, 34.f, 48.f, Justification::centred);
            for (size_t index = start; index < end; ++index) {
                const auto& bar = measures[index];
                const float x = 38 + float(index - start) * barWidth;
                g.setColour(theme::secondary); g.setFont(theme::font(11));
                g.drawText(String((int64)bar.number), x + 3, top - 22, 48.f, 15.f, Justification::centredLeft);
                g.drawLine(x + barWidth, top, x + barWidth, bottom, .8f);
                g.setColour(Colours::white);
                if (index == start || measures[index - 1].beats != bar.beats || measures[index - 1].unit != bar.unit) {
                    g.drawText(String(bar.beats), x, top, 16, 15, Justification::centred);
                    g.drawText(String(bar.unit), x, top + 15, 16, 15, Justification::centred);
                }
                if (bar.notes.empty()) g.fillRect(x + barWidth / 2 - 4, top + 8, 8.f, 4.f);
                for (const auto& note : bar.notes) {
                    const float nx = x + 26 + float(jlimit(0., 1., (note.start - bar.start) / (bar.end - bar.start))) *
                                               std::max(1.f, barWidth - 36);
                    const int degree = step(note.pitch);
                    const float ny = bottom - degree * 4.f;
                    for (int line = -2; line >= degree; line -= 2)
                        g.drawLine(nx - 8, bottom - line * 4, nx + 8, bottom - line * 4, .8f);
                    for (int line = 10; line <= degree; line += 2)
                        g.drawLine(nx - 8, bottom - line * 4, nx + 8, bottom - line * 4, .8f);
                    static constexpr bool sharp[]{false,true,false,true,false,false,true,false,true,false,true,false};
                    if (sharp[note.pitch % 12]) {
                        g.setFont(Font(FontOptions("Segoe UI Symbol", 14.f, Font::plain)));
                        g.drawText(String::charToString(0x266f), nx - 17, ny - 9, 12.f, 18.f, Justification::centred);
                    }
                    const double length = (note.end - note.start) / bar.quarter;
                    bool dotted = false;
                    for (double value : {.375, .75, 1.5, 3., 6.}) dotted = dotted || std::abs(value - length) < .035;
                    const double written = dotted ? length / 1.5 : length;
                    if (written >= 1.75) g.drawEllipse(nx - 5, ny - 3, 10.f, 6.f, 1.2f);
                    else g.fillEllipse(nx - 5, ny - 3, 10.f, 6.f);
                    if (written < 3.5) {
                        const float direction = degree < 4 ? -1.f : 1.f;
                        const float stemX = nx - 4 * direction, stemY = ny + direction * 21;
                        g.drawLine(stemX, ny, stemX, stemY, .8f);
                        const int flags = written >= .75 ? 0 : written >= .375 ? 1 : written >= .1875 ? 2 : 3;
                        for (int flag = 0; flag < flags; ++flag) {
                            const float y = stemY - direction * flag * 4;
                            g.drawLine(stemX, y, stemX + 5, y - direction * 6, .8f);
                        }
                    }
                    if (dotted) g.fillEllipse(nx + 7, ny - 1, 2.f, 2.f);
                }
            }
        }
    }
};
class MIDIEditorPanel final : public Component, public DragAndDropTarget, private Timer {
  public:
    MIDIEditorPanel(Session &value, Appearance &style, ID item,
                    std::function<void(String)> failure, bool followGrid = false)
        : followGrid(followGrid), session(value), appearance(style), itemID(std::move(item)), projectID(session.project().id),
          error(std::move(failure)), canvas(*this) {
        for (Component *control : std::initializer_list<Component*>{&editToolsViewport, &heightMemoryButton,
                 &zoomMemoryButton, &noteHeight, &zoom, &channel, &velocity, &midiSnap, &filterLabel, &canvas, &staffViewport})
            addAndMakeVisible(control);
        pitchLabel.setText(TRANS("Transpose"), dontSendNotification);
        octaveLabel.setText(TRANS("Octave"), dontSendNotification);
        addAndMakeVisible(pitchLabel);
        addAndMakeVisible(octaveLabel);
        for (auto entry : {std::make_pair(&pitchDown, -1), std::make_pair(&pitchUp, 1),
                           std::make_pair(&octaveDown, -12), std::make_pair(&octaveUp, 12)}) {
            addAndMakeVisible(*entry.first);
            entry.first->setWantsKeyboardFocus(false);
            entry.first->onClick = [this, amount = entry.second] { transposeNotes(amount); };
        }
        staffViewport.setViewedComponent(&staff, false);
        staffViewport.setScrollBarsShown(true, false);
        staffViewport.setVisible(false);
        editToolsViewport.setViewedComponent(&editTools, false);
        editToolsViewport.setScrollBarsShown(false, true);
        editToolsViewport.setScrollBarThickness(5);
        for (Component *control : std::initializer_list<Component*>{&gridLabel, &division, &mode, &swing,
                 &swingPercent, &quantize, &creationLabel, &creationVelocity, &keysMode, &staffMode})
            editTools.addAndMakeVisible(control);
        Path keysIcon;
        keysIcon.addRectangle(0.f, 0.f, 13.f, 18.f);
        for (int line = 1; line < 7; ++line) {
            keysIcon.startNewSubPath(0, line * 18.f / 7);
            keysIcon.lineTo(13.f, line * 18.f / 7);
        }
        Path keysShape;
        PathStrokeType(0.8f).createStrokedPath(keysShape, keysIcon);
        for (int key : {1, 2, 4, 5, 6})
            keysShape.addRectangle(0.4f, key * 18.f / 7 - .55f, 6.4f, 1.1f);
        keysMode.setShape(keysShape, true, true, false);
        keysMode.setTitle("Piano Roll");
        keysMode.setComponentID("midi-keys-mode");
        staffMode.setTitle("Partitura");
        staffMode.setComponentID("midi-score-mode");
        staffMode.getProperties().set("fontSize", 17.f);
        keysMode.onClick = [this] { setStaffMode(false); };
        staffMode.onClick = [this] { setStaffMode(true); };
        gridLabel.setText("Grade", dontSendNotification);
        creationLabel.setText("Create Velocity", dontSendNotification);
        for (auto *label : {&gridLabel, &creationLabel, &swingPercent}) {
            label->setFont(theme::font(13));
            label->setColour(Label::textColourId, theme::secondary);
            label->setInterceptsMouseClicks(false, false);
        }
        for (int d : {1, 2, 4, 8, 16, 32, 64, 128})
            division.addItem(d == 1 ? "1" : "1/" + String(d), d);
        mode.addItemList({"Straight", "Triplet", "Dotted", "Swing"}, 1);
        filterLabel.setText("Filter", dontSendNotification);
        filterLabel.setFont(theme::font(11));
        filterLabel.setColour(Label::textColourId, theme::secondary);
        channel.setTitle("Filter");
        channel.setComponentID("midi-channel-filter");
        channel.addItem("Omni", 1);
        for (int i = 1; i <= 16; ++i)
            channel.addItem(String(i), i + 1);
        channel.setSelectedId(1, dontSendNotification);
        channel.onChange = [this] {
            canvas.filter = channel.getSelectedId() - 1;
            canvas.pruneSelection();
            canvas.repaint();
            refreshStaff();
            repaint();
        };
        configureZoomSlider(zoom, "timelineZoomAxis", "piano-time-zoom-slider", "Piano Roll zoom", 24, 360, 100);
        configureZoomSlider(noteHeight, "trackHeightAxis", "piano-note-height-slider", "Note height", 10, 42, 18);
        zoom.setSkewFactorFromMidPoint(std::sqrt(zoom.getMinimum() * zoom.getMaximum()));
        configureZoomMemory(zoomMemoryButton, zoom, zoomMemory, "fitTime", "piano-time-zoom-memory", "Toggle Piano Roll zoom");
        configureZoomMemory(heightMemoryButton, noteHeight, heightMemory, "fitTracks", "piano-note-height-memory", "Toggle note height");
        zoom.onValueChange = [this] {
            if (zoom.getValue() > zoom.getMinimum()) {
                zoomMemory.reset();
                zoomMemoryButton.setToggleState(false, dontSendNotification);
            }
            canvas.scale = zoom.getValue();
            canvas.updateRanges();
        };
        noteHeight.onValueChange = [this] {
            if (noteHeight.getValue() > noteHeight.getMinimum()) {
                heightMemory.reset();
                heightMemoryButton.setToggleState(false, dontSendNotification);
            }
            canvas.setKeyHeight(noteHeight.getValue());
        };
        swing.setRange(0, .95, .01);
        swing.setSliderStyle(Slider::LinearHorizontal);
        swing.setTextBoxStyle(Slider::NoTextBox, false, 0, 0);
        for (auto *selector : {&velocity, &creationVelocity}) {
            selector->setRange(1, 127, 1);
            selector->setValue(100, dontSendNotification);
            selector->setSliderStyle(Slider::IncDecButtons);
            selector->setTextBoxStyle(Slider::TextBoxLeft, false, 34, 22);
        }
        creationVelocity.setTitle("Create Velocity");
        creationVelocity.setTooltip(creationVelocity.getTitle());
        creationVelocity.setComponentID("piano-new-note-velocity");
        velocity.setComponentID("piano-selected-note-velocity");
        midiSnap.setComponentID(followGrid ? "midi-preview-snap" : "piano-roll-snap");
        midiSnap.setTitle("MIDI snapping");
        midiSnap.getProperties().set("icon", "magnet");
        midiSnap.setWantsKeyboardFocus(false);
        midiSnap.setColour(TextButton::buttonColourId, Colour(0xff343434));
        midiSnap.setColour(TextButton::buttonOnColourId, Colour(0xff343434));
        midiSnap.setColour(TextButton::textColourOnId, theme::green);
        midiSnap.setColour(TextButton::textColourOffId, theme::yellow);
        midiSnap.onClick = [this] {
            const auto result = appearance.setMIDISnapEnabled(!appearance.midiSnapEnabled());
            if (result.failed()) error(result.getErrorMessage());
            refreshMIDISnap();
        };
        refreshMIDISnap();
        division.onChange = [this] { changeGrid(); };
        mode.onChange = [this] { changeGrid(); };
        swing.onDragEnd = [this] { changeGrid(); };
        swing.onValueChange = [this] { updateSwingLabel(); };
        velocity.textFromValueFunction = [this](double value) {
            return mixedVelocity && int(value) == velocityReference ? String("-") : String(int(value));
        };
        velocity.valueFromTextFunction = [this](const String& input) -> double {
            const auto digits = input.trim();
            const int value = digits.getIntValue();
            if (!digits.containsOnly("0123456789") || value < 1 || value > 127) return velocity.getValue();
            if (mixedVelocity && value == int(velocity.getValue())) setSelectedVelocity(value);
            return value;
        };
        velocity.onValueChange = [this] { setSelectedVelocity(int(velocity.getValue())); };
        quantize.onClick = [this] { openQuantize(); };
        refresh();
        startTimerHz(20);
    }
    bool isInterestedInDragSource(const SourceDetails& source) override {
        return editable() && str(source.description,"type") == "catlive-midi-chord";
    }
    void itemDropped(const SourceDetails& source) override {
        if (!isInterestedInDragSource(source) || !pianoBounds().contains(source.localPosition)) return;
        const auto* chord = libraryChords::find(str(source.description,"name"));
        if (!chord || !timing || !session.song()) return;
        const auto cursor = session.transport().editPosition;
        if (cursor < clip->startTime || cursor >= clip->startTime + clip->duration) return;
        const auto meter = ClickProgram::meterAt(*session.song(),cursor);
        const auto barSeconds = 60. / meter.bpm * meter.beats * 4. / meter.unit;
        auto next = *clip->midi;
        const auto start = timing->sourceAt(cursor) * next.sourceBPM / 60.;
        const auto length = timing->sourceAt(cursor + barSeconds) * next.sourceBPM / 60. - start;
        std::set<ID> added;
        for (const auto& interval : list(get(*chord,"intervals"))) {
            jaras::MIDINote note{uuid(),start,length,48 + int(interval),int(creationVelocity.getValue()),std::max(1,canvas.filter)};
            added.insert(note.id);
            next.notes.push_back(note);
        }
        if (!added.empty() && commit(next)) {
            canvas.selected = std::move(added);
            canvas.repaint();
        }
    }
    struct PreviewGeometry { double left=0, pixelsPerSecond=1, topPitch=0, height=18; int keys=42, ruler=16; };
    PreviewGeometry previewGeometry;
    bool editsPreview() const { return followGrid && editable(); }
    int previewChannel() const { return channel.getSelectedId() - 1; }
    bool showsStaff() const { return staffEnabled; }
    void drawPreviewNotes(Graphics& g) { canvas.drawNotes(g, canvas.area()); }
    Component& previewInput() { return canvas; }
    MouseCursor previewCursor(juce::Point<float> point) const { return canvas.cursorAt(point); }
    bool hasPreviewNote(juce::Point<float> point) const { return canvas.noteAt(point) != nullptr; }
    juce::Rectangle<int> pianoBounds() const { return canvas.getBounds(); }
    void setPreviewZoom(double value) { zoom.setValue(value,sendNotificationSync); }
    void setPreviewHeight(double value) { noteHeight.setValue(value,sendNotificationSync); }
    double previewZoom() const { return zoom.getValue(); }
    double previewKeyHeight() const { return noteHeight.getValue(); }
    void setPreviewItem(const ID &id) {
        if (id == itemID && projectID == session.project().id) return;
        projectID = session.project().id;
        itemID = id;
        canvas.selected.clear();
        refresh();
    }
    const String& trackTitle() const { return trackName; }
    void resized() override {
        const bool compact = followGrid && getHeight() < 170;
        const int top = compact ? 0 : 5;
        const int rightTools = std::max(0, getWidth() - 10 - 189);
        heightMemoryButton.setBounds(rightTools, top, 24, 24);
        zoomMemoryButton.setBounds(rightTools + 24, top, 24, 24);
        noteHeight.setBounds(rightTools + 53, top, 68, 24);
        zoom.setBounds(noteHeight.getRight(), top, 68, 24);
        int x = 0;
        const auto place = [&](Component& control, int width) {
            control.setBounds(x, 0, width, 24);
            x += width + 6;
        };
        place(keysMode, 23);
        place(staffMode, 23);
        place(gridLabel, 40);
        place(division, 78);
        place(mode, 104);
        if (mode.getSelectedId() == 4) {
            place(swing, 82);
            place(swingPercent, 38);
        }
        place(quantize, 104);
        place(creationLabel, 100);
        place(creationVelocity, 78);
        editTools.setSize(x - 6, 24);
        editToolsViewport.setBounds(10, top, std::max(0, rightTools - 18), 30);
        const int gridTop = top + editToolsViewport.getHeight() + 3;
        const int footer = (followGrid ? 28 : 38) + (clip && clip->frozenMIDI.value_or(false) ? 22 : 0);
        canvas.setBounds(0, gridTop, getWidth(), std::max(0, getHeight() - gridTop - footer));
        if (staffEnabled) {
            staffViewport.setBounds(canvas.getBounds());
            staff.fit(std::max(1, staffViewport.getWidth() - staffViewport.getScrollBarThickness()), staffViewport.getHeight());
        }
        const int y = std::max(0, getHeight() - footer + (followGrid ? 2 : 4));
        velocity.setBounds(getWidth() - 172, y, 78, 24);
        const int left = velocity.getX() - 57;
        octaveUp.setBounds(left - 35, y, 32, 24);
        octaveDown.setBounds(left - 70, y, 32, 24);
        octaveLabel.setBounds(left - 122, y, 50, 24);
        pitchUp.setBounds(left - 148, y, 24, 24);
        pitchDown.setBounds(left - 175, y, 24, 24);
        pitchLabel.setBounds(left - 250, y, 74, 24);
        midiSnap.setBounds(left - 280, y, 24, 24);
        channel.setBounds(midiSnap.getX() - 70, y, 62, 24);
        filterLabel.setBounds(channel.getX() - 41, y, 38, 24);
    }
    void paint(Graphics &g) override {
        g.fillAll(theme::background);
        g.setColour(theme::secondary);
        g.drawHorizontalLine(canvas.getY() - 1, 0, (float)getWidth());
        const auto memoryBounds = heightMemoryButton.getBounds().getUnion(zoomMemoryButton.getBounds());
        const auto sliderBounds = noteHeight.getBounds().getUnion(zoom.getBounds());
        g.setColour(Colour(0xff4c4c4c)); g.fillRoundedRectangle(memoryBounds.toFloat(), 4.f);
        g.setColour(Colour(0xff343434)); g.fillRoundedRectangle(sliderBounds.toFloat(), 4.f);
        g.setColour(Colour(0xff393939)); g.drawVerticalLine(zoomMemoryButton.getX(), float(memoryBounds.getY()+1), float(memoryBounds.getBottom()-1));
        g.setColour(Colour(0xff242424)); g.drawVerticalLine(zoom.getX(), float(sliderBounds.getY()+1), float(sliderBounds.getBottom()-1));
        g.setColour(theme::secondary);
        g.setFont(theme::font(11));
        g.drawText("Shift: mover e redimensionar sem encaixe", 10, velocity.getY(),
                   std::max(0, filterLabel.getX() - 15), 24, Justification::centredLeft);
        g.drawText("Velocity", velocity.getX() - 56, velocity.getY(), 52, 24,
                   Justification::centredLeft);
        g.drawText(String(clip ? (int)clip->midi->notes.size() : 0) + " notas", getWidth() - 90,
                   velocity.getY(), 80, 24, Justification::centredRight);
        if (clip && clip->frozenMIDI.value_or(false))
            g.drawText("Item congelado: descongele antes de editar as notas.", 10, getHeight() - 25, getWidth() - 20, 20, Justification::centred);
    }
    bool keyPressed(const KeyPress &key) override {
        // Text fields own their editing history, even when it is empty.
        // Never let a declined text shortcut undo the project behind the field.
        if (dynamic_cast<TextEditor *>(Component::getCurrentlyFocusedComponent()))
            return retryEditorShortcut(key);
        return !staffEnabled && canvas.keyPressed(key);
    }

  private:
    const bool followGrid;
    Session &session;
    Appearance &appearance;
    ID itemID, projectID;
    String trackName;
    std::optional<jaras::AudioClip> clip;
    std::optional<ClipTempo> timing;
    std::vector<timelineGrid::Section> rulerSections;
    bool freePositioning(ModifierKeys modifiers) const {
        return !appearance.midiSnapEnabled() || modifiers.isShiftDown();
    }
    uint64 revision = ~uint64(0), velocityRevision = 0;
    std::set<ID> lastVelocitySelection;
    bool mixedVelocity = false;
    int velocityReference = 100;
    Label pitchLabel, octaveLabel;
    TextButton pitchDown{"-"}, pitchUp{"+"}, octaveDown{"-12"}, octaveUp{"+12"};
    void transposeNotes(int amount) {
        if (!editable() || !clip || !clip->midi) return;
        auto next = *clip->midi;
        bool changed = false;
        for (auto &note : next.notes) {
            if (!canvas.selected.empty() && !canvas.selected.count(note.id)) continue;
            const auto pitch = jlimit(0, 127, note.pitch + amount);
            if (pitch != note.pitch) { note.pitch = pitch; changed = true; }
        }
        if (changed) commit(next);
    }
    void setSelectedVelocity(int value) {
        if (!editable() || canvas.selected.empty()) return;
        auto next = *clip->midi;
        bool changed = false;
        for (auto& note : next.notes) {
            if (canvas.selected.count(note.id) && canvas.visible(note) && note.velocity != value) {
                note.velocity = value;
                changed = true;
            }
        }
        if (changed) commit(next);
    }
    std::function<void(String)> error;
    Component editTools;
    Viewport editToolsViewport;
    Label gridLabel, creationLabel, swingPercent, filterLabel;
    ShapeButton keysMode{"Piano Roll", theme::green, theme::green, theme::green};
    TextButton staffMode{String::charToString(0x1d11e)};
    MIDIStaffCanvas staff;
    Viewport staffViewport;
    bool staffEnabled = false;
    TextButton midiSnap;
    TextButton quantize{String::fromUTF8("Quantizar…")};
    TextButton heightMemoryButton, zoomMemoryButton;
    ComboBox division, mode, channel;
    ParameterSlider zoom, noteHeight, swing, velocity, creationVelocity;
    std::optional<double> zoomMemory, heightMemory;
    static void configureZoomSlider(Slider &slider, const char *axis, const char *id, const char *title,
                                    double minimum, double maximum, double initial) {
        slider.setComponentID(id);
        slider.setTitle(localization::translate(title));
        slider.setTooltip(slider.getTitle());
        slider.getProperties().set("zoomAxis", axis);
        slider.setRange(minimum, maximum, 0);
        slider.setValue(initial, dontSendNotification);
        slider.setSliderStyle(Slider::LinearHorizontal);
        slider.setTextBoxStyle(Slider::NoTextBox, false, 0, 0);
    }
    static void configureZoomMemory(TextButton &button, Slider &slider, std::optional<double> &memory,
                                    const char *icon, const char *id, const char *title) {
        button.setComponentID(id);
        button.setTitle(localization::translate(title));
        button.setTooltip(button.getTitle());
        button.getProperties().set("icon", icon);
        button.getProperties().set("iconSize", 15.f);
        button.getProperties().set("zoomSegment", true);
        button.onClick = [&button, &slider, &memory] {
            if (memory) {
                const double target = *memory;
                memory.reset();
                button.setToggleState(false, dontSendNotification);
                slider.setValue(target, sendNotificationSync);
            } else if (slider.getValue() > slider.getMinimum()) {
                memory = slider.getValue();
                button.setToggleState(true, dontSendNotification);
                slider.setValue(slider.getMinimum(), sendNotificationSync);
            }
        };
    }
    bool editable() const {
        return clip && (!followGrid || (clip->startTime <= session.transport().editPosition &&
                                        session.transport().editPosition < clip->startTime + clip->duration)) &&
               !clip->frozenMIDI.value_or(false) && !session.busy &&
               !session.transport().playing && !session.transport().subPlay.playing &&
               !session.audio.isRecording() && session.project().id == projectID;
    }
    void guarded(const std::function<void()> &work) {
        try {
            work();
        } catch (const std::exception &e) {
            error(String::fromUTF8(e.what()));
        }
    }
    bool commit(const jaras::MIDIItem &next) {
        if (!editable()) {
            refresh();
            return false;
        }
        bool applied = false;
        guarded([&] {
            if (session.revision != revision)
                throw std::runtime_error("O projeto mudou durante a edição. Tente novamente.");
            session.edit([&](jaras::Project &p) { midiEditing::replace(p, itemID, next); });
            applied = true;
        });
        refresh();
        return applied;
    }
    void updateSwingLabel() {
        swingPercent.setText(String(roundToInt(swing.getValue() * 100)) + "%", dontSendNotification);
    }
    void changeGrid() {
        if (!clip)
            return;
        auto next = *clip->midi;
        next.division = division.getSelectedId();
        next.mode =
            std::array<std::string, 4>{"straight", "triplet", "dotted",
                                       "swing"}[(size_t)jlimit(0, 3, mode.getSelectedId() - 1)];
        next.swing = swing.getValue();
        commit(next);
    }
    void setStaffMode(bool enabled) {
        if (staffEnabled == enabled) return;
        staffEnabled = enabled;
        canvas.setVisible(!enabled);
        staffViewport.setVisible(enabled);
        staffMode.setToggleState(enabled, dontSendNotification);
        keysMode.setColours(enabled ? theme::secondary : theme::green, theme::green, theme::green);
        refreshStaff();
        resized();
    }
    void refreshStaff() {
        if (!staffEnabled) return;
        const auto* song = session.song();
        const jaras::Track* track = nullptr;
        if (song && clip) {
            const auto found = std::find_if(song->tracks.begin(), song->tracks.end(), [&](const auto& candidate) {
                return std::any_of(candidate.clips.begin(), candidate.clips.end(), [&](const auto& item) { return item.id == clip->id; });
            });
            if (found != song->tracks.end()) track = &*found;
        }
        staff.setScore(song, track, clip ? &*clip : nullptr, previewChannel());
        staff.fit(std::max(1, staffViewport.getWidth() - staffViewport.getScrollBarThickness()), staffViewport.getHeight());
    }
    void refresh() {
        revision = session.revision;
        clip.reset();
        trackName.clear();
        if (!itemID.empty() && session.project().id == projectID)
            for (const auto &song : session.project().songs)
                for (const auto &track : song.tracks)
                    for (const auto &item : track.clips)
                        if (item.id == itemID && item.midi) {
                            clip = item;
                            trackName = text(track.name);
                        }
        if (clip) {
            if (!followGrid)
                if (auto *window = findParentComponentOfClass<DocumentWindow>(); window && window->getName() != trackName)
                    window->setName(trackName);
            const auto* song = session.song();
            timing.emplace(*clip, song);
            if (!followGrid && song)
                rulerSections = timelineGrid::rulerSections(*song, timelineGrid::scrollEnd(song));
            division.setSelectedId(clip->midi->division, dontSendNotification);
            mode.setSelectedId(clip->midi->mode == "triplet"  ? 2
                               : clip->midi->mode == "dotted" ? 3
                               : clip->midi->mode == "swing"  ? 4
                                                              : 1,
                               dontSendNotification);
            swing.setValue(clip->midi->swing, dontSendNotification);
        } else {
            timing.reset();
            rulerSections.clear();
        }
        swing.setVisible(mode.getSelectedId() == 4);
        swingPercent.setVisible(swing.isVisible());
        updateSwingLabel();
        canvas.sync();
        refreshStaff();
        resized();
        repaint();
    }
    void refreshMIDISnap() {
        const bool enabled = appearance.midiSnapEnabled();
        if (midiSnap.getToggleState() == enabled && midiSnap.getTooltip().isNotEmpty()) return;
        midiSnap.setToggleState(enabled, dontSendNotification);
        midiSnap.setTooltip(TRANS(enabled ? "Snap on — Shift temporarily disables snapping" : "Snap off — free positioning"));
    }
    void timerCallback() override {
        refreshMIDISnap();
        if (revision != session.revision && !canvas.dragging())
            refresh();
        const bool enabled = editable();
        for (auto *component : std::initializer_list<Component *>{&division, &mode, &swing,
                                                                  &quantize})
            component->setEnabled(enabled);
        if (followGrid) {
            creationVelocity.setEnabled(enabled);
            if (clip) canvas.followCursor();
        }
        for (auto *button : {&pitchDown, &pitchUp, &octaveDown, &octaveUp})
            button->setEnabled(enabled && clip && clip->midi && !clip->midi->notes.empty());
        velocity.setEnabled(enabled && !canvas.selected.empty());
        if (lastVelocitySelection != canvas.selected || velocityRevision != revision) {
            lastVelocitySelection = canvas.selected;
            velocityRevision = revision;
            std::optional<int> first;
            mixedVelocity = false;
            if (clip && !canvas.selected.empty()) {
                for (const auto& note : clip->midi->notes) if (canvas.selected.count(note.id)) {
                    if (!first) first = note.velocity;
                    else if (note.velocity != *first) { mixedVelocity = true; break; }
                }
            }
            velocityReference = first.value_or(100);
            velocity.setValue(velocityReference,dontSendNotification);
            velocity.updateText();
        }
        quantize.setEnabled(enabled && canvas.hasVisibleNotes());
        canvas.repaint();
    }
    void openQuantize() {
        if (!editable())
            return;
        class Options final : public Component {
          public:
            Options(std::function<void(double, bool)> apply) {
                addAndMakeVisible(strength);
                addAndMakeVisible(ends);
                addAndMakeVisible(ok);
                addAndMakeVisible(cancel);
                strength.setRange(0, 100, 1);
                strength.setValue(100, dontSendNotification);
                strength.setTextValueSuffix("%");
                strength.setSliderStyle(Slider::LinearHorizontal);
                strength.setTextBoxStyle(Slider::TextBoxRight, false, 50, 24);
                auto close = [this] {
                    if (auto *box = findParentComponentOfClass<CallOutBox>())
                        box->dismiss();
                };
                ok.onClick = [this, apply, close] {
                    apply(strength.getValue() / 100., ends.getToggleState());
                    close();
                };
                cancel.onClick = close;
                setSize(340, 160);
            }
            void paint(Graphics &g) override {
                g.setColour(Colours::white);
                g.setFont(theme::font(13, true));
                g.drawText("Quantizar notas selecionadas", 16, 8, 310, 28,
                           Justification::centredLeft);
            }
            void resized() override {
                strength.setBounds(16, 42, 308, 26);
                ends.setBounds(16, 78, 310, 26);
                cancel.setBounds(16, 120, 85, 26);
                ok.setBounds(239, 120, 85, 26);
            }

          private:
            ParameterSlider strength;
            ToggleButton ends{String::fromUTF8("Quantizar também o final das notas")};
            TextButton ok{localization::translate("Quantizar")}, cancel{localization::translate("Cancelar")};
        };
        const auto safe = SafePointer<MIDIEditorPanel>(this);
        CallOutBox::launchAsynchronously(
            std::make_unique<Options>([safe](double amount, bool ends) {
                if (!safe || !safe->clip)
                    return;
                auto next = *safe->clip->midi;
                auto chosen = safe->canvas.selected;
                if (chosen.empty())
                    for (const auto &note : next.notes)
                        if (safe->canvas.visible(note))
                            chosen.insert(note.id);
                midiEditing::quantize(next, chosen, amount, ends);
                safe->commit(next);
            }),
            quantize.getScreenBounds(), nullptr);
    }
    class Canvas final : public Component, private ScrollBar::Listener {
      public:
        explicit Canvas(MIDIEditorPanel &owner) : p(owner), horizontal(false), vertical(true) {
            setWantsKeyboardFocus(true);
            addAndMakeVisible(horizontal);
            addAndMakeVisible(vertical);
            horizontal.addListener(this);
            vertical.addListener(this);
        }
        double scale = 100;
        int filter = 0;
        std::set<ID> selected;
        bool dragging() const { return gesture != 0; }
        bool visible(const jaras::MIDINote &note) const {
            return filter == 0 || note.channel == filter;
        }
        bool hasVisibleNotes() const {
            return std::any_of(draft.notes.begin(), draft.notes.end(),
                               [this](const auto &note){ return visible(note); });
        }
        void pruneSelection() {
            std::set<ID> keep;
            for (const auto &note : draft.notes)
                if (visible(note) && selected.count(note.id))
                    keep.insert(note.id);
            selected = std::move(keep);
        }
        void sync() {
            gesture = 0;
            draft = p.clip ? *p.clip->midi : jaras::MIDIItem{};
            pruneSelection();
            if (!centred && getHeight() > 100) {
                int low = 127, high = 0;
                for (const auto &note : draft.notes) {
                    low = std::min(low, note.pitch);
                    high = std::max(high, note.pitch);
                }
                const double pitch = draft.notes.empty() ? 60. : (low + high) * .5;
                yOffset = std::max(0., (127.5 - pitch) * keyHeight - (getHeight() - 36) * .5);
                centred = true;
            }
            updateRanges();
        }
        void resized() override {
            horizontal.setBounds(64, getHeight() - 12, std::max(0, getWidth() - 76), 12);
            vertical.setBounds(getWidth() - 12, 24, 12, std::max(0, getHeight() - 36));
            if (!centred)
                sync();
            else
                updateRanges();
        }
        void setKeyHeight(double value) {
            const double center = std::max(0, getHeight() - 36) * .5;
            yOffset = (yOffset + center) * value / keyHeight - center;
            keyHeight = value;
            updateRanges();
        }
        void followCursor() {
            const auto position = cursorBeat();
            if (!std::isfinite(previousCursor) || position != previousCursor) {
                previousCursor = position;
                xOffset = position - horizontal.getCurrentRangeSize() / 2;
                updateRanges();
            }
        }
        void updateRanges() {
            double end = 16;
            if (p.clip && p.timing)
                end = p.timing->sourceAt(p.clip->startTime + p.clip->duration) * draft.sourceBPM / 60.;
            for (const auto &note : draft.notes)
                end = std::max(end, note.start + note.length);
            const double view = std::max(1, getWidth() - 76) / scale;
            const double padding = p.followGrid ? view / 2 : 0;
            horizontal.setRangeLimits(-padding, std::max(view - padding, end + 4 + padding));
            horizontal.setCurrentRange(xOffset, view);
            xOffset = horizontal.getCurrentRangeStart();
            vertical.setRangeLimits(0, 128 * keyHeight);
            vertical.setCurrentRange(yOffset, std::max(1, getHeight() - 36));
            yOffset = vertical.getCurrentRangeStart();
            repaint();
        }
        void drawNotes(Graphics& g, juce::Rectangle<int> content) {
                for (const auto &note : draft.notes)
                    if (visible(note)) {
                        auto r = noteRect(note);
                        if (!r.intersects(content.toFloat()))
                            continue;
                        g.setColour(theme::green.withAlpha(
                            selected.count(note.id) ? 1.f : .55f + note.velocity / 127.f * .25f));
                        g.fillRoundedRectangle(r, 2);
                        if (selected.count(note.id)) {
                            g.setColour(Colours::white);
                            g.drawRect(r.reduced(.5f), 1);
                        }
                        drawPianoNoteLabel(g,r,note.pitch,note.velocity);
                    }
            if (p.followGrid && gesture == 5) {
                g.setColour(theme::green.withAlpha(.18f)); g.fillRect(box);
            }
        }
        void paint(Graphics &g) override {
            g.fillAll(Colour(0xff242424));
            const auto content = area();
            std::vector<timelineGrid::Tick> marks;
            if (const auto* song = p.session.song(); p.timing && song) {
                const auto [start, end, pixelsPerSecond] = rulerExtent();
                const int divisions = song->timeSettings ? song->timeSettings->divisions : 4;
                marks = timelineGrid::ticks(p.rulerSections, divisions, std::max(0., start), end, pixelsPerSecond, true);
            }
            const auto tickX = [this](double time) {
                return x(p.timing->sourceAt(time) * draft.sourceBPM / 60.);
            };
            {
                Graphics::ScopedSaveState save(g);
                g.reduceClipRegion(content);
                for (int pitch = 0; pitch < 128; ++pitch) {
                    const auto y = rowY(pitch);
                    if (y > content.getBottom() || y + keyHeight < 24)
                        continue;
                    g.setColour(Colour(black(pitch) ? 0xff1b1b1b : 0xff252525));
                    g.fillRect(64.f, y, (float)content.getWidth(), (float)keyHeight);
                    g.setColour(Colour(pitch % 12 == 0 ? 0xff525252 : 0xff333333));
                    g.drawHorizontalLine((int)(y + keyHeight - 1), 64, (float)content.getRight());
                }
                for (const auto& tick : marks) {
                    if (!tick.drawsInGrid) continue;
                    g.setColour(theme::green.withAlpha(tick.primary ? .48f : .18f));
                    g.drawVerticalLine(roundToInt(tickX(tick.time)), 24, (float)content.getBottom());
                }
                if (p.clip && p.timing) {
                    const auto left = float(content.getX()), right = float(content.getRight());
                    const double end = p.timing->sourceAt(p.clip->startTime + p.clip->duration);
                    const auto itemLeft = jlimit(left, right, x(p.clip->sourceOffset * draft.sourceBPM / 60.));
                    const auto itemRight = jlimit(itemLeft, right, x(end * draft.sourceBPM / 60.));
                    g.setColour(Colours::white.withAlpha(.035f));
                    g.fillRect(itemLeft, 24.f, itemRight - itemLeft, (float)content.getHeight());
                    drawNotes(g, content);
                    g.setColour(Colours::black.withAlpha(.25f));
                    g.fillRect(left, 24.f, itemLeft - left, (float)content.getHeight());
                    g.fillRect(itemRight, 24.f, right - itemRight, (float)content.getHeight());
                    g.setColour(theme::green);
                    g.drawVerticalLine(roundToInt(x(cursorBeat())), 24, (float)content.getBottom());
                }
                if (gesture == 5) {
                    g.setColour(theme::green.withAlpha(.15f));
                    g.fillRect(box);
                    g.setColour(theme::green);
                    g.drawRect(box);
                }
            }
            g.setFont(theme::font(10));
            for (int pitch = 0; pitch < 128; ++pitch) {
                const float y = rowY(pitch);
                const float top = std::max(24.f, y);
                const float bottom = std::min((float)content.getBottom(), y + (float)keyHeight - 1);
                if (bottom <= top)
                    continue;
                g.setColour(Colour(black(pitch) ? 0xff191919 : 0xffc7c7c7));
                g.fillRect(0.f, top, 63.f, bottom - top);
                if (pitch % 12 == 0 && y >= 24 && keyHeight >= 13) {
                    g.setColour(Colours::black);
                    g.drawText("C" + String(pitch / 12 - 1), 30, (int)y, 30, (int)keyHeight,
                               Justification::centredLeft);
                }
            }
            g.setColour(Colour(0xff171717));
            g.fillRect(0, 0, getWidth(), 24);
            g.setColour(theme::green);
            for (const auto& tick : marks) {
                const int position = roundToInt(tickX(tick.time));
                g.setColour(theme::green.withAlpha(tick.primary ? .48f : .18f));
                g.drawVerticalLine(position, tick.primary ? 0.f : 19.f, 24.f);
                if (tick.label.isNotEmpty()) {
                    g.setColour(theme::green);
                    g.drawText(tick.label, position + 3, 2, 55, 20, Justification::centredLeft);
                }
            }
            g.setColour(theme::green);
            const float cursor = x(cursorBeat());
            if (p.timing && cursor >= 64 && cursor <= content.getRight()) {
                Path head;
                head.addTriangle(cursor-5, 0, cursor+5, 0, cursor, 7);
                g.fillPath(head);
            }
        }
        void mouseDown(const MouseEvent &e) override {
            if (!p.followGrid) grabKeyboardFocus();
            origin = e.position;
            original = draft;
            anchor.clear();
            moved = false;
            if (!p.followGrid && e.y < 24 && e.x >= 64 && e.mods.isLeftButtonDown() && p.clip && !p.session.busy) {
                gesture = 6;
                return;
            }
            if (!p.editable()) return;
            if (!area().contains(e.getPosition()))
                return;
            if (e.mods.isPopupMenu()) {
                gesture = 7;
                return;
            }
            for (auto it = draft.notes.rbegin(); it != draft.notes.rend(); ++it)
                if (visible(*it) && noteRect(*it).contains(e.position)) {
                    if (e.mods.isCtrlDown()) {
                        if (selected.count(it->id)) {
                            selected.erase(it->id);
                            gesture = 0;
                            repaint();
                            return;
                        }
                        selected.insert(it->id);
                    } else if (!selected.count(it->id))
                        selected = {it->id};
                    anchor = it->id;
                    const auto r = noteRect(*it);
                    const float edge = std::min(6.f, r.getWidth() / 3);
                    gesture = e.x <= r.getX() + edge ? 2 : e.x >= r.getRight() - edge ? 3 : 1;
                    repaint();
                    return;
                }
            if (!e.mods.isLeftButtonDown() || e.getNumberOfClicks() != 2) {
                selected.clear();
                gesture = 5;
                box = {};
                repaint();
                return;
            }
            if (p.followGrid && p.clip) {
                const auto& v = p.previewGeometry;
                const double when = v.left+(e.x-v.keys)/v.pixelsPerSecond;
                if (when < p.clip->startTime || when >= p.clip->startTime+p.clip->duration) return;
            }
            jaras::MIDINote note{uuid(),
                                 midiEditing::snap(draft, beatAt(e.x), p.freePositioning(e.mods)),
                                 midiEditing::step(draft),
                                 pitchAt(e.y),
                                 (int)p.creationVelocity.getValue(),
                                 std::max(1, filter)};
            draft.notes.push_back(note);
            selected = {note.id};
            anchor = note.id;
            gesture = 4;
            repaint();
        }
        void mouseDrag(const MouseEvent &e) override {
            if (!gesture)
                return;
            moved = moved || e.getDistanceFromDragStart() > 3;
            if (gesture == 6 || (gesture == 7 && !moved))
                return;
            if (gesture == 7) gesture = 5;
            if (!p.editable()) {
                cancel();
                return;
            }
            if (gesture == 5) {
                box = juce::Rectangle<float>::leftTopRightBottom(
                    std::min(origin.x, e.position.x), std::min(origin.y, e.position.y),
                    std::max(origin.x, e.position.x), std::max(origin.y, e.position.y));
                selected.clear();
                for (const auto &note : draft.notes)
                    if (visible(note) && box.intersects(noteRect(note)))
                        selected.insert(note.id);
            } else if (gesture == 4) {
                auto &note = draft.notes.back();
                note.length = std::max(midiEditing::minimum,
                                       midiEditing::snap(draft, beatAt(e.x), p.freePositioning(e.mods)) -
                                           note.start);
                note.pitch = pitchAt(e.y);
            } else {
                draft = original;
                auto found = std::find_if(original.notes.begin(), original.notes.end(),
                                          [&](const auto &n) { return n.id == anchor; });
                if (found == original.notes.end())
                    return;
                const double base = found->start + (gesture == 3 ? found->length : 0);
                const double delta = midiEditing::snap(draft, base + (p.followGrid ? beatAt(e.x)-beatAt(origin.x) : (e.x-origin.x)/scale),
                                                       p.freePositioning(e.mods)) -
                                     base;
                midiEditing::transform(draft, selected, delta, pitchAt(e.y) - pitchAt(origin.y),
                                       gesture == 2   ? -1
                                       : gesture == 3 ? 1
                                                      : 0);
            }
            repaint();
            p.repaint();
        }
        void mouseUp(const MouseEvent &e) override {
            const int kind = gesture;
            gesture = 0;
            box = {};
            if (kind == 7 && p.editable()) {
                showNoteMenu(e);
            } else if (kind == 6 && !moved && p.clip && p.timing && !p.session.busy &&
                e.y >= 0 && e.y < 24 && e.x >= 64) {
                const double source = beatAt(e.x) * 60. / draft.sourceBPM;
                double time = p.timing->timeAt(source, false);
                if (const auto* song = p.session.song()) {
                    time = timelineGrid::snapCursor(time, *song, rulerExtent()[2], p.freePositioning(e.mods), &p.rulerSections);
                }
                time = jlimit(p.clip->startTime, p.clip->startTime + p.clip->duration, time);
                p.guarded([&] { p.session.command(p.session.transport().playing ? jaras::CommandKind::seek
                                                                              : jaras::CommandKind::editSeek, {}, time); });
            } else if (kind >= 1 && kind <= 4) {
                bool changed = draft.notes.size() != original.notes.size();
                if (!changed)
                    for (size_t i = 0; i < draft.notes.size(); ++i)
                        if (!midiEditing::equal(draft.notes[i], original.notes[i])) {
                            changed = true;
                            break;
                        }
                if (changed)
                    p.commit(draft);
            }
            repaint();
            p.repaint();
        }
        void showNoteMenu(const MouseEvent &event) {
            PopupMenu menu;
            auto targets = selected;
            const auto start = midiEditing::snap(draft, beatAt(event.position.x), p.freePositioning(event.mods));
            if (const auto* note = noteAt(event.position)) {
                if (!targets.count(note->id)) targets = {note->id};
                selected = targets;
                menu.addItem(1, "Copy");
                menu.addItem(2, "Cut");
                menu.addSeparator();
                PopupMenu velocities, channels;
                for (int value = 1; value <= 127; ++value) velocities.addItem(100 + value, String(value));
                for (int value = 1; value <= 16; ++value) channels.addItem(300 + value, String(value));
                menu.addSubMenu("Velocity", velocities);
                menu.addSubMenu("Channel", channels);
            } else {
                if (clipboard.empty() || (p.followGrid && p.timing && p.clip &&
                    (start < p.clip->sourceOffset * draft.sourceBPM / 60. ||
                     start >= p.timing->sourceAt(p.clip->startTime + p.clip->duration) * draft.sourceBPM / 60.))) return;
                menu.addItem(3, "Paste");
            }
            const auto panel = SafePointer<MIDIEditorPanel>(&p);
            menu.showMenuAsync(PopupMenu::Options().withTargetScreenArea({event.getScreenX(), event.getScreenY(), 1, 1}),
                [panel, targets = std::move(targets), start, item = p.itemID, project = p.projectID,
                 revision = p.revision](int action) {
                    if (!panel || action == 0 || !panel->editable() || panel->itemID != item ||
                        panel->projectID != project || panel->session.revision != revision) return;
                    auto& canvas = panel->canvas;
                    if (action == 1 || action == 2) canvas.copySelection(targets, action == 2);
                    else if (action == 3) canvas.pasteNotes(start);
                    else canvas.setSelectionValue(targets, action >= 300, action >= 300 ? action - 300 : action - 100);
                });
        }
        void copySelection(const std::set<ID>& targets, bool cut) {
            std::vector<jaras::MIDINote> notes;
            for (const auto& note : draft.notes) if (visible(note) && targets.count(note.id)) notes.push_back(note);
            if (notes.empty()) return;
            clipboard = std::move(notes);
            if (!cut) return;
            auto next = draft;
            next.notes.erase(std::remove_if(next.notes.begin(), next.notes.end(), [&](const auto& note) {
                return visible(note) && targets.count(note.id);
            }), next.notes.end());
            if (p.commit(next)) selected.clear();
        }
        void pasteNotes(double start) {
            if (clipboard.empty()) return;
            const auto first = std::min_element(clipboard.begin(), clipboard.end(),
                [](const auto& a, const auto& b) { return a.start < b.start; })->start;
            auto next = draft;
            std::set<ID> inserted;
            for (auto note : clipboard) {
                note.id = uuid();
                note.start = std::max(0., start) + (note.start - first);
                if (visible(note)) inserted.insert(note.id);
                next.notes.push_back(std::move(note));
            }
            if (p.commit(next)) { selected = std::move(inserted); repaint(); }
        }
        void setSelectionValue(const std::set<ID>& ids, bool channel, int value) {
            auto next = draft;
            bool changed = false;
            for (auto& note : next.notes) {
                if (!visible(note) || !ids.count(note.id)) continue;
                auto& field = channel ? note.channel : note.velocity;
                changed = changed || field != value;
                field = value;
            }
            if (changed && p.commit(next)) pruneSelection();
        }
        const jaras::MIDINote* noteAt(juce::Point<float> point) const {
            for (auto it = draft.notes.rbegin(); it != draft.notes.rend(); ++it)
                if (visible(*it) && noteRect(*it).contains(point)) return &*it;
            return nullptr;
        }
        MouseCursor cursorAt(juce::Point<float> point) const {
            const int keys = p.followGrid ? p.previewGeometry.keys : 64;
            const int ruler = p.followGrid ? p.previewGeometry.ruler : 24;
            if (point.x < keys) return MouseCursor::NormalCursor;
            if (point.y < ruler) return MouseCursor::PointingHandCursor;
            if (!p.editable()) return MouseCursor::NormalCursor;
            if (const auto* note = noteAt(point)) {
                const auto rect = noteRect(*note);
                const float edge = std::min(6.f, rect.getWidth() / 3);
                return point.x <= rect.getX() + edge || point.x >= rect.getRight() - edge
                    ? MouseCursor::LeftRightResizeCursor : MouseCursor::DraggingHandCursor;
            }
            return MouseCursor::CrosshairCursor;
        }
        void mouseMove(const MouseEvent &event) override { setMouseCursor(cursorAt(event.position)); }
        void mouseExit(const MouseEvent &) override { setMouseCursor(MouseCursor::NormalCursor); }
        void mouseWheelMove(const MouseEvent &e, const MouseWheelDetails &d) override {
            if (e.mods.isAltDown()) {
                vertical.setCurrentRangeStart(yOffset - d.deltaY * 300);
            } else if (e.mods.isCtrlDown()) {
                if (!d.isInertial) p.setPreviewHeight(keyHeight * std::pow(1.3,d.deltaY * 4));
            } else if (e.mods.isShiftDown() || e.mods.isLeftButtonDown() || std::abs(d.deltaX) > std::abs(d.deltaY)) {
                const auto delta = std::abs(d.deltaX) > std::abs(d.deltaY) ? d.deltaX : d.deltaY;
                horizontal.setCurrentRangeStart(xOffset - delta * 500 / scale);
            } else if (!d.isInertial && d.deltaY != 0) {
                const auto anchor = beatAt(std::max(64, e.x));
                p.zoom.setValue(scale * std::pow(1.3, d.deltaY * 4), sendNotificationSync);
                horizontal.setCurrentRangeStart(anchor - std::max(0, e.x - 64) / scale, sendNotificationSync);
            }
        }
        bool keyPressed(const KeyPress &key) override {
            if (!p.editable())
                return false;
            const int code = key.getKeyCode();
            if (code == KeyPress::escapeKey && gesture) {
                cancel();
                return true;
            }
            if (key.getModifiers().isCtrlDown() && !key.getModifiers().isAltDown() &&
                !key.getModifiers().isShiftDown() && (code == 'A' || code == 'a' || code == 1)) {
                selected.clear();
                for (const auto &note : draft.notes)
                    if (visible(note))
                        selected.insert(note.id);
                repaint();
                return true;
            }
            if (key.getModifiers().isCtrlDown() && !key.getModifiers().isAltDown() &&
                (code == 'Z' || code == 'z' || code == 26)) {
                cancel();
                p.guarded([&] {
                    if (key.getModifiers().isShiftDown())
                        p.session.redo();
                    else
                        p.session.undo();
                });
                p.refresh();
                return true;
            }
            if (key.getModifiers().isCtrlDown() && !key.getModifiers().isAltDown() && !key.getModifiers().isShiftDown()) {
                if (code == 'C' || code == 'c' || code == 3) { copySelection(selected, false); return true; }
                if (code == 'X' || code == 'x' || code == 24) { copySelection(selected, true); return true; }
                if (code == 'V' || code == 'v' || code == 22) {
                    const double start = p.clip->sourceOffset * draft.sourceBPM / 60.;
                    pasteNotes(midiEditing::snap(draft, std::max(start, cursorBeat()), p.freePositioning(key.getModifiers())));
                    return true;
                }
            }
            if (code == KeyPress::deleteKey || code == KeyPress::backspaceKey) {
                if (selected.empty())
                    return true;
                auto next = draft;
                next.notes.erase(std::remove_if(next.notes.begin(), next.notes.end(),
                                                [&](const auto &n) {
                                                    return visible(n) && selected.count(n.id);
                                                }),
                                 next.notes.end());
                p.commit(next);
                return true;
            }
            return false;
        }

      private:
        MIDIEditorPanel &p;
        inline static std::vector<jaras::MIDINote> clipboard;
        ScrollBar horizontal, vertical;
        double xOffset = 0, yOffset = 0, keyHeight = 18;
        bool centred = false, moved = false;
        int gesture = 0;
        ID anchor;
        jaras::MIDIItem draft, original;
        Point<float> origin;
        juce::Rectangle<float> box;
        double previousCursor = std::numeric_limits<double>::quiet_NaN();
        double cursorBeat() const {
            return p.timing ? p.timing->sourceAt(p.session.transport().playing || p.session.transport().paused
                                                  ? p.session.transport().position
                                                  : p.session.transport().editPosition) * draft.sourceBPM / 60. : 0;
        }
      public:
        juce::Rectangle<int> area() const {
            if (p.followGrid) {
                const auto& v=p.previewGeometry;
                return {v.keys,v.ruler,std::max(0,getWidth()-v.keys-13),std::max(0,getHeight()-v.ruler-13)};
            }
            return {64,24,std::max(0,getWidth()-76),std::max(0,getHeight()-36)};
        }
      private:
        std::array<double, 3> rulerExtent() const {
            const auto bounds = area();
            const double start = p.timing->timeAt(beatAt(bounds.getX()) * 60. / draft.sourceBPM, false);
            const double end = p.timing->timeAt(beatAt(bounds.getRight()) * 60. / draft.sourceBPM, false);
            return {start, end, std::max(1, bounds.getWidth()) / std::max(1e-9, end - start)};
        }
        float x(double beat) const {
            if (p.followGrid && p.timing) {
                const auto& v=p.previewGeometry;
                return float(v.keys+(p.timing->timeAt(beat*60/draft.sourceBPM,false)-v.left)*v.pixelsPerSecond);
            }
            return float(64+(beat-xOffset)*scale);
        }
        float rowY(int pitch) const {
            const auto& v=p.previewGeometry;
            return p.followGrid ? float(v.ruler+(127-pitch-v.topPitch)*v.height) : float(24+(127-pitch)*keyHeight-yOffset);
        }
        double beatAt(double pos) const {
            if (p.followGrid && p.timing) {
                const auto& v=p.previewGeometry;
                return std::max(0.,p.timing->sourceAt(v.left+(pos-v.keys)/v.pixelsPerSecond)*draft.sourceBPM/60);
            }
            return std::max(0.,xOffset+(pos-64)/scale);
        }
        int pitchAt(double y) const {
            const auto& v=p.previewGeometry;
            const double row=p.followGrid ? (y-v.ruler)/v.height+v.topPitch : (y-24+yOffset)/keyHeight;
            return jlimit(0,127,127-int(std::floor(row)));
        }
        static bool black(int pitch) {
            const int key = pitch % 12;
            return key == 1 || key == 3 || key == 6 || key == 8 || key == 10;
        }
        juce::Rectangle<float> noteRect(const jaras::MIDINote &note) const {
            return {x(note.start), rowY(note.pitch) + 1, std::max(2.f,x(note.start+note.length)-x(note.start)),
                    (float)keyHeight - 2};
        }
        void scrollBarMoved(ScrollBar *bar, double value) override {
            if (bar == &horizontal)
                xOffset = value;
            else
                yOffset = value;
            repaint();
        }
        void cancel() {
            gesture = 0;
            p.refresh();
        }
    } canvas;
};
} // namespace catlive
