#if os(macOS)
import XCTest
@testable import JarasApplication

final class ReaperProjectImportTests: XCTestCase {
    func testIgnoredItemsReportTheirSourceFilesAndIndividualReasonsWithoutBlockingRecovery() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try fixture("""
        <REAPER_PROJECT 0.1
          <TRACK
            NAME "Órgãos %"
            <ITEM
              POSITION nan
              LENGTH 3
              NAME "Broken position"
              <SOURCE WAVE
                FILE "A/Órgão % 1.wav"
              >
            >
            <ITEM
              POSITION 4
              LENGTH 3
              PLAYRATE invalid
              <SOURCE SECTION
                <SOURCE WAVE
                  FILE "B/Órgão % 2.wav"
                >
              >
            >
            <ITEM
              POSITION 8
              LENGTH 3
              <SOURCE UNKNOWN
                FILE "C/Unsupported.xyz"
              >
            >
            <ITEM
              POSITION 12
              LENGTH 3
              <SOURCE WAVE
                FILE "Survives.wav"
              >
            >
          >
        >
        """, in: directory)
        let result = try ReaperProjectImporter.read(source)
        XCTAssertEqual(result.project.songs[0].tracks[0].clips.count, 1)
        for path in ["A/Órgão % 1.wav", "B/Órgão % 2.wav"] {
            let notice = try XCTUnwrap(result.warnings.first { $0.contains(path) })
            XCTAssertTrue(notice.contains("Órgãos %") && notice.contains("Invalid numeric value"), notice)
        }
        let unsupported = try XCTUnwrap(result.warnings.first { $0.contains("C/Unsupported.xyz") })
        XCTAssertTrue(unsupported.contains("Unsupported REAPER source type: UNKNOWN"))
        try result.project.validate()
    }
    func testImportedTimecodeRetainsRateAndItsOriginalFPSAndOffset() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = try fixture("""
        <REAPER_PROJECT 0.1
          TEMPO 120 4 4
          <TRACK
            NAME TIMECODE
            <ITEM
              POSITION 5
              LENGTH 7
              PLAYRATE 1.159123456789 1 0
              SOFFS 2
              <SOURCE LTC
                STARTTIME 3600
                FRAMERATE 25 0
                SEND 2
                USERDATA 0 0 0 0
              >
            >
          >
        >
        """, in: directory)
        let result = try ReaperProjectImporter.read(file)
        let clip = try XCTUnwrap(result.project.songs[0].tracks[0].clips.first)
        XCTAssertEqual(clip.audioRate, 1.159123456789)
        XCTAssertEqual(clip.timecode?.frameRate, 25)
        XCTAssertEqual(clip.timecode?.offset, 3602)
        XCTAssertFalse(result.warnings.contains { $0.contains("Timecode") })
    }
    func testImportedTakeRateKeepsFullDoublePrecisionThroughProjectSave() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try fixture("""
        <REAPER_PROJECT 0.1
          TEMPO 146 4 4
          <TRACK
            NAME "Precision reference"
            <ITEM
              POSITION 0.667123456789
              LENGTH 184.66123456789
              SOFFS 0.123456789012345
              PLAYRATE 1.1234567890123456 1 0
              <SOURCE WAVE
                FILE "missing-reference.wav"
              >
            >
          >
        >
        """, in: directory)
        let imported = try ReaperProjectImporter.read(source).project
        let clip = try XCTUnwrap(imported.songs[0].tracks.first(where: { $0.kind == .standard })?.clips.first)
        let expected = 1.1234567890123456
        XCTAssertEqual(clip.audioRate.bitPattern, expected.bitPattern)
        let saved = try JSONEncoder().encode(imported)
        let reopened = try JSONDecoder().decode(Project.self, from: saved)
        let restored = try XCTUnwrap(reopened.songs[0].tracks.first(where: { $0.kind == .standard })?.clips.first)
        XCTAssertEqual(restored.audioRate.bitPattern, expected.bitPattern)
        XCTAssertEqual(restored.duration, 184.66123456789)
        XCTAssertEqual(Double(ItemRateSettings(baseBPM: 146, rate: restored.audioRate).rateText)?.bitPattern, expected.bitPattern)
    }
    func testItemEdgesExtendedBeforeTheMediaStartWhereTheAudioBegins() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try fixture("""
        <REAPER_PROJECT 0.1
          TEMPO 120 4 4
          <TRACK
            NAME "Edges"
            <ITEM
              POSITION 0.5
              LENGTH 5.5
              LOOP 0
              FADEIN 1 2 0
              FADEOUT 1 0.25 0
              NAME "Extended"
              SOFFS -1.5
              <SOURCE WAVE
                FILE "tone.wav"
              >
              <VOLENV
                ACT 1
                VIS 0 1 1
                PT 0 0.5 0
                PT 3 1 0
              >
            >
            <ITEM
              POSITION 10
              LENGTH 3
              LOOP 0
              NAME "Fast"
              SOFFS -1
              PLAYRATE 2 1 0
              <SOURCE WAVE
                FILE "tone.wav"
              >
            >
            <ITEM
              POSITION 20
              LENGTH 6
              LOOP 1
              NAME "Looped"
              SOFFS -1
              <SOURCE SECTION
                LENGTH 4
                STARTPOS 2
                MODE 0
                <SOURCE WAVE
                  FILE "tone.wav"
                >
              >
            >
            <ITEM
              POSITION 30
              LENGTH 1
              LOOP 0
              NAME "Only silence"
              SOFFS -2
              <SOURCE WAVE
                FILE "tone.wav"
              >
            >
          >
        >
        """, in: directory)
        let result = try ReaperProjectImporter.read(source)
        let clips = try XCTUnwrap(result.project.songs[0].tracks.first(where: { $0.kind == .standard })).clips
        XCTAssertEqual(clips.map(\.name), ["Extended", "Fast", "Looped"])
        // The silent 1.5 s before the media is dropped; the audio stays at 2-6 s.
        XCTAssertEqual(clips[0].startTime, 2, accuracy: 1e-9)
        XCTAssertEqual(clips[0].duration, 4, accuracy: 1e-9)
        XCTAssertEqual(clips[0].sourceOffset, 0)
        XCTAssertEqual(clips[0].fadeIn ?? -1, 0.5, accuracy: 1e-9)
        XCTAssertEqual(clips[0].fadeOut ?? -1, 0.25, accuracy: 1e-9)
        // Take volume keeps its source-time curve from the media start on.
        let volume = try XCTUnwrap(clips[0].automation?.envelopes.first)
        XCTAssertEqual(volume.points.map(\.time), [0, 1.5])
        XCTAssertEqual(volume.points[0].value, volume.value(at: 0))
        // Source seconds are timeline seconds times the rate: 1 s of source is 0.5 s here.
        XCTAssertEqual(clips[1].startTime, 10.5, accuracy: 1e-9)
        XCTAssertEqual(clips[1].duration, 2.5, accuracy: 1e-9)
        XCTAssertEqual(clips[1].sourceOffset, 0)
        // A looped item wraps into its section instead of moving.
        XCTAssertEqual(clips[2].startTime, 20)
        XCTAssertEqual(clips[2].duration, 6)
        XCTAssertEqual(clips[2].loopStart, 2)
        XCTAssertEqual(clips[2].loopLength, 4)
        XCTAssertEqual(clips[2].sourceOffset, 5, accuracy: 1e-9)
        XCTAssertTrue(result.warnings.contains { $0.contains("Only silence") && $0.contains("Item holds only the silence before its media start.") })
        try result.project.validate()
    }
    private func fixture(_ text: String, in directory: URL) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("Migration.rpp")
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
    func testEmptyTakesDoNotHideVideoOrMissingAudioOnOrdinaryTracks() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try fixture("""
        <REAPER_PROJECT 0.1
          <TRACK
            NAME Audio
            <ITEM
              POSITION 0
              LENGTH 2
            >
            <ITEM
              POSITION 2
              LENGTH 2
              <SOURCE VIDEO
                FILE "movie.mp4"
              >
            >
            <ITEM
              POSITION 4
              LENGTH 2
              <SOURCE WAVE
                FILE "Stems/missing.wav"
              >
            >
          >
        >
        """, in: directory)
        let result = try ReaperProjectImporter.read(source)
        XCTAssertEqual(result.project.songs[0].tracks[0].clips.count, 2)
        XCTAssertEqual(result.project.songs[0].tracks[0].clips[0].audioFile?.path, "Videos/movie.mp4")
        XCTAssertEqual(result.project.songs[0].tracks[0].clips[1].audioFile?.path, "Stems/missing.wav")
        XCTAssertFalse(result.warnings.contains { $0.contains("unsupported sources") })
    }
    func testVideosOnCustomNamedTracksKeepSectionsAndProjectionPriority() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try fixture("""
        <REAPER_PROJECT 0.1
          <TRACK
            NAME "Teleprompt 1"
            <ITEM
              POSITION 0
              LENGTH 30
              <SOURCE VIDEO
                FILE "lyrics.mov"
              >
            >
          >
          <TRACK
            NAME "Abertura do show"
            <ITEM
              POSITION 10
              LENGTH 3
              SOFFS 1
              PLAYRATE 2 1 0
              VOLPAN 0.5 -0.25 1
              FADEIN 1 0.1
              FADEOUT 1 0.2
              LOOP 1
              <SOURCE SECTION
                STARTPOS 5
                LENGTH 8
                <SOURCE VIDEO
                  FILE "intro.mp4"
                >
              >
            >
          >
          <TRACK
            NAME "Fundo do palco"
            <ITEM
              POSITION 10
              LENGTH 20
              <SOURCE WAVE
                FILE "backdrop.MOV"
              >
            >
          >
        >
        """, in: directory)
        let result = try ReaperProjectImporter.read(source)
        let song = result.project.songs[0]
        let intro = try XCTUnwrap(song.tracks.first { $0.name == "Abertura do show" }?.clips.first)
        XCTAssertEqual(intro.audioFile?.path, "Videos/intro.mp4")
        XCTAssertEqual(intro.startTime, 10); XCTAssertEqual(intro.duration, 3)
        XCTAssertEqual(intro.sourceOffset, 6); XCTAssertEqual(intro.playbackRate, 2)
        XCTAssertEqual(intro.loopStart, 5); XCTAssertEqual(intro.loopLength, 8)
        XCTAssertEqual(intro.gain, 0.5); XCTAssertEqual(intro.pan, -0.25)
        XCTAssertEqual(intro.fadeIn, 0.1); XCTAssertEqual(intro.fadeOut, 0.2)
        XCTAssertEqual(song.firstProjectionItem(at: 10)?.id, intro.id)
        XCTAssertEqual(song.firstProjectionItem(at: 13)?.audioFile?.path, "Videos/backdrop.MOV")
        XCTAssertNil(song.firstProjectionItem(at: 0))
        XCTAssertEqual(song.firstProjectionItem(at: 10, trackKind: .teleprompt)?.audioFile?.path, "Videos/lyrics.mov")
        XCTAssertEqual(result.media.count, 3)
        XCTAssertEqual(try ProjectDocumentCodec.decode(ProjectDocumentCodec.encode(result.project)), result.project)
        XCTAssertTrue(result.warnings.isEmpty, result.warnings.joined(separator: "\n"))
    }
    func testThreeNestedFoldersKeepImmediateParentsAndCloseMultipleLevels() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try fixture("""
        <REAPER_PROJECT 0.1
          <TRACK
            NAME Root
            ISBUS 1 1
          >
          <TRACK
            NAME Middle
            ISBUS 1 1
          >
          <TRACK
            NAME Inner
            ISBUS 1 1
          >
          <TRACK
            NAME Deepest
            ISBUS 2 -2
          >
          <TRACK
            NAME RootMember
            ISBUS 2 -1
          >
          <TRACK
            NAME Outside
            ISBUS 0 0
          >
        >
        """, in: directory)
        let result = try ReaperProjectImporter.read(source)
        let song = result.project.songs[0], tracks = song.tracks
        XCTAssertEqual(tracks.map(\.name), ["Root", "Middle", "Inner", "Deepest", "RootMember", "Outside"])
        XCTAssertEqual(tracks.map(\.parentTrackID), [nil, tracks[0].id, tracks[1].id, tracks[2].id, tracks[0].id, nil])
        XCTAssertEqual(TrackHierarchy(tracks).ancestors(of: tracks[3].id), [tracks[2].id, tracks[1].id, tracks[0].id])
        XCTAssertEqual(tracks[3].outputPatches, [.masterGroup])
        XCTAssertEqual(tracks[5].outputPatches, [.master])
        XCTAssertEqual(song.trackGroupDepths[tracks[3].id], 3)
        let groups = Set(tracks.compactMap(\.parentTrackID))
        XCTAssertEqual(tracks.filter {
            $0.displayedInstrumentIcon(isGroup: groups.contains($0.id)) == Track.groupInstrumentIconID
        }.map(\.name), ["Root", "Middle", "Inner"])
        XCTAssertFalse(result.warnings.contains { $0.contains("Nested REAPER") })
        XCTAssertEqual(try ProjectDocumentCodec.decode(ProjectDocumentCodec.encode(result.project)), result.project)
    }
    func testMalformedTakeNestingFailsWithoutCrashingOrChangingSource() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let malformed = [
            "<TAKE_INLINE\nTAKE\n>\n",
            "<ITEM\nTAKE\n>\n",
            "<REAPER_PROJECT\n<TAKE_INLINE\nTAKE\n>\n>\n",
            "<REAPER_PROJECT\n<TRACK\n<TAKE_INLINE\nTAKE\n>\n>\n>\n",
            "<REAPER_PROJECT\n<TRACK\n<ITEM\nTAKE\n"
        ]
        for text in malformed {
            let source = try fixture(text, in: directory)
            let original = try Data(contentsOf: source)
            if !text.hasPrefix("<REAPER_PROJECT") {
                XCTAssertThrowsError(try ReaperProjectImporter.read(source))
            } else {
                let recovered = try ReaperProjectImporter.read(source)
                XCTAssertFalse(recovered.warnings.isEmpty, text)
                try recovered.project.validate()
            }
            XCTAssertEqual(try Data(contentsOf: source), original)
        }
    }
    func testTrackMixerVolumePanMuteIncludingFoldersSurvivesSave() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try fixture("""
        <REAPER_PROJECT 0.1 "7.0" 1
          <TRACK
            NAME "Folder"
            ISBUS 1 1
            VOLPAN 0.5 -1 1 -1
            MUTESOLO 1 0
          >
          <TRACK
            NAME "Boosted right"
            ISBUS 2 -1
            VOLPAN 1.9952623149688795 1 1 -1
            MUTESOLO 0 0
          >
          <TRACK
            NAME "Silent center"
            VOLPAN 0 0 1 -1
            MUTESOLO 0 0
          >
          <TRACK
            NAME "Partial balance"
            VOLPAN 0.125 0.35 1 -1
            MUTESOLO 1 0
          >
          <TRACK
            NAME "Default controls"
          >
        >
        """, in: directory)
        let original = try Data(contentsOf: url)
        let result = try ReaperProjectImporter.read(url)
        XCTAssertEqual(result.project.songs[0].projectTime.timebase, .relative)
        let tracks = result.project.songs[0].tracks
        XCTAssertEqual(tracks.map(\.volume), [0.5, 1.9952623149688795, 0, 0.125, 1])
        XCTAssertEqual(tracks.map(\.pan), [-1, 1, 0, 0.35, 0])
        XCTAssertEqual(tracks.map(\.mute), [true, false, false, true, false])
        XCTAssertEqual(tracks[1].parentTrackID, tracks[0].id)
        let destination = directory.appendingPathComponent("Mixer.jl")
        try ProjectMigration.save(result, to: destination)
        let loaded = try await ProjectStore(url: destination).load()
        XCTAssertEqual(loaded, result.project)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testOfflineArrangementAndRecovery() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try fixture(#"""
        <REAPER_PROJECT 0.1 "7.0" 1
          TEMPO 120 4 4
          MARKER 1 2 "Whole song" 1 16777471
          MARKER 1 12 "" 1
          MARKER 2 4 "Verse" 1
          MARKER 2 8 "" 1
          MARKER 1 3 "Cue" 0
          <TEMPOENVEX
            PT 0 120 1 262148
            PT 6 100 1
          >
          <TRACK
            NAME "Band"
            ISBUS 1 1
          >
          <TRACK
            NAME `Nested group`
            ISBUS 1 1
          >
          <TRACK
            NAME 'Guitar'
            ISBUS 2 -2
            VOLPAN 0.5 -0.25
            MUTESOLO 1 0
            <ITEM
              POSITION 4.25
              LENGTH 6.5
              SOFFS 1.125
              PLAYRATE 1.25 1 -3.25
              VOLPAN 0.8 0 2 -1
              MUTE 1
              NAME "Guitar item"
              FADEIN 1 0.1
              FADEOUT 1 0.2
              CHANMODE 3
              <SOURCE WAVE
                FILE "C:\Show\Guitar stereo.wav"
              >
            >
          >
        >
        """#, in: directory)
        let original = try Data(contentsOf: url)
        let result = try ReaperProjectImporter.read(url)
        let song = result.project.songs[0]
        XCTAssertEqual(song.tracks.count, 3)
        XCTAssertEqual(song.tracks[1].parentTrackID, song.tracks[0].id)
        XCTAssertEqual(song.tracks[2].parentTrackID, song.tracks[1].id)
        XCTAssertEqual(song.tracks[2].volume, 0.5)
        XCTAssertEqual(song.tracks[2].pan, -0.25)
        XCTAssertTrue(song.tracks[2].mute)
        let clip = try XCTUnwrap(song.tracks[2].clips.first)
        XCTAssertEqual(clip.startTime, 4.25)
        XCTAssertEqual(clip.duration, 6.5)
        XCTAssertEqual(clip.pitchSemitones, -3.25)
        XCTAssertEqual(clip.sourceOffset, 1.125)
        XCTAssertEqual(clip.audioRate, 1.25)
        XCTAssertEqual(clip.gain, 1.6)
        XCTAssertEqual(clip.channelMode, 1)
        XCTAssertEqual(clip.muted, true)
        XCTAssertEqual(song.parts.map(\.name), ["Whole song", "Cue", "Verse"])
        XCTAssertEqual(song.parts[1].parentRegionID, song.parts[0].id)
        XCTAssertEqual(song.markers?.filter { !$0.isTempo }.first?.position, 3)
        XCTAssertEqual(song.markers?.filter(\.isTempo).map(\.tempoBPM), [120, 100])
        let destination = directory.appendingPathComponent("CatLive.jl")
        try ProjectMigration.save(result, to: destination)
        let loaded = try await ProjectStore(url: destination).load()
        XCTAssertEqual(loaded, result.project)
        var timing = result.project
        GlobalProjectTiming(bpm: 180).applyOnOpen(to: &timing)
        XCTAssertEqual(timing, result.project)
        XCTAssertEqual(ProjectAudioRecovery.missingPaths(in: result.project, directory: directory), [clip.audioFile!.path])
        let search = directory.appendingPathComponent("Audio")
        try FileManager.default.createDirectory(at: search, withIntermediateDirectories: true)
        let bytes = Data("audio".utf8)
        try bytes.write(to: search.appendingPathComponent("Guitar stereo.wav"))
        let restored = try ProjectAudioRecovery.restore(result.project, directory: directory, searching: search)
        XCTAssertTrue(restored.remaining.isEmpty)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(clip.audioFile!.path)), bytes)
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertThrowsError(try ProjectMigration.save(result, to: destination))
    }
    func testAllTakeMediaCopyAndIndependentSameNames() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try fixture("""
        <REAPER_PROJECT 0.1
          <TRACK
            NAME Guitar
            <ITEM
              POSITION 2
              LENGTH 5
              NAME old
              <SOURCE WAVE
                FILE "old/Guitar.wav"
              >
              TAKE SEL
              NAME active
              SOFFS 3
              <SOURCE WAVE
                FILE "Media/Guitar.wav"
              >
            >
            <ITEM
              POSITION 10
              LENGTH 2
              <SOURCE WAVE
                FILE "Missing/Guitar.wav"
              >
            >
          >
        >
        """, in: directory)
        let audio = directory.appendingPathComponent("Media/Guitar.wav")
        try FileManager.default.createDirectory(at: audio.deletingLastPathComponent(), withIntermediateDirectories: true)
        let bytes = Data("original".utf8); try bytes.write(to: audio)
        let result = try ReaperProjectImporter.read(url)
        let clips = result.project.songs[0].tracks[0].clips
        XCTAssertEqual(clips.map(\.name), ["old", "active", "Guitar.wav"])
        XCTAssertEqual(clips[1].sourceOffset, 3)
        XCTAssertEqual(clips[0].startTime, clips[1].startTime)
        XCTAssertEqual(clips[0].duration, clips[1].duration)
        XCTAssertEqual(result.media.count, 3)
        XCTAssertNotEqual(clips[0].audioFile, clips[1].audioFile)
        XCTAssertEqual(result.media.filter { $0.source != nil }.count, 1)
        let destination = directory.appendingPathComponent("Out.jl")
        try ProjectMigration.save(result, to: destination)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(clips[1].audioFile!.path)), bytes)
        XCTAssertEqual(try Data(contentsOf: audio), bytes)
        XCTAssertEqual(ProjectAudioRecovery.missingPaths(in: result.project, directory: directory), [clips[0].audioFile!.path, clips[2].audioFile!.path].sorted())
    }
    func testRecoversMalformedElementsWithWarningsWithoutChangingSource() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        for text in ["<REAPER_PROJECT\n<TRACK\n>", "<REAPER_PROJECT\nNAME \"broken\n>", "<REAPER_PROJECT\nTEMPO 120 1e200 4\n>", "<REAPER_PROJECT\n<TRACK\n<ITEM\nPOSITION nan\nLENGTH 1\n>\n>\n>", "<REAPER_PROJECT\nMARKER 1 2 intro 1\n>"] {
            let source = try fixture(text, in: directory)
            let recovered = try ReaperProjectImporter.read(source)
            XCTAssertFalse(recovered.warnings.isEmpty, text)
            try recovered.project.validate()
        }
    }
    func testBadItemAndFXDoNotDiscardValidNeighbors() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try fixture("""
        <REAPER_PROJECT 0.1
        TEMPO 120 4 4
        <TRACK
        NAME "Recovered track"
        <FXCHAIN
        <VST "VST3: Invalid" ignored 0 ignored {invalid}
        >
        >
        <ITEM
        POSITION 0
        LENGTH 2
        NAME "Before"
        <SOURCE WAVE
        FILE "Before.wav"
        >
        >
        <ITEM
        POSITION nan
        LENGTH 3
        >
        <ITEM
        POSITION 5
        LENGTH 2
        NAME "After"
        <SOURCE WAVE
        FILE "After.wav"
        >
        >
        >
        MARKER 1 1 "Good marker" 0
        MARKER bad
        MARKER 2 6 "Later marker" 0
        >
        """, in: directory)
        let original = try Data(contentsOf: source)
        let result = try ReaperProjectImporter.read(source)
        XCTAssertEqual(result.project.songs[0].tracks.first?.clips.map(\.name), ["Before", "After"])
        XCTAssertEqual(result.project.songs[0].markers?.filter { !$0.isTempo }.map(\.name), ["Good marker", "Later marker"])
        XCTAssertTrue(result.warnings.contains { $0.contains("FX ignored") })
        XCTAssertTrue(result.warnings.contains { $0.contains("item ignored") })
        XCTAssertTrue(result.warnings.contains { $0.contains("marker ignored") })
        try result.project.validate()
        XCTAssertEqual(try Data(contentsOf: source), original)
        let output = directory.appendingPathComponent("Recovered.jl")
        try ProjectMigration.save(result, to: output)
        let reopened = try await ProjectStore(url: output).load()
        XCTAssertEqual(reopened, result.project)
    }
    func testSpecialRegionsAndOneFlagPerPosition() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try fixture("""
        <REAPER_PROJECT 0.1
          MARKER 1 0 "Medley by markers" 1
          MARKER 1 20 "" 1
          MARKER 1 0 "First full song name" 0
          MARKER 2 0 "First full song name" 0
          MARKER 3 0 "Conflicting name" 0
          MARKER 4 8 "Second song" 0
          MARKER 5 8.0000001 "Second song" 0
          MARKER 6 20 "Medley by regions" 1
          MARKER 6 40 "" 1
          MARKER 7 20 "Child A" 1
          MARKER 7 30 "" 1
          MARKER 8 30 "Child B" 1
          MARKER 8 40 "" 1
          MARKER 10 20 "Duplicate child flag" 0
          MARKER 11 30 "Child B" 0
          MARKER 12 30 "Child B" 0
          MARKER 13 40 "Outside" 0
          MARKER 14 40 "Outside duplicate" 0
        >
        """, in: directory)
        let result = try ReaperProjectImporter.read(source)
        let song = result.project.songs[0]
        let roots = song.parts.filter { $0.parentRegionID == nil }
        XCTAssertEqual(roots.map(\.name), ["Medley by markers", "Medley by regions"])
        let first = song.parts.filter { $0.parentRegionID == roots[0].id }
        XCTAssertEqual(first.map(\.name), ["First full song name", "Second song"])
        XCTAssertEqual(first.map(\.startTime), [0, 8])
        XCTAssertEqual(first.map(\.endTime), [8, 20])
        let second = song.parts.filter { $0.parentRegionID == roots[1].id }
        XCTAssertEqual(second.map(\.name), ["Child A", "Child B"])
        let markers = song.markers ?? []
        XCTAssertEqual(markers.map(\.position), [0, 8, 20, 30, 40])
        XCTAssertEqual(markers.map(\.name), ["First full song name", "Second song", "Child A", "Child B", "Outside"])
        XCTAssertEqual(markers.filter { $0.sourceRegionID != nil }.count, 4)
        for marker in markers where marker.sourceRegionID != nil {
            let child = try XCTUnwrap(song.parts.first { $0.id == marker.sourceRegionID })
            XCTAssertEqual(marker.unifiedRegionID, child.parentRegionID)
        }
        var disunified = result.project
        _ = try disunified.disunifyRegion(roots[0].id)
        XCTAssertTrue(disunified.songs[0].parts.contains { $0.name == "First full song name" && $0.parentRegionID == nil })
    }
    func testLongTeleprompterAndChordsNotesImportWithoutTruncation() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let text = String(repeating: "Canção 🎵 C#m / G♭\n", count: 1000) + "Fim"
        let notes = text.components(separatedBy: "\n").map { "|" + $0 }.joined(separator: "\n")
        let tracks = ["Teleprompt 1", "TELEPROMPT2", "CIFRAS"].map { name in
            """
            <TRACK
              NAME "\(name)"
              <ITEM
                POSITION 2
                LENGTH 10
                <NOTES
            \(notes)
                >
              >
            >
            """
        }.joined(separator: "\n")
        let source = try fixture("<REAPER_PROJECT 0.1\n\(tracks)\n>", in: directory)
        let original = try Data(contentsOf: source)
        let result = try ReaperProjectImporter.read(source)
        let imported = result.project.songs[0].tracks
        XCTAssertEqual(imported.map(\.kind), [.teleprompt, .teleprompt2, .chords])
        XCTAssertEqual(imported.compactMap { $0.clips.first?.text }, [text, text, text])
        XCTAssertEqual(try ProjectDocumentCodec.decode(ProjectDocumentCodec.encode(result.project)), result.project)
        XCTAssertEqual(try Data(contentsOf: source), original)
    }
    func testSpecialTracksNotesMediaAndRegeneratedTimecode() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try fixture("""
        <REAPER_PROJECT 0.1
          <TRACK
            NAME "Teleprompt 1"
            <ITEM
              POSITION 2
              LENGTH 4
              <NOTES
                |Primeira linha
                |Segunda linha
              >
            >
            <ITEM
              POSITION 2
              LENGTH 5
            >
            <ITEM
              POSITION 2
              LENGTH 4
              <SOURCE VIDEO
                FILE "Missing/image.png"
              >
            >
          >
          <TRACK
            NAME TELEPROMPT2
            <ITEM
              POSITION 8
              LENGTH 2
              <NOTES
                |Texto do segundo TP
              >
            >
          >
          <TRACK
            NAME MEDIA
            <ITEM
              POSITION 3
              LENGTH 8
              SOFFS 1.5
              <SOURCE VIDEO
                FILE "Missing/video.mp4"
              >
            >
          >
          <TRACK
            NAME CIFRAS
            <ITEM
              POSITION 4
              LENGTH 2
              <NOTES
                |C#m7
              >
            >
          >
          <TRACK
            NAME TIMECODE
            <ITEM
              POSITION 5
              LENGTH 7
              SOFFS 2
              <SOURCE LTC
                STARTTIME 3600
                FRAMERATE 25 0
                SEND 2
                USERDATA 0 0 0 0
              >
            >
            <ITEM
              POSITION 20
              LENGTH 9
              <SOURCE LTC
                STARTTIME 7200
                FRAMERATE 30 0
                SEND 1
                USERDATA 0 0 0 0
              >
            >
          >
        >
        """, in: directory)
        let result = try ReaperProjectImporter.read(source)
        let tracks = result.project.songs[0].tracks
        XCTAssertEqual(tracks.map(\.kind), [.timecode, .teleprompt, .teleprompt2, .chords, .standard])
        XCTAssertEqual(tracks[1].clips.count, 2, "remove only empty placeholders overlapping actual content")
        XCTAssertEqual(tracks[1].clips[0].text, "Primeira linha\nSegunda linha")
        XCTAssertEqual(tracks[2].clips[0].text, "Texto do segundo TP")
        XCTAssertEqual(tracks[3].clips[0].text, "C#m7")
        XCTAssertTrue(tracks[1].clips[1].isProjectionMedia)
        XCTAssertTrue(tracks[4].clips[0].isProjectionMedia)
        XCTAssertEqual(tracks[4].clips[0].sourceOffset, 1.5)
        let timecode = tracks[0]
        XCTAssertEqual(timecode.importedTimecodeItems, true)
        XCTAssertEqual(timecode.clips.map(\.startTime), [5, 20])
        XCTAssertEqual(timecode.clips.map(\.duration), [7, 9])
        XCTAssertEqual(timecode.clips.map { $0.timecode?.mode }, ["mtc", "ltc"])
        XCTAssertEqual(timecode.clips.map { $0.timecode?.frameRate }, [25, 30])
        XCTAssertEqual(timecode.clips.map { $0.timecode?.offset }, [3602, 7200])
        XCTAssertTrue(timecode.clips.allSatisfy { $0.audioFile == nil && $0.sourceOffset == 0 })
        XCTAssertEqual(ProjectAudioRecovery.missingPaths(in: result.project, directory: directory).count, 2)
        XCTAssertEqual(try ProjectDocumentCodec.decode(ProjectDocumentCodec.encode(result.project)), result.project)
        var resized = result.project
        resized.resizeItem(timecode.clips[0].id, start: 4, end: 14)
        XCTAssertEqual(resized.songs[0].tracks[0].clips[0].startTime, 4)
        XCTAssertEqual(resized.songs[0].tracks[0].clips[0].duration, 10)
        XCTAssertEqual(resized.songs[0].tracks[0].clips[0].timecode, timecode.clips[0].timecode)
    }
    func testOverlappingSpecialItemsRecoverWithoutDiscardingTheProject() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        func item(_ start: Double, _ length: Double, _ text: String?) -> String {
            "<ITEM\nPOSITION \(start)\nLENGTH \(length)\n" +
                (text.map { "<NOTES\n|\($0)\n>\n" } ?? "") + ">\n"
        }
        // Source order differs from timeline order. Keep the earliest compatible
        // item, preserve its timing, and recover later compatible items as well.
        let items = item(10, 2, "Later") + item(0, 4, "First") +
            item(2, 5, "Conflicting") + item(0, 1, "Duplicate") +
            item(4, 2, "Next") + item(20, 3, nil) + item(21, 3, nil)
        var body = ["Teleprompt 1", "Teleprompt 2", "CIFRAS"].map {
            "<TRACK\nNAME \"\($0)\"\n\(items)>\n"
        }.joined()
        // Text and projection media are independent layers of a teleprompter.
        body += "<TRACK\nNAME \"Teleprompt 1\"\n" + item(0, 4, "Lyrics")
        for start in [0, 2, 4] {
            body += "<ITEM\nPOSITION \(start)\nLENGTH 4\n<SOURCE VIDEO\nFILE \"video\(start).mp4\"\n>\n>\n"
        }
        body += ">\n<TRACK\nNAME Audio\n" + item(0, 4, nil) + item(2, 4, nil) + ">\n"
        let source = try fixture("<REAPER_PROJECT 0.1\n\(body)>\n", in: directory)
        let original = try Data(contentsOf: source)
        let result = try ReaperProjectImporter.read(source)
        let tracks = result.project.songs[0].tracks
        XCTAssertEqual(tracks.count, 5)
        for track in tracks where track.clips.contains(where: { $0.text == "First" }) {
            XCTAssertEqual(track.clips.first { $0.text == "First" }?.duration, 4)
            if track.kind.isTeleprompter {
                XCTAssertEqual(track.clips.map(\.startTime).sorted(), [0, 0, 2, 4, 10, 20, 21])
                XCTAssertEqual(track.clips.first { $0.text == "Conflicting" }?.duration, 5)
                XCTAssertEqual(track.clips.first { $0.text == "Duplicate" }?.startTime, 0)
                XCTAssertEqual(TrackLanes(track: track).count, 2)
            } else {
                XCTAssertEqual(track.clips.map(\.startTime).sorted(), [0, 4, 10, 20])
                XCTAssertFalse(track.clips.contains { $0.text == "Conflicting" || $0.text == "Duplicate" })
            }
        }
        XCTAssertFalse(result.warnings.contains { $0.contains("Teleprompter") && $0.contains("Conflicting") })
        let mediaTrack = try XCTUnwrap(tracks.first { $0.clips.contains { $0.text == "Lyrics" } })
        XCTAssertEqual(mediaTrack.clips.count, 3)
        XCTAssertEqual(mediaTrack.clips.filter(\.isProjectionMedia).map(\.startTime).sorted(), [0, 4])
        XCTAssertEqual(tracks.first { $0.name == "Audio" }?.clips.count, 0, "Empty audio placeholders are ignored")
        XCTAssertTrue(result.warnings.contains { $0.contains("Conflicting") && $0.contains("overlap") })
        XCTAssertEqual(try ProjectDocumentCodec.decode(ProjectDocumentCodec.encode(result.project)), result.project)
        XCTAssertEqual(try Data(contentsOf: source), original)
    }
    func testItemsWithoutRegionsOrMarkersDoNotCreateThem() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try fixture("""
        <REAPER_PROJECT 0.1
          TEMPO 120 4 4
          <TRACK
            NAME Piano
            <ITEM
              POSITION 3
              LENGTH 10
              NAME Piano.wav
              <SOURCE WAVE
                FILE missing.wav
              >
            >
          >
        >
        """, in: directory)
        let result = try ReaperProjectImporter.read(source)
        let song = try XCTUnwrap(result.project.songs.first)
        XCTAssertTrue(song.parts.isEmpty)
        XCTAssertTrue(song.markers?.isEmpty ?? true)
        XCTAssertEqual(song.duration, 13)
        XCTAssertEqual(song.tracks.flatMap(\.clips).count, 1)
        try result.project.validate()
    }
    func testClientUnityRateProjectWhenProvided() throws {
        guard let path = ProcessInfo.processInfo.environment["JARAS_REAPER_UNITY_RATE_FIXTURE"] else { return }
        let source = URL(fileURLWithPath: path)
        let original = try Data(contentsOf: source)
        let imported = try ReaperProjectImporter.read(source).project
        var opened = try ProjectDocumentCodec.decode(ProjectDocumentCodec.encode(imported))
        for index in opened.songs.indices { opened.songs[index].ensureInitialTempoMarker() }
        GlobalProjectTiming(bpm: 120).applyOnOpen(to: &opened)
        let song = try XCTUnwrap(opened.songs.first)
        let clips = song.tracks.flatMap(\.clips).filter { $0.audioFile != nil }
        XCTAssertFalse(clips.isEmpty)
        XCTAssertEqual(song.bpm, 140)
        XCTAssertEqual(clips.count, imported.songs[0].tracks.flatMap(\.clips).filter { $0.audioFile != nil }.count)
        var rates = Set<Double>()
        let sections = song.tempoSections(until: song.duration)
        for clip in clips {
            XCTAssertEqual(clip.audioRate, 1, accuracy: 1e-9, clip.name)
            let fragments = song.tempoAudioSegments(clip, sections: sections)
            XCTAssertFalse(fragments.isEmpty, clip.name)
            for fragment in fragments {
                rates.insert(fragment.audioRate)
                XCTAssertEqual(fragment.audioRate, 1, accuracy: 1e-9, clip.name)
            }
        }
        XCTAssertEqual(opened, imported, "Opening must not rescale positions, lengths, offsets or the tempo map")
        XCTAssertEqual(try Data(contentsOf: source), original)
        print("RPP rate check: \(clips.count) audio items; base BPM \(song.bpm); effective rates \(rates.sorted())")
    }
    func testRealProjectsWhenProvided() throws {
        guard let files = ProcessInfo.processInfo.environment["JARAS_REAPER_FIXTURES"] else { return }
        for path in files.components(separatedBy: "\n") where !path.isEmpty {
            let source = URL(fileURLWithPath: path)
            let original = try Data(contentsOf: source)
            let result = try ReaperProjectImporter.read(source)
            try result.project.validate()
            let song = result.project.songs[0]
            XCTAssertFalse(song.tracks.isEmpty)
            XCTAssertEqual(try Data(contentsOf: source), original)
            print("RPP fixture: \(source.lastPathComponent): \(song.tracks.count) tracks, \(song.tracks.flatMap(\.clips).count) items, \(song.parts.count) regions, \(song.markers?.count ?? 0) markers, \(result.media.count) files")
        }
    }
}
#endif
