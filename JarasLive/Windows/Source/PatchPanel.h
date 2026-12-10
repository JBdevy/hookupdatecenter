#pragma once
#include "Localization.h"
#include "Session.h"
#include "ModalSheet.h"
#include "Appearance.h"
namespace catlive {
class PatchPanel final : public Component, private Timer {
  public:
    PatchPanel(Session &s, ID target, std::function<void(String)> report, std::set<ID> selection = {})
        : session(s), id(std::move(target)), error(std::move(report)), targets(std::move(selection)) {
        if (const auto *t = track(); t && (t->role.id == "vinhetas" || t->role.id == "programChange" ||
            t->role.id == "generatedClick" || jaras::isTeleprompterRole(t->role))) targets = {id};
        addAndMakeVisible(viewport);
        viewport.setViewedComponent(&content, false);
        viewport.setScrollBarsShown(true, false); viewport.setScrollBarThickness(4);
        addAndMakeVisible(close);
        close.onClick = [this] {
            if (auto *window = findParentComponentOfClass<DocumentWindow>()) window->closeButtonPressed();
            else ModalSheet::dismiss(*this);
        };
        close.getProperties().set("flat",true);
        close.setColour(TextButton::buttonColourId,Colour(0xff484848));
        build();
        watchedRouting = routingStamp(); watchedRevision = session.revision;
        startTimerHz(5);
    }
    ~PatchPanel() override { restoreSendPreview(); }
    String windowTitle() const {
        if(targets.size()>1)return localization::translate("Patch");
        return localization::translate("Patch")+String::fromUTF8(" · ")+(track()?text(track()->name):String("Main"));
    }
    void paint(Graphics &g) override {
        g.setColour(Colour(0xff1f1f1f)); g.fillRoundedRectangle(getLocalBounds().toFloat().reduced(.5f),18);
        g.setColour(Colour(0xff484848)); g.drawRoundedRectangle(getLocalBounds().toFloat().reduced(.5f),18,1);
        g.setColour(Colours::white); g.setFont(theme::semiboldFont(14));
        g.drawText(windowTitle(),28,20,getWidth()-56,24,Justification::centredLeft);
    }
    void mouseDown(const MouseEvent &event) override {
        if (event.y < 46)
            if (auto *window = findParentComponentOfClass<DocumentWindow>())
                dragger.startDraggingComponent(window, event);
    }
    void mouseDrag(const MouseEvent &event) override {
        if (event.getMouseDownPosition().y < 46)
            if (auto *window = findParentComponentOfClass<DocumentWindow>())
                dragger.dragComponent(window, event, nullptr);
    }
    void resized() override {
        viewport.setBounds(28, 46, getWidth() - 56, getHeight() - 104);
        content.setSize(300, height);
        close.setBounds(getWidth() / 2 - 33, getHeight() - 38, 66, 24);
    }

  private:
    Session &session;
    uint64 watchedRevision = 0;
    String watchedRouting;
    using SendEdge = std::pair<ID, ID>;
    struct SendWidgets { SendEdge edge; Slider *knob; TextButton *mode; TextButton *channel = nullptr; };
    std::vector<SendWidgets> sendWidgets;
    std::optional<SendEdge> liveSend;
    String routingStamp() const {
        String result;
        const auto append = [&](const std::vector<jaras::OutputPatch>& outputs) {
            for (const auto& patch : outputs) result += String(patch.firstChannel) + ":" + String(patch.channelCount) + ":" + String(patch.sourceChannel) + ";";
        };
        if (id.empty()) append(masterPatches());
        else if (const auto* song = session.song()) for (const auto& track : song->tracks)
            if (track.id == id || targets.count(track.id)) {
                result += text(track.id) + "="; append(track.outputPatches());
                if (track.midiOutputDevice) result += "MIDI:" + text(track.midiOutputDevice->identifier);
                result += "CH:" + String(track.midiOutputChannel.value_or(0));
                if (track.routing) {
                    result += "R"; for (const auto& route : track.routing->receives) result += route ? text(*route) : "-";
                    if (track.routing->mainReceiveSlot) result += "Main" + String(*track.routing->mainReceiveSlot);
                    result += "S"; for (const auto& route : track.routing->transmitters) result += route ? text(*route) : "-";
                }
            }
        return result;
    }
    void timerCallback() override {
        if (!isShowing()) return;
        if (!liveSend) refreshSendWidgets();
        if (liveSend || watchedRevision == session.revision) return;
        // Do not destroy a menu or a text field while the user is editing it.
        auto* focused = Component::getCurrentlyFocusedComponent();
        if (Component::getCurrentlyModalComponent() != nullptr ||
            (focused && isParentOf(focused) && dynamic_cast<TextEditor*>(focused))) return;
        watchedRevision = session.revision;
        const auto next = routingStamp();
        if (next != watchedRouting) { watchedRouting = next; build(); }
    }
    ID id;
    std::function<void(String)> error;
    Viewport viewport;
    ComponentDragger dragger;
    class Content : public Component {
      public:
        std::vector<int> dividers;
        void paint(Graphics &g) override { g.setColour(Colour(0xff454545)); for(int y:dividers)g.fillRect(0,y,getWidth(),1); }
    } content;
    OwnedArray<Component> fields;
    TextButton close{localization::translate("Fechar")};
    int height = 0;
    std::set<ID> targets;
    int batchCategory = 0, batchChoice = 1, batchMIDIChannel = 0, batchMIDIOutputChannel = 0;
    jaras::OutputPatch batchOutput;
    const jaras::Track *track() const {
        if (auto *song = session.song())
            for (const auto &t : song->tracks)
                if (t.id == id)
                    return &t;
        return nullptr;
    }
    void edit(std::function<void(jaras::Track &)> action, bool routing = true) {
        try {
            session.editTrackSettings([&](jaras::Project &p) {
                for (auto &s : p.songs) {
                    const auto before=s.tracks;
                    for (auto &t : s.tracks) if (t.id == id) action(t);
                    const auto old=std::find_if(before.begin(),before.end(),[&](const auto &t){return t.id==id;});
                    const auto now=std::find_if(s.tracks.begin(),s.tracks.end(),[&](const auto &t){return t.id==id;});
                    if(old==before.end()||now==s.tracks.end())continue;
                    const auto previous=old->routing.value_or(jaras::TrackRouting{}),next=now->routing.value_or(jaras::TrackRouting{});
                    for(bool receive:{true,false}){
                        const auto &a=receive?previous.receives:previous.transmitters,&b=receive?next.receives:next.transmitters;
                        std::set<ID> was,is;for(const auto &v:a)if(v)was.insert(*v);for(const auto &v:b)if(v)is.insert(*v);
                        auto all=was;all.insert(is.begin(),is.end());
                        for(auto &other:s.tracks)if(other.id!=id&&all.count(other.id)){
                            auto mirror=other.routing.value_or(jaras::TrackRouting{});auto &slots=receive?mirror.transmitters:mirror.receives;
                            if(is.count(other.id)){
                                if(std::find(slots.begin(),slots.end(),std::optional<ID>{id})==slots.end()){
                                    auto empty=slots.begin();
                                    while(empty!=slots.end() && (*empty || (!receive && mirror.mainReceiveSlot == int(empty-slots.begin())))) ++empty;
                                    if(empty==slots.end())slots.push_back(id);else *empty=id;
                                }
                            }
                            else for(auto &slot:slots)if(slot==id)slot.reset();
                            mirror.removeUnusedSendGains();
                            other.routing=std::move(mirror);
                        }
                    }
                    if (now->routing) now->routing->removeUnusedSendGains();
                }
            }, routing);
        } catch (const std::exception &e) {
            if (error)
                error(String::fromUTF8(e.what()));
        }
        MessageManager::callAsync([safe = SafePointer<PatchPanel>(this)] {
            if (safe)
                safe->build();
        });
    }
    void label(String text, int x, int y, int width, bool bold = false) {
        auto *label = new Label();
        fields.add(label);
        content.addAndMakeVisible(label);
        label->setText(localization::translate(text), dontSendNotification);
        label->setBorderSize(BorderSize<int>(0));
        label->setFont(bold ? theme::semiboldFont(12) : theme::font(13));
        label->setBounds(x, y, width, 24);
    }
    ComboBox &choice(int x, int y, int width, const StringArray &items, int selected,
                     std::function<void(int)> changed) {
        auto *box = new ComboBox();
        fields.add(box);
        content.addAndMakeVisible(box);
        box->getProperties().set("preserveNames", true);
        box->addItemList(items, 1);
        box->setSelectedId(selected, dontSendNotification);
        box->setBounds(x, y, width, 26);
        box->onChange = [box, changed] { changed(box->getSelectedId()); };
        return *box;
    }
    TextButton *button(String name, int x, int y, int width, std::function<void()> clicked) {
        auto *b = new TextButton(name);
        fields.add(b);
        content.addAndMakeVisible(b);
        b->setBounds(x, y, width, 24);
        b->getProperties().set("flat", true);
        b->onClick = std::move(clicked);
        return b;
    }
    const jaras::TrackRouting *sendSettings(const SendEdge &edge) const {
        if (const auto *song = session.song()) {
            for (const auto &source : song->tracks) if (source.id == edge.first) {
                if (source.routing && std::find(source.routing->transmitters.begin(),
                    source.routing->transmitters.end(), edge.second) != source.routing->transmitters.end())
                    return &*source.routing;
                break;
            }
        }
        return nullptr;
    }
    static double linearSendGain(double db) { return db <= -60 ? 0.0 : std::pow(10.0, db / 20.0); }
    static String sendGainLabel(double db) {
        return db <= -60 ? String::fromUTF8("−∞ dB") : String(db, 1) + " dB";
    }
    void refreshSendWidgets() {
        for (const auto &row : sendWidgets) {
            const auto *routing = sendSettings(row.edge);
            const bool pre = routing && routing->sendTap(row.edge.second) != jaras::TrackSendTap::postFader;
            const double gain = pre ? routing->sendGain(row.edge.second) : 1.0;
            const double db = gain > 0 ? std::max(-60.0, 20.0 * std::log10(gain)) : -60.0;
            row.mode->setButtonText(pre ? "Pre" : "Pos");
            row.mode->setTooltip(pre ? "Pre-Fader" : "Post-Fader");
            row.mode->setEnabled(!session.audio.isRecording());
            row.knob->setEnabled(pre && !session.audio.isRecording());
            row.knob->setValue(db, dontSendNotification);
            row.knob->setTooltip(sendGainLabel(db));
            if (row.channel) {
                const auto channel = routing ? routing->sendChannel(row.edge.second) : std::string("1+2");
                row.channel->setButtonText(text(channel));
                row.channel->setTooltip(localization::translate(channel == "3+4" || channel == "3" || channel == "4" ? "Sidechain" : "Input"));
                row.channel->setEnabled(!session.audio.isRecording());
            }
        }
    }
    /// The input pair of the destination that a send feeds: 1+2 is the
    /// track's input, 3+4 the sidechain of its plugins. A single number uses
    /// one side of the pair.
    void chooseSendChannel(const SendEdge &edge, Component *anchor) {
        static const std::array<const char *, 6> options{"1+2", "1", "2", "3+4", "3", "4"};
        const auto *routing = sendSettings(edge);
        const auto current = routing ? routing->sendChannel(edge.second) : std::string("1+2");
        PopupMenu menu;
        for (size_t i = 0; i < options.size(); ++i) menu.addItem(int(i) + 1, options[i], true, current == options[i]);
        menu.showMenuAsync(PopupMenu::Options().withTargetComponent(anchor),
            [safe = SafePointer<PatchPanel>(this), edge](int chosen) {
                if (safe && chosen > 0) safe->editSendChannel(edge, options[size_t(chosen - 1)]);
            });
    }
    void editSendChannel(const SendEdge &edge, const std::string &channel) {
        const auto *song = session.song();
        if (!song || session.busy || session.audio.isRecording() || !sendSettings(edge)) return;
        const auto songID = song->id;
        try {
            session.editOutputRouting([&](jaras::Project &project) {
                for (auto &entry : project.songs) if (entry.id == songID)
                    for (auto &source : entry.tracks) if (source.id == edge.first && source.routing) {
                        source.routing->setSendChannel(edge.second, channel);
                        return;
                    }
            });
        } catch (const std::exception &e) {
            if (error) error(String::fromUTF8(e.what()));
        }
        refreshSendWidgets();
    }
    void restoreSendPreview() {
        if (!liveSend) return;
        const auto edge = *liveSend;
        liveSend.reset();
        if (const auto *routing = sendSettings(edge))
            session.audio.previewTrackSendGain(edge.first, edge.second, routing->sendGain(edge.second));
    }
    void editSend(const SendEdge &edge, std::optional<double> gain) {
        const auto *song = session.song();
        if (!song || session.busy || session.audio.isRecording()) { restoreSendPreview(); return; }
        const auto source = std::find_if(song->tracks.begin(), song->tracks.end(), [&](const auto &row) { return row.id == edge.first; });
        const auto destination = std::find_if(song->tracks.begin(), song->tracks.end(), [&](const auto &row) { return row.id == edge.second; });
        const auto linked = [](const auto &slots, const ID &track) {
            return std::find(slots.begin(), slots.end(), track) != slots.end();
        };
        if (source == song->tracks.end() || destination == song->tracks.end() ||
            !((source->routing && linked(source->routing->transmitters, edge.second)) ||
              (destination->routing && linked(destination->routing->receives, edge.first)))) {
            restoreSendPreview();
            return;
        }
        const auto songID = song->id;
        try {
            session.editOutputRouting([&](jaras::Project &project) {
                for (auto &entry : project.songs) if (entry.id == songID) {
                    for (auto &source : entry.tracks) if (source.id == edge.first) {
                        if (!source.routing) source.routing.emplace();
                        auto &routing = *source.routing;
                        auto &sends = routing.transmitters;
                        if (std::find(sends.begin(), sends.end(), edge.second) == sends.end())
                            sends.push_back(edge.second);
                        if (gain) routing.setSendGain(edge.second, *gain);
                        else if (routing.sendTap(edge.second) == jaras::TrackSendTap::postFader)
                            routing.sendTaps[edge.second] = jaras::TrackSendTap::preFader;
                        else routing.sendTaps.erase(edge.second);
                        return;
                    }
                }
            });
            liveSend.reset();
        } catch (const std::exception &e) {
            restoreSendPreview();
            if (error) error(String::fromUTF8(e.what()));
        }
        refreshSendWidgets();
    }
    void addSendControls(const SendEdge &edge, bool receive, int y) {
        auto *mode = button("Pos", 183, y, 35, [this, edge] { editSend(edge, {}); });
        auto *knob = new Slider(Slider::RotaryVerticalDrag, Slider::NoTextBox);
        fields.add(knob);
        content.addAndMakeVisible(knob);
        knob->setBounds(224, y, 32, 26);
        knob->setTitle(localization::translate(receive ? "Receive volume" : "Send volume"));
        knob->setRange(-60.0, 0.0, 0.1);
        knob->setDoubleClickReturnValue(true, 0.0);
        knob->setScrollWheelEnabled(false);
        const auto finish = [this, knob, edge] {
            const auto *route = sendSettings(edge);
            if (!route || route->sendTap(edge.second) == jaras::TrackSendTap::postFader ||
                route->sendGain(edge.second) == linearSendGain(knob->getValue())) {
                restoreSendPreview();
                return;
            }
            editSend(edge, linearSendGain(knob->getValue()));
        };
        knob->onDragStart = [this, edge] { liveSend = edge; };
        knob->onValueChange = [this, knob, edge, finish] {
            knob->setTooltip(sendGainLabel(knob->getValue()));
            if (liveSend == edge) session.audio.previewTrackSendGain(edge.first, edge.second, linearSendGain(knob->getValue()));
            else finish();
        };
        knob->onDragEnd = finish;
        TextButton *channel = nullptr;
        if (receive) {
            channel = button("1+2", 140, y, 40, {});
            channel->setTitle(localization::translate("Bus channels"));
            channel->onClick = [this, edge, channel] { chooseSendChannel(edge, channel); };
        }
        sendWidgets.push_back({edge, knob, mode, channel});
    }
    void buildTimecode(const jaras::Track& t) {
        const auto settings = t.timecode.value_or(jaras::TimecodeSettings{});
        for (int i = 0; i < 2; ++i) {
            auto* mode = new TextButton(i == 0 ? "MTC" : "LTC");
            fields.add(mode); content.addAndMakeVisible(mode);
            mode->setBounds(i * 150, 8, 148, 28);
            mode->setToggleState(settings.mode == (i == 0 ? "mtc" : "ltc"), dontSendNotification);
            mode->onClick = [this, i] { edit([&](auto& track) {
                auto next = track.timecode.value_or(jaras::TimecodeSettings{});
                next.mode = i == 0 ? "mtc" : "ltc"; track.timecode = next;
            }); };
        }
        label(localization::translate("Taxa de quadros"), 0, 48, 140);
        const std::array<double, 4> rates{24, 25, 29.97, 30};
        int selected = 4;
        for (int i = 0; i < 4; ++i) if (rates[(size_t)i] == settings.frameRate) selected = i + 1;
        choice(152, 48, 148, {"24 fps", "25 fps", "29.97 DF", "30 fps"}, selected,
            [this, rates](int index) { edit([&](auto& track) {
                auto next = track.timecode.value_or(jaras::TimecodeSettings{});
                next.frameRate = rates[(size_t)jlimit(0, 3, index - 1)]; track.timecode = next;
            }); });
        auto* relative = new ToggleButton(String::fromUTF8("Iniciar do zero em cada região"));
        fields.add(relative); content.addAndMakeVisible(relative);
        relative->setBounds(0, 88, 300, 26);
        relative->setToggleState(settings.regionRelative, dontSendNotification);
        relative->onClick = [this, relative] { const bool value = relative->getToggleState(); edit([&](auto& track) {
            auto next = track.timecode.value_or(jaras::TimecodeSettings{}); next.regionRelative = value; track.timecode = next;
        }); };
        label("Offset (s)", 0, 126, 140);
        auto* offset = new TextEditor(); fields.add(offset); content.addAndMakeVisible(offset);
        offset->setBounds(220, 126, 80, 26); offset->setFont(theme::font(12));
        offset->setText(String(settings.offset, 3)); offset->setInputRestrictions(18, "0123456789-.,");
        auto saveOffset = [this, offset] {
            const auto value = offset->getText().replaceCharacter(',', '.').trim();
            const double seconds = value.getDoubleValue();
            if (value.isEmpty() || !std::isfinite(seconds)) return;
            edit([&](auto& track) { auto next = track.timecode.value_or(jaras::TimecodeSettings{});
                next.offset = seconds; track.timecode = next; });
        };
        offset->onReturnKey = saveOffset;
        // Rebuilding on focus loss would delete the control being clicked.
        button(localization::translate("Aplicar"), 220, 160, 80, saveOffset);
        if (settings.mode == "mtc") {
            label(String::fromUTF8("Saída MIDI"), 0, 198, 300);
            StringArray names{"Default"}; std::vector<int> ids{0};
            for(int slot=0;slot<6;++slot){names.add("MIDI "+String(slot+1));ids.push_back(TimecodeMIDI::outputSlotID(slot));}
            for (const auto& port : MidiOutput::getAvailableDevices()) {
                names.add(port.name); ids.push_back(TimecodeMIDI::destinationID(port.identifier));
            }
            int selectedPort = 1;
            for (size_t i = 0; i < ids.size(); ++i) if (ids[i] == settings.midiDestination) selectedPort = (int)i + 1;
            if (settings.midiDestination != 0 && selectedPort == 1) {
                names.add(String::fromUTF8("Indisponível")); ids.push_back(settings.midiDestination); selectedPort = (int)ids.size();
            }
            choice(0, 228, 300, names, selectedPort, [this, ids](int n) { edit([&](auto& track) {
                auto next = track.timecode.value_or(jaras::TimecodeSettings{});
                next.midiDestination = ids[(size_t)jlimit(0, (int)ids.size()-1, n-1)]; track.timecode = next;
            }); });
        } else {
            label(String::fromUTF8("Saída de áudio"), 0, 198, 300);
            StringArray names{"Nenhuma"}; std::vector<jaras::OutputPatch> patches{{-1, 2}};
            auto* device = session.audio.devices.getCurrentAudioDevice();
            const int channels = std::max(2, device ? device->getOutputChannelNames().size() : 2);
            for (int i = 1; i <= channels; ++i) { names.add("Out " + String(i)); patches.push_back({i, 1}); }
            for (int i = 1; i < channels; i += 2) { names.add("Out " + String(i) + " / " + String(i+1)); patches.push_back({i, 2}); }
            const auto outputs = t.outputPatches();
            const auto current = outputs.empty() ? jaras::OutputPatch{-1, 2} : outputs.front();
            int selectedOutput = 1;
            for (size_t i = 0; i < patches.size(); ++i)
                if (patches[i].firstChannel == current.firstChannel && patches[i].channelCount == current.channelCount) selectedOutput = (int)i + 1;
            if (current.firstChannel > channels) { names.add(String::fromUTF8("Indisponível · Out ") + String(current.firstChannel));
                patches.push_back(current); selectedOutput = (int)patches.size(); }
            choice(0, 228, 300, names, selectedOutput, [this, patches](int n) { edit([&](auto& track) {
                track.outputs = std::vector<jaras::OutputPatch>{patches[(size_t)jlimit(0, (int)patches.size()-1, n-1)]};
                track.patch.reset(); track.secondaryPatch.reset();
            }); });
        }
        height = 280; resized();
    }
    std::vector<jaras::OutputPatch> masterPatches() const {
        const auto &p = session.project();
        if (p.masterOutputs) return *p.masterOutputs;
        std::vector<jaras::OutputPatch> result{p.masterPatch.value_or(jaras::OutputPatch{1,2})};
        if (p.masterSecondaryPatch) result.push_back(*p.masterSecondaryPatch);
        return result;
    }
    void editMaster(std::function<void(std::vector<jaras::OutputPatch> &)> action) {
        try {
            auto outputs = masterPatches(); action(outputs);
            session.editOutputRouting([&](jaras::Project &p) { p.masterOutputs = outputs; p.masterPatch.reset(); p.masterSecondaryPatch.reset(); });
        } catch (const std::exception &e) { if (error) error(String::fromUTF8(e.what())); }
        MessageManager::callAsync([safe=SafePointer<PatchPanel>(this)]{ if(safe)safe->build(); });
    }
    void editOutputs(const std::function<void(std::vector<jaras::OutputPatch> &)> &action) {
        try {
            session.editOutputRouting([&](jaras::Project &project) {
                for (auto &song : project.songs) for (auto &track : song.tracks) {
                    if (track.id != id) continue;
                    auto outputs = track.outputPatches();
                    action(outputs);
                    track.outputs = std::move(outputs);
                    track.patch.reset();
                    track.secondaryPatch.reset();
                }
            });
        } catch (const std::exception &e) { if (error) error(String::fromUTF8(e.what())); }
        MessageManager::callAsync([safe=SafePointer<PatchPanel>(this)]{ if(safe)safe->build(); });
    }
    void buildMaster() {
        auto *device = session.audio.devices.getCurrentAudioDevice();
        label(device ? device->getName() : String::fromUTF8("Áudio não iniciado"),0,8,300);
        label(String::fromUTF8("Saída"),0,44,244,true);
        button("+",264,44,36,[this]{editMaster([](auto &outputs){outputs.push_back({-1,2});});});
        StringArray names{"Nenhum"}; std::vector<jaras::OutputPatch> choices{{-1,2}};
        const int count = device ? device->getOutputChannelNames().size() : 2;
        for(int i=1;i<=count;++i){names.add("Out "+String(i));choices.push_back({i,1});}
        for(int i=1;i<count;i+=2){names.add("Out "+String(i)+" / "+String(i+1));choices.push_back({i,2});}
        const auto outputs=masterPatches();int y=78;
        for(size_t row=0;row<outputs.size();++row){
            int selected=0; for(size_t i=0;i<choices.size();++i) if(choices[i].firstChannel==outputs[row].firstChannel && choices[i].channelCount==outputs[row].channelCount)selected=(int)i+1;
            if(!selected){names.add(String::fromUTF8("Indisponível · Out ")+String(outputs[row].firstChannel));choices.push_back(outputs[row]);selected=(int)choices.size();}
            button(outputs[row].sourceTitle(), 0, y, 48, [this,row] {
                editMaster([&](auto &values) { if(row < values.size()) values[row].sourceChannel = values[row].nextSource(); });
            });
            choice(54,y,202,names,selected,[this,row,choices](int n){if(n>0)editMaster([&](auto &values){if(row<values.size())values[row]=values[row].routedTo(choices[(size_t)n-1]);});});
            button(String::fromUTF8("⊖"),264,y,36,[this,row]{editMaster([&](auto &values){if(row<values.size())values.erase(values.begin()+row);});});
            y+=34;
        }
        height=y+16;resized();
    }
    void buildBatch() {
        const auto *song=session.song(); if(!song)return;
        StringArray trackNames; bool allStandard=true,allGrouped=true,outputOnly=false;
        for(const auto &t:song->tracks)if(targets.count(t.id)){trackNames.add(text(t.name));allStandard &= jaras::fixedTrackName(t.role).empty();allGrouped &= t.parentTrackID.has_value();outputOnly |= t.role.id=="vinhetas";}
        label(String::fromUTF8("Patch · Selected tracks"),0,8,300,true);label(trackNames.joinIntoString(", "),0,38,300);
        const bool supportsMIDIOutput=allStandard && !outputOnly;
        if(outputOnly || (batchCategory==3 && !supportsMIDIOutput))batchCategory=2;
        for(int category=0;category<4;++category){
            if((outputOnly&&category!=2) || (category==3&&!supportsMIDIOutput))continue;
            const String titles[]{localization::translate("Entrada"),localization::translate("Entrada MIDI"),localization::translate("Saída"),localization::translate("MIDI output")};
            auto *b=new QuietButton(titles[category]);fields.add(b);content.addAndMakeVisible(b);
            b->setBounds((category%2)*151,74+(category/2)*28,149,26);b->setToggleState(batchCategory==category,dontSendNotification);
            b->onClick=[safe=SafePointer<PatchPanel>(this),category]{if(!safe)return;safe->batchCategory=category;safe->batchChoice=1;MessageManager::callAsync([safe]{if(safe)safe->build();});};
        }
        StringArray names{localization::translate("None")};std::vector<jaras::OutputPatch> patches{{-1,2}};
        auto *device=session.audio.devices.getCurrentAudioDevice();
        const auto midiDevices = batchCategory==3 ? MidiOutput::getAvailableDevices() : Array<MidiDeviceInfo>{};
        if(batchCategory==3){for(const auto& d:midiDevices) names.add(d.name);}
        else if(batchCategory==1){names.addArray({"MIDI 1","MIDI 2","MIDI 3","MIDI 4","MIDI 5","MIDI 6"});}
        else{
            const int count=device?(batchCategory==0?device->getInputChannelNames().size():device->getOutputChannelNames().size()):(batchCategory==0?0:2);
            if(batchCategory==2 && allStandard){names.add("Main");patches.push_back({0,2});}
            if(batchCategory==2 && allGrouped){names.add("Main Group");patches.push_back({-2,2});}
            for(int i=1;i<=count;++i){names.add(String(batchCategory==0?"In ":"Out ")+String(i));patches.push_back({i,1});}
            for(int i=1;i<count;i+=2){names.add(String(batchCategory==0?"In ":"Out ")+String(i)+" / "+String(i+1));patches.push_back({i,2});}
        }
        if (batchCategory == 2) {
            button(batchOutput.sourceTitle(), 0, 142, 48, [panel=SafePointer<PatchPanel>(this)] {
                if (!panel) return;
                panel->batchOutput.sourceChannel = panel->batchOutput.nextSource();
                MessageManager::callAsync([panel] { if (panel) panel->build(); });
            });
        }
        const int inset = batchCategory == 2 ? 54 : 0;
        choice(inset,142,300-inset,names,batchChoice,[this](int n){batchChoice=n;});
        const bool hasChannel = batchCategory == 1 || batchCategory == 3;
        if (hasChannel) {
            const int channel = batchCategory == 1 ? batchMIDIChannel : batchMIDIOutputChannel;
            label("Canal MIDI", 0, 178, 94);
            channelChoice(100, 178, 200, channel, [this](int value) {
                if (batchCategory == 1) batchMIDIChannel = value;
                else batchMIDIOutputChannel = value;
            });
        }
        button("Apply to selected tracks",0,hasChannel?220:186,300,[this,patches,midiDevices]{
            if(batchCategory!=2 && session.audio.isRecording())return;
            try{const auto apply = [&](jaras::Project &p){for(auto &song:p.songs)for(auto &t:song.tracks)if(targets.count(t.id)){
                if(batchCategory!=2&&t.role.id=="vinhetas")continue;
                if(batchCategory==3){
                    t.midiOutputDevice.reset();
                    t.midiOutputChannel=batchMIDIOutputChannel?std::optional<int>(batchMIDIOutputChannel):std::nullopt;
                    if(batchChoice>=2 && batchChoice-2<midiDevices.size()) t.midiOutputDevice=midiDevice(midiDevices.getReference(batchChoice-2));
                } else if(batchCategory==1){jaras::selectMIDIInput(song, t, batchChoice > 1 ? std::optional<int>(batchChoice - 1) : std::nullopt);if(batchMIDIChannel==0)t.midiChannel.reset();else t.midiChannel=batchMIDIChannel;}
                else {const auto patch=patches[(size_t)jlimit(0,(int)patches.size()-1,batchChoice-1)];
                    if(batchCategory==0){if(!t.stereoLinkPartner || t.stereoLinkLeft || !targets.count(*t.stereoLinkPartner))jaras::selectLineInput(song,t,patch);}
                    else{t.outputs=std::vector<jaras::OutputPatch>{batchOutput.routedTo(patch)};t.patch.reset();t.secondaryPatch.reset();}
                }
            }};
            if (batchCategory == 2) session.editOutputRouting(apply);
            else session.editTrackSettings(apply, batchCategory != 3 && (batchCategory != 1 || batchChoice > 1));
            }catch(const std::exception &e){if(error)error(String::fromUTF8(e.what()));}
        });
        fields.getLast()->setEnabled(batchCategory==2 || (allStandard && !session.audio.isRecording()));
        height=hasChannel?272:238;resized();
    }
    static jaras::TrackMIDIDevice midiDevice(const MidiDeviceInfo& device) {
        return {"windows:"+device.identifier.toStdString(),device.name.toStdString()};
    }
    void channelChoice(int x, int y, int width, int selected, std::function<void(int)> changed) {
        StringArray channels{localization::translate("All")};
        for (int ch = 1; ch <= 16; ++ch) channels.add(String(ch));
        choice(x, y, width, channels, selected + 1, [changed](int n) { changed(n - 1); });
    }
    static constexpr int channelWidth = 90;
    static constexpr int channelX = 300 - channelWidth;
    static constexpr int deviceWidth = channelX - 10;

    void midiOutputRow(const jaras::Track& track, int top) {
        label("MIDI output",0,top,deviceWidth);
        StringArray names{localization::translate("None")};
        const auto devices=MidiOutput::getAvailableDevices();
        String resolved;
        if(track.midiOutputDevice)
            resolved=TrackMIDIHardware::resolve({track.midiOutputDevice->identifier,track.midiOutputDevice->name},devices);
        int selected=1;
        for(const auto& device:devices) {
            names.add(device.name);
            if(device.identifier==resolved) selected=names.size();
        }
        if(track.midiOutputDevice && selected==1) {
            names.add(text(track.midiOutputDevice->name)+String::fromUTF8(" · ")+localization::translate("Unavailable"));
            selected=names.size();
        }
        choice(0,top+24,deviceWidth,names,selected,[this,devices](int n){
            if(n<1 || n>devices.size()+1) return;
            std::optional<jaras::TrackMIDIDevice> dest;
            if(n>1) dest=midiDevice(devices.getReference(n-2));
            edit([dest](jaras::Track& t){t.midiOutputDevice=dest;},false);
        });
        label(localization::translate("Canal MIDI"),channelX,top,channelWidth);
        channelChoice(channelX,top+24,channelWidth,track.midiOutputChannel.value_or(0),[this](int value) {
            edit([value](jaras::Track& t){t.midiOutputChannel=value?std::optional<int>(value):std::nullopt;},false);
        });
    }
    void build() {
        restoreSendPreview();
        sendWidgets.clear();
        fields.clear(); content.dividers.clear();
        if(id.empty()){buildMaster();return;}
        if(targets.size()>1){buildBatch();return;}
        const auto *t = track();
        if (!t)
            return;
        if (t->role.id == "programChange") {
            const Appearance preferences;
            const auto inputs=MidiInput::getAvailableDevices(),outputs=MidiOutput::getAvailableDevices();
            StringArray in{localization::translate("All"),localization::translate("None")},out{localization::translate("None")};
            for(int slot=1;slot<=6;++slot) {
                auto input=localization::translate("None"),output=input;
                const auto inID=preferences.value("catlive.midi.slot"+String(slot)).toString();
                const auto outID=preferences.value("catlive.midi.outputSlot"+String(slot)).toString();
                for(const auto &d:inputs)if(d.identifier==inID)input=d.name;
                for(const auto &d:outputs)if(d.identifier==outID)output=d.name;
                in.add("MIDI "+String(slot)+String::fromUTF8(" · ")+input);out.add("MIDI "+String(slot)+String::fromUTF8(" · ")+output);
            }
            label("MIDI input",0,8,92);label("MIDI output",0,52,92);
            choice(96,8,204,in,t->midiInput.value_or(0)+2,[this](int n){session.cancelProgramChangeScan();edit([&](auto &t){t.midiInput=n==2?std::nullopt:std::optional<int>(n-2);},false);});
            choice(96,52,204,out,t->midiOutput.value_or(0)+1,[this](int n){edit([&](auto &t){t.midiOutput=n>1?std::optional<int>(n-1):std::nullopt;},false);});
            height=94;resized();return;
        }
        if (t->role.id == "timecode") { buildTimecode(*t); return; }
        auto *device = session.audio.devices.getCurrentAudioDevice();
        label(device ? device->getName() : String::fromUTF8("Áudio não iniciado"), 0, 8, 300);
        const bool outputOnly=t->role.id=="vinhetas" || t->role.id=="generatedClick" || jaras::isTeleprompterRole(t->role);
        if(!outputOnly) {
        StringArray inputs{localization::translate("None")};
        std::vector<jaras::OutputPatch> inputPatches{{-1, 2}};
        const auto inputNames = device ? device->getInputChannelNames() : StringArray();
        for (int i = 0; i < inputNames.size(); ++i) {
            inputs.add(String(i + 1) + String::fromUTF8(" — ") + inputNames[i]);
            inputPatches.push_back({i + 1, 1});
        }
        for (int i = 0; i + 1 < inputNames.size(); i += 2) {
            inputs.add(String(i + 1) + " / " + String(i + 2) + String::fromUTF8(" — Stereo"));
            inputPatches.push_back({i + 1, 2});
        }
        int selected = 1;
        if (t->inputPatch)
            for (size_t i = 0; i < inputPatches.size(); ++i)
                if (inputPatches[i].firstChannel == t->inputPatch->firstChannel &&
                    inputPatches[i].channelCount == t->inputPatch->channelCount)
                    selected = (int)i + 1;
        if (t->inputPatch && t->inputPatch->firstChannel > 0 && selected == 1) {
            inputs.add(String(t->inputPatch->firstChannel) + String::fromUTF8(" — Indisponível"));
            inputPatches.push_back(*t->inputPatch); selected = int(inputPatches.size());
        }
        label(localization::translate("Entrada"), 0, 38, deviceWidth);
        const SafePointer<PatchPanel> inputPanel(this);
        choice(0, 62, deviceWidth, inputs, selected, [this, inputPatches, inputPanel](int n) {
            const auto input = inputPatches[(size_t)jlimit(0,(int)inputPatches.size()-1,n-1)];
            try {
                session.editTrackSettings([&](jaras::Project &project) {
                    for (auto &song : project.songs) for (auto &track : song.tracks)
                        if (track.id == id) jaras::selectLineInput(song,track,input);
                }, true);
            } catch (const std::exception &e) { if (error) error(String::fromUTF8(e.what())); }
            MessageManager::callAsync([inputPanel] { if (inputPanel) inputPanel->build(); });
        });
        label(localization::translate("Entrada MIDI"), 0, 98, deviceWidth);
        label(localization::translate("Canal MIDI"), channelX, 98, channelWidth);
        StringArray midi{localization::translate("None")};
        const Appearance preferences; const auto devices = MidiInput::getAvailableDevices();
        for (int slot = 1; slot <= 6; ++slot) {
            const auto identifier = preferences.value("catlive.midi.slot" + String(slot)).toString();
            auto label = localization::translate(identifier.isEmpty() ? "None" : "Unavailable");
            for (const auto &device : devices) if (device.identifier == identifier) label = device.name;
            midi.add("MIDI " + String(slot) + String::fromUTF8(" · ") + label);
        }
        const bool hadLineInput = t->inputPatch && t->inputPatch->firstChannel > 0;
        choice(0, 122, deviceWidth, midi, t->midiInput.value_or(0)+1, [this, hadLineInput, inputPanel](int n) {
            const auto slot = n > 1 ? std::optional<int>(n - 1) : std::nullopt;
            try {
                session.editTrackSettings([&](jaras::Project &project) {
                    for (auto &song : project.songs) for (auto &track : song.tracks)
                        if (track.id == id) jaras::selectMIDIInput(song, track, slot);
                }, slot.has_value() && hadLineInput);
            } catch (const std::exception &e) { if (error) error(String::fromUTF8(e.what())); }
            MessageManager::callAsync([inputPanel] { if (inputPanel) inputPanel->build(); });
        });
        StringArray channels{"Todos"};
        for (int i = 1; i <= 16; ++i)
            channels.add(String(i));
        choice(channelX, 122, channelWidth, channels, t->midiChannel.value_or(0) + 1,
               [this](int n) { edit([&](auto &t) { if(n>1)t.midiChannel=n-1;else t.midiChannel.reset(); }, false); });
        if(t->supportsMixerComponents()) midiOutputRow(*t,158);
        }
        const int outputTop=outputOnly ? 44 : (t->supportsMixerComponents() ? 222 : 162);
        auto outputs = t->outputPatches();
        label(String::fromUTF8("Saída"), 0, outputTop, 200, true);
        button("+", 264, outputTop, 36, [this] {
            editOutputs([](auto &outputs) { outputs.push_back({0, 2}); });
        });
        StringArray destinations{"Main", "Nenhum"};
        std::vector<jaras::OutputPatch> patches{{0, 2}, {-1, 2}};
        if (t->parentTrackID) {
            destinations.add("Main Group");
            patches.push_back({-2, 2});
        }
        const int outputCount = std::max(2, device ? device->getOutputChannelNames().size() : 2);
        for (int i = 1; i <= outputCount; ++i) {
            destinations.add("Out " + String(i));
            patches.push_back({i, 1});
        }
        for (int i = 1; i < outputCount; i += 2) {
            destinations.add("Out " + String(i) + " / " + String(i + 1));
            patches.push_back({i, 2});
        }
        int y = outputTop+34;
        for (size_t row = 0; row < outputs.size(); ++row) {
            const auto patch = outputs[row];
            int selected = 0;
            for (size_t p = 0; p < patches.size(); ++p)
                if (patch.firstChannel == patches[p].firstChannel &&
                    patch.channelCount == patches[p].channelCount)
                    selected = (int)p + 1;
            if (selected == 0) {
                destinations.add(String(patch.firstChannel) + " / " +
                                 String(patch.firstChannel + patch.channelCount - 1) +
                                 String::fromUTF8(" — Indisponível"));
                patches.push_back(patch);
                selected = (int)patches.size();
            }
            button(patch.sourceTitle(), 0, y, 48, [this,row,next=patch.nextSource()] {
                editOutputs([&](auto &values) { if(row < values.size()) values[row].sourceChannel = next; });
            });
            choice(54, y, 202, destinations, selected, [this, row, patches](int n) {
                if (n <= 0 || size_t(n) > patches.size()) return;
                editOutputs([&](auto &outputs) {
                    if (row < outputs.size())
                        outputs[row] = outputs[row].routedTo(patches[(size_t)n - 1]);
                });
            });
            button(String::fromUTF8("⊖"), 264, y, 36, [this, row] {
                editOutputs([&](auto &outputs) {
                    if (row < outputs.size()) outputs.erase(outputs.begin() + row);
                });
            });
            y += 34;
        }
        if (jaras::fixedTrackName(t->role).empty() && t->role.id!="vinhetas")
            for (bool receive : {false, true}) {
                content.dividers.push_back(y + 4);
                y += 16;
                label(receive ? "Bus" : "Sends", 0, y, 244, true);
                button("+", 264, y, 36, [this, receive] {
                    edit([&](auto &t) {
                        if (!t.routing)
                            t.routing = jaras::TrackRouting{{}, {}};
                        auto &routes = receive ? t.routing->receives : t.routing->transmitters;
                        routes.push_back({});
                    });
                });
                y += 34;
                const auto routes =
                    t->routing ? (receive ? t->routing->receives : t->routing->transmitters)
                               : std::vector<std::optional<ID>>();
                StringArray names{"Nenhum"};
                std::vector<ID> ids{ID{}};
                if (receive) { names.add("Main"); ids.push_back({}); }
                if (auto *song = session.song())
                    for (const auto &other : song->tracks)
                        if (other.id != id && jaras::fixedTrackName(other.role).empty()) {
                            names.add(text(other.name));
                            ids.push_back(other.id);
                        }
                for (size_t row = 0; row < routes.size(); ++row) {
                    int selected = 1;
                    if (receive && t->routing->mainReceiveSlot == int(row)) selected = 2;
                    for (size_t i = 1; i < ids.size(); ++i)
                        if (routes[row] && *routes[row] == ids[i])
                            selected = (int)i + 1;
                    const bool mainCapture = receive && t->routing->mainReceiveSlot == int(row);
                    const bool connected = routes[row].has_value() && !mainCapture;
                    if (connected) addSendControls(receive ? SendEdge{*routes[row], id} : SendEdge{id, *routes[row]}, receive, y);
                    choice(0, y, connected ? (receive ? 136 : 176) : 244, names, selected, [this, receive, row, ids](int n) {
                        if (receive && session.audio.isRecording()) return;
                        edit([&](auto &t) {
                            if (!t.routing)
                                return;
                            auto &routes = receive ? t.routing->receives : t.routing->transmitters;
                            if (row >= routes.size()) return;
                            if (receive && n == 2) {
                                t.routing->mainReceiveSlot = int(row);
                                routes[row].reset();
                                t.inputMonitoring = false;
                                if (t.recordingChannels == 0) t.recordingChannels = 2;
                            } else {
                                if (receive && t.routing->mainReceiveSlot == int(row)) {
                                    t.routing->mainReceiveSlot.reset(); t.routing->mainSendOrder.reset();
                                }
                                routes[row] = n > 1 ? std::optional<ID>(ids[(size_t)n - 1]) : std::nullopt;
                            }
                        });
                    });
                    button(String::fromUTF8("⊖"), 264, y, 36, [this, receive, row] {
                        if (receive && session.audio.isRecording()) return;
                        edit([&](auto &t) {
                            if (!t.routing)
                                return;
                            auto &routes = receive ? t.routing->receives : t.routing->transmitters;
                            if (row < routes.size()) {
                                routes.erase(routes.begin() + row);
                                if (receive && t.routing->mainReceiveSlot) {
                                    if (*t.routing->mainReceiveSlot == int(row)) {
                                        t.routing->mainReceiveSlot.reset(); t.routing->mainSendOrder.reset();
                                    }
                                    else if (*t.routing->mainReceiveSlot > int(row)) --*t.routing->mainReceiveSlot;
                                }
                            }
                        });
                    });
                    y += 34;
                }
            }
        height = y + 16;
        refreshSendWidgets();
        resized();
    }
};
} // namespace catlive
