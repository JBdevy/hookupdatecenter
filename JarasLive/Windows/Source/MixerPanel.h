#pragma once
#include "Localization.h"
#include "Session.h"
#include "TrackInstrumentArtwork.h"
#include "GainFader.h"
#include "MeterDisplay.h"
#include "FXChain.h"
#include "InstrumentAssets.h"
#include "TrackDrop.h"
#include "SpecialTrackControls.h"
#include "RecordingOptionsPanel.h"
#include "MixerSlotLayout.h"
#include "HozMixerView.h"
#include "Automation.h"
#include "InlineMixerTrackName.h"
#include "VST3Catalog.h"
#include "ModalSheet.h"
#include <array>
namespace catlive {
struct MixerScrollLook final : LookAndFeel_V4 {
    bool areScrollbarButtonsVisible() override { return false; }
    void drawScrollbar(Graphics &g, ScrollBar &, int x, int y, int width, int height,
                       bool vertical, int start, int size, bool, bool) override {
        g.setColour(theme::scrollRail);
        if (vertical) g.fillRoundedRectangle(x + width / 2.f - 3, (float)y, 6, (float)height, 3);
        else g.fillRoundedRectangle((float)x, y + height / 2.f - 3, (float)width, 6, 3);
        g.setColour(Colour(0xff54ff93));
        if (vertical) g.fillRoundedRectangle(x + width / 2.f - 3, (float)start, 6, (float)size, 3);
        else g.fillRoundedRectangle((float)start, y + height / 2.f - 3, (float)size, 6, 3);
    }
};

class MixerPanel final : public Component, public DragAndDropContainer, private Timer, private ScrollBar::Listener {
  public:
    MixerPanel(Session &owner, std::function<void(ID,String)> effects, std::function<void(ID, ModifierKeys)> selected,
               std::function<void(String)> failure, std::function<void(ID, bool)> chainAction,
               std::function<bool(ID)> isSelected, std::function<void(ID,Point<int>)> contextMenu, std::function<void(ID,String)> specialCallback = {},
               std::function<bool(ID)> visible = {}, std::function<ID()> focus = {})
        : session(owner), openEffects(std::move(effects)), selectTrack(std::move(selected)),
          error(std::move(failure)), changeEffects(std::move(chainAction)), selectedTrack(std::move(isSelected)), openContextMenu(std::move(contextMenu)),specialAction(std::move(specialCallback)),isTrackVisible(std::move(visible)),focusedTrack(std::move(focus)) {
        masterRight = bool(focusedTrack);
        addAndMakeVisible(stripHost);
        master=std::make_unique<Strip>(*this,ID{});stripHost.addAndMakeVisible(*master);
        viewport.setComponentID("mixerTracksViewport");horizontal.setComponentID("mixerHorizontalScroll");
        stripHost.addAndMakeVisible(viewport);
        if (focusedTrack) {
            focusPlaceholder.setComponentID("focusMixerPlaceholder");
            focusPlaceholder.setJustificationType(Justification::centred);
            focusPlaceholder.setFont(theme::semiboldFont(15));
            focusPlaceholder.setColour(Label::textColourId, Colours::white.withAlpha(0.65f));
            focusPlaceholder.setInterceptsMouseClicks(false, false);
            addChildComponent(focusPlaceholder);
        }

        viewport.setViewedComponent(&content, false);
        content.doubleClicked = [this](const MouseEvent &event) {
            if (addTrackInEmptyArea && event.mods.isLeftButtonDown() && !event.mods.isAnyModifierKeyDown() &&
                event.x >= columns() * channelStride())
                addTrackInEmptyArea();
        };
        if (!focusedTrack) configureToolbar();
        // Wheel events bubble from the controls to this panel exactly once.
        // The hidden Viewport scrollbar must not apply a second wheel delta.
        viewport.setScrollBarsShown(false, false, false, false);
        addChildComponent(horizontal);horizontal.setVisible(!focusedTrack);horizontal.setAutoHide(false);
        horizontal.setLookAndFeel(&scrollLook);horizontal.addListener(this);
        viewport.setScrollBarThickness(10);
        viewport.moved = [this] { refreshVisible(); syncScroll(); };
        startTimerHz(30);
        refresh();
    }
    ~MixerPanel() override {
        stopTimer();
        viewport.moved = {};
        horizontal.removeListener(this);horizontal.setLookAndFeel(nullptr);
        viewport.setViewedComponent(nullptr, false);
    }
    void paint(Graphics &g) override {
        g.fillAll(theme::mixerPanelBackground());
        g.setColour(theme::line);
        g.drawHorizontalLine(0, 0, (float)getWidth());
        if (!focusedTrack) {
            g.setColour(Colour(theme::background == theme::darkBackground ? 0xff292929 : 0xff393939));
            for (const auto &group : {viewButtons[0].getBounds(), viewButtons[1].getBounds().getUnion(viewButtons[3].getBounds()),
                     viewButtons[firstSignalButton].getBounds().getUnion(viewButtons[firstWidthButton - 1].getBounds()),
                     viewButtons[firstWidthButton].getBounds().getUnion(viewButtons[firstWidthButton + 1].getBounds()), viewButtons[pinButton].getBounds()})
                g.fillRoundedRectangle(group.expanded(2, 1).toFloat(), 6);
        }
    }
    static constexpr int focusWidth() { return 2 * masterStripWidth + 10; }
    // Include the fixed toolbar and expose the entire channel icon at the dock minimum.
    static constexpr int minimumHeight() { return 357; }
    HozMixerView viewOptions() const { return mixerView; }
    std::function<void(HozMixerView)> viewOptionsChanged;
    std::function<StringArray()> nativePluginFavorites;
    void setViewOptions(HozMixerView options) {
        const bool geometryChanged = mixerView.wide != options.wide || mixerView.verticallyPinned != options.verticallyPinned;
        if (options.verticallyPinned) scrollAboveBottom = 0;
        const bool masterIconChanged = ((mixerView.hiddenComponents ^ options.hiddenComponents) & HozMixerView::icon) != 0;
        for (auto *strip : strips)
            if (mixerView.componentMask(strip->id) != options.componentMask(strip->id))
                strip->controlLayoutPending = true;
        mixerView = std::move(options);
        if (master && masterIconChanged && !focusedTrack) {
            master->resized();
            master->repaint();
        }
        refreshToolbar();
        if (geometryChanged) resized();
        refresh();
    }
    void resized() override {
        const int inset = focusedTrack ? 5 : 0;
        const int stripTop = focusedTrack ? inset : 20 + toolbarHeight;
        const int visibleHeight = std::max(1, getHeight() - stripTop - inset);
        if (!focusedTrack) retainedStripHeight = std::max(retainedStripHeight, visibleHeight);
        const int stripHeight = focusedTrack ? std::max(visibleHeight, focusedStripHeight) : retainedStripHeight;
        focusScrollPosition = std::min(focusScrollPosition, double(stripHeight - visibleHeight));
        scrollAboveBottom = std::clamp(scrollAboveBottom, 0., double(stripHeight - visibleHeight));
        const int stripY = focusedTrack ? -roundToInt(focusScrollPosition) : visibleHeight - stripHeight + roundToInt(scrollAboveBottom);
        const int innerWidth = std::max(0, getWidth() - 2 * inset);
        const int masterWidth = focusedTrack ? innerWidth / 2 : masterStripWidth;
        const int trackStart = inset + (masterRight ? 0 : masterWidth + 3);
        const int trackWidth = std::max(0, innerWidth - masterWidth - (focusedTrack ? 0 : 3));
        stripHost.setBounds(0, stripTop, getWidth(), visibleHeight);
        master->setBounds(masterRight?std::max(inset,getWidth()-inset-masterWidth):inset,stripY,masterWidth,stripHeight);
        if (!focusedTrack) layoutToolbar();
        horizontal.setBounds(trackStart+4,toolbarHeight+5,std::max(0,trackWidth-8),14);
        viewport.setBounds(trackStart,stripY,trackWidth,stripHeight);
        if (focusedTrack) {
            focusPlaceholder.setBounds(viewport.getBounds().translated(0, stripTop));
            focusPlaceholder.setText(localization::translate("Select\na\ntrack"), dontSendNotification);
            focusPlaceholder.setVisible(strips.isEmpty());
        }
        const int stride = channelStride();
        const int trailingSpace = focusedTrack ? 0 : (stride * 3 + 1) / 2;
        content.setSize(focusedTrack ? trackWidth : std::max(viewport.getWidth(), columns() * stride + trailingSpace),
                        std::max(1, viewport.getHeight()));
        for (int i = 0; i < strips.size(); ++i)
            strips[i]->setBounds(i * stride, 0, focusedTrack ? trackWidth : channelWidth(), content.getHeight());
        syncScroll();
    }
    void setMasterRight(bool right) {
        if(masterRight==right)return;
        masterRight=right;resized();repaint();
    }
    void revealTrack(const ID &id) {
        const auto at = std::find(ids.begin(), ids.end(), id);
        if (at == ids.end()) return;
        const int index = int(at - ids.begin());
        const int left = index * channelStride(), right = left + channelWidth();
        const auto visible = viewport.getViewArea();
        if (left < visible.getX()) viewport.setViewPosition(left, 0);
        else if (right > visible.getRight()) viewport.setViewPosition(std::max(0, right - visible.getWidth()), 0);
        refreshVisible(); syncScroll();
    }
    std::function<void()> addTrackInEmptyArea;
    std::function<void(const ID &, jaras::CommandKind)> mapControl;
    void setStripeOnly(bool enabled) {
        if (stripeOnly == enabled) return;
        stripeOnly = enabled;
        repaint();
    }
    void refresh() {
        std::vector<ID> wanted;
        if (const auto *song = session.song()) refreshRoutingChannels(*song);
        if (focusedTrack) {
            lastFocusedTrack = focusedTrack();
            if (const auto *song = session.song(); song && !lastFocusedTrack.empty() &&
                std::any_of(song->tracks.begin(), song->tracks.end(), [&](const auto &track) { return track.id == lastFocusedTrack; }))
                wanted.push_back(lastFocusedTrack);
        } else if (const auto *song = session.song()) {
            const HozMixerTrackFilter filter(*song, mixerView);
            for (const auto &track : song->tracks)
                if (filter.includes(track) && (!isTrackVisible || isTrackVisible(track.id)))
                    wanted.push_back(track.id);
        }
        if (wanted != ids) {
            std::map<ID, std::unique_ptr<Strip>> retained;
            for (int index = strips.size(); --index >= 0;)
                retained.emplace(ids[size_t(index)], std::unique_ptr<Strip>(strips.removeAndReturn(index)));
            ids = std::move(wanted);
            for (const auto &id : ids) {
                const auto found = retained.find(id);
                if (found != retained.end()) strips.add(found->second.release());
                else {
                    auto *strip = strips.add(new Strip(*this, id));
                    content.addAndMakeVisible(strip);
                }
            }
            resized();
            repaint();
        }
        refreshVisible();
        syncScroll();
    }
    void refreshFocusSelection() {
        if (focusedTrack && lastFocusedTrack != focusedTrack()) refresh();
    }
    void refreshRecordArms(const std::set<ID>& affected) {
        for (auto* strip : strips) strip->refreshRecordArmIfNeeded(affected);
    }
    void refreshVisible() {
        master->ensureControlLayout();
        master->refresh();
        const auto visible = viewport.getViewArea();
        const int stride = channelStride();
        const int first = std::max(0, visible.getX() / stride);
        const int end = std::min(columns(), (visible.getRight() + stride - 1) / stride);
        for (int index = first; index < end; ++index) {
            auto *strip = strips[index];
            if (!strip->getBounds().intersects(visible)) continue;
            strip->ensureControlLayout();
            strip->refresh();
        }
    }
    void mouseWheelMove(const MouseEvent &event, const MouseWheelDetails &wheel) override {
        if (!focusedTrack && !mixerView.verticallyPinned &&
            !stripHost.getBounds().contains(event.getEventRelativeTo(this).getPosition())) return;
        const auto masterEvent = event.getEventRelativeTo(master.get());
        const bool overMaster = master->getLocalBounds().contains(masterEvent.getPosition());
        if (overMaster) {
            if (master->scrollEffects(masterEvent, wheel) || (!focusedTrack && mixerView.verticallyPinned)) return;
        }
        const auto point = event.getEventRelativeTo(&content).getPosition();
        const int index = point.x < 0 ? -1 : point.x / channelStride();
        if (!overMaster && isPositiveAndBelow(index, strips.size())) {
            auto *strip = strips[index];
            const auto local = event.getEventRelativeTo(strip);
            if (strip->getLocalBounds().contains(local.getPosition()) && strip->scrollEffects(local, wheel)) return;
        }
        if (focusedTrack) {
            const int maximum = std::max(0, focusedStripHeight - stripHost.getHeight());
            const double next = std::clamp(focusScrollPosition - wheel.deltaY * 220., 0., double(maximum));
            if (next != focusScrollPosition) {
                focusScrollPosition = next;
                resized();
            }
            return;
        }
        const bool freeScroll = !mixerView.verticallyPinned && !event.mods.isShiftDown();
        if (freeScroll && wheel.deltaY != 0) {
            const auto next = std::clamp(scrollAboveBottom + wheel.deltaY * 220., 0.,
                                         double(std::max(0, retainedStripHeight - stripHost.getHeight())));
            if (next != scrollAboveBottom) {
                scrollAboveBottom = next;
                const int y = stripHost.getHeight() - retainedStripHeight + roundToInt(next);
                master->setTopLeftPosition(master->getX(), y);
                viewport.setTopLeftPosition(viewport.getX(), y);
            }
        }
        const double delta = freeScroll ? wheel.deltaX :
            (std::abs(wheel.deltaX) > std::abs(wheel.deltaY) ? wheel.deltaX : wheel.deltaY);
        if(delta==0)return;
        const double desired=jlimit(0.,(double)std::max(0,content.getWidth()-viewport.getViewWidth()),
            viewport.getViewPositionX()+wheelRemainder-delta*320.);
        const int next=roundToInt(desired);
        wheelRemainder=desired-next;
        viewport.setViewPosition(next,0);
        syncScroll();
    }
    void syncScroll() {
        horizontal.setRangeLimits(0,std::max(1,content.getWidth()));
        horizontal.setCurrentRange(viewport.getViewPositionX(),viewport.getViewWidth(),dontSendNotification);
    }
    void scrollBarMoved(ScrollBar *,double position) override { wheelRemainder=0;viewport.setViewPosition(roundToInt(position),0); }
    int scrollX() const { return viewport.getViewPositionX(); }
    void paintOverChildren(Graphics &g) override {
        Graphics::ScopedSaveState saved(g);g.reduceClipRegion(viewport.getBounds());
        const ID target=dropPreview?dropPreview->indicator:blocked;auto at=std::find(ids.begin(),ids.end(),target);if(at==ids.end())return;
        auto *strip=strips[(int)std::distance(ids.begin(),at)];auto r=getLocalArea(strip,strip->getLocalBounds());
        if(dropPreview){g.setColour(dropPreview->joins?theme::yellow:theme::green);g.fillRect(dropPreview->after?r.getRight()-2:r.getX(),r.getY(),2,r.getHeight());}
        else{g.setColour(Colours::red);g.drawRect(r.reduced(2),2);}
    }

  private:
    static constexpr int toolbarHeight = 30;
    HozMixerView mixerView;
    struct RoutingChannel { String label; String name; ID id; };
    ID routingSong;
    uint64 routingRevision = ~uint64(0);
    std::map<ID, RoutingChannel> routingChannels;
    std::map<ID, std::vector<RoutingChannel>> busInputs;

    void refreshRoutingChannels(const jaras::Song &song) {
        if (routingSong == song.id && routingRevision == session.revision) return;
        routingSong = song.id;
        routingRevision = session.revision;
        routingChannels.clear();
        busInputs.clear();
        std::map<ID, size_t> trackOrder;
        for (size_t i = 0; i < song.tracks.size(); ++i) {
            const auto &track = song.tracks[i];
            trackOrder.emplace(track.id, i);
            routingChannels.try_emplace(track.id, RoutingChannel{"Ch - " + String(int(i + 1)), text(track.name), track.id});
        }
        std::map<ID, std::set<size_t>> sources;
        HozMixerTrackFilter::forEachConnection(song, [&](const jaras::Track &source, const ID &destination) {
            sources[destination].insert(trackOrder.at(source.id));
        });
        for (const auto &track : song.tracks) {
            const auto found = sources.find(track.id);
            if (found == sources.end() && !track.receivesMain()) continue;
            auto &rows = busInputs[track.id];
            if (track.receivesMain()) rows.push_back({"Main", "Main", {}});
            if (found != sources.end())
                for (size_t index : found->second) rows.push_back(routingChannels.at(song.tracks[index].id));
        }
    }

    static constexpr size_t firstSignalButton = 4;
    static constexpr size_t firstWidthButton = firstSignalButton + HozMixerView::signalOrder.size();
    static constexpr std::array<const char *, firstWidthButton> toolbarLabels{
        "Components", "Hoz Mixer All", "Tracks", "Groups", "Hoz Mixer All Signals", "Audio", "MIDI", "Hoz Mixer Send", "Bus"};
    static constexpr size_t pinButton = firstWidthButton + 2;
    struct MixerViewButton final : Button {
        MixerViewButton() : Button(String()) {}
        int columns = 0;
        bool menu = false, pin = false;
        void paintButton(Graphics &g, bool hover, bool down) override {
            const auto box = getLocalBounds().toFloat();
            const bool selected = getToggleState();
            if (selected || hover || down) {
                g.setColour(selected ? theme::green : Colours::white.withAlpha(.10f));
                g.fillRoundedRectangle(box, 4);
            }
            g.setColour(selected ? Colours::black : Colours::white);
            if (pin) {
                const float x = box.getCentreX(), y = box.getCentreY();
                Path path;
                path.startNewSubPath(x-3,y-6); path.lineTo(x+3,y-6);
                path.lineTo(x+2,y-1); path.lineTo(x+5,y+2); path.lineTo(x-5,y+2);
                path.lineTo(x-2,y-1); path.closeSubPath();
                path.startNewSubPath(x,y+2); path.lineTo(x,y+7);
                g.strokePath(path, PathStrokeType(1.5f));
            } else if (columns) {
                const juce::Rectangle<float> icon(box.getCentreX()-8, box.getCentreY()-6.5f, 16, 13);
                g.drawRoundedRectangle(icon, 1.5f, 1.1f);
                for (int i = 1; i < columns; ++i)
                    g.drawVerticalLine(roundToInt(icon.getX() + icon.getWidth() * i / columns), icon.getY(), icon.getBottom());
            } else {
                g.setFont(theme::semiboldFont(11));
                auto textBox = getLocalBounds();
                if (menu) {
                    const auto arrow = textBox.removeFromRight(17).toFloat().getCentre();
                    Path path;
                    path.startNewSubPath(arrow.x - 3, arrow.y - 1);
                    path.lineTo(arrow.x, arrow.y + 2);
                    path.lineTo(arrow.x + 3, arrow.y - 1);
                    g.strokePath(path, PathStrokeType(1.2f));
                }
                g.drawFittedText(getName(), textBox, Justification::centred, 1, 0.6f);
            }
        }
    };
    std::array<MixerViewButton, pinButton + 1> viewButtons;
    int channelWidth() const { return mixerView.wide ? masterStripWidth : stripWidth; }
    int channelStride() const { return channelWidth() + 3; }
    int columns() const { return strips.size(); }
    void configureToolbar() {
        for (size_t i = 0; i < viewButtons.size(); ++i) {
            auto &button = viewButtons[i];
            const auto label = localization::translate(
                i < toolbarLabels.size() ? toolbarLabels[i] : i == pinButton ? "Pin mixer" : i == firstWidthButton ? "Standard channels" : "Wide channels");
            button.setName(label);
            button.setTitle(label);
            button.setComponentID("hozMixerView:" + String(int(i)));
            button.setWantsKeyboardFocus(false);
            if (i >= firstWidthButton) {
                button.pin = i == pinButton;
                if (!button.pin) button.columns = i == firstWidthButton ? 3 : 2;
                button.setTooltip(label);
            }
            button.onClick = [this, i] {
                if (i == 0) {
                    PopupMenu menu;
                    addComponents(menu, {});
                    menu.showMenuAsync(PopupMenu::Options().withTargetComponent(&viewButtons[0]),
                                       [](int) {});
                    return;
                }
                auto options = mixerView;
                if (i < firstSignalButton) options.scope = static_cast<HozMixerScope>(i - 1);
                else if (i < firstWidthButton) options.signal = HozMixerView::signalOrder[i - firstSignalButton];
                else if (i == pinButton) options.verticallyPinned = !options.verticallyPinned;
                else options.wide = i == firstWidthButton + 1;
                changeViewOptions(options);
            };
            addAndMakeVisible(button);
        }
        viewButtons[0].menu = true;
        refreshToolbar();
    }
    void changeViewOptions(HozMixerView options) {
        if (viewOptionsChanged) viewOptionsChanged(options);
        else setViewOptions(options);
    }
    class ComponentOption final : public PopupMenu::CustomComponent {
    public:
        ComponentOption(String title, bool visible, std::function<bool()> action)
            : PopupMenu::CustomComponent(false), label(std::move(title)), checked(visible), change(std::move(action)) {}
        void getIdealSize(int &width, int &height) override { width = 156; height = 24; }
        void paint(Graphics &g) override {
            auto line = getLocalBounds().reduced(6, 0);
            if (isItemHighlighted()) {
                g.setColour(Colours::white.withAlpha(.08f)); g.fillRoundedRectangle(line.toFloat(), 4);
            }
            auto mark = line.removeFromLeft(17);
            g.setFont(theme::semiboldFont(12));
            if (checked) {
                g.setColour(theme::green); g.drawText(String::fromUTF8("✓"), mark, Justification::centred);
            }
            g.setColour(Colours::white);
            g.drawText(label, line, Justification::centredLeft);
        }
        void mouseUp(const MouseEvent &event) override {
            if (!getLocalBounds().contains(event.getPosition())) return;
            checked = change();
            repaint();
        }
    private:
        String label;
        bool checked;
        std::function<bool()> change;
    };
  public:
    void addComponents(PopupMenu &menu, const ID &track, int commandBase = 1) {
        const auto mask = track.empty() ? mixerView.hiddenComponents : mixerView.componentMask(track);
        for (size_t index = 0; index < std::size(HozMixerView::componentTitles); ++index) {
            const int bit = 1 << index;
            if (HozMixerView::nonConfigurableControls & bit) continue;
            const auto title = localization::translate(HozMixerView::componentTitles[index]);
            const bool visible = (mask & bit) == 0;
            menu.addCustomItem(commandBase + int(index), std::make_unique<ComponentOption>(title, visible,
                [safe = SafePointer<MixerPanel>(this), track, bit, visible] {
                    if (!safe) return visible;
                    auto next = safe->mixerView;
                    if (track.empty()) next.hiddenComponents ^= bit;
                    else next.toggleComponent(track, bit);
                    const bool checked = ((track.empty() ? next.hiddenComponents : next.componentMask(track)) & bit) == 0;
                    safe->changeViewOptions(std::move(next));
                    return checked;
                }), nullptr, title);
        }
    }
  private:
    void refreshToolbar() {
        for (int i = 1; i < 4; ++i)
            viewButtons[i].setToggleState(static_cast<int>(mixerView.scope) == i - 1, dontSendNotification);
        for (size_t i = 0; i < HozMixerView::signalOrder.size(); ++i)
            viewButtons[firstSignalButton + i].setToggleState(mixerView.signal == HozMixerView::signalOrder[i], dontSendNotification);
        viewButtons[pinButton].setToggleState(mixerView.verticallyPinned, dontSendNotification);
        viewButtons[firstWidthButton].setToggleState(!mixerView.wide, dontSendNotification);
        viewButtons[firstWidthButton + 1].setToggleState(mixerView.wide, dontSendNotification);
    }
    void layoutToolbar() {
        auto bar = getLocalBounds().removeFromTop(toolbarHeight).reduced(6, 3);
        viewButtons[pinButton].setBounds(bar.removeFromRight(28));
        bar.removeFromRight(6);
        auto widths = bar.removeFromRight(67);
        viewButtons[firstWidthButton].setBounds(widths.removeFromLeft(32));
        viewButtons[firstWidthButton + 1].setBounds(widths.removeFromRight(32));
        bar.removeFromRight(6);
        const int leftGap = bar.getWidth() >= 420 ? 20 : 7;
        const int middleGap = bar.getWidth() >= 420 ? 16 : 6;
        const auto font = theme::semiboldFont(11);
        std::array<int, toolbarLabels.size()> widthsByLabel {};
        int requiredWidth = 0;
        for (size_t i = 0; i < toolbarLabels.size(); ++i) {
            widthsByLabel[i] = int(std::ceil(GlyphArrangement::getStringWidth(font, viewButtons[i].getName()))) + (i == 0 ? 28 : 16);
            requiredWidth += widthsByLabel[i];
        }
        const float scale = jlimit(0.f, 1.f, float(bar.getWidth() - leftGap - middleGap - 2 * (int)toolbarLabels.size()) / requiredWidth);
        for (size_t i = toolbarLabels.size(); i-- > firstSignalButton;) {
            viewButtons[i].setBounds(bar.removeFromRight(int(widthsByLabel[i] * scale)));
            bar.removeFromRight(2);
        }
        bar.removeFromRight(middleGap);
        for (size_t i = 0; i < 4; ++i) {
            if (i == 1) bar.removeFromLeft(leftGap);
            viewButtons[i].setBounds(bar.removeFromLeft(int(widthsByLabel[i] * scale)));
            bar.removeFromLeft(2);
        }
    }
    friend struct MasterMixerTests;
    friend struct HozMixerFocusTests;
    class SendCalloutLook final : public LookAndFeel_V4 {
    public:
        void drawCallOutBoxBackground(CallOutBox &, Graphics &g, const Path &path, Image &) override {
            DropShadow(Colours::black.withAlpha(.4f), 5, {0, 2}).drawForPath(g, path);
            g.setColour(theme::lightDarkPanel); g.fillPath(path);
            g.setColour(Colour(0xff494949)); g.strokePath(path, PathStrokeType(1.f));
        }
    };
    class SendPicker final : public Component {
    public:
        struct Destination { ID id; String name; bool enabled; bool current; };
        static constexpr int blockSize = 20, rowHeight = 21, headingHeight = 28;
        SendPicker(const std::vector<Destination> &rows, bool replaceDestination, const std::function<bool(ID)> &choose) {
            viewport.setViewedComponent(&content, false);
            viewport.setScrollBarsShown(true, true);
            viewport.setScrollBarThickness(10);
            viewport.setComponentID("sendDestinationViewport");
            addAndMakeVisible(viewport);
            for (size_t row = 0; row < rows.size(); ++row) {
                if (row % blockSize == 0) {
                    auto *label = headers.add(new Label());
                    label->setText(String(int(row + 1)) + String::fromUTF8("–") + String(int(std::min(rows.size(), row + blockSize))), dontSendNotification);
                    label->setFont(theme::semiboldFont(12));
                    content.addAndMakeVisible(label);
                }
                const auto &entry = rows[row];
                const auto number = entry.id.empty() ? String{} : String(int(row + 1)).paddedLeft('0', 2) + "  ";
                auto *button = buttons.add(new ToggleButton(number + entry.name));
                button->setComponentID("sendDestination:" + text(entry.id));
                button->setTooltip(entry.name);
                button->setClickingTogglesState(false);
                button->setToggleState(entry.current, dontSendNotification);
                button->setEnabled(entry.enabled);
                button->onClick = [target = Component::SafePointer<ToggleButton>(button), choose, id = entry.id, replaceDestination] {
                    const bool connected = choose(id);
                    if (!target) return;
                    target->setToggleState(connected, dontSendNotification);
                    if (replaceDestination && connected)
                        if (auto *popup = target->findParentComponentOfClass<CallOutBox>()) popup->dismiss();
                };
                content.addAndMakeVisible(button);
            }
        }
        void resized() override {
            viewport.setBounds(getLocalBounds().reduced(10));
            const int visibleColumns = std::max(1, std::min(3, headers.size()));
            const int width = std::max(1, (viewport.getWidth() - (visibleColumns - 1) * 8) / visibleColumns);
            const int columns = headers.size();
            const int height = headingHeight + std::min(blockSize, buttons.size()) * rowHeight;
            content.setSize(width * columns + std::max(0, columns - 1) * 8, height);
            for (int i = 0; i < columns; ++i) headers[i]->setBounds(i * (width + 8), 0, width, headingHeight);
            for (int i = 0; i < buttons.size(); ++i)
                buttons[i]->setBounds((i / blockSize) * (width + 8), headingHeight + (i % blockSize) * rowHeight, width, rowHeight);
        }
    private:
        Component content;
        Viewport viewport;
        OwnedArray<Label> headers;
        OwnedArray<ToggleButton> buttons;
    };
    class Strip final : public Component, public DragAndDropTarget, public TooltipClient {
      public:
        Strip(MixerPanel &owner, ID target) : mixer(owner), id(std::move(target)) {
            if (!mixer.focusedTrack) addAndMakeVisible(vu);
            setComponentID(id.empty()?"mixerMaster":"mixerStrip:"+text(id));
            masterPresentation.name="Main";masterPresentation.role.id="other";
            fx.setComponentID("mixerFX");mute.setComponentID("mixerMute");solo.setComponentID("mixerSolo");
            record.setComponentID("mixerRecord");
            mono.setComponentID("mixerMono");mono.getProperties().set("icon","mono");
            mono.setWantsKeyboardFocus(false);
            mono.setColour(TextButton::buttonOnColourId,theme::display);
            mono.setColour(TextButton::textColourOnId,theme::green);
            mono.onClick=[this]{command(jaras::CommandKind::masterMono);};addChildComponent(mono);
            peak=std::make_unique<meterDisplay::PeakReadout>([this]{return mixer.session.audio.heldPeak(id);},[this]{mixer.session.audio.clearPeak(id);});addAndMakeVisible(*peak);
            for (auto *button : {&fx, &mute, &solo, &record, &monitor, &phase}) {
                if (button != &phase || !id.empty()) addAndMakeVisible(button);
                button->getProperties().set("flat", true);
                button->getProperties().set("fontSize", 11);
                button->setWantsKeyboardFocus(false);
                button->setColour(TextButton::buttonColourId, theme::trackControl);
            }
            mute.setColour(TextButton::buttonOnColourId, Colour(0xffff4444));
            solo.setColour(TextButton::buttonOnColourId, theme::yellow);
            if (id.empty()) {
                // As on macOS, Main's M and S share the track strips' flat style.
                fx.getProperties().set("macMasterControl", true);
                fx.setColour(TextButton::textColourOffId, Colours::white);
                fx.setColour(TextButton::textColourOnId, Colours::black);
                mono.getProperties().set("flat", true);
                mono.setColour(TextButton::buttonColourId, Colours::transparentBlack);
                mono.setColour(TextButton::buttonOnColourId, Colours::transparentBlack);
                mono.setColour(TextButton::textColourOffId, Colours::white);
            }
            record.setColour(TextButton::textColourOffId, Colour(0xffff4444));
            record.setColour(TextButton::textColourOnId, Colours::black);
            phase.setComponentID("mixerPhase");
            phase.setTooltip(localization::translate("Invert polarity"));
            phase.setColour(TextButton::buttonOnColourId, theme::yellow);
            phase.setColour(TextButton::textColourOnId, Colours::black);
            phase.onClick = [this] { command(jaras::CommandKind::phase); };
            monitor.setComponentID("mixerInputMonitor");
            monitor.setTooltip(localization::translate("Input monitoring"));
            monitor.setColour(TextButton::buttonOnColourId, theme::green);
            monitor.setColour(TextButton::textColourOnId, Colours::black);
            monitor.onClick = [this] {
                if (auto *t = track()) try { mixer.session.setTrackInputMonitoring(id, !t->inputMonitoring.value_or(false)); }
                catch (const std::exception &e) { mixer.error(String::fromUTF8(e.what())); }
            };
            fx.onClick = [this] { mixer.openEffects(id,{}); };
            fxchain::bind(fx, mixer.session, id, [this](bool remove) { mixer.changeEffects(id, remove); },
                [this](String identity) {
                    try {
                        if (mixer.session.insertLibraryEffect(id, identity, {}, {}).isNotEmpty())
                            mixer.openEffects(id, {});
                    } catch (const std::exception &e) { mixer.error(String::fromUTF8(e.what())); }
                }, [this] { return mixer.nativePluginFavorites ? mixer.nativePluginFavorites() : StringArray{}; });
            mute.onClick = [this] { command(jaras::CommandKind::mute); };
            solo.onClick = [this] { command(jaras::CommandKind::solo); };
            mute.context = [this](Point<int>) { if (mixer.mapControl) mixer.mapControl(id, jaras::CommandKind::mute); };
            solo.context = [this](Point<int>) { if (mixer.mapControl) mixer.mapControl(id, jaras::CommandKind::solo); };
            fader.mapControl = [this] { if (mixer.mapControl) mixer.mapControl(id, jaras::CommandKind::volume); };
            mute.modifiedClick = [this](ModifierKeys mods) {
                if (!id.empty() && mods.isAltDown()) { mixer.session.setTrackSwitchExclusively(jaras::CommandKind::mute, id); return true; }
                if (id.empty() || !mods.isCtrlDown()) return false;
                command(jaras::CommandKind::mute, 0, true);
                return true;
            };
            solo.modifiedClick = [this](ModifierKeys mods) {
                if (!id.empty() && mods.isAltDown()) { mixer.session.setTrackSwitchExclusively(jaras::CommandKind::solo, id); return true; }
                if (id.empty() || !mods.isCtrlDown()) return false;
                command(jaras::CommandKind::solo, 0, true);
                return true;
            };
            record.setColour(TextButton::buttonOnColourId, Colour(0xffff1f1f));
            record.onClick = [this] {
                try {
                    mixer.session.cycleRecordArm(id, selection(), ModifierKeys::getCurrentModifiers().isShiftDown());
                } catch (const std::exception &e) {
                    mixer.error(String::fromUTF8(e.what()));
                }
            };
            record.context = [this](Point<int>) {
                RecordingOptionsPanel::show(mixer.session, id, selection(), record, mixer.error);
            };
            addAndMakeVisible(fader);
            fader.setComponentID("mixerFader");
            fader.getProperties().set("hozSplitFader", true);
            fader.setSliderStyle(Slider::LinearVertical);
            fader.setTextBoxStyle(Slider::NoTextBox, false, 0, 0);
            fader.setDoubleClickReturnValue(true, 1);
            fader.onDragStart = [this] { mixer.session.beginMixerGesture(jaras::CommandKind::volume,id); };
            fader.onDragEnd = [this] { mixer.session.endMixerGesture(); };
            fader.onValueChange = [this] { command(jaras::CommandKind::volume, fader.getValue()); };
            addChildComponent(teleprompterPatch);
            teleprompterPatch.setWantsKeyboardFocus(false);
            teleprompterPatch.getProperties().set("fontSize", 10);
            teleprompterPatch.onClick = [this] { if(mixer.specialAction)mixer.specialAction(id,"patch"); };
            addChildComponent(hozPatch);
            addChildComponent(hozEnvelope);
            for (auto *button : {&hozPatch, &hozEnvelope}) {
                button->getProperties().set("flat", true);
                button->getProperties().set("fontSize", 10);
                button->setWantsKeyboardFocus(false);
            }
            hozPatch.onClick = [this] { if (mixer.specialAction) mixer.specialAction(id, "patch"); };
            hozEnvelope.setTitle(localization::translate("Envelope"));
            hozEnvelope.getProperties().set("icon", "automationLanes");
            hozEnvelope.setColour(TextButton::buttonOnColourId, theme::green);
            hozEnvelope.setColour(TextButton::textColourOnId, Colours::black);
            hozEnvelope.onClick = [this] { if (mixer.specialAction) mixer.specialAction(id, "envelope"); };
            addAndMakeVisible(pan);
            pan.setComponentID("mixerPan");
            pan.setRange(-1, 1, .01);
            pan.setSliderStyle(Slider::RotaryHorizontalVerticalDrag);
            pan.getProperties().set("footerPan", true);
            pan.setTextBoxStyle(Slider::NoTextBox, false, 0, 0);
            pan.setDoubleClickReturnValue(true, 0);
            pan.onDragStart = [this] { mixer.session.beginMixerGesture(jaras::CommandKind::pan,id); };
            pan.onDragEnd = [this] { mixer.session.endMixerGesture(); };
            pan.onValueChange = [this] {
                repaint(panLabelBounds());
                command(jaras::CommandKind::pan, pan.getValue());
            };
            special=std::make_unique<SpecialTrackControls>(mixer.session,id,[this](ID id,String action){if(mixer.specialAction)mixer.specialAction(id,action);});addAndMakeVisible(*special);
            addChildComponent(rename);
            rename.navigate = [this](int direction) { mixer.navigateRename(id, direction); };
        }
        const jaras::Track *track() const {
            if(id.empty()) return &masterPresentation;
            if (const auto *song = mixer.session.song())
                for (const auto &track : song->tracks)
                    if (track.id == id)
                        return &track;
            return nullptr;
        }
        void refreshRecordArmIfNeeded(const std::set<ID>& affected) {
            if (affected.count(id)) refreshRecordArm();
        }
        void refreshRecordArm() {
            const bool automatic = mixer.session.recordArm(id) == 2;
            record.setButtonText(automatic ? "A" : "");
            record.getProperties().set("icon", automatic ? "" : "record.circle");
            record.setToggleState(mixer.session.recordingArmed(id), dontSendNotification);
            record.repaint();
        }
        void refresh() {
            const int blinkPhase = id.empty() && mixer.session.project().masterMute
                ? int(int64(Time::getMillisecondCounterHiRes() / 500.0) % 2) : -1;
            if (masterMuteBlinkPhase != blinkPhase) { masterMuteBlinkPhase = blinkPhase; repaint(); }
            peak->refresh();
            if(id.empty()) {
                const auto &project=mixer.session.project();
                masterPresentation.volume=project.masterVolume;masterPresentation.pan=project.masterPan;
                masterPresentation.mute=project.masterMute;masterPresentation.solo=project.masterSolo;
                masterPresentation.color=theme::mixerStripeSurface.getARGB() & 0xffffffu;
                if (masterPresentation.fxJSON != project.masterFXJSON) {
                    masterPresentation.fxJSON = project.masterFXJSON;
                    cachedFXRevision = ~uint64(0);
                }
                mono.setToggleState(project.masterMono,dontSendNotification);
                mono.setTooltip(project.masterMono ? String::fromUTF8("Mono - Alternar para estéreo")
                                                  : String::fromUTF8("Estéreo - Alternar para mono"));
            }
            if (const auto *t = track()) {
                const auto volume = mixer.session.trackDisplayVolume(id,t->volume);
                const bool shownMute = mixer.session.trackDisplayMute(id,t->mute), shownSolo = mixer.session.trackDisplaySolo(id,t->solo);
                const auto selected = !id.empty() && mixer.selectedTrack(id);
                const auto levels = mixer.session.audio.meterLevels(id);
                vu.refresh(mixer.session.audio.meterVUMean(id));
                fader.setLinked(t->stereoLinkPartner.has_value());
                if (const auto *song = mixer.session.song(); song && !id.empty())
                    fader.setGroupMain(trackTree::isGroupMain(*song, trackTree::index(*song, id)));
                else fader.setGroupMain(false);
                if (fader.isVisible() && fader.isVertical()) {
                    fader.setMeterLevels(levels);
                    fader.setGainReduction(mixer.session.audio.gainReduction(id));
                }
                if (teleprompterPatch.isVisible() && compactMeterRepaint.update(levels))
                    repaint(compactMeterBounds());
                if (lastRevision == mixer.session.revision && lastSelection == selected &&
                    lastVolume == volume && lastMute == shownMute && lastSolo == shownSolo && lastLocked == mixer.session.trackFaderLocked(id)) {
                    return;
                }
                lastRevision = mixer.session.revision; lastSelection = selected;
                lastVolume = volume; lastMute = shownMute; lastSolo = shownSolo; lastLocked = mixer.session.trackFaderLocked(id);
                fader.setValue(volume,dontSendNotification);
                fader.setEnabled(!mixer.session.trackFaderLocked(id));
                monitor.setEnabled(!t->receivesMain());
                monitor.setToggleState(!t->receivesMain() && t->inputMonitoring.value_or(false), dontSendNotification);
                pan.setValue(t->pan, dontSendNotification);
                mute.setToggleState(shownMute, dontSendNotification);
                solo.setToggleState(shownSolo, dontSendNotification);
                phase.setToggleState(t->phaseInverted.value_or(false), dontSendNotification);
                refreshRecordArm();
                const auto &settings = slotSettings();
                firstSlot = jlimit(0, maximumFirstSlot(), firstSlot);
                firstOutput = jlimit(0, maximumFirstOutput(), firstOutput);
                fx.setColour(TextButton::textColourOffId, fxchain::colour(settings, id.empty()));
                resized();repaint();
            }
        }
        void paintOverChildren(Graphics &g) override {
            const auto bounds = getLocalBounds().toFloat();
            if (libraryEffectOverStrip) {
                g.setColour(theme::green.withAlpha(.65f));
                g.drawRoundedRectangle(bounds.reduced(1), 5, 2);
            }
            if (!id.empty() || !mixer.session.project().masterMute) return;
            const bool bright = masterMuteBlinkPhase == 0;
            g.setColour(Colour(0xffff3b30).withAlpha(bright ? .28f : .04f));
            g.fillRoundedRectangle(bounds, 5);
            g.setColour(Colour(0xffff3b30).withAlpha(bright ? 1.f : .25f));
            g.drawRoundedRectangle(bounds.reduced(1), 5, 2);
        }
        void paint(Graphics &g) override {
            const auto *t = track();
            if (!t)
                return;
            const auto colour = theme::track(*t);
            const bool selected = mixer.selectedTrack(id);
            const bool stripeOnly = mixer.stripeOnly && !id.empty();
            const bool neutralSurface = stripeOnly || id.empty();
            const auto bounds = getLocalBounds().toFloat().reduced(.5f);
            const auto surface = neutralSurface ? theme::trackStripeSurface(stripeOnly && selected)
                : theme::selectedMixerSurface(colour.withAlpha(selected ? .42f : .30f), selected);
            const auto nameInk = neutralSurface || selected ? theme::surfaceText(surface) : Colours::white;
            g.setColour(surface);
            g.fillRoundedRectangle(bounds, 5.f);
            if (!neutralSurface) {
                g.setColour(colour);
                g.fillRoundedRectangle(2.f, 0.f, (float)std::max(1, getWidth() - 4), 2.f, 1.f);
            }
            if (teleprompterPatch.isVisible() && compactMeterBounds().contains(g.getClipBounds())) {
                meterDisplay::compactRail(g, compactMeterBounds().toFloat(), mixer.session.audio.meterLevels(id));
                return;
            }
            const auto &settings = slotSettings();
            const auto chain = list(get(settings, "inserted"));
            const auto geometry = layout();
            if (jaras::fixedTrackName(t->role).empty() && !geometry.slots.isEmpty()) {
                Graphics::ScopedSaveState saved(g);g.reduceClipRegion(geometry.slots.withWidth(getWidth()-4));
                for (int i = 0; i < visibleSlots(); ++i) {
                    const auto bounds=geometry.slots.withY(geometry.slots.getY()+i*21).withHeight(19).toFloat();
                    const int slot=firstSlot+i;
                    if (slot < chain.size()) {
                        const auto effect = chain[slot].toString();
                        paintSlot(g, bounds, effectTitle(settings, effect),
                            fxchain::enabled(settings, effect) ? SlotTone::effectEnabled : SlotTone::effectBypassed);
                    } else paintSlot(g, bounds, {}, SlotTone::empty);
                    if (effectDropSlot==slot || hoveredSlot==slot) {
                        g.setColour(effectDropSlot==slot ? theme::green.withAlpha(.3f) : Colours::white.withAlpha(.09f));
                        g.fillRoundedRectangle(bounds, 5.f);
                    }
                }
                if (maximumFirstSlot()>0) {
                    const float height=(float)geometry.slots.getHeight(),total=(float)totalSlots()*21;
                    const float thumb=std::min(height,height*height/total);
                    const float y=geometry.slots.getY()+(height-thumb)*firstSlot/maximumFirstSlot();
                    g.setColour(theme::green.withAlpha(.15f));g.fillRoundedRectangle(getWidth()-3.f,(float)geometry.slots.getY(),2,height,1);
                    g.setColour(theme::green);g.fillRoundedRectangle(getWidth()-3.f,y,2,thumb,1);
                }
            }
            const int bypassTop = geometry.bypass.getY();
            const int bypassHeight = geometry.bypass.getHeight();
            if (bypassHeight > 0 && jaras::fixedTrackName(t->role).empty()) {
                g.setColour(theme::line);
                g.drawHorizontalLine(bypassTop, 3.f, float(getWidth()-3));
                g.drawHorizontalLine(bypassTop + MixerSlotSections::bypassRowHeight - 1, 3.f, float(getWidth()-3));
                if (bypassHeight > MixerSlotSections::bypassRowHeight)
                    g.drawHorizontalLine(geometry.bypass.getBottom() - 1, 3.f, float(getWidth()-3));
                auto button = juce::Rectangle<float>(3.f, float(bypassTop+3), float(getWidth()-6), 19.f);
                paintSlot(g, button, "By All Fx", fxchain::stripBypassed(settings) ? SlotTone::bypassActive : SlotTone::routed);
                if (bypassHeight > MixerSlotSections::bypassRowHeight) {
                    const auto second = button.translated(0, MixerSlotSections::bypassRowHeight - 2);
                    if (id.empty())
                        paintSlot(g, second, "By Fx Session", flag(settings, "sessionFXBypassed") ? SlotTone::bypassActive : SlotTone::routed);
                    else
                        paintSlot(g, second, "Copy/Paste", SlotTone::routed);
                }
            }
            if (!geometry.sends.isEmpty())
                paintSlot(g, geometry.sends.toFloat(), "Sends", SlotTone::empty);
            if(!geometry.outputs.isEmpty()) {
                const auto outputs = outputPatches();
                const auto sends = sendSlots();
                const auto &incoming = busRows();
                const size_t populated = sends.empty() ? 0 : sends.size() - 1;
                const auto routing = routingRows(int(populated), int(outputs.size()));
                Graphics::ScopedSaveState saved(g);g.reduceClipRegion(geometry.outputs.withWidth(getWidth()-4));
                const int top = geometry.outputs.getY() - routing.viewportTop(firstOutput);
                for (const int divider : {routing.busIndex, routing.outputIndex}) {
                    if (divider < firstOutput) continue;
                    g.setColour(Colours::white.withAlpha(.22f));
                    g.drawHorizontalLine(top + routing.rowTop(divider) - 5,
                                         float(geometry.outputs.getX()), float(geometry.outputs.getRight()));
                }
                for (int i = firstOutput; i < routing.count; ++i) {
                    const int y = top + routing.rowTop(i);
                    if (y >= geometry.outputs.getBottom()) break;
                    const auto bounds = geometry.outputs.withY(y).withHeight(MixerRoutingRows::rowHeight).toFloat();
                    const auto row = size_t(i);
                    if (row < populated) {
                        const auto &slot = sends[row + 1];
                        const auto channel = slot.destination ? mixer.routingChannels.find(*slot.destination) : mixer.routingChannels.end();
                        paintSlot(g, bounds, channel == mixer.routingChannels.end() ? String::fromUTF8("—") : channel->second.label, SlotTone::routed);
                        continue;
                    }
                    const auto index = row - populated;
                    if (hasBus() && index == 0) {
                        paintSlot(g, bounds, "Bus", SlotTone::empty);
                        continue;
                    }
                    if (index < size_t(busRowCount())) {
                        paintSlot(g, bounds, incoming[index - 1].label, SlotTone::routed, true);
                        continue;
                    }
                    const auto &output = outputs[index - size_t(busRowCount())];
                    const String title=output.firstChannel==-2?"M-group":output.firstChannel==-1?localization::translate("None"):
                        output.firstChannel==0?"Main":String(output.firstChannel)+(output.channelCount==2?"+"+String(output.firstChannel+1):String{});
                    paintSlot(g, bounds, title, output.firstChannel == -1 ? SlotTone::empty : SlotTone::routed);
                }
                if (const int maximum = routing.maximumFirstRow(geometry.outputs.getHeight()); maximum > 0) {
                    const float height = float(geometry.outputs.getHeight());
                    const float thumb = std::min(height, height * height / std::max(1.f, float(routing.contentHeight())));
                    const float y = geometry.outputs.getY() + (height - thumb) * firstOutput / maximum;
                    g.setColour(theme::green.withAlpha(.15f));g.fillRoundedRectangle(getWidth()-3.f,(float)geometry.outputs.getY(),2,height,1);
                    g.setColour(theme::green);g.fillRoundedRectangle(getWidth()-3.f,y,2,thumb,1);
                }
            }
            if (teleprompterPatch.isVisible())
                meterDisplay::compactRail(g, compactMeterBounds().toFloat(), mixer.session.audio.meterLevels(id));
            if (fader.isVisible() && fader.isVertical()) drawFaderScale(g);
            const auto shownVolume = mixer.session.trackDisplayVolume(id,t->volume);
            const auto db = shownVolume > 0 ? String(Decibels::gainToDecibels(shownVolume), 1)
                                          : String::fromUTF8("−∞");
            g.setColour(Colours::white);
            if (pan.isVisible()) {
                g.setFont(theme::mediumFont(8));
                g.drawText(mixerPanText(pan.getValue()), panLabelBounds(), Justification::centred);
            }
            if (fader.isVisible() && fader.isVertical()) {
                const auto value = (shownVolume >= 1 ? "+" : "") + db;
                const String unit = mixer.focusedTrack ? " dB" : "";
                const auto valueFont = theme::semiboldFont(9.5f);
                const auto unitFont = theme::mediumFont(7.5f);
                const auto valueWidth = GlyphArrangement::getStringWidth(valueFont, value);
                const auto unitWidth = GlyphArrangement::getStringWidth(unitFont, unit);
                const auto bounds = gainReadoutBounds().toFloat();
                const float left = bounds.getCentreX() - (valueWidth + unitWidth) / 2.f;
                const int baseline = roundToInt(bounds.getCentreY() + (valueFont.getAscent() - valueFont.getDescent()) / 2.f);
                g.setFont(valueFont);
                g.drawSingleLineText(value, roundToInt(left), baseline);
                g.setColour(Colour(0xffa1aab4));
                g.setFont(unitFont);
                g.drawSingleLineText(unit, roundToInt(left + valueWidth), baseline);
            }
            g.setColour(nameInk);g.setFont(theme::semiboldFont(10));
            g.drawFittedText(text(t->name), geometry.name, Justification::centred, 1, 1.f);
            const int labelEnd = geometry.name.getBottom();
            g.setColour(Colours::white.withAlpha(.22f));
            g.drawHorizontalLine(labelEnd, 4.f, (float)getWidth() - 4.f);
            bool groupMain = false;
            if (!id.empty()) if (const auto* song = mixer.session.song()) {
                const auto index = trackTree::index(*song, id);
                groupMain = trackTree::isGroupMain(*song, index);
                if (index < song->tracks.size()) {
                    if (stripeOnly) {
                        Graphics::ScopedSaveState scope(g);
                        if (g.reduceClipRegion(getLocalBounds().withTrimmedTop(labelEnd + 1))) {
                            g.setColour(colour);
                            g.fillRoundedRectangle(bounds, 5.f);
                        }
                    }
                    g.setColour(stripeOnly ? theme::surfaceText(colour) : Colours::white.withAlpha(.8f));
                    g.setFont(theme::semiboldFont(11));
                    const int numberTop = mixer.focusedTrack ? labelEnd + 1 : std::max(labelEnd + 1, getHeight() - 15);
                    g.drawText(String(int(index) + 1).paddedLeft('0', 2), 3, numberTop, getWidth() - 6, 13,
                        Justification::centred);
                }
            }
            if (hasHozIcon()) {
                trackIcons::draw(g, t->displayedInstrumentIcon(groupMain), juce::Rectangle<int>((getWidth() - 24) / 2, geometry.controlsY, 24, 24).toFloat());
            } else if (mixer.focusedTrack && t && jaras::showsTrackInstrumentIcon(t->role) && !id.empty() && shows(HozMixerView::icon) && geometry.controlsHeight >= 158) {
                const int leading = mixer.focusedTrack ? 6 : 2;
                const int maxSide = mixer.focusedTrack ? 40 : getWidth() * 2 / 5;
                const int end = geometry.controlsY + geometry.controlsHeight - 8;
                const int controlsBottom = phase.isVisible() ? phase.getBottom() : solo.getBottom();
                const int scaleStart = fader.getX() - 27;
                const int side = jmin(maxSide, end - controlsBottom - 3, scaleStart - leading - 2);
                if (side >= 16)
                    trackIcons::draw(g, t->displayedInstrumentIcon(groupMain), juce::Rectangle<int>(leading, end - side, side, side).toFloat());
            }
        }
        void ensureControlLayout() {
            if (!controlLayoutPending) return;
            resized();
            if (!controlLayoutPending) repaint();
        }
        void resized() override {
            // Keep every strip's exact bounds, but only lay out controls that
            // can be seen. Scrolling repairs pending controls synchronously
            // before the viewport paints the newly exposed strips.
            controlLayoutPending=true;
            if(!id.empty() && !getBounds().intersects(mixer.viewport.getViewArea()))return;
            controlLayoutPending=false;
            const auto *t=track();const bool standard=t&&jaras::fixedTrackName(t->role).empty();
            const bool teleprompter=t&&jaras::isTeleprompterRole(t->role);
            const bool textTrack=teleprompter||(t&&t->role.id=="chords");
            const bool normal = standard && !id.empty();
            const bool metronome = t && t->role.id == "generatedClick";
            const bool muteSolo = standard || (t && (t->role.id == "timecode" || metronome || t->role.id == "programChange"));
            fx.setVisible(mixer.focusedTrack && standard && shows(HozMixerView::fx));
            record.setVisible(mixer.focusedTrack && normal && shows(HozMixerView::rec));
            monitor.setVisible(normal && t->role.id != "vinhetas" && shows(HozMixerView::inputMonitor));
            pan.setVisible(standard && shows(HozMixerView::pan));
            mono.setVisible(id.empty());
            fader.setVisible((teleprompter || (!textTrack && t && t->role.id != "programChange")) && shows(HozMixerView::fader));
            mute.setVisible(muteSolo && shows(HozMixerView::mute));
            solo.setVisible(muteSolo && (!t || t->role.id != "programChange") && shows(HozMixerView::solo));
            phase.setVisible(mixer.focusedTrack && normal && t->role.id != "vinhetas" && shows(HozMixerView::phase));
            vu.setVisible(!mixer.focusedTrack && shows(HozMixerView::vu));
            hozPatch.setVisible(false);
            hozEnvelope.setVisible(false);
            if (hozEnvelope.isVisible()) hozEnvelope.setToggleState(!automation::visible(*t).isEmpty(), dontSendNotification);
            const auto faderStyle = teleprompter ? Slider::RotaryVerticalDrag : Slider::LinearVertical;
            if(fader.getSliderStyle()!=faderStyle)fader.setSliderStyle(faderStyle);
            teleprompterPatch.setVisible(mixer.focusedTrack && teleprompter && shows(HozMixerView::patch));
            const auto geometry=layout();
            rename.layoutIn(geometry.name);
            if (vu.isVisible())
                vu.setBounds(4, geometry.controlsY - meterDisplay::vuStripHeight - 2, std::max(0, getWidth() - 8), meterDisplay::vuStripHeight);
            firstSlot=jlimit(0,maximumFirstSlot(),firstSlot);
            // Like the Mac, the Hoz Mixer's Click strip has no Insert button:
            // the Click is inserted from the track list, not from the mixer.
            const bool hideSpecial = metronome && !mixer.focusedTrack;
            const int top = geometry.controlsY + (hasHozIcon() ? 26 : 0);
            const int y = top;
            const int available = std::max(0, geometry.controlsY + geometry.controlsHeight - y);
            if (special) {
                if (metronome) special->setMixerMetronomeInsertOnly(false);
                special->setVisible(!standard && !teleprompter && !hideSpecial);
                special->setBounds((getWidth() - 44) / 2, y,
                    44, t && t->role.id == "programChange" ? 96 : 21);
                special->refresh();
            }
            peak->setVisible(!textTrack && t && t->role.id != "programChange" && shows(HozMixerView::peak));
            if (!mixer.focusedTrack) {
                auto switches = std::array{&mute, &solo, &monitor, &mono};
                const int count = static_cast<int>(std::count_if(switches.begin(), switches.end(),
                    [](const auto *control) { return control->isVisible(); }));
                const int controlsBottom = geometry.controlsY + geometry.controlsHeight;
                const int switchTop = controlsBottom - 21;
                int left = (getWidth() - (count * 22 + std::max(0, count - 1) * 2)) / 2;
                for (auto *control : switches) if (control->isVisible()) {
                    control->setBounds(left, switchTop, 22, 21);
                    left += 24;
                }
                const int faderBottom = count ? switchTop - 2 : controlsBottom;
                constexpr int panSize = 22;
                pan.setBounds((getWidth() - panSize) / 2, y + 10, panSize, panSize);
                const int faderTop = y + (pan.isVisible() ? panSize + 24 : 14);
                fader.setBounds((getWidth() - meterDisplay::hozFaderWidth) / 2, faderTop,
                                meterDisplay::hozFaderWidth, std::max(1, faderBottom - faderTop));
                constexpr int peakWidth = 42;
                peak->setBounds(fader.getX() + roundToInt(meterDisplay::hozMeterCentre) - peakWidth / 2,
                                faderTop - 12, peakWidth, 12);
                return;
            }
            const int buttonRows = phase.isVisible() ? 6 : 4;
            const int iconSpace = !id.empty() && shows(HozMixerView::icon) && t && jaras::showsTrackInstrumentIcon(t->role) && available >= 158 ? (mixer.focusedTrack ? 48 : getWidth() * 2 / 5 + 8) : 0;
            const int gap = jlimit(2, 5, (available - 12 - iconSpace - 21 * buttonRows) / buttonRows);
            const int buttonHeight = jlimit(12, 21, (available - 12 - iconSpace - buttonRows * gap) / buttonRows);
            const int step=buttonHeight+gap;
            fx.setBounds(4,y,22,buttonHeight);
            const int muteTop = y + (standard ? step : 25);
            mute.setBounds(4,muteTop,22,buttonHeight);
            solo.setBounds(4,muteTop+step,22,buttonHeight);
            mono.setBounds(4,y+3*step,22,buttonHeight);
            const int recordTop = y + 3 * step;
            record.setBounds(3,recordTop,25,buttonHeight);
            monitor.setBounds(4,recordTop+step,22,buttonHeight);
            phase.setBounds(4,recordTop+2*step,22,buttonHeight);
            const int faderOffset = jlimit(standard ? 49 : 38, standard ? 60 : 49, available - 115);
            const int panSize = jlimit(14, 24, faderOffset - 34);
            pan.setBounds(54+controlsOffset()-panSize/2,y+10,panSize,panSize);
            if(teleprompter) {
                teleprompterPatch.setBounds((getWidth()-44)/2,y,44,21);
                fader.setBounds(43+controlsOffset(),y+24,24,24);
            } else {
                const int scaleLeft = std::max(17 + controlsOffset(), record.getRight() + 5);
                const int faderWidth = std::min(getWidth(), meterDisplay::focusFaderWidth);
                const int faderLeft = std::min(scaleLeft + meterDisplay::faderScaleWidth + 2, getWidth() - faderWidth);
                fader.setBounds(faderLeft, y + faderOffset, faderWidth, std::max(1,available-faderOffset));
                const auto gain = gainReadoutBounds();
                peak->setBounds(gain.getX(), gain.getY() - 12, gain.getWidth(), 12);
            }
        }
        void mouseMove(const MouseEvent &event) override { const int next=slotAt(event.getPosition());if(next!=hoveredSlot){hoveredSlot=next;repaint();} }
        void mouseExit(const MouseEvent &) override {hoveredSlot=-1;repaint();}
        void mouseDown(const MouseEvent &event) override {
            dragging = false; pressedPower = false; pressedEffect.clear(); pressedSlot = slotAt(event.getPosition());
            const auto geometry = layout();
            const auto button = geometry.bypass.withY(geometry.bypass.getY()+3).withHeight(19);
            auto *row = track();
            const bool secondButton = geometry.bypass.getHeight() > MixerSlotSections::bypassRowHeight &&
                button.translated(0, MixerSlotSections::bypassRowHeight - 2).contains(event.getPosition());
            if (geometry.bypass.contains(event.getPosition()) && row && jaras::fixedTrackName(row->role).empty() &&
                (button.contains(event.getPosition()) || secondButton)) {
                pendingSelection = false;
                try {
                    if (secondButton && !id.empty()) {
                        if (event.mods.isRightButtonDown()) mixer.session.pasteMixerFX(id);
                        else if (event.mods.isLeftButtonDown()) mixer.session.copyMixerFX(id);
                    } else if (event.mods.isLeftButtonDown()) {
                        fxchain::toggleStripBypass(mixer.session, id, secondButton);
                    }
                } catch (const std::exception &e) { mixer.error(String::fromUTF8(e.what())); }
                return;
            }
            pressedOutput=geometry.sends.contains(event.getPosition()) || outputIndexAt(event.getPosition()) >= 0;
            if (pressedOutput) {
                pendingSelection = false;
                if (event.mods.isAltDown() && event.mods.isLeftButtonDown() && !event.mods.isPopupMenu()) {
                    pressedOutput = false;
                    const auto point = event.getPosition();
                    if (const auto send = sendAt(point)) removeRoutes(mixer, id, false, send->destination);
                    else if (busHeaderAt(point)) removeRoutes(mixer, id, true);
                    else {
                        const int row = outputIndexAt(point) - populatedSendCount() - 1;
                        if (hasBus() && isPositiveAndBelow(row, int(busRows().size())))
                            removeRoutes(mixer, id, true, busRows()[size_t(row)].id);
                    }
                    return;
                }
                if (event.mods.isPopupMenu()) {
                    pressedOutput = false;
                    if (busHeaderAt(event.getPosition())) showRoutePicker({}, true, event.getPosition());
                    else if (const auto slot = sendAt(event.getPosition())) showSendMenu(*slot);
                }
                return;
            }
            if (pressedSlot >= 0) {
                const auto settings = fxchain::settings(mixer.session, id);
                const auto chain = list(get(settings, "inserted"));
                if (pressedSlot < chain.size()) {
                    pressedEffect = chain[pressedSlot].toString();
                    pressedPower = powerBounds(pressedSlot).contains(event.getPosition());
                }
                if (event.mods.isPopupMenu()) { showEffectMenu(pressedEffect); pressedSlot=-1; pressedEffect.clear(); }
                return;
            }
            if (id.empty()) {
                if(event.mods.isPopupMenu())mixer.openContextMenu(id,event.getScreenPosition());
                return;
            }
            pendingSelection=mixer.selectedTrack(id)&&event.mods.isLeftButtonDown()&&!event.mods.isShiftDown()&&!event.mods.isCtrlDown()&&!event.mods.isPopupMenu();
            if(!pendingSelection)mixer.selectTrack(id, event.mods);
            if (event.mods.isPopupMenu()) mixer.openContextMenu(id,event.getScreenPosition());
            else dragging=event.mods.isLeftButtonDown();
        }

        void mouseDoubleClick(const MouseEvent &event) override {
            const auto *item = track();
            if (!item || !canRenameMixerTrack(*item) || !event.mods.isLeftButtonDown() ||
                event.mods.isAnyModifierKeyDown()) return;
            const auto space = layout().name;
            const int width = roundToInt(std::ceil(GlyphArrangement::getStringWidth(theme::semiboldFont(10), text(item->name))));
            if (space.withSizeKeepingCentre(std::min(width, space.getWidth()), space.getHeight())
                    .contains(event.getPosition())) beginRename();
        }
        void confirmRename() { rename.confirm(); }
        void beginRename() {
            const auto *t = track();
            const auto *song = mixer.session.song();
            const auto bounds = layout().name;
            if (id.empty() || !t || !song || !canRenameMixerTrack(*t)) return;
            dragging = pendingSelection = false;
            rename.open(bounds, text(t->name),
                [panel = Component::SafePointer<MixerPanel>(&mixer), project = mixer.session.project().id,
                 songID = song->id, target = id](String name) {
                    if (!panel || panel->session.project().id != project || !panel->session.song() ||
                        panel->session.song()->id != songID) return;
                    try { panel->session.renameTrack(target, name); panel->refresh(); }
                    catch (const std::exception &e) { panel->error(String::fromUTF8(e.what())); }
                });
        }

        void mouseDrag(const MouseEvent &e) override {
            if (!pressedPower && pressedEffect.isNotEmpty() && e.mods.isLeftButtonDown() && e.getDistanceFromDragStart() > 8) {
                auto description = object(); put(description, "type", "catlive-fx-copy");
                put(description, "project", text(mixer.session.project().id)); put(description, "source", text(id));
                put(description, "effect", pressedEffect);
                pressedEffect.clear(); pressedSlot = -1;
                Image preview(Image::ARGB, std::max(1,getWidth()-6),20,true);
                { Graphics g(preview);g.setColour(Colours::white);g.setFont(theme::semiboldFont(10));
                  g.drawText(effectTitle(fxchain::settings(mixer.session,id),str(description,"effect")),preview.getBounds().reduced(4,0),Justification::centredLeft,true); }
                mixer.startDragging(description, this, ScaledImage(preview),true); return;
            }
            if(dragging&&e.getDistanceFromDragStart()>8&&track()&&jaras::fixedTrackName(track()->role).empty()&&mixer.session.song()) {
                pendingSelection=false;dragging=false;std::set<ID> selected;for(const auto &t:mixer.session.song()->tracks)if(mixer.selectedTrack(t.id))selected.insert(t.id);mixer.startDragging(trackDrop::description(mixer.session.project(),*mixer.session.song(),id,selected),this);
            }
        }
        void mouseUp(const MouseEvent &e) override {
            if(pressedOutput) {
                pressedOutput=false;
                const auto released = e.getPosition();
                if (e.getDistanceFromDragStart() <= 8 && !e.mods.isPopupMenu() && mixer.specialAction &&
                    (layout().sends.contains(released) || outputIndexAt(released) >= 0))
                    mixer.specialAction(id, "patch");
                return;
            }
            if(pendingSelection&&e.getDistanceFromDragStart()<=8)mixer.selectTrack(id,e.mods);
            pendingSelection=false;
            if (pressedSlot >= 0 && !e.mods.isPopupMenu() && e.getDistanceFromDragStart() <= 8) {
                if (e.mods.isAltDown() || e.mods.isShiftDown()) {
                    if (pressedEffect.isNotEmpty()) changeEffect(pressedEffect,e.mods.isAltDown());
                } else if (pressedPower) {
                    if (powerBounds(pressedSlot).contains(e.getPosition())) changeEffect(pressedEffect, false);
                } else mixer.openEffects(id,pressedEffect.isEmpty() ? String("Library") : pressedEffect);
            }
            dragging = false; pressedPower = false; pressedSlot = -1; pressedEffect.clear();
        }
        bool isInterestedInDragSource(const SourceDetails &d) override {
            if (isLibraryEffectDrag(d.description) || isEffectDrag(d.description))
                return id.empty() || (track() && jaras::fixedTrackName(track()->role).empty());
            if(id.empty()) return false;
            return mixer.session.song()&&!trackDrop::source(d.description,mixer.session.project(),*mixer.session.song()).empty();
        }
        void itemDragEnter(const SourceDetails &d) override {itemDragMove(d);}
        void itemDragMove(const SourceDetails &d) override {
            const bool library = isLibraryEffectDrag(d.description);
            if (library || isEffectDrag(d.description)) {
                effectDropSlot = slotAt(d.localPosition);
                libraryEffectOverStrip = effectDropSlot < 0 && (library || !id.empty());
                mixer.dropPreview.reset(); mixer.blocked.clear(); repaint(); return;
            }
            if(id.empty()) return;
            if(!mixer.session.song())return;
            mixer.dropPreview=trackDrop::resolve(*mixer.session.song(),trackDrop::sources(d.description,mixer.session.project(),*mixer.session.song()),id,d.localPosition.x>getWidth()/2,d.localPosition.y<16);
            mixer.blocked=mixer.dropPreview?ID{}:id;mixer.repaint();
        }
        void itemDragExit(const SourceDetails &) override {effectDropSlot=-1;libraryEffectOverStrip=false;mixer.dropPreview.reset();mixer.blocked.clear();mixer.repaint();repaint();}
        void itemDropped(const SourceDetails &d) override {
            const bool library = isLibraryEffectDrag(d.description);
            if (library || isEffectDrag(d.description)) {
                const int slot = slotAt(d.localPosition); itemDragExit(d);
                const auto source = utf8(str(d.description, "source"));
                if ((!library && slot < 0 && id.empty()) || !isInterestedInDragSource(d)) return;
                auto settings = fxchain::settings(mixer.session, id);
                auto chain = list(get(settings, "inserted"));
                try {
                    const auto before = isPositiveAndBelow(slot, chain.size()) ? chain[slot].toString() : String();
                    if (library) {
                        mixer.session.insertLibraryEffect(id, str(d.description, "identity"), str(d.description, "preset"), before);
                    } else {
                        const auto effect = str(d.description, "effect");
                        if (source != id || slot < 0) {
                            mixer.session.copyEffect(source, effect, id, before);
                        } else if (effect != before && chain.contains(var(effect))) {
                            chain.removeFirstMatchingValue(var(effect));
                            chain.insert(before.isEmpty() ? chain.size() : chain.indexOf(var(before)), effect);
                            put(settings, "inserted", chain);
                            mixer.session.configureEffects(id, settings);
                        }
                    }
                } catch (const std::exception &e) { mixer.error(String::fromUTF8(e.what())); }
                refresh(); return;
            }
            if(id.empty()) return;
            itemDragMove(d);const auto destination=mixer.dropPreview;const ID song=mixer.session.song()?mixer.session.song()->id:ID{};itemDragExit(d);
            if(destination)try{mixer.session.editTrackHierarchy(song,[&](jaras::Song &s){trackDrop::apply(s,*destination,trackDrop::sources(d.description,mixer.session.project(),s));});}catch(const std::exception &e){mixer.error(String::fromUTF8(e.what()));}
        }
        bool scrollEffects(const MouseEvent &event, const MouseWheelDetails &wheel) {
            const auto areas = layout();
            const auto point = event.getPosition();
            const bool free = !mixer.focusedTrack && !mixer.mixerView.verticallyPinned;
            const bool vertical = !event.mods.isShiftDown() && wheel.deltaY != 0 &&
                                  std::abs(wheel.deltaY) >= std::abs(wheel.deltaX);
            if (!free && !vertical) return false;
            if (!areas.outputs.isEmpty() && areas.outputs.withWidth(getWidth()-4).contains(point)) {
                const auto rows = routingRows();
                const int maximum = rows.maximumFirstRow(areas.outputs.getHeight());
                if (maximum == 0) return false;
                if (free) {
                    const int row = rows.rowAt(point.y - areas.outputs.getY(), firstOutput);
                    const int sends = populatedSendCount();
                    if (row < 0 || (hasBus() && row == sends)) return false;
                    const int output = row - sends - busRowCount();
                    if (output >= 0) {
                        const auto patches = outputPatches();
                        if (size_t(output) >= patches.size() || patches[size_t(output)].firstChannel <= 0) return false;
                    }
                }
                if (vertical) {
                    firstOutput = jlimit(0, maximum, firstOutput + (wheel.deltaY < 0 ? 1 : -1));
                    repaint();
                }
                return true;
            }
            if (areas.slots.isEmpty() || !areas.slots.withWidth(getWidth()-4).contains(point)) return false;
            if (maximumFirstSlot() == 0) return false;
            if (free) {
                const int effects = list(get(slotSettings(), "inserted")).size();
                if (effects * MixerRoutingRows::stride - 2 <= areas.slots.getHeight() + 1) return false;
            }
            if (!vertical) return true;
            firstSlot = jlimit(0, maximumFirstSlot(), firstSlot + (wheel.deltaY < 0 ? 1 : -1));
            hoveredSlot = slotAt(event.getPosition()); repaint(); return true;
        }

      private:
        friend class MixerPanel;
        bool hasHozIcon() const {
            const auto* t = track();
            return !mixer.focusedTrack && t && jaras::showsTrackInstrumentIcon(t->role) && (mixer.mixerView.componentMask(id) & HozMixerView::icon) == 0;
        }
        bool shows(int component) const {
            return id.empty() || mixer.focusedTrack || (mixer.mixerView.componentMask(id) & component) == 0;
        }
        MixerPanel &mixer;
        ID id;
        bool controlLayoutPending=false;
        int masterMuteBlinkPhase = -1;
        jaras::Track masterPresentation; // View state only; Master is never added to the song's tracks.
        uint64 lastRevision = ~uint64(0);
        bool lastSelection = false, lastLocked = false, lastMute = false, lastSolo = false;
        double lastVolume = -1;
        meterDisplay::RepaintState compactMeterRepaint;
        meterDisplay::ClassicVU vu;
        mutable std::optional<std::string> cachedFX;
        mutable var cachedSettings;
        mutable uint64 cachedFXRevision = ~uint64(0);
        const var &slotSettings() const {
            if (cachedFXRevision == mixer.session.revision) return cachedSettings;
            const auto *t = track();
            const std::optional<std::string> empty;
            const auto &source = t ? t->fxJSON : empty;
            if (cachedFX != source) {
                cachedFX = source;
                cachedSettings = source ? JSON::parse(text(*source)) : var();
            }
            cachedFXRevision = mixer.session.revision;
            return cachedSettings;
        }
        void drawFaderScale(Graphics& g) {
            // Use JUCE's actual thumb travel, including the look-and-feel insets.
            const auto position = [this](int db) {
                const double gain = db == -60 ? 0. : std::pow(10., db / 20.);
                return fader.getY() + fader.getPositionOfValue(gain);
            };
            const float travel = position(-60) - position(12);
            // Track - I and the expanded mixer have a 128-point reference travel on Mac.
            // The compact Hoz Mixer reserves more room for its footer and uses 114.
            const double labelTravel = std::min<double>(travel, mixer.focusedTrack || layout().slots.getHeight() > 0 ? 128. : 114.);
            const float centre = mixer.focusedTrack ? (float)fader.getBounds().getCentreX() : fader.getX() + meterDisplay::hozMeterCentre;
            const int right = mixer.focusedTrack ? fader.getX() - 2 : roundToInt(centre - meterDisplay::railThickness / 2 - 2);
            meterDisplay::faderScale(g, float(right), travel, labelTravel, position);
        }
        juce::Rectangle<int> gainReadoutBounds() const {
            const int centre = mixer.focusedTrack ? fader.getBounds().getCentreX() : fader.getX() + roundToInt(meterDisplay::hozFaderCentre);
            return {centre - 21, fader.getY() - 11, 42, 10};
        }
        juce::Rectangle<int> panLabelBounds() const {
            return {pan.getBounds().getCentreX() - 26, pan.getY() - 10, 52, 10};
        }
        int controlsOffset() const { return 17 + std::max(0,(getWidth()-stripWidth)/2); }
        juce::Rectangle<int> compactMeterBounds() const {
            auto bounds = fader.getBounds();
            return {32 + controlsOffset(), bounds.getY(), 8, bounds.getHeight()};
        }
        bool dragging=false;
        int pressedSlot=-1, effectDropSlot=-1, firstSlot=0, hoveredSlot=-1;
        bool libraryEffectOverStrip = false;
        int firstOutput=0;
        bool pressedOutput=false, pressedPower=false;
        String pressedEffect;
        friend struct MasterMixerTests;
        bool pendingSelection=false;
        friend struct HozMixerFocusTests;
        std::vector<jaras::OutputPatch> outputPatches() const {
            if (!shows(HozMixerView::outputs)) return {};
            if(!id.empty()){const auto* value=track();return value?value->outputPatches():std::vector<jaras::OutputPatch>{};}
            const auto& p=mixer.session.project();if(p.masterOutputs)return *p.masterOutputs;
            std::vector<jaras::OutputPatch> result{p.masterPatch.value_or(jaras::OutputPatch{1,2})};
            if(p.masterSecondaryPatch)result.push_back(*p.masterSecondaryPatch);return result;
        }
        struct SendSlot {
            size_t slot;
            std::optional<ID> destination;
        };
        std::vector<SendSlot> sendSlots() const {
            if (!hasSends()) return {};
            const auto *row = track();
            if (id.empty()) {
                std::vector<const jaras::Track*> receivers;
                if (const auto *song = mixer.session.song())
                    for (const auto &target : song->tracks) if (target.receivesMain()) receivers.push_back(&target);
                std::stable_sort(receivers.begin(), receivers.end(), [](auto *a, auto *b) {
                    return a->routing->mainSendOrder.value_or(-1) < b->routing->mainSendOrder.value_or(-1);
                });
                std::vector<SendSlot> result{{receivers.size(), {}}};
                for (auto *target : receivers) result.push_back({result.size() - 1, target->id});
                return result;
            }
            if (!row || !jaras::fixedTrackName(row->role).empty()) return {};
            std::vector<SendSlot> result;
            const auto *routes = row->routing ? &row->routing->transmitters : nullptr;
            if (routes) for (size_t i = 0; i < routes->size(); ++i) {
                if ((*routes)[i]) result.push_back({i, (*routes)[i]});
            }
            const size_t next = result.empty() ? 0 : result.back().slot + 1;
            result.insert(result.begin(), {next, {}});
            return result;
        }
        const std::vector<RoutingChannel> &busRows() const {
            static const std::vector<RoutingChannel> empty;
            const auto found = mixer.busInputs.find(id);
            return found != mixer.busInputs.end() ? found->second : empty;
        }
        bool hasBus() const {
            const auto *row = track();
            return !id.empty() && hasSends() && row && row->role.id != "vinhetas";
        }
        int busRowCount() const { return hasBus() ? int(busRows().size()) + 1 : 0; }
        bool busHeaderAt(Point<int> position) const {
            return hasBus() && outputIndexAt(position) == populatedSendCount();
        }
        int populatedSendCount() const {
            if (!hasSends()) return 0;
            if (id.empty()) {
                const auto *song = mixer.session.song();
                return song ? int(std::count_if(song->tracks.begin(), song->tracks.end(),
                    [](const auto &row) { return row.receivesMain(); })) : 0;
            }
            const auto *row = track();
            return row && row->routing ? int(std::count_if(row->routing->transmitters.begin(),
                row->routing->transmitters.end(), [](const auto &destination) { return destination.has_value(); })) : 0;
        }
        int hardwareOutputCount() const {
            if (!shows(HozMixerView::outputs)) return 0;
            if (id.empty()) {
                const auto &project = mixer.session.project();
                return project.masterOutputs ? int(project.masterOutputs->size()) : 1 + int(project.masterSecondaryPatch.has_value());
            }
            const auto *row = track();
            if (!row) return 0;
            return row->outputs ? int(row->outputs->size()) : 1 + int(row->secondaryPatch.has_value());
        }
        bool hasSends() const {
            return shows(HozMixerView::sendSlots) &&
                (id.empty() || (track() && jaras::fixedTrackName(track()->role).empty()));
        }
        int outputIndexAt(Point<int> position) const {
            const auto bounds = layout().outputs;
            if (!bounds.contains(position)) return -1;
            return routingRows().rowAt(position.y - bounds.getY(), firstOutput);
        }
        MixerRoutingRows routingRows(int sends, int outputs) const {
            const int end = sends + busRowCount();
            return {end + outputs, hasBus() ? sends : -1, hasBus() || (id.empty() && hasSends()) ? end : -1};
        }
        MixerRoutingRows routingRows() const { return routingRows(populatedSendCount(), hardwareOutputCount()); }
        std::optional<SendSlot> sendAt(Point<int> position) const {
            const auto slots = sendSlots();
            if (slots.empty()) return {};
            if (layout().sends.contains(position)) return slots.front();
            const int index = outputIndexAt(position);
            if (index < 0 || size_t(index + 1) >= slots.size()) return {};
            return slots[size_t(index + 1)];
        }
        String getTooltip() override {
            const auto position = getMouseXYRelative();
            const auto row = outputIndexAt(position);
            if (row < 0) return {};
            if (const auto send = sendAt(position); send && send->destination) {
                const auto channel = mixer.routingChannels.find(*send->destination);
                return channel == mixer.routingChannels.end() ? String{} : channel->second.name;
            }
            const auto incoming = row - populatedSendCount() - 1;
            if (incoming >= 0 && incoming < int(busRows().size())) return busRows()[size_t(incoming)].name;
            return {};
        }
        static std::set<ID> routePeers(const jaras::Song &song, const ID &owner, bool receive) {
            std::set<ID> peers;
            if (owner.empty()) {
                if (!receive) for (const auto &track : song.tracks)
                    if (track.receivesMain()) peers.insert(track.id);
            } else {
                HozMixerTrackFilter::forEachConnection(song, [&](const auto &source, const ID &destination) {
                    if (receive && destination == owner) peers.insert(source.id);
                    if (!receive && source.id == owner) peers.insert(destination);
                });
                if (receive) for (const auto &track : song.tracks)
                    if (track.id == owner && track.receivesMain()) peers.insert(ID{});
            }
            return peers;
        }
        static void removeRoutes(MixerPanel &mixer, const ID &owner, bool receive, std::optional<ID> peer = {}) {
            const auto *current = mixer.session.song();
            if (!current || mixer.session.audio.isRecording()) return;
            auto peers = routePeers(*current, owner, receive);
            if (peer) {
                if (!peers.count(*peer)) return;
                peers = {*peer};
            }
            if (peers.empty()) return;
            const auto songID = current->id;
            try {
                mixer.session.editTrackSettings([&](jaras::Project &project) {
                    for (auto &song : project.songs) {
                        if (song.id != songID) continue;
                        for (auto &row : song.tracks) {
                            if (!row.routing || (row.id != owner && !peers.count(row.id))) continue;
                            auto &route = *row.routing;
                            if (owner.empty() || (row.id == owner && receive && peers.count(ID{}))) {
                                route.mainReceiveSlot.reset();
                                route.mainSendOrder.reset();
                            }
                            if (owner.empty()) continue;
                            const bool incoming = row.id == owner ? receive : !receive;
                            auto &slots = incoming ? route.receives : route.transmitters;
                            for (auto &value : slots) {
                                if (!value || (row.id == owner ? !peers.count(*value) : *value != owner)) continue;
                                value.reset();
                            }
                            if (!incoming) {
                                if (row.id == owner) {
                                    for (const auto &other : peers) { route.sendTaps.erase(other); route.sendGains.erase(other); route.sendChannels.erase(other); }
                                } else { route.sendTaps.erase(owner); route.sendGains.erase(owner); route.sendChannels.erase(owner); }
                            }
                        }
                    }
                }, true);
            } catch (const std::exception &error) { mixer.error(String::fromUTF8(error.what())); }
        }
        void updateSend(const SendSlot &slot, std::optional<ID> destination,
                        std::optional<jaras::TrackSendTap> tap = {}, std::optional<ID> sender = {}) {
            applySend(mixer, sender.value_or(id), slot, destination, tap);
        }
        static void applySend(MixerPanel &mixer, const ID &sourceID, const SendSlot &slot,
                              std::optional<ID> destination, std::optional<jaras::TrackSendTap> tap = {}) {
            if (!mixer.session.song() || mixer.session.audio.isRecording()) return;
            const auto activeSong = mixer.session.song()->id;
            try {
                mixer.session.editTrackSettings([&](jaras::Project &project) {
                    for (auto &song : project.songs) {
                        if (song.id != activeSong) continue;
                        if (sourceID.empty()) {
                            if (tap || slot.destination == destination) return;
                            jaras::Track *previous = nullptr, *target = nullptr;
                            int maxOrder = -1;
                            for (auto &row : song.tracks) {
                                if (row.receivesMain()) maxOrder = std::max(maxOrder, row.routing->mainSendOrder.value_or(-1));
                                if (slot.destination == row.id && row.receivesMain()) previous = &row;
                                if (destination == row.id && !row.receivesMain() && jaras::fixedTrackName(row.role).empty()) target = &row;
                            }
                            if ((slot.destination && !previous) || (destination && !target)) return;
                            const int order = previous ? previous->routing->mainSendOrder.value_or(maxOrder + 1) : maxOrder + 1;
                            if (previous) {
                                previous->routing->mainReceiveSlot.reset();
                                previous->routing->mainSendOrder.reset();
                            }
                            if (target) {
                                if (!target->routing) target->routing = jaras::TrackRouting{{}, {}};
                                auto &routing = *target->routing;
                                const auto free = std::find(routing.receives.begin(), routing.receives.end(), std::nullopt);
                                routing.mainReceiveSlot = int(free - routing.receives.begin());
                                if (free == routing.receives.end()) routing.receives.emplace_back();
                                routing.mainSendOrder = order;
                                target->inputMonitoring = false;
                                if (target->recordingChannels == 0) target->recordingChannels = 2;
                            }
                            return;
                        }
                        auto source = std::find_if(song.tracks.begin(), song.tracks.end(), [&](const auto &row) { return row.id == sourceID; });
                        if (source == song.tracks.end()) continue;
                        if (!source->routing) source->routing = jaras::TrackRouting{{}, {}};
                        auto &routing = *source->routing;
                        auto &sends = routing.transmitters;
                        if (!tap && destination) {
                            const auto target = std::find_if(song.tracks.begin(), song.tracks.end(),
                                [&](const auto &row) { return row.id == *destination; });
                            if (target == song.tracks.end() || target->id == sourceID || !jaras::fixedTrackName(target->role).empty() ||
                                (slot.destination != destination && std::find(sends.begin(), sends.end(), destination) != sends.end())) return;
                        }
                        if (sends.size() <= slot.slot) sends.resize(slot.slot + 1);
                        const auto before = sends[slot.slot];
                        if (before != slot.destination) return;
                        if (tap && destination) {
                            if (*tap == jaras::TrackSendTap::postFader) routing.sendTaps.erase(*destination);
                            else routing.sendTaps[*destination] = *tap;
                            return;
                        }
                        if (before == destination) return;
                        if (before) {
                            routing.sendTaps.erase(*before);
                            routing.sendGains.erase(*before);
                            routing.sendChannels.erase(*before);
                        }
                        sends[slot.slot] = destination;
                        for (auto &row : song.tracks) {
                            if (before && row.id == *before && row.routing)
                                for (auto &receive : row.routing->receives) if (receive == sourceID) receive.reset();
                            if (!destination || row.id != *destination) continue;
                            if (!row.routing) row.routing = jaras::TrackRouting{{}, {}};
                            auto &receive = row.routing->receives;
                            if (std::find(receive.begin(), receive.end(), sourceID) != receive.end()) continue;
                            const auto free = std::find_if(receive.begin(), receive.end(), [&](const auto &entry) {
                                return !entry && row.routing->mainReceiveSlot != int(&entry - receive.data());
                            });
                            if (free == receive.end()) receive.push_back(sourceID);
                            else *free = sourceID;
                        }
                        return;
                    }
                }, true);
            } catch (const std::exception &error) {
                mixer.error(String::fromUTF8(error.what()));
            }
        }
        void showSendMenu(const SendSlot &slot) {
            const auto *source = track();
            const auto *song = mixer.session.song();
            if (!source || !song) return;
            if (!slot.destination) { showSendPicker(slot); return; }
            using Tap = jaras::TrackSendTap;
            constexpr std::array<Tap, 4> modes{Tap::preFX, Tap::postFX, Tap::preFader, Tap::postFader};
            constexpr std::array<const char *, 4> titles{"Pre-FX", "Post-FX", "Pre-Fader", "Post-Fader"};
            PopupMenu menu;
            const auto current = source->routing ? source->routing->sendTap(*slot.destination) : Tap::postFader;
            if (!id.empty()) for (size_t i = 0; i < modes.size(); ++i) menu.addItem(int(i) + 1, titles[i], true, modes[i] == current);
            menu.addItem(5, localization::translate("Remove send"));
            menu.addSeparator();
            menu.addItem(6, localization::translate("Change destination"));
            menu.showMenuAsync(PopupMenu::Options().withTargetScreenArea(juce::Rectangle<int>(Desktop::getMousePosition().x, Desktop::getMousePosition().y, 1, 1)),
                [safe = Component::SafePointer<Strip>(this), slot, modes](int choice) {
                    if (!safe || choice == 0) return;
                    if (choice <= 4) safe->updateSend(slot, slot.destination, modes[size_t(choice - 1)]);
                    else if (choice == 5) removeRoutes(safe->mixer, safe->id, false, slot.destination);
                    else if (choice == 6) safe->showSendPicker(slot);
                });
        }
        void showSendPicker(const SendSlot &slot) {
            showRoutePicker(slot, false, layout().sends.getCentre());
        }
        void showRoutePicker(const SendSlot &slot, bool receive, Point<int> point) {
            const auto *source = track();
            const auto *song = mixer.session.song();
            if (!source || !song) return;
            const auto routed = routePeers(*song, id, receive);
            const bool replaceDestination = slot.destination.has_value();
            std::vector<SendPicker::Destination> rows;
            for (const auto &row : song->tracks) {
                const bool checked = routed.count(row.id) != 0;
                const auto &sender = receive ? row : *source;
                const auto &receiver = receive ? id : row.id;
                const bool groupOutput = !id.empty() && sender.parentTrackID == receiver && HozMixerTrackFilter::routesToParent(sender);
                const bool eligible = row.id != id && jaras::fixedTrackName(row.role).empty() && !groupOutput;
                rows.push_back({row.id, text(row.name), eligible && (!replaceDestination || !checked || slot.destination == row.id), checked});
            }
            if (receive) rows.push_back({{}, "Main", true, routed.count(ID{}) != 0});
            const auto project = mixer.session.project().id, songID = song->id;
            auto picker = std::make_unique<SendPicker>(rows, replaceDestination,
                [panel = Component::SafePointer<MixerPanel>(&mixer), owner = id, project, songID, slot, receive](ID other) {
                    const auto *current = panel ? panel->session.song() : nullptr;
                    if (!current || panel->session.project().id != project || current->id != songID) return false;
                    auto peers = routePeers(*current, owner, receive);
                    if (slot.destination) {
                        if (!peers.count(*slot.destination)) return false;
                        if (!peers.count(other)) applySend(*panel, owner, slot, other);
                    } else if (peers.count(other)) {
                        removeRoutes(*panel, owner, receive, other);
                    } else {
                        const auto &sourceID = receive ? other : owner;
                        const auto &targetID = receive ? owner : other;
                        size_t next = 0;
                        if (!sourceID.empty()) {
                            const auto sender = std::find_if(current->tracks.begin(), current->tracks.end(),
                                [&](const auto &row) { return row.id == sourceID; });
                            if (sender == current->tracks.end()) return false;
                            if (sender->routing) {
                                const auto &sends = sender->routing->transmitters;
                                next = size_t(std::find(sends.begin(), sends.end(), std::nullopt) - sends.begin());
                            }
                        }
                        applySend(*panel, sourceID, {next, {}}, targetID);
                    }
                    const auto *updated = panel ? panel->session.song() : nullptr;
                    return updated && updated->id == songID && routePeers(*updated, owner, receive).count(other) != 0;
                });
            const int columns = std::min(3, (int(rows.size()) + SendPicker::blockSize - 1) / SendPicker::blockSize);
            if (auto *host = getTopLevelComponent()) {
                picker->setSize(std::min(std::max(1, host->getWidth() - 48), std::max(1, columns) * 210 + 26),
                                std::min(std::max(1, host->getHeight() - 64), SendPicker::headingHeight +
                                         std::min(int(rows.size()), SendPicker::blockSize) * SendPicker::rowHeight + 34));
                const auto bounds = layout();
                const auto routing = routingRows();
                const auto busY = bounds.outputs.getY() + routing.rowTop(routing.busIndex) - routing.viewportTop(firstOutput);
                const auto area = receive ? bounds.outputs.withY(busY).withHeight(MixerRoutingRows::rowHeight).getIntersection(bounds.outputs) : bounds.sends;
                const auto anchor = host->getLocalArea(this, area.isEmpty() ? juce::Rectangle<int>(point.x, point.y, 1, 1) : area);
                static SendCalloutLook look;
                auto &popup = CallOutBox::launchAsynchronously(std::move(picker), anchor, host);
                popup.setLookAndFeel(&look);
                popup.setDismissalMouseClicksAreAlwaysConsumed(true);
            }
        }
        int maximumFirstOutput() const {
            return routingRows().maximumFirstRow(layout().outputs.getHeight());
        }
        struct StripLayout { juce::Rectangle<int> slots,name,outputs,bypass,sends;int controlsY=0,controlsHeight=0; };
        StripLayout layout() const {
            const int height=std::max(1,getHeight());
            const int vuHeight = mixer.focusedTrack || !shows(HozMixerView::vu) ? 0 : meterDisplay::vuStripHeight + 2;
            const auto sections=[&](int slots,int nameY,int controlsY,int controls) {
                const auto *row = track();
                const bool secondRow = id.empty() || (!mixer.focusedTrack && row && row->supportsMixerComponents());
                const bool sends = hasSends();
                // Leave the remaining space above bypass for inserts.
                const int routingHeight = mixer.focusedTrack ? -1 : routingRows().count > 0 || sends ? 78 + MixerSlotSections::routingDividerHeight : 0;
                const MixerSlotSections areas(slots, 1, secondRow, !mixer.focusedTrack, routingHeight);
                const int header = sends ? std::min(21, areas.outputs) : 0;
                const int routingY = 13 + slots - areas.outputs;
                return StripLayout{{3,13,std::max(0,getWidth()-6),shows(HozMixerView::fx) ? areas.plugins : 0},
                    {3,nameY,std::max(0,getWidth()-6),std::min(22,std::max(0,height-nameY))},
                    {3,routingY+header,std::max(0,getWidth()-6),areas.outputs-header},
                    {3,13+areas.plugins,std::max(0,getWidth()-6),shows(HozMixerView::fx) ? areas.divider : 0},
                    {3,routingY,std::max(0,getWidth()-6),header>=19?19:0},controlsY,controls};
            };
            const int inner=std::max(0,height-22-vuHeight);
            const int baseControls = std::min(standardControlsHeight, std::max(100, inner - 40));
            // Keep the FX slot, bypass, clipboard, and Sends visible when extending the rails.
            const int extra = mixer.focusedTrack ? 0 : std::clamp(inner - baseControls - 40 - 96, 0, 50);
            const int controls = baseControls + extra;
            const int slots = std::max(0, inner - controls - 40);
            // Grow the controls until the strip has enough room for a full FX row.
            if (!mixer.focusedTrack && slots < MixerRoutingRows::rowHeight) {
                const int controlsY = 4 + vuHeight;
                const int compactControls = std::min(controls, std::max(0, height - controlsY - 4 - 40));
                return sections(0, controlsY + compactControls + 4, controlsY, compactControls);
            }
            return sections(slots,13+slots+vuHeight+controls+4,13+slots+vuHeight,controls);
        }
        int totalSlots() const {
            const int minimum = mixer.focusedTrack ? 3 : std::max(6, (layout().slots.getHeight() + 20) / 21);
            return std::max(minimum, list(get(slotSettings(), "inserted")).size() + 1);
        }
        int maximumFirstSlot() const {
            const int height=layout().slots.getHeight();
            return height<=0?0:jlimit(0,totalSlots()-1,(totalSlots()*21-height+19)/21);
        }
        int visibleSlots() const {
            return std::min(totalSlots()-firstSlot,(layout().slots.getHeight()+20)/21);
        }
        int slotAt(Point<int> point) const {
            const auto bounds=layout().slots;
            if ((track() && !jaras::fixedTrackName(track()->role).empty()) || !bounds.contains(point))return -1;
            const int slot=firstSlot+(point.y-bounds.getY())/21;
            return slot<totalSlots()?slot:-1;
        }
        bool isEffectDrag(const var &description) const {
            return str(description,"type")=="catlive-fx-copy" && str(description,"project")==text(mixer.session.project().id);
        }
        bool isLibraryEffectDrag(const var &description) const {
            return str(description, "type") == "catlive-library-effect" && str(description, "project") == text(mixer.session.project().id);
        }
        static constexpr int powerWidth = 19;
        juce::Rectangle<int> powerBounds(int slot) const {
            const auto viewport = layout().slots;
            const int y = viewport.getY() + (slot - firstSlot) * 21;
            return viewport.getIntersection({viewport.getX(), y, powerWidth, 19});
        }
        enum class SlotTone { empty, routed, effectEnabled, effectBypassed, bypassActive };
        static void paintSlot(Graphics& g, juce::Rectangle<float> bounds, const String& title, SlotTone tone, bool receivedBus = false) {
            const bool enabled = tone == SlotTone::effectEnabled;
            const bool hasEffect = enabled || tone == SlotTone::effectBypassed;
            const auto level = int(theme::mixerStripeSurface.getRed()) - (tone == SlotTone::empty ? 11 : 0);
            const auto gray = [](int value) { return Colour(uint8(value), uint8(value), uint8(value)); };
            const Colour top = tone == SlotTone::bypassActive ? Colour(0xffffdf61) : hasEffect ? Colour(enabled ? 0xff26503b : 0xff693235) : gray(level + 6);
            const Colour bottom = tone == SlotTone::bypassActive ? Colour(0xffe2ae25) : hasEffect ? Colour(enabled ? 0xff163b2a : 0xff4c2023) : gray(level - 6);
            const Colour border = tone == SlotTone::bypassActive ? Colour(0xffffe990) : hasEffect ? Colour(enabled ? 0xff438a60 : 0xffa35357) : gray(level + 18);
            g.setGradientFill(ColourGradient(top, bounds.getX(), bounds.getY(), bottom, bounds.getX(), bounds.getBottom(), false));
            g.fillRoundedRectangle(bounds, 5.f);
            g.setColour(border);
            g.drawRoundedRectangle(bounds.reduced(.375f), 4.625f, .75f);
            if (hasEffect) {
                const auto button = bounds.removeFromLeft(float(powerWidth)).reduced(3.f, 2.f);
                g.setColour(Colours::white.withAlpha(.13f));
                g.fillRoundedRectangle(button, 3.f);
                g.setColour(gray(244));
                const auto center = button.getCentre();
                Path glyph;
                glyph.addCentredArc(center.x, center.y + .4f, 3.3f, 3.3f, 0,
                                    MathConstants<float>::pi * .25f, MathConstants<float>::pi * 1.75f, true);
                glyph.startNewSubPath(center.x, center.y - 4.1f);
                glyph.lineTo(center.x, center.y - .15f);
                g.strokePath(glyph, PathStrokeType(1.f, PathStrokeType::curved, PathStrokeType::rounded));
            }
            if (receivedBus) {
                const auto center = bounds.removeFromRight(13.f).getCentre();
                Path arrow;
                arrow.startNewSubPath(center.x + 3.f, center.y - 4.f);
                arrow.lineTo(center.x + 3.f, center.y + 2.f);
                arrow.lineTo(center.x - 3.f, center.y + 2.f);
                arrow.startNewSubPath(center.x - 1.f, center.y);
                arrow.lineTo(center.x - 3.f, center.y + 2.f);
                arrow.lineTo(center.x - 1.f, center.y + 4.f);
                g.setColour(theme::green);
                g.strokePath(arrow, PathStrokeType(1.f, PathStrokeType::curved, PathStrokeType::rounded));
            }
            if (title.isEmpty()) return;
            g.setColour(tone == SlotTone::bypassActive ? Colours::black : gray(244));
            g.setFont(theme::semiboldFont(10));
            g.drawFittedText(title, bounds.reduced(hasEffect ? 3.f : 5.f, 0.f).toNearestInt(), Justification::centred, 1, 1.f);
        }
        static String effectTitle(const var &settings, const String &key) {
            for (const auto &plugin : list(get(settings,"externalPlugins"))) if (key=="External:"+str(plugin,"id")) return str(plugin,"name");
            auto kind = key;
            auto parameters = settings;
            for (const auto &instance : list(get(settings, "instances"))) {
                if (key == "Native:" + str(instance, "id") || key == "Instance:" + str(instance, "id")) {
                    kind = str(instance, "kind");
                    parameters = get(instance, "settings");
                    break;
                }
            }
            const auto instrument = str(parameters, "instrumentID");
            return kind == "Instruments" && instrument.isNotEmpty() ? instrumentAssets::name(instrument) : kind;
        }
        void showEffectMenu(String key) {
            PopupMenu menu;
            std::vector<String> identities;
            fxchain::appendPluginCategories(menu, identities,
                mixer.nativePluginFavorites ? mixer.nativePluginFavorites() : StringArray{});
            if (key.isNotEmpty()) {
                const auto settings = fxchain::settings(mixer.session, id);
                menu.addSeparator();
                menu.addItem(1, "Bypass", true, !fxchain::enabled(settings, key));
                menu.addItem(2, localization::translate("Remover"));
            }
            const auto project = mixer.session.project().id;
            const ID song = mixer.session.song() ? mixer.session.song()->id : ID{};
            menu.showMenuAsync(PopupMenu::Options().withTargetComponent(this),
                [safe=Component::SafePointer<Strip>(this), key, identities = std::move(identities), project, song](int result) {
                if (!safe || result == 0 || safe->mixer.session.project().id != project ||
                    !safe->mixer.session.song() || safe->mixer.session.song()->id != song) return;
                if (result <= 2) safe->changeEffect(key, result == 2);
                else if (result >= 10 && size_t(result - 10) < identities.size()) {
                    try { safe->mixer.session.insertLibraryEffect(safe->id, identities[size_t(result - 10)], {}, key); }
                    catch (const std::exception &e) { safe->mixer.error(String::fromUTF8(e.what())); }
                }
            });
        }
        void changeEffect(const String &key,bool remove) {
            auto settings=fxchain::settings(mixer.session,id).clone();
            auto chain=list(get(settings,"inserted"));
            if (!chain.contains(var(key))) return;
            if(!remove) fxchain::setEnabled(settings,key,!fxchain::enabled(settings,key));
            else {
                chain.removeAllInstancesOf(var(key));put(settings,"inserted",chain);
                for(const auto property:{"instances","externalPlugins"}) {
                    auto entries=list(get(settings,property));
                    for(int i=entries.size();--i>=0;) if(key.endsWith(":"+str(entries[i],"id"))) entries.remove(i);
                    put(settings,property,entries);
                }
            }
            try { mixer.session.configureEffects(id,settings);refresh(); }
            catch(const std::exception &e) { mixer.error(String::fromUTF8(e.what())); }
        }

        std::unique_ptr<meterDisplay::PeakReadout> peak;
        std::unique_ptr<SpecialTrackControls> special;
        TextButton teleprompterPatch{"Patch"};
        TextButton hozPatch{"Patch"}, hozEnvelope;
        QuietButton fx{"FX"}, mute{"M"}, solo{"S"}, record{"REC"}, monitor{"I"}, phase{String::fromUTF8("Ø")}, mono;
        GainFader fader;
        ParameterSlider pan;
        InlineMixerTrackName rename;
        std::set<ID> selection() const {
            std::set<ID> targets{id};
            if (mixer.selectedTrack(id))
                if (const auto *song = mixer.session.song())
                    for (const auto &t : song->tracks) if (mixer.selectedTrack(t.id)) targets.insert(t.id);
            return targets;
        }
        void command(jaras::CommandKind kind, double value = 0, bool clearAll = false) {
            try {
                if(id.empty()) mixer.session.command(kind,{},value);
                else mixer.session.mixerCommand(kind,id,clearAll ? std::set<ID>{} : selection(),value,clearAll);
            } catch (const std::exception &e) {
                mixer.error(String::fromUTF8(e.what()));
            }
        }
    };
    Session &session;
    std::function<void(ID,String)> openEffects;
    std::function<void(ID, ModifierKeys)> selectTrack;
    std::function<void(String)> error;
    std::function<void(ID, bool)> changeEffects;
    std::function<bool(ID)> selectedTrack;
    std::function<void(ID,Point<int>)> openContextMenu;
    std::function<void(ID,String)> specialAction;
    std::function<bool(ID)> isTrackVisible;
    std::function<ID()> focusedTrack;
    ID lastFocusedTrack;
    bool masterRight=false,stripeOnly=false;
    double wheelRemainder=0;
    std::optional<trackDrop::Destination> dropPreview;ID blocked;
    MixerScrollLook scrollLook;
    struct MixerHorizontalScroll final : ScrollBar {
        MixerHorizontalScroll():ScrollBar(false) {}
        void mouseWheelMove(const MouseEvent &event,const MouseWheelDetails &wheel) override {
            if(event.mods.isShiftDown()) Component::mouseWheelMove(event,wheel);
            else ScrollBar::mouseWheelMove(event,wheel);
        }
    } horizontal;
    static constexpr int stripWidth=100,masterStripWidth=stripWidth*5/4;
    int retainedStripHeight = 600;
    double scrollAboveBottom = 0;
    static constexpr int standardControlsHeight = 205;
    // Keep three insert rows, bypass and routing above the fixed fader section.
    static constexpr int focusedStripHeight = 22 + standardControlsHeight + 40
        + 2 * (3 * MixerRoutingRows::stride) + MixerSlotSections::bypassRowHeight;
    double focusScrollPosition = 0;
    Component stripHost;
    std::unique_ptr<Strip> master;
    Label focusPlaceholder;
    struct MixerViewport final : Viewport {
        std::function<void()> moved;
        void mouseWheelMove(const MouseEvent &event,const MouseWheelDetails &wheel) override {
            Component::mouseWheelMove(event,wheel);
        }
        void visibleAreaChanged(const juce::Rectangle<int> &) override { if (moved) moved(); }
    } viewport;
    struct MixerTrackArea final : Component {
        std::function<void(const MouseEvent &)> doubleClicked;
        void mouseDoubleClick(const MouseEvent &event) override { if (doubleClicked) doubleClicked(event); }
    } content;
    OwnedArray<Strip> strips;
    void navigateRename(const ID &source, int direction) {
        const auto *song = session.song();
        const auto from = std::find(ids.begin(), ids.end(), source);
        if (!song || from == ids.end()) return;
        const int start = int(from - ids.begin());
        for (int index = start + direction; index >= 0 && index < (int)ids.size(); index += direction) {
            const ID target = ids[(size_t)index];
            const auto track = trackTree::index(*song, target);
            if (track >= song->tracks.size() || !canRenameMixerTrack(song->tracks[track])) continue;
            strips[start]->confirmRename();
            selectTrack(target, {});
            revealTrack(target);
            strips[index]->beginRename();
            return;
        }
    }
    std::vector<ID> ids;
    void timerCallback() override {
        if (isShowing()) {
            // Structure changes have a revision; audio level changes do not.
            // Avoid rebuilding the track ID list on every meter tick.
            if (structureRevision != session.revision || (focusedTrack && focusedTrack() != lastFocusedTrack)) {
                refresh(); structureRevision = session.revision;
            } else refreshVisible();
        }
    }
    uint64 structureRevision = ~uint64(0);
};
} // namespace catlive
