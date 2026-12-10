import XCTest
@testable import JarasApplication

final class AudioQuantizeTests: XCTestCase {
    private func hits(at times: [Double], rate: Double = 44_100, length: Double = 1.5) -> [Float] {
        var samples = [Float](repeating: 0, count: Int(length * rate))
        var seed: UInt32 = 7
        for (index, time) in times.enumerated() {
            let first = Int(time * rate)
            let pitch = 180.0 + Double(index) * 40
            for offset in 0..<Int(0.25 * rate) where first + offset < samples.count {
                let t = Double(offset) / rate
                seed = seed &* 1_664_525 &+ 1_013_904_223
                let noise = Double(Int32(bitPattern: seed)) / Double(Int32.max) * exp(-t * 90) * 0.4
                samples[first + offset] += Float((sin(2 * .pi * pitch * t) * 0.8 + noise) * exp(-t * 14))
            }
        }
        return samples
    }

    func testDetectsEveryHitAtItsStart() {
        let times = [0.2, 0.55, 0.9, 1.12]
        let analysis = AudioTransientDetector.analyze(hits(at: times), sampleRate: 44_100)
        let found = AudioTransientDetector.onsets(analysis, sensitivity: 0.5, minimumGap: 0.06)
        XCTAssertEqual(found.count, times.count, "\(found)")
        for (expected, onset) in zip(times, found) {
            XCTAssertEqual(onset, expected, accuracy: 0.003)
            XCTAssertLessThanOrEqual(onset, expected + 0.0005, "The cut must not land after the attack")
        }
    }

    func testMinimumGapKeepsTheFirstOfCloseHits() {
        let analysis = AudioTransientDetector.analyze(hits(at: [0.3, 0.33, 0.8]), sampleRate: 44_100)
        let found = AudioTransientDetector.onsets(analysis, sensitivity: 0.6, minimumGap: 0.08)
        XCTAssertEqual(found.count, 2, "\(found)")
        XCTAssertEqual(found.first ?? 0, 0.3, accuracy: 0.003)
    }

    func testGridFollowsTheProjectTempo() {
        var project = Project.empty(name: "Grid")
        project.songs[0].duration = 8
        let sections = project.songs[0].tempoSections(until: 8)
        let bpm = project.songs[0].bpm
        let eighth = 30 / bpm
        let grid = MIDIGrid(division: 8)
        XCTAssertEqual(AudioQuantizeGrid.snap(eighth * 3 + 0.02, grid: grid, sections: sections), eighth * 3, accuracy: 0.000001)
        let lines = AudioQuantizeGrid.lines(grid: grid, sections: sections, from: 0, to: eighth * 4)
        XCTAssertEqual(lines.count, 5)
        XCTAssertEqual(lines.last ?? 0, eighth * 4, accuracy: 0.000001)
    }

    private func makeProject(_ items: [(start: Double, duration: Double)], loop: Double? = nil) -> (Project, [AudioClip]) {
        var project = Project.empty(name: "Quantize")
        var track = Track(id: UUID(), name: "Conga", role: .other)
        track.clips = items.map { item in
            var clip = AudioClip(id: UUID(), name: "Conga", startTime: item.start, duration: item.duration)
            clip.audioFile = AudioFile(path: "Audio/conga.wav")
            clip.waveform = Array(repeating: 0.5, count: 400)
            if let loop { clip.loopStart = 0; clip.loopLength = loop }
            return clip
        }
        project.songs[0].tracks = [track]
        project.songs[0].duration = items.map { $0.start + $0.duration }.max() ?? 0
        return (project, track.clips)
    }

    func testCutsBeforeEachTransientAndMovesPiecesToTheGrid() throws {
        let made = makeProject([(0, 4)])
        var project = made.0
        let clips = made.1
        let song = project.songs[0].id
        let eighth = 30 / project.songs[0].bpm
        let transients = [eighth * 2 + 0.013, eighth * 4 - 0.02, eighth * 5 + 0.04]
        var settings = AudioQuantizeSettings(grid: MIDIGrid(division: 8))
        settings.preRoll = 0.004
        let pieces = project.cutAudioItemsAtTransients([clips[0].id], song: song, transients: transients, settings: settings)
        XCTAssertEqual(pieces.count, 4)
        // Cutting alone moves nothing.
        var sorted = project.songs[0].tracks[0].clips.sorted { $0.startTime < $1.startTime }
        for (piece, transient) in zip(sorted.dropFirst(), transients) {
            XCTAssertEqual(piece.startTime + settings.preRoll, transient, accuracy: 0.000001)
            XCTAssertGreaterThan(piece.fadeIn ?? 0, 0)
        }
        project.quantizeAudioItems(pieces, song: song, transients: transients, settings: settings)
        sorted = project.songs[0].tracks[0].clips.sorted { $0.startTime < $1.startTime }
        XCTAssertEqual(sorted.count, 4)
        XCTAssertEqual(sorted[0].startTime, 0, accuracy: 0.000001)
        for (piece, target) in zip(sorted.dropFirst(), [eighth * 2, eighth * 4, eighth * 5]) {
            XCTAssertEqual(piece.startTime + settings.preRoll, target, accuracy: 0.000001)
            XCTAssertNil(piece.elasticPoints, "One hit per piece needs no stretch")
        }
        // Each piece keeps the source that starts with its own transient.
        XCTAssertEqual(sorted[1].sourceOffset, transients[0] - settings.preRoll, accuracy: 0.000001)
        // No piece overlaps the next one.
        for (current, next) in zip(sorted, sorted.dropFirst()) {
            XCTAssertLessThanOrEqual(current.startTime + current.duration, next.startTime + 0.000001)
        }
        XCTAssertEqual(sorted.last.map { $0.startTime + $0.duration } ?? 0, 4 + eighth * 5 - transients[2], accuracy: 0.000001)
    }

    func testQuantizesHitsInsideOneItemWithElasticPoints() throws {
        let made = makeProject([(0, 4)])
        var project = made.0
        let clips = made.1
        let eighth = 30 / project.songs[0].bpm
        let transients = [eighth * 2 + 0.013, eighth * 4 - 0.02, eighth * 5 + 0.04]
        let settings = AudioQuantizeSettings(grid: MIDIGrid(division: 8))
        let result = project.quantizeAudioItems([clips[0].id], song: project.songs[0].id, transients: transients, settings: settings)
        XCTAssertEqual(result, [clips[0].id])
        let item = try XCTUnwrap(project.songs[0].tracks[0].clips.first)
        XCTAssertEqual(project.songs[0].tracks[0].clips.count, 1, "Quantize must not cut")
        // The item would move 13 ms earlier but already starts at zero, so
        // every hit, the first one too, is pinned to the grid by a point.
        XCTAssertEqual(item.startTime, 0, accuracy: 0.000001)
        let points = try XCTUnwrap(item.elasticPoints)
        XCTAssertTrue(ElasticPoint.valid(points))
        let song = project.songs[0]
        let length = song.unwarpedSourceLength(item) * (item.elasticSourceScale ?? 1)
        for (transient, target) in zip(transients, [eighth * 2, eighth * 4, eighth * 5]) where target > item.startTime {
            let source = try XCTUnwrap(song.elasticSourceProgress(item, at: target)) * length
            XCTAssertEqual(source, transient, accuracy: 0.0005, "The hit recorded at \(transient) must sound at \(target)")
        }
    }

    func testMovedItemIsCroppedAtTheNextOneKeepingItsElasticTiming() throws {
        let probe = Project.empty(name: "Probe")
        let eighth = 30 / probe.songs[0].bpm
        let made = makeProject([(0, eighth * 8), (eighth * 8, eighth * 4)])
        var project = made.0
        let clips = made.1
        // Early hits move the first item later, over the start of the second.
        let transients = [eighth - 0.03, eighth * 3 + 0.02, eighth * 8]
        let settings = AudioQuantizeSettings(grid: MIDIGrid(division: 8))
        project.quantizeAudioItems(Set(clips.map(\.id)), song: project.songs[0].id, transients: transients, settings: settings)
        let sorted = project.songs[0].tracks[0].clips.sorted { $0.startTime < $1.startTime }
        let first = sorted[0]
        XCTAssertEqual(first.startTime, 0.03, accuracy: 0.000001)
        XCTAssertEqual(first.startTime + first.duration, sorted[1].startTime, accuracy: 0.000001)
        XCTAssertTrue(ElasticPoint.valid(first.elasticPoints ?? []))
        let song = project.songs[0]
        let length = song.unwarpedSourceLength(first) * (first.elasticSourceScale ?? 1)
        let second = try XCTUnwrap(song.elasticSourceProgress(first, at: eighth * 3)) * length
        XCTAssertEqual(second, transients[1], accuracy: 0.0005)
        XCTAssertEqual(sorted[1].startTime, eighth * 8, accuracy: 0.000001)
    }

    func testHalfStrengthMovesHalfway() throws {
        let made = makeProject([(0.1, 2)])
        var project = made.0
        let clips = made.1
        let eighth = 30 / project.songs[0].bpm
        let settings = AudioQuantizeSettings(grid: MIDIGrid(division: 8), strength: 0.5)
        project.quantizeAudioItems([clips[0].id], song: project.songs[0].id, transients: [eighth + 0.04], settings: settings)
        let moved = try XCTUnwrap(project.songs[0].tracks[0].clips.first)
        XCTAssertEqual(moved.startTime, 0.08, accuracy: 0.000001)
    }

    func testLoopedAndElasticItemsCanBeQuantized() throws {
        let made = makeProject([(0, 3)], loop: 1)
        var project = made.0
        let clips = made.1
        project.songs[0].tracks[0].clips[0].elasticPoints = [ElasticPoint(position: 0.5, source: 0.5)]
        guard case .success(let selection) = AudioQuantizeSelection.items([clips[0].id], in: project.songs[0]) else {
            return XCTFail("Looped and elastic items must be accepted")
        }
        XCTAssertEqual(selection.items.map(\.id), clips.map(\.id))
    }

    func testLoopedSourceFindsTheHitInEveryRepetition() {
        let rate = 44_100.0
        let samples = hits(at: [0.2], length: 1)
        var clip = AudioClip(id: UUID(), name: "Loop", startTime: 2, duration: 3)
        clip.loopStart = 0; clip.loopLength = 1
        let segments = (0..<3).map { index -> AudioClip in
            var segment = clip; segment.startTime = 2 + Double(index); segment.duration = 1; segment.sourceOffset = 0
            return segment
        }
        let source = AudioQuantizeSource(item: clip.id, segments: segments, sourceStart: 0, sampleRate: rate,
                                         analysis: AudioTransientDetector.analyze(samples, sampleRate: rate),
                                         envelope: [], envelopeStep: 0.001)
        let found = source.transients(sensitivity: 0.5, minimumGap: 0.06)
        XCTAssertEqual(found.count, 3, "\(found)")
        for (time, expected) in zip(found, [2.2, 3.2, 4.2]) { XCTAssertEqual(time, expected, accuracy: 0.003) }
    }

    func testRejectsItemsOnSeveralTracks() {
        var project = Project.empty(name: "Tracks")
        var first = Track(id: UUID(), name: "A", role: .other), second = Track(id: UUID(), name: "B", role: .other)
        var a = AudioClip(id: UUID(), name: "A", startTime: 0, duration: 1); a.audioFile = AudioFile(path: "a.wav")
        var b = AudioClip(id: UUID(), name: "B", startTime: 0, duration: 1); b.audioFile = AudioFile(path: "b.wav")
        first.clips = [a]; second.clips = [b]
        project.songs[0].tracks = [first, second]
        guard case .failure(.severalTracks) = AudioQuantizeSelection.items([a.id, b.id], in: project.songs[0]) else {
            return XCTFail("Items on two tracks must be rejected")
        }
    }
}

final class TrackSendChannelTests: XCTestCase {
    func testSendChannelDefaultsToTheMainPairAndRoundTrips() throws {
        let bus = UUID()
        var routing = TrackRouting(receives: [], transmitters: [bus])
        XCTAssertEqual(routing.sendChannel(to: bus), .main)
        routing.setSendChannel(.sidechain, to: bus)
        XCTAssertEqual(routing.sendChannel(to: bus), .sidechain)
        XCTAssertTrue(routing.sendChannel(to: bus).isSidechain)
        let decoded = try JSONDecoder().decode(TrackRouting.self, from: JSONEncoder().encode(routing))
        XCTAssertEqual(decoded.sendChannel(to: bus), .sidechain)
        routing.setSendChannel(.main, to: bus)
        XCTAssertNil(routing.sendChannels, "The default pair is not stored")
        XCTAssertEqual(TrackSendChannel.allCases.map(\.title), ["1+2", "1", "2", "3+4", "3", "4"])
        XCTAssertEqual(TrackSendChannel.third.pan, -1); XCTAssertEqual(TrackSendChannel.fourth.pan, 1)
    }
}
