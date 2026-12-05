#pragma once
#include "FloatingShortcuts.h"
#include "UIFeatureTests.h"
#include "PlaylistEditor.h"
#include "ItemTunerPanel.h"
#include "TrackEditing.h"
namespace catlive::floatingControlTests {
inline void require(bool okay, const char *message) { if (!okay) throw std::runtime_error(message); }
inline void pump() {
    for (int i=0;i<8;++i) { MSG m; while(PeekMessage(&m,nullptr,0,0,PM_REMOVE)){TranslateMessage(&m);DispatchMessage(&m);} Thread::sleep(2); }
}
inline jaras::Project fixture() {
    jaras::Project p; p.id=uuid();p.name="Floating control regression";
    jaras::Song s;s.id=uuid();s.name="Song";s.duration=30;
    for(int i=0;i<3;++i){jaras::Track t;t.id=uuid();t.name="Track "+std::to_string(i);t.role.id="other";s.tracks.push_back(t);}
    s.parts={{uuid(),"First",0,15},{uuid(),"Second",15,30}};
    p.songs={s};p.savedCursor=jaras::SavedProjectCursor{s.id,0};return p;
}
template <typename Test> void registerTests(const File &directory, Test &test) {
    test("Linked track pan follows each mixer change from either side", [&] {
        auto project = fixture();
        const auto& song = project.songs.front();
        const ID left = song.tracks[0].id, right = song.tracks[1].id;
        const std::set<ID> linked{left, right};
        trackEditing::link(project, song.id, linked, 1, 0x5685ca);
        Session session; session.inspection = true; session.audio.prepareOffline(48000);
        session.restoreSnapshot(ProjectCodec::encode(project));
        session.beginMixerGesture(jaras::CommandKind::pan, left);
        session.mixerCommand(jaras::CommandKind::pan, left, linked, -.38);
        require(std::abs(session.song()->tracks[0].pan + .38) < 1e-8 &&
                std::abs(session.song()->tracks[1].pan - .38) < 1e-8, "The right pan must mirror before release");
        session.endMixerGesture();
        session.beginMixerGesture(jaras::CommandKind::pan, right);
        session.mixerCommand(jaras::CommandKind::pan, right, {right}, -.21);
        require(std::abs(session.song()->tracks[0].pan - .21) < 1e-8 &&
                std::abs(session.song()->tracks[1].pan + .21) < 1e-8, "The left pan must mirror before release");
        session.endMixerGesture();
    });
    test("Marker shortcut modal focuses the name before the first typed character", [&] {
        Component host; host.setWantsKeyboardFocus(true); host.setSize(900,650);
        host.addToDesktop(ComponentPeer::windowIsTemporary);host.setVisible(true);host.grabKeyboardFocus();pump();
        auto panel=std::make_unique<RegionEditor>("Marker",0xff0000,false,[](String,unsigned,bool){},[]{},false);
        ModalSheet::open(host,"Marker",std::move(panel),380,330);pump();
        auto *editor=dynamic_cast<TextEditor *>(uiFeatureTests::find(host,"nameColourName"));
        require(editor && editor->hasKeyboardFocus(false),"Marker name did not receive modal focus");
        require(host.getPeer()->handleKeyPress(KeyPress('x',ModifierKeys(),L'x')),"First marker character was not handled");
        require(editor->getText()=="x","Typing did not replace the selected marker name");
        ModalSheet::dismiss(*editor);pump();
        require(!Component::getCurrentlyModalComponent(),"Marker modal did not dismiss");
    });
    test("Tap tempo matches Mac rounding, accidental taps, idle reset and limits", [] {
        for(auto measured:{123.2,123.8}){TapTempo tap;require(!tap.tap(0),"First tap must not change tempo");require(tap.tap(60/measured)==std::round(measured),"Mac rounding differs");}
        TapTempo tap;tap.tap(0);require(tap.tap(.5)==120 && tap.tap(1)==120,"Average differs");
        require(!tap.tap(1.01) && tap.tap(1.5)==120,"Accidental tap changed the clock");
        require(!tap.tap(6) && tap.tap(7)==60,"Idle reset differs");
        tap={};tap.tap(0);require(tap.tap(.09)==600,"Fast taps must clamp");
        tap={};tap.tap(0);require(tap.tap(2)==60,"Slow taps must clamp");
        require(!tap.tap(10000, "remote") && tap.tap(10000.5, "remote")==120, "Clock domains must start independently");
        require(!tap.tap(10000.5, "remote") && !tap.tap(9999, "remote") && tap.tap(10001, "remote")==120,
                "Duplicate and delayed packets must not reset the estimator");
    });
    test("Delete preserves track selection after cancel or a declined edit and retries with one Undo", [&] {
        Session session;session.inspection=true;session.audio.prepareOffline(48000);
        auto p=fixture();auto &tracks=p.songs[0].tracks;
        tracks[1].parentTrackID=tracks[0].id;tracks[1].patch=jaras::OutputPatch{-2,2};
        jaras::AudioClip clip;clip.id=uuid();clip.name="Item";clip.duration=3;tracks[1].clips={clip};
        tracks[1].fxJSON=utf8(JSON::toString(fxschema::defaults()));
        session.restoreSnapshot(ProjectCodec::encode(p));session.audio.setOffline(true);
        Auth auth;Lighting lighting(session);Workspace w(session,auth,lighting,false,directory.getNonexistentChildFile("delete-selected",".json"));w.setSize(1366,768);
        const auto before=JSON::toString(session.snapshot());
        const auto id0=tracks[0].id,id1=tracks[1].id,remaining=tracks[2].id;
        auto select=[&](const ID &id,int flags){auto *row=uiFeatureTests::find(w,"trackRow:"+text(id));require(row,"Track row missing");Point<float> at{15,10};row->mouseDown(MouseEvent(Desktop::getInstance().getMainMouseSource(),at,ModifierKeys(flags|ModifierKeys::leftButtonModifier),1,0,0,0,0,row,row,Time::getCurrentTime(),at,Time::getCurrentTime(),1,false));};
        select(id0,0);select(id1,ModifierKeys::ctrlModifier);
        require(list(get(w.diagnostics(),"selectedTracks")).size()==2,"Fixture did not select two tracks");
        auto request=[&] {
            require(w.keyPressed(KeyPress(KeyPress::deleteKey)),"Delete was not handled after the previous confirmation");pump();
            auto *modal=Component::getCurrentlyModalComponent();require(modal,"Delete skipped confirmation");
            require(session.song()->tracks.size()==3,"Tracks removed before confirmation");
            return modal;
        };
        auto click=[&](Component *modal,const String &componentID) {
            auto *button=dynamic_cast<Button *>(uiFeatureTests::find(*modal,componentID));
            require(button,"Confirmation action button missing");button->triggerClick();pump();
            require(!Component::getCurrentlyModalComponent(),"Confirmation did not close after clicking its button");
        };
        click(request(),"cancelTrackDeletion");
        require(list(get(w.diagnostics(),"selectedTracks")).size()==2 && session.song()->tracks.size()==3,"Cancel removed tracks or their selection");
        auto *pending=request();session.busy=true;click(pending,"confirmTrackDeletion");session.busy=false;
        require(list(get(w.diagnostics(),"selectedTracks")).size()==2 && session.song()->tracks.size()==3,"Declined edit lost the selection needed to retry Delete");
        click(request(),"confirmTrackDeletion");
        require(session.song()->tracks.size()==1 && session.song()->tracks[0].id==remaining,"Delete left a selected track or removed the unselected track");
        session.undo();require(JSON::toString(session.snapshot())==before,"One Undo did not restore group, items and FX exactly");
        session.redo();require(session.song()->tracks.size()==1,"One Redo did not remove the selection");
    });
    test("Closing the Setlist playlist selector returns Space to transport without stealing text or modal input", [&] {
        Session session;session.inspection=true;session.audio.prepareOffline(48000);
        session.restoreSnapshot(ProjectCodec::encode(fixture()));session.audio.setOffline(true);
        Auth auth;Lighting lighting(session);
        Workspace w(session,auth,lighting,false,directory.getNonexistentChildFile("playlist-focus",".json"));
        w.setSize(1366,768);w.addToDesktop(ComponentPeer::windowIsTemporary);w.setVisible(true);w.grabKeyboardFocus();pump();
        auto *selector=dynamic_cast<ComboBox *>(uiFeatureTests::find(w,"setlistPlaylistSelector"));
        require(selector,"Setlist playlist selector missing");
        require(!selector->getWantsKeyboardFocus()&&!selector->getMouseClickGrabsKeyboardFocus(),
                "Playlist mouse click still takes transport keyboard focus");
        const Point<float> at{10,10};
        selector->mouseDown(MouseEvent(Desktop::getInstance().getMainMouseSource(),at,
            ModifierKeys(ModifierKeys::leftButtonModifier),1,0,0,0,0,selector,selector,
            Time::getCurrentTime(),at,Time::getCurrentTime(),1,false));pump();
        auto *callout=dynamic_cast<CallOutBox *>(Component::getCurrentlyModalComponent());
        require(callout,"Playlist mouse click did not open the picker");
        require(!w.keyPressed(KeyPress(KeyPress::spaceKey))&&!session.transport().playing,
                "Space escaped the open playlist modal");
        callout->dismiss();pump();
        require(!Component::getCurrentlyModalComponent(),"Playlist picker failed to close");
        require(!selector->keyPressed(KeyPress(KeyPress::spaceKey)),"Closed playlist selector still consumes Space");
        auto *peer=w.getPeer();require(peer,"Workspace native peer missing");
        require(peer->handleKeyPress(KeyPress(KeyPress::spaceKey))&&session.transport().playing,
                "Space after dismissing playlist did not start playback");
        require(!Component::getCurrentlyModalComponent(),"Space reopened the playlist picker");
        peer->handleKeyPress(KeyPress(KeyPress::spaceKey));
        require(session.transport().playing,"Held Space toggled playback repeatedly");
        peer->handleKeyUpOrDown(false);peer->handleKeyPress(KeyPress(KeyPress::spaceKey));
        require(!session.transport().playing,"Space after release did not stop playback");peer->handleKeyUpOrDown(false);
        // Even focus assigned by an accessibility client must bubble Space.
        selector->setWantsKeyboardFocus(true);selector->grabKeyboardFocus();pump();
        peer->handleKeyPress(KeyPress(KeyPress::spaceKey));
        require(session.transport().playing&&!Component::getCurrentlyModalComponent(),
                "Focused playlist selector reopened instead of routing Space");
        peer->handleKeyUpOrDown(false);peer->handleKeyPress(KeyPress(KeyPress::spaceKey));peer->handleKeyUpOrDown(false);
        require(!session.transport().playing,"Focused selector failed to route Stop");
        TextEditor editor;w.addAndMakeVisible(editor);editor.setBounds(300,100,200,25);editor.grabKeyboardFocus();pump();
        peer->handleKeyPress(KeyPress(KeyPress::spaceKey,ModifierKeys(),L' '));
        require(editor.getText()==" "&&!session.transport().playing&&!Component::getCurrentlyModalComponent(),
                "Typing Space in a text field triggered playback or playlist picker");
    });
    test("FX window routes transport and undo while preserving text, local keys and held Space", [&] {
        auto project = fixture();
        jaras::AudioClip clip;
        clip.id = uuid();
        clip.name = "Item with FX";
        clip.duration = 3;
        project.songs[0].tracks[0].clips = {clip};
        Session session;session.inspection=true;session.audio.prepareOffline(48000);session.restoreSnapshot(ProjectCodec::encode(project));session.audio.setOffline(true);
        Auth auth;Lighting lighting(session);Workspace w(session,auth,lighting,false,directory.getNonexistentChildFile("floating-keys",".json"));w.setSize(1366,768);
        const auto id = session.song()->tracks[0].id;
        const auto item = clip.id;
        w.openItemFX(item);pump();
        DocumentWindow *window=nullptr;
        auto &desktop=Desktop::getInstance();
        for(int i=0;i<desktop.getNumComponents();++i)if(auto *candidate=dynamic_cast<DocumentWindow *>(desktop.getComponent(i)))
            if(candidate->getContentComponent() && candidate->getContentComponent()->getComponentID()=="effectsPanel")window=candidate;
        require(window && window->getPeer(),"FX window has no native peer");
        auto *library = uiFeatureTests::find(*window, "workspace-library-panel");
        require(library && library->isShowing() && library->getWidth() == EffectsPanel::itemLibraryWidth,
                "Item FX manager must open with the plugin library inside its window");
        auto *divider = dynamic_cast<DragDivider *>(uiFeatureTests::find(*window, "item-fx-library-divider"));
        require(divider && divider->isShowing(), "Missing resize rail at the plugin list");
        const int start = library->getWidth();
        divider->started(); divider->moved(-48);
        if (library->getWidth() != start - 48 || divider->getX() != library->getRight()) {
            const auto* constraints = window->getConstrainer();
            throw std::runtime_error("Dragging left must narrow the plugin list. Start " + std::to_string(start)
                + ", list " + library->getBounds().toString().toStdString()
                + ", divider " + divider->getBounds().toString().toStdString()
                + ", window " + window->getBounds().toString().toStdString()
                + ", minimum window width " + std::to_string(constraints ? constraints->getMinimumWidth() : -1));
        }
        divider->started(); divider->moved(24);
        const int adjustedWidth = library->getWidth();
        require(adjustedWidth == start - 24, "Dragging right must widen the list");
        auto *toggle = dynamic_cast<TextButton *>(uiFeatureTests::find(*window, "item-fx-library-toggle"));
        auto *remove = uiFeatureTests::find(*window, "removeEffect");
        require(toggle && toggle->isShowing() && remove && toggle->getRight() <= remove->getX(),
                "Item FX library toggle must sit left of Remove");
        toggle->triggerClick(); pump();
        require(!library->isShowing() && toggle->getButtonText() == localization::translate("Show"),
                "Item FX library must hide while its toggle stays available");
        toggle->triggerClick(); pump();
        require(library->isShowing() && library->getWidth() == adjustedWidth && toggle->getButtonText() == localization::translate("Hide"),
                "Item FX library must reopen without recreating the manager");
        auto *limits = window->getConstrainer();
        require(limits && limits->getMinimumWidth() >= 840 && limits->getMinimumHeight() >= 632,
                "FX manager allows shrinking below the complete instrument controls");
        require(window->getContentComponent()->getHeight() >= 600, "FX manager initially clips its controls");

        auto *button=uiFeatureTests::find(*window,"saveFXPreset");require(button,"FX button missing");
        button->setEnabled(true);button->grabKeyboardFocus();pump();
        auto *peer=window->getPeer();
        require(peer->handleKeyPress(KeyPress(KeyPress::spaceKey)),"FX did not route Space");
        require(session.transport().playing && !Component::getCurrentlyModalComponent(),"Space triggered FX button instead of Play");
        peer->handleKeyPress(KeyPress(KeyPress::spaceKey));require(session.transport().playing,"Held Space toggled playback");
        peer->handleKeyUpOrDown(false);peer->handleKeyPress(KeyPress(KeyPress::spaceKey));
        require(!session.transport().playing,"Space release did not rearm Stop");peer->handleKeyUpOrDown(false);
        session.renameTrack(id,"Renamed");
        peer->handleKeyPress(KeyPress('Z',ModifierKeys::ctrlModifier,0));peer->handleKeyUpOrDown(false);
        require(session.song()->tracks[0].name!="Renamed","FX did not route Ctrl+Z");
        peer->handleKeyPress(KeyPress('Z',ModifierKeys::ctrlModifier|ModifierKeys::shiftModifier,0));peer->handleKeyUpOrDown(false);
        require(session.song()->tracks[0].name=="Renamed","FX did not route Ctrl+Shift+Z");
        TextEditor editor;window->getContentComponent()->addAndMakeVisible(editor);editor.setBounds(300,100,200,25);editor.grabKeyboardFocus();pump();
        peer->handleKeyPress(KeyPress(KeyPress::spaceKey,ModifierKeys(),L' '));
        require(editor.getText()==" " && !session.transport().playing,"Typing a space triggered transport");
        require(!FloatingShortcuts::allows(KeyPress(KeyPress::deleteKey)),"FX Delete leaked into timeline");
        window->setVisible(false);
    });
    test("Advanced and Settings stay nonmodal, reuse their windows and release shortcut learning", [&] {
        Session session;session.inspection=true;session.audio.prepareOffline(48000);
        session.restoreSnapshot(ProjectCodec::encode(fixture()));session.audio.setOffline(true);
        const auto preferences=directory.getNonexistentChildFile("floating-preferences",".json");
        Auth auth;Lighting lighting(session);Workspace w(session,auth,lighting,false,preferences);w.setSize(1366,768);
        const auto track=session.song()->tracks[0].id;
        auto windows=[&](const String &tab) {
            std::vector<DocumentWindow *> result;
            auto &desktop=Desktop::getInstance();
            for(int i=0;i<desktop.getNumComponents();++i)
                if(auto *window=dynamic_cast<DocumentWindow *>(desktop.getComponent(i)))
                    if(window->isVisible()&&uiFeatureTests::find(*window,tab))result.push_back(window);
            return result;
        };
        auto single=[&](const String &tab) {
            const auto found=windows(tab);require(found.size()==1,"Preference window missing or duplicated");
            require(found[0]->getPeer()&&!found[0]->isCurrentlyModal()&&
                    !Component::getCurrentlyModalComponent()&&!w.isCurrentlyBlockedByAnotherModalComponent(),
                    "Preference window entered modal state or blocked the workspace");
            return found[0];
        };
        std::function<Component *(Component &,const std::function<bool(Component &)> &)> matching;
        matching=[&](Component &root,const std::function<bool(Component &)> &predicate)->Component * {
            if(predicate(root))return &root;
            for(auto *child:root.getChildren())if(auto *found=matching(*child,predicate))return found;
            return nullptr;
        };
        auto button=[&](Component &root,const String &title) {
            auto *found=dynamic_cast<Button *>(matching(root,[&](Component &component) {
                if(auto *value=dynamic_cast<TextButton *>(&component))return value->getButtonText()==title;
                return false;
            }));
            require(found&&bool(found->onClick),"Preference action button missing");return found;
        };
        auto tempo=[&](Component &root) {
            auto *found=dynamic_cast<TextEditor *>(matching(root,[](Component &component) {
                return dynamic_cast<TextEditor *>(&component)&&component.getName()=="BPM";
            }));
            require(found,"Advanced BPM editor missing");return found;
        };
        auto editTrack=[&](double value) {
            auto *row=uiFeatureTests::find(w,"trackRow:"+text(track));require(row,"Preference test track row missing");
            auto *fader=dynamic_cast<Slider *>(uiFeatureTests::find(*row,"trackVolume"));
            require(fader&&fader->isEnabled()&&!fader->isCurrentlyBlockedByAnotherModalComponent(),
                    "Floating preferences blocked the track fader");
            fader->setValue(value,sendNotificationSync);
            require(std::abs(session.song()->tracks[0].volume-value)<.001,
                    "Track volume did not change with preferences open");
        };
        auto clickTab=[&](DocumentWindow &window,int index) {
            auto *tab=dynamic_cast<Button *>(uiFeatureTests::find(window,"settingsTab"+String(index)));
            require(tab&&bool(tab->onClick),"Settings tab missing");tab->onClick();pump();
        };
        auto selected=[&](DocumentWindow &window,int index) {
            auto *tab=dynamic_cast<Button *>(uiFeatureTests::find(window,"settingsTab"+String(index)));
            return tab&&tab->getToggleState();
        };
        w.openAdvanced();pump();
        Component::SafePointer<DocumentWindow> advanced(single("advancedTab0"));
        const auto before=session.song()->bpm;tempo(*advanced)->setText("137",false);
        w.openAdvanced();pump();
        require(single("advancedTab0")==advanced.getComponent()&&tempo(*advanced)->getText()=="137",
                "Reopening Advanced replaced the window or discarded its draft");
        editTrack(.37);
        advanced->closeButtonPressed();
        require(!advanced||!advanced->isVisible(),"Advanced Close did not close its floating window");
        pump();require(session.song()->bpm==before,"Advanced Close applied the draft tempo");
        w.openAdvanced();pump();advanced=single("advancedTab0");
        tempo(*advanced)->setText("137",false);button(*advanced,"Aplicar")->onClick();
        require((!advanced||!advanced->isVisible())&&session.song()->bpm==137,
                "Advanced Apply did not commit and close");pump();

        w.openSettings();pump();
        Component::SafePointer<DocumentWindow> settings(single("settingsTab0"));
        require(selected(*settings,0),"Settings did not open General");
        clickTab(*settings,2);w.openSettings();pump();
        require(single("settingsTab0")==settings.getComponent()&&selected(*settings,2),
                "Reopening Settings duplicated the window or changed its page");
        w.openAudioSettings();pump();
        require(single("settingsTab0")==settings.getComponent()&&selected(*settings,1),
                "Audio settings shortcut did not reuse Settings on its Audio page");
        w.openAdvanced();pump();advanced=single("advancedTab0");single("settingsTab0");
        editTrack(.61);advanced->closeButtonPressed();pump();
        clickTab(*settings,3);
        auto learningButton=[&] {
            return dynamic_cast<Button *>(matching(*settings,[](Component &component) {
                if(auto *value=dynamic_cast<Button *>(&component))return value->getTooltip()=="Fadeout keyboard";
                return false;
            }));
        };
        auto *learn=learningButton();require(learn&&bool(learn->onClick),"Settings shortcut learning control missing");
        learn->onClick();pump();learn=learningButton();
        require(learn&&learn->getName()==String::fromUTF8("Aguardando controle…"),
                "Settings shortcut learning did not start");
        settings->closeButtonPressed();
        require(!settings||!settings->isVisible(),"Settings close did not hide the floating window");
        // Test before deferred window destruction: hiding must immediately stop
        // learning so the next workspace key cannot become an accidental binding.
        w.keyPressed(KeyPress(KeyPress::F9Key));w.keyStateChanged(false);
        Appearance saved(preferences);
        require(str(get(saved.value("catlive.actions",object()),"transportFadeout"),"keyboard").isEmpty(),
                "Closing Settings left shortcut learning active");
        pump();w.openSettings();pump();settings=single("settingsTab0");
        require(selected(*settings,0),"Closed Settings retained stale page/learning state");
        settings->closeButtonPressed();pump();
        require(!Component::getCurrentlyModalComponent()&&windows("settingsTab0").empty()&&windows("advancedTab0").empty(),
                "Closing preferences left a modal mask or visible window");
    });
    test("Transport meter follows the cursor and preserves earlier tempo markers", [&] {
        auto project = fixture();
        auto &song = project.songs.front();
        jaras::TimelineMarker first{uuid(), "TEMPO", 0, 0};
        first.tempoBPM = 120; first.tempoBeats = 4; first.tempoUnit = 4;
        jaras::TimelineMarker last{uuid(), "TEMPO", 4, 0};
        last.tempoBPM = 90; last.tempoBeats = 6; last.tempoUnit = 8;
        song.markers = std::vector<jaras::TimelineMarker>{last, first};
        Session session;
        session.inspection = true;
        session.audio.prepareOffline(48000);
        session.restoreSnapshot(ProjectCodec::encode(project));
        session.command(jaras::CommandKind::editSeek, {}, 2);
        require(session.transportMeter() == std::make_pair(4, 4) && !session.meterInputAllowed(), "Meter before the last marker was editable");
        session.command(jaras::CommandKind::editSeek, {}, 4);
        require(session.transportMeter() == std::make_pair(6, 8) && !session.meterInputAllowed(), "Meter did not follow the last marker");
        session.command(jaras::CommandKind::editSeek, {}, 6);
        require(session.meterInputAllowed(), "Meter after the last marker was locked");
        session.setMeter(7, 8);
        require(session.transportMeter() == std::make_pair(7, 8), "Meter edit did not create a new section");
        session.command(jaras::CommandKind::editSeek, {}, 5);
        require(session.transportMeter() == std::make_pair(6, 8), "Meter edit rewrote the previous section");
    });
    test("Tuner holds the stopped selection during playback and restores with Undo", [&] {
        const auto folder=directory.getNonexistentChildFile("live-tuner","");folder.createDirectory();
        WavAudioFormat format;auto stream=folder.getChildFile("tone.wav").createOutputStream();
        std::unique_ptr<AudioFormatWriter> writer(format.createWriterFor(stream.get(),48000,2,24,{},0));require(bool(writer),"Cannot create tuner fixture");stream.release();
        AudioBuffer<float> tone(2,48000*4);
        for(int i=0;i<tone.getNumSamples();++i)for(int ch=0;ch<2;++ch)tone.setSample(ch,i,.2f*std::sin(float(i)*2*MathConstants<float>::pi*440/48000));
        require(writer->writeFromAudioSampleBuffer(tone,0,tone.getNumSamples()),"Cannot write tuner fixture");writer.reset();
        auto p=fixture();p.songs[0].tracks.resize(1);auto &t=p.songs[0].tracks[0];
        jaras::AudioClip clip;clip.id=uuid();clip.duration=4;clip.audioFile=jaras::AudioFile{"tone.wav",{}};t.clips={clip};
        Session session;session.inspection=true;session.mediaDirectory=folder;session.audio.prepareOffline(48000);session.restoreSnapshot(ProjectCodec::encode(p));session.audio.setOffline(true);
        session.command(jaras::CommandKind::play);
        AudioBuffer<float> block(2,480);session.audio.render(block.getArrayOfWritePointers(),2,480);
        const auto cursor=session.audio.state().position;
        session.setMeter(7,8);
        require(session.song()->beatsPerBar==7 && session.song()->beatUnit==8 && session.audio.state().playing && session.audio.state().position==cursor,
                "Live meter edit failed or moved transport");
        session.command(jaras::CommandKind::stopAll);
        session.setRegionPitch(p.songs[0].parts[0].id,12,{t.id,"deleted-track"},{"deleted-group"});
        require(session.song()->parts.front().pitchTrackIDs==std::vector<ID>{t.id} &&
                session.song()->parts.front().pitchGroupIDs==std::vector<ID>{},"Deleted Tuner targets survived");
        session.command(jaras::CommandKind::play);
        session.audio.render(block.getArrayOfWritePointers(),2,480);
        session.setRegionPitch(p.songs[0].parts[0].id,-3,{},{});
        session.undo();
        require(session.song()->parts.front().pitchSemitones==12,"Running Tuner or Undo changed pitch");
        require(session.audio.state().playing && session.audio.state().position==cursor,"Tuner stopped or moved audio");
        int crossings=0;float previous=0;
        for(int n=0;n<30;++n){session.audio.render(block.getArrayOfWritePointers(),2,480);for(int i=0;i<480;++i){const auto value=block.getSample(0,i);if(n>=10 && previous<=0 && value>0)++crossings;previous=value;}}
        require(std::abs(crossings-176)<5,"Live audio did not transpose from 440 to 880 Hz");
        session.command(jaras::CommandKind::stopAll);session.undo();
        require(session.song()->parts[0].pitchSemitones.value_or(0)==0,"Tuner Undo did not restore pitch");
        session.undo();require(session.song()->beatsPerBar==4 && session.song()->beatUnit==4,"Meter Undo did not restore 4/4");
    });
    test("Item Tuner disables controls during playback and preserves stopped pitch and history", [&] {
        const auto folder=directory.getNonexistentChildFile("item-tuner",""); folder.createDirectory();
        WavAudioFormat format; auto stream=folder.getChildFile("tone.wav").createOutputStream();
        std::unique_ptr<AudioFormatWriter> writer(format.createWriterFor(stream.get(),48000,2,24,{},0));
        require(bool(writer),"Cannot create item tuner fixture"); stream.release();
        AudioBuffer<float> tone(2,48000*4);
        for(int i=0;i<tone.getNumSamples();++i)for(int ch=0;ch<2;++ch)tone.setSample(ch,i,.2f*std::sin(float(i)*2*MathConstants<float>::pi*440/48000));
        require(writer->writeFromAudioSampleBuffer(tone,0,tone.getNumSamples()),"Cannot write item tuner fixture"); writer.reset();
        auto p=fixture();p.songs[0].tracks.resize(1);
        jaras::AudioClip clip;clip.id=uuid();clip.name="Tuner test";clip.duration=4;clip.audioFile=jaras::AudioFile{"tone.wav",{}};
        p.songs[0].tracks[0].clips={clip};
        Session session; session.inspection=true; session.mediaDirectory=folder; session.audio.prepareOffline(48000);
        session.restoreSnapshot(ProjectCodec::encode(p)); session.audio.setOffline(true);
        int rebuilds=0; session.changed=[&]{++rebuilds;}; session.timingChanged=[](bool){};
        session.setItemPitch(clip.id,1);
        session.setItemPitch(clip.id,12);
        session.command(jaras::CommandKind::play);
        AudioBuffer<float> block(2,480);session.audio.render(block.getArrayOfWritePointers(),2,480);
        const auto cursor=session.audio.state().position; rebuilds=0;
        ItemTunerPanel panel(session,clip.id,[](String error){throw std::runtime_error(utf8(error));});
        auto *up=dynamic_cast<Button*>(uiFeatureTests::find(panel,"itemTunerUp"));
        require(up && !up->isEnabled(),"Item Tuner enabled during playback");
        up->onClick(); session.setItemPitch(clip.id,-12); session.undo();
        require(session.song()->tracks[0].clips[0].pitchSemitones==12,"Live item Tuner changed the held pitch");
        require(session.audio.state().playing && session.audio.state().position==cursor,"Item tuner stopped or sought playback");
        int crossings=0;float previous=0;
        for(int n=0;n<30;++n){session.audio.render(block.getArrayOfWritePointers(),2,480);for(int i=0;i<480;++i){auto v=block.getSample(0,i);if(n>=10 && previous<=0 && v>0)++crossings;previous=v;}}
        require(std::abs(crossings-176)<5,"Item pitch did not audibly transpose to 880 Hz");
        require(rebuilds==0 && !session.preparingLiveAudio(),"Ignored item pitch edit rebuilt the graph");
        session.command(jaras::CommandKind::stopAll);
        session.audio.render(block.getArrayOfWritePointers(),2,480);
        session.undo(); session.undo();
        require(!session.song()->tracks[0].clips[0].pitchSemitones,"Undo did not restore inherited item pitch");
        session.redo(); session.redo();
        require(session.song()->tracks[0].clips[0].pitchSemitones==12,"Redo lost item pitch");
        require(!session.audio.state().playing,"Item pitch history started playback");
    });
}
}
