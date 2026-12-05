#pragma once
#include "ActionBindings.h"
#include "SetlistBlockMIDIPanel.h"

namespace catlive {
struct ActionBindingsTestAccess {
    static void receive(ActionBindings &bindings, const MidiMessage &message) {
        bindings.handleIncomingMidiMessage(nullptr, message);
        bindings.cancelPendingUpdate();
        bindings.handleAsyncUpdate();
    }
};
// Register with the actual Windows runTests(directory, test) harness. These use
// real KeyPress parsing, preferences persistence and ActionBindings dispatch.
template <typename Register>
void addActionBindingsTests(const File &directory, Register &&test) {
    const auto require = [](bool okay, const char *message) {
        if (!okay) throw std::runtime_error(message);
    };
    test("Numbered and selected mixer actions have independent persisted MIDI controls", [&, require] {
        const auto file = directory.getNonexistentChildFile("track-actions", ".json");
        Appearance settings(file);
        auto values = object(), legacy = object(), midi = object();
        put(legacy, "track", 2);
        put(legacy, "keyboard", "F8");
        put(values, "soloTrack", legacy);
        require(settings.set("catlive.actions", values).wasOk(), "Could not store legacy track mapping");
        AudioDeviceManager devices;
        ActionBindings bindings(settings, devices);
        require(bindings.inputLabel("soloTrack:2", "keyboard") == "F8", "Legacy numbered keyboard mapping was lost");
        require(bindings.inputLabel("soloTrack:3", "keyboard").isEmpty(), "Unmapped numbered track inherited a key");
        put(midi, "status", 0x90); put(midi, "channel", 1); put(midi, "number", 60);
        require(bindings.assign("soloTrack", "midi", midi.clone()), "Selected-track MIDI did not save");
        put(midi, "number", 61);
        require(bindings.assign("soloTrack:2", "midi", midi), "Numbered-track MIDI did not save");
        Appearance reloaded(file);
        ActionBindings restored(reloaded, devices);
        std::vector<int> invokedTracks;
        restored.invoke = [&](const String &id, float, int number) {
            require(id == "soloTrack", "Wrong action dispatched");
            invokedTracks.push_back(number);
        };
        ActionBindingsTestAccess::receive(restored, MidiMessage::noteOn(1, 60, (uint8)100));
        ActionBindingsTestAccess::receive(restored, MidiMessage::noteOn(1, 61, (uint8)100));
        restored.key(KeyPress(KeyPress::F8Key));
        require(invokedTracks == std::vector<int>{0, 2, 2}, "MIDI or keyboard dispatched to the wrong track target");
    });
    test("Region creation exposes Shift R and respects remapping and held keys", [&, require] {
        const auto file = directory.getNonexistentChildFile("region-action", ".json");
        Appearance settings(file); AudioDeviceManager devices; ActionBindings bindings(settings, devices);
        int calls = 0;
        bindings.invoke = [&](const String &id, float, int) { require(id == "createRegionsFromItems", "Wrong region action"); ++calls; };
        const auto key = KeyPress::createFromDescription("shift + R");
        require(bindings.key(key) && calls == 1, "Shift R did not dispatch region creation");
        bindings.key(key, true); require(calls == 1, "Held Shift R repeated region creation");
        require(bindings.assign("createRegionsFromItems", "keyboard", "F8"), "Region creation cannot be remapped");
        // Reassigned defaults stay consumed so Workspace's legacy shortcuts
        // cannot execute them. Dispatch count, not key consumption, determines
        // whether region creation ran again.
        require(bindings.key(key) && calls == 1, "Old shortcut still created a region or escaped to legacy handling");
        Appearance restored(file); ActionBindings reopened(restored, devices);
        reopened.invoke = bindings.invoke;
        require(reopened.key(KeyPress::createFromDescription("F8")) && calls == 2, "Region mapping was not saved");
    });
    test("Preview supports saved keyboard and MIDI mappings without held repeats", [&, require] {
        auto file=directory.getNonexistentChildFile("preview-action", ".json");
        Appearance settings(file); AudioDeviceManager devices; ActionBindings bindings(settings,devices);
        auto input=object();put(input,"status",0xb0);put(input,"number",78);put(input,"channel",2);
        require(bindings.assign("togglePreview","keyboard","F8"),"Preview has no keyboard mapping");
        require(bindings.assign("togglePreview","midi",input),"Preview has no MIDI mapping");
        int calls=0;bindings.invoke=[&](const String &id,float,int){require(id=="togglePreview","Wrong Preview action");++calls;};
        require(bindings.key(KeyPress::createFromDescription("F8")),"Preview shortcut was not consumed");
        bindings.key(KeyPress::createFromDescription("F8"),true);require(calls==1,"Held key toggled Preview repeatedly");
        ActionBindingsTestAccess::receive(bindings,MidiMessage::controllerEvent(2,78,127));
        ActionBindingsTestAccess::receive(bindings,MidiMessage::controllerEvent(2,78,90));
        require(calls==2,"Preview MIDI did not toggle once per press");
        Appearance restored(file); ActionBindings reopened(restored,devices);
        reopened.invoke=bindings.invoke;reopened.key(KeyPress::createFromDescription("F8"));
        require(calls==3&&reopened.midiInput("togglePreview").isObject(),"Preview mappings were not saved");
    });
    test("Transport toggles accept one MIDI press until release", [&, require] {
        for (const auto *action : {"playStop", "pause", "tapTempo"}) {
            Appearance settings(directory.getNonexistentChildFile("transport-press", ".json"));
            AudioDeviceManager devices; ActionBindings bindings(settings, devices);
            auto input=object(); put(input,"status",0x90); put(input,"number",61); put(input,"channel",2);
            require(bindings.assign(action,"midi",input),"Transport toggle cannot be mapped");
            int calls=0; bindings.invoke=[&](const String &id,float,int){require(id==action,"Wrong transport action");++calls;};
            ActionBindingsTestAccess::receive(bindings,MidiMessage::noteOn(2,61,(uint8)127));
            ActionBindingsTestAccess::receive(bindings,MidiMessage::noteOn(2,61,(uint8)90));
            require(calls==1,"Held transport MIDI toggled playback repeatedly");
            ActionBindingsTestAccess::receive(bindings,MidiMessage::noteOff(2,61));
            ActionBindingsTestAccess::receive(bindings,MidiMessage::noteOn(2,61,(uint8)127));
            require(calls==2,"Transport MIDI release did not rearm");
        }
    });
    test("Legacy transport mappings migrate to combined toggles", [&, require] {
        auto file=directory.getNonexistentChildFile("transport-toggle-migration", ".json");
        Appearance settings(file); AudioDeviceManager devices;
        auto values=object(), old=object(), midi=object();
        put(midi,"status",0x90);put(midi,"number",60);put(midi,"channel",2);
        put(old,"midi",midi);put(values,"play",old);put(values,"subPlay",old);put(values,"subPlayStop",old);
        require(settings.set("catlive.actions",values).wasOk(),"Could not store legacy fixture");
        ActionBindings bindings(settings,devices);
        require(bindings.inputLabel("playStop","midi")=="Note 60 / Ch 2","Play mapping did not migrate");
        require(!bindings.assign("subPlayStop", "keyboard", "F8"), "SubPlay is still configurable");
        for(const auto &definition:actionDefinitions())
            require(String(definition.id)!="play"&&String(definition.id)!="stop"&&String(definition.id)!="subPlay"&&String(definition.id)!="subPlayStop","Legacy transport is still offered in Actions");
        const auto saved=settings.value("catlive.actions",object());
        require(!saved.hasProperty("play")&&!saved.hasProperty("subPlay")&&!saved.hasProperty("subPlayStop"),"Legacy bindings remain after migration");
        String called;bindings.invoke=[&](const String &id,float,int){called=id;};
        ActionBindingsTestAccess::receive(bindings,MidiMessage::noteOn(2,60,(uint8)100));
        require(called=="playStop","Legacy Play pad is not a toggle");
        Appearance restored(file);ActionBindings reopened(restored,devices);
        require(reopened.inputLabel("playStop","midi")=="Note 60 / Ch 2","Migrated binding did not persist");
    });
    test("Save project default shortcut can be remapped and persisted", [&, require] {
        auto file=directory.getNonexistentChildFile("save-action", ".json");
        Appearance settings(file);AudioDeviceManager devices;ActionBindings bindings(settings,devices);
        int calls=0;bindings.invoke=[&](const String &id,float,int){require(id=="saveProject","Wrong save action");++calls;};
        auto key=KeyPress::createFromDescription("ctrl + S");
        require(bindings.key(key)&&calls==1,"Default Ctrl S did not save");
        bindings.key(key,true);require(calls==1,"Held shortcut repeated save");
        require(bindings.assign("saveProject","keyboard","F8"),"Could not remap Save");
        bindings.key(key);require(calls==1,"Old shortcut still invoked Save after remapping");
        Appearance restored(file);ActionBindings reopened(restored,devices);
        reopened.invoke=bindings.invoke;
        require(reopened.key(KeyPress::createFromDescription("F8"))&&calls==2,"Saved binding did not reload");
    });
    test("Cancel queued section MIDI persists and dispatches once per press", [&, require] {
        auto file=directory.getNonexistentChildFile("cancel-section-midi", ".json");
        Appearance settings(file);AudioDeviceManager devices;ActionBindings bindings(settings,devices);
        auto input=object();put(input,"status",0xb0);put(input,"number",79);put(input,"channel",2);
        require(bindings.assign("cancelSection","midi",input),"Cancel section is missing from Actions");
        int count=0;bindings.invoke=[&](const String &id,float,int){require(id=="cancelSection","Cancel mapping dispatched another command");++count;};
        ActionBindingsTestAccess::receive(bindings,MidiMessage::controllerEvent(2,79,127));
        ActionBindingsTestAccess::receive(bindings,MidiMessage::controllerEvent(2,79,90));
        require(count==1,"Held cancel MIDI repeated");
        ActionBindingsTestAccess::receive(bindings,MidiMessage::controllerEvent(2,79,0));
        ActionBindingsTestAccess::receive(bindings,MidiMessage::controllerEvent(2,79,127));
        require(count==2,"Release did not rearm cancel");
        Appearance restored(file);ActionBindings reopened(restored,devices);
        require(reopened.midiInput("cancelSection").isObject(),"Cancel section MIDI was not saved");
    });
    test("Fullscreen defaults to Ctrl F11 and respects custom shortcuts", [&, require] {
        Appearance settings(directory.getNonexistentChildFile("fullscreen-actions", ".json")); AudioDeviceManager devices;
        ActionBindings bindings(settings, devices);
        int calls = 0; bindings.invoke = [&](const String &id, float, int) { require(id == "toggleFullscreen", "Wrong fullscreen action"); ++calls; };
        const auto key = KeyPress::createFromDescription("ctrl + F11");
        require(bindings.key(key) && calls == 1, "Ctrl F11 did not dispatch fullscreen");
        bindings.key(key, true); require(calls == 1, "Held Ctrl F11 kept toggling fullscreen");
        require(bindings.assign("toggleFullscreen", "keyboard", "F8"), "Fullscreen cannot be remapped");
        bindings.key(key); require(calls == 1, "Old fullscreen shortcut remained active after remapping");
        require(bindings.key(KeyPress::createFromDescription("F8")) && calls == 2, "Custom fullscreen mapping was ignored");
    });
    test("Setlist block MIDI learns candidates, persists globally, transfers conflicts and dispatches once per press", [&, require] {
        const auto file = directory.getChildFile("setlist-block-midi.json");
        require(file.replaceWithText("{}"), "Could not create block MIDI preferences fixture");
        Appearance settings(file); AudioDeviceManager devices; ActionBindings bindings(settings, devices);
        auto input = [](int status, int number, int channel) {
            auto value = object(); put(value,"status",status); put(value,"number",number); put(value,"channel",channel); return value;
        };
        require(setlistBlockActionNumber("setlistBlock:4097") == 4097 && setlistBlockActionNumber("setlistBlock:1") == 1,
                "Block actions have an arbitrary slot limit");
        for (const auto *invalid : {"setlistBlock:0", "setlistBlock:-1", "setlistBlock:01", "setlistBlock:1x", "setlistBlock:2147483648"})
            require(setlistBlockActionNumber(invalid) == 0 && !bindings.assign(invalid,"midi",input(0x90,20,1)), "Malformed block ordinal accepted");
        require(!bindings.assign("setlistBlock:1","keyboard","F9"), "Block action accepted a keyboard binding");
        const auto cc = input(0xb0, 40, 3), note = input(0x90, 61, 2);
        require(bindings.assign("setlistBlock:1","midi",cc), "Global block CC could not be saved");
        var candidate;
        bindings.beginMIDICandidate("setlistBlock:1", [&](var value) { candidate = value; });
        ActionBindingsTestAccess::receive(bindings, MidiMessage::noteOn(2,61,(uint8)100));
        require(candidate.isObject() && bindings.inputLabel("setlistBlock:1","midi") == "CC 40 / Ch 3", "Learning persisted before Save");
        bindings.cancel();
        require(bindings.inputLabel("setlistBlock:1","midi") == "CC 40 / Ch 3", "Cancel overwrote the old block MIDI mapping");
        int invocations = 0; String invoked;
        bindings.invoke = [&](const String &id, float, int track) { ++invocations; invoked = id; require(track == 0,"Block MIDI included a project-specific track"); };
        auto ccEvent = [&](int value, int channel=3) { ActionBindingsTestAccess::receive(bindings,MidiMessage::controllerEvent(channel,40,value)); };
        ccEvent(127,2); require(invocations == 0,"MIDI channel filter was ignored");
        ccEvent(127); ccEvent(90); require(invocations == 1 && invoked == "setlistBlock:1","Held CC retriggered its block");
        ccEvent(0); require(invocations == 1,"CC release activated the block");
        ccEvent(1); require(invocations == 2,"CC release did not rearm the block");
        require(!bindings.assign("playStop","midi",cc) && !bindings.assign("setlistBlock:2","midi",cc), "Other actions stole a global block binding silently");
        require(bindings.assign("playStop","keyboard","F9") && bindings.assign("playStop","midi",note), "Could not prepare fixed-action conflict");
        require(!bindings.assign("setlistBlock:4097","midi",note), "Block binding stole an existing action silently");
        require(bindings.assign("setlistBlock:4097","midi",note,true) && !bindings.midiInput("playStop").isObject() &&
                bindings.inputLabel("playStop","keyboard") == "F9", "Explicit transfer lost another action's keyboard mapping");
        ActionBindingsTestAccess::receive(bindings,MidiMessage::noteOff(2,61));
        ActionBindingsTestAccess::receive(bindings,MidiMessage::noteOn(2,61,(uint8)100));
        ActionBindingsTestAccess::receive(bindings,MidiMessage::noteOn(2,61,(uint8)90));
        require(invocations == 3 && invoked == "setlistBlock:4097","NoteOn did not trigger exactly once");
        ActionBindingsTestAccess::receive(bindings,MidiMessage::noteOn(2,61,(uint8)0));
        require(invocations == 3,"Zero-velocity NoteOn triggered a block");
        ActionBindingsTestAccess::receive(bindings,MidiMessage::noteOn(2,61,(uint8)90));
        require(invocations == 4,"Note release failed to rearm");
        bindings.inputEnabled=false;
        ccEvent(0); ccEvent(127); require(invocations == 4,"Inactive project received MIDI");
        bindings.resetMIDIState(); bindings.inputEnabled=true; ccEvent(127);
        require(invocations == 5,"Reactivated project retained a stale held CC");
        Appearance restored(file); ActionBindings reopened(restored,devices);
        require(reopened.inputLabel("setlistBlock:4097","midi") == "Note 61 / Ch 2", "Dynamic mapping did not persist");
        require(reopened.assign("setlistBlock:2","midi",input(0xb0,41,3)), "Second global mapping failed");
        require(bindings.assign("setlistBlock:3","midi",input(0xb0,42,3)), "Stale instance could not save a new block binding");
        require(bindings.inputLabel("setlistBlock:2","midi") == "CC 41 / Ch 3", "Saving from another project discarded a global binding");
        auto button = [&](Component &panel,const String &id) {
            for (auto *child:panel.getChildren()) if(child->getComponentID()==id) return dynamic_cast<Button*>(child);
            return (Button*)nullptr;
        };
        {
            SetlistBlockMIDIPanel panel(bindings,1);
            ActionBindingsTestAccess::receive(bindings,MidiMessage::controllerEvent(4,50,127));
            require(bindings.inputLabel("setlistBlock:1","midi") == "CC 40 / Ch 3", "Editor saved its candidate without confirmation");
        }
        require(bindings.learning.isEmpty() && bindings.inputLabel("setlistBlock:1","midi") == "CC 40 / Ch 3", "Closing editor leaked MIDI learning or discarded the old mapping");
        {
            SetlistBlockMIDIPanel panel(bindings,1);
            ActionBindingsTestAccess::receive(bindings,MidiMessage::controllerEvent(4,50,127));
            auto *save=button(panel,"setlistBlockMIDISave"); require(save && save->isEnabled(),"Candidate did not enable Save"); save->onClick();
            require(bindings.inputLabel("setlistBlock:1","midi") == "CC 50 / Ch 4", "Editor Save did not persist the candidate");
        }
        {
            SetlistBlockMIDIPanel panel(bindings,1);
            auto *remove=button(panel,"setlistBlockMIDIRemove"); require(remove && remove->isVisible(),"Existing block mapping cannot be removed"); remove->onClick();
            require(bindings.inputLabel("setlistBlock:1","midi").isEmpty(),"Remove left the global block binding active");
        }
    });
    test("Panel shortcuts toggle once and preserve customized bindings", [&, require] {
        const auto file = directory.getChildFile("panel-shortcuts.json");
        require(file.replaceWithText("{}"), "Could not create panel preferences fixture");
        Appearance settings(file); AudioDeviceManager devices; ActionBindings bindings(settings, devices);
        for (const auto &pair : std::vector<std::pair<String, String>>{{"toggleTracks", "alt + T"}, {"toggleBarMixer", "alt + H"}, {"toggleSetlist", "alt + S"}}) {
            int calls = 0;
            bindings.invoke = [&](const String &id, float, int) { require(id == pair.first, "Wrong panel dispatch"); ++calls; };
            require(bindings.key(KeyPress::createFromDescription(pair.second)), "Default panel key did not dispatch");
            require(bindings.key(KeyPress::createFromDescription(pair.second), true) && calls == 1, "Held panel key toggled repeatedly");
        }
        auto saved = object(), tracks = object(), setlist = object();
        put(tracks, "keyboard", "F1"); put(setlist, "keyboard", "F2");
        put(saved, "toggleTracks", tracks); put(saved, "toggleSetlist", setlist);
        require(settings.set("catlive.actions", saved).wasOk(), "Could not set legacy defaults");
        require(KeyPress::createFromDescription(bindings.inputLabel("toggleTracks", "keyboard")) == KeyPress::createFromDescription("alt + T"), "F1 was not migrated");
        require(KeyPress::createFromDescription(bindings.inputLabel("toggleSetlist", "keyboard")) == KeyPress::createFromDescription("alt + S"), "F2 was not migrated");
        auto pause = object(); put(pause, "keyboard", "alt + T"); put(saved, "pause", pause);
        require(settings.set("catlive.actions", saved).wasOk(), "Could not set migration conflict");
        require(KeyPress::createFromDescription(bindings.inputLabel("toggleTracks", "keyboard")) == KeyPress(KeyPress::F1Key), "Migration overwrote custom shortcut");
        require(bindings.assign("toggleBarMixer", "keyboard", "F9"), "Could not remap Hoz-Mixer");
        Appearance restored(file); ActionBindings reopened(restored, devices);
        require(KeyPress::createFromDescription(reopened.inputLabel("toggleBarMixer", "keyboard")) == KeyPress(KeyPress::F9Key), "Custom panel binding was lost");
    });
    test("Hoz-Mixer migrates Alt B to Alt H without losing MIDI or custom shortcuts", [&, require] {
        const auto file = directory.getChildFile("hoz-mixer-shortcut-migration.json");
        require(file.replaceWithText("{}"), "Could not create migration fixture");
        Appearance settings(file); AudioDeviceManager devices; ActionBindings bindings(settings, devices);
        auto saved = object(), mixer = object(), midi = object();
        put(mixer, "keyboard", "alt + B");
        put(midi, "status", 0xb0); put(midi, "number", 77); put(midi, "channel", 1);
        put(mixer, "midi", midi); put(saved, "toggleBarMixer", mixer);
        require(settings.set("catlive.actions", saved).wasOk(), "Could not save legacy Hoz-Mixer shortcut");
        int calls = 0;
        bindings.invoke = [&](const String &id, float, int) { require(id == "toggleBarMixer", "Wrong migrated action"); ++calls; };
        require(bindings.key(KeyPress::createFromDescription("alt + H")) && calls == 1, "Alt H did not replace Alt B");
        require(!bindings.key(KeyPress::createFromDescription("alt + B")), "Old shortcut is still active");
        require(bindings.inputLabel("toggleBarMixer", "midi").contains("77"), "Migration lost MIDI mapping");
        auto pause = object(); put(pause, "keyboard", "alt + H"); put(saved, "pause", pause);
        require(settings.set("catlive.actions", saved).wasOk(), "Could not save conflict fixture");
        require(KeyPress::createFromDescription(bindings.inputLabel("toggleBarMixer", "keyboard")) == KeyPress::createFromDescription("alt + B"), "Migration replaced an occupied key");
        for (const auto &custom : {String(), String("F9")}) {
            put(mixer, "keyboard", custom); put(saved, "toggleBarMixer", mixer);
            require(settings.set("catlive.actions", saved).wasOk(), "Could not save custom fixture");
            Appearance restored(file); ActionBindings reopened(restored, devices);
            require(reopened.inputLabel("toggleBarMixer", "keyboard") == custom, "Custom or unbound key was replaced");
            require(reopened.inputLabel("toggleBarMixer", "midi").contains("77"), "Reload lost MIDI mapping");
        }
    });
    test("Transport Fadeout protects default and editor shortcuts", [&, require] {
        const auto file = directory.getChildFile("fadeout-reserved-actions.json");
        require(file.replaceWithText("{}"), "Could not create fadeout preferences fixture");
        Appearance settings(file);
        AudioDeviceManager devices;
        ActionBindings bindings(settings, devices);
        const auto at = std::find_if(actionDefinitions().begin(), actionDefinitions().end(),
            [](const auto &definition) { return String(definition.id) == "transportFadeout"; });
        require(at != actionDefinitions().end(), "Missing Fadeout action");
        require(at->category == 0 && String(at->defaultKey).isEmpty() && at->supportsMIDI() &&
                !at->track && !at->continuous && !at->repeats(), "Wrong Fadeout capabilities/default");
        require(bindings.inputLabel("transportFadeout", "keyboard").isEmpty(), "Fadeout installed a default shortcut");
        for (const auto &definition : actionDefinitions())
            if (String(definition.defaultKey).isNotEmpty())
                require(!bindings.assign("transportFadeout", "keyboard", definition.defaultKey), "Fadeout stole a standard shortcut");
        require(bindings.assign("playStop", "keyboard", "F6"), "Could not move transport shortcut fixture");
        require(bindings.assign("addTrack", "keyboard", "F7"), "Could not move track shortcut fixture");
        require(!bindings.assign("transportFadeout", "keyboard", "ctrl + T"), "Fadeout stole reassigned default");
        for (int modifiers = 0; modifiers < 8; ++modifiers) {
            const auto flags = ((modifiers & 1) ? ModifierKeys::ctrlModifier : 0) |
                               ((modifiers & 2) ? ModifierKeys::shiftModifier : 0) |
                               ((modifiers & 4) ? ModifierKeys::altModifier : 0);
            require(!bindings.assign("transportFadeout", "keyboard", KeyPress(KeyPress::spaceKey, flags, 0).getTextDescription()),
                    "Modified Space was assigned to Fadeout");
        }
        for (const auto *description : {"ctrl + A", "ctrl + C", "ctrl + V", "ctrl + D", "ctrl + X", "ctrl + Z",
             "ctrl + shift + Z", "ctrl + Y", "ctrl + N", "ctrl + O", "ctrl + S", "ctrl + shift + S",
             "ctrl + I", "ctrl + Q", "ctrl + ,", "shift + M", "alt + F4", "F12"})
            require(!bindings.assign("transportFadeout", "keyboard", description), "Fadeout stole an editor/menu shortcut");
        for (const auto code : {KeyPress::tabKey, KeyPress::returnKey, KeyPress::escapeKey,
                               KeyPress::deleteKey, KeyPress::backspaceKey})
            for (const auto mods : {0, (int)ModifierKeys::ctrlModifier, (int)ModifierKeys::shiftModifier})
                require(!bindings.assign("transportFadeout", "keyboard", KeyPress(code, mods, 0).getTextDescription()),
                        "Fadeout stole focus/dismissal/deletion key");
        for (const int code : {1, 3, 4, 14, 15, 17, 19, 22, 24, 25, 26})
            require(transportFadeoutReservedKey(KeyPress(code, ModifierKeys::ctrlModifier, 0)), "C0 editor shortcut was not reserved");
    });
    test("Transport Fadeout learning, conflicts, repeat suppression and MIDI persist", [&, require] {
        const auto file = directory.getChildFile("fadeout-assigned-actions.json");
        require(file.replaceWithText("{}"), "Could not create fadeout preferences fixture");
        Appearance settings(file);
        AudioDeviceManager devices;
        ActionBindings bindings(settings, devices);
        require(bindings.assign("tapTempo", "keyboard", "F9"), "Could not prepare existing custom binding");
        require(!bindings.assign("transportFadeout", "keyboard", "F9"), "Fadeout stole custom binding");
        bindings.begin("transportFadeout", "keyboard");
        require(bindings.captureKey(KeyPress(KeyPress::spaceKey)) && bindings.learning == "transportFadeout" && bindings.error.isNotEmpty(),
                "Rejected Fadeout shortcut ended capture or lost error");
        require(bindings.captureKey(KeyPress(KeyPress::F8Key)) && bindings.learning.isEmpty(), "Free Fadeout shortcut was not captured");
        require(KeyPress::createFromDescription(bindings.inputLabel("transportFadeout", "keyboard")) == KeyPress(KeyPress::F8Key),
                "Fadeout modal label differs from saved key");
        require(!bindings.assign("pause", "keyboard", "F8"), "Later action stole Fadeout shortcut");
        int invocationCount = 0;
        bindings.invoke = [&](const String &id, float value, int track) {
            require(id == "transportFadeout" && value == 1 && track == 0, "Wrong Fadeout dispatch payload");
            ++invocationCount;
        };
        require(bindings.key(KeyPress(KeyPress::F8Key)), "Fadeout shortcut did not dispatch");
        for (int repeat = 0; repeat < 5; ++repeat)
            require(bindings.key(KeyPress(KeyPress::F8Key), true), "Held Fadeout shortcut leaked");
        require(invocationCount == 1, "Held Fadeout shortcut triggered repeatedly");
        auto midi = object(); put(midi, "status", 0x90); put(midi, "number", 64); put(midi, "channel", 4);
        require(bindings.assign("transportFadeout", "midi", midi), "Fadeout did not accept MIDI note trigger");
        require(!bindings.assign("pause", "midi", midi), "Later action stole Fadeout MIDI trigger");
        require(bindings.inputLabel("transportFadeout", "midi").contains("64"), "Fadeout MIDI label missing");
        require(bindings.assign("transportFadeout", "keyboard", {}), "Could not remove optional Fadeout keyboard shortcut");
        Appearance reloaded(file);
        ActionBindings restored(reloaded, devices);
        require(restored.inputLabel("transportFadeout", "keyboard").isEmpty() &&
                restored.inputLabel("transportFadeout", "midi").contains("64"), "MIDI-only Fadeout binding did not survive reload");
        put(midi, "status", 0xb0);
        require(restored.assign("transportFadeout", "midi", midi), "Fadeout did not accept MIDI CC trigger");
        restored.begin("transportFadeout", "keyboard");
        require(restored.captureKey(KeyPress(KeyPress::escapeKey)) && restored.learning.isEmpty(), "Escape did not cancel Fadeout learning");
    });
}
} // namespace catlive
