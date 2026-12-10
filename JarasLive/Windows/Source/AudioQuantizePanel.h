#pragma once
#include "AudioQuantize.h"
#include "Appearance.h"
#include "Localization.h"
#include "MediaPath.h"
#include "ProjectCodec.h"
#include "Session.h"
#include "TimelineMovementLock.h"
#include "../../Core/ProjectSync/ProjectSync.hpp"

namespace catlive {
// Quantize: place the hits of selected audio items on the grid, the way the
// MIDI Preview quantizes notes (AudioQuantizePanel.swift on the Mac). Items
// move by their first hit and stretch with elastic points for the others;
// cutting at the hits is optional. It opens where the MIDI Preview docks, or
// in its own window.
class AudioQuantizePanel final : public Component, private Timer {
  public:
    // selection gives the grid's selected items; select makes items the grid's
    // selection, so every piece of a cut stays selected.
    AudioQuantizePanel(Session &value, Appearance &style, std::function<std::set<ID>()> selection,
                       std::function<void(const std::set<ID> &)> select, std::function<void(String)> failure)
        : session(value), appearance(style), selected(std::move(selection)), selectItems(std::move(select)),
          error(std::move(failure)), canvas(*this) {
        setComponentID("audio-quantize");
        setTitle("Quantize");
        loadSettings();
        toolsViewport.setViewedComponent(&tools, false);
        toolsViewport.setScrollBarsShown(false, true);
        toolsViewport.setScrollBarThickness(5);
        for (Component *control : std::initializer_list<Component *>{&toolsViewport, &dockButton, &fitButton, &zoom})
            addAndMakeVisible(control);
        addChildComponent(canvas);
        for (Component *control : std::initializer_list<Component *>{&trackLabel, &gridLabel, &division, &mode,
                 &swing, &swingPercent, &strengthLabel, &strength, &strengthPercent, &sensitivityLabel,
                 &sensitivity, &gapLabel, &gap, &detectButton, &clearButton, &cutButton, &quantizeButton})
            tools.addAndMakeVisible(control);
        trackLabel.setComponentID("audio-quantize-track");
        trackLabel.setFont(theme::font(13, true));
        trackLabel.setColour(Label::textColourId, Colours::white);
        trackLabel.setInterceptsMouseClicks(false, false);
        gridLabel.setText(localization::translate("Quantize grid"), dontSendNotification);
        strengthLabel.setText(localization::translate("Quantize strength"), dontSendNotification);
        sensitivityLabel.setText(localization::translate("Transient sensitivity"), dontSendNotification);
        gapLabel.setText(localization::translate("Minimum cut gap"), dontSendNotification);
        for (auto *label : {&gridLabel, &strengthLabel, &sensitivityLabel, &gapLabel, &swingPercent, &strengthPercent}) {
            label->setFont(theme::font(13));
            label->setColour(Label::textColourId, theme::secondary);
            label->setInterceptsMouseClicks(false, false);
        }
        for (const int value : audioQuantize::Grid::divisions)
            division.addItem(value == 1 ? "1" : "1/" + String(value), value);
        division.setSelectedId(grid.division, dontSendNotification);
        division.setTitle(gridLabel.getText());
        division.onChange = [this] {
            grid.division = division.getSelectedId() > 0 ? division.getSelectedId() : 16;
            save("jaras.audioQuantize.division", grid.division);
            canvas.repaint();
        };
        mode.addItemList({"Straight", "Triplet", "Dotted", "Swing"}, 1);
        mode.setSelectedId(grid.mode + 1, dontSendNotification);
        mode.onChange = [this] {
            grid.mode = jlimit(0, 3, mode.getSelectedId() - 1);
            static constexpr const char *names[] = {"straight", "triplet", "dotted", "swing"};
            save("jaras.audioQuantize.mode", names[grid.mode]);
            layoutTools();
            canvas.repaint();
        };
        for (auto *slider : {&swing, &strength, &sensitivity}) {
            slider->setSliderStyle(Slider::LinearHorizontal);
            slider->setTextBoxStyle(Slider::NoTextBox, false, 0, 0);
        }
        swing.setRange(0, .95, .01);
        swing.setValue(grid.swing, dontSendNotification);
        swing.setTitle("Swing");
        swing.onValueChange = [this] {
            grid.swing = swing.getValue();
            refreshLabels();
            canvas.repaint();
        };
        swing.onDragEnd = [this] { save("jaras.audioQuantize.swing", grid.swing); };
        strength.setRange(0, 1, .01);
        strength.setValue(strengthValue, dontSendNotification);
        strength.setTitle(strengthLabel.getText());
        strength.setComponentID("audio-quantize-strength");
        strength.onValueChange = [this] {
            strengthValue = strength.getValue();
            refreshLabels();
            canvas.repaint();
        };
        strength.onDragEnd = [this] { save("jaras.audioQuantize.strength", strengthValue); };
        sensitivity.setRange(0, 1, .01);
        sensitivity.setValue(sensitivityValue, dontSendNotification);
        sensitivity.setTitle(sensitivityLabel.getText());
        sensitivity.setTooltip(localization::translate("Higher finds softer hits"));
        sensitivity.setComponentID("audio-quantize-sensitivity");
        sensitivity.onValueChange = [this] {
            sensitivityValue = sensitivity.getValue();
            detect();
        };
        sensitivity.onDragEnd = [this] { save("jaras.audioQuantize.sensitivity", sensitivityValue); };
        gap.setSliderStyle(Slider::IncDecButtons);
        gap.setTextBoxStyle(Slider::TextBoxLeft, false, 58, 22);
        gap.setRange(20, 500, 10);
        gap.setTextValueSuffix(" ms");
        gap.setValue(gapMilliseconds, dontSendNotification);
        gap.setTitle(gapLabel.getText());
        gap.setTooltip(localization::translate("Smallest distance between two cuts, so nothing is cut too short"));
        gap.setComponentID("audio-quantize-gap");
        gap.onValueChange = [this] {
            gapMilliseconds = gap.getValue();
            save("jaras.audioQuantize.gap", gapMilliseconds);
            detect();
        };
        detectButton.setButtonText(localization::translate("Detect transients"));
        detectButton.setTooltip(localization::translate("Redo the automatic cuts at the transients"));
        detectButton.onClick = [this] { detect(); };
        clearButton.setButtonText(localization::translate("Clear transients"));
        clearButton.onClick = [this] { setMarkers({}); };
        cutButton.setButtonText(localization::translate("Cut at transients"));
        cutButton.setTooltip(localization::translate("Cut the items before each transient"));
        cutButton.setComponentID("audio-quantize-cut");
        cutButton.onClick = [this] { cut(); };
        quantizeButton.setButtonText(localization::translate("Quantize items"));
        quantizeButton.setComponentID("audio-quantize-apply");
        quantizeButton.onClick = [this] { apply(); };
        for (auto *button : {&detectButton, &clearButton, &cutButton, &quantizeButton})
            button->setWantsKeyboardFocus(false);
        dockButton.setComponentID("audio-quantize-dock");
        dockButton.setWantsKeyboardFocus(false);
        dockButton.onClick = [this] { if (toggleDock) toggleDock(); };
        fitButton.getProperties().set("icon", "fitTime");
        fitButton.getProperties().set("iconSize", 15.f);
        fitButton.setTitle(localization::translate("Show every selected item"));
        fitButton.setTooltip(fitButton.getTitle());
        fitButton.setWantsKeyboardFocus(false);
        fitButton.onClick = [this] {
            canvas.fitted = false;
            canvas.fit();
        };
        zoom.setComponentID("audio-quantize-zoom");
        zoom.setTitle(localization::translate("Quantize zoom"));
        zoom.setTooltip(zoom.getTitle());
        zoom.getProperties().set("zoomAxis", "timelineZoomAxis");
        zoom.setSliderStyle(Slider::LinearHorizontal);
        zoom.setTextBoxStyle(Slider::NoTextBox, false, 0, 0);
        zoom.setRange(std::log(minimumZoom), std::log(maximumZoom), 0);
        zoom.setValue(std::log(canvas.pixelsPerSecond), dontSendNotification);
        zoom.onValueChange = [this] { canvas.zoomTo(std::exp(zoom.getValue()), float(canvas.getWidth()) / 2); };
        setDetached(false);
        refreshLabels();
        // Nothing is loaded yet: the edits stay off until the audio is read.
        refreshControls();
        startTimerHz(30);
    }
    ~AudioQuantizePanel() override { cancelLoading(); }

    std::function<void()> toggleDock;
    void setDetached(bool value) {
        detached = value;
        dockButton.detached = value;
        dockButton.setTitle(localization::translate(value ? "Dock Quantize" : "Undock Quantize"));
        dockButton.setTooltip(dockButton.getTitle());
        dockButton.repaint();
    }
    // S cuts the selected items at the edit cursor and the grid then selects
    // only the right halves; while the Quantize is open it keeps every piece.
    std::set<ID> selectionAfterSplit(const std::set<ID> &rightItems) const {
        if (!isShowing() || rightItems.empty() || items.empty() || trackID.empty()) return rightItems;
        if (std::any_of(rightItems.begin(), rightItems.end(), [&](const ID &id) { return items.count(id) != 0; }))
            return rightItems;
        const auto *song = session.song();
        const auto track = song ? std::find_if(song->tracks.begin(), song->tracks.end(),
                                               [&](const auto &row) { return row.id == trackID; })
                                : std::vector<jaras::Track>::const_iterator{};
        if (!song || track == song->tracks.end()) return rightItems;
        for (const auto &id : rightItems)
            if (std::none_of(track->clips.begin(), track->clips.end(), [&](const auto &clip) { return clip.id == id; }))
                return rightItems;
        auto all = items;
        all.insert(rightItems.begin(), rightItems.end());
        return all;
    }

    void resized() override {
        const int top = 6;
        const int right = getWidth() - 10;
        zoom.setBounds(right - 90, top, 90, 24);
        fitButton.setBounds(zoom.getX() - 29, top, 24, 24);
        dockButton.setVisible(toggleDock != nullptr);
        dockButton.setBounds(fitButton.getX() - 37, top, 32, 24);
        const int toolsRight = (dockButton.isVisible() ? dockButton.getX() : fitButton.getX()) - 10;
        layoutTools();
        toolsViewport.setBounds(10, top, std::max(0, toolsRight - 10), 30);
        canvas.setBounds(contentBounds());
    }
    void paint(Graphics &g) override {
        g.fillAll(theme::background);
        const auto content = contentBounds();
        g.setColour(theme::line);
        g.drawHorizontalLine(content.getY() - 1, 0, float(getWidth()));
        if (status == Status::message) {
            g.setColour(theme::secondary);
            g.setFont(theme::font(12));
            g.drawFittedText(statusText, content.reduced(16, 8), Justification::centred, 2);
        } else if (status == Status::loading) {
            getLookAndFeel().drawSpinningWaitAnimation(g, theme::secondary, content.getCentreX() - 10,
                                                       content.getCentreY() - 10, 20, 20);
        }
        const auto footer = getLocalBounds().withTop(content.getBottom()).reduced(10, 0);
        g.setFont(theme::font(11));
        g.setColour(theme::secondary);
        int count = 0;
        if (status == Status::ready) {
            const auto counted = String((int)markers.size()) + " " + localization::translate("transients");
            count = int(std::ceil(GlyphArrangement::getStringWidth(theme::font(11), counted))) + 4;
            g.drawText(counted, footer.withTrimmedLeft(std::max(0, footer.getWidth() - count)), Justification::centredRight, false);
        }
        g.drawText(localization::translate("Click places the cursor · S cuts at the cursor · double click adds or "
                                           "removes a marker · drag a marker · wheel zooms"),
                   footer.withTrimmedRight(count + 10), Justification::centredLeft, true);
    }

  private:
    enum class Status { idle, message, loading, ready };
    struct Region {
        double start = 0, end = 0;
        bool contains(double time) const { return time >= start && time <= end; }
    };
    // What a loaded item depends on; any change reads the items again.
    struct Key {
        ID id;
        double start, duration, offset, rate, scale;
        std::vector<jaras::ElasticPoint> elastic;
        std::string path;
        bool operator==(const Key &other) const {
            return id == other.id && start == other.start && duration == other.duration && offset == other.offset &&
                   rate == other.rate && scale == other.scale && elastic == other.elastic && path == other.path;
        }
        bool operator!=(const Key &other) const { return !(*this == other); }
    };
    struct Input { ID item; std::vector<ClipTempo::Span> spans; File file; };
    struct Loading {
        std::atomic<bool> cancelled{false}, finished{false};
        bool keepMarkers = false;
        std::vector<audioQuantize::Source> sources;
        String failure;
    };
    static constexpr double minimumZoom = 8, maximumZoom = 4000;
    static constexpr int toolbarHeight = 37, footerHeight = 22;

    // Docks into the toolbar: its arrow points out of the dock when docked
    // and down into it when the panel has its own window.
    class DockButton final : public Button {
      public:
        DockButton() : Button("Dock") {}
        bool detached = false;
        void paintButton(Graphics &g, bool over, bool down) override {
            const auto box = getLocalBounds().toFloat();
            g.setColour(Colour(0xff454545).brighter(down ? .2f : over ? .1f : 0.f));
            g.fillRoundedRectangle(box, 4.f);
            g.setColour(Colours::white);
            const auto c = box.getCentre();
            Path path;
            if (detached) {
                path.startNewSubPath(c.x, c.y - 6);
                path.lineTo(c.x, c.y + 3);
                path.startNewSubPath(c.x - 4, c.y - 1);
                path.lineTo(c.x, c.y + 3);
                path.lineTo(c.x + 4, c.y - 1);
                path.startNewSubPath(c.x - 6, c.y + 6);
                path.lineTo(c.x + 6, c.y + 6);
            } else {
                path.addRoundedRectangle(c.x - 6, c.y - 5, 11, 11, 2);
                path.startNewSubPath(c.x - 1, c.y + 1);
                path.lineTo(c.x + 7, c.y - 7);
                path.startNewSubPath(c.x + 2, c.y - 7);
                path.lineTo(c.x + 7, c.y - 7);
                path.lineTo(c.x + 7, c.y - 2);
            }
            g.strokePath(path, PathStrokeType(1.6f, PathStrokeType::curved, PathStrokeType::rounded));
        }
    };

    class Canvas final : public Component {
      public:
        explicit Canvas(AudioQuantizePanel &owner) : p(owner) {
            setWantsKeyboardFocus(true);
            setOpaque(true);
            setComponentID("audio-quantize-canvas");
        }
        double left = 0, pixelsPerSecond = 120;
        bool fitted = false;

        void fit() {
            const int width = getWidth();
            if (fitted || p.regions.empty() || width <= 40) return;
            double first = p.regions.front().start, last = p.regions.front().end;
            for (const auto &region : p.regions) {
                first = std::min(first, region.start);
                last = std::max(last, region.end);
            }
            const double span = std::max(.25, last - first);
            pixelsPerSecond = jlimit(minimumZoom, maximumZoom, double(width - 40) / span);
            left = first - 20 / pixelsPerSecond;
            fitted = true;
            changed();
        }
        void zoomTo(double value, float anchor) {
            const double next = jlimit(minimumZoom, maximumZoom, value);
            const double anchorTime = time(anchor);
            pixelsPerSecond = next;
            left = anchorTime - double(anchor) / next;
            changed();
        }
        // Both cursors follow the transport on their own, like the grid's.
        void followTransport() {
            const auto transport = p.session.presentationTransport();
            const double cursor = p.session.transport().editPosition;
            const std::optional<double> head = transport.playing ? std::optional<double>(transport.position) : std::nullopt;
            if (cursor == shownCursor && head == shownPlayhead) return;
            shownCursor = cursor;
            shownPlayhead = head;
            repaint();
        }
        void cancelDrag() {
            if (dragged < 0) return;
            dragged = -1;
            dragMarkers.clear();
            repaint();
        }
        void resized() override { fit(); }

        void paint(Graphics &g) override {
            const float width = float(getWidth()), height = float(getHeight());
            g.fillAll(Colour(0xff242424));
            g.setColour(Colour(0xff1b1b1b));
            g.fillRect(0.f, 0.f, width, ruler);
            const float laneTop = ruler + 6, laneHeight = std::max(10.f, height - ruler - 12);
            const float middle = laneTop + laneHeight / 2;
            const double end = visibleEnd();
            // Selected items.
            g.setColour(Colour(0xff33455c));
            for (const auto &region : p.regions)
                if (region.end > left && region.start < end) {
                    const float from = std::max(-4.f, x(region.start)), to = std::min(width + 4, x(region.end));
                    g.fillRoundedRectangle(from, laneTop, std::max(1.f, to - from), laneHeight, 3.f);
                }
            drawGrid(g, height, end);
            drawWaveform(g, middle, laneHeight / 2 - 2);
            drawMarkers(g, laneTop, laneHeight, height, end);
            // Edit cursor, the same yellow head as the grid's.
            if (shownCursor >= left - 1 && shownCursor <= end + 1) {
                const float position = x(shownCursor);
                g.setColour(yellow);
                g.fillRect(position - .75f, 0.f, 1.5f, height);
                Path head;
                head.addTriangle(position - 6, ruler - 10, position + 6, ruler - 10, position, ruler);
                g.fillPath(head);
            }
            // Playback cursor while the transport runs.
            if (shownPlayhead && *shownPlayhead >= left - 1 && *shownPlayhead <= end + 1) {
                g.setColour(Colours::white);
                g.fillRect(x(*shownPlayhead) - .75f, 0.f, 1.5f, height);
            }
        }

        void mouseDown(const MouseEvent &e) override {
            grabKeyboardFocus();
            const auto point = e.position;
            const double value = std::max(0., time(point.x));
            if (e.mods.isPopupMenu()) {
                if (const int index = p.editable() ? markerNear(point.x) : -1; index >= 0) remove(index);
                return;
            }
            if (point.y >= ruler && p.editable()) {
                if (const int index = markerNear(point.x); index >= 0) {
                    if (e.getNumberOfClicks() >= 2 || e.mods.isAltDown()) {
                        remove(index);
                        return;
                    }
                    dragged = index;
                    dragMarkers = p.markers;
                    repaint();
                    return;
                }
                // A double click on the audio adds a transient marker.
                if (e.getNumberOfClicks() == 2 && p.inRegion(value)) {
                    auto next = p.markers;
                    next.push_back(value);
                    std::sort(next.begin(), next.end());
                    p.setMarkers(std::move(next));
                    return;
                }
            }
            // A click places the edit cursor, shared with the grid; S cuts there.
            if (e.getNumberOfClicks() != 1) return;
            p.seek(value);
            shownCursor = value;
            repaint();
        }
        void mouseDrag(const MouseEvent &e) override {
            if (dragged < 0 || dragged >= (int)dragMarkers.size()) return;
            double value = time(e.position.x);
            for (const auto &region : p.regions)
                if (region.contains(dragMarkers[size_t(dragged)])) {
                    value = jlimit(region.start, std::max(region.start, region.end - .005), value);
                    break;
                }
            dragMarkers[size_t(dragged)] = value;
            repaint();
        }
        void mouseUp(const MouseEvent &) override {
            if (dragged < 0) return;
            auto next = std::move(dragMarkers);
            dragged = -1;
            dragMarkers.clear();
            std::sort(next.begin(), next.end());
            // The panel still holds the markers from before the drag, so the
            // whole drag is one undo step.
            p.setMarkers(std::move(next));
            repaint();
        }
        // The wheel zooms around the pointer; a sideways scroll, or Shift, pans.
        void mouseWheelMove(const MouseEvent &e, const MouseWheelDetails &wheel) override {
            const bool sideways = std::abs(wheel.deltaX) > std::abs(wheel.deltaY);
            if (sideways || e.mods.isShiftDown()) {
                const float delta = sideways ? wheel.deltaX : wheel.deltaY;
                left -= double(delta) * 160 / pixelsPerSecond;
                changed();
                return;
            }
            if (wheel.deltaY != 0) zoomTo(pixelsPerSecond * std::exp(double(wheel.deltaY) * .3), e.position.x);
        }
        void mouseMagnify(const MouseEvent &e, float scale) override { zoomTo(pixelsPerSecond * scale, e.position.x); }
        bool keyPressed(const KeyPress &key) override {
            const auto modifiers = key.getModifiers();
            const int code = key.getKeyCode();
            if (code == KeyPress::escapeKey && dragged >= 0) {
                cancelDrag();
                return true;
            }
            // Ctrl+Z undoes a marker edit first; the project's own Undo and
            // Redo reach the workspace as usual.
            if (modifiers.isCtrlDown() && !modifiers.isAltDown() && !modifiers.isShiftDown() &&
                (code == 'Z' || code == 'z' || code == 26)) {
                if (dragged >= 0) return true;
                return p.undoMarkers();
            }
            if (code == KeyPress::returnKey && !modifiers.isAnyModifierKeyDown() && p.canApply()) {
                p.apply();
                return true;
            }
            return false;
        }

      private:
        AudioQuantizePanel &p;
        static constexpr float ruler = 22;
        static inline const Colour yellow{0xffffd60a}, orange{0xffff9f0a}, green{0xff30d158};
        int dragged = -1;
        std::vector<double> dragMarkers;
        double shownCursor = 0;
        std::optional<double> shownPlayhead;

        float x(double value) const { return float((value - left) * pixelsPerSecond); }
        double time(float position) const { return left + double(position) / pixelsPerSecond; }
        double visibleEnd() const { return time(float(getWidth())); }
        void changed() {
            p.zoom.setValue(std::log(pixelsPerSecond), dontSendNotification);
            repaint();
        }
        int markerNear(float position) const {
            int best = -1;
            float distance = 5.01f;
            for (size_t index = 0; index < p.markers.size(); ++index) {
                const float gap = std::abs(x(p.markers[index]) - position);
                if (gap < distance) {
                    distance = gap;
                    best = int(index);
                }
            }
            return best;
        }
        void remove(int index) {
            auto next = p.markers;
            next.erase(next.begin() + index);
            p.setMarkers(std::move(next));
        }
        void drawGrid(Graphics &g, float height, double end) {
            if (p.sections.empty()) return;
            const auto lines = audioQuantize::lines(p.grid, p.sections, std::max(0., left), end);
            const float spacing = lines.size() > 1 ? x(lines[1]) - x(lines[0]) : 100.f;
            if (spacing >= 3) {
                g.setColour(Colours::white.withAlpha(.12f));
                for (const double line : lines) g.fillRect(x(line), ruler, 1.f, height - ruler);
            }
            // Bars and their numbers.
            g.setFont(theme::font(10, true));
            int64 number = 1;
            for (const auto &section : p.sections) {
                const double quarters = section.quartersPerBar();
                if (!(quarters > 0)) break;
                const auto bars = std::max<int64>(1, int64(std::ceil(section.quartersTo(section.end) / quarters - .000001)));
                if (section.start <= end && section.end >= left - 1) {
                    const double barWidth = section.barSeconds() * pixelsPerSecond;
                    const int stride = barWidth >= 40 ? 1 : barWidth >= 10 ? 4 : 16;
                    const auto first = std::max<int64>(0, int64(std::floor(section.quartersTo(std::max(section.start, left - 1)) / quarters)) - 1);
                    for (auto bar = first; bar < bars; ++bar) {
                        const double at = section.timeAt(double(bar) * quarters);
                        if (at > end) break;
                        if (at < left - 1 || (number + bar - 1) % stride != 0) continue;
                        g.setColour(Colours::white.withAlpha(.31f));
                        g.fillRect(x(at), 0.f, 1.f, height);
                        g.setColour(Colours::white);
                        g.drawText(String(number + bar), juce::Rectangle<float>(x(at) + 3, 3, 60, 14), Justification::centredLeft, false);
                    }
                }
                number += bars;
                if (section.start > end) break;
            }
        }
        void drawWaveform(Graphics &g, float middle, float half) {
            g.setColour(Colour(0xff8cc7f2));
            const int width = getWidth();
            if (width <= 0 || half <= 0) return;
            const float peak = std::max(.0001f, p.peak);
            for (const auto &source : p.sources) {
                if (source.spans.empty() || source.envelope.empty() || !(source.envelopeStep > 0)) continue;
                double first = source.spans.front().start, last = source.spans.front().end;
                for (const auto &span : source.spans) {
                    first = std::min(first, span.start);
                    last = std::max(last, span.end);
                }
                const int from = std::max(0, int(std::floor(std::max(-1., double(x(first))))));
                const int to = std::min(width, int(std::ceil(std::min(double(width) + 1, double(x(last))))));
                const int count = int(source.envelope.size());
                for (int column = from; column < to; ++column) {
                    const auto start = source.sourceAt(time(float(column))), stop = source.sourceAt(time(float(column + 1)));
                    if (!start || !stop) continue;
                    const int low = int(std::floor((std::min(*start, *stop) - source.sourceStart) / source.envelopeStep));
                    const int high = int(std::floor((std::max(*start, *stop) - source.sourceStart) / source.envelopeStep));
                    if (high < 0 || low >= count) continue;
                    float value = 0;
                    for (int bin = std::max(0, low); bin <= std::min(count - 1, high); ++bin) value = std::max(value, source.envelope[size_t(bin)]);
                    const float level = std::max(.5f, value / peak * half);
                    g.fillRect(float(column), middle - level, 1.f, level * 2);
                }
            }
        }
        void drawMarkers(Graphics &g, float laneTop, float laneHeight, float height, double end) {
            const auto &shown = dragged >= 0 ? dragMarkers : p.markers;
            for (size_t index = 0; index < shown.size(); ++index) {
                const double marker = shown[index];
                if (marker < left - 1 || marker > end + 1) continue;
                const double target = marker + (audioQuantize::snap(marker, p.grid, p.sections) - marker) * p.strengthValue;
                const float from = x(marker), to = x(target);
                if (std::abs(to - from) >= 1) {
                    // Where this hit lands after quantizing.
                    g.setColour(green.withAlpha(.9f));
                    g.drawLine(from, laneTop + 10, to, laneTop + 10, 1.5f);
                    Path ghost, dashed;
                    ghost.startNewSubPath(to, laneTop);
                    ghost.lineTo(to, laneTop + laneHeight);
                    const float dashes[] = {3.f, 3.f};
                    PathStrokeType(1.f).createDashedStroke(dashed, ghost, dashes, 2);
                    g.fillPath(dashed);
                }
                g.setColour(int(index) == dragged ? yellow : orange);
                g.fillRect(from - .75f, ruler, 1.5f, height - ruler);
                Path handle;
                handle.addTriangle(from - 5, ruler, from + 5, ruler, from, ruler + 8);
                g.fillPath(handle);
            }
        }
    };

    Session &session;
    Appearance &appearance;
    std::function<std::set<ID>()> selected;
    std::function<void(const std::set<ID> &)> selectItems;
    std::function<void(String)> error;
    bool detached = false;

    audioQuantize::Grid grid;
    double strengthValue = 1, sensitivityValue = .5, gapMilliseconds = 70;

    Status status = Status::idle;
    String statusText, trackName;
    ID trackID;
    std::set<ID> items;
    std::vector<Key> selectionKey;
    std::vector<Region> regions;
    std::vector<double> markers;
    std::vector<audioQuantize::Source> sources;
    audioQuantize::Sections sections;
    float peak = 1;
    // Marker edits since the last project change, newest last.
    std::vector<std::pair<std::vector<double>, uint64>> markerHistory;
    std::shared_ptr<Loading> loading;
    uint64 shownRevision = ~uint64(0);
    std::set<ID> shownSelection;
    ID shownProject;

    Component tools;
    Viewport toolsViewport;
    Label trackLabel, gridLabel, swingPercent, strengthLabel, strengthPercent, sensitivityLabel, gapLabel;
    ComboBox division, mode;
    ParameterSlider swing, strength, sensitivity, gap, zoom;
    TextButton detectButton, clearButton, cutButton, quantizeButton, fitButton;
    DockButton dockButton;
    Canvas canvas;
    ThreadPool loader{1};

    juce::Rectangle<int> contentBounds() const {
        return {0, toolbarHeight, getWidth(), std::max(0, getHeight() - toolbarHeight - footerHeight)};
    }
    static int textWidth(const String &text, float size = 13) {
        return int(std::ceil(GlyphArrangement::getStringWidth(theme::font(size), text)));
    }
    void layoutTools() {
        int x = 0;
        const auto place = [&](Component &control, int width) {
            control.setBounds(x, 0, width, 24);
            x += width + 6;
        };
        const auto button = [&](TextButton &control) { place(control, std::max(64, textWidth(control.getButtonText(), 14) + 24)); };
        place(trackLabel, std::min(170, textWidth(trackLabel.getText(), 13) + 8));
        x += 6;
        place(gridLabel, textWidth(gridLabel.getText()) + 6);
        place(division, 78);
        place(mode, 104);
        const bool swinging = grid.mode == 3;
        swing.setVisible(swinging);
        swingPercent.setVisible(swinging);
        if (swinging) {
            place(swing, 85);
            place(swingPercent, 40);
        }
        x += 6;
        place(strengthLabel, textWidth(strengthLabel.getText()) + 6);
        place(strength, 85);
        place(strengthPercent, 42);
        place(sensitivityLabel, textWidth(sensitivityLabel.getText()) + 6);
        place(sensitivity, 85);
        x += 6;
        place(gapLabel, textWidth(gapLabel.getText()) + 6);
        place(gap, 112);
        x += 6;
        button(detectButton);
        button(clearButton);
        button(cutButton);
        button(quantizeButton);
        tools.setSize(std::max(0, x - 6), 24);
    }
    void loadSettings() {
        const int storedDivision = int(appearance.value("jaras.audioQuantize.division", 16));
        grid.division = std::find(std::begin(audioQuantize::Grid::divisions), std::end(audioQuantize::Grid::divisions),
                                  storedDivision) != std::end(audioQuantize::Grid::divisions) ? storedDivision : 16;
        const auto storedMode = appearance.value("jaras.audioQuantize.mode", "straight").toString();
        grid.mode = storedMode == "triplet" ? 1 : storedMode == "dotted" ? 2 : storedMode == "swing" ? 3 : 0;
        grid.swing = jlimit(0., .95, double(appearance.value("jaras.audioQuantize.swing", .5)));
        strengthValue = jlimit(0., 1., double(appearance.value("jaras.audioQuantize.strength", 1.)));
        sensitivityValue = jlimit(0., 1., double(appearance.value("jaras.audioQuantize.sensitivity", .5)));
        gapMilliseconds = jlimit(20., 500., double(appearance.value("jaras.audioQuantize.gap", 70.)));
    }
    void save(const String &key, var value) {
        const auto result = appearance.set(key, std::move(value), false);
        if (result.failed() && error) error(result.getErrorMessage());
    }
    void refreshLabels() {
        swingPercent.setText(String(int(std::round(grid.swing * 100))) + "%", dontSendNotification);
        strengthPercent.setText(String(int(std::round(strengthValue * 100))) + "%", dontSendNotification);
        const auto label = trackName.isEmpty() ? String::fromUTF8("—")
                                               : trackName + String::fromUTF8(" · ") + String((int)items.size());
        if (trackLabel.getText() != label) {
            trackLabel.setText(label, dontSendNotification);
            layoutTools();
        }
    }
    void refreshControls() {
        detectButton.setEnabled(status == Status::ready);
        clearButton.setEnabled(!markers.empty());
        cutButton.setEnabled(canApply());
        quantizeButton.setEnabled(canApply());
    }

    bool editable() const {
        const auto transport = session.transport();
        return status == Status::ready && !session.busy && !jaras::projectSync::readOnly() && !transport.playing &&
               !session.audio.isRecording();
    }
    bool canApply() const { return editable() && !markers.empty(); }
    bool inRegion(double time) const {
        return std::any_of(regions.begin(), regions.end(), [&](const auto &region) { return region.contains(time); });
    }
    audioQuantize::Settings settings() const {
        audioQuantize::Settings value;
        value.grid = grid;
        value.strength = strengthValue;
        return value;
    }
    template <class Action> void guarded(Action &&action) {
        try { action(); }
        catch (const std::exception &e) { if (error) error(localization::translate(String::fromUTF8(e.what()))); }
    }
    void seek(double time) {
        guarded([&] {
            session.command(session.transport().playing ? jaras::CommandKind::seek : jaras::CommandKind::editSeek, {}, time);
        });
    }
    void apply() {
        if (!canApply()) return;
        guarded([&] {
            const auto pieces = session.quantizeAudioItems(items, markers, settings());
            if (!pieces.empty() && selectItems) selectItems(pieces);
        });
    }
    void cut() {
        if (!canApply()) return;
        guarded([&] {
            const auto pieces = session.cutAudioItemsAtTransients(items, markers, settings());
            if (!pieces.empty() && selectItems) selectItems(pieces);
        });
    }

    // Changes the markers as one undoable step of the panel.
    void setMarkers(std::vector<double> next) {
        if (next == markers) return;
        markerHistory.emplace_back(markers, session.revision);
        if (markerHistory.size() > 100) markerHistory.erase(markerHistory.begin());
        markers = std::move(next);
        markersChanged();
    }
    // Undoes the last marker edit when the project has not changed since.
    bool undoMarkers() {
        if (markerHistory.empty() || markerHistory.back().second != session.revision) {
            markerHistory.clear();
            return false;
        }
        markers = std::move(markerHistory.back().first);
        markerHistory.pop_back();
        markersChanged();
        return true;
    }
    void markersChanged() {
        refreshControls();
        canvas.repaint();
        repaint(getLocalBounds().withTop(getHeight() - footerHeight));
    }
    void detect() {
        if (status != Status::ready) return;
        canvas.cancelDrag();
        markerHistory.clear();
        std::vector<double> next;
        const double gapSeconds = jlimit(.02, .5, gapMilliseconds / 1000);
        for (const auto &source : sources) {
            const auto found = source.transients(sensitivityValue, gapSeconds);
            next.insert(next.end(), found.begin(), found.end());
        }
        std::sort(next.begin(), next.end());
        markers = std::move(next);
        markersChanged();
    }

    void cancelLoading() {
        if (loading) loading->cancelled = true;
        loading.reset();
    }
    void reset(Status next, const String &text = {}) {
        cancelLoading();
        canvas.cancelDrag();
        selectionKey.clear();
        trackID.clear();
        trackName.clear();
        items.clear();
        regions.clear();
        markers.clear();
        sources.clear();
        markerHistory.clear();
        status = next;
        statusText = text;
        canvas.setVisible(false);
        refreshLabels();
        refreshControls();
        repaint();
    }
    // The timeline spans covered by the items, touching items merged.
    static std::vector<Region> covered(std::vector<Region> spans) {
        std::sort(spans.begin(), spans.end(), [](const auto &a, const auto &b) { return a.start < b.start; });
        std::vector<Region> result;
        for (const auto &span : spans) {
            if (!result.empty() && span.start <= result.back().end + .0005) result.back().end = std::max(result.back().end, span.end);
            else result.push_back(span);
        }
        return result;
    }
    void refresh() {
        const auto *song = session.song();
        if (!song) return reset(Status::idle);
        const auto selection = audioQuantize::select(selected ? selected() : std::set<ID>{}, *song);
        if (selection.problem != audioQuantize::Problem::none) {
            const auto text = localization::translate(audioQuantize::message(selection.problem));
            if (status == Status::message && statusText == text && selectionKey.empty()) return;
            return reset(Status::message, text);
        }
        std::vector<Key> keys;
        std::vector<Region> nextRegions;
        const auto media = [&](const jaras::AudioClip &clip) -> const jaras::AudioFile * {
            return clip.audioFile ? &*clip.audioFile : selection.track->audioFile ? &*selection.track->audioFile : nullptr;
        };
        for (const auto *clip : selection.items) {
            const auto *file = media(*clip);
            keys.push_back({clip->id, clip->startTime, clip->duration, clip->sourceOffset, clip->playbackRate,
                            clip->elasticSourceScale, clip->elasticPoints, file ? file->path : std::string()});
            nextRegions.push_back({clip->startTime, clip->startTime + clip->duration});
        }
        sections = audioQuantize::sections(*song, std::max(song->duration, nextRegions.empty() ? 0. : covered(nextRegions).back().end + 30));
        if (keys == selectionKey && status != Status::idle) {
            canvas.repaint();
            return;
        }
        // A cut keeps the audio where it was: keep the markers, edited ones too.
        const auto before = covered(regions), after = covered(nextRegions);
        const bool keepMarkers = trackID == selection.track->id && !markers.empty() && before.size() == after.size() &&
            std::equal(before.begin(), before.end(), after.begin(), [](const auto &a, const auto &b) {
                return std::abs(a.start - b.start) < .0005 && std::abs(a.end - b.end) < .0005;
            });
        if (trackID != selection.track->id) canvas.fitted = false;
        canvas.cancelDrag();
        selectionKey = std::move(keys);
        trackName = text(selection.track->name);
        trackID = selection.track->id;
        items.clear();
        for (const auto *clip : selection.items) items.insert(clip->id);
        regions = std::move(nextRegions);
        std::vector<Input> inputs;
        for (const auto *clip : selection.items)
            if (const auto *file = media(*clip))
                inputs.push_back({clip->id, ClipTempo(*clip, song).spans,
                                  existingMediaPath(ProjectCodec::mediaInput(session.mediaDirectory, file->path))});
        startLoading(std::move(inputs), keepMarkers);
        refreshLabels();
        refreshControls();
        repaint();
    }
    void startLoading(std::vector<Input> inputs, bool keepMarkers) {
        cancelLoading();
        auto job = std::make_shared<Loading>();
        job->keepMarkers = keepMarkers;
        loading = job;
        status = Status::loading;
        canvas.setVisible(false);
        loader.addJob([job, inputs = std::move(inputs)] {
            try {
                std::vector<audioQuantize::Source> loaded;
                for (const auto &input : inputs) {
                    if (job->cancelled) return;
                    loaded.push_back(audioQuantize::read(input.item, input.spans, input.file, [job] { return job->cancelled.load(); }));
                }
                if (loaded.empty()) throw std::runtime_error("Could not read this audio item.");
                job->sources = std::move(loaded);
            } catch (const std::exception &e) {
                job->failure = String::fromUTF8(e.what());
            }
            job->finished = true;
        });
    }
    void finishLoading() {
        auto job = std::exchange(loading, nullptr);
        if (!job || job->cancelled) return;
        if (job->failure.isNotEmpty()) {
            sources.clear();
            markers.clear();
            markerHistory.clear();
            status = Status::message;
            statusText = localization::translate(job->failure);
        } else {
            sources = std::move(job->sources);
            peak = .0001f;
            for (const auto &source : sources)
                for (const float value : source.envelope) peak = std::max(peak, value);
            status = Status::ready;
            if (!job->keepMarkers) detect();
        }
        canvas.setVisible(status == Status::ready);
        canvas.fit();
        refreshControls();
        repaint();
    }
    void timerCallback() override {
        if (loading && loading->finished.load()) finishLoading();
        if (!isShowing()) return;
        auto ids = selected ? selected() : std::set<ID>{};
        const auto project = session.project().id;
        if (session.revision != shownRevision || ids != shownSelection || project != shownProject) {
            shownRevision = session.revision;
            shownSelection = std::move(ids);
            shownProject = project;
            refresh();
        }
        if (status == Status::loading) repaint(contentBounds());
        if (canvas.isVisible()) canvas.followTransport();
        refreshControls();
    }
    void visibilityChanged() override {
        // Opening the panel reads the selection again, as the Mac's does.
        if (isShowing()) shownRevision = ~uint64(0);
    }
};
} // namespace catlive
