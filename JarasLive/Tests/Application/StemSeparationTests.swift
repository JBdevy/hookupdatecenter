import XCTest
@testable import JarasApplication

final class StemSeparationTests: XCTestCase {
    private func fixture() -> (Project, AudioClip, [Track]) {
        var project = Project.empty(name: "Separation")
        let clip = AudioClip(id: UUID(), name: "Song", startTime: 23, duration: 8, sourceOffset: 4, audioFile: AudioFile(path: "Stems/song.wav"), gain: 0.75, playbackRate: 1.2)
        var original = Track(id: UUID(), name: "Original", role: .other)
        original.clips = [clip]
        project.songs[0].tracks = [original]
        project.songs[0].duration = 60
        let tracks = CatStem.allCases.map { stem -> Track in
            var track = Track(id: UUID(), name: stem.rawValue, role: stem.role, color: stem.color)
            track.clips = [AudioClip(id: UUID(), name: stem.rawValue, startTime: clip.startTime, duration: clip.duration, audioFile: AudioFile(path: "Stems/CatStem-test/\(stem.rawValue).wav"))]
            return track
        }
        return (project, clip, tracks)
    }
    func testMovieOnTeleprompterAcceptsSoundEditsAndSeparation() throws {
        var (project, original, stems) = fixture()
        var clip = original
        clip.audioFile = AudioFile(path: "Videos/LinkedMedia/show/movie.mov")
        var prompter = Track(id: UUID(), name: "Teleprompter 1", role: TrackRole(rawValue: "teleprompt"))
        prompter.clips = [clip]
        XCTAssertTrue(clip.hasEditableAudio(on: prompter))
        XCTAssertNotNil(clip.audioMedia(on: prompter))
        XCTAssertTrue(AudioSeparation.canSeparate(clip, on: prompter))
        XCTAssertFalse(AudioSeparation.accepts(clip, on: prompter))
        var picture = clip; picture.audioFile = AudioFile(path: "Videos/photo.png")
        XCTAssertFalse(AudioSeparation.canSeparate(picture, on: prompter))
        var lyric = clip; lyric.audioFile = nil; lyric.text = "Lyric"
        XCTAssertFalse(lyric.hasEditableAudio(on: prompter))
        let second = Track(id: UUID(), name: "Teleprompter 2", role: TrackRole(rawValue: "teleprompt2"))
        project.songs[0].tracks = [prompter, second] + project.songs[0].tracks.map { var track = $0; track.clips = []; return track }
        try project.insertSeparatedStems(stems, song: project.songs[0].id, sourceTrack: prompter.id, original: clip)
        XCTAssertEqual(project.songs[0].tracks.prefix(2).map(\.id), [prompter.id, second.id])
        XCTAssertEqual(project.songs[0].tracks[2].id, stems[0].id)
        XCTAssertEqual(project.songs[0].tracks[0].clips[0].muted, true)
    }
    func testAudioEligibilityAndOutputNames() {
        var (_, clip, _) = fixture()
        let track = Track(id: UUID(), name: "Track", role: .other)
        for ext in ["WAV", "wave", "aiff", "mp3", "m4a", "flac", "caf"] {
            clip.audioFile = AudioFile(path: "Stems/source." + ext)
            XCTAssertTrue(AudioSeparation.accepts(clip, on: track))
        }
        for ext in ["mov", "mp4", "avi", "m4v", "png", "mid", "txt"] {
            clip.audioFile = AudioFile(path: "Stems/source." + ext)
            XCTAssertFalse(AudioSeparation.accepts(clip, on: track))
        }
        XCTAssertEqual(AudioSeparation.outputName(.drum, original: "My song.MP3"), "Drum - My song")
        XCTAssertEqual(AudioSeparation.outputName(.vocal, original: "My song.v2"), "Vocal - My song.v2")
        XCTAssertEqual(AudioSeparation.outputName(.other, original: ""), "Other - Item")
    }
    func testTracksAppearBelowSourceAndBeforeExistingSibling() throws {
        var (project, clip, tracks) = fixture()
        let source = project.songs[0].tracks[0]
        let sibling = Track(id: UUID(), name: "Existing", role: .other)
        project.songs[0].tracks.append(sibling)
        try project.insertSeparatedStems(tracks, song: project.songs[0].id, sourceTrack: source.id, original: clip)
        XCTAssertEqual(project.songs[0].tracks.map(\.id), [source.id] + tracks.map(\.id) + [sibling.id])
    }
    func testRemovedRealtimeStageIsHiddenAndCannotRunInLegacyProject() {
        var fx = NativeFXSettings()
        fx.inserted = ["EQ", NativeFXSettings.stemSeparator, "Cat Gate"]
        fx.stemSeparatorEnabled = true
        XCTAssertEqual(fx.effectKeys, ["EQ", "Cat Gate"])
        XCTAssertEqual(fx.clipEffectKeys, ["EQ", "Cat Gate"])
        XCTAssertFalse(fx.isEnabled(NativeFXSettings.stemSeparator))
        XCTAssertTrue(fx.inserted.contains(NativeFXSettings.stemSeparator), "Retain legacy serialized state")
    }
    func testSeparationCommitsFiveAlignedTracksAndPreservesOriginalWithSingleUndo() throws {
        var (project, clip, tracks) = fixture()
        let original = project
        var history = ProjectEditHistory(project)
        try project.insertSeparatedStems(tracks, song: project.songs[0].id, sourceTrack: project.songs[0].tracks[0].id, original: clip)
        history.record(project)
        XCTAssertEqual(project.songs[0].tracks.count, 6)
        let source = project.songs[0].tracks[0].clips[0]
        XCTAssertEqual(source.muted, true)
        XCTAssertEqual(source.separatedStemTracks, tracks.map(\.id))
        XCTAssertEqual(source.audioFile, clip.audioFile)
        XCTAssertEqual(source.sourceOffset, clip.sourceOffset)
        XCTAssertEqual(source.playbackRate, clip.playbackRate)
        XCTAssertEqual(source.gain, clip.gain)
        XCTAssertEqual(tracks.map(\.name), ["Vocal", "Drum", "Bass", "Guitar", "Other"])
        XCTAssertTrue(tracks.allSatisfy { $0.clips[0].startTime == 23 && $0.clips[0].duration == 8 })
        XCTAssertEqual(history.undo(), original)
        XCTAssertEqual(history.redo(), project)
        let restored = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(project))
        XCTAssertEqual(restored, project)
    }
    func testChangedSourceAndIncompleteResultsCannotPartiallyModifyProject() throws {
        var (project, clip, tracks) = fixture()
        project.songs[0].tracks[0].clips[0].startTime += 1
        let before = project
        XCTAssertThrowsError(try project.insertSeparatedStems(tracks, song: project.songs[0].id, sourceTrack: project.songs[0].tracks[0].id, original: clip))
        XCTAssertEqual(before, project)
        project.songs[0].tracks[0].clips[0] = clip
        let unchanged = project
        XCTAssertThrowsError(try project.insertSeparatedStems([], song: project.songs[0].id, sourceTrack: project.songs[0].tracks[0].id, original: clip))
        XCTAssertEqual(project, unchanged)
    }
    func testDuplicateOutputIDsAreRejectedAndNoSourceIsMuted() throws {
        var (project, clip, tracks) = fixture()
        tracks[1].id = tracks[0].id
        let original = project
        XCTAssertThrowsError(try project.insertSeparatedStems(tracks, song: project.songs[0].id, sourceTrack: project.songs[0].tracks[0].id, original: clip))
        XCTAssertEqual(project, original)
    }
}
