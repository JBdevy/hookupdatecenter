import Foundation
import AVFoundation

/// Audio quantize: place the transients of selected audio items of one track
/// on the project grid, the way MIDI notes are quantized. Items move by their
/// first hit and stretch with elastic points for the others; cutting them at
/// the transients is a separate step. Each cut sits a short pre-roll before
/// the transient, so the attack is never lost.
public struct AudioQuantizeSettings: Equatable, Sendable {
    public var grid = MIDIGrid()
    public var strength = 1.0
    /// Seconds kept before each transient.
    public var preRoll = 0.004
    /// Short fades on the new edges avoid clicks.
    public var edgeFadeIn = 0.001
    public var edgeFadeOut = 0.006
    public init(grid: MIDIGrid = MIDIGrid(), strength: Double = 1) {
        self.grid = grid; self.strength = strength
    }
}

public enum AudioQuantizeGrid {
    /// Snaps a timeline time to the nearest grid line of the tempo section that holds it.
    public static func snap(_ time: Double, grid: MIDIGrid, sections: [TimelineTempoSection]) -> Double {
        guard time.isFinite, let section = sections.last(where: { $0.start <= time }) ?? sections.first else { return time }
        let quarters = section.quarterNotes(to: time)
        var best = section.time(atQuarterNotes: grid.snap(quarters))
        // The next section starts on its own first grid line.
        if let next = sections.first(where: { $0.start > section.start }), abs(next.start - time) < abs(best - time) {
            best = next.start
        }
        return max(0, best)
    }

    /// Grid line times between `from` and `to`, at most `limit` lines.
    public static func lines(grid: MIDIGrid, sections: [TimelineTempoSection], from: Double, to: Double, limit: Int = 8192) -> [Double] {
        guard to > from, grid.step > 0 else { return [] }
        var result: [Double] = []
        for section in sections where section.end > from && section.start < to {
            let first = section.quarterNotes(to: max(from, section.start))
            let last = section.quarterNotes(to: min(to, section.end))
            var index = max(0, Int(floor(first / grid.step)) - 1)
            while result.count < limit {
                let quarters = grid.line(index)
                if quarters > last + 0.000001 { break }
                let time = section.time(atQuarterNotes: quarters)
                if time >= from && time <= to && time < section.end - 0.000001 { result.append(time) }
                index += 1
            }
        }
        return result
    }
}

/// Onset detection tuned for percussive material. Cuts are never closer than
/// `minimumGap`, and the earliest transient of a close group wins so the
/// first attack is always kept.
public enum AudioTransientDetector {
    public struct Analysis: Sendable {
        public let sampleRate: Double
        public let hop: Int
        /// Frame energy in dB of the emphasized signal.
        let levels: [Float]
        /// Largest frame level.
        let peakLevel: Float
        /// Absolute amplitude, smoothed, for refining an onset to the sample.
        let samples: [Float]
    }

    public static func analyze(_ samples: [Float], sampleRate: Double) -> Analysis {
        let hop = max(16, Int(sampleRate * 0.0025)), window = hop * 4
        // Pre-emphasis favours the bright attack over the body of the drum.
        var emphasized = [Float](repeating: 0, count: samples.count)
        var previous: Float = 0
        for index in samples.indices {
            emphasized[index] = samples[index] - 0.95 * previous
            previous = samples[index]
        }
        var levels: [Float] = []
        levels.reserveCapacity(samples.count / hop + 1)
        var frame = 0
        while frame < samples.count {
            let end = min(samples.count, frame + window)
            var sum: Float = 0
            for index in frame..<end { sum += emphasized[index] * emphasized[index] }
            levels.append(10 * log10(sum / Float(max(1, end - frame)) + 1e-12))
            frame += hop
        }
        return Analysis(sampleRate: sampleRate, hop: hop, levels: levels,
                        peakLevel: levels.max() ?? -120, samples: samples)
    }

    /// Onset times in seconds from the start of the analysed samples.
    /// Sensitivity 0...1: higher finds softer hits.
    public static func onsets(_ analysis: Analysis, sensitivity: Double, minimumGap: Double) -> [Double] {
        let levels = analysis.levels
        guard levels.count > 3 else { return [] }
        let amount = Float(min(1, max(0, sensitivity)))
        let rise: Float = 3 + (1 - amount) * 9          // dB jump within 5 ms
        let gate: Float = -50 + (1 - amount) * 30       // dB below the loudest frame
        let gapFrames = max(1, Int(minimumGap * analysis.sampleRate / Double(analysis.hop)))
        var accepted: [Int] = []
        var lastAccepted = -gapFrames
        for frame in 2..<levels.count {
            let jump = levels[frame] - min(levels[frame - 1], levels[frame - 2])
            guard jump >= rise else { continue }
            // Local maximum of the jump over ±3 frames.
            var isPeak = true
            for other in max(2, frame - 3)...min(levels.count - 1, frame + 3) where other != frame {
                let otherJump = levels[other] - min(levels[other - 1], levels[other - 2])
                if otherJump > jump || (otherJump == jump && other < frame) { isPeak = false; break }
            }
            guard isPeak else { continue }
            let loudest = levels[frame..<min(levels.count, frame + 8)].max() ?? levels[frame]
            guard loudest >= analysis.peakLevel + gate else { continue }
            guard frame - lastAccepted >= gapFrames else { continue }
            accepted.append(frame); lastAccepted = frame
        }
        return accepted.map { refine(frame: $0, analysis: analysis) }
    }

    /// Walks back from the attack peak to where the hit starts rising.
    private static func refine(frame: Int, analysis: Analysis) -> Double {
        let samples = analysis.samples, rate = analysis.sampleRate
        let center = frame * analysis.hop
        let searchStart = max(0, center - analysis.hop * 2)
        let searchEnd = min(samples.count, center + Int(rate * 0.015))
        guard searchEnd > searchStart else { return Double(center) / rate }
        var peakIndex = searchStart, peak: Float = 0
        for index in searchStart..<searchEnd where abs(samples[index]) > peak { peak = abs(samples[index]); peakIndex = index }
        guard peak > 0 else { return Double(center) / rate }
        let threshold = peak * 0.08
        let floor = max(0, center - analysis.hop * 4)
        var index = peakIndex
        // A short window of quiet samples marks the start of the attack.
        let quietRun = max(4, Int(rate * 0.0004))
        var quiet = 0
        while index > floor {
            index -= 1
            if abs(samples[index]) < threshold { quiet += 1; if quiet >= quietRun { index += quiet; break } }
            else { quiet = 0 }
        }
        return Double(index) / rate
    }
}

/// The source audio of selected items, ready for detection and drawing.
public struct AudioQuantizeSource: Sendable {
    public let item: UUID
    /// Timeline placement of the source, one fragment per tempo segment.
    public let segments: [AudioClip]
    public let sourceStart: Double
    public let sampleRate: Double
    public let analysis: AudioTransientDetector.Analysis
    /// Peak amplitude per `envelopeStep` seconds of source, for drawing.
    public let envelope: [Float]
    public let envelopeStep: Double

    public var sourceEnd: Double { sourceStart + Double(analysis.samples.count) / sampleRate }

    /// Maps a source time of this item to the timeline.
    public func timeline(_ source: Double) -> Double? {
        for segment in segments where segment.audioRate > 0 {
            let first = segment.sourceOffset, last = first + segment.duration * segment.audioRate
            if source >= first - 0.000001 && source <= last + 0.000001 {
                return segment.startTime + (source - first) / segment.audioRate
            }
        }
        return nil
    }

    /// Maps a timeline time inside the item to its source time.
    public func source(_ time: Double) -> Double? {
        for segment in segments where time >= segment.startTime - 0.000001 && time <= segment.startTime + segment.duration + 0.000001 {
            return segment.sourceOffset + (time - segment.startTime) * segment.audioRate
        }
        return nil
    }

    public static let maximumSeconds = 20.0 * 60

    /// Reads the item's source span as mono samples.
    public static func read(_ clip: AudioClip, media: AudioFile, segments: [AudioClip], directory: URL) throws -> AudioQuantizeSource {
        let parts = segments.isEmpty ? [clip] : segments
        let first = parts.map(\.sourceOffset).min() ?? clip.sourceOffset
        let last = parts.map { $0.sourceOffset + $0.duration * $0.audioRate }.max() ?? (clip.sourceOffset + clip.duration * clip.audioRate)
        guard last > first, last - first <= maximumSeconds else { throw ProjectError.invalid("This audio item is too long to quantize.") }
        let file = try AVAudioFile(forReading: directory.projectMedia(media.path))
        let rate = file.processingFormat.sampleRate, channels = Int(file.processingFormat.channelCount)
        let startFrame = min(file.length, AVAudioFramePosition(first * rate))
        let wanted = min(file.length - startFrame, AVAudioFramePosition(((last - first) * rate).rounded()))
        guard wanted > 0, let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16384) else {
            throw ProjectError.invalid("Could not read this audio item.")
        }
        file.framePosition = startFrame
        var mono = [Float](); mono.reserveCapacity(Int(wanted))
        while mono.count < Int(wanted) {
            try Task.checkCancellation()
            let requested = AVAudioFrameCount(min(16384, Int(wanted) - mono.count))
            buffer.frameLength = 0
            try file.read(into: buffer, frameCount: requested)
            let count = Int(buffer.frameLength)
            guard count > 0, let data = buffer.floatChannelData else { break }
            let scale = 1 / Float(max(1, channels))
            for frame in 0..<count {
                var sum: Float = 0
                for channel in 0..<channels { sum += data[channel][frame] }
                mono.append(sum * scale)
            }
            if count < requested { break }
        }
        guard !mono.isEmpty else { throw ProjectError.invalid("Could not read this audio item.") }
        let step = 0.001, binSize = max(1, Int(rate * step))
        var envelope: [Float] = []
        envelope.reserveCapacity(mono.count / binSize + 1)
        var index = 0
        while index < mono.count {
            var peak: Float = 0
            for sample in index..<min(mono.count, index + binSize) { peak = max(peak, abs(mono[sample])) }
            envelope.append(peak); index += binSize
        }
        return AudioQuantizeSource(item: clip.id, segments: parts, sourceStart: Double(startFrame) / rate, sampleRate: rate,
                                   analysis: AudioTransientDetector.analyze(mono, sampleRate: rate),
                                   envelope: envelope, envelopeStep: Double(binSize) / rate)
    }

    /// Detected transients as timeline times. A looped or elastic item can
    /// play the same source more than once, so every fragment is mapped.
    public func transients(sensitivity: Double, minimumGap: Double) -> [Double] {
        let onsets = AudioTransientDetector.onsets(analysis, sensitivity: sensitivity, minimumGap: minimumGap).map { sourceStart + $0 }
        var result: [Double] = []
        for segment in segments where segment.audioRate > 0 && segment.duration > 0 {
            let first = segment.sourceOffset, last = first + segment.duration * segment.audioRate
            for onset in onsets where onset >= first - 0.000001 && onset < last - 0.000001 {
                result.append(segment.startTime + max(0, onset - first) / segment.audioRate)
            }
        }
        result.sort()
        var unique: [Double] = []
        for time in result where unique.last.map({ time - $0 > 0.002 }) ?? true { unique.append(time) }
        return unique
    }
}

public enum AudioQuantizeSelection {
    public enum Problem: Error, Equatable, Sendable { case empty, severalTracks, notAudio, unsupported }
    /// The selected audio items when they all sit on one standard track.
    public static func items(_ ids: Set<UUID>, in song: Song) -> Result<(track: Track, items: [AudioClip]), Problem> {
        guard !ids.isEmpty else { return .failure(.empty) }
        let tracks = song.tracks.filter { $0.clips.contains { ids.contains($0.id) } }
        guard !tracks.isEmpty else { return .failure(.empty) }
        guard tracks.count == 1, let track = tracks.first else { return .failure(.severalTracks) }
        let items = track.clips.filter { ids.contains($0.id) }.sorted { $0.startTime < $1.startTime }
        guard track.kind == .standard, items.allSatisfy({ $0.audioMedia(on: track) != nil }) else { return .failure(.notAudio) }
        guard items.allSatisfy({ $0.duration > 0.02 }) else {
            return .failure(.unsupported)
        }
        return .success((track, items))
    }
}

extension Project {
    /// Cuts the selected items a short pre-roll before each transient, so
    /// every hit becomes its own item. Returns every resulting piece.
    @discardableResult mutating func cutAudioItemsAtTransients(_ ids: Set<UUID>, song songID: UUID, transients: [Double],
                                                               settings: AudioQuantizeSettings) -> Set<UUID> {
        guard let songIndex = songs.firstIndex(where: { $0.id == songID }),
              case .success(let selection) = AudioQuantizeSelection.items(ids, in: songs[songIndex]),
              let trackIndex = songs[songIndex].tracks.firstIndex(where: { $0.id == selection.track.id }) else { return [] }
        let preRoll = max(0, settings.preRoll)
        var pieces = Set(selection.items.map(\.id))
        var created = Set<UUID>()
        for anchor in transients.filter(\.isFinite).sorted() {
            let cut = anchor - preRoll
            let containing = songs[songIndex].tracks[trackIndex].clips.filter {
                pieces.contains($0.id) && cut > $0.startTime + 0.002 && cut < $0.startTime + $0.duration - 0.002
            }
            guard !containing.isEmpty else { continue }
            let right = splitItems(Set(containing.map(\.id)), at: cut)
            pieces.formUnion(right); created.formUnion(right)
        }
        guard !created.isEmpty else { return [] }
        // Short fades on the new edges avoid clicks; the outer fades stay.
        let ordered = songs[songIndex].tracks[trackIndex].clips.indices
            .filter { pieces.contains(songs[songIndex].tracks[trackIndex].clips[$0].id) }
            .sorted { songs[songIndex].tracks[trackIndex].clips[$0].startTime < songs[songIndex].tracks[trackIndex].clips[$1].startTime }
        for (position, index) in ordered.enumerated() {
            var piece = songs[songIndex].tracks[trackIndex].clips[index]
            if created.contains(piece.id), (piece.fadeIn ?? 0) <= 0 { piece.fadeIn = min(settings.edgeFadeIn, piece.duration / 4) }
            if position + 1 < ordered.count, created.contains(songs[songIndex].tracks[trackIndex].clips[ordered[position + 1]].id) {
                piece.fadeOut = max(piece.fadeOut ?? 0, min(settings.edgeFadeOut, piece.duration / 4))
            }
            piece.fadeTimelineStart = nil; piece.fadeTimelineDuration = nil
            songs[songIndex].tracks[trackIndex].clips[index] = piece
        }
        return pieces
    }

    /// Quantizes without cutting: every item moves so its first transient
    /// lands on the grid, and when an item holds more hits they are placed
    /// on the grid with elastic points. Looped and elastic items keep their
    /// audio; the elastic points are rebuilt from the current timing.
    @discardableResult mutating func quantizeAudioItems(_ ids: Set<UUID>, song songID: UUID, transients: [Double],
                                                        settings: AudioQuantizeSettings) -> Set<UUID> {
        guard let songIndex = songs.firstIndex(where: { $0.id == songID }),
              case .success(let selection) = AudioQuantizeSelection.items(ids, in: songs[songIndex]),
              let trackIndex = songs[songIndex].tracks.firstIndex(where: { $0.id == selection.track.id }) else { return [] }
        let song = songs[songIndex]
        let anchors = transients.filter(\.isFinite).sorted()
        let sections = song.tempoSections(until: max(song.duration, (anchors.last ?? 0) + 60))
        let strength = min(1, max(0, settings.strength))
        func target(_ time: Double) -> Double { time + (AudioQuantizeGrid.snap(time, grid: settings.grid, sections: sections) - time) * strength }
        let ordered = song.tracks[trackIndex].clips.enumerated()
            .filter { ids.contains($0.element.id) }.sorted { $0.element.startTime < $1.element.startTime }
        var moved: [AudioClip] = []
        for (_, item) in ordered {
            let end = item.startTime + item.duration
            let hits = anchors.filter { $0 >= item.startTime - 0.0005 && $0 < end }
            var next = item
            if let first = hits.first { next.startTime = item.startTime + target(first) - first }
            if let previous = moved.last { next.startTime = max(next.startTime, previous.startTime + 0.01) }
            next.startTime = max(0, next.startTime)
            if hits.count > 1, let points = Self.quantizedElasticPoints(item, start: next.startTime, hits: hits, target: target, song: song) {
                next.elasticPoints = points
            }
            moved.append(next)
        }
        for position in moved.indices {
            var item = moved[position]
            // A moved item never plays over the start of the next one.
            if position + 1 < moved.count, item.startTime + item.duration > moved[position + 1].startTime + 0.000001 {
                item = Self.cropped(item, duration: max(0.01, moved[position + 1].startTime - item.startTime), song: song)
                item.fadeOut = max(item.fadeOut ?? 0, min(settings.edgeFadeOut, item.duration / 4))
                item.fadeTimelineStart = nil; item.fadeTimelineDuration = nil
            }
            songs[songIndex].tracks[trackIndex].clips[ordered[position].offset] = item
            songs[songIndex].duration = max(songs[songIndex].duration, item.startTime + item.duration)
        }
        return Set(moved.map(\.id))
    }

    /// Elastic points that pin each hit of the item to its quantized time.
    /// Nil when nothing needs to stretch. A hit that would need more than a
    /// 2x stretch, or lands on the hit before it, follows its neighbours.
    static func quantizedElasticPoints(_ item: AudioClip, start: Double, hits: [Double],
                                       target: (Double) -> Double, song: Song) -> [ElasticPoint]? {
        guard item.duration > 0 else { return nil }
        var points: [ElasticPoint] = []
        var original: [Double] = []
        var stretched = false
        for hit in hits {
            let was = (hit - item.startTime) / item.duration
            let now = (target(hit) - start) / item.duration
            guard was > 0.0005, now > 0.0005, now < 0.995, let source = song.elasticSourceProgress(item, at: hit) else { continue }
            let lastNow = points.last?.position ?? 0, lastWas = original.last ?? 0, lastSource = points.last?.source ?? 0
            guard now > lastNow + 0.0005, source > lastSource + 0.000001, source < 0.999999 else { continue }
            let ratio = (was - lastWas) / (now - lastNow)
            guard ratio >= 0.5, ratio <= 2 else { continue }
            if abs(now - was) * item.duration > 0.0005 { stretched = true }
            points.append(ElasticPoint(position: now, source: source)); original.append(was)
        }
        // The tail after the last hit also stays within a 2x stretch.
        while let last = points.last, let was = original.last {
            let ratio = (1 - was) / (1 - last.position)
            if ratio >= 0.5 && ratio <= 2 { break }
            points.removeLast(); original.removeLast()
        }
        let existing = !(item.elasticPoints ?? []).isEmpty
        guard !points.isEmpty, stretched || existing, ElasticPoint.valid(points) else { return nil }
        return points
    }

    /// Shortens an item at its end, keeping its elastic timing.
    static func cropped(_ item: AudioClip, duration: Double, song: Song) -> AudioClip {
        guard duration < item.duration - 0.000001 else { return item }
        var next = item
        let keep = duration / item.duration
        func prefix(_ peaks: [Double]) -> [Double] { Array(peaks.prefix(Int((Double(peaks.count) * keep).rounded()))) }
        next.waveform = prefix(item.waveform)
        next.waveformChannels = item.waveformChannels?.map(prefix)
        next.duration = duration
        guard let points = item.elasticPoints, !points.isEmpty else { return next }
        let length = song.unwarpedSourceLength(item) * (item.elasticSourceScale ?? 1)
        guard let end = song.elasticSourceProgress(item, at: item.startTime + duration), end > 0.000001, length > 0 else {
            next.elasticPoints = nil; next.elasticSourceScale = nil
            return next
        }
        next.elasticPoints = points.filter { $0.position * item.duration < duration - 0.0005 && $0.source < end - 0.000001 }
            .map { ElasticPoint(position: $0.position / keep, source: $0.source / end) }
        let base = song.unwarpedSourceLength(next)
        if next.elasticPoints?.isEmpty != false || !ElasticPoint.valid(next.elasticPoints ?? []) || base <= 0 {
            next.elasticPoints = nil; next.elasticSourceScale = nil
        } else {
            let scale = length * end / base
            next.elasticSourceScale = abs(scale - 1) < 0.000000001 ? nil : scale
        }
        return next
    }
}
