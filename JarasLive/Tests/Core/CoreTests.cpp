#include "../../Core/Transport/PlaybackScope.hpp"
#include "../../Core/Transport/Engine.hpp"
#include "../../Core/Import/TrackTaxonomy.hpp"
#include "../../Core/Audio/CatSynth.hpp"
#include <iostream>
#include <set>
#include <limits>
#include <stdexcept>
using namespace jaras;
static void expect(bool ok, const char* message) { if (!ok) throw std::runtime_error(message); }
static void testCatSynthEditorKeyboard() {
    audio::CatSynth synth(48000);
    const auto render = [&](unsigned blocks) {
        float peak = 0;
        for (unsigned block = 0; block < blocks; ++block) {
            float left[256]{}, right[256]{};
            synth.beginBlock();
            synth.render(left, right, 256);
            synth.publishScreenVoiceActivity();
            for (const auto sample : left) peak = std::max(peak, std::abs(sample));
        }
        return peak;
    };
    synth.screenKey(60, 100);
    synth.screenKey(60, 0);
    expect(render(1) > .001f, "a complete keyboard click between render blocks still attacks");
    expect(render(8) > .001f && !synth.keyIsActive(60) && synth.screenVoiceIsActive(),
           "a released key clears its light while its envelope is still sounding");
    render(90);
    expect(!synth.screenVoiceIsActive(), "the released keyboard voice eventually stops");
    for (unsigned note : {60u, 64u, 67u}) {
        synth.screenKey(note, 100);
        expect(render(32) > .001f && synth.keyIsActive(note), "holding a keyboard key sustains the voice");
        synth.screenKey(note, 0);
        render(4);
        expect(!synth.keyIsActive(note), "key release clears the corresponding keyboard light");
    }
}
static void testCatSynthMonoTransitions() {
    using Synth = audio::CatSynth;
    enum class Change { overlap, returnToHeldKey, retriggerDuringRelease };
    auto patch = Synth::factory(0);
    patch[Synth::mono] = patch[Synth::level1] = patch[Synth::sustain] = patch[Synth::volume] = 1;
    patch[Synth::wave1] = patch[Synth::level2] = patch[Synth::level3] = patch[Synth::noise] = 0;
    patch[Synth::drive] = patch[Synth::glide] = patch[Synth::envelopeAmount] = patch[Synth::lfoPitch] = patch[Synth::lfoFilter] = 0;
    patch[Synth::cutoff] = 5000;
    patch[Synth::attack] = .001f;
    patch[Synth::release] = .12f;

    for (unsigned rate : {44100u, 48000u, 96000u}) {
        for (auto change : {Change::overlap, Change::returnToHeldKey, Change::retriggerDuringRelease}) {
            for (unsigned frames = 400; frames < 540; frames += 5) {
                Synth synth(rate);
                synth.configure(patch);
                synth.beginBlock();
                synth.midi(0x90, 48, 110);
                if (change == Change::returnToHeldKey) synth.midi(0x90, 52, 25);
                if (change == Change::retriggerDuringRelease) {
                    std::array<float, 512> attack{};
                    synth.render(attack.data(), nullptr, attack.size());
                    synth.midi(0x80, 48, 0);
                }

                std::array<float, 540> before{};
                synth.render(before.data(), nullptr, frames);
                if (change == Change::returnToHeldKey) synth.midi(0x80, 52, 0);
                else synth.midi(0x90, 55, 24);
                std::array<float, 512> after{};
                synth.render(after.data(), nullptr, after.size());
                expect(std::abs(after.front() - before[frames - 1]) < .01f, "mono note changes keep the output continuous");
                expect(synth.keyIsActive(change == Change::returnToHeldKey ? 48 : 55), "mono selects the intended note");
                expect(std::any_of(after.begin() + 300, after.end(), [](float v) { return std::abs(v) > .005f; }),
                       "the replacement note sounds after the transition");
            }
        }
    }
}
static void testAutoUntilBlockEnd() {
    Project project; project.id = "block-project"; project.name = "Blocks";
    project.songs = {{"block-song", "Songs", 80, 120, {},
        {{"a", "A", 0, 10}, {"b", "B", 10, 20}, {"c", "C", 20, 30},
         {"d", "D", 30, 40}, {"e", "E", 40, 50}, {"f", "F", 50, 60}}}};
    RegionSetlist state; state.autoAdvance = true; state.selectedId = "block-list";
    state.playlists = {{"block-list", "Show", "block-song", {"a", "b", "c", "d", "e", "f"}}};
    state.blocks = std::vector<SetlistBlock>{
        {"opening", "block-song", "block-list", "Opening", 0, "a"},
        {"middle", "block-song", "block-list", "Middle", 0, "c"},
        {"closing", "block-song", "block-list", "Closing", 0, "e"}};
    project.regionSetlist = state;
    const auto start = [](Engine& engine, const ID& id) {
        engine.execute({CommandKind::selectRegion, id}); engine.execute({CommandKind::play});
    };
    Engine legacy; legacy.loadProject(project); start(legacy, "b");
    expect(legacy.transport().queuedRegionId == "c", "block limit defaults off for existing projects");
    legacy.advance(10);
    expect(legacy.transport().playing && legacy.transport().regionId == "c", "default Auto crosses block headings");

    state.autoUntilBlockEnd = true; project.regionSetlist = state;
    // Keeping the block preference enabled must have no effect while AUTO is off,
    // whether STOP is on or ordinary timeline playback continues past the boundary.
    for (bool stop : {false, true}) for (bool switchedOff : {false, true}) {
        auto combination = project;
        combination.regionSetlist->autoAdvance = switchedOff;
        combination.regionSetlist->stopAtRegionEnd = stop;
        Engine boundary; boundary.loadProject(combination); start(boundary, "b");
        if(switchedOff) {auto next=*boundary.project().regionSetlist;next.autoAdvance=false;boundary.configureRegionSetlist(next);}
        combination.regionSetlist->autoAdvance=false;combination.regionSetlist->autoUntilBlockEnd=false;
        Engine ordinary;ordinary.loadProject(combination);start(ordinary,"b");
        boundary.advance(10);ordinary.advance(10);
        expect(boundary.transport().playing==ordinary.transport().playing && boundary.transport().regionId==ordinary.transport().regionId &&
               boundary.transport().position==ordinary.transport().position && boundary.transport().editPosition==ordinary.transport().editPosition,
               "AUTO off must ignore next-block preparation at natural completion, including after toggling AUTO off");
        boundary.execute({CommandKind::stop});ordinary.execute({CommandKind::stop});
        expect(boundary.transport().position==ordinary.transport().position && boundary.transport().regionId==ordinary.transport().regionId,
               "AUTO off must preserve ordinary Stop after the boundary");
    }
    for (bool stop : {false, true}) {
        auto combination = project; combination.regionSetlist->stopAtRegionEnd = stop;
        Engine boundary; boundary.loadProject(combination); start(boundary, "b");
        boundary.advance(10);
        expect(!boundary.transport().playing && boundary.transport().regionId == "c" &&
               boundary.transport().editPosition == 20,
               "block end prepares the next block even when STOP is enabled");
    }
    for (bool automatic : {false, true}) for (bool paused : {false, true}) for (bool all : {false, true}) {
        auto manualProject = project; manualProject.regionSetlist->autoAdvance = automatic;
        // The next block need not be adjacent in the grid.
        manualProject.songs[0].parts[2].startTime = 60; manualProject.songs[0].parts[2].endTime = 70;
        Engine manualStop; manualStop.loadProject(manualProject); start(manualStop, "b"); manualStop.advance(2);
        if (paused) manualStop.execute({CommandKind::pause});
        manualStop.execute({all ? CommandKind::stopAll : CommandKind::stop});
        const ID selected=automatic?"c":"b";const double position=automatic?60:10;
        expect(!manualStop.transport().playing && !manualStop.transport().paused &&
               manualStop.transport().regionId == selected && manualStop.transport().playlistEntryId == selected &&
               manualStop.transport().position == position && manualStop.transport().editPosition == position,
               "Stop/Stop All after playback or Pause prepares the next block only while AUTO is enabled");
        manualStop.execute({CommandKind::stop});
        expect(manualStop.transport().regionId == selected && manualStop.transport().position == position,
               "repeated Stop must retain the selected song");
        manualStop.execute({CommandKind::play});
        expect(manualStop.transport().playing && manualStop.transport().regionId == selected && manualStop.transport().position == position,
               "Play must start the retained or automatically prepared song");
    }
    {
        Engine inside; inside.loadProject(project); start(inside, "a"); inside.advance(2); inside.execute({CommandKind::stop});
        expect(inside.transport().regionId == "b", "Stop inside a block prepares its queued song, never skips to the next block");
        auto disabled = project; disabled.regionSetlist->autoUntilBlockEnd = false; disabled.regionSetlist->autoAdvance = false;
        Engine ordinary; ordinary.loadProject(disabled); start(ordinary, "b"); ordinary.advance(2); ordinary.execute({CommandKind::stop});
        expect(ordinary.transport().regionId == "b" && ordinary.transport().position == 10, "disabled block policy preserves ordinary Stop");
        Engine explicitQueue; explicitQueue.loadProject(project); start(explicitQueue, "b"); explicitQueue.execute({CommandKind::queueRegion, "e"}); explicitQueue.execute({CommandKind::stop});
        expect(explicitQueue.transport().regionId == "e", "manual queue wins over next-block preparation on Stop");
    }
    Engine limited; limited.loadProject(project); start(limited, "a");
    expect(limited.transport().queuedRegionId == "b", "block limit queues songs within the current block");
    limited.advance(80);
    expect(!limited.transport().playing && limited.transport().position == 20 && limited.transport().regionId == "c" && !limited.transport().queuedRegionId,
           "large ticks stop exactly at the last song of the block");
    expect(limited.project().regionSetlist->autoAdvance && limited.project().regionSetlist->autoUntilBlockEnd,
           "reaching a block boundary leaves Auto and its block policy enabled");
    auto cosmetic = *limited.project().regionSetlist;
    cosmetic.blocks->front().name = "Cosmetic"; cosmetic.blocks->front().color = 0x987654;
    cosmetic.liveEnabled = true; cosmetic.playedLiveRegionIDs = std::vector<ID>{"b"};
    const auto stopped = limited.transport();
    limited.configureRegionSetlist(cosmetic);
    expect(limited.transport().regionId == stopped.regionId && limited.transport().position == stopped.position &&
           limited.transport().editPosition == stopped.editPosition && limited.transport().playing == stopped.playing &&
           limited.transport().queuedRegionId == stopped.queuedRegionId && limited.transport().queueStartedAt == stopped.queueStartedAt &&
           limited.transport().subPlay.position == stopped.subPlay.position && limited.transport().subPlay.playing == stopped.subPlay.playing,
           "cosmetic and Live edits preserve stopped transport exactly at a contiguous block boundary");
    start(limited, "c");
    expect(limited.transport().queuedRegionId == "d", "manual selection starts automatic queueing in the new block");
    limited.advance(30);
    expect(!limited.transport().playing && limited.transport().position == 40, "manually selected block also stops before its following block");

    Engine manual; manual.loadProject(project); start(manual, "a");
    manual.execute({CommandKind::queueRegion, "c"});
    auto edited = state; edited.blocks->at(1).name = "Renamed";
    manual.configureRegionSetlist(edited);
    expect(manual.transport().queuedRegionId == "c" && manual.project().regionSetlist->autoUntilBlockEnd,
           "manual queue crosses a block boundary without disabling the persistent policy");
    manual.advance(30);
    expect(!manual.transport().playing && manual.transport().position == 40 && manual.transport().regionId == "e",
           "after a manual cross-block queue, Auto runs only to the end of that destination block");

    Engine rename; rename.loadProject(project); start(rename, "a"); rename.advance(2);
    const double queueOrigin = rename.transport().queueStartedAt;
    edited = state; edited.blocks->front().name = "New name"; edited.blocks->front().color = 0x123456; edited.blocks->front().symbol = false;
    rename.configureRegionSetlist(edited);
    expect(rename.transport().queuedRegionId == "b" && rename.transport().queueStartedAt == queueOrigin,
           "block name, color and symbol edits preserve the existing queue countdown");
    edited.blocks->at(1).beforeRegionId = "b";
    rename.configureRegionSetlist(edited);
    expect(!rename.transport().queuedRegionId && rename.transport().position == 2, "moving a block heading retracts a newly forbidden automatic queue");
    edited.blocks->at(1).beforeRegionId = "c";
    rename.configureRegionSetlist(edited);
    expect(rename.transport().queuedRegionId == "b", "moving the heading back restores a permitted automatic queue");
    auto projectEdit = rename.project(); projectEdit.regionSetlist->blocks->at(1).beforeRegionId = "b";
    rename.applyProjectEdit(projectEdit);
    expect(!rename.transport().queuedRegionId, "full project edits also revalidate block boundaries");
    projectEdit.regionSetlist->blocks->at(1).beforeRegionId = "c"; rename.applyProjectEdit(projectEdit);
    expect(rename.transport().queuedRegionId == "b", "undoing a boundary edit restores queueing without a transport restart");

    auto reordered = project;
    reordered.regionSetlist->playlists[0].regionIds = {"c", "a", "b", "d", "e", "f"};
    reordered.regionSetlist->blocks->at(1).beforeRegionId = "d";
    reordered.regionSetlist->blocks->front().beforeRegionId = "c";
    Engine order; order.loadProject(reordered); start(order, "c");
    expect(order.transport().queuedRegionId == "a", "block policy follows playlist sequence rather than timeline order");
    order.advance(30);
    expect(!order.transport().playing && order.transport().position == 30 && order.transport().regionId == "d",
           "reordered playlist stops at its next heading even when time moves backwards");

    auto all = project; all.regionSetlist->selectedId.reset();
    all.regionSetlist->blocks->push_back({"all-boundary", "block-song", {}, "All regions", 0, "c"});
    all.regionSetlist->blocks->push_back({"empty-end", "block-song", {}, "Empty", 0, {}});
    Engine allRegions; allRegions.loadProject(all); start(allRegions, "a");
    expect(allRegions.transport().queuedRegionId == "b", "All regions ignores headings belonging to a playlist");
    allRegions.advance(20);
    expect(!allRegions.transport().playing && allRegions.transport().position == 20,
           "an unheaded leading group in All regions stops before its first applicable heading");
    Engine scoped; scoped.loadProject(project); start(scoped, "b");
    edited = state; edited.blocks->at(1).playlistId.reset(); scoped.configureRegionSetlist(edited);
    expect(scoped.transport().queuedRegionId == "c", "playlist playback ignores a boundary belonging to All regions");

    for (bool applyWholeProject : {false, true}) {
        auto runningProject = project; runningProject.regionSetlist->autoUntilBlockEnd = false;
        runningProject.regionSetlist->automaticSubplay = true;
        Engine running; running.loadProject(runningProject); start(running, "b"); running.advance(9);
        expect(running.transport().subPlay.playing && running.transport().queuedRegionId == "c", "fixture starts next-block automatic Subplay before enabling limit");
        auto next = running.project(); next.regionSetlist->autoUntilBlockEnd = true;
        if (applyWholeProject) running.applyProjectEdit(next); else running.configureRegionSetlist(*next.regionSetlist);
        expect(!running.transport().queuedRegionId && !running.transport().subPlay.playing && running.transport().playing && running.transport().position == 19,
               "enabling the limit retracts next-block queue and its automatic Subplay without moving main playback");
        running.advance(2);
        expect(!running.transport().playing && running.transport().position == 20, "changed policy takes effect at the current block end");
    }
    for (int manualSubplay : {0, 1, 2}) {
        auto runningProject = project; runningProject.regionSetlist->autoUntilBlockEnd = false;
        runningProject.regionSetlist->automaticSubplay = manualSubplay != 0;
        Engine running; running.loadProject(runningProject); start(running, "b"); running.advance(9);
        if (manualSubplay == 1) running.execute({CommandKind::subStop});
        if (manualSubplay == 2) running.execute({CommandKind::subSeek, "", 21});
        else running.execute({CommandKind::subPlay});
        const double manualPosition = running.transport().subPlay.position;
        auto next = *running.project().regionSetlist; next.autoUntilBlockEnd = true;
        running.configureRegionSetlist(next);
        expect(!running.transport().queuedRegionId && running.transport().subPlay.playing && running.transport().subPlay.position == manualPosition,
               "enabling the limit preserves manually started, restarted or repositioned Subplay");
    }
    auto crossProject = project; crossProject.regionSetlist->automaticSubplay = true;
    Engine cross; cross.loadProject(crossProject); start(cross, "a"); cross.advance(9); cross.advance(1);
    expect(cross.transport().regionId == "b" && cross.transport().subPlayPromotion == 1 && !cross.transport().queuedRegionId,
           "automatic Subplay still promotes inside a block and never prepares its next block");
    cross.advance(9);
    expect(!cross.transport().playing && cross.transport().position == 20 && !cross.transport().subPlay.playing,
           "Subplay handoff preserves the block end stop");
    Engine manualCross; manualCross.loadProject(crossProject); start(manualCross, "b");
    manualCross.execute({CommandKind::queueRegion, "c"}); manualCross.advance(9);
    manualCross.configureRegionSetlist(*manualCross.project().regionSetlist);
    expect(manualCross.transport().queuedRegionId == "c" && manualCross.transport().subPlay.playing,
           "automatic Subplay for a manually chosen cross-block queue remains allowed");
    manualCross.advance(1); manualCross.advance(19);
    expect(!manualCross.transport().playing && manualCross.transport().position == 40 && manualCross.project().regionSetlist->autoUntilBlockEnd,
           "manual queue with automatic Subplay resumes the same limit in its destination block");

    auto pausedProject = crossProject; pausedProject.regionSetlist->autoUntilBlockEnd = false;
    Engine paused; paused.loadProject(pausedProject); start(paused, "b"); paused.advance(9); paused.execute({CommandKind::pause});
    edited = *paused.project().regionSetlist; edited.autoUntilBlockEnd = true; paused.configureRegionSetlist(edited);
    paused.execute({CommandKind::play});
    expect(!paused.transport().subPlay.playing && !paused.transport().queuedRegionId, "invalidated automatic Subplay cannot resume from Pause");
    paused.advance(2);
    expect(!paused.transport().playing && paused.transport().position == 20, "paused policy change stops at the same block boundary");

    auto readyProject = crossProject; readyProject.regionSetlist->prepareWithoutPlayback = true;
    Engine ready; ready.loadProject(readyProject); start(ready, "a"); ready.advance(10);
    expect(!ready.transport().playing && ready.transport().regionId == "b" && ready.transport().position == 10,
           "Without playback prepares the next song within a block");
    ready.execute({CommandKind::play}); ready.advance(10);
    expect(!ready.transport().playing && ready.transport().regionId == "c" && ready.transport().position == 20 && !ready.transport().queuedRegionId,
           "Without playback prepares the first song of the next block without playing");

    auto drawer = project;
    Part child{"drawer-child", "Child", 2, 5}; child.parentRegionID = "a";
    drawer.songs[0].parts.push_back(child);
    drawer.regionSetlist->playlists[0].regionIds.insert(drawer.regionSetlist->playlists[0].regionIds.begin() + 1, child.id);
    drawer.regionSetlist->blocks->at(1).beforeRegionId = "b";
    Engine unified; unified.loadProject(drawer); start(unified, child.id);
    expect(!unified.transport().queuedRegionId, "drawer child inherits its listed parent's block boundary, skipping hidden child IDs");
    unified.advance(20);
    expect(!unified.transport().playing && unified.transport().position == 10,
           "unified playback stops at the parent's end, not the child end");
    drawer.regionSetlist->blocks->at(1).beforeRegionId = child.id;
    Engine hidden; hidden.loadProject(drawer); start(hidden, child.id);
    expect(hidden.transport().queuedRegionId == "b", "hidden drawer child anchors do not introduce a visible block boundary");

    Engine toggle; toggle.loadProject(project); start(toggle, "b");
    edited = state; edited.autoUntilBlockEnd = false; toggle.configureRegionSetlist(edited);
    expect(toggle.transport().queuedRegionId == "c", "turning off block limit immediately restores normal Auto queue");
    toggle.execute({CommandKind::queueRegion, "e"});
    edited.autoUntilBlockEnd = true; toggle.configureRegionSetlist(edited);
    auto manualEdit = toggle.project(); manualEdit.regionSetlist->blocks->at(1).beforeRegionId = "b";
    toggle.applyProjectEdit(manualEdit);
    expect(toggle.transport().queuedRegionId == "e", "setting and full project edits never retract a manually chosen cross-block queue");
}
static void testSubplaySurvivesOutgoingEnd() {
    for (bool automatic : {false, true}) for (bool stop : {false, true}) for (bool queued : {false, true}) {
        Project project; project.id = "sub-end"; project.name = "Subplay boundary";
        project.songs = {{"song", "Timeline", 100, 120, {}, {{"a", "Outgoing", 0, 10}, {"b", "Incoming", 30, 50}, {"c", "Queued", 60, 80}}}};
        RegionSetlist list; list.autoAdvance = automatic; list.stopAtRegionEnd = stop;
        project.regionSetlist = list;
        Engine engine; engine.loadProject(project);
        engine.execute({CommandKind::selectRegion, "a"}); engine.execute({CommandKind::play});
        engine.advance(8);
        if (queued) engine.execute({CommandKind::queueRegion, "b"});
        engine.execute({CommandKind::subPlay}); engine.execute({CommandKind::subSeek, "", 30});
        engine.advance(2.25);
        expect(engine.transport().playing && !engine.transport().subPlay.playing && engine.transport().subPlayPromotion == 1 &&
               engine.transport().regionId == "b" && engine.transport().position == 32.25,
               "outgoing end promotes running Subplay before STOP, with or without Auto/queue");
        expect(engine.transport().editPosition == 30,
               "promotion cues the incoming song start while audio continues at the Subplay position");
        engine.advance(0.5);
        expect(engine.transport().playing && engine.transport().position == 32.75 && engine.transport().subPlayPromotion == 1,
               "incoming playback keeps advancing without repeating or inheriting outgoing STOP");
        expect(engine.transport().editPosition == 30, "promoted edit cursor remains at the incoming song start");
        engine.execute({CommandKind::stopAll});
        expect(!engine.transport().playing && !engine.transport().subPlay.playing, "explicit Stop All still stops both heads");
    }
    for (bool prepare : {false, true}) {
        Project project; project.id = "auto-sub-stop"; project.name = "Pre-roll";
        project.songs = {{"song", "Timeline", 60, 120, {}, {{"a", "A", 0, 10}, {"b", "B", 20, 40}}}};
        RegionSetlist list; list.autoAdvance = true; list.stopAtRegionEnd = true;
        list.automaticSubplay = true; list.prepareWithoutPlayback = prepare;
        project.regionSetlist = list;
        Engine engine; engine.loadProject(project); engine.execute({CommandKind::selectRegion, "a"});
        engine.execute({CommandKind::play}); engine.advance(9);
        if (prepare) engine.execute({CommandKind::subPlay});
        expect(engine.transport().subPlay.playing, "fixture has an active manual or automatic pre-roll");
        engine.advance(1.25);
        expect(engine.transport().playing && engine.transport().position == 21.25 && engine.transport().editPosition == 20 && engine.transport().subPlayPromotion == 1,
               "STOP and prepare-only policies cannot silence a song that already started");
    }
    for (bool queued : {false, true}) for (bool manualStop : {false, true}) {
        Project project; project.id = "sub-drawer"; project.name = "Drawer handoff";
        Part child{"child", "Incoming drawer song", 35, 50}; child.parentRegionID = "unified";
        project.songs = {{"song", "Timeline", 100, 120, {},
            {{"out", "Outgoing", 0, 10}, {"unified", "Unified", 30, 60}, child}}};
        Engine engine; engine.loadProject(project);
        engine.execute({CommandKind::selectRegion, "out"}); engine.execute({CommandKind::play}); engine.advance(8);
        if (queued) engine.execute({CommandKind::queueRegion, "child"});
        engine.execute({CommandKind::subPlay}); engine.execute({CommandKind::subSeek, "", 35});
        engine.advance(manualStop ? 1.25 : 2.25);
        if (manualStop) engine.execute({CommandKind::stop});
        const auto handoff = manualStop ? 36.25 : 37.25;
        expect(engine.transport().playing && !engine.transport().subPlay.playing &&
               engine.transport().position == handoff && engine.transport().editPosition == 35,
               "drawer promotion cues the child song start, not the parent or handoff position");
        engine.advance(0.25);
        expect(engine.transport().position == handoff + 0.25 && engine.transport().editPosition == 35,
               "moving the edit cue never restarts the promoted audio head");
    }
    // The final region may also be the end of the complete timeline. Incoming
    // Subplay earlier in that same timeline must survive that boundary too.
    Project project; project.id = "timeline-end"; project.name = "End";
    project.songs = {{"song", "Timeline", 100, 120, {}, {}}};
    Engine engine; engine.loadProject(project); engine.execute({CommandKind::seek, "", 98});
    engine.execute({CommandKind::play}); engine.execute({CommandKind::subPlay});
    engine.execute({CommandKind::subSeek, "", 20}); engine.advance(2.25);
    expect(engine.transport().playing && engine.transport().position == 22.25 && engine.transport().subPlayPromotion == 1,
           "timeline end without a region promotes the already-running secondary head");
}

static void testRegionStopRespectsQueue() {
    for (bool automatic : {false, true}) for (bool prepare : {false, true}) for (bool drawer : {false, true}) {
        Project project; project.id = "stop-queue"; project.name = "STOP queue priority";
        project.songs = {{"song", "Timeline", 80, 120, {},
            {{"a", "Outgoing", 0, 10}, {"b", "Skipped", 20, 30}, {"c", "Queued", 40, 50}}}};
        if (drawer) {
            Part child{"child", "Drawer song", 0, 5}; child.parentRegionID = "a";
            project.songs[0].parts.push_back(child);
        }
        RegionSetlist list; list.autoAdvance = automatic; list.stopAtRegionEnd = true;
        list.prepareWithoutPlayback = prepare; project.regionSetlist = list;
        Engine engine; engine.loadProject(project);
        engine.execute({CommandKind::selectRegion, drawer ? "child" : "a"}); engine.execute({CommandKind::play});
        engine.execute({CommandKind::queueRegion, "c"});
        engine.execute({CommandKind::editSeek, "", 2});
        engine.advance(9.75);
        expect(engine.transport().playing && engine.transport().position == 9.75 && engine.transport().queuedRegionId == "c",
               "STOP preserves manual queue and waits for the whole outgoing region, including drawers");
        expect(engine.transport().editPosition == 2, "arming a song does not move the edit cursor before the jump");
        engine.advance(0.5);
        expect(engine.transport().regionId == "c" && engine.transport().playing == !prepare &&
               engine.transport().position == (prepare ? 40 : 40.25) && !engine.transport().queuedRegionId,
               "queued song takes precedence over STOP; explicit prepare-only mode still prepares without playing");
        expect(engine.transport().editPosition == 40, "queue handoff carries the edit cursor to the exact song start");
        expect(engine.transport().sectionJumpSerial == (prepare ? 0 : 1),
               "queue transition emits the same discontinuity serial as a smooth seek, without emitting it for prepare-only");
        if (!prepare) {
            engine.advance(10);
            expect(!engine.transport().playing && engine.transport().position == 50,
                   "STOP still stops at the incoming song's own end when its queue is empty");
        }
    }
    Project project; project.id = "stop-auto-queue"; project.name = "Automatic queue";
    project.songs = {{"song", "Timeline", 40, 120, {}, {{"a", "A", 0, 10}, {"b", "B", 20, 30}}}};
    RegionSetlist list; list.autoAdvance = true; list.stopAtRegionEnd = true; project.regionSetlist = list;
    Engine engine; engine.loadProject(project); engine.execute({CommandKind::selectRegion, "a"}); engine.execute({CommandKind::play});
    engine.advance(10.25);
    expect(engine.transport().playing && engine.transport().regionId == "b" && engine.transport().position == 20.25,
           "STOP also honors a queue populated by AUTO without Subplay");
    engine.advance(10);
    expect(!engine.transport().playing && engine.transport().position == 30,
           "AUTO plus STOP ends normally after the final queued song");
}

static void testFreeSecondaryCursor() {
    Project p; p.id="free-sub"; p.name="Free";
    p.songs={{"song","Song",30,120,{},{{"a","A",5,10},{"b","B",20,25}}}};
    Engine e; e.loadProject(p);
    e.execute({CommandKind::subSeek,"",2}); e.execute({CommandKind::subPlay}); e.advance(.5);
    expect(!e.transport().subPlay.playing && e.transport().subPlay.position==2,
           "Subplay does nothing while main transport is stopped");
    e.execute({CommandKind::play}); e.execute({CommandKind::subPlay}); e.advance(.5);
    expect(e.transport().subPlay.playing && e.transport().subPlay.position==2.5,
           "secondary head starts in empty space while main is playing");
    e.execute({CommandKind::subStop});
    expect(e.transport().subPlay.position==2, "sub stop restores its own free start position");
    e.execute({CommandKind::selectRegion,"a"}); e.execute({CommandKind::play}); e.execute({CommandKind::queueRegion,"b"});
    e.execute({CommandKind::subSeek,"",15}); e.execute({CommandKind::subPlay}); e.advance(.25);
    expect(e.transport().subPlay.position==15.25, "manual secondary seek is not replaced by queued music");
    e.execute({CommandKind::stopAll}); e.execute({CommandKind::play}); e.execute({CommandKind::subSeek,"",45}); e.execute({CommandKind::subPlay}); e.advance(2);
    expect(e.transport().subPlay.playing && e.transport().subPlay.position==47, "secondary head runs past project duration through silence");
    e.execute({CommandKind::stopAll}); expect(!e.transport().subPlay.playing, "Stop All stops free secondary playback");
}
static void testAutomaticSubplayBars() {
    const auto fixture=[] {
        Project p;p.id="bar-project";p.name="Bars";
        p.songs={{"bar-song","Timeline",240,120,{},{{"out","Outgoing",0,60},{"in","Incoming",80,200}}}};
        p.regionSetlist=RegionSetlist{};p.regionSetlist->automaticSubplay=true;p.regionSetlist->autoAdvance=true;
        return p;
    };
    const auto check=[](Project p,double trigger) {
        Engine e;e.loadProject(p);e.execute({CommandKind::selectRegion,"out"});e.execute({CommandKind::play});
        e.advance(trigger-.25);expect(!e.transport().subPlay.playing,"musical lead must wait for the correct boundary");
        e.advance(.5);expect(e.transport().subPlay.playing && std::abs(e.transport().subPlay.position-80.25)<1e-8,
            "musical lead accounts for only the elapsed time after the trigger");
        e.advance(60-trigger-.25+.001);
        expect(e.transport().regionId=="in" && e.transport().subPlayPromotion==1 && std::abs(e.transport().position-(140-trigger+.001))<1e-8,
            "bar-based lead promotes queued playback without restarting it");
    };
    for(double bpm:{60.,120.,180.})for(auto meter:{std::pair<int,int>{4,4},{3,4},{6,8},{3,2}})for(int count=1;count<=5;++count) {
        auto p=fixture();p.songs[0].bpm=bpm;p.songs[0].beatsPerBar=meter.first;p.songs[0].beatUnit=meter.second;
        p.regionSetlist->automaticSubplayBars=count;p.regionSetlist->automaticSubplaySeconds=5;
        check(p,60-count*60./bpm*meter.first*4./meter.second);
        p.regionSetlist->automaticSubplayBars.reset();p.regionSetlist->automaticSubplaySeconds=count;
        check(p,60-count);
    }
    auto changing=fixture();changing.regionSetlist->automaticSubplayBars=2;
    TimelineMarker change{"change","Tempo",80,0};change.tempoBPM=60;change.tempoBeats=3;change.tempoUnit=4;
    TimelineMarker next{"next","Next tempo",83,0};next.tempoBPM=120;next.tempoBeats=3;next.tempoUnit=4;
    changing.songs[0].markers=std::vector<TimelineMarker>{next,change};
    check(changing,55.5); // Incoming bars: 3 seconds at 60 BPM, then 1.5 at 120 BPM.
    for(int count=1;count<=5;++count) {
        auto p=fixture();p.regionSetlist->automaticSubplayNext=true;
        p.regionSetlist->automaticSubplayBars=5;p.songs[0].parts[1].subplayInitSeconds=count;
        check(p,60-count);
        p.songs[0].parts[1].subplayInitBars=count;
        TimelineMarker incoming{"incoming-tempo","Incoming",80,0};incoming.tempoBPM=60;incoming.tempoBeats=3;incoming.tempoUnit=4;
        p.songs[0].markers=std::vector<TimelineMarker>{incoming};check(p,60-count*3);
    }
    for (int seconds=6; seconds<=10; ++seconds) {
        auto p=fixture();p.regionSetlist->automaticSubplayNext=true;
        Engine e;e.loadProject(p);e.setRegionInit("in",seconds,false);
        expect(e.currentSong()->parts[1].subplayInitSeconds==seconds,"Extended Config Init duration is stored");
        check(e.project(),60-seconds);
    }
    {
        // Real-world long timeline coordinates: the onset tempo can differ by
        // a few floating-point ULPs from its region's start after project edits.
        auto p=fixture();p.songs[0].duration=11200;p.songs[0].bpm=190;
        p.songs[0].parts={{"out","Outgoing",10349.400830000004,10680.864739000004},
                          {"in","Incoming",11008.000000000004,11184.700105132964}};
        p.regionSetlist->automaticSubplayNext=true;p.songs[0].parts[1].subplayInitBars=1;
        TimelineMarker marker{"onset","Tempo",11008.000000000007,0};marker.tempoBPM=110;
        marker.tempoBeats=4;marker.tempoUnit=4;p.songs[0].markers=std::vector<TimelineMarker>{marker};
        const double lead=240./110.;
        Engine e;e.loadProject(p);e.execute({CommandKind::selectRegion,"out"});e.execute({CommandKind::play});
        e.advance(p.songs[0].parts[0].endTime-p.songs[0].parts[0].startTime-lead-.01);
        expect(!e.transport().subPlay.playing,"One-bar intro started before its configured lead");
        e.advance(.02);
        expect(e.transport().subPlay.playing && std::abs(e.transport().subPlay.position-11008.01)<1e-7,
               "One incoming 110 BPM bar was replaced by outgoing tempo or whole seconds");
        e.advance(lead-.01);
        expect(e.transport().playing && e.transport().subPlayPromotion==1 &&
               std::abs(e.transport().position-(11008.+lead))<1e-7,
               "Incoming music has not completed exactly its configured bar at handoff");
    }
    auto nextTempo=fixture();nextTempo.regionSetlist->automaticSubplayNext=true;nextTempo.songs[0].parts[1].subplayInitBars=2;
    TimelineMarker incoming{"incoming","Incoming",80,0};incoming.tempoBPM=60;incoming.tempoBeats=3;incoming.tempoUnit=4;
    TimelineMarker internal{"internal","Internal",83,0};internal.tempoBPM=120;internal.tempoBeats=3;internal.tempoUnit=4;
    nextTempo.songs[0].markers=std::vector<TimelineMarker>{internal,incoming};
    check(nextTempo,55.5); // The next song's first bars last 3 + 1.5 seconds.
    {
        auto p=fixture();p.regionSetlist->automaticSubplayNext=true;
        Engine e;e.loadProject(p);e.execute({CommandKind::selectRegion,"out"});e.execute({CommandKind::play});e.advance(10);
        const auto before=e.transport();e.setRegionInit("in",3,true);
        expect(e.transport().position==before.position && e.transport().playing && e.transport().queuedRegionId==before.queuedRegionId,
               "Config Init edits preserve playback and the queue");
        expect(e.currentSong()->parts[1].subplayInitBars==3,"Config Init musical bars persist");
        e.setRegionInit("in",4,false);expect(!e.currentSong()->parts[1].subplayInitBars && e.currentSong()->parts[1].subplayInitSeconds==4,
               "Config Init seconds replace bar mode");
    }
    for(int invalid:{0,6}) {
        auto p=fixture();p.regionSetlist->automaticSubplayBars=invalid;bool rejected=false;
        try { Engine e;e.loadProject(p); } catch(const std::invalid_argument&) {rejected=true;}
        expect(rejected,"invalid bar counts must be rejected");
    }
}
static void testZeroConfigInitUsesOrdinaryQueue() {
    const auto fixture=[] {
        Project p;p.id="zero-init-project";p.name="Zero Init";
        p.songs={{"zero-init-song","Timeline",240,120,{},{{"out","Outgoing",0,60},{"in","Incoming",80,200}}}};
        p.regionSetlist=RegionSetlist{};p.regionSetlist->automaticSubplay=true;p.regionSetlist->automaticSubplayNext=true;
        p.songs[0].parts[1].subplayInitSeconds=0;
        return p;
    };
    for(bool automatic:{false,true}) for(bool stop:{false,true}) for(bool prepare:{false,true}) for(bool delayed:{false,true}) {
        auto p=fixture();p.regionSetlist->autoAdvance=automatic;
        p.regionSetlist->stopAtRegionEnd=stop;p.regionSetlist->prepareWithoutPlayback=prepare;
        Engine zero,ordinary;zero.loadProject(p);
        p.regionSetlist->automaticSubplay=false;ordinary.loadProject(p);
        for(auto* engine:{&zero,&ordinary}) {
            engine->execute({CommandKind::selectRegion,"out"});engine->execute({CommandKind::play});
            if(!automatic)engine->execute({CommandKind::queueRegion,"in"});
        }
        expect(zero.transport().queuedRegionId=="in","0s fixture must queue the incoming song");
        const auto intervals=delayed?std::vector<double>{60.25}:std::vector<double>{54,5.75,.25,.25};
        for(double elapsed:intervals) {
            zero.advance(elapsed);ordinary.advance(elapsed);
            const auto& actual=zero.transport();const auto& expected=ordinary.transport();
            expect(!actual.subPlay.playing && actual.subPlayPromotion==0 && !actual.subExclusivePlaybackRegionId,
                   "Config Init 0s must never trigger or promote automatic Subplay");
            expect(actual.playing==expected.playing && actual.regionId==expected.regionId &&
                   actual.queuedRegionId==expected.queuedRegionId && std::abs(actual.position-expected.position)<1e-9,
                   "Config Init 0s must behave exactly like an ordinary queue, including STOP and prepare-only");
        }
    }
    {
        auto p=fixture();p.regionSetlist->autoAdvance=true;p.songs[0].parts[1].subplayInitBars=3;
        Engine e;e.loadProject(p);e.execute({CommandKind::selectRegion,"out"});e.execute({CommandKind::play});e.advance(10);
        const auto before=e.transport();e.setRegionInit("in",0,false);
        expect(!e.currentSong()->parts[1].subplayInitBars && e.currentSong()->parts[1].subplayInitSeconds==0,
               "Saving 0s must replace bar mode and retain an explicit zero");
        expect(e.transport().playing && e.transport().position==before.position && e.transport().queuedRegionId==before.queuedRegionId,
               "Saving 0s must preserve the current playback and queue");
        Engine restored;restored.loadProject(e.project());
        expect(restored.currentSong()->parts[1].subplayInitSeconds==0,"Reloading a project must retain Config Init 0s");
        for(auto invalid:{std::pair<int,bool>{0,true},{-1,false},{6,true},{11,false}}) {
            bool rejected=false;try {e.setRegionInit("in",invalid.first,invalid.second);}catch(const std::invalid_argument&){rejected=true;}
            expect(rejected,"Zero bars and out-of-range Config Init values must remain invalid");
        }
        e.advance(49);e.execute({CommandKind::subSeek,"",80});e.execute({CommandKind::subPlay});e.advance(1.25);
        expect(e.transport().subPlayPromotion==1 && std::abs(e.transport().position-81.25)<1e-9,
               "Config Init 0s must not disable manually triggered Subplay");
    }
    std::cout<<"CONFIG_INIT_ZERO_ORDINARY_QUEUE_STOP_PREPARE_DELAYED_TICKS_AND_MANUAL_SUBPLAY_OK\n";
}
static void testPlayFromEmptyTimelineTail() {
    Project project; project.id="tail-project"; project.name="Tail";
    Song song; song.id="tail-song"; song.name="Tail"; song.duration=10; song.bpm=120;
    song.parts={{"tail-region","Region",0,10,0}};
    project.songs={song};
    for (bool automatic : {false,true}) for (double cursor : {10.,15.,1200.}) {
        project.regionSetlist=RegionSetlist{};
        project.regionSetlist->autoAdvance=automatic;
        Engine engine; engine.loadProject(project);
        engine.execute({CommandKind::editSeek,"",cursor}); engine.execute({CommandKind::play});
        expect(engine.transport().playing && engine.transport().position==cursor,"Play respects the cursor after all regions");
        engine.advance(.5);
        expect(engine.transport().playing && std::abs(engine.transport().position-cursor-.5)<1e-9,"Empty tail advances without returning to song start/end");
        engine.execute({CommandKind::pause}); engine.execute({CommandKind::play}); engine.advance(.5);
        expect(engine.transport().playing && std::abs(engine.transport().position-cursor-1)<1e-9,"Pause resumes in the empty tail");
        engine.execute({CommandKind::stop});
        expect(!engine.transport().playing && engine.transport().position==cursor,"Stop returns to the empty-tail starting point");
        expect(engine.project().songs[0].duration==10,"Free tail playback does not change project length");
    }
}

static void testRepeatBetweenSectionMarkersAndStop() {
    Project project; project.id="repeat-project"; project.name="Repeat";
    project.songs={{"repeat-song","Song",60,120,{},{{"region","Song",0,60}}}};
    TimelineMarker left{"left","Verse",10,0}, right{"right","Chorus",20,0}, next{"next","End",40,0};
    left.section=true;right.section=true;next.section=true;
    TimelineMarker tempo{"tempo","TEMPO",15,0};tempo.tempoBPM=120;
    TimelineMarker note{"note","Annotation",17,0};
    project.songs[0].markers=std::vector<TimelineMarker>{next,tempo,right,note,left};
    for(bool playing:{false,true}) {
        Engine engine;engine.loadProject(project);engine.execute({CommandKind::editSeek,"",12});
        if(playing){engine.execute({CommandKind::play});engine.advance(1);engine.execute({CommandKind::editSeek,"",35});}
        engine.execute({CommandKind::loopStart,"",1});engine.execute({CommandKind::loopEnd,"",5});
        engine.execute({CommandKind::toggleLoop});
        expect(engine.transport().loop.enabled && engine.transport().loop.start==10 && engine.transport().loop.end==20,
               "Repeat uses surrounding section markers, ignores tempo/notes, and prefers playback over edit cursor while playing");
        engine.execute({CommandKind::pause});
        expect(engine.transport().loop.enabled,"Pause must preserve Repeat");
        engine.execute({CommandKind::stop});
        expect(!engine.transport().loop.enabled && !engine.transport().loop.start && !engine.transport().loop.end,"Stop clears manual Repeat bounds");
        engine.execute({CommandKind::editSeek,"",20});engine.execute({CommandKind::toggleLoop});
        expect(engine.transport().loop.start==20 && engine.transport().loop.end==40,"A marker belongs to the section starting at that marker");
        engine.execute({CommandKind::stopAll});
        expect(!engine.transport().loop.enabled && !engine.transport().loop.start && !engine.transport().loop.end,"Stop All clears Repeat");
        engine.execute({CommandKind::editSeek,"",45});engine.execute({CommandKind::loopStart,"",43});engine.execute({CommandKind::loopEnd,"",48});engine.execute({CommandKind::toggleLoop});
        expect(engine.transport().loop.start==43 && engine.transport().loop.end==48,"Without a pair of section markers, preserve an explicitly selected range");
    }

    project.songs[0].parts = {{"first","First",0,20}, {"last","Last",40,60}};
    next.position = 60; left.position = 0;
    project.songs[0].markers = std::vector<TimelineMarker>{left, next};
    for (bool playing : {false, true}) {
        Engine engine; engine.loadProject(project);
        engine.execute({CommandKind::editSeek,"",12});
        if (playing) engine.execute({CommandKind::play});
        engine.execute({CommandKind::toggleLoop});
        expect(engine.transport().loop.enabled && engine.transport().loop.start==0 && engine.transport().loop.end==20,
               "Repeat stays in the current region when the next section marker is in another region");
        if (playing) {
            engine.advance(9);
            expect(engine.transport().position==1,"Repeat wraps at the end of the current region");
        }
    }
}

static void testQueuedSubplayCancellationAndRequeue() {
    Project project; project.id = "queue-cancel"; project.name = "Queue cancellation";
    project.songs = {{"songs", "Songs", 600, 120, {},
        {{"a", "A", 0, 100}, {"b", "B", 200, 300}, {"c", "C", 400, 500}}}};
    RegionSetlist state; state.autoAdvance = true; state.automaticSubplay = true;
    state.automaticSubplaySeconds = 3; state.selectedId = "list";
    state.playlists = {{"list", "Show", "songs", {"a", "b", "c"}}};
    project.regionSetlist = state;
    const auto start = [](Engine& engine, const Project& p) {
        engine.loadProject(p); engine.execute({CommandKind::selectRegion, "a"});
        engine.execute({CommandKind::play}); engine.advance(97.5);
    };
    for (bool automatic : {false, true}) for (int cancellation = 0; cancellation < 5; ++cancellation) {
        auto p = project; p.regionSetlist->automaticSubplay = automatic;
        Engine engine; start(engine, p);
        if (!automatic) engine.execute({CommandKind::subPlay});
        expect(engine.transport().subPlay.playing, "fixture has queued Sub Play running");
        if (cancellation == 0) engine.execute({CommandKind::queueRegion, "b"});
        if (cancellation == 1) engine.execute({CommandKind::escape});
        if (cancellation == 2) { auto next = *engine.project().regionSetlist; next.autoAdvance = false; engine.configureRegionSetlist(next); }
        if (cancellation == 3) { auto next = engine.project(); next.regionSetlist->autoAdvance = false; engine.applyProjectEdit(next); }
        if (cancellation == 4) { auto next = *engine.project().regionSetlist; next.playlists[0].regionIds = {"a", "c"}; engine.configureRegionSetlist(next); }
        expect(engine.transport().playing && engine.transport().position == 97.5 &&
               !engine.transport().subPlay.playing && engine.transport().subPlayPromotion == 0,
               "removing a queued song or disabling Auto stops its Sub Play without moving or promoting main playback");
        if (cancellation != 4) {
            engine.advance(.01);
            expect(!engine.transport().subPlay.playing, "a canceled queue cannot restart on the next audio tick");
        }
    }
    for (bool wholeProject : {false, true}) {
        Engine engine; start(engine, project);
        // Replace the automatic queue with a manual one after the lead point.
        engine.execute({CommandKind::queueRegion, "c"});
        expect(engine.transport().subPlay.playing && engine.transport().subPlay.position == 400,
               "replacing a running queue starts the new song immediately from its own beginning");
        engine.execute({CommandKind::pause});
        auto next = engine.project(); next.regionSetlist->autoAdvance = false;
        if (wholeProject) engine.applyProjectEdit(next); else engine.configureRegionSetlist(*next.regionSetlist);
        engine.execute({CommandKind::play}); engine.advance(.01);
        expect(engine.transport().playing && !engine.transport().subPlay.playing && !engine.transport().queuedRegionId,
               "Auto off clears a manual queue and cancels its paused Sub Play without resuming it");
        engine.execute({CommandKind::queueRegion, "c"});
        expect(engine.transport().subPlay.playing && engine.transport().subPlay.position == 400,
               "explicitly readding the cleared manual queue rearms its elapsed pre-roll with Auto off");
    }
    for (bool queuedBeforeAuto : {false, true}) for (bool playing : {false, true})
        for (bool wholeProject : {false, true}) {
            auto p = project; p.regionSetlist->autoAdvance = false;
            p.regionSetlist->automaticSubplay = false;
            Engine engine; engine.loadProject(p);
            engine.execute({CommandKind::selectRegion, "a"});
            engine.execute({CommandKind::play}); engine.advance(20);
            if (queuedBeforeAuto) engine.execute({CommandKind::queueRegion, "c"});
            auto state = *engine.project().regionSetlist; state.autoAdvance = true;
            engine.configureRegionSetlist(state);
            if (!queuedBeforeAuto) engine.execute({CommandKind::queueRegion, "c"});
            expect(engine.transport().queuedRegionId == "c", "manual waiting song fixture");
            if (!playing) engine.execute({CommandKind::pause});
            const auto before = engine.transport();
            auto edited = engine.project(); edited.regionSetlist->autoAdvance = false;
            if (wholeProject) engine.applyProjectEdit(edited); else engine.configureRegionSetlist(*edited.regionSetlist);
            expect(!engine.transport().queuedRegionId && !engine.transport().queuedPlaylistEntryId &&
                   !engine.transport().queue.songId && engine.transport().queueStartedAt == 0,
                   "Auto off clears manually queued songs before/after Auto, playing/paused and both edit paths");
            expect(engine.transport().playing == before.playing && engine.transport().position == before.position,
                   "clearing Auto queue preserves main transport");
            engine.advance(.01);
            expect(!engine.transport().queuedRegionId, "Auto off cannot recreate the waiting song on the next tick");
        }
    for (bool nextInit : {false, true}) for (bool bars : {false, true}) for (const ID target : {ID("b"), ID("c")}) {
        auto p = project; p.regionSetlist->automaticSubplayNext = nextInit;
        if (nextInit) for (auto& part : p.songs[0].parts) {
            if (bars) part.subplayInitBars = 2; else part.subplayInitSeconds = 3;
        }
        else if (bars) p.regionSetlist->automaticSubplayBars = 2;
        Engine engine; start(engine, p);
        engine.execute({CommandKind::queueRegion, "b"});
        engine.execute({CommandKind::queueRegion, target});
        const double incomingStart = target == "b" ? 200 : 400;
        expect(engine.transport().subPlay.playing && engine.transport().subPlay.position == incomingStart &&
               engine.transport().position == 97.5 && engine.transport().subPlayPromotion == 0,
               "requeued same or different song starts immediately after seconds/bars or Config Init trigger, without skipping its intro");
        engine.advance(.25);
        expect(engine.transport().subPlay.position == incomingStart + .25,
               "requeued playback advances once and does not replay elapsed lead time");
    }
    for (int mode = 0; mode < 4; ++mode) {
        auto p = project; p.regionSetlist->autoAdvance = false;
        if (mode == 1) p.regionSetlist->automaticSubplay = false;
        if (mode == 2) p.regionSetlist->prepareWithoutPlayback = true;
        if (mode == 3) { p.regionSetlist->automaticSubplayNext = true; p.songs[0].parts[1].subplayInitSeconds = 0; }
        Engine engine; engine.loadProject(p); engine.execute({CommandKind::play}); engine.advance(95);
        engine.execute({CommandKind::queueRegion, "b"});
        expect(!engine.transport().subPlay.playing, "queue before trigger waits; disabled/preparation/zero-init modes never start Sub Play");
        engine.advance(2.5);
        expect(engine.transport().subPlay.playing == (mode == 0), "normal lead triggers later, while modes without pre-roll remain silent");
    }
    {
        auto p = project; p.regionSetlist->automaticSubplay = false;
        Engine engine; start(engine, p); engine.execute({CommandKind::subSeek, "", 400}); engine.execute({CommandKind::subPlay});
        engine.execute({CommandKind::queueRegion, "b"});
        expect(engine.transport().subPlay.playing && engine.transport().subPlay.position == 400,
               "canceling the queue preserves unrelated freely positioned Sub Play");
    }
    {
        Engine engine; start(engine, project);
        engine.execute({CommandKind::subSeek, "", 400});
        engine.execute({CommandKind::queueRegion, "b"});
        expect(engine.transport().subPlay.playing && engine.transport().subPlay.position == 400,
               "canceling a queue preserves a secondary head manually moved away from its original queued song");
    }
}

static void testBeatSeek() {
    Project project; project.id = "beat-seek"; project.name = "Beat seek";
    project.songs = {{"song", "Song", 60, 120, {}, {{"first", "First", 0, 12}, {"second", "Second", 12, 60}}}};
    TimelineMarker tempo;
    tempo.id = "tempo"; tempo.name = "Tempo"; tempo.position = .85;
    tempo.tempoBPM = 90; tempo.tempoBeats = 6; tempo.tempoUnit = 8;
    project.songs.front().markers = std::vector<TimelineMarker>{tempo};
    auto cueProject = project;
    TimelineMarker normal;
    normal.id = "normal"; normal.name = "Normal"; normal.position = 1.5;
    TimelineMarker part;
    part.id = "part"; part.name = "Part"; part.position = 1.2; part.section = true;
    cueProject.songs.front().markers->push_back(normal);
    cueProject.songs.front().markers->push_back(part);
    const auto cueNear = [](double a, double b) { return std::abs(a - b) < 1e-8; };
    for (const auto& [mode, boundary] : std::vector<std::pair<CommandKind, double>>{
        {CommandKind::queueBarSeek, 2.85}, {CommandKind::queueMarkerSeek, 1.5}, {CommandKind::queuePartSeek, 1.2}}) {
        Engine cue; cue.loadProject(cueProject);
        cue.execute({CommandKind::editSeek, {}, 1});
        cue.execute({CommandKind::play});
        cue.execute({mode, {}, 16});
        expect(cue.transport().beatSeek && cueNear(cue.transport().beatSeek->boundary, boundary),
               "Edit must distinguish the next bar, a normal marker and a section marker");
        cue.advance(boundary - 1 + .01);
        expect(!cue.transport().beatSeek && cueNear(cue.transport().position, 16.01),
               "Edit must seek only at the selected boundary");
    }
    Engine noCue; noCue.loadProject(cueProject);
    noCue.execute({CommandKind::editSeek, {}, 2});
    noCue.execute({CommandKind::play});
    noCue.execute({CommandKind::queueMarkerSeek, {}, 16});
    expect(!noCue.transport().beatSeek && cueNear(noCue.transport().editPosition, 16) &&
           cueNear(noCue.transport().position, 2), "Edit moves only the edit cursor when there is no following marker");
    Engine engine; engine.loadProject(project);
    const auto queue = [&](double at) { engine.execute({CommandKind::queueBeatSeek, {}, at}); };
    const auto near = [](double a, double b) { return std::abs(a - b) < 1e-8; };
    queue(.63);
    expect(!engine.transport().playing && !engine.transport().beatSeek && near(engine.transport().position, .63),
           "A stopped ruler click should be an ordinary edit seek");
    engine.execute({CommandKind::play});
    engine.execute({CommandKind::editSeek, {}, 9});
    expect(!engine.transport().beatSeek && near(engine.transport().position, .63) && near(engine.transport().editPosition, 9),
           "Moving the edit cursor in the grid must leave the running transport alone");
    queue(17);
    queue(16);
    auto state = engine.transport();
    expect(state.beatSeek && near(state.beatSeek->boundary, .85) && near(state.beatSeek->destination, 16) &&
           near(state.position, .63) && near(state.editPosition, 16),
           "The last ruler click should arm the next beat while moving only the edit cursor immediately");
    engine.advance(.21);
    expect(engine.transport().beatSeek && near(engine.transport().position, .84), "Playback jumped before the beat");
    engine.advance(.03);
    state = engine.transport();
    expect(!state.beatSeek && state.playing && state.regionId == "second" && near(state.position, 16.02) &&
           near(state.editPosition, 16), "Playback must seek at the beat and consume the rest of the tick at its destination");

    queue(28);
    state = engine.transport();
    expect(state.beatSeek && near(state.beatSeek->boundary, .85 + 46. / 3.),
           "The next beat should follow eighth-note spacing after a meter change");
    engine.execute({CommandKind::cancelBeatSeek});
    engine.advance(.5);
    expect(!engine.transport().beatSeek && near(engine.transport().position, 16.52),
           "Disabling Edit should cancel a pending seek");
    queue(32);
    engine.execute({CommandKind::pause});
    expect(!engine.transport().beatSeek, "Pause must discard a pending seek");

    Engine loop; loop.loadProject(project);
    loop.execute({CommandKind::editSeek, {}, 1.25});
    loop.execute({CommandKind::play});
    loop.execute({CommandKind::loopStart, {}, .9});
    loop.execute({CommandKind::loopEnd, {}, 1.3});
    loop.execute({CommandKind::toggleLoop});
    loop.execute({CommandKind::queueBeatSeek, {}, 16});
    loop.advance(.06);
    state = loop.transport();
    expect(state.beatSeek && near(state.beatSeek->boundary, .85 + 1. / 3.) && near(state.position, .91),
           "An off-beat loop wrap should carry the jump to the next audible beat");
    loop.advance(.3);
    state = loop.transport();
    expect(!state.beatSeek && !state.loop.enabled && near(state.position, 16 + .91 + .3 - (.85 + 1. / 3.)),
           "Seeking out of a loop should leave it at the beat instead of wrapping the new position back");
}

static void testChordMarkers() {
    Song song{"chord-song", "Chords", 40, 120, {}, {
        {"first", "First", 10, 20}, {"second", "Second", 20, 30}, {"third", "Third", 35, 40}
    }};
    Track track{"chord-track", "Chords", {"chords"}};
    track.chordMarkers = {{"b", "first", 5, "G7"}, {"a", "first", 2, "Am7"}, {"c", "second", 0, "Cmaj7"}};
    song.tracks = {track};

    expect(!chordRegion(song, 9) && !chordRegion(song, 30), "A chord can only be inserted inside a region");
    expect(!chordAt(song, 11.9), "No chord is displayed until the first marker");
    expect(chordAt(song, 12)->name == "Am7" && chordAt(song, 19)->name == "G7",
           "The chord follows the latest marker at or before the needle");
    expect(chordAt(song, 20)->name == "Cmaj7" && !chordAt(song, 30) && !chordAt(song, 36),
           "A chord does not carry out of its own region");

    song.parts[0].startTime = 0; song.parts[0].endTime = 10;
    expect(chordAt(song, 2)->name == "Am7" && !chordAt(song, 12),
           "Chord markers move with their region");
}

int main() try {
    testCatSynthEditorKeyboard();
    testCatSynthMonoTransitions();
    testBeatSeek();
    testChordMarkers();
    testQueuedSubplayCancellationAndRequeue();
    testRepeatBetweenSectionMarkersAndStop();
    testPlayFromEmptyTimelineTail();
    testZeroConfigInitUsesOrdinaryQueue();
    testAutomaticSubplayBars();
    testFreeSecondaryCursor();
    testRegionStopRespectsQueue();
    testSubplaySurvivesOutgoingEnd();
    testAutoUntilBlockEnd();
    Project p; p.id="project"; p.name="Show"; p.songs={{"one","One",10,120,{{"track","Click",{"click"}}},{}},{"two","Two",20,100,{},{}},{"three","Three",30,90,{},{}}};
    p.setlists={{"setlist","Setlist",{"one","two","three"}}};
    ProjectTimeSettings relativeTime; relativeTime.timebase = ProjectTimebase::relative;
    p.songs[0].timeSettings = relativeTime;
    Engine tempo; tempo.loadProject(p); tempo.execute({CommandKind::play}); tempo.advance(1);
    tempo.execute({CommandKind::tempo, "", 90});
    tempo.execute({CommandKind::beatsPerBar, "", 6}); tempo.execute({CommandKind::beatUnit, "", 8});
    expect(tempo.currentSong()->bpm == 90 && tempo.currentSong()->beatsPerBar == 6 && tempo.currentSong()->beatUnit == 8, "tempo and meter update the grid model");
    expect(tempo.transport().playing && std::abs(tempo.transport().position - 4.0/3) < 1e-9, "timing edits preserve playback and musical position");
    expect(tempo.project().songs[1].bpm == 100, "timing edit belongs to current arrangement");
    bool invalidTempo = false; try { tempo.execute({CommandKind::tempo, "", 0}); } catch (...) { invalidTempo = true; }
    expect(invalidTempo && tempo.currentSong()->bpm == 90, "invalid tempo is rejected without mutation");
    bool invalidMeter = false; try { tempo.execute({CommandKind::beatUnit, "", 3}); } catch (...) { invalidMeter = true; }
    expect(invalidMeter && tempo.currentSong()->beatUnit == 8, "invalid beat unit is rejected without mutation");
    validate(tempo.project());
    ProjectTimeSettings freeTime; freeTime.timebase = ProjectTimebase::free; freeTime.divisions = 8;
    Engine freeGrid; freeGrid.loadProject(p); freeGrid.execute({CommandKind::editSeek, "", 2});
    freeGrid.setProjectTiming(240, 3, 8, freeTime);
    expect(freeGrid.currentSong()->duration == 10 && freeGrid.transport().editPosition == 2, "free grid keeps absolute timeline and cursor positions");
    expect(freeGrid.currentSong()->timeSettings->divisions == 8 && freeGrid.currentSong()->beatsPerBar == 3, "project timing settings update together");
    freeGrid.execute({CommandKind::tempo, "", 120});
    expect(freeGrid.currentSong()->duration == 10 && freeGrid.transport().editPosition == 2, "toolbar tempo also respects free grid");
    freeTime.divisions = 16;
    bool invalidDivisions = false; try { freeGrid.setProjectTiming(200, 4, 4, freeTime); } catch (...) { invalidDivisions = true; }
    expect(invalidDivisions && freeGrid.currentSong()->bpm == 120 && freeGrid.currentSong()->beatsPerBar == 3, "invalid settings never partially apply tempo or meter");
    Project stretchProject = p;
    AudioClip stretchClip; stretchClip.id = "stretched"; stretchClip.name = "Audio";
    stretchClip.startTime = 2; stretchClip.duration = 6; stretchClip.sourceOffset = 0.5;
    stretchProject.songs[0].tracks[0].clips = {stretchClip};
    stretchProject.songs[0].parts = {{"tempo-region", "Region", 2, 8, 0x123456}};
    stretchProject.songs[0].markers = std::vector<TimelineMarker>{{"tempo-marker", "Marker", 3, 0xabcdef}};
    Engine stretched; stretched.loadProject(stretchProject);
    stretched.execute({CommandKind::editSeek, "", 2}); stretched.execute({CommandKind::play});
    stretched.execute({CommandKind::subSeek, "", 4}); stretched.execute({CommandKind::subPlay});
    stretched.execute({CommandKind::tempo, "", 240});
    const auto& changed = stretched.project().songs[0];
    expect(changed.tracks[0].clips[0].startTime == 1 && changed.tracks[0].clips[0].duration == 3 && changed.tracks[0].clips[0].playbackRate == 2, "all audio timing follows BPM proportionally");
    expect(changed.tracks[0].clips[0].tempoBasePlaybackRate == 1, "BPM edit records the original rate explicitly");
    expect(changed.tracks[0].clips[0].sourceOffset == 0.5 && changed.parts[0].endTime == 4 && changed.markers->at(0).position == 1.5, "source offset remains in file seconds; regions and markers follow tempo");
    expect(stretched.transport().position == 1 && stretched.transport().subPlay.position == 2 && stretched.transport().subPlay.playing, "both playback heads preserve their musical position");
    stretched.execute({CommandKind::tempo, "", 120});
    expect(stretched.currentSong()->tracks[0].clips[0].duration == 6 && stretched.currentSong()->tracks[0].clips[0].playbackRate == 1, "restoring tempo restores original audio speed");
    expect(stretched.currentSong()->tracks[0].clips[0].tempoBasePlaybackRate == 1, "repeated BPM edits preserve the original rate reference");
    stretched.execute({CommandKind::subStop}); stretched.execute({CommandKind::stop});
    expect(stretched.transport().position == 2, "stop anchor follows the tempo changes");
    stretched.execute({CommandKind::tempo,"",600});
    expect(stretched.currentSong()->bpm == 600, "tempo can reach 600 BPM");
    stretched.execute({CommandKind::tempo,"",120});
    for (double invalid : {59.0,601.0}) {
        bool rejected = false; try { stretched.execute({CommandKind::tempo,"",invalid}); } catch (...) { rejected = true; }
        expect(rejected && stretched.currentSong()->bpm == 120, "BPM range is enforced by the engine");
    }
    validate(stretched.project());
    Project grouped = p;
    grouped.songs[0].tracks.push_back({"b", "Piano", {"keys"}});
    grouped.songs[0].tracks.push_back({"c", "Guitar", {"guitar"}});
    grouped.songs[0].tracks.push_back({"d", "Pad", {"keys"}});
    Engine groups; groups.loadProject(grouped); groups.execute({CommandKind::play}); groups.advance(1);
    groups.groupTracks({"d", "b"});
    auto groupedTracks = groups.project().songs[0].tracks;
    expect(groupedTracks[1].id == "b" && groupedTracks[2].id == "d" && groupedTracks[2].parentTrackID == "b", "group uses uppermost selected track and gathers nonadjacent children");
    expect(groups.transport().playing && groups.transport().position == 1, "group preserves transport");
    expect(groupedTracks[2].patch && groupedTracks[2].patch->firstChannel == -2 && !groupedTracks[2].secondaryPatch, "group creation defaults children to Master Group and second send to None");
    expect(groupedTracks[1].patch && groupedTracks[1].patch->firstChannel == 0, "folder defaults to Master");
    groups.setOutputPatch("d", 3, 2, 1);
    expect(groups.project().songs[0].tracks[2].secondaryPatch->firstChannel == 3, "second send is independent");
    groups.setOutputPatch("", 5, 2, 1);
    expect(groups.project().masterSecondaryPatch->firstChannel == 5, "Master supports second hardware output");
    bool routingCycle = false; try { groups.setOutputPatch("b", -2, 2); } catch (...) { routingCycle = true; }
    expect(routingCycle, "root folder cannot feed itself through Master Group");
    bool masterCycle = false; try { groups.setOutputPatch("", 0, 2); } catch (...) { masterCycle = true; }
    expect(masterCycle, "Master cannot feed itself");
    validate(groups.project());
    groups.reorderTrack("b", "track");
    expect(groups.project().songs[0].tracks[0].id == "b" && groups.project().songs[0].tracks[1].id == "d", "folder drag moves children with it");
    validate(groups.project());
    groups.reorderTrack("d", "");
    expect(!groups.project().songs[0].tracks.back().parentTrackID, "child may move out of folder");
    validate(groups.project());
    bool invalidGroup = false; try { groups.groupTracks({"b", "missing"}); } catch (...) { invalidGroup = true; }
    expect(invalidGroup && !groups.project().songs[0].tracks.back().parentTrackID, "invalid group changes nothing");
    groups.groupTracks({"b", "d"}); groups.groupTracks({"track", "b"}); validate(groups.project());
    expect(groups.project().songs[0].tracks[1].parentTrackID == "b", "regrouping keeps existing children");
    {
        Project nested = p;
        auto& tracks = nested.songs[0].tracks;
        tracks = {{"outer", "Outer", {"other"}}, {"member", "Member", {"other"}},
                  {"last", "Last", {"other"}}, {"incoming", "Incoming", {"other"}},
                  {"inner", "Inner", {"other"}}, {"leaf", "Leaf", {"other"}}};
        tracks[1].parentTrackID = "outer"; tracks[2].parentTrackID = "outer";
        tracks[4].parentTrackID = "incoming"; tracks[5].parentTrackID = "inner";
        tracks[3].volume = 0.37; tracks[3].outputs = std::vector<OutputPatch>{{0,2},{5,2}};
        tracks[4].patch = OutputPatch{-2,2}; tracks[5].patch = OutputPatch{-2,2};
        Engine tree; tree.loadProject(nested); tree.execute({CommandKind::play}); tree.advance(1);
        tree.reorderTrack("incoming", "member");
        auto result = tree.currentSong()->tracks;
        expect(result[2].id == "last" && result[3].id == "incoming" && result[3].parentTrackID == "outer", "nested drop appends after destination's last child");
        expect(result[4].parentTrackID == "incoming" && result[5].parentTrackID == "inner", "nested drop preserves all descendant folders");
        expect(result[3].volume == 0.37 && result[3].outputPatches()[0].firstChannel == -2 && result[3].outputPatches()[1].firstChannel == 5, "folder feeds its new parent while preserving gain and hardware send");
        expect(tree.transport().playing && tree.transport().position == 1, "nested drop does not reset transport");
        tree.reorderTrack("outer", "leaf");
        expect(tree.currentSong()->tracks[0].id == "outer" && !tree.currentSong()->tracks[0].parentTrackID, "self-descendant drop is a no-op");
        tree.reorderTrack("incoming", "");
        result = tree.currentSong()->tracks;
        expect(!result[3].parentTrackID && result[3].outputPatches()[0].firstChannel == 0 && result[4].parentTrackID == "incoming", "moving nested tree out restores root output and keeps inner routes");
        validate(tree.project());
        nested.songs[0].tracks[0].routing = TrackRouting{};
        nested.songs[0].tracks[0].routing->transmitters = {"incoming"};
        tree.execute({CommandKind::stopAll}); tree.loadProject(nested);
        bool rejected = false;
        try { tree.reorderTrack("incoming", "member"); } catch (...) { rejected = true; }
        expect(rejected && !tree.currentSong()->tracks[3].parentTrackID && tree.currentSong()->tracks[3].outputPatches()[0].firstChannel == 0, "feedback-producing nested drop rolls back atomically");
    }
    {
        auto project = p;
        auto& tracks = project.songs[0].tracks;
        tracks = {{"outer", "Outer", {"other"}}, {"inner", "Inner", {"other"}},
                  {"folder", "Folder", {"other"}}, {"leaf", "Leaf", {"other"}},
                  {"last", "Last", {"other"}}, {"outside", "Outside", {"other"}}};
        tracks[1].parentTrackID = "outer"; tracks[2].parentTrackID = "inner";
        tracks[3].parentTrackID = "folder"; tracks[4].parentTrackID = "inner";
        tracks[2].patch = OutputPatch{-2,2}; tracks[3].patch = OutputPatch{-2,2};
        Engine tree; tree.loadProject(project);
        tree.reorderTrack("folder", "inner");
        auto result = tree.currentSong()->tracks;
        expect(result[1].id == "folder" && result[1].parentTrackID == "outer" && result[2].parentTrackID == "folder" && result[3].id == "inner", "dragging a nested folder above its own parent lifts it before that parent with children intact");
        tree.reorderTrack("folder", "outer");
        result = tree.currentSong()->tracks;
        expect(result[0].id == "folder" && !result[0].parentTrackID && result[0].outputPatches()[0].firstChannel == 0 && result[1].parentTrackID == "folder", "dragging above a root folder detaches the child subtree and restores its master output");
        tree.reorderTrack("leaf", "folder");
        result = tree.currentSong()->tracks;
        expect(result[0].id == "leaf" && !result[0].parentTrackID && result[1].id == "folder", "an individual child exits above its folder");
        validate(tree.project());
    }
    Project ignoreProject = p; ignoreProject.songs[0].duration = 120;
    ignoreProject.songs[0].parts = {{"ignore-root", "Special", 0, 60}, {"ignore-first", "One", 0, 25}, {"ignore-second", "Two", 20, 40}, {"ignore-third", "Three", 40, 60}, {"ignore-queue", "Queued", 80, 100}};
    for (int i = 1; i <= 3; ++i) ignoreProject.songs[0].parts[i].parentRegionID = "ignore-root";
    AudioClip ignoredSource; ignoredSource.id = "ignore-audio"; ignoredSource.name = "Tail"; ignoredSource.startTime = 0; ignoredSource.duration = 25; ignoredSource.audioFile = AudioFile{"tail.wav"};
    ignoreProject.songs[0].tracks[0].clips = {ignoredSource};
    Engine ignore; ignore.loadProject(ignoreProject); ignore.execute({CommandKind::selectRegion, "ignore-first"}); ignore.execute({CommandKind::play}); ignore.advance(10);
    ignore.execute({CommandKind::ignoreNext});
    expect(ignore.transport().ignoreNextAfter == 20 && ignore.transport().ignoreNextEnd == 25, "Ignore Next retains the current song's overlapping tail");
    ignore.advance(14); expect(ignore.transport().playing && ignore.transport().position == 24, "Ignore Next waits for last current audio");
    ignore.advance(2); expect(!ignore.transport().playing && ignore.transport().position == 25 && !ignore.transport().ignoreNextAfter, "Ignore Next stops exactly at audio end without queue");
    ignore.execute({CommandKind::selectRegion, "ignore-first"}); ignore.execute({CommandKind::play}); ignore.execute({CommandKind::queueRegion, "ignore-queue"}); ignore.execute({CommandKind::ignoreNext}); ignore.advance(26);
    expect(ignore.transport().playing && ignore.transport().regionId == "ignore-queue" && ignore.transport().position == 81 && !ignore.transport().ignoreNextAfter, "Ignore Next consumes boundary once and resumes the queued song");
    ignore.execute({CommandKind::stopAll}); ignore.execute({CommandKind::selectRegion, "ignore-first"}); ignore.execute({CommandKind::play}); ignore.execute({CommandKind::ignoreNext}); ignore.execute({CommandKind::ignoreNext}); ignore.advance(26);
    expect(ignore.transport().playing && !ignore.transport().ignoreNextAfter && ignore.transport().position == 26, "Ignore Next toggles off without seeking or stopping");
    ignore.execute({CommandKind::stopAll}); ignore.execute({CommandKind::selectRegion, "ignore-first"}); ignore.execute({CommandKind::play}); ignore.advance(24);
    ignore.execute({CommandKind::ignoreNext});
    expect(ignore.transport().ignoreNextRegionId == "ignore-first" && ignore.transport().ignoreNextAfter == 20 && ignore.transport().ignoreNextEnd == 25, "late Ignore Next targets the previous song while its audio still plays");
    ignore.execute({CommandKind::ignoreNext});
    expect(!ignore.transport().ignoreNextAfter && ignore.transport().position == 24, "late toggle off restores the next song without moving the cursor");
    ignore.execute({CommandKind::ignoreNext});
    expect(ignore.transport().ignoreNextRegionId == "ignore-first", "toggling on again after crossing a marker retains the audible tail");
    ignore.advance(2); expect(!ignore.transport().playing && ignore.transport().position == 25, "late Ignore Next uses actual file end");
    ignore.execute({CommandKind::stopAll}); ignore.execute({CommandKind::selectRegion, "ignore-third"}); ignore.execute({CommandKind::play}); ignore.execute({CommandKind::ignoreNext});
    expect(!ignore.transport().ignoreNextAfter, "last drawer song cannot ignore a nonexistent next song");
    ignore.setRegionPitch("ignore-first", 8, {"track"}, {});
    expect(!ignore.project().songs[0].parts[1].pitchSemitones, "running transport ignores region Tuner");
    ignore.execute({CommandKind::stopAll});
    ignore.setRegionPitch("ignore-first", 12, {"track", "deleted-track"}, {"deleted-group"});
    expect(ignore.project().songs[0].parts[1].pitchTrackIDs == std::vector<ID>{"track"} &&
           ignore.project().songs[0].parts[1].pitchGroupIDs == std::vector<ID>{}, "ignore obsolete Tuner targets and preserve explicit selection");
    ignore.setRegionPitch("ignore-second", -12, {"track"}, {});
    expect(ignore.project().songs[0].parts[1].pitchSemitones == 12 && ignore.project().songs[0].parts[2].pitchSemitones == -12, "each drawer song owns its pitch settings");
    bool pitchRejected = false; try { ignore.setRegionPitch("ignore-first", 13, {"track"}, {}); } catch (...) { pitchRejected = true; }
    expect(pitchRejected && ignore.project().songs[0].parts[1].pitchSemitones == 12, "region pitch rejects out of range without changing state");
    bool lowPitchRejected = false; try { ignore.setRegionPitch("ignore-second", -13, {"track"}, {}); } catch (...) { lowPitchRejected = true; }
    expect(lowPitchRejected && ignore.project().songs[0].parts[2].pitchSemitones == -12, "region pitch rejects values below one octave without changing state");
    Engine restoredPitch; restoredPitch.loadProject(ignore.project());
    expect(restoredPitch.project().songs[0].parts[1].pitchSemitones == 12 && restoredPitch.project().songs[0].parts[2].pitchSemitones == -12, "full-octave region tuner values survive loading the project");
    Project editable = p;
    editable.songs[0].tracks[0].clips.push_back({"clip", {}, "Clip", 2, 3, 0, {0.5}});
    Project trackOrderProject = editable;
    trackOrderProject.songs[0].parts = {{"track-order-region", "Song", 2, 5}};
    trackOrderProject.songs[0].tracks.push_back({"second-normal", "Keys", {"keys"}});
    Engine fixedTrackOrder; fixedTrackOrder.loadProject(trackOrderProject);
    fixedTrackOrder.addTrack("video-first", "Ignored", {"video"});
    fixedTrackOrder.addTrack("teleprompter", "Ignored", {"teleprompt"});
    fixedTrackOrder.addTrack("video-second", "Ignored", {"video"});
    fixedTrackOrder.addTrack("timecode", "Ignored", {"timecode"});
    auto trackIDs = [](const Engine& engine) { std::vector<ID> ids; for (const auto& track : engine.project().songs[0].tracks) ids.push_back(track.id); return ids; };
    const std::vector<ID> canonicalTrackIDs{"timecode", "teleprompter", "video-first", "video-second", "track", "second-normal"};
    expect(trackIDs(fixedTrackOrder) == canonicalTrackIDs, "special track creation always uses Timecode, Teleprompter, Video prefix");
    const auto timecodeItem = fixedTrackOrder.project().songs[0].tracks[0].clips[0];
    fixedTrackOrder.execute({CommandKind::play}); fixedTrackOrder.advance(0.5);
    fixedTrackOrder.reorderTrack("timecode", "track");
    expect(trackIDs(fixedTrackOrder) == canonicalTrackIDs, "dragging a special track cannot move it into normal tracks");
    fixedTrackOrder.reorderTrack("second-normal", "timecode");
    expect(trackIDs(fixedTrackOrder) == std::vector<ID>({"timecode", "teleprompter", "video-first", "video-second", "second-normal", "track"}), "normal drag before a special track stays below the special prefix");
    fixedTrackOrder.groupTracks({"track", "second-normal"});
    expect(fixedTrackOrder.project().songs[0].tracks[5].parentTrackID == "second-normal", "normal grouping remains contiguous below special tracks");
    auto oldTrackOrder = fixedTrackOrder.project();
    auto oldSpecial = std::move(oldTrackOrder.songs[0].tracks[0]);
    oldTrackOrder.songs[0].tracks.erase(oldTrackOrder.songs[0].tracks.begin());
    oldTrackOrder.songs[0].tracks.push_back(std::move(oldSpecial));

    for (const auto* role : {"teleprompt", "teleprompt2"}) {
        auto stacked = editable;
        auto& track = stacked.songs[0].tracks[0];
        track.role = {role}; track.name = fixedTrackName(track.role);
        track.clips = {{"lyrics-first", {}, "First", 1, 2}, {"lyrics-second", {}, "Second", 1, 2}};
        for (auto& clip : track.clips) clip.text = clip.name;
        Engine lyrics; lyrics.loadProject(stacked);
        lyrics.execute({CommandKind::play}); lyrics.advance(.25);
        lyrics.execute({CommandKind::subSeek, "", 8}); lyrics.execute({CommandKind::subPlay});
        lyrics.moveClip("lyrics-second", 2);
        auto added = track.clips[0]; added.id = "lyrics-third";
        lyrics.addRecordedClip("track", added);
        expect(lyrics.project().songs[0].tracks[0].clips.size() == 3, "overlapping TP lyrics are retained during edits");
        expect(lyrics.transport().playing && lyrics.transport().position == .25 && lyrics.transport().subPlay.playing && lyrics.transport().subPlay.position == 8,
               "stacked lyrics edits preserve both live clocks");
        validate(lyrics.project());
    }
    fixedTrackOrder.applyProjectEdit(oldTrackOrder);
    expect(fixedTrackOrder.project().songs[0].tracks[0].id == "timecode", "project edits and undo normalize older special track order");
    expect(fixedTrackOrder.transport().playing && fixedTrackOrder.transport().position == 0.5, "ordering preserves live transport");
    const auto& orderedTimecodeItem = fixedTrackOrder.project().songs[0].tracks[0].clips[0];
    expect(orderedTimecodeItem.id == timecodeItem.id && orderedTimecodeItem.startTime == timecodeItem.startTime && orderedTimecodeItem.duration == timecodeItem.duration, "ordering preserves fixed timecode region items");
    Engine loadOldTrackOrder; loadOldTrackOrder.loadProject(oldTrackOrder);
    expect(trackIDs(loadOldTrackOrder) == trackIDs(fixedTrackOrder), "loading older track order normalizes without rejecting the document");
    validate(loadOldTrackOrder.project());
    Track importedVideo{"video-import", "Video", {"video"}};
    importedVideo.clips.push_back({"video-import-clip", {}, "Video", 6, 2});
    fixedTrackOrder.insertAudioTracks("one", {importedVideo});
    expect(trackIDs(fixedTrackOrder) == std::vector<ID>({"timecode", "teleprompter", "video-first", "video-second", "video-import", "second-normal", "track"}), "imported special tracks enter their canonical prefix slot");
    auto deletedSpecialOrder = fixedTrackOrder.project();
    deletedSpecialOrder.songs[0].tracks.erase(deletedSpecialOrder.songs[0].tracks.begin() + 1);
    fixedTrackOrder.applyProjectEdit(deletedSpecialOrder);
    expect(trackIDs(fixedTrackOrder)[1] == "video-first", "deleting a special track leaves no empty prefix slot");
    Engine completeSpecialOrder; completeSpecialOrder.loadProject(trackOrderProject);
    const std::vector<ID> specialRoles{"timecode", "teleprompt", "teleprompt2", "chords", "generatedClick"};
    std::set<ID> createdRoles;
    for (auto role = specialRoles.rbegin(); role != specialRoles.rend(); ++role) {
        completeSpecialOrder.addTrack(*role, "Ignored", {*role});
        createdRoles.insert(*role);
        std::vector<ID> expected;
        for (const auto& kind : specialRoles) if (createdRoles.count(kind)) expected.push_back(kind);
        expected.insert(expected.end(), {"track", "second-normal"});
        expect(trackIDs(completeSpecialOrder) == expected, "missing special tracks enter Timecode, TP1, TP2, Chords, Click order without gaps");
    }
    const auto completeOrder = trackIDs(completeSpecialOrder);
    for (const auto& role : specialRoles) {
        completeSpecialOrder.reorderTrack(role, "second-normal");
        expect(trackIDs(completeSpecialOrder) == completeOrder, "every special track stays before normal tracks when reordered");
    }
    auto withoutTP1 = completeSpecialOrder.project();
    withoutTP1.songs[0].tracks.erase(withoutTP1.songs[0].tracks.begin() + 1);
    completeSpecialOrder.applyProjectEdit(withoutTP1);
    expect(trackIDs(completeSpecialOrder) == std::vector<ID>({"timecode", "teleprompt2", "chords", "generatedClick", "track", "second-normal"}), "deleting TP1 leaves no empty slot before TP2");
    completeSpecialOrder.addTrack("teleprompt", "Ignored", {"teleprompt"});
    expect(trackIDs(completeSpecialOrder) == completeOrder, "recreating TP1 restores its canonical position");
    Engine reopenedSpecialOrder; reopenedSpecialOrder.loadProject(completeSpecialOrder.project());
    expect(trackIDs(reopenedSpecialOrder) == completeOrder, "special track order survives cross-platform project reopening");
    Engine textTracks; textTracks.loadProject(editable);
    textTracks.addTrack("chords-one", "Ignored", {"chords"});
    textTracks.addTrack("lyrics", "Ignored", {"teleprompt"});
    textTracks.addTrack("chords-two", "Ignored", {"chords"});
    textTracks.addTrack("text-video", "Ignored", {"video"});
    expect(trackIDs(textTracks) == std::vector<ID>({"lyrics", "chords-one", "chords-two", "text-video", "track"}), "Chords tracks follow teleprompter, precede legacy video and retain duplicate order");
    const auto textTrack = [&](const ID& id) -> const Track& {
        const auto& tracks = textTracks.project().songs[0].tracks;
        return *std::find_if(tracks.begin(), tracks.end(), [&](const auto& track) { return track.id == id; });
    };
    AudioClip textItem{"text-item", {}, "Chords", 2, 10}; textItem.text = u8"C♯m / G♭ — Refrão 🎵";
    textTracks.addRecordedClip("chords-one", textItem);
    textTracks.execute({CommandKind::play}); textTracks.advance(0.5);
    textTracks.execute({CommandKind::subSeek, "", 4}); textTracks.execute({CommandKind::subPlay});
    std::string maximumEmoji; for (int n = 0; n < 10000; ++n) maximumEmoji += u8"🎤";
    textTracks.setClipText("text-item", maximumEmoji);
    expect(textTrack("chords-one").clips[0].text == maximumEmoji, "Chords text permits long Unicode content without a character limit");
    for (const auto& invalidText : {std::string("\xc0\xaf"), std::string("\xed\xa0\x80"), std::string("\xf4\x90\x80\x80")}) {
        bool rejectedText = false; try { textTracks.setClipText("text-item", invalidText); } catch (...) { rejectedText = true; }
        expect(rejectedText && textTrack("chords-one").clips[0].text == maximumEmoji, "malformed Unicode text edits are atomic");
    }
    for (const auto* id : {"missing", "clip"}) {
        bool rejectedText = false; try { textTracks.setClipText(id, "invalid"); } catch (...) { rejectedText = true; }
        expect(rejectedText && textTrack("chords-one").clips[0].text == maximumEmoji, "text setter rejects unknown or audio items atomically");
    }
    bool crossedTextTrack = false; try { textTracks.moveClip("text-item", 3, "chords-two"); } catch (...) { crossedTextTrack = true; }
    expect(crossedTextTrack && textTrack("chords-one").clips[0].text == maximumEmoji && textTrack("chords-two").clips.empty(), "text item stays on its own Chords track even when destination kind matches");
    textTracks.moveClip("text-item", 3, "chords-one");
    bool crossedTextKind = false; try { textTracks.moveClip("text-item", 4, "lyrics"); } catch (...) { crossedTextKind = true; }
    expect(crossedTextKind && textTrack("chords-one").clips[0].startTime == 3, "text item cannot cross into a different special kind");
    bool textMediaRejected = false; Track textMedia{"chords-one", "Chords", {"chords"}}; textMedia.clips.push_back({"invalid-media", {}, "Audio", 0, 1});
    try { textTracks.insertAudioTracks("one", {textMedia}); } catch (...) { textMediaRejected = true; }
    expect(textMediaRejected && textTrack("chords-one").clips.size() == 1, "media import cannot populate a Chords text track");
    auto textAudio = textItem; textAudio.id = "text-audio"; textAudio.audioFile = AudioFile{"Steams/invalid.wav", {}};
    textMediaRejected = false; try { textTracks.addRecordedClip("lyrics", textAudio); } catch (...) { textMediaRejected = true; }
    expect(textMediaRejected && textTrack("lyrics").clips.empty(), "text insertion rejects audio metadata before committing");
    std::string lyricsMaximum; for (int n=0; n<10000; ++n) lyricsMaximum += u8"🎵";
    AudioClip lyricsItem{"lyrics-item", {}, "Teleprompter",2,10}; lyricsItem.text=lyricsMaximum;
    textTracks.addRecordedClip("lyrics",lyricsItem);
    expect(textTrack("lyrics").clips[0].text==lyricsMaximum,"Teleprompter permits long Unicode content without a character limit");
    textTracks.setClipText("lyrics-item", lyricsMaximum + "A");
    expect(textTrack("lyrics").clips[0].text == lyricsMaximum + "A", "Teleprompter edits retain the entire long text");
    for (const auto kind : {CommandKind::mute, CommandKind::solo, CommandKind::volume, CommandKind::pan}) {
        bool rejectedControl = false; try { textTracks.execute({kind, "chords-one", 0.5}); } catch (...) { rejectedControl = true; }
        expect(rejectedControl, "audio controls are unavailable on Chords tracks");
    }
    expect(textTracks.transport().playing && textTracks.transport().position == 0.5 && textTracks.transport().subPlay.playing && textTracks.transport().subPlay.position == 4, "text creation and edits preserve both live clocks");
    validate(textTracks.project());
    {
        auto repeatedText = textTracks.project();
        repeatedText.songs[0].duration = std::max(repeatedText.songs[0].duration, 26.0);
        auto& repeated = repeatedText.songs[0].tracks[0].clips[0];
        repeated.startTime = 0; repeated.duration = 26;
        repeated.loopStart = 0; repeated.loopLength = 10; repeated.sourceOffset = 8;
        Engine textRepeat; textRepeat.loadProject(repeatedText);
        expect(textRepeat.project().songs[0].tracks[0].clips[0].loopLength == 10 && textRepeat.project().songs[0].tracks[0].clips[0].sourceOffset == 8,
               "stretched lyrics retain visual repeat timing through core project load");
        repeated.audioFile = AudioFile{"Stems/not-text.wav", {}};
        bool rejected = false; try { validate(repeatedText); } catch (...) { rejected = true; }
        expect(rejected, "visual text repetition cannot permit audio media on text items");
    }
    for (const auto* role : {"video", "chords"}) {
        auto singleLane = editable;
        auto& track = singleLane.songs[0].tracks[0];
        track.role = {role}; track.name = fixedTrackName(track.role);
        track.clips = {{"lane-first", {}, "First", 1, 2}, {"lane-second", {}, "Second", 5, 2}};
        if (std::string(role) != "video") for (auto& item : track.clips) item.text = "Text";
        singleLane.songs[0].tracks.push_back({"same-kind-destination", track.name, {role}});
        Engine lane; lane.loadProject(singleLane); lane.execute({CommandKind::play}); lane.advance(0.25);
        lane.execute({CommandKind::subSeek, "", 8}); lane.execute({CommandKind::subPlay});
        bool overlapRejected = false; try { lane.moveClip("lane-second", 2); } catch (...) { overlapRejected = true; }
        expect(overlapRejected && lane.project().songs[0].tracks[0].clips[1].startTime == 5, "single-lane special move rejects overlap atomically");
        bool rowRejected = false; try { lane.moveClip("lane-first", 1, "same-kind-destination"); } catch (...) { rowRejected = true; }
        expect(rowRejected && lane.project().songs[0].tracks[1].clips.empty(), "special items cannot leave their original track");
        auto overlap = lane.project().songs[0].tracks[0].clips[0]; overlap.id = "overlap-new"; overlap.startTime = 2;
        bool addRejected = false; try { lane.addRecordedClip("track", overlap); } catch (...) { addRejected = true; }
        expect(addRejected && lane.project().songs[0].tracks[0].clips.size() == 2, "special add rejects overlapping items before commit");
        lane.moveClip("lane-second", 3);
        expect(lane.project().songs[0].tracks[0].clips.back().startTime == 3, "adjacent single-lane special items remain valid");
        expect(lane.transport().playing && lane.transport().position == 0.25 && lane.transport().subPlay.playing && lane.transport().subPlay.position == 8, "special item edits preserve both live clocks");
        validate(lane.project());
    }
    fixedTrackOrder.applyProjectEdit(oldTrackOrder);
    expect(trackIDs(fixedTrackOrder) == trackIDs(loadOldTrackOrder), "undo restores the canonical special prefix and normal groups");
    Engine timecodeSpan; timecodeSpan.loadProject(oldTrackOrder);
    auto trimmedTimecode = timecodeSpan.project();
    trimmedTimecode.songs[0].timeSettings = relativeTime;
    auto& trimmedTimecodeClip = trimmedTimecode.songs[0].tracks[0].clips[0];
    const auto timecodeClipID = trimmedTimecodeClip.id;
    trimmedTimecodeClip.timecodeStartOffset = -1; trimmedTimecodeClip.timecodeEndOffset = 8; trimmedTimecodeClip.sourceOffset = 3;
    timecodeSpan.applyProjectEdit(trimmedTimecode);
    expect(timecodeSpan.project().songs[0].tracks[0].clips[0].startTime == 1 && timecodeSpan.project().songs[0].tracks[0].clips[0].duration == 12 && timecodeSpan.project().songs[0].duration == 13, "Timecode can extend both sides without source repetition and grows the timeline");
    timecodeSpan.moveRegion("track-order-region", 20);
    expect(timecodeSpan.project().songs[0].tracks[0].clips[0].startTime == 19 && timecodeSpan.project().songs[0].tracks[0].clips[0].duration == 12, "Timecode span overrides follow their owning region on move");
    timecodeSpan.resizeRegion("track-order-region", 20, 25);
    expect(timecodeSpan.project().songs[0].tracks[0].clips[0].duration == 14 && timecodeSpan.project().songs[0].duration == 33, "region edge edits keep the relative Timecode span attached");
    timecodeSpan.execute({CommandKind::tempo, "", 240});
    auto scaledTimecode = timecodeSpan.project(); timecodeSpan.applyProjectEdit(scaledTimecode);
    const auto& scaledTimecodeClip = timecodeSpan.project().songs[0].tracks[0].clips[0];
    expect(scaledTimecodeClip.startTime == 9.5 && scaledTimecodeClip.duration == 7 && scaledTimecodeClip.timecodeStartOffset == -0.5 && scaledTimecodeClip.timecodeEndOffset == 4, "Timecode span offsets scale with BPM and survive subsequent edits");
    expect(scaledTimecodeClip.sourceOffset == 3 && !scaledTimecodeClip.loopStart && !scaledTimecodeClip.loopLength, "Timecode edge edits never loop or alter the source offset");
    bool timecodeRegionRejected = false;
    try { timecodeSpan.regionsFromClips({{"clip", "normal-from-item"}, {timecodeClipID, "tc-from-item"}}); } catch (...) { timecodeRegionRejected = true; }
    expect(timecodeRegionRejected && timecodeSpan.project().songs[0].parts.size() == 1, "derived Timecode items cannot create regions even in an atomic mixed batch");
    bool timecodeMoveRejected = false; try { timecodeSpan.moveClip(timecodeClipID, 100); } catch (...) { timecodeMoveRejected = true; }
    expect(timecodeMoveRejected && timecodeSpan.project().songs[0].tracks[0].clips[0].startTime == 9.5, "Timecode item cannot move independently of its region");
    auto loopedTimecode = timecodeSpan.project(); loopedTimecode.songs[0].tracks[0].clips[0].loopLength = 3;
    bool timecodeLoopRejected = false; try { timecodeSpan.applyProjectEdit(loopedTimecode); } catch (...) { timecodeLoopRejected = true; }
    expect(timecodeLoopRejected && !timecodeSpan.project().songs[0].tracks[0].clips[0].loopLength, "Timecode never repeats its source through clip loop fields");
    Project mediaMoveProject = editable;
    mediaMoveProject.songs[0].tracks[0].clips[0].audioFile = AudioFile{"Steams/audio.wav", {}};
    Track videoMoveTrack{"video-move", "Video", {"video"}};
    videoMoveTrack.clips.push_back({"video-move-item", {}, "Movie", 2, 3});
    videoMoveTrack.clips[0].audioFile = AudioFile{"Videos/movie.mov", {}};
    mediaMoveProject.songs[0].tracks.push_back(videoMoveTrack);
    mediaMoveProject.songs[0].tracks.push_back({"audio-move", "Audio", {"other"}});
    Engine mediaMoves; mediaMoves.loadProject(mediaMoveProject);
    mediaMoves.moveClip("video-move-item", 4, "audio-move");
    const auto& mediaDestination = mediaMoves.project().songs[0].tracks.back();
    expect(mediaDestination.id == "audio-move" && mediaDestination.clips[0].id == "video-move-item" && mediaDestination.clips[0].startTime == 4, "video can move into a standard audio track");
    bool audioToLegacyVideoRejected = false;
    try { mediaMoves.moveClip("clip", 4, "video-move"); } catch (...) { audioToLegacyVideoRejected = true; }
    expect(audioToLegacyVideoRejected, "ordinary audio cannot move into the legacy special Video track");
    Project crossMediaProject = mediaMoveProject;
    crossMediaProject.songs[0].tracks.push_back({"teleprompter-move", "Teleprompter", {"teleprompt"}});
    Engine crossMedia; crossMedia.loadProject(crossMediaProject);
    crossMedia.moveClip("video-move-item", 6, "teleprompter-move");
    const auto& teleprompterAfterMove = crossMedia.project().songs[0].tracks.front();
    expect(teleprompterAfterMove.id == "teleprompter-move" && teleprompterAfterMove.clips.size() == 1 && teleprompterAfterMove.clips[0].startTime == 6,
           "a video item moves from Video to Teleprompter");
    crossMedia.moveClip("video-move-item", 8, "video-move");
    expect(crossMedia.project().songs[0].tracks[1].clips.size() == 1 && crossMedia.project().songs[0].tracks[1].clips[0].startTime == 8,
           "a Teleprompter video item moves back to Video");
    auto mislabeledVideo = editable; mislabeledVideo.songs[0].tracks[0].clips[0].audioFile = AudioFile{"Videos/movie.wav", {}};
    mislabeledVideo.songs[0].tracks.push_back({"audio-move", "Audio", {"other"}});
    mediaMoves.execute({CommandKind::stopAll});
    mediaMoves.loadProject(mislabeledVideo);
    expect(mediaMoves.project().songs[0].tracks[0].clips[0].audioFile->path == "Videos/movie.wav", "managed movie soundtracks are permitted on standard tracks");
    Project capacityProject = editable;
    capacityProject.songs[0].tracks.clear();
    for (int index = 0; index < 1000; ++index) capacityProject.songs[0].tracks.push_back({"capacity-" + std::to_string(index), "Track", {"other"}});
    validate(capacityProject);
    Engine trackCapacity; trackCapacity.loadProject(capacityProject);
    trackCapacity.addTrack("extra-created", "Extra", {"other"});
    expect(trackCapacity.project().songs[0].tracks.size() == 1001, "creation supports more than 1000 tracks");
    Track capacityImport{"extra-imported", "Extra", {"other"}};
    capacityImport.clips.push_back({"capacity-clip", {}, "Audio", 0, 1});
    trackCapacity.insertAudioTracks("one", {capacityImport});
    expect(trackCapacity.project().songs[0].tracks.size() == 1002, "audio import supports more than 1000 tracks");
    capacityProject.songs[1].tracks.push_back({"extra-capacity", "Extra", {"other"}});
    validate(capacityProject);
    Project itemFXProject = editable;
    itemFXProject.songs[0].tracks[0].clips[0].gain = 0.5;
    itemFXProject.songs[0].tracks[0].clips[0].sourceOffset = 1;
    itemFXProject.songs[0].tracks[0].clips[0].loopStart = 0;
    itemFXProject.songs[0].tracks[0].clips[0].loopLength = 2;
    Engine itemEffects; itemEffects.loadProject(itemFXProject);
    itemEffects.execute({CommandKind::play}); itemEffects.advance(0.5);
    itemEffects.execute({CommandKind::subSeek, "", 4}); itemEffects.execute({CommandKind::subPlay});
    {
        Engine capturedPresets; capturedPresets.loadProject(itemEffects.project());
        capturedPresets.execute({CommandKind::play}); capturedPresets.advance(0.5);
        const auto track = capturedPresets.project().songs[0].tracks[0].id;
        const std::string preset = "{\"inserted\":[\"External:large\"],\"externalPlugins\":[{\"id\":\"large\",\"componentState\":\"" + std::string(128 * 1024, 'A') + "\"}]}";
        capturedPresets.setFX(track, preset); capturedPresets.setFX("", preset);
        expect(capturedPresets.project().songs[0].tracks[0].fxJSON == preset && capturedPresets.project().masterFXJSON == preset,
               "track and Master save VST3 presets larger than 64 KiB like item FX");
        expect(capturedPresets.transport().playing && capturedPresets.transport().position == 0.5,
               "capturing large presets leaves playback untouched");
        const std::string excessive(32 * 1024 * 1024 + 1, 'x');
        for (const auto& target : {track, std::string()}) {
            bool rejected = false;
            try { capturedPresets.setFX(target, excessive); } catch (...) { rejected = true; }
            expect(rejected && capturedPresets.project().songs[0].tracks[0].fxJSON == preset && capturedPresets.project().masterFXJSON == preset,
                   "oversized preset rejection preserves the last captured state");
        }
    }
    const std::string itemFXJSON = R"({"inserted":["EQ","Delay"],"eqEnabled":true,"delayMix":25})";
    itemEffects.setClipFX("clip", itemFXJSON);
    const auto& itemWithFX = itemEffects.project().songs[0].tracks[0].clips[0];
    expect(itemWithFX.fxJSON == itemFXJSON && !itemEffects.project().songs[0].tracks[0].fxJSON, "item effects remain independent of track effects");
    expect(itemWithFX.gain == 0.5 && itemWithFX.sourceOffset == 1 && itemWithFX.loopLength == 2 && itemWithFX.waveform == std::vector<double>{0.5}, "item effect editing preserves audio metadata");
    expect(itemEffects.transport().playing && itemEffects.transport().position == 0.5 && itemEffects.transport().subPlay.playing && itemEffects.transport().subPlay.position == 4, "item FX preserves both live clocks");
    expect(!itemWithFX.fxBypassed, "item FX bypass starts optional and inactive");
    for (bool bypassed : {true, false, true}) {
        itemEffects.setClipFXBypass("clip", bypassed);
        expect(itemWithFX.fxBypassed == bypassed && itemWithFX.fxJSON == itemFXJSON, "global bypass preserves all individual effect settings and enable flags");
        expect(itemWithFX.gain == 0.5 && itemWithFX.sourceOffset == 1 && itemWithFX.loopLength == 2 && itemWithFX.waveform == std::vector<double>{0.5}, "global bypass preserves audio metadata");
        expect(itemEffects.transport().playing && itemEffects.transport().position == 0.5 && itemEffects.transport().subPlay.playing && itemEffects.transport().subPlay.position == 4, "global bypass preserves both playback heads");
    }
    bool missingItemBypass = false; try { itemEffects.setClipFXBypass("missing", false); } catch (...) { missingItemBypass = true; }
    expect(missingItemBypass && itemWithFX.fxBypassed == true && itemWithFX.fxJSON == itemFXJSON, "unknown global bypass target is atomic");
    Engine specialBypass; specialBypass.loadProject(timecodeSpan.project());
    bool specialItemBypass = false; try { specialBypass.setClipFXBypass(timecodeClipID, true); } catch (...) { specialItemBypass = true; }
    expect(specialItemBypass && !specialBypass.project().songs[0].tracks[0].clips[0].fxBypassed, "special item cannot receive global FX bypass");
    for (bool bypassed : {false, true}) {
        auto invalidSpecialBypass = timecodeSpan.project(); invalidSpecialBypass.songs[0].tracks[0].clips[0].fxBypassed = bypassed;
        bool invalidBypassLoad = false; try { validate(invalidSpecialBypass); } catch (...) { invalidBypassLoad = true; }
        expect(invalidBypassLoad, "special clip bypass flags are rejected on load, including explicit false");
    }
    for (const auto* badFX : {R"({"inserted":["Instruments"]})", R"({"inserted":["Unknown"]})", R"({"inserted":["Native:missing"]})", R"({"inserted":["Native:"],"instances":[]})", R"({"inserted":["EQ","EQ"]})", R"({"inserted":[],"instrumentID":"Piano"})", R"({"inserted":[],"instrumentBypassed":true})", "[]", "{"}) {
        bool rejected = false; try { itemEffects.setClipFX("clip", badFX); } catch (...) { rejected = true; }
        expect(rejected && itemEffects.project().songs[0].tracks[0].clips[0].fxJSON == itemFXJSON, "invalid item FX is atomic");
    }
    bool missingItemFX = false; try { itemEffects.setClipFX("missing", itemFXJSON); } catch (...) { missingItemFX = true; }
    expect(missingItemFX && itemEffects.project().songs[0].tracks[0].clips[0].fxJSON == itemFXJSON, "unknown item FX target is atomic");
    validate(itemEffects.project());
    auto externalItemProject = itemEffects.project();
    externalItemProject.songs[0].tracks[0].clips[0].fxJSON = R"({"inserted":["Limiter","External:take-gain"],"externalPlugins":[{"id":"take-gain","classID":"01234567890123456789012345678901","name":"Instruments","path":"/tmp/GainFixture.vst3"}]})";
    validate(externalItemProject);
    auto repeatedNativeProject = itemEffects.project();
    repeatedNativeProject.songs[0].tracks[0].clips[0].fxJSON = R"({"inserted":["EQ","Native:second-eq"],"instances":[{"id":"second-eq","effect":"EQ","settings":{"eqEnabled":true}}]})";
    validate(repeatedNativeProject);
    expect(repeatedNativeProject.songs[0].tracks[0].clips[0].fxJSON->find("Native:second-eq") != std::string::npos,
           "additional native item processors remain valid when duplicating a complete track");
    expect(externalItemProject.songs[0].tracks[0].clips[0].fxJSON->find("External:take-gain") != std::string::npos, "take VST3 FX and Limiter remain valid item processors");
    auto invalidItemFX = itemEffects.project(); invalidItemFX.songs[0].tracks[0].clips[0].fxJSON = R"({"inserted":["Instruments"]})";
    bool invalidItemFXLoad = false; try { validate(invalidItemFX); } catch (...) { invalidItemFXLoad = true; }
    expect(invalidItemFXLoad, "project load rejects item instruments");
    Project batchProject = editable;
    batchProject.songs[0].tracks[0].clips[0].name = "Song.One.MP3";
    batchProject.songs[0].tracks[0].clips.push_back({"later-clip", {}, "Second.wav", 6, 3});
    Engine batch; batch.loadProject(batchProject);
    batch.regionsFromClips({{"clip", "first-region"}, {"later-clip", "second-region"}});
    expect(batch.project().songs[0].parts.size() == 2 && batch.project().songs[0].parts[0].name == "Song.One" && batch.project().songs[0].parts[1].name == "Second", "batch region creation strips only audio extensions and preserves horizontal items");
    bool invalidBatch = false;
    try { batch.regionsFromClips({{"clip", "duplicate"}, {"missing", "invalid"}}); } catch (...) { invalidBatch = true; }
    expect(invalidBatch && batch.project().songs[0].parts.size() == 2, "invalid region batch is atomic");
    Engine editor; editor.loadProject(editable);
    editor.regionFromClip("clip", "region");
    expect(editor.project().songs[0].parts[0].startTime == 2 && editor.project().songs[0].parts[0].endTime == 5, "region matches selected clip boundaries");
    expect(editor.project().songs[0].parts[0].color.has_value(), "new region stores its generated color");
    editor.editRegion("region", "Edited region", 0x12ABEF);
    expect(editor.project().songs[0].parts[0].name == "Edited region" && editor.project().songs[0].parts[0].color == 0x12ABEF, "region name and RGB color are editable");
    editor.regionFromClip("clip", "region-again");
    expect(editor.project().songs[0].parts.size() == 1, "reselecting does not duplicate a region");
    editor.resizeRegion("region",2,4);
    editor.regionFromClip("clip","same-start-different-end");
    expect(editor.currentSong()->parts.size()==1 && editor.currentSong()->parts[0].endTime==4,"same region start is blocked even when the end differs");
    editor.resizeRegion("region",2,5);

    editor.execute({CommandKind::play}); editor.advance(1);
    editor.setMarker("manual-delete", "Manual", 2, 0x00ff88);
    bool duplicateMarker=false;
    try { editor.setMarker("manual-duplicate","Duplicate",2,0x00ff88); } catch(...) { duplicateMarker=true; }
    expect(duplicateMarker && editor.currentSong()->markers->size()==1,"duplicate marker creation is rejected atomically");

    const auto* unchangedTracks = editor.project().songs[0].tracks.data();
    editor.deleteManualMarker("manual-delete");
    expect(editor.project().songs[0].markers->empty() && editor.transport().playing && editor.transport().position == 1, "manual marker deletion preserves running transport");
    expect(editor.project().songs[0].tracks.data() == unchangedTracks, "manual marker deletion never copies or rebuilds tracks and waveforms");
    bool missingMarkerRejected = false;
    try { editor.deleteManualMarker("manual-delete"); } catch (...) { missingMarkerRejected = true; }
    expect(missingMarkerRejected, "unknown marker cannot be deleted");

    editor.moveClip("clip", 600);
    expect(editor.project().songs[0].duration == 603 && editor.project().songs[0].tracks[0].clips[0].startTime == 600, "clip may move past old song end");
    expect(editor.transport().playing && editor.transport().position == 1, "clip editing preserves transport");
    bool invalidMove = false; try { editor.moveClip("clip", -1); } catch (...) { invalidMove = true; }
    expect(invalidMove && editor.project().songs[0].tracks[0].clips[0].startTime == 600, "invalid move is atomic");
    Project stacked = editable;
    stacked.songs[0].tracks[0].clips.push_back({"clip2", {}, "Second", 2, 3});
    stacked.songs[0].tracks[0].clips.push_back({"clip3", {}, "Third", 2, 3});
    stacked.songs[0].tracks[0].clips.push_back({"clip4", {}, "Fourth", 5, 3});
    validate(stacked);
    Engine editingState; editingState.loadProject(stacked);
    editingState.execute({CommandKind::play}); editingState.advance(1);
    auto editedProject = stacked; editedProject.songs[0].tracks[0].clips.clear();
    editingState.applyProjectEdit(editedProject);
    expect(editingState.transport().playing && editingState.transport().position == 1, "deleting items preserves playback clock");
    editingState.applyProjectEdit(stacked);
    expect(editingState.project().songs[0].tracks[0].clips.size() == 4 && editingState.transport().position == 1, "undo restores items without relocating the transport");
    editedProject.id = "wrong-project";
    bool wrongEdit = false; try { editingState.applyProjectEdit(editedProject); } catch (...) { wrongEdit = true; }
    expect(wrongEdit && editingState.project().songs[0].tracks[0].clips.size() == 4, "invalid undo is atomic");
    Engine stacking; stacking.loadProject(stacked);
    bool fourthRejected = false; try { stacking.moveClip("clip4", 3); } catch (...) { fourthRejected = true; }
    expect(!fourthRejected && stacking.project().songs[0].tracks[0].clips[3].startTime == 3, "fourth simultaneous item is supported");
    Project transfer = stacked;
    transfer.songs[0].tracks.push_back({"destination", "Destination", {"keys"}});
    Engine crossing; crossing.loadProject(transfer);
    crossing.moveClip("clip4", 2, "destination");
    expect(crossing.project().songs[0].tracks[0].clips.size() == 3 && crossing.project().songs[0].tracks[1].clips[0].id == "clip4", "vertical move transfers item without duplicating");
    bool fullTrack = false;
    try { crossing.moveClip("clip4", 2, "track"); } catch (...) { fullTrack = true; }
    expect(!fullTrack && crossing.project().songs[0].tracks[1].clips.empty(), "vertical move permits additional overlapping items");
    crossing.moveClip("clip4", 5, "track");
    expect(crossing.project().songs[0].tracks[1].clips.empty(), "item can move back at a free time");
    Engine importing; importing.loadProject(stacked);
    importing.execute({CommandKind::play}); importing.advance(0.5);
    Track addition{"track", "Must not replace track settings", {"other"}};
    addition.volume = 0.1;
    addition.clips.push_back({"imported", {}, "Imported", 20, 4});
    Track newTrack{"new-track", "New", {"keys"}};
    newTrack.clips.push_back({"new-clip", {}, "New clip", 20, 5});
    importing.insertAudioTracks("one", {addition, newTrack});
    expect(importing.project().songs[0].tracks[0].name == stacked.songs[0].tracks[0].name && importing.project().songs[0].tracks[0].volume == stacked.songs[0].tracks[0].volume, "audio drop preserves destination track settings");
    expect(importing.project().songs[0].duration == 25 && importing.project().songs[0].tracks.size() == 2, "audio drop extends timeline and inserts new tracks");
    expect(importing.transport().playing && importing.transport().position == 0.5, "audio drop preserves running transport");
    addition.clips[0].id = "invalid-overlap"; addition.clips[0].startTime = -2;
    newTrack.id = "should-not-be-inserted"; newTrack.clips[0].id = "rollback-clip";
    bool importRejected = false;
    try { importing.insertAudioTracks("one", {newTrack, addition}); } catch (...) { importRejected = true; }
    expect(importRejected && importing.project().songs[0].tracks.size() == 2 && importing.project().songs[0].tracks[0].clips.size() == 5, "invalid batch rolls back all dropped items and tracks");
    Engine group; group.loadProject(editable); group.regionFromClip("clip", "group-region");
    group.moveRegion("group-region", 40);
    expect(group.project().songs[0].parts[0].startTime == 40 && group.project().songs[0].parts[0].endTime == 43, "region move preserves duration");
    expect(group.project().songs[0].tracks[0].clips[0].startTime == 40 && group.project().songs[0].duration == 43, "contained items move with region beyond previous end");
    group.moveRegion("group-region", 0);
    expect(group.project().songs[0].tracks[0].clips[0].startTime == 0, "region and item can return to timeline start");
    bool invalidRegionMove = false; try { group.moveRegion("group-region", -1); } catch (...) { invalidRegionMove = true; }
    expect(invalidRegionMove && group.project().songs[0].parts[0].startTime == 0, "invalid region move changes nothing");
    // Moving a region moves every contained media type and its tempo/cue flags.
    Project cargo; cargo.id="cargo-project"; cargo.name="Region contents";
    Song cargoSong; cargoSong.id="cargo-song"; cargoSong.name="Song"; cargoSong.duration=100;
    cargoSong.parts={{"cargo-root","Root",10,20},{"cargo-child","Child",12,18},{"cargo-next","Next",20,30}};
    cargoSong.parts[1].parentRegionID="cargo-root";
    for (const std::string role : {"other","video","teleprompt","teleprompt2","chords","timecode"}) {
        Track track; track.id="cargo-track-"+role; track.role={role};
        track.name=role=="other" ? "Audio" : fixedTrackName(track.role);
        AudioClip clip; clip.id="cargo-item-"+role; clip.name="Inside"; clip.startTime=12; clip.duration=4;
        if (isTeleprompterRole(track.role) || role=="chords") clip.text="Text";
        if (role=="video") { clip.audioFile=AudioFile{"Videos/source.mov"}; clip.sourceOffset=1; }
        if (role=="other") { clip.audioFile=AudioFile{"Stems/source.wav"}; clip.sourceOffset=2; clip.gain=0.5; }
        if (role=="timecode") { track.importedTimecodeItems=true; clip.timecode=TimecodeSettings{}; clip.timecode->offset=3600; }
        track.clips={clip}; cargoSong.tracks.push_back(track);
    }
    TimelineMarker cargoTempo{"cargo-tempo","Tempo",13,0}; cargoTempo.tempoBPM=140; cargoTempo.tempoTimebase="relative";
    cargoSong.markers=std::vector<TimelineMarker>{{"cargo-start","Start",10,0},cargoTempo,{"cargo-cue","Cue",16,0},{"cargo-owned","Child",12,0,"cargo-root"},{"cargo-edge","Next",20,0},{"cargo-outside","Outside",5,0}};
    cargo.songs={cargoSong}; Engine cargoEngine; cargoEngine.loadProject(cargo);
    cargoEngine.moveRegion("cargo-root",40);
    const auto& movedCargo=cargoEngine.project().songs[0];
    expect(movedCargo.parts[0].startTime==40 && movedCargo.parts[1].startTime==42 && movedCargo.parts[2].startTime==20,"root and child move once while neighboring region stays");
    const std::vector<double> cargoPositions{40,43,46,42,20,5};
    for(size_t index=0;index<cargoPositions.size();++index) expect(movedCargo.markers->at(index).position==cargoPositions[index],"tempo and ordinary markers follow region, end boundary stays with next region");
    expect(movedCargo.markers->at(1).tempoBPM==140 && movedCargo.markers->at(1).tempoTimebase=="relative","moving tempo flag preserves BPM/timebase and does not stretch items");
    for(const auto& track:movedCargo.tracks) {
        expect(track.clips[0].startTime==42 && track.clips[0].duration==4,"all contained track kinds move with the same displacement");
        if(track.role.id=="timecode") expect(track.clips[0].timecode->offset==3600,"regenerated imported timecode retains its clock configuration");
        if(track.role.id=="other") expect(track.clips[0].sourceOffset==2 && track.clips[0].gain==0.5,"audio source trim and gain remain unchanged");
    }
    cargoEngine.moveRegion("cargo-root",10);
    for(const auto& track:cargoEngine.project().songs[0].tracks) expect(track.clips[0].startTime==12,"return movement restores relative media positions");
    cargo.songs[0].markers->push_back({"cargo-obstacle","Obstacle",43,0});
    cargoEngine.loadProject(cargo); cargoEngine.moveRegion("cargo-root",40);
    const auto& repelled=cargoEngine.project().songs[0];
    expect(std::abs(repelled.parts[0].startTime-40.01)<1e-8,"marker collision repels the whole region to nearest free side");
    expect(std::abs(repelled.markers->at(1).position-43.01)<1e-8 && repelled.markers->back().position==43,"tempo marker is separated from stationary normal marker");
    for(const auto& track:repelled.tracks) expect(std::abs(track.clips[0].startTime-42.01)<1e-8,"repulsion preserves offsets of every media item");
    cargoEngine.loadProject(cargo); cargoEngine.moveRegion("cargo-root",39.999);
    expect(std::abs(cargoEngine.project().songs[0].parts[0].startTime-39.99)<1e-8,"repulsion can choose the left side without moving stationary marker");
    // Existing ownership breaks overlap ties; loose material in the source
    // area follows the next drag under the maximum-overlap movement rule.
    Project attachment; attachment.id="attachment-project"; attachment.name="Attachments";
    Song attachmentSong; attachmentSong.id="attachment-song"; attachmentSong.name="Show"; attachmentSong.duration=100;
    attachmentSong.parts={{"attachment-a","A",10,20},{"attachment-b","B",40,60}};
    Track attachmentTrack{"attachment-track","Audio",{"other"}};
    attachmentTrack.clips={{"attachment-own",{},"Own",12,2},{"attachment-other",{},"Other",45,2},{"attachment-free",{},"Free",75,2}};
    attachmentSong.tracks={attachmentTrack};
    attachmentSong.markers=std::vector<TimelineMarker>{{"attachment-cue","Own cue",14,0},{"attachment-foreign","Foreign",47,0},{"attachment-loose","Loose",78,0}};
    attachment.songs={attachmentSong}; Engine attachments; attachments.loadProject(attachment);
    attachments.moveRegion("attachment-a",40);
    Project persistedAttachments = attachments.project();
    attachments.loadProject(persistedAttachments); // Ownership, including nil for loose material, survives reload.
    attachments.moveRegion("attachment-a",10);
    const auto& restoredAttachments=attachments.project().songs[0];
    expect(restoredAttachments.tracks[0].clips[0].startTime==12 && restoredAttachments.tracks[0].clips[1].startTime==45,"leaving another region never steals its audio");
    expect(restoredAttachments.markers->at(0).position==14 && restoredAttachments.markers->at(1).position==47,"leaving another region never steals its markers");
    attachments.moveRegion("attachment-a",70); attachments.moveRegion("attachment-a",10);
    expect(attachments.project().songs[0].tracks[0].clips[2].startTime==15 && attachments.project().songs[0].markers->at(2).position==18,"loose items and markers inside the region follow its next drag");
    expect(attachments.project().songs[0].tracks[0].clips[2].regionOwnerID=="attachment-a" && attachments.project().songs[0].markers->at(2).regionOwnerID=="attachment-a","moving covered loose material records its owning region");
    attachments.moveClip("attachment-free",15,""); // An explicit item placement attaches it.
    attachments.setMarker("attachment-loose","Placed cue",18,0);
    attachments.moveRegion("attachment-a",70);
    expect(attachments.project().songs[0].tracks[0].clips.back().startTime==75,"an explicitly placed item travels with its assigned region");
    expect(attachments.project().songs[0].markers->back().position==78,"an explicitly placed marker travels with its assigned region");
    attachments.moveClip("attachment-free",95,"");
    attachments.moveRegion("attachment-a",10);
    expect(attachments.project().songs[0].tracks[0].clips.back().startTime==95,"explicitly moving an item outside detaches it");
    attachments.execute({CommandKind::toggleMultiLoopBypass});
    attachments.loadProject(attachments.project());
    expect(attachments.transport().multiLoopsBypassed,"global bypass survives a native project reload");
    attachments.execute({CommandKind::toggleMultiLoopBypass});
    attachments.loadProject(attachments.project());
    expect(!attachments.transport().multiLoopsBypassed,"global bypass also preserves its disabled state");
    Engine sizing; sizing.loadProject(editable); sizing.regionFromClip("clip", "resize");
    sizing.resizeRegion("resize", 1, 50);
    expect(sizing.project().songs[0].parts[0].startTime == 1 && sizing.project().songs[0].parts[0].endTime == 50, "both region boundaries resize");
    expect(sizing.project().songs[0].tracks[0].clips[0].startTime == 2 && sizing.project().songs[0].tracks[0].clips[0].duration == 3, "region resize leaves audio items untouched");
    sizing.resizeRegion("resize", 2, 4);
    bool badResize = false; try { sizing.resizeRegion("resize", 4, 4); } catch (...) { badResize = true; }
    expect(badResize && sizing.project().songs[0].parts[0].startTime == 2, "invalid resize is atomic");
    Project nested = editable;
    nested.songs[0].parts = {{"outer", "Outer", 0, 8}, {"inner", "Inner", 2, 4}};
    validate(nested);
    Engine nesting; nesting.loadProject(nested);
    nesting.resizeRegion("inner", 3, 7);
    nested.songs[0].parts.push_back({"third", "Third", 3, 5});
    bool thirdRegion = false; try { validate(nested); } catch (...) { thirdRegion = true; }
    expect(thirdRegion, "only two simultaneous region lanes allowed");
    Project regionShow = editable;
    regionShow.songs[0].parts = {{"r1", "First", 2, 5}, {"r2", "Second", 7, 9}};
    RegionSetlist regionLists;
    regionLists.playlists = {{"playlist", "My playlist", "one", {"r1", "r2"}}};
    regionLists.selectedId = "playlist"; regionLists.autoAdvance = true;
    regionLists.blocks = std::vector<SetlistBlock>{{"block1", "one", "playlist", "Bloco 01", 0x45c68b, "r2"}};
    regionShow.regionSetlist = regionLists;
    expect(!regionLists.prepareWithoutPlayback.value_or(false), "prepare without playback is off by default");
    for (bool automaticQueue : {false, true}) {
        auto clickProject = regionShow; clickProject.regionSetlist->autoAdvance = automaticQueue;
        Engine clicks; clicks.loadProject(clickProject);
        clicks.execute({CommandKind::selectRegion, "r1"}); clicks.execute({CommandKind::play});
        if (!automaticQueue) clicks.execute({CommandKind::queueRegion, "r2"});
        clicks.execute({CommandKind::loopStart, "", 2}); clicks.execute({CommandKind::loopEnd, "", 5}); clicks.execute({CommandKind::toggleLoop});
        clicks.advance(0.25);
        const auto before = clicks.transport();
        clicks.execute({CommandKind::queueRegion, "r1"});
        expect(clicks.transport().queuedRegionId == "r2" && clicks.transport().queueStartedAt == before.queueStartedAt &&
               clicks.transport().position == before.position && clicks.transport().subPlay.position == before.subPlay.position,
               "clicking the playing region preserves the manual/automatic queue, countdown and both cursors");
        expect(clicks.project().regionSetlist->autoAdvance == automaticQueue, "playing region click preserves Auto");
        clicks.execute({CommandKind::queueRegion, "r2"});
        expect(!clicks.transport().queuedRegionId && !clicks.project().regionSetlist->autoAdvance,
               "clicking the queued region removes it and disables Auto");
        expect(clicks.transport().playing && clicks.transport().position == before.position && clicks.transport().regionId == "r1" &&
               clicks.transport().loop.enabled && clicks.transport().loop.start == 2 && clicks.transport().loop.end == 5,
               "queue cancellation preserves playback and Repeat, unlike Escape");
        clicks.advance(0.25);
        expect(!clicks.transport().queuedRegionId, "a cancelled automatic queue stays cancelled on the next transport tick");
        clicks.execute({CommandKind::queueRegion, "r2"});
        expect(clicks.transport().queuedRegionId == "r2" && !clicks.project().regionSetlist->autoAdvance,
               "the cancelled song can be queued again manually without enabling Auto");
    }
    for (bool automaticQueue : {false, true}) {
        auto crossProject = regionShow; crossProject.regionSetlist->autoAdvance = automaticQueue;
        crossProject.regionSetlist->automaticSubplay = true; crossProject.regionSetlist->automaticSubplaySeconds = 1;
        Engine cross; cross.loadProject(crossProject); cross.execute({CommandKind::selectRegion, "r1"}); cross.execute({CommandKind::play});
        if (!automaticQueue) cross.execute({CommandKind::queueRegion, "r2"});
        cross.advance(1.5); expect(!cross.transport().subPlay.playing, "automatic subplay waits for its lead time");
        cross.advance(0.75); expect(cross.transport().subPlay.playing && cross.transport().subPlay.position == 7.25, "automatic subplay accounts only for elapsed after the trigger");
        cross.advance(0.75); expect(cross.transport().regionId == "r2" && cross.transport().position == 8 && cross.transport().subPlayPromotion == 1, "manual and automatic queues promote without restarting audio");
    }
    auto ignoredCrossProject = ignoreProject; ignoredCrossProject.regionSetlist = RegionSetlist{};
    ignoredCrossProject.regionSetlist->automaticSubplay = true; ignoredCrossProject.regionSetlist->automaticSubplaySeconds = 2;
    Engine ignoredCross; ignoredCross.loadProject(ignoredCrossProject);
    ignoredCross.execute({CommandKind::selectRegion, "ignore-first"}); ignoredCross.execute({CommandKind::play});
    ignoredCross.execute({CommandKind::queueRegion, "ignore-queue"}); ignoredCross.execute({CommandKind::ignoreNext});
    ignoredCross.advance(22); expect(!ignoredCross.transport().subPlay.playing, "Ignore Next lead time uses the real current audio end");
    ignoredCross.advance(2); expect(ignoredCross.transport().subPlay.playing && ignoredCross.transport().subPlay.position == 81, "Ignore Next starts queue before its shortened boundary");
    ignoredCross.advance(1); expect(ignoredCross.transport().position == 82 && ignoredCross.transport().subPlayPromotion == 1, "Ignore Next preserves the automatic subplay handoff");
    for(bool bars:{false,true}) {
        auto nextIgnoreProject=ignoredCrossProject;nextIgnoreProject.regionSetlist->automaticSubplayNext=true;
        nextIgnoreProject.regionSetlist->automaticSubplaySeconds=5;
        for(auto& part:nextIgnoreProject.songs[0].parts)if(part.id=="ignore-queue") {
            if(bars)part.subplayInitBars=1;else part.subplayInitSeconds=2;
        }
        TimelineMarker initTempo{"init-tempo","Init",80,0};initTempo.tempoBPM=60;initTempo.tempoBeats=2;initTempo.tempoUnit=4;
        if(!nextIgnoreProject.songs[0].markers)nextIgnoreProject.songs[0].markers=std::vector<TimelineMarker>{};
        nextIgnoreProject.songs[0].markers->push_back(initTempo);
        Engine e;e.loadProject(nextIgnoreProject);e.execute({CommandKind::selectRegion,"ignore-first"});e.execute({CommandKind::play});
        e.execute({CommandKind::queueRegion,"ignore-queue"});e.execute({CommandKind::ignoreNext});
        e.advance(22);expect(!e.transport().subPlay.playing,"Next waits for the Ignore Next audio boundary");
        e.advance(2);expect(e.transport().subPlay.playing && e.transport().subPlay.position==81,"Next uses the queued song's configured lead");
        e.advance(1);expect(e.transport().position==82 && e.transport().subPlayPromotion==1,"Next finishes its configured intro exactly at Ignore Next handoff");
    }
    auto readyProject = regionShow; readyProject.regionSetlist->prepareWithoutPlayback = true; readyProject.regionSetlist->automaticSubplay = true;
    Engine ready; ready.loadProject(readyProject);
    ready.execute({CommandKind::selectRegion, "r1"}); ready.execute({CommandKind::play});
    ready.advance(3.5);
    expect(!ready.transport().playing && !ready.transport().paused && ready.transport().position == 7 && ready.transport().editPosition == 7 && ready.transport().regionId == "r2" && !ready.transport().queuedRegionId, "prepare mode selects queued start without playing or overshoot");
    ready.execute({CommandKind::play});
    expect(ready.transport().playing && ready.transport().position == 7, "prepared queue is ready for the next Play");
    ready.execute({CommandKind::stop}); ready.execute({CommandKind::selectRegion, "r1"}); ready.execute({CommandKind::play});
    ready.advance(0.5); ready.execute({CommandKind::subPlay}); ready.advance(0.1); ready.execute({CommandKind::stop});
    expect(ready.transport().playing && ready.transport().regionId == "r2" && ready.transport().subPlayPromotion == 1, "prepare mode preserves active Sub Play promotion on Stop");
    Engine earlyStop; earlyStop.loadProject(regionShow);
    earlyStop.execute({CommandKind::selectRegion, "r1"}); earlyStop.execute({CommandKind::play}); earlyStop.advance(0.5); earlyStop.execute({CommandKind::stop});
    expect(!earlyStop.transport().playing && earlyStop.transport().position == 7 && earlyStop.transport().editPosition == 7 && earlyStop.transport().regionId == "r2" && !earlyStop.transport().queuedRegionId, "Stop prepares queued song even with prepare mode off");
    auto manualReady = readyProject; manualReady.regionSetlist->autoAdvance = false;
    Engine manualPrepare; manualPrepare.loadProject(manualReady);
    manualPrepare.execute({CommandKind::selectRegion, "r1"}); manualPrepare.execute({CommandKind::play}); manualPrepare.execute({CommandKind::queueRegion, "r2"}); manualPrepare.advance(3);
    expect(!manualPrepare.transport().playing && manualPrepare.transport().regionId == "r2", "prepare mode also supports manually queued songs");
    Engine regionPlayback; regionPlayback.loadProject(regionShow);
    regionPlayback.execute({CommandKind::selectRegion, "r1"});
    regionPlayback.execute({CommandKind::play});
    expect(regionPlayback.transport().queuedRegionId == "r2", "Auto queues next playlist region immediately");
    regionPlayback.advance(3);
    expect(regionPlayback.transport().playing && regionPlayback.transport().position == 7 && regionPlayback.transport().regionId == "r2", "exact region boundary jumps directly with play uninterrupted");
    expect(!regionPlayback.transport().queuedRegionId, "consumed queue clears at final playlist region");
    regionPlayback.advance(2);
    expect(!regionPlayback.transport().playing && regionPlayback.transport().position == 9, "Auto stops at end of final region");
    regionPlayback.execute({CommandKind::stop});
    regionPlayback.execute({CommandKind::selectRegion, "r1"}); regionPlayback.execute({CommandKind::play});
    regionPlayback.advance(0.25);
    const auto queuedBeforeBlockEdit = regionPlayback.transport().queuedRegionId;
    const double queueStartBeforeBlockEdit = regionPlayback.transport().queueStartedAt;
    regionLists.blocks->front().name = "Renamed block";
    regionPlayback.configureRegionSetlist(regionLists);
    expect(regionPlayback.transport().queuedRegionId == queuedBeforeBlockEdit && regionPlayback.transport().queueStartedAt == queueStartBeforeBlockEdit, "editing blocks preserves the running queue and countdown origin");
    regionPlayback.advance(3.0);
    expect(regionPlayback.transport().playing && std::abs(regionPlayback.transport().position - 7.25) < 1e-9, "boundary crossing preserves fractional elapsed time without a gap");
    regionPlayback.execute({CommandKind::stop});
    expect(regionPlayback.transport().position == 7 && regionPlayback.transport().regionId == "r2", "Stop after Auto transition returns to current region start");
    regionLists.autoAdvance = false; regionPlayback.configureRegionSetlist(regionLists);
    regionPlayback.execute({CommandKind::selectRegion, "r1"}); regionPlayback.execute({CommandKind::play});
    regionPlayback.execute({CommandKind::queueRegion, "r2"}); regionPlayback.advance(3);
    expect(regionPlayback.transport().playing && regionPlayback.transport().position == 7, "manual queue also jumps with Auto off");
    regionPlayback.advance(0.4); regionPlayback.execute({CommandKind::stop});
    expect(regionPlayback.transport().position == 7, "Stop after manual queue returns to current region start");
    regionPlayback.execute({CommandKind::play});
    regionLists.autoAdvance = true; regionLists.playlists[0].regionIds = {"r2", "r1"};
    regionPlayback.configureRegionSetlist(regionLists);
    expect(regionPlayback.transport().queuedRegionId == "r1", "Auto follows playlist order instead of grid position");
    regionLists.autoAdvance = false; regionPlayback.configureRegionSetlist(regionLists);
    expect(!regionPlayback.transport().queuedRegionId, "turning Auto off clears its generated queue");
    auto invalidList = regionLists; invalidList.playlists[0].name = "  ";
    bool noName = false; try { regionPlayback.configureRegionSetlist(invalidList); } catch (...) { noName = true; }
    expect(noName && regionPlayback.project().regionSetlist->playlists[0].name == "My playlist", "empty playlist names rejected atomically");
    auto invalidBlock = regionLists;
    invalidBlock.blocks->front().beforeRegionId = "missing";
    bool badBlock = false; try { regionPlayback.configureRegionSetlist(invalidBlock); } catch (...) { badBlock = true; }
    expect(badBlock && regionPlayback.project().regionSetlist->blocks->front().beforeRegionId == "r2", "invalid block anchors rejected atomically");
    Engine gated; gated.loadProject(p);
    gated.execute({CommandKind::subSeek,"",2}); gated.execute({CommandKind::subPlay}); gated.advance(1);
    expect(!gated.transport().subPlay.playing && gated.transport().subPlay.position == 2, "sub play cannot start without main play");
    gated.execute({CommandKind::play}); gated.execute({CommandKind::subPlay}); gated.advance(1);
    expect(gated.transport().subPlay.playing, "sub play enabled while main plays");
    gated.execute({CommandKind::stop});
    expect(gated.transport().playing && !gated.transport().subPlay.playing && gated.transport().position == 3 && gated.transport().editPosition == 3 && gated.transport().subPlayPromotion == 1, "main stop promotes the current subplay position without stopping");
    gated.execute({CommandKind::stop});
    expect(!gated.transport().playing && gated.transport().position == 2, "next stop returns to promoted playback start");
    gated.execute({CommandKind::select,"three"}); gated.execute({CommandKind::seek,"",29});
    gated.execute({CommandKind::play}); gated.execute({CommandKind::subPlay}); gated.advance(2);
    expect(gated.transport().playing && !gated.transport().subPlay.playing && gated.transport().position == 2 && gated.transport().subPlayPromotion == 2, "natural main ending promotes Subplay just like stopping the outgoing head manually");
    Engine returning; returning.loadProject(p);
    returning.execute({CommandKind::seek,"",3}); returning.execute({CommandKind::play}); returning.advance(2);
    returning.execute({CommandKind::play}); returning.execute({CommandKind::stop});
    expect(returning.transport().position==3 && !returning.transport().playing,"stop returns to original play point; repeated play does not replace it");
    returning.execute({CommandKind::seek,"",4}); returning.execute({CommandKind::stop});
    expect(returning.transport().position==4,"stop while idle preserves new cue");
    returning.execute({CommandKind::play}); returning.execute({CommandKind::subSeek,"",6}); returning.execute({CommandKind::subPlay}); returning.advance(1);
    returning.execute({CommandKind::stopAll});
    expect(returning.transport().position==4 && returning.transport().subPlay.position==6 && !returning.transport().subPlay.playing,"stop all restores independent start points");
    Engine e; e.loadProject(p); e.execute({CommandKind::play}); e.advance(2); expect(e.transport().playing && e.transport().position==2,"play advances");
    e.execute({CommandKind::subSeek,"",6}); e.execute({CommandKind::subPlay}); e.advance(1);
    expect(e.transport().position==3 && e.transport().subPlay.position==7 && e.transport().subPlay.playing,"independent simultaneous cursors");
    e.execute({CommandKind::subStop}); expect(e.transport().playing,"sub stop preserves main");
    e.execute({CommandKind::seek,"",2});
    e.execute({CommandKind::queue,"three"}); expect(e.nextSongId()=="three","queue overrides next"); e.advance(9); expect(e.transport().songId=="three" && e.transport().position==1 && !e.transport().queue.songId,"queued target consumed");
    e.execute({CommandKind::previous}); expect(e.transport().songId=="two","previous"); e.execute({CommandKind::next}); expect(e.transport().songId=="three","next");
    e.execute({CommandKind::loopStart,"",0}); e.execute({CommandKind::loopEnd,"",30});
    e.execute({CommandKind::toggleLoop}); e.advance(35); expect(e.transport().playing && e.transport().position==5,"loop wraps");
    e.finishCurrentSong(true); e.advance(40); expect(!e.transport().playing && e.transport().position==30,"revocation waits for boundary even with loop");
    e.execute({CommandKind::volume,"track",0.3}); expect(e.project().songs[0].tracks[0].volume==0.3,"mixer volume");
    e.execute({CommandKind::mute,"track"}); expect(e.project().songs[0].tracks[0].mute,"mute");
    TrackTaxonomy taxonomy; expect(taxonomy.classify("MÉTRÔNOMO.wav").id=="click","accents and case"); expect(taxonomy.classify("Sanfona L.wav").id=="accordion","role independent of channel suffix"); expect(taxonomy.classify("clickbait.wav").id=="other","word boundaries"); taxonomy.addAlias("violao",{"acousticGuitar"}); expect(taxonomy.classify("Violão.wav").id=="acousticGuitar","extensible taxonomy");
    for (const auto* name : {"Drum.wav", "DRUMM.mp3", "drums.wav", "Drumms.wav", "Drumm L.wav"})
        expect(taxonomy.classify(name).id=="drums","drum aliases identify the drums role");
    expect(taxonomy.classify("Drummond.wav").id=="other","drum alias preserves word boundaries");
    p.songs[0].tracks[0].audioFile=AudioFile{"../private.wav",{}}; bool rejected=false; try { validate(p); } catch(...) { rejected=true; } expect(rejected,"portable paths");
    Engine editCursor; editCursor.loadProject(editable);
    editCursor.execute({CommandKind::editSeek,"",2}); editCursor.execute({CommandKind::play}); editCursor.advance(1);
    expect(editCursor.transport().position == 3 && editCursor.transport().editPosition == 2, "playback leaves editing cursor parked");
    editCursor.execute({CommandKind::editSeek,"",7});
    expect(editCursor.transport().position == 3 && editCursor.transport().editPosition == 7 && editCursor.transport().subPlay.position == 0, "left editing seek affects neither running playback nor subplay");
    editCursor.execute({CommandKind::stop}); editCursor.execute({CommandKind::play});
    expect(editCursor.transport().position == 7, "new playback starts at editing cursor");
    Engine paused; paused.loadProject(editable);
    paused.execute({CommandKind::editSeek,"",2}); paused.execute({CommandKind::play}); paused.advance(1);
    paused.execute({CommandKind::subSeek,"",4}); paused.execute({CommandKind::subPlay}); paused.advance(1);
    const double pausedMain = paused.transport().position, pausedSub = paused.transport().subPlay.position;
    paused.execute({CommandKind::pause}); paused.advance(3);
    expect(paused.transport().paused && !paused.transport().playing && !paused.transport().subPlay.playing && paused.transport().position == pausedMain && paused.transport().subPlay.position == pausedSub, "pause freezes both cursors in place");
    paused.execute({CommandKind::play});
    expect(paused.transport().position == pausedMain && paused.transport().subPlay.position == pausedSub && paused.transport().subPlay.playing, "play resumes both paused positions");
    paused.execute({CommandKind::stop});
    expect(paused.transport().playing && paused.transport().position == pausedSub && !paused.transport().paused && !paused.transport().subPlay.playing, "stop after resume promotes the resumed subplay");
    e.execute({CommandKind::volume,"track",std::pow(10.0, 12.0 / 20.0)});
    expect(std::abs(e.project().songs[0].tracks[0].volume - 3.9810717055) < 0.000001, "track fader supports +12 dB linear gain");
    validate(e.project());
    e.execute({CommandKind::volume,"track",0});
    expect(e.project().songs[0].tracks[0].volume == 0, "track fader minus infinity is silent");
    e.execute({CommandKind::volume,"",std::pow(10.0, 12.0 / 20.0)});
    e.execute({CommandKind::mute});
    expect(e.project().masterMute && e.project().masterVolume > 3.98, "master has independent gain and mute");
    e.execute({CommandKind::mute});
    expect(!e.project().masterMute && e.project().songs[0].tracks[0].volume == 0, "master mute preserves track gain");
    validate(e.project());
    Engine itemMute; itemMute.loadProject(editable);
    const auto itemID = itemMute.project().songs[0].tracks[0].clips[0].id;
    const bool trackMuteBefore = itemMute.project().songs[0].tracks[0].mute;
    itemMute.execute({CommandKind::clipMute, itemID});
    expect(itemMute.project().songs[0].tracks[0].clips[0].muted && itemMute.project().songs[0].tracks[0].mute == trackMuteBefore, "item mute is independent of track mute");
    itemMute.execute({CommandKind::clipMute, itemID});
    expect(!itemMute.project().songs[0].tracks[0].clips[0].muted, "item mute toggles off");
    Engine itemGain; itemGain.loadProject(stacked);
    itemGain.execute({CommandKind::play}); itemGain.execute({CommandKind::subSeek, "", 2}); itemGain.execute({CommandKind::subPlay}); itemGain.advance(1);
    itemGain.execute({CommandKind::clipGain, "clip2", 0.25});
    expect(itemGain.project().songs[0].tracks[0].clips[1].gain == 0.25 && !itemGain.project().songs[0].tracks[0].clips[0].gain && !itemGain.project().songs[0].tracks[0].clips[2].gain, "item gain command changes only the requested clip");
    expect(itemGain.transport().playing && itemGain.transport().position == 1 && itemGain.transport().subPlay.playing && itemGain.transport().subPlay.position == 3, "item gain preserves both playback heads");
    for (double invalid : {-0.01, std::pow(10.0, 30.0 / 20.0) + 0.01, std::numeric_limits<double>::infinity(), std::numeric_limits<double>::quiet_NaN()}) {
        bool rejected = false; try { itemGain.execute({CommandKind::clipGain, "clip2", invalid}); } catch (...) { rejected = true; }
        expect(rejected && itemGain.project().songs[0].tracks[0].clips[1].gain == 0.25 && itemGain.transport().position == 1 && itemGain.transport().subPlay.position == 3, "invalid item gain is atomic");
    }
    bool missingGainItem = false; try { itemGain.execute({CommandKind::clipGain, "missing", 0.5}); } catch (...) { missingGainItem = true; }
    expect(missingGainItem && itemGain.project().songs[0].tracks[0].clips[1].gain == 0.25, "unknown gain target cannot mutate another clip");
    itemGain.execute({CommandKind::clipGain, "clip2", 0});
    expect(itemGain.project().songs[0].tracks[0].clips[1].gain == 0, "item gain supports silence");
    itemGain.execute({CommandKind::clipGain, "clip2", std::pow(10.0, 30.0 / 20.0)});
    expect(itemGain.project().songs[0].tracks[0].clips[1].gain == std::pow(10.0, 30.0 / 20.0), "item gain supports exactly +30 dB");
    for (const auto* specialRole : {"video", "teleprompt", "timecode", "chords"}) {
        auto specialGainProject = editable;
        specialGainProject.songs[0].parts = {{"special-region", "Special", 0, 9}};
        specialGainProject.songs[0].tracks[0].role.id = specialRole;
        specialGainProject.songs[0].tracks[0].name = fixedTrackName({specialRole});
        if (std::string(specialRole) == "teleprompt" || std::string(specialRole) == "chords") {
            specialGainProject.songs[0].tracks[0].clips[0].waveform.clear();
            specialGainProject.songs[0].tracks[0].clips[0].text = "";
        }
        Engine specialGain; specialGain.loadProject(specialGainProject);
        const auto specialClipID = specialGain.project().songs[0].tracks[0].clips[0].id;
        const auto specialGainBefore = specialGain.project().songs[0].tracks[0].clips[0].gain;
        bool rejected = false; try { specialGain.execute({CommandKind::clipGain, specialClipID, 0.25}); } catch (...) { rejected = true; }
        expect(rejected && specialGain.project().songs[0].tracks[0].clips[0].gain == specialGainBefore, "special clips reject gain editing atomically");
    }
    const auto trackID = itemMute.project().songs[0].tracks[0].id;
    itemMute.editTrack(trackID, "Edited track", 0x20cc80);
    expect(itemMute.project().songs[0].tracks[0].name == "Edited track" && itemMute.project().songs[0].tracks[0].color == 0x20cc80 && itemMute.project().songs[0].tracks[0].clips[0].id == itemID, "track name and color edit preserves items");
    Project handoff = regionShow;
    handoff.songs[0].duration = 30;
    handoff.songs[0].parts = {{"r1", "First", 2, 5}, {"r2", "Second", 10, 20}, {"r3", "Third", 22, 28}};
    handoff.regionSetlist->playlists[0].regionIds = {"r1", "r2", "r3"};
    Engine overlap; overlap.loadProject(handoff);
    overlap.execute({CommandKind::selectRegion, "r1"}); overlap.execute({CommandKind::play});
    overlap.advance(1);
    const auto editBefore = overlap.transport().editPosition;
    overlap.execute({CommandKind::subPlay}); overlap.advance(1);
    expect(overlap.transport().position == 4 && overlap.transport().editPosition == editBefore && overlap.transport().subPlay.position == 11, "queued subplay does not move the main or editing cursor early");
    overlap.advance(1.25);
    expect(overlap.transport().position == 12.25 && overlap.transport().editPosition == 10 && overlap.transport().regionId == "r2", "handoff preserves fractional audio position while cuing the incoming song start");
    expect(!overlap.transport().subPlay.playing && overlap.transport().subPlayPromotion == 1 && overlap.transport().queuedRegionId == "r3", "promoted playback clears subplay and advances the queue once");
    overlap.execute({CommandKind::stop});
    expect(overlap.transport().position == 22, "Stop without active Sub Play prepares the next queued region after promotion");
    Engine manualHandoff; manualHandoff.loadProject(handoff);
    manualHandoff.execute({CommandKind::selectRegion, "r1"}); manualHandoff.execute({CommandKind::play});
    manualHandoff.execute({CommandKind::subPlay}); manualHandoff.advance(0.75);
    manualHandoff.execute({CommandKind::stop});
    expect(manualHandoff.transport().playing && !manualHandoff.transport().subPlay.playing && manualHandoff.transport().position == 10.75 && manualHandoff.transport().subPlayPromotion == 1, "manual Stop promotes subplay before the current region ends");
    expect(manualHandoff.transport().regionId == "r2" && manualHandoff.transport().queuedRegionId == "r3", "manual promotion updates region and Auto queue");
    manualHandoff.advance(0.25);
    expect(manualHandoff.transport().position == 11 && manualHandoff.transport().subPlayPromotion == 1, "promoted playback continues exactly once");
    manualHandoff.execute({CommandKind::stop});
    expect(!manualHandoff.transport().playing && manualHandoff.transport().position == 22, "second Stop prepares the current queue after Sub Play was promoted");
    Project unified; unified.id = "unified-project"; unified.name = "Unified";
    unified.songs = {{"unified-song", "Song", 150, 120, {{"unified-track", "Audio", {"other"}}}, {}}};
    Part firstUnified{"child-one", "One", 10, 40}; firstUnified.parentRegionID = "unified";
    Part secondUnified{"child-two", "Two", 30, 60}; secondUnified.parentRegionID = "unified";
    unified.songs[0].parts = {firstUnified, secondUnified, {"unified", "Group", 10, 60}};
    unified.songs[0].markers = std::vector<TimelineMarker>{{"song-marker", "Full original song name", 30, 0xffdc52, "unified"}};
    AudioClip unifiedAudio; unifiedAudio.id = "unified-audio"; unifiedAudio.name = "Audio"; unifiedAudio.startTime = 30; unifiedAudio.duration = 20;
    unified.songs[0].tracks[0].clips = {unifiedAudio};
    Engine unifiedEngine; unifiedEngine.loadProject(unified); unifiedEngine.moveRegion("unified", 50);
    expect(unifiedEngine.project().songs[0].parts[0].startTime == 50 && unifiedEngine.project().songs[0].parts[1].startTime == 70, "moving a unified region moves all drawer songs");
    expect(unifiedEngine.project().songs[0].tracks[0].clips[0].startTime == 70 && unifiedEngine.project().songs[0].markers->at(0).position == 70, "unified movement moves audio and markers once");
    bool childMoveRejected = false; try { unifiedEngine.moveRegion("child-one", 60); } catch (...) { childMoveRejected = true; }
    expect(childMoveRejected && unifiedEngine.project().songs[0].parts[0].startTime == 50, "drawer songs cannot move independently");
    bool groupResizeRejected = false; try { unifiedEngine.resizeRegion("unified", 80, 100); } catch (...) { groupResizeRejected = true; }
    expect(groupResizeRejected && unifiedEngine.project().songs[0].parts.back().startTime == 50, "resizing cannot discard drawer songs");
    unifiedEngine.setMarker("song-marker", "Updated original song name", 70, 0x54ff93);
    bool unifiedMarkerDeleteRejected = false;
    try { unifiedEngine.deleteManualMarker("song-marker"); } catch (...) { unifiedMarkerDeleteRejected = true; }
    expect(unifiedMarkerDeleteRejected && unifiedEngine.project().songs[0].markers->size() == 1, "unified song marker cannot be deleted as a manual marker");

    expect(unifiedEngine.project().songs[0].markers->at(0).unifiedRegionID == "unified", "editing a marker keeps its unified owner");
    unified.songs[0].parts.push_back({"after-group", "After drawer", 80, 100});
    RegionSetlist drawerList; drawerList.autoAdvance = true;
    unified.regionSetlist = drawerList;
    Engine drawerPlayback; drawerPlayback.loadProject(unified);
    drawerPlayback.execute({CommandKind::selectRegion, "child-one"}); drawerPlayback.execute({CommandKind::play});
    expect(drawerPlayback.transport().queuedRegionId == "after-group", "Auto skips the whole unified drawer when playing a child");
    drawerPlayback.advance(35);
    expect(drawerPlayback.transport().playing && drawerPlayback.transport().position == 45 && drawerPlayback.transport().regionId == "child-one" && drawerPlayback.transport().queuedRegionId == "after-group", "internal marker and child end never trigger a queued jump");
    drawerPlayback.execute({CommandKind::queueRegion, "child-two"});
    drawerPlayback.execute({CommandKind::queueRegion, "unified"});
    expect(drawerPlayback.transport().queuedRegionId == "after-group" && drawerPlayback.project().regionSetlist->autoAdvance,
           "clicking the displayed playing child or collapsed parent preserves the external queue");
    drawerPlayback.execute({CommandKind::stopAll}); drawerPlayback.execute({CommandKind::selectRegion, "unified"}); drawerPlayback.execute({CommandKind::play});
    bool sameDrawerRejected = false;
    try { drawerPlayback.execute({CommandKind::queueRegion, "child-two"}); } catch (...) { sameDrawerRejected = true; }
    expect(sameDrawerRejected, "parent playback cannot queue its own child");
    drawerPlayback.execute({CommandKind::stopAll}); drawerPlayback.execute({CommandKind::selectRegion, "after-group"}); drawerPlayback.execute({CommandKind::play});
    drawerPlayback.execute({CommandKind::queueRegion, "child-two"});
    expect(drawerPlayback.transport().queuedRegionId == "child-two", "other regions can queue a drawer song");
    drawerPlayback.execute({CommandKind::queueRegion, "unified"});
    expect(!drawerPlayback.transport().queuedRegionId && !drawerPlayback.project().regionSetlist->autoAdvance,
           "clicking the collapsed queued parent cancels its queued child and disables Auto");
    drawerPlayback.execute({CommandKind::stopAll}); drawerPlayback.execute({CommandKind::selectRegion, "child-one"});
    drawerList.stopAtRegionEnd = true; drawerPlayback.configureRegionSetlist(drawerList);
    drawerPlayback.execute({CommandKind::play}); drawerPlayback.execute({CommandKind::subPlay}); drawerPlayback.advance(55);
    expect(drawerPlayback.transport().playing && !drawerPlayback.transport().subPlay.playing && drawerPlayback.transport().position == 135 && drawerPlayback.transport().subPlayPromotion == 1, "region Stop preserves and promotes an already-running Subplay");
    drawerPlayback.execute({CommandKind::stopAll});
    drawerList.stopAtRegionEnd = false; drawerPlayback.configureRegionSetlist(drawerList);
    drawerPlayback.execute({CommandKind::selectRegion, "child-one"}); drawerPlayback.execute({CommandKind::play}); drawerPlayback.advance(55);
    expect(drawerPlayback.transport().playing && drawerPlayback.transport().regionId == "after-group" && drawerPlayback.transport().position == 85, "disabling region Stop restores gapless Auto transition");
    drawerList.autoAdvance = false; drawerList.stopAtRegionEnd = true;
    drawerPlayback.execute({CommandKind::stopAll}); drawerPlayback.configureRegionSetlist(drawerList);
    drawerPlayback.execute({CommandKind::selectRegion, "unified"}); drawerPlayback.execute({CommandKind::play}); drawerPlayback.advance(55);
    expect(!drawerPlayback.transport().playing && drawerPlayback.transport().position == 60, "region Stop also stops without Auto or queued song");
    drawerList.stopAtRegionEnd = false; drawerPlayback.configureRegionSetlist(drawerList);
    drawerPlayback.execute({CommandKind::selectRegion, "after-group"}); drawerPlayback.execute({CommandKind::play});
    drawerPlayback.execute({CommandKind::queueRegion, "child-one"}); drawerPlayback.execute({CommandKind::subPlay}); drawerPlayback.execute({CommandKind::subSeek, "", 35});
    drawerPlayback.advance(15); drawerPlayback.advance(5);
    expect(drawerPlayback.transport().playing && drawerPlayback.transport().regionId == "child-one" && drawerPlayback.transport().subPlayPromotion == 2 && drawerPlayback.transport().position == 55, "incoming drawer subplay promotion preserves its running position");
    bool expandingGroupRejected = false; try { unifiedEngine.resizeRegion("unified", 40, 120); } catch (...) { expandingGroupRejected = true; }
    expect(expandingGroupRejected, "unified regions cannot expand even when all children fit");

    Engine clipboardEngine; clipboardEngine.loadProject(editable);
    clipboardEngine.execute({CommandKind::play}); clipboardEngine.advance(0.5);
    Track copiedTrack = editable.songs[0].tracks[0];
    copiedTrack.clips[0].id = "copied-item"; copiedTrack.clips[0].startTime = 20;
    copiedTrack.clips[0].gain = 0.5; copiedTrack.clips[0].muted = true;
    copiedTrack.clips[0].audioFile = AudioFile{"Steams/shared.wav", {}};
    clipboardEngine.pasteItems("one", {copiedTrack}, false);
    expect(clipboardEngine.project().songs[0].tracks[0].clips.size() == 2 && clipboardEngine.project().songs[0].tracks[0].clips[1].id == "copied-item", "copy adds a distinct item to its source track");
    expect(clipboardEngine.transport().playing && clipboardEngine.transport().position == 0.5, "paste preserves running transport");
    copiedTrack.clips[0].startTime = 40;
    clipboardEngine.pasteItems("one", {copiedTrack}, true);
    expect(clipboardEngine.project().songs[0].tracks[0].clips.size() == 2 && clipboardEngine.project().songs[0].tracks[0].clips.back().startTime == 40, "move replaces its own item instead of duplicating it");
    const auto pastedBeforeFailure = clipboardEngine.project().songs[0].tracks[0].clips.size();
    copiedTrack.clips[0].id = "missing-move";
    bool missingMove = false; try { clipboardEngine.pasteItems("one", {copiedTrack}, true); } catch (...) { missingMove = true; }
    expect(missingMove && clipboardEngine.project().songs[0].tracks[0].clips.size() == pastedBeforeFailure, "failed move is atomic");
    Project tpMediaProject = editable;
    Track tpMedia{"tp-media", "Teleprompter", {"teleprompt"}};
    AudioClip lyric{"lyric-item", {}, "Text", 0, 5}; lyric.text = "Lyrics";
    AudioClip tpMovie{"tp-movie", {}, "Movie", 0, 10}; tpMovie.audioFile = AudioFile{"Videos/teleprompter.mov", {}};
    tpMedia.clips = {lyric, tpMovie}; tpMediaProject.songs[0].tracks.push_back(tpMedia);
    validate(tpMediaProject);
    Engine tpMediaEngine; tpMediaEngine.loadProject(tpMediaProject);
    tpMediaEngine.moveClip("tp-movie", 1);
    expect(tpMediaEngine.project().songs[0].tracks[0].clips.back().startTime == 1, "teleprompter media moves horizontally over its text layer");
    bool mediaTextEdit = false; try { tpMediaEngine.setClipText("tp-movie", "Wrong"); } catch (...) { mediaTextEdit = true; }
    expect(mediaTextEdit, "teleprompter media never receives editable text");
    tpMedia.clips = {tpMovie}; tpMedia.clips[0].id = "tp-movie-second";
    bool mediaOverlap = false; try { tpMediaEngine.insertAudioTracks("one", {tpMedia}); } catch (...) { mediaOverlap = true; }
    expect(mediaOverlap && tpMediaEngine.project().songs[0].tracks[0].clips.size() == 2, "teleprompter allows media over text but rejects overlapping media");
    {
        Project routes; routes.id="route-project"; routes.name="Routes";
        Song song; song.id="route-song"; song.name="Routes"; song.duration=10;
        for(int i=0;i<6;++i) { Track t; t.id="route-"+std::to_string(i);t.name=t.id;song.tracks.push_back(t); }
        routes.songs={song}; Engine dynamic; dynamic.loadProject(routes); dynamic.execute({CommandKind::play});
        dynamic.setOutputPatches("route-0", {{0,2},{1,2},{3,2},{5,1}});
        dynamic.setOutputPatches("", {{1,2},{3,2},{5,2}});
        TrackRouting sends; sends.transmitters={"route-1","route-2","route-3","route-4","route-5"}; sends.receives.clear();
        dynamic.setTrackRouting({{"route-0",sends}});
        expect(dynamic.project().masterOutputs->size()==3 && dynamic.currentSong()->tracks[0].outputPatches().size()==4, "dynamic output lists are not restricted to two instances");
        expect(dynamic.currentSong()->tracks[0].routing->transmitters.size()==5 && dynamic.transport().playing, "dynamic sends preserve transport");
        TrackRouting cycle; cycle.transmitters={std::nullopt,std::nullopt,std::nullopt,"route-0"}; bool rejected=false;
        try { dynamic.setTrackRouting({{"route-5",cycle}}); } catch(...) { rejected=true; }
        expect(rejected && !dynamic.currentSong()->tracks[5].routing, "feedback in any slot is rejected atomically");
        {
            const auto& row = dynamic.currentSong()->tracks[5];
            expect(!row.recordingMonitoring && row.monitorsRecording(), "an armed track is heard by default");
            dynamic.setInputMonitoring("route-5", true);
            dynamic.setInputMonitoring("route-5", false);
            expect(row.inputMonitoring == false && row.monitorsRecording(), "I off keeps Monitor On");
            dynamic.setRecordingMonitoring("route-5", false);
            dynamic.setInputMonitoring("route-5", true);
            expect(row.inputMonitoring == true && !row.monitorsRecording(), "I on keeps Monitor Off");
            Track older; older.inputMonitoring = false;
            expect(!older.monitorsRecording(), "older projects keep Monitor Off");
            dynamic.setRecordingMonitoring("route-5", true);

            Project media; media.id = "media"; media.name = "Media";
            Song movies; movies.id = "media-song"; movies.name = "Media"; movies.duration = 20;
            Track prompter; prompter.id = "prompter"; prompter.name = "Teleprompter"; prompter.role.id = "teleprompt";
            AudioClip lyric; lyric.id = "lyric"; lyric.name = "Lyric"; lyric.duration = 2; lyric.text = "Lyric";
            AudioClip first; first.id = "movie-1"; first.name = "Movie"; first.startTime = 4; first.duration = 2; first.audioFile = AudioFile{"Videos/one.mov"};
            auto second = first; second.id = "movie-2"; second.startTime = 8;
            prompter.clips = {lyric, first, second}; movies.tracks = {prompter}; media.songs = {movies};
            Engine items; items.loadProject(media);
            items.setItemsGain({"movie-1", "movie-2"}, .5);
            expect(items.currentSong()->tracks[0].clips[1].gain == .5 && items.currentSong()->tracks[0].clips[2].gain == .5,
                "media on the Teleprompter track changes volume in a group");
            bool refused = false;
            try { items.setItemsGain({"lyric"}, .5); } catch (...) { refused = true; }
            expect(refused, "a lyric has no volume");

            // Movies linked from another folder accept the same edits as copied ones.
            media.songs[0].tracks[0].clips[1].audioFile = AudioFile{"Videos/LinkedMedia/show/one.mov"};
            Engine linked; linked.loadProject(media);
            const auto edit = [&](CommandKind kind, double value) { Command c{kind}; c.target = "movie-1"; c.value = value; linked.execute(c); };
            edit(CommandKind::clipNormalization, 2);
            edit(CommandKind::clipGain, .5);
            edit(CommandKind::clipMute, 0);
            linked.setClipPitchState("movie-1", 3.);
            linked.setClipFXBypass("movie-1", true);
            const auto& movie = linked.currentSong()->tracks[0].clips[1];
            expect(movie.normalizationGain == 2. && movie.gain == .5 && movie.muted && movie.pitchSemitones == 3. && movie.fxBypassed,
                "a linked movie on the Teleprompter track accepts sound edits");
        }
        dynamic.setInputMonitoring("route-5", true);
        dynamic.setRecordingChannels("route-5", 0);
        TrackRouting mainCapture;
        mainCapture.mainReceiveSlot = 0;
        dynamic.setTrackRouting({{"route-5", mainCapture}});
        dynamic.setInputMonitoring("route-5", true);
        expect(dynamic.currentSong()->tracks[5].receivesMain() &&
            !dynamic.currentSong()->tracks[5].inputMonitoring.value_or(true) &&
            dynamic.currentSong()->tracks[5].recordingChannels == 2,
            "Receiving Main records audio and keeps input monitoring locked off");
        mainCapture.mainReceiveSlot = 10;
        rejected = false;
        try { dynamic.setTrackRouting({{"route-5", mainCapture}}); } catch (...) { rejected = true; }
        expect(rejected && dynamic.currentSong()->tracks[5].routing->mainReceiveSlot == 0,
            "An invalid Main receive leaves the previous source in place");
        dynamic.setOutputPatches("route-0", {}); expect(dynamic.currentSong()->tracks[0].outputPatches().empty(), "all outputs can be removed");
    }
    {
        Project media; media.id="video-audio-test"; media.name="Video controls"; media.songs={{"video-song","Song",10,120,{},{}}};
        Track video; video.id="video-controls"; video.name="Video"; video.role={"video"};
        Track timecode; timecode.id="timecode-controls"; timecode.name="Timecode"; timecode.role={"timecode"};
        media.songs[0].tracks.push_back(video); media.songs[0].tracks.push_back(timecode);
        Engine engine; engine.loadProject(media);
        engine.execute({CommandKind::volume,video.id,0.5}); engine.execute({CommandKind::solo,video.id});
        engine.execute({CommandKind::mute,video.id}); engine.execute({CommandKind::volume,timecode.id,0.25});
        validate(engine.project());
        auto track = std::find_if(engine.currentSong()->tracks.begin(),engine.currentSong()->tracks.end(),[&](const auto& value){return value.id==video.id;});
        expect(track!=engine.currentSong()->tracks.end() && track->volume==0.5 && track->solo && track->mute,"video audio controls are persisted");
        TimelineMarker a{"detected-a","TEMPO",0.123,0x999999}; a.tempoBPM=120; a.tempoReferenceBPM=120; a.tempoBeats=4; a.tempoUnit=4; a.tempoTimebase="global";
        TimelineMarker b{"detected-b","TEMPO",8.123,0x999999}; b.tempoBPM=90; b.tempoBeats=4; b.tempoUnit=4; b.tempoTimebase="global";
        engine.setMarkers({a,b}); expect(engine.currentSong()->markers->size()==2,"tempo sections commit as one batch");
        engine.setMarker(a.id, "TEMPO", a.position, a.color, 150, 4, 4, "global");
        expect(engine.currentSong()->markers->front().tempoReferenceBPM == 120, "editing detected tempo preserves source reference");
        const auto saved = engine.currentSong()->markers->size(); b.id="invalid-tempo"; b.tempoBPM=601;
        bool rejected=false; try {engine.setMarkers({b});} catch(...) {rejected=true;}
        expect(rejected && engine.currentSong()->markers->size()==saved,"invalid tempo batch is atomic");
    }
    {
        Project p; p.id="tempo-resize"; p.name="Tempo resize";
        Song song{"resize-song","Song",30,120,{},{}};
        song.timeSettings=ProjectTimeSettings{}; song.timeSettings->timebase=ProjectTimebase::relative;
        song.parts={{"one","First",2,12},{"two","Second",17,27}};
        Track track; track.id="audio";track.name="Audio";
        AudioClip a; a.id="first";a.name="First";a.startTime=2;a.duration=10;a.sourceOffset=1;a.audioFile=AudioFile{"stems/first.wav"};a.gain=0.5;a.muted=true;
        AudioClip b=a;b.id="second";b.name="Second";b.startTime=17;b.sourceOffset=0;
        track.clips={a,b};song.tracks={track};p.songs={song};
        Engine e;e.loadProject(p);
        TimelineMarker first{"tempo-one","TEMPO",2,0x999999}; first.tempoBPM=120;first.tempoBeats=4;first.tempoUnit=4;first.tempoTimebase="global";first.tempoReferenceBPM=120;
        TimelineMarker second=first;second.id="tempo-two";second.position=17;
        e.setMarkers({first,second});e.execute({CommandKind::seek,"",10});
        e.setMarker(first.id,"TEMPO",2,0x999999,240,4,4,"global");
        const auto& changed=*e.currentSong();
        expect(changed.parts[0].endTime==7 && changed.parts[1].startTime==12 && changed.parts[1].endTime==22,"tempo resizes regions while retaining the five-second gap");
        expect(changed.tracks[0].clips[0].duration==5 && changed.tracks[0].clips[1].duration==10,"tempo edit preserves all source audio instead of cutting the tail");
        expect(changed.tracks[0].clips[0].sourceOffset==1 && changed.tracks[0].clips[0].gain==0.5 && changed.tracks[0].clips[0].muted,"tempo warp preserves item edits");
        expect(changed.markers->at(1).position==12 && e.transport().position==6,"following tempo markers and cursor follow the same map");
        e.setMarker(first.id,"TEMPO",2,0x999999,120,4,4,"global");
        expect(e.currentSong()->parts[0].endTime==12 && e.currentSong()->parts[1].startTime==17 && e.currentSong()->tracks[0].clips[0].duration==10,"reversing a tempo edit restores durations and gaps");
        expect(e.transport().position==10,"cursor reverses the tempo mapping");
        song.parts={{"one","First",0,12},{"two","Second",10,20},{"group","Special",0,20}};
        song.parts[0].parentRegionID="group";song.parts[1].parentRegionID="group";
        song.tracks[0].clips[0].startTime=0;song.tracks[0].clips[0].duration=12;
        song.tracks[0].clips[1].startTime=10;song.tracks[0].clips[1].duration=10;
        p.songs={song};e.loadProject(p);first.position=0;second.position=10;e.setMarkers({first,second});
        e.setMarker(second.id,"TEMPO",10,0x999999,240,4,4,"global");
        expect(e.currentSong()->tracks[0].clips[0].duration==12 && e.currentSong()->parts[0].endTime==12,"next song tempo cannot resize the preceding song tail");
        expect(e.currentSong()->tracks[0].clips[1].duration==5 && e.currentSong()->parts[2].endTime==15,"drawer song and unified parent resize together");
        e.setMarker(second.id,"TEMPO",10,0x999999,120,4,4,"global");
        expect(e.currentSong()->tracks[0].clips[0].duration==12 && e.currentSong()->tracks[0].clips[1].duration==10,"drawer tempo reversal preserves independent tails");

    }
    {
        Project project; project.id="tempo-ownership"; project.name="Tempo ownership";
        Song song{"owner-song","Song",100,120,{},{}};
        song.parts={{"owner-a","A",10,20},{"owner-b","B",20,30}};
        song.regionOwnershipInitialized=true;
        const auto tempoMarker=[](ID id,double position) {
            TimelineMarker marker{std::move(id),"TEMPO",position,0x999999};
            marker.tempoBPM=120; marker.tempoBeats=4; marker.tempoUnit=4; marker.tempoTimebase="free";
            return marker;
        };
        auto loose=tempoMarker("owner-loose",14), outside=tempoMarker("owner-outside",41);
        song.markers=std::vector<TimelineMarker>{loose,outside}; project.songs={song};
        Engine engine; engine.loadProject(project);
        const auto marker=[&](const ID& id)->const TimelineMarker& {
            for(const auto& value:*engine.currentSong()->markers) if(value.id==id) return value;
            throw std::runtime_error("Missing ownership test marker");
        };
        engine.setMarker("owner-manual","TEMPO",16,0x999999,120,4,4,"free");
        engine.setMarker(loose.id,"TEMPO",14,0x999999,121,4,4,"free");
        expect(marker("owner-manual").regionOwnerID=="owner-a" && !marker(loose.id).regionOwnerID,"single-marker placement attaches while an in-place edit preserves explicit nil ownership");
        auto batch=tempoMarker("owner-batch",18), boundary=tempoMarker("owner-boundary",20);
        engine.setMarkers({batch,boundary});
        expect(marker(batch.id).regionOwnerID=="owner-a" && marker(boundary.id).regionOwnerID=="owner-b","detected tempo batch attaches new markers and gives an adjacent boundary to the next region");
        expect(!regionOwns(*engine.currentSong(),"owner-a",marker(boundary.id).regionOwnerID),"deleting the preceding region must exclude the next region's boundary tempo");
        auto manual=tempoMarker("owner-manual",16); manual.tempoBPM=125;
        loose.tempoBPM=125;
        engine.setMarkers({manual,loose});
        expect(marker(manual.id).regionOwnerID=="owner-a" && !marker(loose.id).regionOwnerID,"batch edits without serialized owners retain owned and intentionally loose memberships");
        engine.moveRegion("owner-a",40);
        expect(marker(manual.id).position==46 && marker(batch.id).position==48,"new and edited tempo markers travel with their region");
        expect(marker(loose.id).position==44 && marker(loose.id).regionOwnerID=="owner-a" && marker(outside.id).position==41 && marker(boundary.id).position==20,"moving a region carries enclosed tempo markers and preserves outside markers and the adjacent boundary");
        outside.tempoBPM=130; engine.setMarkers({outside},{},true);
        expect(!marker(outside.id).regionOwnerID,"retime batch cannot capture a loose marker covered by a moved region");
        engine.loadProject(engine.project()); engine.moveRegion("owner-a",10);
        expect(marker(outside.id).position==11 && marker(outside.id).regionOwnerID=="owner-a" && marker(manual.id).position==16,"after save/reload all markers inside the source region follow its next movement");
        batch.position=22; manual.position=70; engine.setMarkers({batch,manual});
        expect(marker(batch.id).regionOwnerID=="owner-b" && !marker(manual.id).regionOwnerID,"explicit batch movement attaches to the destination region or detaches outside");
        engine.setMarkers({}, {batch.id,manual.id});
        expect(engine.currentSong()->markers->size()==3 && marker(boundary.id).regionOwnerID=="owner-b" && marker(loose.id).regionOwnerID=="owner-a","batch deletion preserves the neighboring boundary and ownership established by movement");
        engine.setMarkers({loose},{loose.id});
        expect(marker(loose.id).regionOwnerID=="owner-a","explicit deletion followed by reinsertion establishes new placement ownership");
    }
    {
        Project project; project.id="retime-ownership"; project.name="Retime ownership";
        Song song{"retime-owner-song","Song",50,120,{},{}};
        song.timeSettings=ProjectTimeSettings{}; song.timeSettings->timebase=ProjectTimebase::relative;
        song.parts={{"retime-owner-a","A",10,20},{"retime-owner-b","B",20,30}};
        song.regionOwnershipInitialized=true;
        TimelineMarker first{"retime-owner-first","TEMPO",10,0x999999};
        first.tempoBPM=120; first.tempoBeats=4; first.tempoUnit=4; first.tempoTimebase="global"; first.tempoReferenceBPM=120;
        auto loose=first; loose.id="retime-owner-loose"; loose.position=15;
        song.markers=std::vector<TimelineMarker>{loose}; project.songs={song};
        Engine engine; engine.loadProject(project);
        auto boundary=first; boundary.id="retime-owner-boundary"; boundary.position=20;
        engine.setMarkers({first,boundary});
        first.tempoBPM=240; engine.setMarkers({first,loose,boundary},{},true);
        const auto& markers=*engine.currentSong()->markers;
        expect(markers[0].position==12.5 && !markers[0].regionOwnerID,"real tempo warp moves a loose marker in time without assigning ownership");
        expect(markers[1].position==10 && markers[1].regionOwnerID=="retime-owner-a" && markers[2].position==17.5 && markers[2].regionOwnerID=="retime-owner-b","real tempo warp retains owned start and adjacent boundary memberships");
        expect(engine.currentSong()->parts[0].endTime==17.5 && engine.currentSong()->parts[1].startTime==17.5,"batch ownership preserves the established tempo mapping");
        engine.moveRegion("retime-owner-a",35);
        expect(engine.currentSong()->markers->at(0).position==37.5 && engine.currentSong()->markers->at(0).regionOwnerID=="retime-owner-a" && engine.currentSong()->markers->at(1).position==35 && engine.currentSong()->markers->at(2).position==17.5,"after retiming every tempo marker inside the region follows movement while the adjacent boundary stays fixed");
    }
    {
        Project project;project.id="exclusive-project";project.name="Subplay items";
        project.songs={{"exclusive-song","Timeline",40,120,{{"exclusive-track","Stems",{"other"}}},{}}};
        auto& song=project.songs[0];song.duration=40;
        song.parts={{"outgoing","Outgoing",0,10},{"incoming","Incoming",20,30}};
        song.regionOwnershipInitialized=true;song.regionOwnershipVersion=3;
        AudioClip old;old.id="old";old.name="Old tail";old.startTime=0;old.duration=25;
        old.audioFile=AudioFile{"old.wav"};old.regionOwnerID="outgoing";
        auto incoming=old;incoming.id="new";incoming.startTime=20;incoming.duration=10;incoming.regionOwnerID="incoming";
        auto late=old;late.id="late-old";late.startTime=22;late.duration=3;
        song.tracks[0].clips={old,incoming,late};
        project.regionSetlist.emplace();project.regionSetlist->automaticSubplay=true;
        project.regionSetlist->automaticSubplaySeconds=1;project.regionSetlist->subplayExclusiveTrackIDs=std::vector<ID>{song.tracks[0].id};
        Engine e;e.loadProject(project);e.execute({CommandKind::selectRegion,"outgoing"});e.execute({CommandKind::play});e.execute({CommandKind::queueRegion,"incoming"});e.advance(9);
        auto scope=[&](bool secondary){return exclusiveSubplayScope(*e.currentSong(),e.transport(),secondary);};
        auto owner=[&](const AudioClip& clip){return playbackOwnerIndex(*e.currentSong(),clip.regionOwnerID);};
        expect(e.transport().subPlay.playing && e.transport().subExclusivePlaybackRegionId=="incoming","automatic entry records its item owner");
        expect(!scope(false).allows(playbackItemStart(*e.currentSong(),old),owner(old)),"selected outgoing track stops its previous-song items");
        expect(scope(true).allows(playbackItemStart(*e.currentSong(),incoming),owner(incoming)) && !scope(true).allows(playbackItemStart(*e.currentSong(),late),owner(late)),"incoming head accepts its own items and rejects previous-song items even with later onsets");
        expect(scope(true).allows(std::nullopt,0),"unattached global items keep their existing behavior");
        expect(playbackScope(*e.currentSong(),e.transport()).allows(playbackItemStart(*e.currentSong(),old)),"unselected tracks keep the outgoing song");
        e.advance(1);
        expect(e.transport().exclusivePlaybackRegionId=="incoming" && !e.transport().subPlay.playing,"promotion preserves incoming item isolation");
        expect(scope(false).allows(playbackItemStart(*e.currentSong(),incoming),owner(incoming)) && !scope(false).allows(playbackItemStart(*e.currentSong(),late),owner(late)),"promoted song continues ignoring outgoing items");
        e.execute({CommandKind::queueSection,"outgoing"});e.advance(10);
        expect(!e.transport().exclusivePlaybackRegionId,"jumping to another song ends the previous song's isolation");
        e.execute({CommandKind::stopAll});e.execute({CommandKind::selectRegion,"outgoing"});e.execute({CommandKind::play});
        expect(!e.transport().exclusivePlaybackRegionId && !e.transport().subExclusivePlaybackRegionId,"fresh Play restores ordinary item playback");
        e.execute({CommandKind::queueRegion,"incoming"});e.advance(9);e.execute({CommandKind::subStop});
        expect(!e.transport().subExclusivePlaybackRegionId && scope(false).allows(playbackItemStart(*e.currentSong(),old),owner(old)),"cancelling automatic Subplay restores outgoing items");
        // Load the selection exactly as persisted: no chooser/apply/toggle call
        // is allowed before either kind of Subplay starts.
        e.execute({CommandKind::stopAll});e.loadProject(project);
        e.execute({CommandKind::selectRegion,"outgoing"});e.execute({CommandKind::play});
        e.execute({CommandKind::queueRegion,"incoming"});e.execute({CommandKind::subPlay});
        expect(e.transport().subExclusivePlaybackRegionId=="incoming","first manual Subplay uses the saved exclusive selection");
        e.execute({CommandKind::pause});e.configureRegionSetlist(*e.project().regionSetlist);
        expect(e.transport().subExclusivePlaybackRegionId=="incoming","editing setlist settings while paused preserves the secondary entry");
        e.execute({CommandKind::play});
        expect(e.transport().subPlay.playing && e.transport().subExclusivePlaybackRegionId=="incoming","resuming the two heads retains the saved selection");
        expect(!scope(false).allows(playbackItemStart(*e.currentSong(),old),owner(old)) &&
               scope(true).allows(playbackItemStart(*e.currentSong(),incoming),owner(incoming)),"manual Subplay isolates selected tracks like automatic Subplay");
        e.execute({CommandKind::subSeek,"",2});
        expect(e.transport().subExclusivePlaybackRegionId=="outgoing","manual secondary seek resolves its new song instead of the queue");
        e.execute({CommandKind::subSeek,"",21});
        expect(e.transport().subExclusivePlaybackRegionId=="incoming","manual secondary seek retains isolation for the incoming song");
        auto selection=*e.project().regionSetlist;
        selection.subplayExclusiveTrackIDs=std::vector<ID>{};e.configureRegionSetlist(selection);
        expect(!e.transport().subExclusivePlaybackRegionId,"clearing the selection releases a running secondary head");
        selection.subplayExclusiveTrackIDs=project.regionSetlist->subplayExclusiveTrackIDs;e.configureRegionSetlist(selection);
        expect(e.transport().subExclusivePlaybackRegionId=="incoming","applying the selection takes effect during Subplay");
        e.execute({CommandKind::stop});
        expect(e.transport().exclusivePlaybackRegionId=="incoming","manual promotion keeps the selected track isolated");
        e.execute({CommandKind::stopAll});e.loadProject(project);
        e.execute({CommandKind::selectRegion,"outgoing"});e.execute({CommandKind::play});
        e.execute({CommandKind::queueRegion,"incoming"});e.advance(9);
        expect(e.transport().subExclusivePlaybackRegionId=="incoming","first automatic Subplay after reload uses the saved selection without reapplying it");
        e.execute({CommandKind::stopAll});
        project.regionSetlist->subplayExclusiveTrackIDs=std::vector<ID>{};e.loadProject(project);
        e.execute({CommandKind::selectRegion,"outgoing"});e.execute({CommandKind::play});
        e.execute({CommandKind::subSeek,"",20});e.execute({CommandKind::subPlay});
        expect(!e.transport().subExclusivePlaybackRegionId,"a project with no selected tracks preserves ordinary manual Subplay");

    }
    std::cout << "JARAS_CORE_OK\n";
} catch (const std::exception& error) {
    std::cerr << "JARAS_CORE_FAILED: " << error.what() << '\n';
    return 1;
}
