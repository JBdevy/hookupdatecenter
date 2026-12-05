import XCTest
@testable import JarasApplication
@MainActor private final class RoutingExecutor: CommandExecutor {
    var project = Project.empty(name: "Routes"), writes = 0, fullEdits = 0
    func load(_ p: Project) throws { project = p }
    func snapshot() throws -> ShowSnapshot { ShowSnapshot(project: project, transport: TransportState(playing: false, songId: project.songs[0].id, position: 0, queue: QueueState(), loop: LoopState(enabled: false), subPlay: SubPlayState(playing: false, position: 0))) }
    func playbackSnapshot() throws -> PlaybackSnapshot { PlaybackSnapshot(transport: try snapshot().transport) }
    func execute(_ c: ShowCommand, target: UUID?, value: Double) throws {}
    func addTrack(id: UUID, name: String, role: TrackRole) throws {}
    var lastReorder: (UUID, UUID?)?
    func reorderTrack(_ id: UUID, before: UUID?) throws { lastReorder = (id, before) }
    func advance(_ elapsed: Double) {}
    func finishCurrentSong(_ enabled: Bool) {}
    func setTrackRouting(_ routes: [UUID: TrackRouting]) throws {
        var next = project
        for song in next.songs.indices { for track in next.songs[song].tracks.indices { if let routing = routes[next.songs[song].tracks[track].id] { next.songs[song].tracks[track].routing = routing } } }
        try next.validate(); project = next; writes += 1
    }
    func setOutputPatches(track: UUID?, patches: [OutputPatch]) throws {
        var next = project
        if let track {
            for song in next.songs.indices { for index in next.songs[song].tracks.indices where next.songs[song].tracks[index].id == track {
                next.songs[song].tracks[index].outputs = patches
                next.songs[song].tracks[index].patch = nil; next.songs[song].tracks[index].secondaryPatch = nil
            } }
        } else { next.masterOutputs = patches; next.masterPatch = nil; next.masterSecondaryPatch = nil }
        try next.validate(); project = next; writes += 1
    }
    func applyProjectEdit(_ p: Project) throws { try p.validate(); project = p; fullEdits += 1 }
}
final class TrackRoutingTests: XCTestCase {
    func testHozMixerFiltersUsePatchedInputsAndTrackConnections() {
        var song = Project.empty(name: "Mixer").songs[0]
        var tracks = ["Group", "Line", "MIDI", "Aux", "Main return", "Stem", "Notes", "Empty"].map {
            Track(id: UUID(), name: $0, role: .other)
        }
        let ids = tracks.map(\.id)
        tracks[1].parentTrackID = ids[0]
        tracks[1].inputPatch = .stereo
        tracks[1].routing = TrackRouting(transmitters: [ids[0]])
        tracks[2].selectMIDIInput(2)
        tracks[3].routing = TrackRouting(receives: [nil, ids[2]])
        tracks[4].routing = TrackRouting(receives: [nil], mainReceiveSlot: 0)
        tracks[5].inputPatch = .some(.none)
        tracks[5].clips = [AudioClip(id: UUID(), name: "Guitar", startTime: 0, duration: 4,
                                    audioFile: AudioFile(path: "guitar.wav"))]
        tracks[6].recordingChannels = TrackRecordingMode.midi.rawValue
        tracks[6].clips = [AudioClip(id: UUID(), name: "Piano", startTime: 0, duration: 4, midi: MIDIItem())]
        song.tracks = tracks
        func names(_ signal: HozMixerSignal, _ scope: HozMixerTrackScope = .all) -> [String] {
            song.hozMixerTracks(song.tracks, scope: scope, signal: signal).map(\.name)
        }
        XCTAssertEqual(names(.all), tracks.map(\.name))
        XCTAssertEqual(names(.audio), ["Line"])
        XCTAssertEqual(names(.midi), ["MIDI"])
        XCTAssertEqual(names(.sends), ["MIDI"])
        XCTAssertEqual(names(.bus), ["Group", "Aux"])
        XCTAssertEqual(names(.bus, .tracks), ["Aux"])
        XCTAssertEqual(names(.bus, .groups), ["Group"])
        XCTAssertEqual(names(.all, .tracks), Array(tracks.dropFirst().map(\.name)))
        XCTAssertEqual(song.hozMixerBusSources, [ids[3]: [ids[2]]])

        song.tracks[1].routing = TrackRouting(transmitters: [ids[0], ids[3], ids[3]])
        song.tracks[2].routing = TrackRouting(transmitters: [ids[3]])
        XCTAssertEqual(names(.sends), ["Line", "MIDI"])
        XCTAssertEqual(names(.bus), ["Group", "Aux"])
        XCTAssertEqual(song.hozMixerBusSources, [ids[3]: [ids[1], ids[2]]])

        song.tracks[3].routing = nil
        song.tracks[2].routing = nil
        song.tracks[1].routing = nil
        song.tracks[1].outputs = [.master]
        XCTAssertEqual(names(.sends), [])
        XCTAssertEqual(names(.bus), [])
        song.tracks[5].selectLineInput(.stereo)
        song.tracks[2].selectMIDIInput(nil)
        XCTAssertEqual(names(.audio), ["Line", "Stem"])
        XCTAssertEqual(names(.midi), [])
    }

    func testHozMixerRestoresSingleFiltersAndDefaultsOldCombinationsToAll() {
        XCTAssertEqual(HozMixerSignal.allCases, [.all, .audio, .midi, .sends, .bus])
        for filter in HozMixerSignal.allCases {
            XCTAssertEqual(HozMixerSignal(savedValue: filter.rawValue), filter)
        }
        for legacyValue in [0, 3, 7, 14, 15, 31] {
            XCTAssertEqual(HozMixerSignal(savedValue: legacyValue), .all)
        }
    }

    @MainActor func testMainSendsPreserveDestinationOrderAndReplaceAtomically() throws {
        var project = Project.empty(name: "Main sends")
        let tracks = (0..<3).map { Track(id: UUID(), name: "Track \($0)", role: .other) }
        project.songs[0].tracks = tracks
        let executor = RoutingExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
        show.setMainSend(from: nil, to: tracks[2].id)
        show.setMainSend(from: nil, to: tracks[0].id)
        show.setMainSend(from: nil, to: tracks[2].id)
        XCTAssertEqual(executor.writes, 2)
        XCTAssertEqual(show.current?.tracks.map { $0.routing?.mainSendOrder }, [1, nil, 0])
        show.setMainSend(from: tracks[2].id, to: tracks[1].id)
        XCTAssertEqual(executor.writes, 3)
        let restored = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(show.snapshot.project))
        XCTAssertEqual(restored.songs[0].tracks.map { $0.routing?.mainSendOrder }, [1, 0, nil])
        XCTAssertEqual(restored.songs[0].tracks.map(\.receivesMain), [true, true, false])
        XCTAssertEqual(restored.songs[0].tracks[1].inputMonitoring, false)
        show.setMainSend(from: tracks[1].id, to: nil)
        XCTAssertEqual(show.current?.tracks.map(\.receivesMain), [true, false, false])
    }

    @MainActor func testMixerRouteRemovalScopesHeaderAndRowToOneDirection() throws {
        var project = Project.empty(name: "Mixer routes")
        var tracks = ["Voice", "Reverb", "Delay", "Guide", "Record"].map { Track(id: UUID(), name: $0, role: .other) }
        let owner = tracks[0].id, reverb = tracks[1].id, delay = tracks[2].id, guide = tracks[3].id, capture = tracks[4].id
        tracks[0].outputs = [.stereo]
        tracks[0].routing = TrackRouting(receives: [nil, nil], transmitters: [reverb], mainReceiveSlot: 1)
        // The second send and the guide input were saved at the other end only.
        tracks[2].routing = TrackRouting(receives: [owner])
        tracks[3].routing = TrackRouting(transmitters: [owner, reverb])
        tracks[4].routing = TrackRouting(receives: [nil], mainReceiveSlot: 0)
        project.songs[0].tracks = tracks
        let executor = RoutingExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
        func peers(_ id: UUID?, _ receive: Bool) -> Set<UUID> {
            show.current?.mixerRoutePeers(owner: id, receive: receive) ?? []
        }
        XCTAssertEqual(peers(owner, false), [reverb, delay])
        XCTAssertEqual(peers(owner, true), [guide, MultiLoopTrack.masterID])
        show.removeMixerRoutes(owner: owner, receive: false, peer: delay)
        XCTAssertEqual(peers(owner, false), [reverb])
        XCTAssertTrue(peers(delay, true).isEmpty)
        show.removeMixerRoutes(owner: owner, receive: false, peer: delay)
        XCTAssertEqual(executor.writes, 1)

        show.setTrackRouting([owner], receive: false, slot: 2, other: delay)
        let before = executor.writes
        show.removeMixerRoutes(owner: owner, receive: false)
        XCTAssertEqual(executor.writes, before + 1)
        XCTAssertTrue(peers(owner, false).isEmpty)
        XCTAssertEqual(peers(owner, true), [guide, MultiLoopTrack.masterID])
        XCTAssertEqual(peers(reverb, true), [guide])
        XCTAssertEqual(show.current?.tracks.first?.outputPatches, [.stereo])
        show.undo()
        XCTAssertEqual(peers(owner, false), [reverb, delay])

        let beforeBus = executor.writes
        show.removeMixerRoutes(owner: owner, receive: true)
        XCTAssertEqual(executor.writes, beforeBus + 1)
        XCTAssertTrue(peers(owner, true).isEmpty)
        XCTAssertEqual(peers(owner, false), [reverb, delay])
        XCTAssertEqual(peers(guide, false), [reverb])
        XCTAssertEqual(peers(nil, false), [capture])
        show.undo()
        XCTAssertEqual(peers(owner, true), [guide, MultiLoopTrack.masterID])
        show.removeMixerRoutes(owner: nil, receive: false)
        XCTAssertTrue(peers(nil, false).isEmpty)
        XCTAssertEqual(peers(owner, true), [guide])
        XCTAssertEqual(peers(owner, false), [reverb, delay])
    }

    @MainActor func testCreateGroupUsesOnlySelectionAndClickedParent() throws {
        var project = Project.empty(name: "Selected group")
        let tracks = (0..<6).map { Track(id: UUID(), name: "Track \($0)", role: .other) }
        project.songs[0].tracks = tracks
        let executor = RoutingExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
        show.setMixerTrackSelection(Set([tracks[0].id, tracks[3].id, tracks[5].id]), anchor: tracks[0].id)
        XCTAssertTrue(show.canCreateTrackGroup(tracks[3].id))
        show.createTrackGroup(tracks[3].id)
        let result = try XCTUnwrap(show.current?.tracks)
        XCTAssertEqual(result.map(\.id), [1,2,3,0,5,4].map { tracks[$0].id })
        for index in [0,5] { XCTAssertEqual(result.first { $0.id == tracks[index].id }?.parentTrackID, tracks[3].id) }
        for index in [1,2,4] { XCTAssertEqual(result.first { $0.id == tracks[index].id }, tracks[index]) }
        try show.snapshot.project.validate()
    }
    @MainActor func testRoutingEditsUpdateBothEndpointsAndRemoveMirror() throws {
        var project = Project.empty(name: "Reciprocal")
        let tracks = (0..<3).map { Track(id: UUID(), name: "Track \($0)", role: .other) }
        project.songs[0].tracks = tracks
        let executor = RoutingExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
        show.setTrackRouting([tracks[0].id], receive: false, slot: 0, other: tracks[1].id)
        XCTAssertEqual(show.current?.tracks[1].routing?.receives.compactMap { $0 }, [tracks[0].id])
        XCTAssertEqual(show.current?.trackConnections.count, 1)
        show.setTrackRouting([tracks[1].id], receive: true, slot: 0, other: tracks[2].id)
        XCTAssertTrue(show.current?.tracks[0].routing?.transmitters.compactMap { $0 }.isEmpty == true)
        XCTAssertEqual(show.current?.tracks[2].routing?.transmitters.compactMap { $0 }, [tracks[1].id])
        XCTAssertEqual(show.current?.trackConnections.count, 1)
        show.removeTrackRoute([tracks[1].id], receive: true, slot: 0)
        XCTAssertTrue(show.current?.tracks[2].routing?.transmitters.compactMap { $0 }.isEmpty == true)
        XCTAssertEqual(show.current?.trackConnections.count, 0)
    }

    @MainActor func testSendTapsPersistPerDestinationAndResetAfterRemoval() throws {
        var project = Project.empty(name: "Send taps")
        let tracks = (0..<3).map { Track(id: UUID(), name: "Route \($0)", role: .other) }
        project.songs[0].tracks = tracks
        let show = try ShowController(executor: RoutingExecutor(), persistence: MemoryProjectStore(), initialProject: project)
        let source = tracks[0].id, first = tracks[1].id, second = tracks[2].id
        show.setTrackRouting([first], receive: true, slot: 0, other: source)
        show.setTrackRouting([source], receive: false, slot: 1, other: second)
        XCTAssertEqual(show.current?.tracks[0].routing?.transmitters, [first, second])
        XCTAssertEqual(show.current?.tracks[1].routing?.receives, [source])
        show.setTrackSendTap(source, destination: first, tap: .preFX)
        show.setTrackSendTap(source, destination: second, tap: .preFader)
        let firstSend = TrackConnection(source: source, destination: first)
        let secondSend = TrackConnection(source: source, destination: second)
        var liveGains: [TrackConnection: Double] = [:]
        show.audioSendGain = { liveGains[$0] = $1 }
        show.setTrackSendGain(firstSend, gain: 0.25, preview: true)
        XCTAssertEqual(liveGains[firstSend], 0.25)
        XCTAssertEqual(show.current?.tracks[0].routing?.sendGain(to: first), 1)
        show.restoreTrackSendGain(firstSend)
        XCTAssertEqual(liveGains[firstSend], 1)
        show.setTrackSendGain(firstSend, gain: 0.25)
        show.setTrackSendGain(secondSend, gain: 0.5)
        show.setTrackSendTap(source, destination: first, tap: .postFader)
        show.setTrackSendGain(firstSend, gain: 0.1)
        XCTAssertEqual(show.current?.tracks[0].routing?.sendGain(to: first), 0.25)
        show.setTrackSendTap(source, destination: first, tap: .preFX)
        let data = try JSONEncoder().encode(show.snapshot.project)
        let reopened = try JSONDecoder().decode(Project.self, from: data)
        XCTAssertEqual(reopened.songs[0].tracks[0].routing?.sendTap(to: first), .preFX)
        XCTAssertEqual(reopened.songs[0].tracks[0].routing?.sendTap(to: second), .preFader)
        XCTAssertEqual(reopened.songs[0].tracks[0].routing?.sendGain(to: first), 0.25)
        XCTAssertEqual(reopened.songs[0].tracks[0].routing?.sendGain(to: second), 0.5)
        show.setTrackRouting([source], receive: false, slot: 0, other: nil)
        show.setTrackRouting([source], receive: false, slot: 0, other: first)
        XCTAssertEqual(show.current?.tracks[0].routing?.sendTap(to: first), .postFader)
        XCTAssertEqual(show.current?.tracks[0].routing?.sendTap(to: second), .preFader)
        XCTAssertEqual(show.current?.tracks[0].routing?.sendGain(to: first), 1)
        XCTAssertEqual(show.current?.tracks[0].routing?.sendGain(to: second), 0.5)
    }

    @MainActor func testDisableRecordingInputAndRestoreLinkedPair() throws {
        var project = Project.empty(name: "No hardware input")
        let tracks = (0..<2).map { Track(id: UUID(), name: "Input \($0)", role: .keys) }
        project.songs[0].tracks = tracks
        project.songs[0].linkTracks(Set(tracks.map(\.id)), firstInput: 1, color: 0x44aa55)
        let show = try ShowController(executor: RoutingExecutor(), persistence: MemoryProjectStore(), initialProject: project)
        show.setRecordingInput(tracks[1].id, input: .none)
        XCTAssertEqual(show.current?.tracks.map(\.inputPatch), [OutputPatch.none, OutputPatch.none])
        show.setRecordingInput(tracks[1].id, input: OutputPatch(firstChannel: 4, channelCount: 1))
        XCTAssertEqual(show.current?.tracks.map(\.inputPatch), [OutputPatch(firstChannel: 3, channelCount: 1), OutputPatch(firstChannel: 4, channelCount: 1)])
        try show.snapshot.project.validate()
    }
    @MainActor func testMultipleTrackDropPreservesOrderTreesRoutingAndSingleUndo() throws {
        var project = Project.empty(name: "Multi drag")
        var tracks = (0..<7).map { Track(id: UUID(), name: "Track \($0)", role: .other) }
        tracks[2].parentTrackID = tracks[1].id; tracks[2].patch = .masterGroup
        tracks[5].parentTrackID = tracks[4].id; tracks[5].patch = .masterGroup
        project.songs[0].tracks = tracks
        let executor = RoutingExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
        show.setMixerTrackSelection([tracks[0].id, tracks[1].id, tracks[2].id], anchor: tracks[0].id)
        XCTAssertFalse(show.canDropTrack(tracks[0].id, on: tracks[2].id, after: true))
        show.dropTrack(tracks[0].id, on: tracks[4].id, before: tracks[5].id)
        let result = try XCTUnwrap(show.current?.tracks)
        XCTAssertEqual(result.map(\.id), [3,4,0,1,2,5,6].map { tracks[$0].id })
        XCTAssertEqual(result[2].parentTrackID, tracks[4].id)
        XCTAssertEqual(result[3].parentTrackID, tracks[4].id)
        XCTAssertEqual(result[4], tracks[2])
        XCTAssertEqual(result[2].primaryOutput, .masterGroup)
        XCTAssertEqual(result[3].primaryOutput, .masterGroup)
        XCTAssertEqual(executor.fullEdits, 1)
        try show.snapshot.project.validate()
        show.undo(); XCTAssertEqual(show.current?.tracks, tracks)
        show.redo(); XCTAssertEqual(show.current?.tracks, result)
    }

    @MainActor func testCreateGroupFromOneRootIncludesAllFollowingRootsAndPreservesNestedAudioRouting() throws {
        var project = Project.empty(name: "Create group below track")
        var tracks = (0..<7).map { Track(id: UUID(), name: "Track \($0)", role: .other) }
        tracks[3].parentTrackID = tracks[2].id; tracks[3].outputs = [.masterGroup]
        tracks[4].parentTrackID = tracks[3].id; tracks[4].patch = .masterGroup
        tracks[2].outputs = [.master, OutputPatch(firstChannel: 7, channelCount: 2)]
        tracks[5].patch = OutputPatch.none
        tracks[6].outputs = []
        tracks[1].outputs = [.master, OutputPatch(firstChannel: 3, channelCount: 2)]
        project.songs[0].tracks = tracks
        let executor = RoutingExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
        XCTAssertTrue(show.current!.canCreateTrackGroup(tracks[1].id))
        show.setMixerTrackSelection(Set(tracks.dropFirst().map(\.id)), anchor: tracks[1].id)
        show.createTrackGroup(tracks[1].id)
        let result = try XCTUnwrap(show.current?.tracks)
        XCTAssertEqual(result.map(\.id), tracks.map(\.id))
        XCTAssertEqual(result[0], tracks[0], "Tracks above the chosen master remain untouched")
        XCTAssertEqual(result[1], tracks[1], "The folder keeps its own audio and output settings")
        for index in [2, 5, 6] {
            XCTAssertEqual(result[index].parentTrackID, tracks[1].id)
            XCTAssertEqual(result[index].primaryOutput, .masterGroup)
        }
        XCTAssertEqual(result[2].outputPatches, [.masterGroup, OutputPatch(firstChannel: 7, channelCount: 2)])
        XCTAssertEqual(result[3], tracks[3]); XCTAssertEqual(result[4], tracks[4])
        XCTAssertEqual(TrackHierarchy(result).ancestors(of: tracks[4].id), [tracks[3].id, tracks[2].id, tracks[1].id])
        try show.snapshot.project.validate()
        XCTAssertEqual(executor.fullEdits, 1)
        show.undo(); XCTAssertEqual(show.current?.tracks, tracks)
        show.redo(); XCTAssertEqual(show.current?.tracks, result)
    }
    func testCreateGroupRejectsMembersAndSpecialTracksAndLeavesLastRootUnchanged() throws {
        var project = Project.empty(name: "Group eligibility")
        let click = Track(id: UUID(), name: "Click", role: TrackRole(rawValue: TrackKind.click.rawValue))
        let pads = Track(id: UUID(), name: "VINHETAS-FX", role: TrackRole(rawValue: "vinhetas"))
        var tracks = (0..<4).map { Track(id: UUID(), name: "Track \($0)", role: .other) }
        tracks[1].parentTrackID = tracks[0].id; tracks[1].patch = .masterGroup
        project.songs[0].tracks = [pads, click] + tracks
        try project.validate()
        let songID = project.songs[0].id
        for id in [pads.id, click.id, tracks[1].id, tracks[3].id, UUID()] {
            XCTAssertFalse(project.songs[0].canCreateTrackGroup(id))
            let before = project
            try project.createTrackGroup(id, song: songID)
            XCTAssertEqual(project, before)
        }
        try project.createTrackGroup(tracks[0].id, song: songID)
        XCTAssertEqual(project.songs[0].tracks.prefix(2), [pads, click])
        XCTAssertEqual(project.songs[0].tracks[3], tracks[1], "Existing children keep the same route")
        XCTAssertEqual(project.songs[0].tracks[4].parentTrackID, tracks[0].id)
        XCTAssertEqual(project.songs[0].tracks[5].parentTrackID, tracks[0].id)
    }
    @MainActor func testCreateGroupRejectsAudioFeedbackAtomically() throws {
        var project = Project.empty(name: "Reject feedback")
        var parent = Track(id: UUID(), name: "Parent", role: .other)
        let child = Track(id: UUID(), name: "Child", role: .other)
        parent.routing = TrackRouting(transmitters: [child.id])
        project.songs[0].tracks = [parent, child]
        try project.validate()
        let original = project
        XCTAssertThrowsError(try project.createTrackGroup(parent.id, song: project.songs[0].id))
        XCTAssertEqual(project, original)
        let executor = RoutingExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
        show.setMixerTrackSelection(Set([parent.id,child.id]), anchor: parent.id)
        show.createTrackGroup(parent.id)
        XCTAssertEqual(show.snapshot.project, original)
        XCTAssertEqual(executor.fullEdits, 0)
        XCTAssertFalse(show.message.isEmpty)
    }
    func testCreateGroupKeepsLinkedPairBelowTogetherButCannotUseLinkedMaster() throws {
        var project = Project.empty(name: "Linked children")
        let tracks = (0..<4).map { Track(id: UUID(), name: "Track \($0)", role: .other) }
        project.songs[0].tracks = tracks
        project.songs[0].linkTracks([tracks[1].id, tracks[2].id], firstInput: 1, color: 0x44aa55)
        XCTAssertFalse(project.songs[0].canCreateTrackGroup(tracks[1].id))
        XCTAssertTrue(project.songs[0].canCreateTrackGroup(tracks[0].id))
        try project.createTrackGroup(tracks[0].id, song: project.songs[0].id)
        try project.validate()
        for index in 1...3 {
            XCTAssertEqual(project.songs[0].tracks[index].parentTrackID, tracks[0].id)
            XCTAssertEqual(project.songs[0].tracks[index].primaryOutput, .masterGroup)
        }
        XCTAssertEqual(project.songs[0].tracks[1].stereoLink?.partner, tracks[2].id)
        XCTAssertEqual(project.songs[0].tracks[2].stereoLink?.partner, tracks[1].id)
    }
    func testLongRoutingChainValidatesWithoutRecursionAndRejectsCycleAtEnd() throws {
        var project = Project.empty(name: "Long routing chain")
        var tracks = (0..<30_000).map { Track(id: UUID(), name: "Track \($0)", role: .other) }
        for index in tracks.indices.dropLast() {
            tracks[index].routing = TrackRouting(transmitters: [tracks[index + 1].id])
        }
        project.songs[0].tracks = tracks
        XCTAssertNoThrow(try project.validate())
        project.songs[0].tracks[tracks.count - 1].routing = TrackRouting(transmitters: [tracks[tracks.count - 8].id])
        XCTAssertThrowsError(try project.validate()) { error in
            XCTAssertTrue(error.localizedDescription.contains("audio feedback loop"))
        }
    }
    func testDuplicateTrackIDsAreRejectedWithoutRoutingDictionaryCrash() throws {
        var project = Project.empty(name: "Damaged routing")
        let destination = Track(id: UUID(), name: "Destination", role: .other)
        var source = Track(id: UUID(), name: "Source", role: .other)
        source.routing = TrackRouting(transmitters: [destination.id])
        project.songs[0].tracks = [source, source, destination]
        XCTAssertEqual(project.songs[0].trackConnections.count, 1)
        XCTAssertThrowsError(try project.validate()) { error in
            XCTAssertTrue(error.localizedDescription.contains("UUID"))
        }
    }
    @MainActor func testNormalTrackYellowDropEntersAtHitRowIncludingLastChild() throws {
        for targetIndex in [1, 4] {
            let project = groupDropProject(), tracks = project.songs[0].tracks
            let show = try ShowController(executor: RoutingExecutor(), persistence: MemoryProjectStore(), initialProject: project)
            XCTAssertTrue(show.trackDropJoinsGroup(tracks[7].id, on: tracks[targetIndex].id, after: true))
            show.dropTrack(tracks[7].id, on: tracks[targetIndex].id, before: tracks[targetIndex + 1].id)
            let result = try XCTUnwrap(show.current?.tracks)
            XCTAssertEqual(result[targetIndex + 1].id, tracks[7].id)
            XCTAssertEqual(result[targetIndex + 1].parentTrackID, tracks[0].id)
            XCTAssertEqual(result[targetIndex + 1].primaryOutput, .masterGroup)
            try show.snapshot.project.validate()
            show.undo(); XCTAssertEqual(show.current?.tracks, tracks)
            show.redo(); XCTAssertEqual(show.current?.tracks, result)
        }
    }
    @MainActor func testNormalTrackGreenDropIsOutsideAfterWholeGroup() throws {
        let project = groupDropProject(), tracks = project.songs[0].tracks
        let show = try ShowController(executor: RoutingExecutor(), persistence: MemoryProjectStore(), initialProject: project)
        XCTAssertFalse(show.trackDropJoinsGroup(tracks[7].id, on: tracks[1].id, after: true, outsideGroup: true))
        let destination = try XCTUnwrap(show.current?.normalTrackDropDestination(tracks[7].id, on: tracks[1].id, after: true, outsideGroup: true))
        XCTAssertEqual(destination.indicatorTrack, tracks[4].id, "Green line previews the real boundary, not a gap between members")
        show.dropTrack(tracks[7].id, on: tracks[1].id, before: tracks[2].id, outsideGroup: true)
        XCTAssertEqual(show.current?.tracks.map(\.id), [0,1,2,3,4,7,5,6].map { tracks[$0].id })
        XCTAssertNil(show.current?.tracks[5].parentTrackID)
        try show.snapshot.project.validate()
    }
    @MainActor func testNormalTrackCanLeaveItsOwnGroupAndPreservesOtherOutputs() throws {
        var project = groupDropProject(); let tracks = project.songs[0].tracks
        project.songs[0].tracks[1].outputs = [.masterGroup, OutputPatch(firstChannel: 7, channelCount: 2)]
        let show = try ShowController(executor: RoutingExecutor(), persistence: MemoryProjectStore(), initialProject: project)
        show.dropTrack(tracks[1].id, on: tracks[3].id, before: tracks[4].id, outsideGroup: true)
        let result = try XCTUnwrap(show.current?.tracks.first { $0.id == tracks[1].id })
        XCTAssertEqual(result.parentTrackID, tracks[0].id, "Leaving a nested group retains the outer group")
        XCTAssertEqual(result.outputPatches, [.masterGroup, OutputPatch(firstChannel: 7, channelCount: 2)])
        show.dropTrack(tracks[1].id, on: tracks[4].id, before: tracks[5].id, outsideGroup: true)
        let outside = try XCTUnwrap(show.current?.tracks.first { $0.id == tracks[1].id })
        XCTAssertNil(outside.parentTrackID)
        XCTAssertEqual(outside.outputPatches, [.master, OutputPatch(firstChannel: 7, channelCount: 2)])
        try show.snapshot.project.validate()
    }
    func testEveryNormalDropKeepsFolderMembersContiguous() throws {
        let initial = groupDropProject(), song = initial.songs[0]
        for source in song.tracks where !song.tracks.contains(where: { $0.parentTrackID == source.id }) {
            for target in song.tracks where target.id != source.id {
                for after in [false, true] { for outside in [false, true] {
                    var project = initial
                    project.moveNormalTrack(source.id, on: target.id, after: after, outsideGroup: outside, song: song.id)
                    XCTAssertEqual(Set(project.songs[0].tracks.map(\.id)), Set(song.tracks.map(\.id)))
                    XCTAssertNoThrow(try project.validate(), "source \(source.name), target \(target.name), after \(after), outside \(outside)")
                } }
            }
        }
    }
    private func groupDropProject() -> Project {
        var project = Project.empty(name: "Directional group drop")
        var tracks = (0..<8).map { Track(id: UUID(), name: "Track \($0)", role: .other) }
        tracks[1].parentTrackID = tracks[0].id
        tracks[2].parentTrackID = tracks[0].id; tracks[3].parentTrackID = tracks[2].id
        tracks[4].parentTrackID = tracks[0].id; tracks[6].parentTrackID = tracks[5].id
        tracks[2].outputs = [.masterGroup, OutputPatch(firstChannel: 5, channelCount: 2)]
        tracks[5].outputs = [.master, OutputPatch(firstChannel: 7, channelCount: 2)]
        tracks[5].volume = 0.42
        project.songs[0].tracks = tracks; return project
    }
    @MainActor func testDropAboveAdoptsFollowingSiblingsAndTheirSubtreesWithoutJoiningOldGroup() throws {
        let project = groupDropProject(), tracks = project.songs[0].tracks
        let show = try ShowController(executor: RoutingExecutor(), persistence: MemoryProjectStore(), initialProject: project)
        XCTAssertFalse(show.trackDropJoinsGroup(tracks[5].id, on: tracks[2].id, after: false))
        show.dropTrack(tracks[5].id, on: tracks[2].id, before: tracks[2].id)
        let result = try XCTUnwrap(show.current?.tracks)
        XCTAssertEqual(result.map(\.id), [0,1,5,2,3,4,6,7].map { tracks[$0].id })
        XCTAssertNil(result[2].parentTrackID)
        XCTAssertEqual(result[1].parentTrackID, tracks[0].id)
        XCTAssertEqual(result[3].parentTrackID, tracks[5].id)
        XCTAssertEqual(result[4].parentTrackID, tracks[2].id)
        XCTAssertEqual(result[5].parentTrackID, tracks[5].id)
        XCTAssertEqual(result[6].parentTrackID, tracks[5].id)
        XCTAssertEqual(result[2].volume, 0.42)
        XCTAssertEqual(result[2].outputPatches, tracks[5].outputPatches)
        XCTAssertEqual(result[3].outputPatches, tracks[2].outputPatches)
        XCTAssertEqual(result[5].primaryOutput, .masterGroup)
        try show.snapshot.project.validate()
        show.undo(); XCTAssertEqual(show.current?.tracks, tracks)
        show.redo(); XCTAssertEqual(show.current?.tracks, result)
    }
    @MainActor func testDropBelowJoinsHitGroupEvenAtItsLastChild() throws {
        let project = groupDropProject(), tracks = project.songs[0].tracks, executor = RoutingExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
        XCTAssertTrue(show.trackDropJoinsGroup(tracks[5].id, on: tracks[4].id, after: true))
        show.dropTrack(tracks[5].id, on: tracks[4].id, before: tracks[5].id)
        XCTAssertEqual(executor.lastReorder?.0, tracks[5].id)
        XCTAssertEqual(executor.lastReorder?.1, tracks[4].id, "Use the hit child so the engine joins its parent instead of using the next root")
    }
    @MainActor func testAdoptionRejectsFeedbackAndCannotTakeOwnAncestor() throws {
        var project = groupDropProject(); let tracks = project.songs[0].tracks
        project.songs[0].tracks[5].routing = TrackRouting(transmitters: [tracks[2].id])
        let show = try ShowController(executor: RoutingExecutor(), persistence: MemoryProjectStore(), initialProject: project)
        show.dropTrack(tracks[5].id, on: tracks[2].id, before: tracks[2].id)
        XCTAssertEqual(show.snapshot.project, project, "A new routing cycle must leave every track untouched")
        project = groupDropProject(); var nested = project.songs[0].tracks
        nested[5].parentTrackID = nested[4].id; project.songs[0].tracks = nested
        try project.validate()
        let nestedShow = try ShowController(executor: RoutingExecutor(), persistence: MemoryProjectStore(), initialProject: project)
        XCTAssertFalse(nestedShow.canDropTrack(nested[5].id, on: nested[2].id, after: false), "Taking following siblings cannot include the moving folder's own parent")
        XCTAssertTrue(nestedShow.canDropTrack(nested[5].id, on: nested[2].id, after: true))
    }

    @MainActor func testDropRejectsOwnDescendantsAndChildCanLeave() throws {
        var project = Project.empty(name: "Group drag")
        var tracks = (0..<5).map { Track(id: UUID(), name: "Track \($0)", role: .other) }
        tracks[1].parentTrackID = tracks[0].id
        tracks[2].parentTrackID = tracks[1].id
        tracks[3].parentTrackID = tracks[0].id
        project.songs[0].tracks = tracks
        let show = try ShowController(executor: RoutingExecutor(), persistence: MemoryProjectStore(), initialProject: project)
        XCTAssertFalse(show.canDropTrack(tracks[0].id, on: tracks[1].id))
        XCTAssertFalse(show.canDropTrack(tracks[0].id, on: tracks[2].id))
        XCTAssertFalse(show.canDropTrack(tracks[0].id, on: tracks[3].id))
        XCTAssertFalse(show.canDropTrack(tracks[0].id, on: tracks[0].id))
        XCTAssertTrue(show.canDropTrack(tracks[1].id, on: tracks[0].id))
        XCTAssertTrue(show.canDropTrack(tracks[3].id, on: tracks[4].id))
        show.dropTrack(tracks[0].id, on: tracks[3].id, before: tracks[4].id)
        XCTAssertEqual(show.snapshot.project, project, "The lower half of the last child must not move its parent")
    }
    @MainActor func testRemoveFromGroupMovesSubtreeAfterLastChildAndSupportsUndo() throws {
        var project = Project.empty(name: "Remove from group")
        var tracks = (0..<6).map { Track(id: UUID(), name: "Track \($0)", role: .other) }
        tracks[1].parentTrackID = tracks[0].id; tracks[1].outputs = [.masterGroup, OutputPatch(firstChannel: 5, channelCount: 2)]
        tracks[2].parentTrackID = tracks[1].id; tracks[2].patch = .masterGroup
        tracks[3].parentTrackID = tracks[0].id; tracks[4].parentTrackID = tracks[0].id
        project.songs[0].tracks = tracks
        let show = try ShowController(executor: RoutingExecutor(), persistence: MemoryProjectStore(), initialProject: project)
        show.removeTrackFromGroup(tracks[1].id)
        let result = try XCTUnwrap(show.current?.tracks)
        XCTAssertEqual(result.map(\.id), [0,3,4,1,2,5].map { tracks[$0].id })
        XCTAssertNil(result[3].parentTrackID)
        XCTAssertEqual(result[3].outputPatches, [.master, OutputPatch(firstChannel: 5, channelCount: 2)])
        XCTAssertEqual(result[4].parentTrackID, tracks[1].id)
        XCTAssertEqual(result[4].primaryOutput, .masterGroup)
        try show.snapshot.project.validate()
        show.undo(); XCTAssertEqual(show.current?.tracks, tracks)
        show.redo(); XCTAssertEqual(show.current?.tracks, result)
        var nested = project
        nested.removeTrackFromGroup(tracks[2].id)
        XCTAssertEqual(nested.songs[0].tracks[2].parentTrackID, tracks[0].id, "Removing from a nested folder lifts one level")
        try nested.validate()
    }

    func testNestedGroupValidationSoloAndUngroup() throws {
        var project = Project.empty(name: "Nested")
        var tracks = (0..<6).map { Track(id: UUID(), name: "Track \($0)", role: .other) }
        tracks[1].parentTrackID = tracks[0].id
        tracks[2].parentTrackID = tracks[1].id
        tracks[3].parentTrackID = tracks[2].id
        tracks[4].parentTrackID = tracks[0].id
        project.songs[0].tracks = tracks
        try project.validate()
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(project)), project)
        tracks[3].solo = true
        XCTAssertEqual(TrackHierarchy.soloAudibleTracks(tracks), Set(tracks.prefix(4).map(\.id)))
        tracks[3].solo = false; tracks[1].solo = true
        XCTAssertEqual(TrackHierarchy.soloAudibleTracks(tracks), Set(tracks.prefix(4).map(\.id)))
        tracks[0].solo = true; tracks[1].solo = false; tracks[3].solo = true
        let routing = TrackHierarchy.soloRouting(tracks)
        XCTAssertEqual(routing?.audible, Set(tracks.prefix(4).map(\.id)))
        XCTAssertEqual(routing?.routingOnly, Set(tracks.prefix(3).map(\.id)))
        XCTAssertEqual(project.songs[0].trackGroupDepths[tracks[3].id], 3)
        project.ungroupTrack(tracks[1].id)
        try project.validate()
        XCTAssertEqual(project.songs[0].tracks[2].parentTrackID, tracks[0].id)
        XCTAssertEqual(project.songs[0].tracks[3].parentTrackID, tracks[2].id)
        project.deleteTracks([tracks[0].id, tracks[2].id]); try project.validate()
        XCTAssertNil(project.songs[0].tracks.first { $0.id == tracks[3].id }?.parentTrackID)
        var invalid = Project.empty(name: "Cycle")
        tracks[0].parentTrackID = tracks[3].id; invalid.songs[0].tracks = tracks
        XCTAssertThrowsError(try invalid.validate())
    }

    @MainActor func testSelectedGroupsDissolveTogetherWithSingleUndo() throws {
        var project = Project.empty(name: "Selected folders")
        var tracks = (0..<6).map { Track(id: UUID(), name: "Track \($0)", role: .other) }
        tracks[1].parentTrackID = tracks[0].id
        tracks[2].parentTrackID = tracks[1].id
        tracks[3].parentTrackID = tracks[1].id
        tracks[5].parentTrackID = tracks[4].id
        for index in [1, 2, 3, 5] { tracks[index].outputs = [.masterGroup] }
        project.songs[0].tracks = tracks
        let song = project.songs[0]
        XCTAssertEqual(song.groupsForTrackSelection([tracks[2].id, tracks[3].id]), [tracks[1].id])
        XCTAssertEqual(song.groupsForTrackSelection([tracks[0].id, tracks[1].id, tracks[5].id]), [tracks[0].id, tracks[1].id, tracks[4].id])
        let executor = RoutingExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
        show.ungroupTracks([tracks[1].id, tracks[2].id, tracks[5].id])
        let result = try XCTUnwrap(show.current?.tracks)
        XCTAssertEqual(executor.fullEdits, 1)
        XCTAssertEqual(result.map(\.id), tracks.map(\.id))
        XCTAssertEqual(result[2].parentTrackID, tracks[0].id)
        XCTAssertEqual(result[3].parentTrackID, tracks[0].id)
        XCTAssertEqual(result[2].outputPatches, [.masterGroup])
        XCTAssertNil(result[5].parentTrackID)
        XCTAssertEqual(result[5].outputPatches, [.master])
        try show.snapshot.project.validate()
        show.undo(); XCTAssertEqual(show.current?.tracks, tracks)
        show.redo(); XCTAssertEqual(show.current?.tracks, result)
        XCTAssertFalse(show.canDropTrack(tracks[0].id, on: tracks[2].id, after: true))
    }

    @MainActor func testSharedMixerSelectionKeepsAnchorAndDoesNotReloadAudio() throws {
        var p = Project.empty(name: "Mixer selection")
        let first = Track(id: UUID(), name: "Left", role: .keys)
        let second = Track(id: UUID(), name: "Right", role: .keys)
        let video = Track(id: UUID(), name: "Video", role: TrackRole(rawValue: "video"))
        p.songs[0].tracks = [first, second, video]
        let executor = RoutingExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: p)
        var audioUpdates = 0
        show.audioUpdate = { _, _ in audioUpdates += 1 }
        show.setMixerTrackSelection([first.id, second.id, video.id, UUID()], anchor: second.id)
        XCTAssertEqual(show.mixerTrackSelection, [first.id, second.id, video.id])
        XCTAssertEqual(show.selectedTrackForActions, second.id)
        XCTAssertNotNil(show.current?.linkableTracks(show.mixerTrackSelection.subtracting([video.id])))
        show.setMixerTrackSelection([first.id], anchor: second.id)
        XCTAssertEqual(show.selectedTrackForActions, first.id)
        show.setMixerTrackSelection([], anchor: nil)
        XCTAssertTrue(show.mixerTrackSelection.isEmpty)
        XCTAssertNil(show.selectedTrackForActions)
        XCTAssertEqual(audioUpdates, 0); XCTAssertEqual(executor.fullEdits, 0)
        XCTAssertFalse(show.hasUnsavedChanges)
    }

    func testPatchSourceIsIndependentPerOutputAndLegacyFilesStayStereo() throws {
        let data = Data(#"{"firstChannel":3,"channelCount":2}"#.utf8)
        let legacy = try JSONDecoder().decode(OutputPatch.self, from: data)
        XCTAssertEqual(legacy.sourceChannel, .stereo)
        XCTAssertEqual(legacy.sourceChannel.next.next.next, .stereo)
        let left = OutputPatch(firstChannel: 3, channelCount: 2, sourceChannel: .left)
        let right = OutputPatch(firstChannel: 5, channelCount: 1, sourceChannel: .right)
        var project = Project.empty(name: "Patch source")
        var track = Track(id: UUID(), name: "Route", role: .other)
        track.outputs = [left, right]
        project.songs[0].tracks = [track]
        try project.validate()
        let restored = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(project))
        XCTAssertEqual(restored.songs[0].tracks[0].outputs, [left, right])
        XCTAssertTrue(track.outputPatches.containsDestination(legacy))
        XCTAssertEqual(left.routed(to: right).sourceChannel, .left)
    }
    func testArbitraryRouteListsAndLegacyOutputsRoundTrip() throws {
        var p = Project.empty(name: "Dynamic")
        var tracks = (0..<6).map { Track(id: UUID(), name: "Track \($0)", role: .other) }
        tracks[0].patch = .master; tracks[0].secondaryPatch = .stereo
        XCTAssertEqual(tracks[0].outputPatches, [.master, .stereo])
        tracks[0].outputs = [.master, .stereo, OutputPatch(firstChannel: 3, channelCount: 2), OutputPatch(firstChannel: 5, channelCount: 1)]
        tracks[0].routing = TrackRouting(receives: [], transmitters: tracks.dropFirst().map { Optional($0.id) })
        tracks[5].routing = TrackRouting(receives: [tracks[0].id], transmitters: [])
        p.masterOutputs = [.stereo, OutputPatch(firstChannel: 3, channelCount: 2), OutputPatch(firstChannel: 5, channelCount: 2)]
        p.songs[0].tracks = tracks; try p.validate()
        XCTAssertEqual(p.songs[0].trackConnections.count, 5)
        let restored = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(p))
        XCTAssertEqual(restored, p)
        p.songs[0].tracks[0].outputs = []; p.masterOutputs = []
        try p.validate(); XCTAssertEqual(p.songs[0].tracks[0].primaryOutput, .none)
        p.songs[0].tracks[5].routing?.transmitters = [nil, nil, nil, tracks[0].id]
        XCTAssertThrowsError(try p.validate())
    }
    @MainActor func testAddRemoveMultipleRoutesAndOutputsStayIncremental() throws {
        var p = Project.empty(name: "Dynamic")
        let tracks = (0..<6).map { Track(id: UUID(), name: "Track \($0)", role: .other) }; p.songs[0].tracks = tracks
        let executor = RoutingExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: p)
        var refreshes = 0, outputs = 0
        show.audioUpdate = { _, _ in refreshes += 1 }; show.audioPatches = { _, _ in outputs += 1 }
        for index in 0..<5 { show.addTrackRoute([tracks[0].id], receive: false); show.setTrackRouting([tracks[0].id], receive: false, slot: index, other: tracks[index + 1].id) }
        XCTAssertEqual(show.current?.tracks[0].routing?.transmitters.count, 5)
        show.removeTrackRoute([tracks[0].id], receive: false, slot: 2)
        XCTAssertEqual(show.current?.tracks[0].routing?.transmitters, [tracks[1].id, tracks[2].id, tracks[4].id, tracks[5].id])
        let before = show.snapshot.project
        show.setTrackRouting([tracks[5].id], receive: false, slot: 4, other: tracks[0].id)
        XCTAssertEqual(show.snapshot.project, before)
        show.setOutputPatches(track: tracks[0].id, patches: [.master, .stereo, OutputPatch(firstChannel: 3, channelCount: 2)])
        XCTAssertEqual(show.current?.tracks[0].outputPatches.count, 3)
        show.setOutputPatches(track: tracks[0].id, patches: [])
        XCTAssertEqual(show.current?.tracks[0].outputPatches, [])
        show.undo(); XCTAssertEqual(show.current?.tracks[0].outputPatches.count, 3)
        XCTAssertEqual(refreshes, 1, "Only Undo refreshes audio; route edits use incremental callbacks")
        XCTAssertEqual(outputs, 2)
    }
    func testReceiveAndTransmitterDeduplicateAndPersistTwoSlots() throws {
        var p = Project.empty(name: "Routes")
        var a = Track(id: UUID(), name: "A", role: .other), b = Track(id: UUID(), name: "B", role: .other)
        let c = Track(id: UUID(), name: "C", role: .other)
        a.routing = TrackRouting(transmitters: [b.id, c.id]); b.routing = TrackRouting(receives: [a.id, nil])
        p.songs[0].tracks = [a, b, c]; try p.validate()
        XCTAssertEqual(p.songs[0].trackConnections.count, 2)
        let restored = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(p))
        XCTAssertEqual(restored.songs[0].trackConnections, p.songs[0].trackConnections)
        var cycle = p; cycle.songs[0].tracks[2].routing = TrackRouting(transmitters: [a.id, nil])
        XCTAssertThrowsError(try cycle.validate())
        cycle = p; cycle.songs[0].tracks[0].routing?.receives = [a.id, nil]
        XCTAssertThrowsError(try cycle.validate())
        cycle = p; cycle.songs[0].tracks[0].routing?.receives = [UUID(), nil]
        XCTAssertThrowsError(try cycle.validate())
    }
    func testGroupOutputsParticipateInFeedbackDetectionAndDeleteClearsRoutes() throws {
        var p = Project.empty(name: "Group")
        var folder = Track(id: UUID(), name: "Folder", role: .other)
        var child = Track(id: UUID(), name: "Child", role: .other); child.parentTrackID = folder.id
        folder.routing = TrackRouting(transmitters: [child.id, nil])
        p.songs[0].tracks = [folder, child]
        XCTAssertThrowsError(try p.validate())
        p.songs[0].tracks[1].patch = .master; try p.validate()
        p.deleteTracks([child.id]); try p.validate()
        XCTAssertEqual(p.songs[0].tracks[0].routing?.transmitters, [nil, nil])
    }
    @MainActor func testBatchRoutingIsIncrementalUndoableAndRejectsFeedbackBeforeMutation() throws {
        var p = Project.empty(name: "Batch")
        let tracks = (0..<3).map { Track(id: UUID(), name: "Track \($0)", role: .other) }; p.songs[0].tracks = tracks
        let executor = RoutingExecutor()
        // Independent controller below exposes native write and refresh counts.
        let controller = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: p)
        var audio = 0, reloads = 0
        controller.audioRouting = { _ in audio += 1 }; controller.audioUpdate = { _, _ in reloads += 1 }
        controller.setTrackRouting([tracks[0].id, tracks[1].id], receive: false, slot: 0, other: tracks[2].id)
        XCTAssertEqual(executor.writes, 1); XCTAssertEqual(executor.fullEdits, 0); XCTAssertEqual(audio, 1); XCTAssertEqual(reloads, 0)
        let before = controller.snapshot.project
        controller.setTrackRouting([tracks[2].id], receive: false, slot: 1, other: tracks[0].id)
        XCTAssertEqual(controller.snapshot.project, before); XCTAssertEqual(executor.writes, 1)
        controller.undo(); XCTAssertEqual(controller.snapshot.project, p)
    }
}

extension TrackRoutingTests {
    @MainActor func testMatrixStrokePublishesOneFinalAudioGraphAndRejectsFeedbackAtomically() throws {
        let rows = (0..<4).map { Track(id: UUID(), name: "Track \($0)", role: .other) }
        var project = Project.empty(name: "Matrix stroke")
        project.songs[0].tracks = rows
        let executor = RoutingExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
        let physical = OutputPatch(firstChannel: 3, channelCount: 2)
        let stroke: [(source: UUID?, destination: MatrixPatchDestination)] = [
            (rows[0].id, .track(rows[1].id)), (rows[0].id, .track(rows[1].id)),
            (rows[1].id, .track(rows[2].id)), (rows[0].id, .output(physical)), (nil, .output(physical))
        ]
        var calls = 0
        show.audioMatrixPatch = { routes, outputs, master in
            calls += 1
            XCTAssertEqual(routes[rows[0].id]?.transmitters, [rows[1].id])
            XCTAssertEqual(routes[rows[1].id]?.transmitters, [rows[2].id])
            XCTAssertTrue(outputs[rows[0].id]?.contains(physical) == true)
            XCTAssertTrue(master?.contains(physical) == true)
        }
        show.applyMatrixPatch(stroke, enabled: true)
        let installed = show.snapshot.project
        show.applyMatrixPatch(stroke, enabled: true)
        show.applyMatrixPatch([(rows[2].id, .track(rows[3].id)), (rows[3].id, .track(rows[0].id))], enabled: true)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(executor.fullEdits, 1)
        XCTAssertEqual(show.snapshot.project, installed)
    }

    @MainActor func testMatrixRemovesReceiveAndSendTogetherAndUndoRestoresBoth() throws {
        var project = Project.empty(name: "Matrix")
        var a = Track(id: UUID(), name: "A", role: .other)
        var b = Track(id: UUID(), name: "B", role: .other)
        a.routing = TrackRouting(transmitters: [b.id, b.id])
        b.routing = TrackRouting(receives: [a.id])
        project.songs[0].tracks = [a, b]
        let executor = RoutingExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
        var updates: [UUID: TrackRouting] = [:]
        show.audioRouting = { updates = $0 }
        show.toggleMatrixPatch(source: a.id, destination: .track(b.id))
        XCTAssertFalse(show.current!.matrixConnection(source: a.id, destination: b.id))
        XCTAssertEqual(updates.count, 2)
        XCTAssertEqual(executor.fullEdits, 1)
        show.undo()
        XCTAssertEqual(show.current?.tracks, [a, b])
        show.redo()
        XCTAssertFalse(show.current!.matrixConnection(source: a.id, destination: b.id))
    }
    @MainActor func testMatrixKeepsGroupMembershipAndHardwareWhenDisconnectingParent() throws {
        var project = Project.empty(name: "Matrix group")
        let group = Track(id: UUID(), name: "Group", role: .other)
        var member = Track(id: UUID(), name: "Member", role: .other)
        member.parentTrackID = group.id
        let hardware = OutputPatch(firstChannel: 3, channelCount: 2)
        member.outputs = [.masterGroup, hardware]
        member.routing = TrackRouting(transmitters: [group.id])
        project.songs[0].tracks = [group, member]
        let show = try ShowController(executor: RoutingExecutor(), persistence: MemoryProjectStore(), initialProject: project)
        show.toggleMatrixPatch(source: member.id, destination: .track(group.id))
        XCTAssertEqual(show.current?.tracks[1].parentTrackID, group.id)
        XCTAssertEqual(show.current?.tracks[1].outputPatches, [hardware])
        XCTAssertFalse(show.current!.matrixConnection(source: member.id, destination: group.id))
        show.toggleMatrixPatch(source: member.id, destination: .track(group.id))
        XCTAssertTrue(show.current!.matrixConnection(source: member.id, destination: group.id))
        XCTAssertEqual(show.current?.tracks[1].outputPatches, [hardware, .masterGroup])
    }
    @MainActor func testMatrixRejectsFeedbackWithoutChangingProjectOrAudio() throws {
        var project = Project.empty(name: "Matrix feedback")
        var a = Track(id: UUID(), name: "A", role: .other)
        let b = Track(id: UUID(), name: "B", role: .other)
        a.routing = TrackRouting(transmitters: [b.id])
        project.songs[0].tracks = [a, b]
        let executor = RoutingExecutor()
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
        var updates = 0
        show.audioRouting = { _ in updates += 1 }
        show.toggleMatrixPatch(source: b.id, destination: .track(a.id))
        XCTAssertEqual(show.snapshot.project, project)
        XCTAssertEqual(updates, 0); XCTAssertEqual(executor.fullEdits, 0)
        XCTAssertFalse(show.message.isEmpty)
        show.toggleMatrixPatch(source: a.id, destination: .track(a.id))
        XCTAssertEqual(show.snapshot.project, project)
    }
    @MainActor func testMatrixHardwareRoutesPreserveOthersAndCanDisableLastMasterOutput() throws {
        var project = Project.empty(name: "Matrix hardware")
        let a = Track(id: UUID(), name: "A", role: .other)
        project.songs[0].tracks = [a]
        let show = try ShowController(executor: RoutingExecutor(), persistence: MemoryProjectStore(), initialProject: project)
        let original = a.outputPatches
        let hardware = OutputPatch(firstChannel: 7, channelCount: 2)
        show.toggleMatrixPatch(source: a.id, destination: .output(hardware))
        XCTAssertEqual(show.current?.tracks[0].outputPatches, original + [hardware])
        show.toggleMatrixPatch(source: a.id, destination: .output(hardware))
        XCTAssertEqual(show.current?.tracks[0].outputPatches, original)
        for patch in show.snapshot.project.masterOutputPatches {
            show.toggleMatrixPatch(source: nil, destination: .output(patch))
        }
        XCTAssertEqual(show.snapshot.project.masterOutputPatches, [])
        let data = try JSONEncoder().encode(show.snapshot.project)
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: data).masterOutputPatches, [])
    }
}
