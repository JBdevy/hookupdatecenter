import XCTest
@testable import JarasApplication
final class MIDIItemTests: XCTestCase {
    func testTransposeSelectionOrWholeItemAtMIDILimits() {
        let notes = [1, 65, 126].map { MIDINote(start: 2, length: 1, pitch: $0, channel: 3) }
        var item = MIDIItem(notes: notes)
        XCTAssertTrue(item.transposeNotes(by: 12, selection: [notes[2].id]))
        XCTAssertEqual(item.notes.map(\.pitch), [1, 65, 127])
        XCTAssertFalse(item.transposeNotes(by: 1, selection: [notes[2].id]))
        XCTAssertTrue(item.transposeNotes(by: -12, selection: []))
        XCTAssertEqual(item.notes.map(\.pitch), [0, 53, 115])
        XCTAssertEqual(item.notes.map(\.id), notes.map(\.id))
        XCTAssertEqual(item.notes.map(\.channel), notes.map(\.channel))
    }

    func testArpeggioUsesTempoAndGateWithoutChangingTheChord() {
        var song = Project.empty(name: "Arp").songs[0]
        song.bpm = 120
        var track = Track(id: UUID(), name: "Keys", role: .keys)
        var fx = NativeFXSettings()
        fx.inserted = ["Arpeggiator"]
        fx.setEnabled("Arpeggiator", enabled: true)
        track.fx = fx
        let notes = [67, 60, 64].map { MIDINote(start: 0, length: 2, pitch: $0) }
        let clip = AudioClip(id: UUID(), name: "Chord", startTime: 0, duration: 1, midi: MIDIItem(notes: notes, sourceBPM: 120))
        let rendered = song.instrumentPlaybackNotes(in: clip, track: track)
        XCTAssertEqual(rendered.map(\.pitch), [60, 64, 67, 60, 64, 67, 60, 64])
        XCTAssertEqual(rendered[1].start, 0.125, accuracy: 1e-9)
        XCTAssertEqual(rendered[1].end - rendered[1].start, 0.09375, accuracy: 1e-9)
        XCTAssertEqual(Set(rendered.map(\.sourceID)).count, 8)
        XCTAssertEqual(song.midiPlaybackNotes(in: clip).count, 3)
        track.fx?.setEnabled("Arpeggiator", enabled: false)
        XCTAssertEqual(song.instrumentPlaybackNotes(in: clip, track: track).count, 3)
    }

    func testArpeggioParameterChangesMIDIAndSyncUsesTheTempoMap() throws {
        var song = Project.empty(name: "Arp").songs[0]
        song.bpm = 120
        song.markers = [TimelineMarker(id: UUID(), name: "Tempo", position: 0.5, color: 0, tempoBPM: 60)]
        var track = Track(id: UUID(), name: "Keys", role: .keys)
        let parameters = try JSONDecoder().decode(NativeArpeggiatorSettings.self,
            from: Data(#"{"division":8,"direction":1,"octaves":2,"gate":50}"#.utf8))
        var fx = NativeFXSettings()
        fx.appendNative("Arpeggiator")
        fx.arpeggiator = parameters
        track.fx = fx
        let notes = [67, 60, 64].map { MIDINote(start: 0, length: 4, pitch: $0) }
        let clip = AudioClip(id: UUID(), name: "Chord", startTime: 0, duration: 1.5,
                             midi: MIDIItem(notes: notes, sourceBPM: 120))
        var rendered = song.instrumentPlaybackNotes(in: clip, track: track)
        XCTAssertEqual(rendered.map(\.pitch), [79, 76, 72, 67])
        XCTAssertEqual(rendered.map(\.start), [0, 0.25, 0.5, 1])
        XCTAssertEqual(rendered[2].end - rendered[2].start, 0.25, accuracy: 1e-9)
        track.fx?.arpeggiator?.sync = false
        track.fx?.arpeggiator?.bpm = 120
        rendered = song.instrumentPlaybackNotes(in: clip, track: track)
        XCTAssertEqual(rendered.map(\.start), [0, 0.25, 0.5, 0.75, 1, 1.25])
        XCTAssertEqual(rendered[2].end - rendered[2].start, 0.125, accuracy: 1e-9)
    }

    func testEveryDivisionAndTimingMode() {
        for division in MIDIGrid.divisions {
            let straight=MIDIGrid(division:division)
            XCTAssertEqual(straight.step,4/Double(division),accuracy:1e-12)
            XCTAssertEqual(MIDIGrid(division:division,mode:.triplet).step,straight.step*2/3,accuracy:1e-12)
            XCTAssertEqual(MIDIGrid(division:division,mode:.dotted).step,straight.step*1.5,accuracy:1e-12)
            let swing=MIDIGrid(division:division,mode:.swing,swing:0.5)
            XCTAssertEqual(swing.line(1),straight.step*1.5,accuracy:1e-12)
            XCTAssertEqual(swing.line(2),straight.step*2,accuracy:1e-12)
            XCTAssertEqual(swing.snap(straight.step*1.4),swing.line(1),accuracy:1e-12)
        }
        XCTAssertEqual(MIDIGrid().snap(0.12345,bypass:true),0.12345)
    }
    func testQuantizeSelectionStrengthAndLengths() {
        let a=MIDINote(start:0.12,length:0.3,pitch:60),b=MIDINote(start:0.13,length:0.3,pitch:62)
        let grid=MIDIGrid(division:16)
        let notes=grid.quantize([a,b],selected:[a.id],strength:0.5,lengths:false)
        XCTAssertEqual(notes[0].start,0.06,accuracy:1e-12);XCTAssertEqual(notes[0].length,a.length);XCTAssertEqual(notes[1],b)
        let full=grid.quantize([a],lengths:true)[0]
        XCTAssertEqual(full.start,0);XCTAssertEqual(full.end,0.5,accuracy:1e-12)
        XCTAssertEqual(grid.quantize([a],strength:0),[a])
    }
    func testTempoChangeKeepsSustainedNoteContinuous() {
        var song=Project.empty(name:"Tempo MIDI").songs[0]
        song.timeSettings=ProjectTimeSettings(); song.timeSettings?.timebase = .relative
        song.markers=[TimelineMarker(id:UUID(),name:"TEMPO",position:2,color:0x999999,tempoBPM:240)]
        let note=MIDINote(start:0,length:12,pitch:60)
        let clip=AudioClip(id:UUID(),name:"MIDI",startTime:0,duration:4,midi:MIDIItem(notes:[note]))
        XCTAssertEqual(song.tempoAudioSegments(clip).count,2)
        let playback=song.midiPlaybackNotes(in:clip)
        XCTAssertEqual(playback.count,1,"a held note must not retrigger at a tempo marker")
        XCTAssertEqual(playback.first?.start,0); XCTAssertEqual(playback.first?.end,4)
    }
    func testLoopedNotesRetriggerAndKeepIdentityAcrossTempoBoundaries() {
        var song = Project.empty(name: "MIDI repeats").songs[0]
        var clip = AudioClip(id: UUID(), name: "Loop", startTime: 0, duration: 6, loopStart: 0, loopLength: 2,
                             midi: MIDIItem(notes: [MIDINote(start: 0, length: 4, pitch: 60)]))
        let notes = song.midiPlaybackNotes(in: clip)
        XCTAssertEqual(notes.map(\.start), [0, 2, 4])
        XCTAssertEqual(notes.map(\.end), [2, 4, 6])
        XCTAssertEqual(Set(notes.map(\.sourceID)).count, 3)
        song.timeSettings = ProjectTimeSettings(); song.timeSettings?.timebase = .relative
        song.markers = [TimelineMarker(id: UUID(), name: "Tempo", position: 3, color: 0, tempoBPM: 240)]
        clip.duration = 4.5
        let changed = song.midiPlaybackNotes(in: clip)
        XCTAssertEqual(changed.map(\.start), [0, 2, 3.5])
        XCTAssertEqual(changed.map(\.end), [2, 3.5, 4.5])
        XCTAssertEqual(changed.map(\.sourceID), notes.map(\.sourceID))
    }
    func testTrimRateMuteAndSerialization() throws {
        let data=MIDIItem(notes:[MIDINote(start:0,length:4,pitch:60),MIDINote(start:6,length:1,pitch:64)],sourceBPM:120)
        var clip=AudioClip(id:UUID(),name:"MIDI",startTime:10,duration:1,sourceOffset:0.5,playbackRate:2,midi:data)
        let notes=clip.midiPlaybackNotes();XCTAssertEqual(notes.count,1);XCTAssertEqual(notes[0].start,10);XCTAssertEqual(notes[0].end,10.75)
        let restored=try JSONDecoder().decode(AudioClip.self,from:JSONEncoder().encode(clip));XCTAssertEqual(restored,clip)
        clip.muted=true;XCTAssertTrue(clip.midiPlaybackNotes().isEmpty)
        var invalid=data;invalid.notes[0].pitch=128;XCTAssertThrowsError(try invalid.validate())
        invalid=data;invalid.notes.append(invalid.notes[0]);XCTAssertThrowsError(try invalid.validate())
        invalid=data;invalid.notes[0].length = .nan;XCTAssertThrowsError(try invalid.validate())
    }
    func testMutedAndSilentTakeNotesRemainVisibleWithoutBecomingAudible() {
        let data = MIDIItem(notes: [MIDINote(start: 0, length: 4, pitch: 60), MIDINote(start: 6, length: 1, pitch: 64)], sourceBPM: 120)
        let base = AudioClip(id: UUID(), name: "Inactive take", startTime: 10, duration: 1, sourceOffset: 0.5, playbackRate: 2, midi: data)
        let expected = base.midiPlaybackNotes()
        XCTAssertEqual(expected.count, 1)
        for (muted, gain) in [(true, 1.0), (false, 0.0), (true, 0.0)] {
            var clip = base; clip.muted = muted; clip.gain = gain
            let before = clip
            XCTAssertEqual(clip.midiDisplayNotes(), expected)
            XCTAssertTrue(clip.midiPlaybackNotes().isEmpty)
            XCTAssertEqual(clip, before, "drawing cannot unmute or change the saved gain")
        }
    }
}

@MainActor private final class MIDIEditExecutor: CommandExecutor {
    var project=Project.empty(name:"MIDI")
    var editPosition: Double = 0
    func load(_ project:Project) throws {self.project=project}
    func snapshot() throws -> ShowSnapshot {ShowSnapshot(project:project,transport:TransportState(playing:false,songId:project.songs.first?.id,position:editPosition,editPosition:editPosition,queue:QueueState(),loop:LoopState(enabled:false),subPlay:SubPlayState(playing:false,position:0)))}
    func playbackSnapshot() throws -> PlaybackSnapshot {PlaybackSnapshot(transport:try snapshot().transport)}
    func applyProjectEdit(_ value:Project) throws {try value.validate();project=value}
    func setRecordingChannels(_ track: UUID, channel: Int) throws {
        if channel == TrackRecordingMode.midi.rawValue {
            let slot = project.songs[0].tracks[0].midiInput
            project.songs[0].selectMIDIInput(slot, forTrack: 0, clearLineInput: true)
        }
        project.songs[0].tracks[0].recordingChannels = channel
    }
    func setMIDIInput(_ track: UUID, slot: Int) throws {
        project.songs[0].selectMIDIInput(slot == 0 ? nil : slot, forTrack: 0)
    }
    func addRecordedClip(_ clip: AudioClip, track: UUID) throws { project.songs[0].tracks[0].clips.append(clip); project.songs[0].duration = max(project.songs[0].duration, clip.startTime + clip.duration) }
    func insertAudioTracks(_ tracks: [Track], song: UUID) throws {
        guard let index = project.songs.firstIndex(where: { $0.id == song }) else { return }
        for track in tracks {
            if let row = project.songs[index].tracks.firstIndex(where: { $0.id == track.id }) { project.songs[index].tracks[row].clips += track.clips }
            else { project.songs[index].tracks.append(track) }
        }
    }
    func execute(_ command:ShowCommand,target:UUID?,value:Double) throws { if command == .editSeek { editPosition = value } }
    func addTrack(id:UUID,name:String,role:TrackRole) throws {}
    func advance(_ elapsed:Double) {}
    func finishCurrentSong(_ enabled:Bool) {}
}

extension MIDIItemTests {
    private func ownedRecordingProject() -> Project {
        var project = Project.empty(name: "Owned MIDI capture")
        let group = Part(id: UUID(), name: "Unified", startTime: 0, endTime: 30)
        let a = Part(id: UUID(), name: "A", startTime: 0, endTime: 10, parentRegionID: group.id)
        let b = Part(id: UUID(), name: "B", startTime: 10, endTime: 30, parentRegionID: group.id)
        project.songs[0].bpm = 120
        project.songs[0].duration = 60
        project.songs[0].regionOwnershipInitialized = true
        project.songs[0].timeSettings = ProjectTimeSettings()
        project.songs[0].timeSettings?.timebase = .relative
        project.songs[0].parts = [a, b, group]
        project.songs[0].tracks = [Track(id: UUID(), name: "MIDI", role: .keys)]
        project.songs[0].markers = [
            TimelineMarker(id: UUID(), name: "A", position: 0, color: 0, regionOwnerID: a.id, tempoBPM: 120, tempoReferenceBPM: 120),
            TimelineMarker(id: UUID(), name: "A internal", position: 6, color: 0, regionOwnerID: a.id, tempoBPM: 180, tempoReferenceBPM: 120),
            TimelineMarker(id: UUID(), name: "B", position: 10, color: 0, regionOwnerID: b.id, tempoBPM: 240, tempoReferenceBPM: 120),
            TimelineMarker(id: UUID(), name: "B internal", position: 12, color: 0, regionOwnerID: b.id, tempoBPM: 60, tempoReferenceBPM: 120)
        ]
        return project
    }
    func testRecordingKeepsOwningSongTempoThroughFollowingSong() throws {
        let song = ownedRecordingProject().songs[0]
        var take = MIDIRecordingTake(track: song.tracks[0].id, song: song, startTime: 8)
        take.receive(source: 1, status: 0x90, number: 60, value: 100, position: 9)
        take.receive(source: 1, status: 0x91, number: 64, value: 90, position: 9.5)
        take.receive(source: 1, status: 0x80, number: 60, value: 0, position: 13)
        let clip = try XCTUnwrap(take.finish(at: 14))
        XCTAssertEqual(clip.regionOwnerID, song.parts[0].id)
        XCTAssertEqual(clip.midi?.sourceBPM, 120)
        XCTAssertEqual(clip.midi?.notes[0].start, 3)
        XCTAssertEqual(clip.midi?.notes[0].length, 12)
        let notes = song.midiPlaybackNotes(in: clip)
        XCTAssertEqual(notes.count, 2)
        XCTAssertEqual(notes[0].start, 9, accuracy: 1e-8)
        XCTAssertEqual(notes[0].end, 13, accuracy: 1e-8)
        XCTAssertEqual(notes[1].start, 9.5, accuracy: 1e-8)
        XCTAssertEqual(notes[1].end, 14, accuracy: 1e-8, "finish must use the same owner as note-on and note-off")
    }
    @MainActor func testRecordedMIDIPreservesFrozenOwnerAndLooseStateThroughFinalization() throws {
        for start in [8.0, 32.0] {
            let original = ownedRecordingProject()
            let song = original.songs[0], track = song.tracks[0].id
            var take = MIDIRecordingTake(track: track, song: song, startTime: start)
            take.receive(source: 1, status: 0x90, number: 60, value: 100, position: start + 0.25)
            take.receive(source: 1, status: 0x80, number: 60, value: 0, position: start + 1.5)
            let clip = try XCTUnwrap(take.finish(at: start + 2))
            var changed = original
            // Simulate a region moving away from an owned take, or over a loose take.
            changed.songs[0].parts[0].startTime = start == 8 ? 40 : 30
            changed.songs[0].parts[0].endTime = start == 8 ? 50 : 40
            changed.songs[0].parts[2].endTime = 60
            let show = try ShowController(executor: MIDIEditExecutor(), persistence: MemoryProjectStore(), initialProject: changed)
            show.addRecordedClip(clip, track: track)
            let inserted = try XCTUnwrap(show.current?.tracks[0].clips.first)
            XCTAssertEqual(inserted, clip)
            XCTAssertEqual(inserted.regionOwnerID, start == 8 ? song.parts[0].id : nil)
            show.undo(); XCTAssertEqual(show.current?.tracks[0].clips, [])
            show.redo(); XCTAssertEqual(show.current?.tracks[0].clips, [clip])
            let reopened = try ProjectDocumentCodec.decode(ProjectDocumentCodec.encode(show.snapshot.project))
            XCTAssertEqual(reopened.songs[0].tracks[0].clips, [clip])
        }
    }
    @MainActor func testCreateMIDIUsesTheSameOwnedProbeAsPlayback() throws {
        var project = ownedRecordingProject()
        let track = project.songs[0].tracks[0].id, a = project.songs[0].parts[0].id, b = project.songs[0].parts[1].id
        // A foreign marker is ignored by A's tempo map, but remains the global active BPM.
        project.songs[0].markers?.append(TimelineMarker(id: UUID(), name: "Foreign", position: 7, color: 0, regionOwnerID: b, tempoBPM: 240, tempoReferenceBPM: 120))
        let show = try ShowController(executor: MIDIEditExecutor(), persistence: MemoryProjectStore(), initialProject: project)
        let id = try XCTUnwrap(show.addMIDIItem(track: track, start: 8, duration: 30))
        let clip = try XCTUnwrap(show.current?.tracks[0].clips.first { $0.id == id })
        XCTAssertEqual(clip.regionOwnerID, a, "a tail beyond both B and the unified end still belongs to its onset")
        XCTAssertEqual(clip.midi?.sourceBPM, 160, "source BPM must divide by the owned playback rate of 1.5, not the foreign global rate of 2")
        show.undo(); XCTAssertEqual(show.current?.tracks[0].clips, [])
        show.redo(); XCTAssertEqual(show.current?.tracks[0].clips, [clip])
    }
    @MainActor func testAudioImportAndRecordingAcquireOwnerFromOnsetOnly() throws {
        let project = ownedRecordingProject(), song = project.songs[0]
        let track = song.tracks[0].id, owner = song.parts[0].id
        let show = try ShowController(executor: MIDIEditExecutor(), persistence: MemoryProjectStore(), initialProject: project)
        let recorded = AudioClip(id: UUID(), name: "Audio take", startTime: 8, duration: 30, audioFile: AudioFile(path: "Stems/take.wav"))
        show.addRecordedClip(recorded, track: track)
        var importedTrack = song.tracks[0]
        importedTrack.clips = [AudioClip(id: UUID(), name: "Imported", startTime: 9, duration: 30, audioFile: AudioFile(path: "Stems/import.wav"))]
        try show.insertAudioTracks([importedTrack], song: song.id, project: project.id)
        XCTAssertEqual(show.current?.tracks[0].clips.map(\.regionOwnerID), [owner, owner])
    }
    func testDisunifyingAndLegacyMovementKeepCrossingMIDITailWithOnsetSong() throws {
        var project = ownedRecordingProject()
        let a = project.songs[0].parts[0].id, group = project.songs[0].parts[2].id
        let clip = AudioClip(id: UUID(), name: "Crossing MIDI", startTime: 8, duration: 30, midi: MIDIItem(), regionOwnerID: group)
        var loose = clip; loose.id = UUID(); loose.regionOwnerID = nil
        project.songs[0].tracks[0].clips = [clip, loose]
        try project.disunifyRegion(group)
        XCTAssertEqual(project.songs[0].tracks[0].clips[0].regionOwnerID, a)
        XCTAssertNil(project.songs[0].tracks[0].clips[1].regionOwnerID)
        XCTAssertEqual(project.songs[0].tracks[0].clips.map(\.duration), [30, 30])

        var legacy = ownedRecordingProject().songs[0]
        legacy.regionOwnershipInitialized = nil
        legacy.tracks[0].clips = [loose]
        let moved = legacy.previewMovingRegion(legacy.parts[2].id, to: 40)
        XCTAssertEqual(moved.tracks[0].clips[0].startTime, 48, "legacy preview uses the same onset membership as native initialization")
        XCTAssertEqual(moved.tracks[0].clips[0].duration, 30)
    }
    func testRecordingPreservesNoteOffZeroVelocityChannelsAndHeldNotes() throws {
        let song = Project.empty(name: "Capture").songs[0]
        var take = MIDIRecordingTake(track: UUID(), song: song, startTime: 10)
        take.receive(source: 1, status: 0x90, number: 60, value: 88, position: 9)
        take.receive(source: 1, status: 0x90, number: 60, value: 88, position: 10.25)
        take.receive(source: 1, status: 0x91, number: 60, value: 99, position: 10.5)
        take.receive(source: 1, status: 0x80, number: 60, value: 0, position: 11)
        take.receive(source: 1, status: 0x91, number: 60, value: 0, position: 11.5)
        take.receive(source: 2, status: 0x9f, number: 64, value: 100, position: 11.75)
        let clip = try XCTUnwrap(take.finish(at: 12))
        try clip.midi?.validate()
        XCTAssertNil(clip.audioFile)
        XCTAssertEqual(clip.startTime, 10); XCTAssertEqual(clip.duration, 2)
        let playback = song.midiPlaybackNotes(in: clip)
        XCTAssertEqual(playback.count, 3)
        XCTAssertEqual(playback.map(\.channel), [1, 2, 16])
        XCTAssertEqual(playback.map(\.velocity), [88, 99, 100])
        XCTAssertEqual(playback[0].start, 10.25, accuracy: 0.000001)
        XCTAssertEqual(playback[0].end, 11, accuracy: 0.000001)
        XCTAssertEqual(playback[1].end, 11.5, accuracy: 0.000001)
        XCTAssertEqual(playback[2].end, 12, accuracy: 0.000001)
    }
    func testLoopRecordingPreservesPassesAndSustainedKeys() throws {
        let cycle = try XCTUnwrap(RecordingCycle(loop: LoopState(enabled: true, start: 4, end: 6)))
        XCTAssertNil(RecordingCycle(loop: LoopState(enabled: false, start: 4, end: 6)))
        XCTAssertNil(RecordingCycle(loop: LoopState(enabled: true, start: 6, end: 4)))
        XCTAssertNil(RecordingCycle(4...4))
        XCTAssertEqual(cycle.transportDeviation(from: 5.9, to: 4.05, advance: 0.15, wrapped: true), 0, accuracy: 1e-8)
        XCTAssertEqual(cycle.transportDeviation(from: 5.9, to: 4.05, advance: 0.10, wrapped: true), 0.05, accuracy: 1e-8)
        XCTAssertEqual(cycle.transportDeviation(from: 5.9, to: 4.05, advance: 0.15, wrapped: false), 2, accuracy: 1e-8)
        XCTAssertEqual(cycle.transportDeviation(from: 4.1, to: 4.3, advance: 4.2, wrapped: true), 0, accuracy: 1e-8)
        XCTAssertEqual(cycle.transportDeviation(from: 4.3, to: 5.6, advance: 0.1, wrapped: false), 1.2, accuracy: 1e-8)
        XCTAssertEqual(cycle.pass(start: 5, elapsed: 1).position, 4)
        XCTAssertEqual(cycle.pass(start: 5, elapsed: 3).index, 2)
        let captured = 5.125
        let last = cycle.pass(start: 5, elapsed: captured)
        XCTAssertEqual(last.index, 3)
        XCTAssertEqual(last.position, 4.125)
        let segments = (0...last.index).map { cycle.segment(start: 5, index: $0) }
        XCTAssertEqual(segments.map(\.offset), [0,1,3,5])
        XCTAssertEqual(segments.map { min($0.limit,captured-$0.offset) }, [1,2,2,0.125])

        let song = Project.empty(name: "Loop recording").songs[0], track = UUID()
        var first = MIDIRecordingTake(track: track, song: song, startTime: 5)
        first.receive(source: 1, status: 0x92, number: 60, value: 87, position: 5.5)
        first.receive(source: 1, status: 0xb2, number: 64, value: 127, position: 5.7)
        first.receive(source: 1, status: 0x82, number: 60, value: 0, position: 5.8)
        var second = MIDIRecordingTake(track: track, song: song, startTime: 4)
        first.continueHeldNotes(into: &second)
        let a = try XCTUnwrap(first.finish(at: 6))
        XCTAssertEqual(second.previewHeld.first?.start, 4)
        second.receive(source: 1, status: 0xb2, number: 64, value: 0, position: 4.25)
        let b = try XCTUnwrap(second.finish(at: 4.5))
        XCTAssertNotEqual(a.id, b.id)
        XCTAssertNotEqual(a.midi?.notes.first?.id, b.midi?.notes.first?.id)
        XCTAssertEqual(b.midi?.notes.first?.velocity, 87)
        XCTAssertEqual(b.midi?.notes.first?.channel, 3)
        XCTAssertEqual(song.midiPlaybackNotes(in: b).first?.end ?? 0, 4.25, accuracy: 0.000001)
    }

    func testRecordingSustainRetriggerAllNotesOffAndEmptyTake() throws {
        let song = Project.empty(name: "Capture").songs[0]
        var empty = MIDIRecordingTake(track: UUID(), song: song, startTime: 0)
        let emptyClip = try XCTUnwrap(empty.finish(at: 4))
        XCTAssertEqual(emptyClip.duration, 4)
        XCTAssertEqual(emptyClip.midi?.notes, [])
        var take = MIDIRecordingTake(track: UUID(), song: song, startTime: 0)
        take.receive(source: 1, status: 0xb0, number: 64, value: 127, position: 0)
        take.receive(source: 1, status: 0x90, number: 60, value: 88, position: 0)
        take.receive(source: 1, status: 0x80, number: 60, value: 0, position: 0.5)
        take.receive(source: 1, status: 0xb0, number: 64, value: 0, position: 1)
        take.receive(source: 1, status: 0x90, number: 60, value: 90, position: 1)
        take.receive(source: 1, status: 0x90, number: 60, value: 92, position: 1.5)
        take.receive(source: 1, status: 0xb0, number: 123, value: 0, position: 2)
        let clip = try XCTUnwrap(take.finish(at: 3))
        let playback = song.midiPlaybackNotes(in: clip)
        XCTAssertEqual(playback.count, 3)
        XCTAssertEqual(playback.map(\.end), [1, 1.5, 2])
    }
    func testRecordingAcrossTempoMarkersKeepsPerformedTimelineTiming() throws {
        var song = Project.empty(name: "Capture tempo").songs[0]
        song.bpm = 120; song.timeSettings = ProjectTimeSettings()
        song.markers = [TimelineMarker(id: UUID(), name: "Tempo", position: 2, color: 0x999999, tempoBPM: 240)]
        for start in [1.0, 2.5] {
            var take = MIDIRecordingTake(track: UUID(), song: song, startTime: start)
            take.receive(source: 1, status: 0x90, number: 60, value: 100, position: start + 0.25)
            take.receive(source: 1, status: 0x80, number: 60, value: 0, position: start + 2)
            let clip = try XCTUnwrap(take.finish(at: start + 3))
            let notes = song.midiPlaybackNotes(in: clip)
            XCTAssertEqual(notes.count, 1)
            XCTAssertEqual(notes[0].start, start + 0.25, accuracy: 0.000001)
            XCTAssertEqual(notes[0].end, start + 2, accuracy: 0.000001)
        }
    }
    @MainActor func testRecordingModeAndCapturedTakeUndoRedoAndEncryptedReopen() throws {
        let executor = MIDIEditExecutor()
        var project = Project.empty(name: "Captured MIDI")
        let track = Track(id: UUID(), name: "MIDI", role: .keys)
        project.songs[0].tracks = [track]
        let show = try ShowController(executor: executor, persistence: MemoryProjectStore(), initialProject: project)
        show.preferredInstrumentMIDIInput = { 1 }
        XCTAssertEqual(track.recordingMode, .stereo)
        show.setRecordingChannels(track.id, channel: TrackRecordingMode.midi.rawValue)
        XCTAssertEqual(show.current?.tracks[0].recordingMode, .midi)
        XCTAssertEqual(show.current?.tracks[0].midiInput, 1)
        var take = MIDIRecordingTake(track: track.id, song: show.current!, startTime: 1)
        take.receive(source: 1, status: 0x95, number: 64, value: 80, position: 1)
        let clip = try XCTUnwrap(take.finish(at: 2))
        show.addRecordedClip(clip, track: track.id)
        XCTAssertEqual(show.current?.tracks[0].clips, [clip])
        show.undo(); XCTAssertEqual(show.current?.tracks[0].clips, [])
        show.redo(); XCTAssertEqual(show.current?.tracks[0].clips, [clip])
        let reopened = try ProjectDocumentCodec.decode(ProjectDocumentCodec.encode(show.snapshot.project))
        XCTAssertEqual(reopened, show.snapshot.project)
        XCTAssertEqual(reopened.songs[0].tracks[0].recordingMode, .midi)
        XCTAssertEqual(reopened.songs[0].tracks[0].clips[0].midi?.notes[0].channel, 6)
        show.setRecordingChannels(track.id, channel: 1)
        XCTAssertEqual(show.current?.tracks[0].recordingMode, .mono)
        show.setRecordingChannels(track.id, channel: 2)
        XCTAssertEqual(show.current?.tracks[0].recordingMode, .stereo)
        show.setRecordingChannels(track.id, channel: 3)
        XCTAssertEqual(show.current?.tracks[0].recordingMode, .stereo)
    }
}
extension MIDIItemTests {
    func testLargeFiniteClipGainSaturatesMIDIVelocityBeforeIntegerConversion() throws {
        var project = Project.empty(name: "MIDI gain")
        let note = MIDINote(start: 0, length: 1, pitch: 60, velocity: 64)
        var clip = AudioClip(id: UUID(), name: "MIDI", startTime: 0, duration: 1, waveform: [])
        clip.midi = MIDIItem(notes: [note])
        var track = Track(id: UUID(), name: "MIDI", role: .keys)
        for (gain, expected) in [(0.0, nil), (0.5, 32), (1.0, 64), (2.0, 127), (1e300, 127), (Double.greatestFiniteMagnitude, 127)] as [(Double, Int?)] {
            clip.gain = gain
            track.clips = [clip]; project.songs[0].tracks = [track]
            try project.validate()
            XCTAssertEqual(clip.midiPlaybackNotes().first?.velocity, expected)
            XCTAssertEqual(clip.midiDisplayNotes().first?.velocity, 64)
        }
    }
    @MainActor func testCreateEditUndoRedoEncryptedSaveResizeAndSplit() throws {
        let executor=MIDIEditExecutor()
        var project=Project.empty(name:"MIDI")
    var editPosition: Double = 0
        let track=Track(id:UUID(),name:"Piano",role:.keys);project.songs[0].tracks=[track]
        let show=try ShowController(executor:executor,persistence:MemoryProjectStore(),initialProject:project)
        let id=try XCTUnwrap(show.addMIDIItem(track:track.id,start:2,duration:2))
        XCTAssertEqual(show.snapshot.transport.editPosition,4)
        var midi=MIDIItem(notes:[MIDINote(start:0,length:2,pitch:60)],sourceBPM:120)
        show.setMIDIItem(id,midi:midi)
        XCTAssertEqual(show.current?.tracks[0].clips[0].midi,midi)
        show.undo();XCTAssertEqual(show.current?.tracks[0].clips[0].midi?.notes,[])
        show.redo();XCTAssertEqual(show.current?.tracks[0].clips[0].midi,midi)
        midi.notes.append(MIDINote(start:6,length:2,pitch:64));show.setMIDIItem(id,midi:midi)
        XCTAssertEqual(show.current?.tracks[0].clips[0].duration,4,"drawing beyond the item extends it")
        let saved=try ProjectDocumentCodec.encode(show.snapshot.project)
        XCTAssertEqual(try ProjectDocumentCodec.decode(saved),show.snapshot.project)
        show.resizeItem(id,start:2.5,end:5)
        let trimmed=try XCTUnwrap(show.current?.tracks[0].clips[0]);XCTAssertEqual(trimmed.loopLength,4);XCTAssertEqual(trimmed.sourceOffset,0.5)
        show.resizeItem(id,start:1,end:5)
        let extended=try XCTUnwrap(show.current?.tracks[0].clips[0]);XCTAssertEqual(extended.midiPlaybackNotes().map(\.start),[1,2]);XCTAssertEqual(extended.midi,midi)
        show.splitItems([id],at:3)
        XCTAssertEqual(show.current?.tracks[0].clips.count,2);XCTAssertTrue(show.current!.tracks[0].clips.allSatisfy{$0.midi != nil})
        show.canExecute={false};XCTAssertNil(show.addMIDIItem(track:track.id))
    }
    func testTimelineMIDIExtensionLoopsOriginalNotesBothDirections() throws {
        let midi = MIDIItem(notes: [MIDINote(start: 0, length: 1, pitch: 60), MIDINote(start: 2, length: 1, pitch: 67)], sourceBPM: 120)
        let original = AudioClip(id: UUID(), name: "Pattern", startTime: 10, duration: 2, midi: midi)
        let right = original.resized(start: 10, end: 16)
        XCTAssertEqual(right.loopLength, 2); XCTAssertEqual(right.loopStart, 0)
        XCTAssertEqual(right.midiPlaybackNotes().map(\.start).sorted(), [10,11,12,13,14,15])
        let left = original.resized(start: 6, end: 12)
        XCTAssertEqual(left.midiPlaybackNotes().map(\.start).sorted(), [6,7,8,9,10,11])
        XCTAssertEqual(left.midi, midi); XCTAssertEqual(right.midi, midi)
        XCTAssertEqual(left.resized(start: 10, end: 12).midiPlaybackNotes(), original.midiPlaybackNotes())
    }
}

extension MIDIItemTests {
    func testMIDIExportRoundTripRetainsTrimRateChannelsAndMutedNotes() throws {
        var clip = AudioClip(id: UUID(), name: "Teclado ç", startTime: 30, duration: 1.5,
            midi: MIDIItem(notes: [MIDINote(start: 0, length: 4, pitch: 60, velocity: 80, channel: 3),
                                   MIDINote(start: 4, length: 4, pitch: 64, velocity: 100, channel: 16)]))
        clip.sourceOffset = 1; clip.playbackRate = 2; clip.muted = true; clip.gain = 0
        let file = try StandardMIDIFileImport.read(MIDIItemExport.data(for: clip))
        let notes = file.tracks.flatMap(\.notes)
        XCTAssertEqual(notes.count, 2)
        XCTAssertEqual(notes.map(\.channel), [3, 16])
        XCTAssertEqual(notes.map(\.velocity), [80, 100])
        XCTAssertEqual(file.seconds(atBeat: notes[0].start), 0, accuracy: 0.001)
        XCTAssertEqual(file.seconds(atBeat: notes[0].end), 0.5, accuracy: 0.001)
        XCTAssertEqual(file.seconds(atBeat: notes[1].start), 0.5, accuracy: 0.001)
        XCTAssertEqual(file.seconds(atBeat: notes[1].end), 1.5, accuracy: 0.001)
    }
    func testMIDIExportRepeatsAndEmptyItemAreReadable() throws {
        var clip = AudioClip(id: UUID(), name: "Loop", startTime: 10, duration: 3,
            midi: MIDIItem(notes: [MIDINote(start: 0, length: 1, pitch: 60)]))
        clip.loopLength = 1
        let file = try StandardMIDIFileImport.read(MIDIItemExport.data(for: clip))
        XCTAssertEqual(file.tracks.flatMap(\.notes).count, 3)
        clip.midi?.notes = []
        XCTAssertNoThrow(try StandardMIDIFileImport.read(MIDIItemExport.data(for: clip)))
    }
    func testRecordingNamesStartWithPlainTrackNameAndSkipUsedNames() {
        var names = RecordingNames(directory: nil, clips: [AudioClip(id: UUID(), name: "Piano - 001", startTime: 0, duration: 1)])
        XCTAssertEqual(names.allocate(track: "Piano"), "Piano")
        XCTAssertEqual(names.allocate(track: "Piano"), "Piano - 002")
        XCTAssertEqual(names.allocate(track: "PIANO"), "PIANO - 003")
        XCTAssertEqual(names.allocate(track: "Baixo"), "Baixo")
    }
}
