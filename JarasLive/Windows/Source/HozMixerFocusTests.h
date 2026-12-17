#pragma once
#include "MixerPanel.h"
#include "FloatingControlTests.h"
#include "FXSchema.h"

namespace catlive { struct HozMixerFocusTests { static void run(const File &directory); static void slotPower(); static void routes(); }; }
namespace catlive::hozMixerFocusTests {
using floatingControlTests::require;
template<typename Test> void registerTests(const File &directory,Test &test) {
    test("Horizontal fader fills both stereo lanes to the edges of the well", [] {
        for (bool trackScale : {false, true}) {
            Image image(Image::ARGB, 120, 18, true, SoftwareImageType{});
            {
                Graphics g(image);
                const std::array<float, 2> levels{1.f, .1f};
                meterDisplay::consoleFader(g, image.getBounds().toFloat(), false, 94.f, &levels, false, trackScale);
            }
            const auto greenAt = [&](int x, int y) {
                const auto colour = image.getPixelAt(x, y);
                return colour.getGreen() > colour.getRed() + 50;
            };
            require(greenAt(18, 1) && greenAt(18, 16), "Signal must reach both outer edges of the rail");
            require(greenAt(70, 2) && !greenAt(70, 15), "Stereo lanes must reflect their own level");
            require(image.getPixelAt(0, 0).isTransparent(), "The meter must follow the outline of the well");
            Graphics idle(image);
            meterDisplay::consoleFader(idle, image.getBounds().toFloat(), false, 94.f, nullptr, false, trackScale);
            for (const int x : {25, 112}) {
                const auto pixel = image.getPixelAt(x, 9);
                require(std::abs(int(pixel.getRed()) - int(pixel.getBlue())) < 10, "The silent horizontal rail must be neutral");
                for (const int y : {1, 4, 13, 16})
                    require(image.getPixelAt(x, y) == pixel, "The silent horizontal rail must have one flat colour");
            }
            const auto mark = image.getPixelAt(94, 9);
            require(mark.getRed() > mark.getGreen() && mark.getGreen() > mark.getBlue() + 50, "The grip retains its amber position mark");
        }
    });
    test("Hoz Mixer and Track-I fader grips are wide and see-through", [] {
        Image image(Image::ARGB, 22, 160, true, SoftwareImageType{});
        Graphics g(image);
        meterDisplay::consoleFader(g, image.getBounds().toFloat(), true, 80.f);
        const auto seeThrough = [&](int x, int y) { const int alpha = image.getPixelAt(x, y).getAlpha(); return alpha > 150 && alpha < 240; };
        require(seeThrough(3, 80) && seeThrough(18, 80) && seeThrough(7, 64) && seeThrough(7, 95),
                "The grip must stay visible and let the background show across its width and length");
        require(image.getPixelAt(7, 58).isTransparent() && image.getPixelAt(7, 101).isTransparent(),
                "The wide grip must end at the handle and keep the rest of the groove thin");
    });
    test("Fader grips change colour with the interface theme", [] {
        const bool wasLight = theme::background == theme::lightDarkBackground;
        const auto sample = [](bool vertical, bool light) {
            theme::setInterfaceTheme(light);
            Image image(Image::ARGB, vertical ? 22 : 160, vertical ? 160 : 22, true, SoftwareImageType{});
            Graphics g(image);
            meterDisplay::consoleFader(g, image.getBounds().toFloat(), vertical, 80.f);
            return vertical ? image.getPixelAt(8, 73) : image.getPixelAt(72, 9);
        };
        for (bool vertical : {false, true}) {
            const auto dark = sample(vertical, false);
            const auto light = sample(vertical, true);
            const auto restored = sample(vertical, false);
            theme::setInterfaceTheme(wasLight);
            require(light.getRed() > dark.getRed() + 30 && light.getGreen() > dark.getGreen() + 30 &&
                    light.getBlue() > dark.getBlue() + 30 && restored == dark,
                    "Light Dark must lighten the grip itself and Dark must restore its original colour");
        }
    });
    test("Track-I Sends and Bus keep checkbox selection and clear only their own routes", [] { HozMixerFocusTests::routes(); });
    test("FX slot power toggles bypass without opening the editor", [] { HozMixerFocusTests::slotPower(); });
    test("Hoz-Mixer retains controls when scrolling and ignores old slots-only settings",[&] {
        HozMixerFocusTests::run(directory);
    });
}
}

namespace catlive {
inline void HozMixerFocusTests::slotPower() {
    const auto require = floatingControlTests::require;
    auto drum = object();
    put(drum, "instrumentID", "drum-kit-1");
    require(MixerPanel::Strip::effectTitle(drum, "Instruments") == "Drum Kit 1", "Legacy instrument slot lost its timbre name");
    auto instance = object(); put(instance, "id", "test"); put(instance, "kind", "Instruments"); put(instance, "settings", drum);
    auto chain = object(); put(chain, "instances", Array<var>{instance});
    require(MixerPanel::Strip::effectTitle(chain, "Native:test") == "Drum Kit 1", "Dropped instrument slot must identify the timbre");
    auto project = floatingControlTests::fixture();
    auto effects = fxschema::defaults(true);
    put(effects, "inserted", Array<var>{"EQ"});
    put(effects, "eqEnabled", true);
    project.masterFXJSON = utf8(JSON::toString(effects));
    project.songs.front().tracks.front().fxJSON = project.masterFXJSON;
    Session session;
    session.inspection = true;
    session.audio.prepareOffline(48000);
    session.restoreSnapshot(ProjectCodec::encode(project));
    session.audio.setOffline(true);
    const auto track = project.songs.front().tracks.front().id;
    String opened;
    ID openedTrack;
    MixerPanel panel(session, [&](ID id, String effect) { opened = effect; openedTrack = id; },
                     [](ID, ModifierKeys) {}, [](String text) { throw std::runtime_error(utf8(text)); },
                     [](ID, bool) {}, [](ID) { return false; }, [](ID, Point<int>) {});
    panel.refresh();
    panel.setSize(450, 430);
    for (auto *strip : {panel.master.get(), panel.strips[0]}) {
        const auto id = strip == panel.master.get() ? ID{} : track;
        const auto slots = strip->layout().slots;
        require(!slots.isEmpty(), "FX slots must be visible");
        const auto power = strip->powerBounds(0).getCentre();
        const auto now = Time::getCurrentTime();
        const auto mouse = [&](Point<int> point, Point<int> down) {
            return MouseEvent(Desktop::getInstance().getMainMouseSource(), point.toFloat(),
                              ModifierKeys(ModifierKeys::leftButtonModifier), 1, 0, 0, 0, 0,
                              strip, strip, now, down.toFloat(), now, 1, point != down);
        };
        const auto samplePoint = Point<int>(slots.getRight() - 5, slots.getY() + 8);
        const auto before = strip->createComponentSnapshot(strip->getLocalBounds()).getPixelAt(samplePoint.x, samplePoint.y);
        strip->mouseDown(mouse(power, power));
        strip->mouseUp(mouse(power, power));
        require(!fxchain::enabled(fxchain::settings(session, id), "EQ") && opened.isEmpty(),
                "The power button must bypass only the specified insert without opening its editor");
        const auto after = strip->createComponentSnapshot(strip->getLocalBounds()).getPixelAt(samplePoint.x, samplePoint.y);
        require(before.getGreen() > before.getRed() && after.getRed() > after.getGreen(), "The bypassed slot must repaint red");
        strip->mouseDown(mouse(power, power));
        strip->mouseUp(mouse(power, power));
        require(fxchain::enabled(fxchain::settings(session, id), "EQ") && opened.isEmpty(), "A second click must re-enable the effect");
        const auto name = Point<int>(slots.getCentreX(), power.y);
        strip->mouseDown(mouse(name, name));
        strip->mouseUp(mouse(name, name));
        require(opened == "EQ" && openedTrack == id, "The name must open the associated plugin");
        opened.clear();
    }
    const auto group = panel.master->layout().bypass;
    require(group.getY() == panel.strips[0]->layout().bypass.getY() &&
            group.getHeight() == MixerSlotSections::bypassRowHeight + MixerSlotSections::sessionRowHeight,
            "Hoz Main must have both bypass controls with By All Fx aligned with the tracks");
    const auto clipboardClick = [&](MixerPanel::Strip &strip, int modifiers) {
        auto row = strip.layout().bypass;
        require(row.getHeight() == MixerSlotSections::bypassRowHeight + MixerSlotSections::sessionRowHeight,
                "A normal Hoz strip needs Copy/Paste below By All Fx");
        const auto point = Point<int>(row.getCentreX(), row.getBottom() - 10);
        const auto now = Time::getCurrentTime();
        const auto event = MouseEvent(Desktop::getInstance().getMainMouseSource(), point.toFloat(),
            ModifierKeys(modifiers), 1.f, 0.f, 0.f, 0.f, 0.f, &strip, &strip, now, point.toFloat(), now, 1, false);
        strip.mouseDown(event);
        strip.mouseUp(event);
    };
    const auto destination = project.songs.front().tracks[1].id;
    clipboardClick(*panel.strips[0], ModifierKeys::leftButtonModifier);
    clipboardClick(*panel.strips[1], ModifierKeys::rightButtonModifier);
    const auto pasted = fxchain::settings(session, destination);
    const auto copiedChain = list(get(pasted, "inserted"));
    require(copiedChain.size() == 1 && copiedChain[0].toString().startsWith("Native:") &&
            fxchain::enabled(pasted, copiedChain[0].toString()),
            "Hoz Copy/Paste must create an independent enabled copy");
    session.undo();
    require(list(get(fxchain::settings(session, destination), "inserted")).isEmpty(),
            "One undo must remove the pasted FX chain");
    const auto point = Point<int>(group.getCentreX(), group.getBottom()-10);
    const auto now = Time::getCurrentTime();
    const auto input = MouseEvent(Desktop::getInstance().getMainMouseSource(), point.toFloat(),
        ModifierKeys::leftButtonModifier, 1.f, 0.f, 0.f, 0.f, 0.f, panel.master.get(), panel.master.get(), now,
        point.toFloat(), now, 1, false);
    panel.master->mouseDown(input);
    require(flag(fxchain::settings(session, {}), "sessionFXBypassed") &&
            fxchain::stripBypassed(fxchain::settings(session, track)), "Hoz Main must switch the session bypass");
    panel.master->mouseUp(input);
    panel.setSize(650, 580);
    auto *main = panel.master.get();
    require(!main->layout().sends.isEmpty() && main->layout().sends.getY() == panel.strips[0]->layout().sends.getY(),
            "Main and track Sends must share one header baseline");
    require(main->sendAt(main->layout().sends.getCentre()).has_value(), "Main Sends header cannot be clicked");
    main->updateSend(main->sendSlots().front(), track);
    require(main->sendSlots().size() == 2 && main->sendSlots()[1].destination == track &&
            session.song()->tracks[0].receivesMain() && !session.song()->tracks[0].inputMonitoring.value_or(false),
            "Main Sends must create the reciprocal Main capture route");
    auto restored = ProjectCodec::decode(ProjectCodec::encode(session.project()));
    require(restored.songs[0].tracks[0].routing->mainSendOrder == 0, "Main send order must survive saving");
    main->updateSend(main->sendSlots().front(), track);
    require(main->sendSlots().size() == 2, "Main must not add a destination twice");
    main->updateSend(main->sendSlots()[1], {});
    require(!session.song()->tracks[0].receivesMain(), "Removing the Main send must clear the capture route");
}

inline void HozMixerFocusTests::routes() {
    const auto require = floatingControlTests::require;
    auto project = floatingControlTests::fixture();
    auto &tracks = project.songs.front().tracks;
    jaras::Track upstream;
    upstream.id = uuid();
    upstream.name = "Guide";
    upstream.role.id = "other";
    tracks.push_back(upstream);
    const ID owner = tracks[0].id, first = tracks[1].id, second = tracks[2].id, guide = tracks[3].id;
    tracks[3].routing.emplace().transmitters = {owner, first};
    Session session;
    session.inspection = true;
    session.audio.prepareOffline(48000);
    session.restoreSnapshot(ProjectCodec::encode(project));
    session.audio.setOffline(true);
    MixerPanel panel(session, [](ID, String) {}, [](ID, ModifierKeys) {},
        [](String message) { throw std::runtime_error(utf8(message)); },
        [](ID, bool) {}, [](ID) { return false; }, [](ID, Point<int>) {}, {}, {}, [owner] { return owner; });
    panel.setSize(460, 950);
    panel.refresh();
    auto strip = [&]() { return panel.strips[0]; };
    auto peers = [&](const ID &track, bool receive) { return MixerPanel::Strip::routePeers(*session.song(), track, receive); };
    auto altClick = [&](Point<int> point) {
        auto *target = strip();
        const auto now = Time::getCurrentTime();
        const auto mods = ModifierKeys(ModifierKeys::altModifier | ModifierKeys::leftButtonModifier);
        MouseEvent event(Desktop::getInstance().getMainMouseSource(), point.toFloat(), mods, 1, 0, 0, 0, 0,
                         target, target, now, point.toFloat(), now, 1, false);
        target->mouseDown(event);
        target->mouseUp(event);
        panel.refresh();
    };
    auto rowPoint = [&](int row) {
        auto *target = strip();
        auto area = target->layout().outputs;
        const auto rows = target->routingRows();
        return Point<int>(area.getCentreX(), area.getY() + rows.rowTop(row) - rows.viewportTop(target->firstOutput) + 7);
    };
    require(strip()->hasBus() && strip()->busRows().size() == 1 && strip()->busRows().front().id == guide,
            "Track-I must show the incoming route recorded by its source");
    strip()->showRoutePicker({}, false, strip()->layout().sends.getCentre());
    floatingControlTests::pump();
    auto *popup = dynamic_cast<CallOutBox *>(Component::getCurrentlyModalComponent());
    require(popup, "No Sends picker");
    const auto toggle = [&](const ID &id) {
        auto *box = dynamic_cast<ToggleButton *>(uiFeatureTests::find(*popup, "sendDestination:" + text(id)));
        require(box && box->isEnabled(), "Expected active checkbox");
        box->onClick();
        require(box->getToggleState() == (peers(owner, false).count(id) != 0), "Route check must match actual state");
        require(Component::getCurrentlyModalComponent() == popup, "Multi-select dismissed after one choice");
    };
    toggle(first); toggle(second); toggle(first); toggle(first);
    require(peers(owner, false) == std::set<ID>{first, second}, "Both selected send destinations must be present");
    popup->dismiss();
    floatingControlTests::pump();
    panel.refresh();
    altClick(rowPoint(0));
    require(peers(owner, false).size() == 1 && peers(owner, true) == std::set<ID>{guide}, "Alt-clicking a row removed other connections");
    altClick(strip()->layout().sends.getCentre());
    require(peers(owner, false).empty() && peers(owner, true) == std::set<ID>{guide}, "Alt-Sends affected Bus or kept an outgoing send");
    session.undo();
    panel.refresh();
    require(peers(owner, false).size() == 1, "The header clear must undo in one step");
    const auto sends = peers(owner, false);
    const auto bus = rowPoint(strip()->populatedSendCount());
    require(strip()->busHeaderAt(bus), "Bus header not hittable inside Track-I");
    altClick(bus);
    require(peers(owner, true).empty() && peers(owner, false) == sends && peers(guide, false) == std::set<ID>{first},
            "Alt-Bus must clear only this track's incoming routes");
}

inline void HozMixerFocusTests::run(const File &directory) {
    const auto require=floatingControlTests::require;
    auto project=floatingControlTests::fixture();
    for(int i=3;i<14;++i){auto track=project.songs[0].tracks[0];track.id=uuid();track.name="Track "+std::to_string(i);project.songs[0].tracks.push_back(track);}
    jaras::AudioClip inspectedClip;
    inspectedClip.id = uuid();
    inspectedClip.name = "Item";
    inspectedClip.startTime = 2;
    inspectedClip.duration = 1;
    project.songs[0].tracks[0].clips.push_back(inspectedClip);
    const auto preferences=directory.getNonexistentChildFile("hoz-focus-appearance",".json");
    constexpr float notch=60.f/256.f;
    require(Appearance(preferences).set("catlive.hozMixer.slotsOnly", true).wasOk(), "Could not create legacy settings");
    auto wheel=[&](Component &target,float delta,double seconds,int modifiers=ModifierKeys::shiftModifier,bool remapped=false) {
        const auto point=target.getLocalBounds().toFloat().getCentre(); const Time time((int64)std::llround(seconds*1000));
        MouseEvent event(Desktop::getInstance().getMainMouseSource(),point,ModifierKeys(modifiers),1,0,0,0,0,&target,&target,time,point,time,1,false);
        MouseWheelDetails details{};if(remapped)details.deltaX=delta;else details.deltaY=delta;target.mouseWheelMove(event,details);
    };
    auto check=[&](MixerPanel &panel,bool rendered=true) {
        if(!rendered) {
            require(!panel.isVisible() && panel.getHeight()==0,"The inactive docked Hoz-Mixer should be hidden with no allocated height");
            return;
        }
        for(auto *strip:{panel.master.get(),panel.strips[0]}) {
            const auto layout=strip->layout();
            require(strip->getLocalBounds().contains(layout.name),"Hoz-Mixer track name escaped the strip");
            require(strip->fader.isVisible() && strip->pan.isVisible() && !strip->fx.isVisible() && strip->peak->isVisible(),
                    "Scrolling must keep the fader, pan and peak visible while FX stays hidden in the Hoz Mixer");
            const auto fader = strip->fader.getBounds();
            require(strip->fader.isVertical() && strip->getLocalBounds().contains(fader),
                    "The vertical fader and its integrated meter fit inside the strip");
            strip->fader.setMeterLevels({.25f, .75f});
            require(strip->fader.meterLevels() == std::array<float, 2>{.25f, .75f},
                    "The fader retains independent left and right audio levels");
        }
    };
    {
        Session session;session.inspection=true;session.audio.prepareOffline(48000);
        session.restoreSnapshot(ProjectCodec::encode(project));session.audio.setOffline(true);session.dirty=false;
        Auth auth;Lighting lighting(session);Workspace workspace(session,auth,lighting,false,preferences);
        workspace.setSize(1366,900);workspace.setlistVisible=true;workspace.footerMixerVisible=false;workspace.resized();
        const auto* setlist = uiFeatureTests::find(workspace, "setlistPanel");
        require(setlist, "Setlist panel is missing");
        const int setlistHeight = setlist->getHeight();
        workspace.footerMixerVisible = true;
        for (const auto placement : {Workspace::SetlistPlacement::left, Workspace::SetlistPlacement::right}) {
            workspace.setlistPlacement = placement;
            workspace.resized();
            require(setlist->getHeight() == setlistHeight && setlist->getBottom() == workspace.footerBounds.getY(),
                    "The Setlist must keep its full height with a docked Hoz Mixer");
            require(!workspace.dockViewport.getBounds().intersects(setlist->getBounds()),
                    "The Hoz Mixer dock must stop at the Setlist divider");
        }
        auto &panel=*workspace.footerMixer;panel.setSize(640,350);check(panel);
        {
            using Signal = HozMixerView::Signal;
            jaras::Song routes;
            for (const auto *id : {"group", "line", "midi", "aux", "main-return", "stem", "notes", "none"}) {
                jaras::Track track;
                track.id = id;
                routes.tracks.push_back(track);
            }
            auto &tracks = routes.tracks;
            tracks[1].parentTrackID = tracks[0].id;
            tracks[1].inputPatch = jaras::OutputPatch{1, 2};
            tracks[1].routing.emplace().transmitters = {tracks[0].id};
            tracks[2].midiInput = 2;
            tracks[3].routing.emplace().receives = {std::nullopt, tracks[2].id};
            tracks[4].routing.emplace().mainReceiveSlot = 0;
            tracks[5].clips.emplace_back().audioFile = jaras::AudioFile{"guitar.wav"};
            tracks[6].clips.emplace_back().midi.emplace();
            tracks[6].recordingChannels = 0;
            auto matches = [&](Signal signal, HozMixerScope scope = HozMixerScope::all) {
                HozMixerView view;
                view.scope = scope;
                view.signal = signal;
                const HozMixerTrackFilter filter(routes, view);
                std::vector<ID> ids;
                for (const auto &track : tracks) if (filter.includes(track)) ids.push_back(track.id);
                return ids;
            };
            require(matches(Signal::all).size() == tracks.size() &&
                    matches(Signal::audio) == std::vector<ID>{"line"} &&
                    matches(Signal::midi) == std::vector<ID>{"midi"},
                    "Audio and MIDI must use assigned inputs, including empty tracks, independently of clip contents");
            require(matches(Signal::sends) == std::vector<ID>{"midi"} &&
                    matches(Signal::bus) == std::vector<ID>{"group", "aux"} &&
                    matches(Signal::bus, HozMixerScope::tracks) == std::vector<ID>{"aux"},
                    "Sends excludes Main Group, and Bus requires an incoming track signal");
            tracks[1].routing->transmitters.push_back(tracks[3].id);
            require(matches(Signal::sends) == std::vector<ID>{"line", "midi"},
                    "A track with a Main Group output and an additional send must appear in Sends");
            require(HozMixerView::savedSignal(3) == Signal::all && HozMixerView::savedSignal(4) == Signal::sends,
                    "Existing filter preferences must restore a single category or fall back to All");
            require(panel.viewButtons[panel.firstSignalButton].getName() == "All", "All must precede Audio");
            for (size_t i = 0; i < HozMixerView::signalOrder.size(); ++i) {
                panel.viewButtons[panel.firstSignalButton + i].onClick();
                require(panel.viewOptions().signal == HozMixerView::signalOrder[i], "Click did not change the signal filter");
                for (size_t j = 0; j < HozMixerView::signalOrder.size(); ++j)
                    require(panel.viewButtons[panel.firstSignalButton + j].getToggleState() == (i == j),
                            "Exactly the selected signal button must be highlighted");
            }
            panel.viewButtons[panel.firstSignalButton].onClick();
        }
        {
            auto &focus = *workspace.focusMixer;
            const auto previousSelection = workspace.selectedTrack;
            const bool focusWasVisible = workspace.focusVisible;
            workspace.selectedTrack = project.songs[0].tracks[0].id;
            if (!focusWasVisible) workspace.toggleFocus();
            else focus.refresh();
            workspace.refreshItemInspector();
            require(workspace.itemInspector.isVisible() && workspace.itemInspectorPrompt.isVisible() &&
                    !workspace.itemInspectorDetails.isVisible(), "Item Settings must prompt for a selection");
            require(focus.strips.size() == 1, "Track-I must show the selected channel alongside Main");
            for (const int height : {230, 500, 740}) {
                workspace.layoutItemInspector({0, 0, MixerPanel::focusWidth(), height});
                const auto faderBounds = [&](MixerPanel::Strip *strip) {
                    return workspace.getLocalArea(strip, strip->fader.getBounds());
                };
                const auto mainFader = faderBounds(focus.master.get());
                const auto trackFader = faderBounds(focus.strips[0]);
                workspace.selectedClips = {inspectedClip.id};
                workspace.refreshItemInspector();
                require(workspace.itemInspector.isVisible(), "Missing item card in Track-I");
                for (const auto *strip : {focus.master.get(), focus.strips[0]}) {
                    const auto geometry = strip->layout();
                    require(strip->fader.getX() - 2 - meterDisplay::faderScaleWidth >= strip->solo.getRight() + 4,
                            "Track-I must reserve a clear column between Solo and the +12 scale label");
                    require(strip->visibleSlots() >= 3 && !geometry.bypass.isEmpty() &&
                            !geometry.sends.isEmpty() && !geometry.outputs.isEmpty() && strip->fx.isVisible(),
                            "Both Track-I strips must retain their inserts, bypass, sends and output controls");
                }
                if (height == 740) {
                    auto* gain = workspace.itemInspectorGain.findChildWithID("itemInspectorGainKnob");
                    auto* pan = workspace.itemInspectorPan.findChildWithID("itemInspectorPanKnob");
                    require(gain && pan && gain->getWidth() == 24 && gain->getHeight() == 24 &&
                            gain->getBounds() == pan->getBounds() &&
                            workspace.itemInspectorGain.getX() == workspace.itemInspectorPan.getX(),
                            "Volume and Pan must have aligned 24-point inspector knobs");
                    require(workspace.itemInspectorDisclosure.getWidth() == workspace.itemInspectorDetails.getWidth() &&
                            (bool)workspace.itemInspectorDisclosure.getProperties()["plain"] &&
                            (bool)workspace.itemInspectorFX.getProperties()["plain"],
                            "The entire Item Settings header opens the card, with borderless header and FX controls");
                    const auto snapshot = workspace.itemInspector.createComponentSnapshot(workspace.itemInspector.getLocalBounds(), true, 2.f);
                    FileOutputStream image(directory.getChildFile("item-settings.png"));
                    require(image.openedOk() && PNGImageFormat().writeImageToStream(snapshot, image),
                            "Cannot capture Item Settings at desktop scale");
                }
                const auto selectedMainFader = faderBounds(focus.master.get());
                const auto selectedTrackFader = faderBounds(focus.strips[0]);
                require(selectedMainFader.getHeight() == mainFader.getHeight() &&
                        selectedTrackFader.getHeight() == trackFader.getHeight() &&
                        selectedMainFader.getY() == selectedTrackFader.getY(),
                        "Selecting an item must keep both faders at their normal height and aligned");
                if (height == 740) {
                    require(selectedMainFader == mainFader && selectedTrackFader == trackFader,
                            "With enough space only the FX area should contract");
                }
                const auto expandedHeight = workspace.itemInspector.getHeight();
                workspace.itemInspectorDisclosure.onClick();
                require(workspace.itemInspector.isVisible() && !workspace.itemInspectorDetails.isVisible() &&
                        workspace.itemInspector.getHeight() < expandedHeight, "Collapsing Item Settings must retain only its header");
                workspace.itemInspectorDisclosure.onClick();
                require(workspace.itemInspectorDetails.isVisible() && workspace.itemInspector.getHeight() == expandedHeight,
                        "Expanding Item Settings must restore its rows");
                workspace.selectedClips.clear();
                workspace.refreshItemInspector();
                require(workspace.itemInspector.isVisible() && workspace.itemInspectorPrompt.isVisible(),
                        "The empty Item Settings header must survive deselection");
            }
            workspace.selectedTrack = previousSelection;
            if (!focusWasVisible) workspace.toggleFocus();
            else focus.refresh();
        }
        {
            auto *trackStrip = panel.strips[0];
            panel.setSize(640, MixerPanel::minimumHeight());
            const auto iconTop = trackStrip->layout().controlsY;
            const juce::Rectangle<int> icon((trackStrip->getWidth() - 24) / 2, iconTop, 24, 24);
            require(trackStrip->hasHozIcon() && panel.stripHost.getBounds().contains(panel.getLocalArea(trackStrip, icon)),
                    "The minimum dock height must expose the whole track icon");
            require(panel.master->hasHozIcon() && panel.master->pan.getY() == trackStrip->pan.getY(),
                    "Main must show its waveform icon and align Pan with the tracks");
            const auto originalOptions = panel.viewOptions();
            auto hiddenIcons = originalOptions;
            hiddenIcons.hiddenComponents |= HozMixerView::icon;
            panel.setViewOptions(hiddenIcons);
            require(!panel.master->hasHozIcon() && !trackStrip->hasHozIcon(), "Track Icon must also apply to Main");
            panel.setViewOptions(originalOptions);
            require(panel.master->hasHozIcon() && panel.master->pan.getY() == trackStrip->pan.getY(),
                    "Restoring Track Icon must immediately realign the Main strip");
            const auto minimumFader = trackStrip->fader.getBounds();
            const auto routing = trackStrip->layout().outputs;
            const int footerGap = panel.getHeight() - panel.getLocalArea(trackStrip, minimumFader).getBottom();
            panel.setSize(640, 530);
            require(trackStrip->fader.getBounds() == minimumFader && trackStrip->layout().outputs == routing,
                    "Opening the dock must reveal retained controls without shrinking the fader or moving routing");
            require(footerGap == panel.getHeight() - panel.getLocalArea(trackStrip, minimumFader).getBottom(),
                    "The fader must stay anchored to the bottom as the dock is resized");
            require(trackStrip->visibleSlots() >= 6 &&
                    trackStrip->visibleSlots() * MixerRoutingRows::stride >= trackStrip->layout().slots.getHeight(),
                    "Empty FX slots must fill the space immediately above By All Fx");
            panel.setSize(640, 350);
        }
        {
            const auto mainWidth = panel.master->getWidth();
            const auto first = panel.strips[0];
            HozMixerView options;
            options.wide = true;
            panel.setViewOptions(options);
            panel.setSize(640, MixerPanel::minimumHeight());
            require(first == panel.strips[0] && first->getWidth() == mainWidth && panel.master->getWidth() == mainWidth,
                    "Wide channels must match the fixed Main strip width while preserving control instances");
            require(panel.strips[1]->getX() > first->getX() && panel.strips[1]->getY() == first->getY(),
                    "Hoz Mixer tracks must share a single row");
            panel.setViewOptions({});
            panel.setSize(640,350);
        }
        {
            FileOutputStream screenshot(directory.getChildFile("hoz-mixer-fader-meter.png"));
            require(screenshot.openedOk() && PNGImageFormat().writeImageToStream(panel.createComponentSnapshot(panel.getLocalBounds()),screenshot),
                    "Cannot save Hoz-Mixer meter layout screenshot");
        }
        auto *farStrip=panel.strips.getLast();
        for(int height=351;height<390;++height)panel.setSize(640,height);
        require(farStrip->controlLayoutPending,"Offscreen controls were relaid out for every height change");
        require(farStrip->getHeight()==panel.content.getHeight(),"Deferred controls must retain exact strip geometry");
        const auto farID=farStrip->id;
        panel.viewport.setViewPosition(panel.content.getWidth(),0);
        require(!farStrip->controlLayoutPending && farStrip->fader.isVisible() &&
                farStrip->getLocalBounds().contains(farStrip->fader.getBounds()),
                "Scrolling after resize must restore controls before drawing the newly exposed track");
        panel.viewport.setViewPosition(0,0);
        require(panel.strips.getLast()==farStrip && farStrip->id==farID,
                "Resizing or scrolling rebuilt a retained mixer strip");
        workspace.mixerHeightSetting=workspace.getHeight(); workspace.resized();
        require(panel.getHeight() == workspace.mixerHeightLimit &&
                panel.getY() == 0 && workspace.dockViewport.getY() == workspace.workspaceBounds.getY(),
                "A tall mixer must cover the region lanes up to the transport");
        for(auto *strip:panel.strips)require(strip->getLocalBounds().contains(strip->layout().name),"Resizing clips the track name");
        panel.setSize(640,350);
        const auto firstID=project.songs[0].tracks[0].id,secondID=project.songs[0].tracks[1].id;
        workspace.selectedTracks={firstID,secondID};workspace.selectedTrack=firstID;
        auto *firstStrip=panel.strips[0];const auto point=firstStrip->layout().name.getCentre().toFloat();
        const Time now=Time::getCurrentTime();
        MouseEvent press(Desktop::getInstance().getMainMouseSource(),point,ModifierKeys(ModifierKeys::leftButtonModifier),1,0,0,0,0,firstStrip,firstStrip,now,point,now,1,false);
        firstStrip->mouseDown(press);
        require(workspace.selectedTracks.size()==2,"Mouse-down collapsed the track selection before a drag");
        firstStrip->mouseUp(press);
        require(workspace.selectedTracks==std::set<ID>{firstID},"Click release did not select only the clicked track");
        const auto snapshot=JSON::toString(session.snapshot());const auto revision=session.revision;
        const auto undo=session.canUndo(),redo=session.canRedo();
        {
            auto options = panel.viewOptions();
            options.toggleComponent(firstID, HozMixerView::mute);
            workspace.updateHozMixerView(options);
            require(!panel.strips[0]->mute.isVisible() && panel.strips[1]->mute.isVisible(),
                    "A per-track component toggle must affect only the targeted Hoz Mixer strip");
            require(session.song()->tracks[0].showsComponent(HozMixerView::mute),
                    "Hoz Mixer component choices must leave Track Mixer controls unchanged");
            require(workspace.readHozMixerTrackOverrides() == options.trackOverrides,
                    "Hoz Mixer component choices must survive reload");
            options.toggleComponent(firstID, HozMixerView::mute);
            workspace.updateHozMixerView(options);
            require(panel.strips[0]->mute.isVisible(), "Re-enabling a Hoz Mixer component must restore it immediately");
        }
        auto &fader=panel.strips[0]->fader;auto &pan=panel.strips[0]->pan;
        const auto gain=fader.getValue(),panValue=pan.getValue();
        // Repeated Shift-wheel scrolls retain the full controls in both presentations.
        const std::vector<Component*> targets{&fader,&pan,&panel.strips[0]->mute,&panel.horizontal,&panel.viewport};
        for (size_t i = 0; i < targets.size(); ++i) {
            wheel(*targets[i], -notch, 10 + i * .05);
            check(panel);
        }
        require(fader.getValue() == gain && pan.getValue() == panValue, "Scrolling changed track controls");
        const auto checkFreeScroll = [&](MixerPanel* surface) {
            const auto previousBounds = surface->getBounds();
            surface->setSize(640, 350);
            auto &pin = surface->viewButtons[MixerPanel::pinButton];
            require(pin.getToggleState() && pin.getRight() > surface->viewButtons[MixerPanel::firstWidthButton+1].getRight(),
                    "The pin starts on at the right end of the toolbar");
            pin.onClick();
            const auto sendWheel = [&](Point<int> at, float x, float y) {
                const auto pos = at.toFloat();
                const auto now = Time::getCurrentTime();
                MouseEvent event(Desktop::getInstance().getMainMouseSource(),pos,ModifierKeys(),1,0,0,0,0,
                                 surface,surface,now,pos,now,0,false);
                surface->mouseWheelMove(event, {x,y,false,true,false});
            };
            surface->viewport.setViewPosition(0,0);
            const int initialY = surface->master->getY();
            sendWheel(pin.getBounds().getCentre(),-.1f,.2f);
            require(surface->master->getY()==initialY && surface->viewport.getViewPositionX()==0,
                    "Scrolling the fixed toolbar must leave the mixer in place");
            auto body = surface->getLocalPoint(surface->master.get(), surface->master->layout().name.getCentre());
            sendWheel(body,-.1f,.2f);
            require(!pin.getToggleState() && surface->master->getY()>initialY &&
                    surface->viewport.getY()==surface->master->getY() && surface->viewport.getViewPositionX()>0,
                    "Unpinned diagonal scrolling must move the Main and tracks together");
            for (int step=0;step<12;++step)
                sendWheel(surface->stripHost.getBounds().getBottomLeft()+Point<int>(10,-10),0,.8f);
            auto *channel = surface->master.get();
            const auto slot = surface->getLocalPoint(channel,channel->layout().slots.getCentre());
            const int atSlots = channel->getY();
            sendWheel(slot,0,-.4f);
            require(channel->getY()<atSlots,"An empty FX list must leave free scrolling with the mixer");
            pin.onClick();
            require(pin.getToggleState() && channel->getY()==initialY,"Repinning must restore the bottom anchor");
            surface->setBounds(previousBounds);
        };
        checkFreeScroll(&panel);
        workspace.showDetachedMixer();
        auto *floating=dynamic_cast<MixerPanel*>(workspace.floatingWindows.at("Mixer")->getContentComponent());
        require(floating,"Detached Hoz-Mixer was not created");
        checkFreeScroll(floating);
        for (int i = 0; i < 4; ++i) wheel(floating->horizontal, -notch, 12 + i * .05, ModifierKeys::shiftModifier, true);
        check(*floating); check(panel, false);
        workspace.floatingWindows.at("Mixer")->setVisible(false);
        workspace.mixerDetached=false;workspace.footerMixerVisible=true;workspace.resized();check(panel);
        require(!session.dirty && session.revision==revision && session.canUndo()==undo && session.canRedo()==redo &&
                JSON::toString(session.snapshot())==snapshot,"Hoz-Mixer presentation modified the project, Undo, or audio settings");
    }
    auto otherProject=project;otherProject.id=uuid();otherProject.name="Different project";
    Session restored;restored.inspection=true;restored.audio.prepareOffline(48000);
    restored.restoreSnapshot(ProjectCodec::encode(otherProject));restored.audio.setOffline(true);
    Auth auth;Lighting lighting(restored);Workspace reopened(restored,auth,lighting,false,preferences);
    reopened.setSize(1366,900);reopened.footerMixerVisible=true;reopened.resized();check(*reopened.footerMixer);
}
}
