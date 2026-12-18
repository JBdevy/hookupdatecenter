import XCTest
@testable import JarasApplication

@MainActor private final class CursorExecutor: CommandExecutor {
    var project = Project.empty(name: "Cursor")
    var loadCount = 0
    var snapshotCount = 0
    var regionCommands: [ShowCommand] = []
    var commands: [(ShowCommand, UUID?)] = []
    var regionCommandResult: TransportState?
    var transport = TransportState(playing: false, position: 0, queue: QueueState(), loop: LoopState(enabled: false), subPlay: SubPlayState(playing: false, position: 0))
    func load(_ project: Project) throws {
        loadCount += 1
        self.project = project
        transport.playing = false; transport.subPlay.playing = false
        transport.songId = project.songs.first?.id; transport.position = 0; transport.editPosition = 0
    }
    func applyProjectEdit(_ project: Project) throws { self.project = project }
    func execute(_ command: ShowCommand, target: UUID?, value: Double) throws {
        commands.append((command, target))
        switch command {
        case .seek: transport.position = value; transport.editPosition = value
        case .editSeek: transport.editPosition = value; if !transport.playing { transport.position = value }
        case .select: transport.songId = target
        case .play:
            if !transport.playing && !(transport.paused ?? false) { transport.position = transport.editPosition ?? transport.position }
            transport.playing = true
            transport.regionId = project.songs.first?.parts.filter {
                $0.parentRegionID == nil && transport.position >= $0.startTime && transport.position < $0.endTime
            }.min { $0.endTime - $0.startTime < $1.endTime - $1.startTime }?.id
        case .selectRegion, .queueRegion:
            regionCommands.append(command)
            if let regionCommandResult { transport = regionCommandResult }
            else if command == .selectRegion, let part = project.songs.first?.parts.first(where: { $0.id == target }) {
                transport.position = part.startTime; transport.editPosition = part.startTime
                transport.regionId = part.id; transport.paused = false
            }
        case .queueSection: transport.queuedSectionMarkerId = target
        case .subPlay: transport.subPlay.playing = transport.playing
        case .stop, .stopAll: transport.playing = false
        default: break
        }
    }
    func setRegionPitch(_ id: UUID, semitones: Int, tracks: [UUID], groups: [UUID]) throws {
        guard let i = project.songs[0].parts.firstIndex(where: { $0.id == id }) else { throw ProjectError.invalid("Missing region") }
        project.songs[0].parts[i].pitchSemitones = semitones
        project.songs[0].parts[i].pitchTrackIDs = tracks
        project.songs[0].parts[i].pitchGroupIDs = groups
    }
    func setMarker(_ marker: TimelineMarker) throws {
        if project.songs[0].markers == nil { project.songs[0].markers = [] }
        if let index = project.songs[0].markers?.firstIndex(where: { $0.id == marker.id }) { project.songs[0].markers![index] = marker }
        else { project.songs[0].markers?.append(marker) }
        project.songs[0].duration = max(project.songs[0].duration, marker.position)
    }
    func deleteManualMarker(_ id: UUID) throws { project.songs[0].markers?.removeAll { $0.id == id } }
    func setProjectTiming(bpm: Double, beats: Int, unit: Int, settings: ProjectTimeSettings) throws {
        project.songs[0].configureTiming(bpm: bpm, beats: beats, unit: unit, settings: settings)
    }
    func addTrack(id: UUID, name: String, role: TrackRole) throws {}
    func snapshot() throws -> ShowSnapshot { snapshotCount += 1; return ShowSnapshot(project: project, transport: transport) }
    func playbackSnapshot() throws -> PlaybackSnapshot { PlaybackSnapshot(transport: transport) }
    func configureRegionSetlist(_ state: RegionSetlist) throws { project.regionSetlist = state }
    func setRegionInit(_ id: UUID, count: Int, bars: Bool) throws {
        for s in project.songs.indices { for r in project.songs[s].parts.indices where project.songs[s].parts[r].id == id {
            if bars { project.songs[s].parts[r].subplayInitBars = count }
            else { project.songs[s].parts[r].subplayInitBars = nil; project.songs[s].parts[r].subplayInitSeconds = Double(count) }
        } }
    }
    func advance(_ elapsed: Double) { transport.position += elapsed }
    func finishCurrentSong(_ enabled: Bool) {}
}

final class ProjectCursorTests: XCTestCase {
    @MainActor func testMultipleItemResizeCommitsBothEdgesAsOneUndoStep() throws {
        var project = Project.empty(name: "Multiple resize")
        var firstTrack = Track(id: UUID(), name: "First", role: .keys)
        var secondTrack = Track(id: UUID(), name: "Second", role: .keys)
        let first = AudioClip(id: UUID(), name: "First", startTime: 10, duration: 10, midi: MIDIItem())
        let second = AudioClip(id: UUID(), name: "Second", startTime: 30, duration: 20, midi: MIDIItem())
        let untouched = AudioClip(id: UUID(), name: "Other", startTime: 60, duration: 5, midi: MIDIItem())
        firstTrack.clips = [first, untouched]; secondTrack.clips = [second]
        project.songs[0].tracks = [firstTrack, secondTrack]; project.songs[0].duration = 120
        let show = try ShowController(executor: CursorExecutor(), persistence: MemoryProjectStore(), initialProject: project)
        let original = show.snapshot.project
        show.resizeItems([first.id: (12, 20), second.id: (32, 50)])
        var clips = try XCTUnwrap(show.current).tracks.flatMap(\.clips)
        XCTAssertEqual(clips.first { $0.id == first.id }?.startTime, 12)
        XCTAssertEqual(clips.first { $0.id == second.id }?.startTime, 32)
        XCTAssertEqual(clips.first { $0.id == untouched.id }, untouched)
        show.undo()
        XCTAssertEqual(show.snapshot.project, original, "One undo restores the entire selection")
        show.resizeItems([first.id: (10, 23), second.id: (30, 53)])
        clips = try XCTUnwrap(show.current).tracks.flatMap(\.clips)
        XCTAssertEqual(clips.first { $0.id == first.id }?.duration, 13)
        XCTAssertEqual(clips.first { $0.id == second.id }?.duration, 23)
        XCTAssertEqual(clips.first { $0.id == untouched.id }, untouched)
        let resized = show.snapshot.project
        show.undo(); XCTAssertEqual(show.snapshot.project, original)
        show.redo(); XCTAssertEqual(show.snapshot.project, resized)
    }

    @MainActor func testUnifiedSelectionTempoEditsOnlySongUnderEditCursor() throws {
        var project = Project.empty(name: "Unified tempo")
        let group = Part(id: UUID(), name: "Unified", startTime: 0, endTime: 60)
        var a = Part(id: UUID(), name: "First", startTime: 0, endTime: 25); a.parentRegionID = group.id
        var b = Part(id: UUID(), name: "Second", startTime: 20, endTime: 45); b.parentRegionID = group.id
        var c = Part(id: UUID(), name: "Third", startTime: 40, endTime: 60); c.parentRegionID = group.id
        project.songs[0].parts = [a, b, c, group]; project.songs[0].duration = 60
        project.songs[0].markers = [(a, 120.0), (b, 146.0), (c, 164.0)].map { part, bpm in
            TimelineMarker(id: UUID(), name: "TEMPO", position: part.startTime, color: 0,
                regionOwnerID: part.id, tempoBPM: bpm, tempoTimebase: .free, tempoReferenceBPM: bpm)
        }
        let executor = CursorExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
        show.focusRegion(group.id)
        show.send(.editSeek, value: 23)
        XCTAssertEqual(show.tempoControlBPM, 146)
        show.adjustTempo(1)
        XCTAssertEqual(show.current?.markers?.first { $0.regionOwnerID == a.id }?.tempoBPM, 120)
        XCTAssertEqual(show.current?.markers?.first { $0.regionOwnerID == b.id }?.tempoBPM, 147)
        XCTAssertEqual(show.current?.markers?.first { $0.regionOwnerID == c.id }?.tempoBPM, 164)
    }
    @MainActor func testAutomaticSubplaySecondsAndBarsPersistAndSwitchUnits() throws {
        var project = Project.demo()
        project.songs[0].parts = [Part(id: UUID(), name: "Next song", startTime: 0, endTime: 60)]
        project.songs[0].duration = max(project.songs[0].duration, 60)
        let show = try ShowController(executor: CursorExecutor(), persistence: MemoryProjectStore(), initialProject: project)
        XCTAssertEqual(show.regionSetlist.subplayLeadSelection, 1)
        for count in 1...5 {
            show.setAutomaticSubplay(true, bars: count)
            XCTAssertEqual(show.regionSetlist.automaticSubplayBars, count)
            XCTAssertEqual(show.regionSetlist.subplayLeadSelection, count * 2)
            show.setAutomaticSubplay(false)
            XCTAssertEqual(show.regionSetlist.automaticSubplayBars, count)
            let restored = try JSONDecoder().decode(RegionSetlist.self, from: JSONEncoder().encode(show.regionSetlist))
            XCTAssertEqual(restored, show.regionSetlist)
            show.setAutomaticSubplay(true, seconds: Double(count))
            XCTAssertNil(show.regionSetlist.automaticSubplayBars)
            XCTAssertEqual(show.regionSetlist.subplayLeadSelection, count * 2 - 1)
        }
        show.setAutomaticSubplay(true, next: true)
        XCTAssertEqual(show.regionSetlist.subplayLeadSelection, 11)
        show.setAutomaticSubplay(false)
        XCTAssertEqual(show.regionSetlist.subplayLeadSelection, 11)
        let next = try JSONDecoder().decode(RegionSetlist.self, from: JSONEncoder().encode(show.regionSetlist))
        XCTAssertTrue(next.automaticSubplayNext == true)
        show.setAutomaticSubplay(true, bars: 2)
        XCTAssertFalse(show.regionSetlist.automaticSubplayNext == true)
        let region = try XCTUnwrap(show.current?.parts.first)
        show.setRegionInit(region.id, selection: 6)
        XCTAssertEqual(show.current?.parts.first?.subplayInitBars, 3)
        show.setRegionInit(region.id, selection: 3)
        XCTAssertNil(show.current?.parts.first?.subplayInitBars)
        XCTAssertEqual(show.current?.parts.first?.subplayInitSeconds, 2)
        show.setRegionInit(region.id, selection: 4)
        show.setRegionInit(region.id, selection: 0)
        let zero = try XCTUnwrap(show.current?.parts.first)
        XCTAssertNil(zero.subplayInitBars)
        XCTAssertEqual(zero.subplayInitSeconds, 0)
        XCTAssertEqual(zero.subplayInitSelection, 0)
        let restoredZero = try JSONDecoder().decode(Part.self, from: JSONEncoder().encode(zero))
        XCTAssertEqual(restoredZero.subplayInitSeconds, 0)
        XCTAssertEqual(restoredZero.subplayInitSelection, 0)
        for seconds in 6...10 {
            let selection = seconds * 2 - 1
            show.setRegionInit(region.id, selection: selection)
            let part = try XCTUnwrap(show.current?.parts.first)
            XCTAssertEqual(part.subplayInitSeconds, Double(seconds))
            XCTAssertEqual(part.subplayInitSelection, selection)
        }
        show.setRegionInit(region.id, selection: 12)
        XCTAssertNil(show.current?.parts.first?.subplayInitBars)
        XCTAssertEqual(show.current?.parts.first?.subplayInitSeconds, 10)
        let legacy = try JSONDecoder().decode(RegionSetlist.self, from: Data(#"{"playlists":[],"autoAdvance":false,"automaticSubplay":true,"automaticSubplaySeconds":3}"#.utf8))
        XCTAssertNil(legacy.automaticSubplayBars)
        XCTAssertEqual(legacy.subplayLeadSelection, 5)
    }
    @MainActor func testEmptyRegionBandClickPausesFollowWithoutSeekingOrChangingSelection() throws {
        var project = Project.empty(name: "Header navigation")
        let part = Part(id: UUID(), name: "Song", startTime: 10, endTime: 40)
        project.songs[0].parts = [part]; project.songs[0].duration = 40
        let executor = CursorExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
        show.send(.editSeek, value: 15)
        show.send(.play)
        show.send(.editSeek, value: 27)
        let position = show.snapshot.transport.position
        let focusRequest = show.regionFocusRequest
        show.pauseTimelineFollow()
        XCTAssertTrue(show.timelineFollowPaused)
        XCTAssertEqual(show.timelineZoomPosition, 27)
        XCTAssertEqual(show.snapshot.transport.position, position)
        XCTAssertEqual(show.snapshot.transport.editPosition, 27)
        XCTAssertNil(show.selectedTimelineRegion, "The empty part of the band does not select any region")
        XCTAssertEqual(show.regionFocusRequest, focusRequest, "Pausing follow must not recenter the grid")
        show.selectTimelineRegion(part.id)
        XCTAssertEqual(show.snapshot.transport.editPosition, 27, "The band selects without seeking to the region start")
        XCTAssertEqual(show.selectedTimelineRegion, part.id)
        executor.advance(1)
        show.tick()
        XCTAssertTrue(show.timelineFollowPaused)
        show.send(.stop)
        XCTAssertFalse(show.timelineFollowPaused)
        show.pauseTimelineFollow()
        XCTAssertEqual(show.selectedTimelineRegion, part.id, "Header interaction preserves the white selection")
    }

    @MainActor func testRepeatedTimedItemPauseReplacesDeadlineAndSurvivesRegionChange() async throws {
        var project = Project.empty(name: "Item follow")
        let first = Part(id: UUID(), name: "First", startTime: 0, endTime: 10)
        let second = Part(id: UUID(), name: "Second", startTime: 10, endTime: 20)
        project.songs[0].parts = [first, second]
        project.songs[0].duration = 20
        let executor = CursorExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
        show.send(.play)
        // Tempos folgados: no CI lento a pausa de 0,5 s acabava antes da checagem.
        show.pauseTimelineFollow(resumingAfter: 0.05)
        show.pauseTimelineFollow(resumingAfter: 2)
        executor.transport.position = 10
        executor.transport.regionId = second.id
        show.tick()
        XCTAssertTrue(show.timelineFollowPaused, "A region crossing must preserve a timed item pause")
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertTrue(show.timelineFollowPaused, "The first item's timer cannot resume the new pause")
        let deadline = Date().addingTimeInterval(8)
        while show.timelineFollowPaused && Date() < deadline { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertFalse(show.timelineFollowPaused, "The replacing pause resumes on its own")
    }

    @MainActor func testRegionBandSelectionExtendsInTimeOrderAndTogglesWithoutSeeking() throws {
        var project = Project.empty(name: "Range selection")
        let parts = (0..<5).map { Part(id: UUID(), name: "Region \($0)", startTime: Double($0 * 10), endTime: Double($0 * 10 + 9)) }
        project.songs[0].parts = parts.reversed()
        project.songs[0].duration = 50
        let show = try ShowController(executor: CursorExecutor(), persistence: MemoryProjectStore(), initialProject: project)
        show.send(.editSeek, value: 7)
        show.selectTimelineRegion(parts[1].id)
        show.selectTimelineRegion(parts[4].id, extending: true)
        XCTAssertEqual(show.selectedTimelineRegions, Set(parts[1...4].map(\.id)))
        show.selectTimelineRegion(parts[2].id, extending: true)
        XCTAssertEqual(show.selectedTimelineRegions, Set(parts[1...2].map(\.id)), "Repeated Shift clicks keep the original anchor")
        show.selectTimelineRegion(parts[0].id, extending: true)
        XCTAssertEqual(show.selectedTimelineRegions, Set(parts[0...1].map(\.id)), "Intervals work in reverse")
        show.selectTimelineRegion(parts[4].id, toggling: true)
        XCTAssertEqual(show.selectedTimelineRegions, Set([parts[0].id, parts[1].id, parts[4].id]))
        show.selectTimelineRegion(parts[1].id, toggling: true)
        XCTAssertEqual(show.selectedTimelineRegions, Set([parts[0].id, parts[4].id]))
        XCTAssertEqual(show.snapshot.transport.editPosition, 7)
        XCTAssertEqual(show.timelinePresentationState.selectedRegions, show.selectedTimelineRegions)
        show.selectTimelineRegion(parts[2].id)
        XCTAssertEqual(show.selectedTimelineRegions, [parts[2].id])
        try show.replaceProject(Project.empty(name: "Other"))
        XCTAssertTrue(show.selectedTimelineRegions.isEmpty)
    }

    @MainActor func testPlaybackAdvanceAccountsForDelayedFirstRecordingSampleWithoutCountingSeeks() throws {
        let executor = CursorExecutor()
        var now = 1.0
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(),
                                      initialProject: Project.empty(name: "Recording"), playbackClock: { now })
        show.send(.play)
        defer { show.send(.stop) }
        now = 1.35
        let recordStart = show.snapshot.transport.position
        let engineTimeAtRecordStart = show.timelinePlaybackAdvance
        now = 1.39
        show.tick()
        XCTAssertEqual(show.timelinePlaybackAdvance - engineTimeAtRecordStart, 0.39, accuracy: 0.000001)
        XCTAssertEqual(show.snapshot.transport.position,
                       recordStart + show.timelinePlaybackAdvance - engineTimeAtRecordStart, accuracy: 0.000001)
        let advanceBeforeSeek = show.timelinePlaybackAdvance
        now = 1.65
        show.send(.editSeek, value: 3)
        XCTAssertEqual(show.timelinePlaybackAdvance - advanceBeforeSeek, 0.26, accuracy: 0.000001)
        XCTAssertEqual(show.snapshot.transport.position, 0.65, accuracy: 0.000001)
        let advanceBeforeJump = show.timelinePlaybackAdvance
        show.send(.seek, value: 5)
        XCTAssertEqual(show.snapshot.transport.position, 5)
        XCTAssertEqual(show.timelinePlaybackAdvance, advanceBeforeJump)
    }

    @MainActor func testZoomAnchorChangesOnlyAfterAnExplicitCursorMove() throws {
        let executor = CursorExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: Project.empty(name: "Zoom"))
        show.send(.editSeek, value: 3)
        show.send(.play)
        executor.transport.position = 25
        show.tick()
        XCTAssertEqual(show.timelineZoomPosition, 3)
        show.send(.seek, value: 40)
        executor.transport.position = 45
        show.tick()
        XCTAssertEqual(show.timelineZoomPosition, show.snapshot.transport.position)
        show.send(.editSeek, value: 12)
        XCTAssertEqual(show.timelineZoomPosition, 12)
        XCTAssertGreaterThan(show.snapshot.transport.position, 40)
        show.send(.seek, value: 20)
        show.send(.stop)
        show.send(.play)
        executor.transport.position = 30
        show.tick()
        XCTAssertEqual(show.timelineZoomPosition, 20)
    }

    @MainActor func testRegionBandClickPausesFollowUntilStopOrNextSongAndKeepsHighlight() throws {
        var project = Project.empty(name: "Navigation")
        let first = Part(id: UUID(), name: "First", startTime: 0, endTime: 10)
        let second = Part(id: UUID(), name: "Second", startTime: 10, endTime: 20)
        project.songs[0].parts = [first, second]; project.songs[0].duration = 20
        let executor = CursorExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
        show.send(.play)
        show.send(.editSeek, value: 4)
        XCTAssertFalse(show.timelineFollowPaused, "Editing the cursor alone must not disable continuous follow")
        XCTAssertEqual(show.timelineZoomPosition, 4)
        show.selectTimelineRegion(first.id)
        XCTAssertTrue(show.timelineFollowPaused)
        XCTAssertEqual(show.selectedTimelineRegion, first.id)
        XCTAssertEqual(show.timelineZoomPosition, 4)
        show.send(.editSeek, value: 6)
        XCTAssertTrue(show.timelineFollowPaused)
        XCTAssertEqual(show.timelineZoomPosition, 6)
        executor.transport.position = 10
        executor.transport.regionId = second.id
        show.tick()
        XCTAssertFalse(show.timelineFollowPaused, "Starting another song resumes follow")
        XCTAssertEqual(show.selectedTimelineRegion, first.id, "Playback changes must preserve the white band selection")
        XCTAssertEqual(show.timelineZoomPosition, 6)
        show.selectTimelineRegion(first.id)
        XCTAssertTrue(show.timelineFollowPaused, "Clicking the same highlighted band must pause again")
        show.send(.stop)
        XCTAssertFalse(show.timelineFollowPaused)
        XCTAssertEqual(show.selectedTimelineRegion, first.id)
        show.selectTimelineRegion(UUID())
        XCTAssertFalse(show.timelineFollowPaused, "Invalid regions must not affect navigation")
        try show.replaceProject(Project.empty(name: "Another project"))
        XCTAssertNil(show.selectedTimelineRegion)
    }

    @MainActor func testRegionBandPauseOverridesSubPlayZoomUntilPlaybackHandoff() throws {
        var project = Project.empty(name: "SubPlay navigation")
        let first = Part(id: UUID(), name: "First", startTime: 0, endTime: 10)
        let second = Part(id: UUID(), name: "Second", startTime: 10, endTime: 20)
        project.songs[0].parts = [first, second]; project.songs[0].duration = 20
        let executor = CursorExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
        executor.transport.playing = true; executor.transport.regionId = first.id
        executor.transport.subPlay.playing = true; executor.transport.subPlay.position = 12
        executor.transport.editPosition = 3
        show.send(.subSeek)
        XCTAssertEqual(show.timelineZoomPosition, 12)
        show.selectTimelineRegion(first.id)
        XCTAssertEqual(show.timelineZoomPosition, 3)
        executor.transport.subPlay.position = 13
        show.tick()
        XCTAssertTrue(show.timelineFollowPaused, "Advancing inside a song must preserve the manual pause")
        executor.transport.subPlay.playing = false
        show.send(.subStop)
        XCTAssertFalse(show.timelineFollowPaused, "The handoff back to main playback resumes follow")
        XCTAssertEqual(show.selectedTimelineRegion, first.id)
    }

    @MainActor func testPlayFromBlockUsesFirstFollowingSongInPlaylistOrder() throws {
        var project = Project.empty(name: "Blocks")
        let a = Part(id: UUID(), name: "A", startTime: 0, endTime: 10)
        let b = Part(id: UUID(), name: "B", startTime: 20, endTime: 30)
        let c = Part(id: UUID(), name: "C", startTime: 40, endTime: 50)
        project.songs[0].parts = [a,b,c]; project.songs[0].duration = 50
        let playlist = RegionPlaylist(id: UUID(), name: "Custom order", songId: project.songs[0].id, regionIds: [c.id,b.id,a.id])
        let block = SetlistBlock(id: UUID(), songId: project.songs[0].id, playlistId: playlist.id, name: "Block", color: 0x00ff00, beforeRegionId: b.id)
        let secondBlock = SetlistBlock(id: UUID(), songId: project.songs[0].id, playlistId: playlist.id, name: "Another block", color: 0x00ff00, beforeRegionId: b.id)
        var state = RegionSetlist(); state.playlists = [playlist]; state.selectedId = playlist.id; state.blocks = [block, secondBlock]
        project.regionSetlist = state
        let executor = CursorExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
        show.selectSetlistBlock(block.id)
        XCTAssertFalse(show.snapshot.transport.playing)
        XCTAssertTrue(executor.regionCommands.isEmpty, "Clicking a block must not queue or start audio")
        show.send(.play)
        XCTAssertTrue(show.snapshot.transport.playing)
        XCTAssertEqual(show.snapshot.transport.regionId, b.id)
        XCTAssertEqual(show.snapshot.transport.position, b.startTime, accuracy: 0.01)
        XCTAssertEqual(show.focusedRegion, b.id)
        show.send(.stop)
        show.selectSetlistBlock(block.id)
        show.send(.editSeek, value: c.startTime)
        show.send(.play)
        XCTAssertEqual(show.snapshot.transport.regionId, c.id, "A later grid selection supersedes the block")
        show.send(.stop)
        show.selectSetlistBlock(block.id)
        show.focusRegion(a.id)
        show.send(.play)
        XCTAssertEqual(show.snapshot.transport.regionId, a.id, "A later song selection supersedes the block")
        show.send(.stop)
    }

    @MainActor func testBlockWithNoFollowingSongDoesNotPlayPreviousSelection() throws {
        var project = Project.empty(name: "Empty block")
        let part = Part(id: UUID(), name: "Song", startTime: 0, endTime: 10)
        project.songs[0].parts = [part]
        let playlist = RegionPlaylist(id: UUID(), name: "List", songId: project.songs[0].id, regionIds: [part.id])
        let block = SetlistBlock(id: UUID(), songId: project.songs[0].id, playlistId: playlist.id, name: "End", color: 0x00ff00)
        var state = RegionSetlist(); state.playlists = [playlist]; state.selectedId = playlist.id; state.blocks = [block]
        project.regionSetlist = state
        let show = try ShowController(executor: CursorExecutor(), persistence: MemoryProjectStore(), initialProject: project)
        show.selectSetlistBlock(block.id); show.send(.play)
        XCTAssertFalse(show.snapshot.transport.playing)
        show.selectRegionPlaylist(nil); show.send(.play)
        XCTAssertTrue(show.snapshot.transport.playing, "Changing the playlist clears the block selection")
        show.send(.stop)
    }

    @MainActor func testAddRegionsKeepsPlaylistIdentityOrderAndRejectsDuplicatesAndDrawerChildren() throws {
        var project = Project.empty(name: "Add songs")
        let a = Part(id: UUID(), name: "A", startTime: 0, endTime: 10)
        let b = Part(id: UUID(), name: "B", startTime: 10, endTime: 20)
        let c = Part(id: UUID(), name: "C", startTime: 20, endTime: 30)
        let child = Part(id: UUID(), name: "Child", startTime: 10, endTime: 15, parentRegionID: b.id)
        project.songs[0].parts = [a,b,c,child]
        let show = try ShowController(executor: CursorExecutor(), persistence: MemoryProjectStore(), initialProject: project)
        XCTAssertTrue(show.createRegionPlaylist(name: "Existing", selected: [a.id]))
        let id = try XCTUnwrap(show.regionSetlist.selectedId)
        XCTAssertTrue(show.addRegionsToPlaylist(id, selected: [c.id, a.id, b.id, c.id, child.id, UUID()]))
        XCTAssertEqual(show.regionSetlist.playlists.count, 1)
        XCTAssertEqual(show.regionSetlist.playlists[0].id, id)
        XCTAssertEqual(show.regionSetlist.playlists[0].name, "Existing")
        XCTAssertEqual(show.regionSetlist.playlists[0].regionIds, [a.id, c.id, b.id])
        XCTAssertFalse(show.addRegionsToPlaylist(id, selected: [a.id]))
    }

    @MainActor func testQueueSelectionAndCancellationDoNotRequestGridRecenter() throws {
        var project = Project.empty(name: "Queue viewport")
        let playing = Part(id: UUID(), name: "Playing", startTime: 0, endTime: 60)
        let queued = Part(id: UUID(), name: "Queued", startTime: 120, endTime: 180)
        project.songs[0].parts = [playing, queued]; project.songs[0].duration = 180
        let executor = CursorExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
        executor.transport.playing = true; executor.transport.position = 20
        executor.transport.regionId = playing.id
        show.send(.pause)
        let gridRequest = show.regionFocusRequest
        for subplay in [false, true] {
            executor.transport.subPlay.playing = subplay
            for target in [queued.id, nil] as [UUID?] {
                var result = executor.transport; result.queuedRegionId = target
                executor.regionCommandResult = result
                let listRequest = show.setlistFocusRequest
                show.focusRegion(queued.id)
                XCTAssertEqual(show.regionFocusRequest, gridRequest)
                XCTAssertNotEqual(show.setlistFocusRequest, listRequest)
                XCTAssertEqual(show.snapshot.transport.queuedRegionId, target)
                XCTAssertEqual(show.focusedRegion, target == nil ? nil : queued.id, "Removing the queued song must not leave it blue")
                XCTAssertEqual(show.snapshot.transport.subPlay.playing, subplay)
                XCTAssertEqual(show.snapshot.transport.position, 20, accuracy: 0.1)
            }
            show.focusRegion(playing.id)
            XCTAssertEqual(show.regionFocusRequest, gridRequest)
        }
        show.send(.stopAll)
        executor.regionCommandResult = nil
        show.focusRegion(queued.id)
        XCTAssertNotEqual(show.regionFocusRequest, gridRequest, "Stopped selection must still reveal the song")
    }
    @MainActor func testKeyboardSelectionPreparesAfterNaturalEndWithoutStartingPlayback() throws {
        var project = Project.empty(name: "Keyboard ready")
        let first = Part(id: UUID(), name: "First", startTime: 0, endTime: 10)
        let second = Part(id: UUID(), name: "Second", startTime: 10, endTime: 20)
        let third = Part(id: UUID(), name: "Third", startTime: 20, endTime: 30)
        project.songs[0].parts = [first, second, third]; project.songs[0].duration = 30
        let executor = CursorExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
        show.focusRegion(first.id); show.send(.play)
        show.stepRegion(1, commitAfterDelay: false); show.stepRegion(1, commitAfterDelay: false)
        XCTAssertEqual(show.focusedRegion, third.id); XCTAssertNil(show.snapshot.transport.queuedRegionId)
        XCTAssertEqual(show.snapshot.transport.regionId, first.id)
        executor.transport.position = 10; executor.transport.playing = false
        show.tick()
        XCTAssertEqual(show.focusedRegion, third.id)
        XCTAssertEqual(show.snapshot.transport.regionId, third.id)
        XCTAssertEqual(show.snapshot.transport.editPosition, 20)
        XCTAssertFalse(show.snapshot.transport.playing)
        show.send(.play)
        XCTAssertEqual(show.snapshot.transport.regionId, third.id)
        show.send(.stopAll)
    }
    @MainActor func testEnterUsesBrowsedSelectionAndCancelsAutoWithQueue() throws {
        var project = Project.empty(name: "Keyboard queue")
        let first = Part(id: UUID(), name: "First", startTime: 0, endTime: 10)
        let second = Part(id: UUID(), name: "Second", startTime: 10, endTime: 20)
        project.songs[0].parts = [first, second]; project.songs[0].duration = 20
        project.regionSetlist = RegionSetlist(); project.regionSetlist?.autoAdvance = true
        let executor = CursorExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
        show.focusRegion(first.id); show.send(.play); show.stepRegion(1, commitAfterDelay: false)
        var queued = executor.transport; queued.queuedRegionId = second.id; executor.regionCommandResult = queued
        XCTAssertTrue(show.activateSetlistSelection()); XCTAssertEqual(show.snapshot.transport.queuedRegionId, second.id)
        queued.queuedRegionId = nil; executor.regionCommandResult = queued
        XCTAssertTrue(show.activateSetlistSelection())
        XCTAssertNil(show.snapshot.transport.queuedRegionId); XCTAssertEqual(show.focusedRegion, second.id)
        XCTAssertFalse(show.regionSetlist.autoAdvance); XCTAssertTrue(show.snapshot.transport.playing)
        queued.queuedRegionId = second.id; executor.regionCommandResult = queued
        XCTAssertTrue(show.activateSetlistSelection()); XCTAssertEqual(show.snapshot.transport.queuedRegionId, second.id)
        show.send(.stopAll)
    }
    @MainActor func testBrowsingSetlistDuringPlaybackDoesNotRequestGridRecenter() async throws {
        var project = Project.empty(name: "Browse viewport")
        let first = Part(id: UUID(), name: "First", startTime: 0, endTime: 60)
        let second = Part(id: UUID(), name: "Second", startTime: 60, endTime: 120)
        project.songs[0].parts = [first, second]; project.songs[0].duration = 120
        let executor = CursorExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
        show.focusRegion(first.id)
        executor.transport.playing = true; executor.transport.regionId = first.id
        show.send(.pause)
        let gridRequest = show.regionFocusRequest, listRequest = show.setlistFocusRequest
        show.stepRegion(1)
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while show.setlistFocusRequest == listRequest && ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(show.focusedRegion, second.id)
        XCTAssertEqual(show.regionFocusRequest, gridRequest)
        XCTAssertNotEqual(show.setlistFocusRequest, listRequest)
        show.send(.stopAll)
    }
    @MainActor func testSelectingPlayingSongPreservesQueueForDesktopAndRemoteFocusAction() throws {
        var project = Project.empty(name: "Queue clicks")
        let parent = Part(id: UUID(), name: "Group", startTime: 10, endTime: 80)
        let child = Part(id: UUID(), name: "Playing", startTime: 30, endTime: 80, parentRegionID: parent.id)
        let queued = Part(id: UUID(), name: "Queued", startTime: 90, endTime: 100)
        project.songs[0].parts = [parent, child, queued]; project.songs[0].duration = 110
        project.regionSetlist = RegionSetlist(); project.regionSetlist?.autoAdvance = true
        let executor = CursorExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
        executor.transport.playing = true; executor.transport.position = 40
        executor.transport.regionId = parent.id; executor.transport.queuedRegionId = queued.id
        executor.transport.queueStartedAt = 20
        show.send(.pause)
        let commands = executor.regionCommands.count
        for id in [parent.id, child.id] {
            show.focusRegion(id)
            XCTAssertEqual(show.focusedRegion, id)
            XCTAssertEqual(show.snapshot.transport.queuedRegionId, queued.id)
            XCTAssertEqual(show.snapshot.transport.queueStartedAt, 20)
            XCTAssertTrue(show.regionSetlist.autoAdvance)
            XCTAssertEqual(executor.regionCommands.count, commands, "playing selection must not send a queue replacement")
        }
        show.send(.stopAll)
    }
    @MainActor func testQueueCancellationPublishesAutoOffWithoutReloadingMediaOrStoppingPlayback() throws {
        var project = Project.empty(name: "Cancel queue")
        let playing = Part(id: UUID(), name: "Playing", startTime: 0, endTime: 60)
        let queued = Part(id: UUID(), name: "Queued", startTime: 60, endTime: 120)
        project.songs[0].parts = [playing, queued]; project.songs[0].duration = 120
        project.regionSetlist = RegionSetlist(); project.regionSetlist?.autoAdvance = true
        let executor = CursorExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
        executor.transport.playing = true; executor.transport.position = 20
        executor.transport.regionId = playing.id; executor.transport.queuedRegionId = queued.id
        executor.transport.loop.enabled = true
        show.send(.pause)
        let loads = executor.loadCount, snapshots = executor.snapshotCount
        var cancelled = executor.transport; cancelled.queuedRegionId = nil
        executor.regionCommandResult = cancelled
        show.focusRegion(queued.id)
        XCTAssertEqual(executor.regionCommands.last, .queueRegion)
        XCTAssertNil(show.snapshot.transport.queuedRegionId)
        XCTAssertFalse(show.regionSetlist.autoAdvance, "Remote state and desktop Auto must reflect the engine's cancellation")
        XCTAssertTrue(show.hasUnsavedChanges, "Auto preference change must be saved")
        XCTAssertTrue(show.snapshot.transport.playing); XCTAssertTrue(show.snapshot.transport.loop.enabled)
        XCTAssertEqual(executor.loadCount, loads); XCTAssertEqual(executor.snapshotCount, snapshots)
        show.send(.stopAll)
    }
    @MainActor func testNormalMarkerPrefixesCreateSectionTypesAndPersistWithoutPrefixes() throws {
        var project = Project.empty(name: "Typed cues")
        let region = Part(id: UUID(), name: "Song", startTime: 10, endTime: 60)
        project.songs[0].parts = [region]
        let show = try ShowController(executor: CursorExecutor(), persistence: MemoryProjectStore(), initialProject: project)
        for (index, name) in ["Ordinary marker with a longer name", "$verse", "*1 intro", "*outro"].enumerated() {
            show.setMarker(TimelineMarker(id: UUID(), name: name, position: 12 + Double(index) * 5, color: 0))
        }
        let song = try XCTUnwrap(show.current)
        XCTAssertEqual(song.sectionMarkers(in: region).map(\.name), ["VERSE", "INTRO", "OUTRO"])
        XCTAssertEqual(song.multiLoopMarkers(in: region).map(\.name), ["INTRO", "OUTRO"])
        XCTAssertTrue(song.markers!.contains { $0.name == "Ordinary marker with a longer name" && !$0.isSection })
        let restored = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(show.snapshot.project)).songs[0]
        XCTAssertEqual(restored.multiLoopMarkers(in: region).map(\.markerEditorName), ["*INTRO", "*OUTRO"])
        XCTAssertEqual(restored.sectionMarkers(in: region).first?.markerEditorName, "$VERSE")
        let outside = UUID()
        show.setMarker(TimelineMarker(id: outside, name: "*Outside", position: 5, color: 0))
        XCTAssertFalse(show.current!.markers!.contains { $0.id == outside })
        XCTAssertEqual(show.modalNotice, "Section markers can only be created inside a song.")
    }
    @MainActor func testDuplicateMarkerCreationIsRejectedBeforeEditingAndAtCommit() throws {
        var project = Project.empty(name: "Duplicate markers")
        var marker = TimelineMarker(id: UUID(), name: "Verse", position: 10, color: 0x51ef93)
        project.songs[0].markers = [marker]
        let executor = CursorExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
        XCTAssertFalse(show.canCreateMarker(at: 10))
        XCTAssertEqual(show.modalNotice, "A marker already exists at this position.")
        XCTAssertEqual(show.message, "", "duplicate warnings belong only to the modal")
        var duplicate = marker; duplicate.id = UUID()
        show.setMarker(duplicate)
        XCTAssertEqual(show.current?.markers?.count, 1)
        XCTAssertFalse(show.hasUnsavedChanges)
        marker.name = "Chorus"; show.setMarker(marker)
        XCTAssertEqual(show.current?.markers?.first?.name, "Chorus")
        XCTAssertTrue(show.canCreateMarker(at: 11))
        XCTAssertFalse(show.canCreateMarker(at: 10, tempo: true), "tempo and normal markers cannot share a position")
    }
    @MainActor func testEveryMarkerKindBlocksCreationAtItsPosition() throws {
        let kinds = [
            TimelineMarker(id: UUID(), name: "Cue", position: 10, color: 0),
            TimelineMarker(id: UUID(), name: "$Verse", position: 10, color: 0),
            TimelineMarker(id: UUID(), name: "*Loop", position: 10, color: 0),
            TimelineMarker(id: UUID(), name: "TEMPO", position: 10, color: 0,
                           tempoBPM: 120, tempoBeats: 4, tempoUnit: 4)
        ]
        for var existing in kinds {
            existing.applySectionPrefix()
            for candidate in kinds {
                var project = Project.empty(name: "Occupied marker position")
                project.songs[0].parts = [Part(id: UUID(), name: "Song", startTime: 0, endTime: 60)]
                project.songs[0].markers = [existing]
                let executor = CursorExecutor()
                let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
                let before = show.current?.markers
                let engineBefore = executor.project.songs[0].markers
                XCTAssertFalse(show.canCreateMarker(at: 10, tempo: candidate.isTempo))
                // Recheck at commit too: the form may have opened before the
                // position became occupied, with minor floating-point drift.
                var duplicate = candidate
                duplicate.id = UUID(); duplicate.position += 0.0000005
                show.setMarker(duplicate)
                XCTAssertEqual(show.current?.markers, before)
                XCTAssertEqual(executor.project.songs[0].markers, engineBefore)
                XCTAssertFalse(show.hasUnsavedChanges)
                XCTAssertEqual(show.modalNotice, "A marker already exists at this position.")
                XCTAssertTrue(show.canCreateMarker(at: 11, tempo: candidate.isTempo))
            }
        }
    }
    @MainActor func testCreatingTempoDoesNotGenerateAnotherMarkerAtOccupiedOrigin() throws {
        for name in ["Start", "$Verse", "*Loop"] {
            var project = Project.empty(name: "Occupied origin")
            project.songs[0].parts = [Part(id: UUID(), name: "Song", startTime: 0, endTime: 60)]
            var origin = TimelineMarker(id: UUID(), name: name, position: 0, color: 0)
            origin.applySectionPrefix()
            project.songs[0].markers = [origin]
            let executor = CursorExecutor()
            let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
            let tempo = TimelineMarker(id: UUID(), name: "TEMPO", position: 10, color: 0,
                                       tempoBPM: 120, tempoBeats: 4, tempoUnit: 4)
            show.setMarker(tempo)
            let markers = try XCTUnwrap(show.current?.markers)
            XCTAssertEqual(markers.count, 2)
            XCTAssertEqual(markers.filter { abs($0.position) < 0.000001 }.map(\.id), [origin.id])
            XCTAssertTrue(markers.contains { $0.id == tempo.id })
            XCTAssertEqual(executor.project.songs[0].markers?.count, 2)
            XCTAssertTrue(show.hasUnsavedChanges)
        }
    }
    @MainActor func testTempoButtonsEditMarkerUnderGreenCursorAndPreserveOtherTiming() throws {
        var project = Project.empty(name: "Tempo buttons")
        let first = TimelineMarker(id: UUID(), name: "A", position: 10, color: 0x999999, tempoBPM: 90, tempoBeats: 3, tempoUnit: 4)
        let second = TimelineMarker(id: UUID(), name: "B", position: 20, color: 0x999999, tempoBPM: 140, tempoBeats: 7, tempoUnit: 8)
        project.songs[0].markers = [second, first]
        let executor = CursorExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
        let loads = executor.loadCount
        show.send(.editSeek, value: 10)
        show.adjustTempo(1)
        XCTAssertEqual(show.current?.activeTempoMarker(at: 10)?.tempoBPM, 91)
        XCTAssertEqual(show.current?.activeTempoMarker(at: 19)?.tempoBeats, 3)
        XCTAssertEqual(show.current?.activeTempoMarker(at: 20), second)
        XCTAssertEqual(show.current?.bpm, 120)
        show.send(.editSeek, value: 25)
        show.adjustTempo(-1)
        XCTAssertEqual(show.current?.activeTempoMarker(at: 25)?.tempoBPM, 139)
        XCTAssertEqual(show.current?.activeTempoMarker(at: 25)?.tempoUnit, 8)
        show.adjustTempo(1000)
        XCTAssertEqual(show.current?.activeTempoMarker(at: 25)?.tempoBPM, 600)
        show.adjustTempo(-1000)
        XCTAssertEqual(show.current?.activeTempoMarker(at: 25)?.tempoBPM, 60)
        show.send(.editSeek, value: 5)
        show.adjustTempo(1)
        XCTAssertEqual(show.current?.bpm, 120)
        XCTAssertEqual(show.current?.activeTempoMarker(at: 5)?.tempoBPM, 121)
        XCTAssertEqual(show.current?.activeTempoMarker(at: 25)?.tempoBPM, 60)
        XCTAssertEqual(executor.loadCount, loads, "tempo edits must not reload the project")
    }

    @MainActor func testMarkerUpdatesAreIncrementalAndRefreshAudioOnlyForRelativeTempo() throws {
        for mode in ProjectTimebase.allCases {
            var project = Project.empty(name: "Markers")
            project.songs[0].timeSettings = ProjectTimeSettings(); project.songs[0].timeSettings?.timebase = mode
            let executor = CursorExecutor()
            let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
            let reads = executor.snapshotCount, loads = executor.loadCount
            let transport = show.snapshot.transport
            var audioRevisions: [UInt64] = []; show.audioUpdate = { _,revision in audioRevisions.append(revision) }
            let marker = TimelineMarker(id: UUID(), name: "Entry", position: 20, color: 0x51ef93)
            show.setMarker(marker); XCTAssertEqual(audioRevisions, [0])
            var tempo = TimelineMarker(id: UUID(), name: "TEMPO", position: 340, color: 0x999999, tempoBPM: 180, tempoBeats: 3, tempoUnit: 8)
            show.setMarker(tempo)
            XCTAssertEqual(show.current?.markers?.first?.position, 0)
            tempo.tempoPlaybackRate = show.current?.markers?.first(where: { $0.id == tempo.id })?.tempoPlaybackRate
            XCTAssertEqual(show.current?.markers?.filter { $0.position > 0 }, [marker, tempo]); XCTAssertEqual(show.current?.duration, 340)
            tempo.tempoBPM = 90; show.setMarker(tempo)
            show.deleteManualMarker(tempo.id)
            XCTAssertEqual(audioRevisions, [0, 1, 2, 3])
            XCTAssertEqual(show.current?.markers?.filter { $0.position > 0 }, [marker])
            XCTAssertEqual(executor.snapshotCount, reads); XCTAssertEqual(executor.loadCount, loads)
            XCTAssertEqual(show.snapshot.transport, transport)
            XCTAssertTrue(show.hasUnsavedChanges)
        }
    }
    @MainActor func testTimebaseSwitchRefreshesTempoPlaybackWithoutReloadingProjectOrMovingCursor() throws {
        var project = Project.empty(name: "Timebase switch")
        project.songs[0].timeSettings = .legacy
        project.songs[0].markers = [TimelineMarker(id: UUID(), name: "TEMPO", position: 8, color: 0x999999, tempoBPM: 180)]
        var track = Track(id: UUID(), name: "Audio", role: .keys)
        let clip = AudioClip(id: UUID(), name: "Audio", startTime: 4, duration: 20, sourceOffset: 2, playbackRate: 1.25)
        track.clips = [clip]; project.songs[0].tracks = [track]
        let executor = CursorExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
        show.send(.editSeek, value: 12)
        let reads = executor.snapshotCount, loads = executor.loadCount, transport = show.snapshot.transport
        var revisions: [UInt64] = []; show.audioUpdate = { _,revision in revisions.append(revision) }
        var settings = ProjectTimeSettings(); settings.timebase = .relative
        XCTAssertTrue(show.configureProjectTime(bpm: 120, beats: 4, unit: 4, settings: settings))
        XCTAssertEqual(show.current?.tempoAudioSegments(clip).map(\.audioRate), [1.25])
        settings.timebase = .free
        XCTAssertTrue(show.configureProjectTime(bpm: 120, beats: 4, unit: 4, settings: settings))
        XCTAssertEqual(show.current?.tempoAudioSegments(clip).map(\.audioRate), [1.25])
        XCTAssertEqual(show.current?.tempoAudioSegments(clip).first?.sourceOffset, clip.sourceOffset)
        settings.divisions = 0
        XCTAssertTrue(show.configureProjectTime(bpm: 120, beats: 4, unit: 4, settings: settings))
        XCTAssertEqual(revisions, [1, 2, 2], "switching timebase updates voices, while a grid-only edit keeps them")
        XCTAssertEqual(show.current?.tracks, [track]); XCTAssertEqual(show.snapshot.transport, transport)
        XCTAssertEqual(executor.snapshotCount, reads); XCTAssertEqual(executor.loadCount, loads)
        XCTAssertEqual(show.snapshot.project, executor.project)
    }
    @MainActor func testLocalRelativeAndFreeMarkersRefreshOnlyAudioAffectedByTheirBoundaries() throws {
        let executor = CursorExecutor()
        var project = Project.empty(name: "Local timebase"); project.songs[0].timeSettings = .legacy
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
        let reads = executor.snapshotCount, loads = executor.loadCount, transport = show.snapshot.transport
        var revisions: [UInt64] = []; show.audioUpdate = { _,revision in revisions.append(revision) }
        let relative = TimelineMarker(id: UUID(), name: "TEMPO", position: 8, color: 0x999999, tempoBPM: 180, tempoTimebase: .relative)
        var free = TimelineMarker(id: UUID(), name: "TEMPO", position: 16, color: 0x999999, tempoBPM: 60, tempoTimebase: .free)
        show.setMarker(relative); show.setMarker(free)
        free.position = 12; show.setMarker(free)
        show.deleteManualMarker(relative.id); show.deleteManualMarker(free.id)
        var global = TimelineMarker(id: UUID(), name: "TEMPO", position: 20, color: 0x999999, tempoBPM: 180, tempoTimebase: .global)
        show.setMarker(global)
        var settings = ProjectTimeSettings(); settings.timebase = .relative
        XCTAssertTrue(show.configureProjectTime(bpm: 120, beats: 4, unit: 4, settings: settings))
        global.tempoTimebase = .free; show.setMarker(global)
        settings.timebase = .free
        XCTAssertTrue(show.configureProjectTime(bpm: 120, beats: 4, unit: 4, settings: settings))
        XCTAssertEqual(revisions, [1, 2, 3, 4, 5, 6, 7, 8, 9])
        XCTAssertEqual(executor.snapshotCount, reads); XCTAssertEqual(executor.loadCount, loads)
        XCTAssertEqual(show.snapshot.transport, transport)
        XCTAssertEqual(show.snapshot.project, executor.project)
    }
    @MainActor func testProjectionWindowActionsAvoidAudioAndProjectReload() throws {
        let executor = CursorExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: .empty(name: "Window actions"))
        show.performAction(.normalizeItems); XCTAssertEqual(show.normalizeItemsRequest, 1)
        show.performAction(.reRenderItems); XCTAssertEqual(show.itemProcessingRequest?.action, .reRenderItems)
        let firstRequest = show.itemProcessingRequest?.id
        show.performAction(.reRenderItems); XCTAssertNotEqual(show.itemProcessingRequest?.id, firstRequest)
        show.performAction(.unifyAudioItems); XCTAssertEqual(show.itemProcessingRequest?.action, .unifyAudioItems)
        show.performAction(.createTempoMarker); XCTAssertEqual(show.tempoMarkerRequest, 1)
        var videoVisible = false, teleprompterVisible = false, tracksVisible = true, setlistVisible = true, barVisible = false, audioUpdates = 0
        show.toggleVideoWindow = { videoVisible.toggle() }
        show.toggleTeleprompterWindow = { teleprompterVisible.toggle() }
        show.toggleTracksPanel = { tracksVisible.toggle() }
        show.toggleBarMixerPanel = { barVisible.toggle() }
        show.toggleSetlistPanel = { setlistVisible.toggle() }
        show.audioUpdate = { _,_ in audioUpdates += 1 }
        let loads = executor.loadCount, snapshots = executor.snapshotCount
        for action in [DAWAction.toggleVideo, .toggleTeleprompter, .toggleTracks, .toggleSetlist, .toggleBarMixer] { show.performAction(action) }
        XCTAssertTrue(videoVisible); XCTAssertTrue(teleprompterVisible); XCTAssertTrue(barVisible)
        XCTAssertFalse(tracksVisible); XCTAssertFalse(setlistVisible)
        for action in [DAWAction.toggleVideo, .toggleTeleprompter, .toggleTracks, .toggleSetlist, .toggleBarMixer] { show.performAction(action) }
        XCTAssertFalse(videoVisible); XCTAssertFalse(teleprompterVisible); XCTAssertFalse(barVisible)
        XCTAssertTrue(tracksVisible); XCTAssertTrue(setlistVisible)
        XCTAssertEqual(executor.loadCount, loads); XCTAssertEqual(executor.snapshotCount, snapshots)
        XCTAssertEqual(audioUpdates, 0); XCTAssertFalse(show.hasUnsavedChanges)
    }
    @MainActor func testNavigationMovesGreenCursorOnePointAtATimeWithoutReloadingOrInterruptingPlayback() throws {
        var project = Project.empty(name: "Navigation")
        let first = Part(id: UUID(), name: "First", startTime: 30, endTime: 50)
        let special = Part(id: UUID(), name: "Special", startTime: 70, endTime: 110)
        let child = Part(id: UUID(), name: "Child", startTime: 80, endTime: 90, parentRegionID: special.id)
        project.songs[0].parts = [special, child, first]
        project.songs[0].markers = [TimelineMarker(id: UUID(), name: "Child", position: 80, color: 0x54ff93, unifiedRegionID: special.id, sourceRegionID: child.id),
                                    TimelineMarker(id: UUID(), name: "Tempo", position: 40, color: 0x999999, tempoBPM: 120),
                                    TimelineMarker(id: UUID(), name: "Tempo after last marker", position: 200, color: 0x999999, tempoBPM: 130),
                                    TimelineMarker(id: UUID(), name: "Same point", position: 50, color: 0x54ff93),
                                    TimelineMarker(id: UUID(), name: "Last", position: 140, color: 0x54ff93)]
        project.songs[0].duration = 400
        let executor = CursorExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
        let loads = executor.loadCount, snapshots = executor.snapshotCount
        for expected in [30.0, 50, 70, 80, 110, 140] {
            show.performAction(.nextTimelinePoint)
            XCTAssertEqual(show.snapshot.transport.editPosition, expected)
            XCTAssertEqual(show.navigationFocusPosition, expected)
        }
        show.performAction(.nextTimelinePoint)
        XCTAssertEqual(show.snapshot.transport.editPosition, 140, "reaching the last point does not wrap")
        for expected in [110.0, 80, 70, 50, 30] {
            show.performAction(.previousTimelinePoint)
            XCTAssertEqual(show.snapshot.transport.editPosition, expected)
        }
        show.performAction(.projectStart); XCTAssertEqual(show.snapshot.transport.editPosition, 0)
        show.performAction(.nextRegion); XCTAssertEqual(show.snapshot.transport.editPosition, 30)
        show.performAction(.nextRegion); XCTAssertEqual(show.snapshot.transport.editPosition, 70, "unified children are markers rather than additional region bands")
        show.performAction(.previousRegion); XCTAssertEqual(show.snapshot.transport.editPosition, 30)
        show.performAction(.projectEnd); XCTAssertEqual(show.snapshot.transport.editPosition, 200, "The final tempo marker counts toward the project end")
        show.send(.editSeek, value: 32); XCTAssertNil(show.navigationFocusPosition)
        show.send(.play); executor.transport.queuedRegionId = special.id
        show.performAction(.projectEnd)
        XCTAssertTrue(show.snapshot.transport.playing)
        XCTAssertEqual(show.snapshot.transport.editPosition, 200)
        XCTAssertLessThan(show.snapshot.transport.position, 50)
        XCTAssertEqual(show.snapshot.transport.queuedRegionId, special.id)
        XCTAssertEqual(executor.loadCount, loads); XCTAssertEqual(executor.snapshotCount, snapshots)
        XCTAssertFalse(show.hasUnsavedChanges)
        show.send(.stopAll)
    }
    func testProjectEndFollowsTheLastMarkerRegionOrLooseItem() {
        var song = Project.empty(name: "End").songs[0]
        song.duration = 900
        song.tracks = []
        song.parts = []
        song.markers = []
        func end() -> Double? { TimelineNavigationPoints(song: song).target(for: .projectEnd, position: 0) }
        XCTAssertEqual(end(), 0)
        song.parts = [Part(id: UUID(), name: "Final", startTime: 10, endTime: 37.75)]
        XCTAssertEqual(end(), 37.75)
        song.markers = [TimelineMarker(id: UUID(), name: "Outro", position: 51.5, color: 0xffffff)]
        XCTAssertEqual(end(), 51.5)
        var track = Track(id: UUID(), name: "Guide", role: .keys)
        track.clips = [AudioClip(id: UUID(), name: "Tail", startTime: 94.5, duration: 6.75)]
        song.tracks.append(track)
        XCTAssertEqual(end(), 101.25)
        song.duration = 12
        XCTAssertEqual(end(), 101.25)
    }

    @MainActor func testGridPlaySelectsPlayingRegionWithoutSeekingQueueingOrReloading() throws {
        var project = Project.empty(name: "Grid play")
        let first = Part(id: UUID(), name: "First", startTime: 30, endTime: 40)
        let second = Part(id: UUID(), name: "Second", startTime: 70, endTime: 90)
        project.songs[0].parts = [first, second]; project.songs[0].duration = 100
        let executor = CursorExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
        show.focusRegion(first.id)
        executor.regionCommands.removeAll()
        let loads = executor.loadCount, snapshots = executor.snapshotCount
        show.send(.editSeek, value: 75)
        XCTAssertEqual(show.focusedRegion, second.id, "positioning the editing cursor must select the song before Play")
        let request = show.setlistFocusRequest
        show.send(.play)
        XCTAssertEqual(show.focusedRegion, second.id)
        XCTAssertNotEqual(show.setlistFocusRequest, request)
        XCTAssertEqual(show.snapshot.transport.position, 75)
        XCTAssertEqual(show.snapshot.transport.editPosition, 75)
        XCTAssertTrue(executor.regionCommands.isEmpty)
        XCTAssertEqual(executor.loadCount, loads); XCTAssertEqual(executor.snapshotCount, snapshots)
        XCTAssertFalse(show.hasUnsavedChanges)
        show.stepRegion(-1, commitAfterDelay: false)
        show.tick(); show.send(.subPlay)
        XCTAssertEqual(show.focusedRegion, first.id, "ticks and subplay must preserve browsing selection")
        show.send(.stopAll)
        show.send(.editSeek, value: 50); show.send(.play)
        XCTAssertNil(show.focusedRegion, "playing a gap clears the selected song")
        show.send(.stopAll)
    }

    @MainActor func testEditingCursorSelectsImmediatelyDuringPlaybackWithoutMovingPlaybackOrQueue() throws {
        var project = Project.empty(name: "Editing while playing")
        let first = Part(id: UUID(), name: "First", startTime: 30, endTime: 40)
        let second = Part(id: UUID(), name: "Second", startTime: 70, endTime: 90)
        project.songs[0].parts = [first, second]; project.songs[0].duration = 100
        let executor = CursorExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
        show.send(.editSeek, value: 32); show.send(.play)
        executor.transport.queuedRegionId = second.id
        let loads = executor.loadCount, snapshots = executor.snapshotCount
        let gridRequest = show.regionFocusRequest
        show.send(.editSeek, value: 75)
        XCTAssertEqual(show.focusedRegion, second.id)
        XCTAssertEqual(show.snapshot.transport.editPosition, 75)
        XCTAssertEqual(show.snapshot.transport.regionId, first.id)
        XCTAssertEqual(show.snapshot.transport.queuedRegionId, second.id)
        XCTAssertLessThan(show.snapshot.transport.position, 40, "green cursor movement must not seek the running purple cursor")
        XCTAssertTrue(show.snapshot.transport.playing)
        XCTAssertEqual(show.regionFocusRequest, gridRequest, "revealing the setlist row must not recenter the grid away from the clicked point")
        let request = show.setlistFocusRequest
        show.send(.editSeek, value: 76)
        XCTAssertEqual(show.setlistFocusRequest, request, "movement within the same song must not repeatedly rebuild or scroll the setlist")
        XCTAssertTrue(executor.regionCommands.isEmpty)
        XCTAssertEqual(executor.loadCount, loads); XCTAssertEqual(executor.snapshotCount, snapshots)
        XCTAssertFalse(show.hasUnsavedChanges)
        show.send(.stopAll)
    }

    @MainActor func testGridPlayRevealsUnifiedChildAndSwitchesOnlyAnUnrelatedPlaylist() throws {
        var project = Project.empty(name: "Drawer play")
        let outside = Part(id: UUID(), name: "Outside", startTime: 0, endTime: 10)
        let root = Part(id: UUID(), name: "Special", startTime: 30, endTime: 90)
        let first = Part(id: UUID(), name: "First", startTime: 30, endTime: 65, parentRegionID: root.id)
        let second = Part(id: UUID(), name: "Second", startTime: 60, endTime: 90, parentRegionID: root.id)
        project.songs[0].parts = [outside, root, first, second]; project.songs[0].duration = 100
        let playlist = RegionPlaylist(id: UUID(), name: "Concert", songId: project.songs[0].id, regionIds: [root.id])
        project.regionSetlist = RegionSetlist(playlists: [playlist], selectedId: playlist.id)
        let executor = CursorExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
        let loads = executor.loadCount, snapshots = executor.snapshotCount
        show.send(.editSeek, value: 70)
        XCTAssertEqual(show.focusedRegion, second.id, "editing cursor must reveal the unified child before Play")
        show.send(.play)
        XCTAssertEqual(show.focusedRegion, second.id)
        XCTAssertEqual(show.selectedRegionPlaylist?.id, playlist.id)
        XCTAssertEqual(show.snapshot.transport.regionId, root.id)
        XCTAssertFalse(show.hasUnsavedChanges)
        show.send(.stopAll); show.send(.editSeek, value: 5)
        XCTAssertEqual(show.focusedRegion, outside.id)
        XCTAssertNil(show.selectedRegionPlaylist, "a cursor selection outside the playlist must already be visible in All Regions")
        show.send(.play)
        XCTAssertEqual(show.focusedRegion, outside.id)
        XCTAssertNil(show.selectedRegionPlaylist)
        XCTAssertEqual(show.regionSetlist.playlists, [playlist])
        XCTAssertEqual(show.snapshot.transport.position, 5)
        XCTAssertTrue(executor.regionCommands.isEmpty)
        XCTAssertEqual(executor.loadCount, loads); XCTAssertEqual(executor.snapshotCount, snapshots)
        show.send(.stopAll)
    }

    @MainActor func testTunerKeyboardAndMIDIStopAtTransportBoundary() throws {
        var project = Project.empty(name: "Tuner")
        let track = Track(id: UUID(), name: "Keys", role: .keys)
        let part = Part(id: UUID(), name: "Song", startTime: 0, endTime: 15)
        project.songs[0].tracks.append(track)
        project.songs[0].parts = [part]
        let executor = CursorExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
        show.focusRegion(part.id)
        let key = ControlInput(kind: "keyboard", label: "F8", key: 100, modifiers: 0)
        let cc = ControlInput(kind: "midi", label: "CC77", channel: 2, status: 0xb0, number: 77)
        var bindings = DAWActionBindings()
        XCTAssertTrue(bindings.setInput(key, action: .tunerUp, kind: "keyboard"))
        XCTAssertTrue(bindings.setInput(cc, action: .tunerDown, kind: "midi"))
        let up = try XCTUnwrap(bindings.matching(key)), down = try XCTUnwrap(bindings.matching(cc))
        show.performAction(up)
        XCTAssertEqual(show.pitchRegion?.semitones, 1)
        show.performAction(down, midiValue: 127)
        XCTAssertEqual(show.pitchRegion?.semitones, 0)
        show.setRegionPitch(part.id, semitones: 3, tracks: [track.id, UUID()], groups: [UUID()])
        XCTAssertEqual(show.pitchRegion?.pitchTrackIDs, [track.id])
        XCTAssertEqual(show.pitchRegion?.pitchGroupIDs, [])
        show.send(.play)
        let revision = show.projectRevision
        show.performAction(up)
        show.performAction(down, midiValue: 127)
        show.setRegionPitch(part.id, semitones: 9, tracks: [], groups: [])
        show.undo()
        XCTAssertEqual(show.projectRevision, revision)
        XCTAssertEqual(show.pitchRegion?.semitones, 3)
        executor.transport.playing = false; executor.transport.subPlay.playing = true
        show.send(.ignoreNext)
        XCTAssertFalse(show.tunerInputAllowed)
        show.performAction(up)
        XCTAssertEqual(show.projectRevision, revision)
        executor.transport.subPlay.playing = false
        show.send(.stopAll)
        show.performAction(down, midiValue: 127)
        XCTAssertEqual(show.pitchRegion?.semitones, 2)
        show.performAction(up)
        XCTAssertEqual(show.pitchRegion?.semitones, 3)
        var saved = show.snapshot.project
        saved.deleteTracks([track.id])
        let reopened = try ProjectDocumentCodec.decode(ProjectDocumentCodec.encode(saved))
        XCTAssertEqual(reopened.songs[0].parts[0].pitchTrackIDs, [])
    }

    @MainActor func testSpecialSelectionUsesFirstChildPitchAndPlaybackUsesCurrentChild() throws {
        var project = Project.empty(name: "Pitch display")
        let group = Part(id: UUID(), name: "Special", startTime: 0, endTime: 30)
        let first = Part(id: UUID(), name: "First", startTime: 0, endTime: 20, parentRegionID: group.id, pitchSemitones: 4)
        let last = Part(id: UUID(), name: "Last", startTime: 15, endTime: 30, parentRegionID: group.id, pitchSemitones: -2)
        project.songs[0].parts = [group, last, first]
        let executor = CursorExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
        show.focusRegion(group.id)
        XCTAssertEqual(show.pitchRegion?.id, first.id); XCTAssertEqual(show.pitchRegion?.semitones, 4)
        show.focusRegion(last.id)
        XCTAssertEqual(show.pitchRegion?.semitones, -2)
        executor.transport.playing = true; executor.transport.position = 18; executor.transport.regionId = group.id
        show.send(.ignoreNext)
        XCTAssertEqual(show.pitchRegion?.id, last.id)
    }

    @MainActor func testStopPublishesOnlyFinalAudioState() throws {
        let executor = CursorExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: .empty(name: "Transport"))
        var renderedStates: [Bool] = []
        show.audioUpdate = { snapshot, _ in renderedStates.append(snapshot.transport.playing) }
        show.send(.play)
        XCTAssertEqual(renderedStates, [true])
        renderedStates.removeAll()
        show.send(.stop)
        XCTAssertEqual(renderedStates, [false], "Stop must not schedule a redundant playing update before stopping")
        XCTAssertFalse(show.isPlaying)
    }

    @MainActor func testReopeningRemembersEditingCursorWithoutSavingOrAutoplay() throws {
        let suite = "jaras-test-cursor-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let project = Project.empty(name: "One")
        let executor = CursorExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project, cursorMemory: ProjectCursorMemory(preferences: defaults))
        show.send(.editSeek, value: 42.125)
        XCTAssertFalse(show.hasUnsavedChanges, "navigation is local workspace state")
        show.send(.play)
        executor.advance(12)
        show.tick()
        show.send(.stop)
        let reopened = try ShowController(executor: CursorExecutor(), persistence: MemoryProjectStore(), initialProject: project, cursorMemory: ProjectCursorMemory(preferences: defaults))
        XCTAssertEqual(reopened.snapshot.transport.editPosition, 42.125)
        XCTAssertEqual(reopened.snapshot.transport.position, 42.125)
        XCTAssertEqual(reopened.restoredCursorPosition, 42.125)
        XCTAssertFalse(reopened.isPlaying)
        let other = Project.empty(name: "Two")
        try reopened.replaceProject(other)
        XCTAssertEqual(reopened.snapshot.transport.position, 0)
        reopened.send(.editSeek, value: 17)
        try reopened.replaceProject(project)
        XCTAssertEqual(reopened.snapshot.transport.position, 42.125)
        try reopened.replaceProject(other)
        XCTAssertEqual(reopened.snapshot.transport.position, 17)
    }
    @MainActor func testSaveStoresCursorInEncryptedDocumentAndReopensWithoutLocalPreferences() async throws {
        let store = MemoryProjectStore()
        let executor = CursorExecutor()
        let show = try ShowController(executor: executor, persistence: store, initialProject: .empty(name: "Portable cursor"))
        show.send(.editSeek, value: 42.125)
        XCTAssertTrue(show.needsSave, "Moving only the editing needle must enable Save")
        XCTAssertFalse(show.hasUnsavedChanges, "Cursor navigation alone does not require a content-save prompt on close")
        show.send(.play); executor.advance(12); show.tick()
        try await show.flushProject()
        XCTAssertFalse(show.needsSave)
        let stored = await store.load()
        let saved = try XCTUnwrap(stored)
        let decoded = try ProjectDocumentCodec.decode(ProjectDocumentCodec.encode(saved))
        XCTAssertEqual(decoded.savedCursor?.position, 42.125, "Save preserves the editing needle, not the advancing playback needle")
        let reopened = try ShowController(executor: CursorExecutor(), persistence: store, initialProject: decoded)
        XCTAssertFalse(reopened.needsSave)
        XCTAssertEqual(reopened.snapshot.transport.editPosition, 42.125)
        XCTAssertEqual(reopened.snapshot.transport.position, 42.125)
        XCTAssertEqual(reopened.restoredCursorPosition, 42.125)
        XCTAssertFalse(reopened.isPlaying)
        reopened.send(.editSeek, value: 60)
        XCTAssertTrue(reopened.needsSave)
        try await reopened.flushProject()
        XCTAssertFalse(reopened.needsSave)
        show.send(.stopAll)
        try await show.flushProject()
        let storedAgain = await store.load()
        let savedAgain = try XCTUnwrap(storedAgain)
        XCTAssertEqual(savedAgain.savedCursor?.position, 42.125, "Every save captures the current needle even without a content edit")
    }
    @MainActor func testDocumentCursorWinsOverLocalNavigationAndIsRestoredAfterSwitchingProjects() throws {
        let suite = "catlive-saved-cursor-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let memory = ProjectCursorMemory(preferences: defaults)
        var project = Project.empty(name: "Saved cursor")
        project.savedCursor = SavedProjectCursor(songID: project.songs[0].id, position: 65.25)
        memory.remember(project: project.id, songID: project.songs[0].id, position: 0)
        let show = try ShowController(executor: CursorExecutor(), persistence: MemoryProjectStore(), initialProject: project, cursorMemory: memory)
        XCTAssertEqual(show.snapshot.transport.position, 65.25)
        show.send(.editSeek, value: 7)
        try show.replaceProject(.empty(name: "Other"))
        try show.replaceProject(project)
        XCTAssertEqual(show.snapshot.transport.position, 65.25)
        XCTAssertFalse(show.hasUnsavedChanges)
        project.savedCursor = SavedProjectCursor(songID: project.songs[0].id, position: project.songs[0].duration + 90)
        try show.replaceProject(project)
        XCTAssertEqual(show.snapshot.transport.position, project.songs[0].duration + 90)
    }
    @MainActor func testSavedCursorKeepsEmptyTimelinePositionAndIgnoresInvalidPosition() throws {
        let suite = "jaras-test-cursor-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let memory = ProjectCursorMemory(preferences: defaults)
        let project = Project.empty(name: "Shortened")
        memory.remember(project: project.id, songID: project.songs[0].id, position: project.songs[0].duration + 90)
        memory.remember(project: project.id, songID: project.songs[0].id, position: .nan)
        let show = try ShowController(executor: CursorExecutor(), persistence: MemoryProjectStore(), initialProject: project, cursorMemory: memory)
        XCTAssertEqual(show.snapshot.transport.position, project.songs[0].duration + 90)
        XCTAssertFalse(show.isPlaying)
    }
}


extension ProjectCursorTests {
    @MainActor func testCursorNavigationPersistsWithoutChangingInterfaceDefaults() async throws {
        let project = UUID(), song = UUID()
        let key = "jaras.projectCursor." + project.uuidString
        let domain = "com.hookdeveloper.catlive.project-cursors"
        let legacy: [String: Any] = ["song": song.uuidString, "position": 12.5]
        UserDefaults.standard.set(legacy, forKey: key)
        defer {
            UserDefaults.standard.removeObject(forKey: key)
            CFPreferencesSetAppValue(key as CFString, nil, domain as CFString)
            CFPreferencesAppSynchronize(domain as CFString)
        }
        let memory = ProjectCursorMemory()
        XCTAssertEqual(memory.cursor(for: project)?.position, 12.5, "Existing cursor positions must migrate")
        for position in [22.0, 31.5, 46.25] { memory.remember(project: project, songID: song, position: position) }
        XCTAssertEqual(ProjectCursorMemory().cursor(for: project)?.position, 46.25,
                       "Switching workspaces must see the cursor before disk persistence completes")
        XCTAssertEqual(UserDefaults.standard.dictionary(forKey: key)?["position"] as? Double, 12.5,
                       "Moving the cursor must not invalidate standard interface preferences")
        await ProjectCursorMemory.flushPendingWrites()
        let stored = CFPreferencesCopyAppValue(key as CFString, domain as CFString) as? [String: Any]
        XCTAssertEqual(stored?["position"] as? Double, 46.25, "Latest cursor must survive relaunch")
        XCTAssertEqual(stored?["song"] as? String, song.uuidString)
    }

    @MainActor func testPlaybackAndZoomPresentationReadsNeverDirtyOrReloadProject() throws {
        var project = Project.empty(name: "Dirty-state boundary")
        let region = Part(id: UUID(), name: "Song", startTime: 0, endTime: 120)
        project.songs[0].parts = [region]
        project.songs[0].duration = 120
        project.savedCursor = SavedProjectCursor(songID: project.songs[0].id, position: 4)
        let executor = CursorExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
        let initialSnapshots = executor.snapshotCount, initialLoads = executor.loadCount
        let initialProject = show.snapshot.project
        let initialRevision = show.projectRevision
        XCTAssertFalse(show.hasUnsavedChanges)
        XCTAssertFalse(show.needsSave)
        show.send(.play)
        defer { show.send(.stopAll) }
        for frame in 0..<300 {
            executor.advance(1.0 / 30)
            show.tick()
            if frame == 100 { show.selectTimelineRegion(region.id) }
            // The grid reads these anchors and the shared static presentation
            // while wheel/native drawing updates its separate viewport state.
            // None may serialize, reload or mutate the document.
            for _ in 0..<8 {
                XCTAssertTrue(show.timelineZoomPosition.isFinite)
                _ = show.timelinePresentationState
                _ = show.presentationState
                XCTAssertFalse(show.needsSave)
            }
        }
        show.send(.stopAll)
        XCTAssertEqual(show.snapshot.project, initialProject)
        XCTAssertEqual(show.projectRevision, initialRevision)
        XCTAssertEqual(executor.snapshotCount, initialSnapshots, "Playback/presentation must use lightweight transport snapshots")
        XCTAssertEqual(executor.loadCount, initialLoads, "Drawing/navigation must never reload the audio project")
        XCTAssertFalse(show.hasUnsavedChanges)
        XCTAssertFalse(show.needsSave)
        XCTAssertFalse(show.canUndo, "Transport and a region-band selection must not add undo entries")
    }
}

extension ProjectCursorTests {
    @MainActor func testExplicitTransportAndPartsActionsUsePlaybackPositionWithoutReloading() throws {
        var project = Project.empty(name: "MIDI performance")
        project.songs[0].duration = 60
        project.songs[0].parts = [Part(id: UUID(), name: "Song", startTime: 0, endTime: 60)]
        let markers = [0.0, 10, 20].map { TimelineMarker(id: UUID(), name: "Part", position: $0, color: 0xffffff, section: true) }
        project.songs[0].markers = markers
        let executor = CursorExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
        show.send(.editSeek, value: 15)
        let loads = executor.loadCount
        show.performAction(.play)
        XCTAssertTrue(show.snapshot.transport.playing)
        show.send(.editSeek, value: 0)
        show.performAction(.partsDown)
        XCTAssertEqual(executor.commands.last?.0, .queueSection)
        XCTAssertEqual(executor.commands.last?.1, markers[2].id, "next part follows audible position, independently of edit cursor")
        let atLast = executor.commands.count
        show.performAction(.partsDown)
        XCTAssertEqual(executor.commands.count, atLast, "navigation at the last part must not toggle its queue off")
        show.performAction(.partsUp)
        XCTAssertEqual(executor.commands.last?.1, markers[1].id)
        let beforeManualSubplay = executor.commands.count
        show.performAction(.subPlay)
        XCTAssertEqual(executor.commands.count, beforeManualSubplay, "A legacy manual action must leave queued Subplay untouched")
        XCTAssertFalse(show.snapshot.transport.subPlay.playing)
        show.performAction(.stop)
        XCTAssertFalse(show.snapshot.transport.playing)
        var partsOpen = false
        show.togglePartsPanel = { partsOpen.toggle() }
        show.performAction(.toggleParts); XCTAssertTrue(partsOpen)
        show.performAction(.toggleParts); XCTAssertFalse(partsOpen)
        XCTAssertEqual(executor.loadCount, loads)
    }
}

extension ProjectCursorTests {
    @MainActor func testPlaylistDuplicateGuardsActionsAndQueuesOccurrenceWithoutChangingGrid() throws {
        let executor = CursorExecutor()
        var project = Project.empty(name: "Duplicate guard")
        let first = Part(id: UUID(), name: "First", startTime: 0, endTime: 60)
        let second = Part(id: UUID(), name: "Second", startTime: 60, endTime: 120)
        project.songs[0].parts = [first, second]
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
        XCTAssertNil(show.duplicatePlaylistRegion(first.id), "All Regions cannot duplicate")
        XCTAssertTrue(show.createRegionPlaylist(name: "Concert", selected: [first.id, second.id]))
        let alias = try XCTUnwrap(show.duplicatePlaylistRegion(first.id))
        XCTAssertEqual(show.current, project.songs[0])
        XCTAssertEqual(show.listedRegions.map(\.id), [first.id, alias, second.id])
        XCTAssertEqual(show.playlistRegionSourceID(alias), first.id)
        XCTAssertEqual(show.listedRegions[1].name, first.name)
        show.focusRegion(alias)
        XCTAssertNil(show.modalNotice, "A stopped transport must allow selecting a copy")
        XCTAssertEqual(executor.commands.last?.1, alias)
        show.send(.queueRegion, target: alias)
        XCTAssertNil(show.modalNotice, "Direct/Remote commands also allow a stopped copy")
        XCTAssertEqual(executor.commands.last?.1, alias)
        show.focusRegion(first.id); show.send(.play)
        let before = executor.regionCommands.count
        show.send(.selectRegion, target: alias)
        XCTAssertEqual(executor.regionCommands.count, before, "same physical song cannot queue its copy")
        XCTAssertEqual(show.modalNotice, ShowController.duplicateRegionQueueNotice)
        show.send(.stop); show.focusRegion(second.id); show.send(.play)
        show.modalNotice = nil
        show.focusRegion(alias)
        XCTAssertNil(show.modalNotice)
        XCTAssertEqual(executor.commands.last?.0, .queueRegion)
        XCTAssertEqual(executor.commands.last?.1, alias)
        XCTAssertEqual(show.focusedRegion, alias)
        show.send(.stop)
    }

    @MainActor func testDuplicateReorderAndDeletePreservePhysicalSongAndOriginalRow() throws {
        let executor = CursorExecutor()
        var project = Project.empty(name: "Duplicate ordering")
        let first = Part(id: UUID(), name: "First", startTime: 0, endTime: 60)
        let second = Part(id: UUID(), name: "Second", startTime: 60, endTime: 120)
        project.songs[0].parts = [first, second]
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
        XCTAssertTrue(show.createRegionPlaylist(name: "Concert", selected: [first.id, second.id]))
        let alias = try XCTUnwrap(show.duplicatePlaylistRegion(first.id))
        show.moveSetlistEntries([alias], relativeTo: second.id, after: true)
        XCTAssertEqual(show.listedRegions.map(\.id), [first.id, second.id, alias])
        XCTAssertTrue(show.deleteSetlistEntries([alias]))
        XCTAssertEqual(show.listedRegions.map(\.id), [first.id, second.id])
        XCTAssertEqual(show.current, project.songs[0])
    }
}
