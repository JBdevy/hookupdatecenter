import Foundation
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

public struct TrackRole: Codable, Hashable, Sendable, RawRepresentable {
    public var rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let click = Self(rawValue: "click"), guide = Self(rawValue: "guide"), drums = Self(rawValue: "drums"), bass = Self(rawValue: "bass"), guitar = Self(rawValue: "guitar"), keys = Self(rawValue: "keys"), accordion = Self(rawValue: "accordion"), backingVocal = Self(rawValue: "backingVocal"), fx = Self(rawValue: "fx"), other = Self(rawValue: "other")
    public static let chords = Self(rawValue: "chords")
    public init(from decoder: Decoder) throws { rawValue = try decoder.singleValueContainer().decode(String.self) }
    public func encode(to encoder: Encoder) throws { var box = encoder.singleValueContainer(); try box.encode(rawValue) }
}
public struct AdjustedVideoSource: Codable, Equatable, Sendable {
    public struct Point: Codable, Equatable, Sendable { public var time: Double; public var source: Double }
    public var path: String
    public var points: [Point]
    public var loopStart: Double?
    public var loopLength: Double?
    func clock(at time: Double) -> (Double, Double) {
        guard points.count >= 2 else { return (time, 1) }
        let index = min(points.count - 2, max(0, points.lastIndex(where: { $0.time <= time }) ?? 0))
        let a = points[index], b = points[index+1]
        let rate = (b.source-a.source)/(b.time-a.time)
        return (a.source + (time-a.time)*rate, rate)
    }
}
public struct AudioFile: Codable, Equatable, Sendable { public var path: String; public var sha256: String? }
public struct ItemTempoReference: Codable, Equatable, Sendable { public var markerID: UUID; public var rate: Double; public init(markerID: UUID, rate: Double) { self.markerID = markerID; self.rate = rate } }
public struct ElasticPoint: Codable, Equatable, Sendable {
    public var position: Double
    public var source: Double
    // Normalized linear playback-rate slope for the interval after this marker.
    // The first marker also owns the interval from the start of the item.
    public var slopeBefore: Double? = nil
    public var slopeAfter: Double? = nil
    public init(position: Double, source: Double) {
        self.position = position; self.source = source
    }
    public static func valid(_ points: [Self]) -> Bool {
        guard points.count <= 256 else { return false }
        var previous = Self(position: 0, source: 0)
        for point in points {
            guard point.position.isFinite, point.source.isFinite,
                  [point.slopeBefore, point.slopeAfter].compactMap({ $0 }).allSatisfy({ $0.isFinite && abs($0) < 1 }),
                  point.position >= previous.position + 0.000001, point.source >= previous.source + 0.000001,
                  point.position <= 0.999999, point.source <= 0.999999 else { return false }
            previous = point
        }
        return true
    }
}
public struct ElasticSpeed: Equatable, Sendable {
    public var start: Double
    public var end: Double
    public func value(at fraction: Double) -> Double { start + (end - start) * fraction }
    public func distance(at fraction: Double) -> Double { fraction * (start + value(at: fraction)) / 2 }
    /// Schedule a continuous source mapping using available constant-rate voices.
    public func slices(duration: Double, emit: (Double, Double, Double) -> Void) {
        let count = Int(min(256, max(1, ceil(abs(end - start) * 100))))
        for slice in 0..<count {
            let a = Double(slice) / Double(count), b = Double(slice + 1) / Double(count)
            emit(a * duration, b * duration, value(at: (a + b) / 2))
        }
    }
    public static func laneOffset(rate: Double, height: Double) -> Double {
        -tanh(log2(max(0.01, rate))) * max(0, height / 2 - 6)
    }
    public static func label(_ rate: Double) -> String { String(format: "%.2fx", locale: Locale(identifier: "en_US_POSIX"), rate) }
}
public extension Array where Element == ElasticPoint {
    func slopeForElasticSpan(_ span: Int) -> Double {
        (span == 0 ? first?.slopeBefore : self[span - 1].slopeAfter) ?? 0
    }
    func speedForElasticSpan(_ span: Int, referenceRate: Double = 1) -> ElasticSpeed {
        let left = span == 0 ? Element(position: 0, source: 0) : self[span - 1]
        let next = span == count ? Element(position: 1, source: 1) : self[span]
        let mean = referenceRate * (next.source - left.source) / (next.position - left.position)
        let slope = slopeForElasticSpan(span)
        return ElasticSpeed(start: mean * (1 - slope), end: mean * (1 + slope))
    }
    private mutating func setElasticSlope(_ value: Double, span: Int) {
        let slope = abs(value) < 1e-12 ? nil : Optional(value)
        if span == 0 { self[0].slopeBefore = slope } else { self[span - 1].slopeAfter = slope }
    }
    /// A rate drag ripples subsequent anchors. Shift preserves both ends and
    /// changes the opposite rate by the amount required to consume the same audio.
    @discardableResult mutating func adjustElasticRate(index: Int, right: Bool, down: Double,
        preservePositions: Bool, reset: Bool, referenceRate: Double) -> Double {
        guard indices.contains(index), down.isFinite, referenceRate.isFinite, referenceRate > 0 else { return 1 }
        let span = right ? index + 1 : index
        let left = span == 0 ? 0 : self[span - 1].position
        let end = span == count ? 1 : self[span].position
        var speed = speedForElasticSpan(span, referenceRate: referenceRate)
        let sum = speed.start + speed.end, old = right ? speed.start : speed.end
        let steps = (down / 2).rounded(.towardZero)
        guard reset || steps != 0 else { return 1 }
        let lower = Swift.min(0.01, sum / 4)
        let target = reset ? 1 : Swift.max(lower, (round(old * 100) - steps) / 100)
        let near = preservePositions ? Swift.min(sum - lower, target) : target
        if right { speed.start = near; if preservePositions { speed.end = sum - near } }
        else { speed.end = near; if preservePositions { speed.start = sum - near } }
        let total = speed.start + speed.end
        let delta = preservePositions ? 0 : (end - left) * (sum / total - 1)
        let ratio = 1 + delta
        var changed = self
        if delta != 0 {
            for i in indices { changed[i].position = (self[i].position + (i >= span ? delta : 0)) / ratio }
        }
        changed.setElasticSlope((speed.end - speed.start) / total, span: span)
        guard Element.valid(changed) else { return 1 }
        self = changed
        return ratio
    }
    mutating func insertElasticAnchor(_ anchor: Element) {
        let span = firstIndex { $0.position >= anchor.position } ?? count
        let left = span == 0 ? 0 : self[span - 1].position
        let end = span == count ? 1 : self[span].position
        let speed = speedForElasticSpan(span)
        let middle = speed.value(at: (anchor.position - left) / (end - left))
        var replacement = self
        if span == 0, !replacement.isEmpty { replacement[0].slopeBefore = nil }
        replacement.insert(anchor, at: span)
        guard Element.valid(replacement) else { return }
        replacement.setElasticSlope((middle - speed.start) / (middle + speed.start), span: span)
        replacement.setElasticSlope((speed.end - middle) / (speed.end + middle), span: span + 1)
        self = replacement
    }
    func constrainedElasticPosition(index: Int, proposed: Double) -> Double {
        let left = index > 0 ? self[index - 1] : Element(position: 0, source: 0)
        let right = index + 1 < count ? self[index + 1] : Element(position: 1, source: 1)
        let source = self[index].source
        let lower = left.position + Swift.max(0.000002, (source - left.source) / 8)
        let upper = right.position - Swift.max(0.000002, (right.source - source) / 8)
        return lower <= upper ? Swift.max(lower, Swift.min(upper, proposed)) : self[index].position
    }
}
public struct AudioClip: Codable, Identifiable, Equatable, Sendable { public static let maximumGainDecibels: Double = 30; public static let maximumGain = pow(10.0, maximumGainDecibels / 20); public var id: UUID; public var name: String; public var startTime: Double; public var duration: Double; public var separatedStemTracks: [UUID]?; public var sourceOffset: Double = 0; public var waveform: [Double] = []; public var audioFile: AudioFile?; public var gain: Double?; public var phaseInverted: Bool? = nil; public var pan: Double? = nil; public var normalizationGain: Double?; public var fadeIn: Double?; public var fadeOut: Double?; public var fadeControlsEnabled: Bool? = nil; public var fadeInCurve: Double? = nil; public var fadeInSCurve: Double? = nil; public var fadeOutCurve: Double? = nil; public var fadeOutSCurve: Double? = nil;  public var fadeTimelineStart: Double?; public var fadeTimelineDuration: Double?; public var channelMode: Int?; public var waveformChannels: [[Double]]?; public var muted: Bool?; public var playbackRate: Double?; public var recordingLane: Int?; public var loopStart: Double?; public var loopLength: Double?; public var fx: NativeFXSettings?; public var timecode: TimecodeSettings?; public var timecodeStartOffset: Double?; public var timecodeEndOffset: Double?; public var fxBypassed: Bool?; public var text: String?; public var midi: MIDIItem?; public var frozenMIDI: Bool?; public var renderedTiming: Bool?; public var pitchSemitones: Double? = nil; public var regionOwnerID: UUID? = nil; public var automation: TrackAutomation? = nil; public var automationSourceOffset: Double? = nil; public var tempoBasePlaybackRate: Double? = nil; public var renderedTempo: Bool? = nil; public var clickDouble: Bool? = nil; public var tempoRateReferences: [ItemTempoReference]? = nil; public var adjustedVideo: AdjustedVideoSource? = nil; public var elasticPoints: [ElasticPoint]? = nil; public var elasticSourceScale: Double? = nil; public var audioRate: Double { playbackRate ?? 1 } }
extension AudioClip {
    var itemWaveLFO: WaveLFOEnvelope? {
        guard fxBypassed != true, let envelope = fx?.activeWaveLFO, midi == nil, !isImage else { return nil }
        return envelope
    }
    func effectiveWaveLFO(inheriting trackEnvelope: WaveLFOEnvelope?) -> WaveLFOEnvelope? {
        if fxBypassed != true, fx?.inserted.contains(NativeFXSettings.waveLFOName) == true {
            return itemWaveLFO
        }
        guard let trackEnvelope, midi == nil, !isImage else { return nil }
        return trackEnvelope
    }
}

public extension AudioClip {
    func isTeleprompterLyric(on track: Track) -> Bool {
        track.kind.isTeleprompter && !isProjectionMedia && audioFile == nil && midi == nil
    }
    /// Items whose sound can be edited: standard tracks, plus media placed on
    /// Teleprompter, Video and the other special tracks.
    func hasEditableAudio(on track: Track) -> Bool { track.kind == .standard || isProjectionMedia }
    func hasSelectableMediaHeader(on track: Track) -> Bool {
        if midi != nil || audioFile != nil { return true }
        return track.kind == .standard && text == nil && timecode == nil &&
            (track.audioFile != nil || !waveform.isEmpty || waveformChannels?.isEmpty == false)
    }
    /// File-backed audio, including movie soundtracks independently of live video monitoring.
    public func audioMedia(on track: Track) -> AudioFile? {
        guard midi == nil, let file = audioFile ?? track.audioFile else { return nil }
        guard isProjectionMedia || track.kind == .video else { return track.kind == .standard ? file : nil }
        let ext = (file.path as NSString).pathExtension.lowercased()
        switch ext {
        case "mov", "mp4", "m4v", "avi", "mkv", "webm", "mpg", "mpeg", "wmv", "mts", "m2ts",
             "wav", "wave", "aif", "aiff", "aifc", "mp3", "m4a", "aac", "caf", "flac": return file
        default:
            #if canImport(UniformTypeIdentifiers)
            if let type = UTType(filenameExtension: ext), type.conforms(to: .movie) || type.conforms(to: .audio) { return file }
            #endif
            return nil
        }
    }
    private static let pictureExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "heic", "heif", "tif", "tiff", "bmp", "webp", "avif"]
    private static let movieExtensions: Set<String> = ["mp4", "mov", "m4v", "avi", "mkv", "webm", "wmv", "mpg", "mpeg"]
    var isProjectionMedia: Bool {
        if adjustedVideo != nil { return true }
        guard let path = audioFile?.path else { return false }
        if path.hasPrefix("Videos/") { return true }
        guard path.hasPrefix("/") || path.hasPrefix("LinkedMedia/") else { return false }
        let ext = (path as NSString).pathExtension.lowercased()
        return Self.pictureExtensions.contains(ext) || Self.movieExtensions.contains(ext)
    }
    func adjustedVideoSource(at edges: [Double], newTime: (Double) -> Double) -> AdjustedVideoSource? {
        guard let path = adjustedVideo?.path ?? audioFile?.path else { return nil }
        let prior = adjustedVideo?.points.map { startTime + $0.time } ?? []
        let boundaries = Set(edges + prior.filter { $0 > startTime && $0 < startTime + duration }).sorted()
        return AdjustedVideoSource(path: path, points: boundaries.map {
            .init(time: newTime($0) - newTime(startTime), source: adjustedVideo?.clock(at: $0-startTime).0 ?? (sourceOffset+($0-startTime)*audioRate))
        }, loopStart: adjustedVideo?.loopStart ?? loopStart, loopLength: adjustedVideo?.loopLength ?? loopLength)
    }
    func visualClip(at time: Double) -> Self {
        guard let visual = adjustedVideo else { return self }
        let elapsed = time - startTime, (source, rate) = visual.clock(at: elapsed)
        var copy = self; copy.audioFile = AudioFile(path: visual.path); copy.adjustedVideo = nil
        copy.sourceOffset = source - elapsed*rate; copy.playbackRate = rate
        copy.loopStart = visual.loopStart; copy.loopLength = visual.loopLength
        return copy
    }
    var isImage: Bool {
        guard isProjectionMedia, let path = adjustedVideo?.path ?? audioFile?.path else { return false }
        return Self.pictureExtensions.contains((path as NSString).pathExtension.lowercased())
    }
}
/// The existing persisted channel field also identifies a MIDI take (zero PCM channels).
public enum TrackRecordingMode: Int, CaseIterable, Sendable {
    case midi = 0, mono = 1, stereo = 2
}
public struct TrackMIDIDevice: Codable, Equatable, Hashable, Sendable {
    public var identifier: String
    public var name: String
    public init(identifier: String, name: String) { self.identifier = identifier; self.name = name }
}

public struct ProgramChangeMarker: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var position: Double
    /// MIDI wire value (0...127); the interface displays 1...128.
    public var program: Int
    public var channel: Int
    public var name: String? = nil
    public var output: Int? = nil
    public var title: String { name.flatMap { $0.isEmpty ? nil : $0 } ?? "PC \(program + 1)" }
}
public struct ChordMarker: Codable, Identifiable, Equatable, Sendable {
    public static let maximumNameLength = 12
    public var id: UUID
    public var regionID: UUID
    public var offset: Double
    public var name: String
}
public struct ProgramChangeLayout: Equatable, Sendable {
    public var lanes: [UUID: Int] = [:]
    public var count = 1
    public init(_ markers: [ProgramChangeMarker]) {
        let sorted = markers.enumerated().sorted { $0.element.position == $1.element.position ? $0.offset < $1.offset : $0.element.position < $1.element.position }
        var start = -Double.infinity, lane = 0
        for entry in sorted {
            if abs(entry.element.position - start) >= 0.000001 { start = entry.element.position; lane = 0 }
            lanes[entry.element.id] = lane; lane += 1; count = max(count, lane)
        }
    }
}
public enum TrackMixerComponent: Int, CaseIterable, Sendable {
    case patch = 1, fx = 2, envelope = 4, rec = 8, inputMonitor = 16, pan = 32, mute = 64, solo = 128, phase = 256, vuMeter = 512
    public static let compactMask = patch.rawValue | fx.rawValue | envelope.rawValue | rec.rawValue | pan.rawValue
    public var title: String {
        switch self {
        case .patch: return "Patch"
        case .fx: return "FX"
        case .envelope: return "Envelope"
        case .rec: return "Rec"
        case .inputMonitor: return "Input Monitor"
        case .pan: return "Pan"
        case .mute: return "M"
        case .solo: return "S"
        case .phase: return "Phase"
        case .vuMeter: return "VU Meter"
        }
    }
}
public struct Track: Codable, Identifiable, Equatable, Sendable {
    /// nil inherits the global Timeline setting. Stored values override it for this track.
    public var stackedStems: Bool? = nil
    public var hiddenMixerComponents: Int? = nil
    public var supportsMixerComponents: Bool { kind == .standard && role.rawValue != "vinhetas" }
    public var allowsCompactMixerHeight: Bool { kind == .standard || kind == .programChange || kind == .click || kind == .chords || kind.isTeleprompter }
    public var availableMixerComponents: [TrackMixerComponent] {
        supportsMixerComponents ? TrackMixerComponent.allCases.filter { $0 != .vuMeter } : []
    }
    public func applicableMixerComponentMask(_ mask: Int) -> Int {
        supportsMixerComponents ? mask : mask & TrackMixerComponent.vuMeter.rawValue
    }
    public var mixerComponentMask: Int { applicableMixerComponentMask(hiddenMixerComponents ?? 0) }
    public func showsMixerComponent(_ component: TrackMixerComponent) -> Bool {
        mixerComponentMask & component.rawValue == 0
    }
    public var compactMixerControls: Bool {
        mixerComponentMask & TrackMixerComponent.compactMask == TrackMixerComponent.compactMask
    }

    /// Applied only by creation paths. Decoded nil/custom colors stay unchanged.
    public static let defaultStandardColor: UInt32 = 0x828282
    public var id: UUID; public var name: String; public var role: TrackRole
    public var volume: Double = 1, pan: Double = 0
    public var phaseInverted: Bool? = nil
    /// Visual row proportion; absent in existing projects means the standard height.
    public var heightScale: Double? = nil
    /// Optional visual identity; unknown future identifiers survive round trips.
    public var instrumentIcon: String? = "png:Other/waveform"
    public static let groupInstrumentIconID = "group"
    public func displayedInstrumentIcon(isGroup: Bool) -> String? {
        if isGroup { return Self.groupInstrumentIconID }
        return instrumentIcon == Self.groupInstrumentIconID ? nil : instrumentIcon
    }
    public var mute = false, solo = false
    public var output = 1
    public var automation: TrackAutomation?
    public var fx: NativeFXSettings?
    public var midiInput: Int?
    public var midiChannel: Int?
    public var midiOutput: Int?
    public var midiOutputDevice: TrackMIDIDevice?
    public var midiOutputChannel: Int?
    public var programChanges: [ProgramChangeMarker]?
    public var chordMarkers: [ChordMarker]? = nil
    public var programChangeLaneCount: Int { ProgramChangeLayout(programChanges ?? []).count }
    public func acceptsMIDI(status: UInt8) -> Bool {
        status >= 0x80 && status < 0xf0 && (midiChannel == nil || midiChannel == 0 || midiChannel == Int(status & 0x0f) + 1)
    }
    public var parentTrackID: UUID?
    public var stereoLink: TrackStereoLink?
    public var inputPatch: OutputPatch?
    mutating func selectLineInput(_ patch: OutputPatch) {
        inputPatch = patch
        if patch.firstChannel > 0 {
            midiInput = nil
            if recordingChannels == TrackRecordingMode.midi.rawValue { recordingChannels = patch.channelCount }
        }
    }
    mutating func selectMIDIInput(_ slot: Int?) {
        midiInput = slot
        if slot != nil {
            inputPatch = .some(.none)
            if !receivesMain { recordingChannels = TrackRecordingMode.midi.rawValue }
        }
    }
    /// I button: hear the input at any time.
    public var inputMonitoring: Bool?
    /// Monitor On/Off in the track's Rec options: hear the input while armed.
    /// Projects older than this field used `inputMonitoring == false` for both.
    public var recordingMonitoring: Bool?
    public var monitorsRecording: Bool { recordingMonitoring ?? (inputMonitoring != false) }
    public func monitorsInput(armed: Bool) -> Bool {
        !receivesMain && (inputMonitoring == true || (armed && monitorsRecording))
    }
    /// Neither the I button nor the Rec options let the input be heard.
    public var silencesInput: Bool { inputMonitoring != true && !monitorsRecording }
    public func monitorsMIDIInstrument(armed: Bool) -> Bool {
        !receivesMain && (armed || inputMonitoring == true)
    }
    public var recordingChannels: Int?
    public var recordingMode: TrackRecordingMode {
        let mode = TrackRecordingMode(rawValue: recordingChannels ?? 2) ?? .stereo
        return receivesMain && mode == .midi ? .stereo : mode
    }
    public var recordingFormat: String?
    public var recordingOutput: Bool? = nil
    public var receivesMain: Bool { routing?.mainReceiveSlot != nil }
    public var recordsOutput: Bool { receivesMain || role.rawValue == "vinhetas" || recordingOutput == true }
    public var recordingPostFader: Bool? = nil
    public var recordingPostFX: Bool? = nil
    public var timecode: TimecodeSettings?
    public var importedTimecodeItems: Bool?
    public var color: UInt32?
    public var patch: OutputPatch?
    public var secondaryPatch: OutputPatch?
    public var outputs: [OutputPatch]?
    public var routing: TrackRouting?
    public var outputPatches: [OutputPatch] {
        outputs ?? [patch ?? (parentTrackID == nil ? .master : .masterGroup)] + (secondaryPatch.map { [$0] } ?? [])
    }
    public var primaryOutput: OutputPatch { outputPatches.first ?? .none }
    public var secondaryOutput: OutputPatch { outputPatches.count > 1 ? outputPatches[1] : .none }
    public var audioFile: AudioFile?
    public var clips: [AudioClip] = []
    public var clickSound: AudioFile?
    public var freezeSource: TrackFreezeSource? = nil
    public var frozenItems: [ItemFreezeLink]? = nil

    public var freezeMenuTitle: String { freezeSource == nil ? "Freeze Track" : "Unfreeze Track" }

    mutating func installFreeze(_ rendered: AudioClip) {
        freezeSource = TrackFreezeSource(renderID: rendered.id, clips: clips, audioFile: audioFile, fx: fx, automation: automation)
        clips = [rendered]
        audioFile = nil
        fx = nil
        automation?.envelopes.removeAll { $0.target.kind == .nativeFX || $0.target.kind == .externalFX }
    }

    mutating func unfreeze() {
        guard let source = freezeSource else { return }
        clips.removeAll { $0.id == source.renderID }
        clips = source.clips + clips
        audioFile = source.audioFile
        fx = source.fx
        if var original = source.automation {
            let live = automation
            let mix = live?.envelopes ?? []
            original.envelopes = original.envelopes.compactMap { envelope in
                if envelope.target.kind == .nativeFX || envelope.target.kind == .externalFX { return envelope }
                return mix.first { $0.id == envelope.id }
            }
            let restored = Set(original.envelopes.map(\.id))
            original.envelopes += mix.filter { !restored.contains($0.id) }
            if var live { live.envelopes = original.envelopes; automation = live } else { automation = original }
        }
        freezeSource = nil
    }
}

public struct ItemFreezeLink: Codable, Equatable, Sendable {
    public var originalID: UUID
    public var renderID: UUID
    public var wasMuted: Bool
}

public struct TrackFreezeSource: Codable, Equatable, Sendable {
    public var renderID: UUID
    public var clips: [AudioClip]
    public var audioFile: AudioFile?
    public var fx: NativeFXSettings?
    public var automation: TrackAutomation?
}
public struct TrackStereoLink: Codable, Equatable, Sendable {
    public var partner: UUID
    public var left: Bool
    public var original: TrackLinkOriginal
}

/// Shared visual geometry. Overlapping items retain the existing minimum per lane.
public enum TrackHeightGeometry {
    /// Keep the same point of a row at the same screen Y through a height zoom.
    /// Without selection, use the first visible row, including its clipped fraction.
    public struct ScrollAnchor {
        public let row: Int
        public let fraction: Double
        public let screenY: Double
        public init?(heights: [Double], offset: Double, selected: Int?) {
            guard !heights.isEmpty, offset.isFinite else { return nil }
            let visible = heights.indices.filter { heights[$0] > 0 && heights[$0].isFinite }
            guard let last = visible.last else { return nil }
            var end = 0.0
            let first = heights.indices.first { index in
                end += heights[index]
                return heights[index] > 0 && end > offset
            } ?? last
            row = selected.flatMap { visible.contains($0) ? $0 : nil } ?? first
            let top = heights.prefix(row).reduce(0, +)
            let point = min(top + heights[row], max(top, offset))
            fraction = (point - top) / heights[row]
            screenY = point - offset
        }
        public func offset(heights: [Double]) -> Double? {
            guard heights.indices.contains(row), heights[row] > 0 else { return nil }
            return heights.prefix(row).reduce(0, +) + heights[row] * fraction - screenY
        }
    }
    public static let minimumScale = 0.1, maximumScale = 10.0
    public static func isValidScale(_ value: Double) -> Bool { value.isFinite && (minimumScale...maximumScale).contains(value) }
    public static func scale(_ value: Double?) -> Double { value.flatMap { isValidScale($0) ? $0 : nil } ?? 1 }
    public static let minimumLaneHeight = 66.0
    public static let compactMinimumLaneHeight = 28.0
    public static let desktopMinimumLaneHeight = 34.0
    public static let desktopCompactMinimumLaneHeight = 18.0
    // Leave the bottom identification line unobstructed as a track shrinks.
    public static let compactControlHeight = 78.0
    // The teleprompter has one row of buttons and can keep its fader at smaller heights.
    public static let teleprompterButtonsTop = 2.0
    public static let teleprompterButtonHeight = 22.0
    public static let teleprompterFaderTop = teleprompterButtonsTop + teleprompterButtonHeight + 6
    public static let specialTrackControlsHeight = 40.0
    public static func teleprompterLayout(rowHeight: Double, extraButtonHeight: Double = 0)
        -> (showsButtons: Bool, faderTop: Double, faderHeight: Double) {
        let railHeight = 20.0
        let railTop = teleprompterFaderTop + extraButtonHeight
        let nameHeight = 20.0
        if rowHeight >= railTop + railHeight + nameHeight + 3 {
            return (true, railTop, railHeight)
        }
        if rowHeight >= 34 {
            return (false, rowHeight - railHeight - 1, railHeight)
        }
        return (false, 0, 0)
    }
    public static func laneLimits(count: Int, allowsCompactHeight: Bool = false, desktop: Bool = false) -> ClosedRange<Double> {
        let regular = desktop ? desktopMinimumLaneHeight : minimumLaneHeight
        let compact = desktop ? desktopCompactMinimumLaneHeight : compactMinimumLaneHeight
        let minimum = allowsCompactHeight ? compact : regular
        return count > 1 ? max(desktop ? desktopCompactMinimumLaneHeight : 26, minimum / Double(count))...168 : minimum...240
    }
    public static func laneHeight(base: Double, scale: Double, count: Int, allowsCompactHeight: Bool = false, desktop: Bool = false) -> Double {
        let limits = laneLimits(count: count, allowsCompactHeight: allowsCompactHeight, desktop: desktop)
        return min(limits.upperBound, max(limits.lowerBound, base * (count > 1 ? 0.7 : 1) * scale))
    }
    /// Stop a shared zoom at the first row limit, keeping all row proportions.
    public static func globalLimits(scales: [Double], laneCounts: [Int], current: Double = 64, compact: [Bool] = [], desktop: Bool = false) -> ClosedRange<Double> {
        let hasCompact = compact.prefix(scales.count).contains(true)
        var lower = hasCompact ? Double.infinity : (desktop ? desktopMinimumLaneHeight : minimumLaneHeight), upper = 240.0
        for (index, scale) in scales.enumerated() {
            let count = laneCounts.indices.contains(index) ? laneCounts[index] : 1
            let isCompact = compact.indices.contains(index) && compact[index]
            let limits = laneLimits(count: count, allowsCompactHeight: isCompact, desktop: desktop), multiplier = scale * (count > 1 ? 0.7 : 1)
            // Full rows stop at their own floor while compact rows continue to shrink.
            if !hasCompact { lower = max(lower, limits.lowerBound / multiplier) }
            else if isCompact { lower = min(lower, limits.lowerBound / multiplier) }
            upper = min(upper, limits.upperBound / multiplier)
        }
        // A malformed combination from another editor still gets bounded rows.
        return lower <= upper ? lower...upper : current...current
    }
}
public struct TrackLinkOriginal: Codable, Equatable, Sendable {
    public var name: String
    public var color: UInt32?
    public var volume: Double
    public var pan: Double
    public var inputPatch: OutputPatch?
    public var output: Int
    public var patch: OutputPatch?
    public var secondaryPatch: OutputPatch?
    public var outputs: [OutputPatch]?
    public var routing: TrackRouting?
    public init(_ track: Track) {
        name = track.name; color = track.color; volume = track.volume; pan = track.pan
        inputPatch = track.inputPatch; output = track.output; patch = track.patch
        secondaryPatch = track.secondaryPatch; outputs = track.outputs; routing = track.routing
    }
    public func restore(_ track: inout Track) {
        track.name = name; track.color = color; track.volume = volume; track.pan = pan
        track.inputPatch = inputPatch; track.output = output; track.patch = patch
        track.secondaryPatch = secondaryPatch; track.outputs = outputs; track.routing = routing
        track.stereoLink = nil
    }
}
public extension Song {
    func linkableTracks(_ ids: Set<UUID>) -> [Int]? {
        guard ids.count == 2 else { return nil }
        let indices = tracks.indices.filter { ids.contains(tracks[$0].id) }
        guard indices.count == 2, indices[1] == indices[0] + 1,
              indices.allSatisfy({ index in
                  let track = tracks[index]
                  return track.kind == .standard && track.stereoLink == nil && !tracks.contains { $0.parentTrackID == track.id }
              }) else { return nil }
        return indices
    }
    mutating func linkTracks(_ ids: Set<UUID>, firstInput: Int, color: UInt32) {
        guard let indices = linkableTracks(ids), (1...1023).contains(firstInput) else { return }
        let top = tracks[indices[0]], bottom = tracks[indices[1]]
        for (offset, index) in indices.enumerated() {
            let original = tracks[index]
            tracks[index].stereoLink = TrackStereoLink(partner: offset == 0 ? bottom.id : top.id, left: offset == 0, original: TrackLinkOriginal(original))
            tracks[index].name = (offset == 0 ? "L - " : "R - ") + original.name
            tracks[index].color = color; tracks[index].volume = top.volume; tracks[index].pan = offset == 0 ? -1 : 1
            tracks[index].mute = top.mute; tracks[index].solo = top.solo
            tracks[index].selectLineInput(OutputPatch(firstChannel: firstInput + offset, channelCount: 1))
        }
    }
    mutating func selectLineInput(_ patch: OutputPatch, forTrack index: Int) {
        guard let link = tracks[index].stereoLink else {
            tracks[index].selectLineInput(patch)
            return
        }
        let first = min(1023, max(1, patch.firstChannel - (link.left ? 0 : 1)))
        tracks[index].selectLineInput(patch == .none ? .none : OutputPatch(firstChannel: first + (link.left ? 0 : 1), channelCount: 1))
        if let partner = tracks.firstIndex(where: { $0.id == link.partner }) {
            tracks[partner].selectLineInput(patch == .none ? .none : OutputPatch(firstChannel: first + (link.left ? 1 : 0), channelCount: 1))
        }
    }
    mutating func selectMIDIInput(_ slot: Int?, forTrack index: Int, clearLineInput: Bool = false) {
        if slot != nil || clearLineInput { selectLineInput(.none, forTrack: index) }
        tracks[index].selectMIDIInput(slot)
    }
    mutating func unlinkTracks(_ id: UUID) {
        guard let index = tracks.firstIndex(where: { $0.id == id }), let link = tracks[index].stereoLink else { return }
        link.original.restore(&tracks[index])
        if let other = tracks.firstIndex(where: { $0.id == link.partner }), let saved = tracks[other].stereoLink, saved.partner == id {
            saved.original.restore(&tracks[other])
        }
    }
}
public struct Part: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var startTime: Double
    public var endTime: Double
    public var color: UInt32? = nil
    public var uppercaseName: Bool? = nil
    public var parentRegionID: UUID? = nil
    public var pitchSemitones: Int? = nil
    public var pitchTrackIDs: [UUID]? = nil
    public var pitchGroupIDs: [UUID]? = nil
    public var multiLoops: [MultiLoop]? = nil
    public var totalLoop: Bool? = nil
    public var subplayInitSeconds: Double? = nil
    public var subplayInitBars: Int? = nil
    public static let maxSubplayInitSeconds = 10
    public static let maxSubplayInitBars = 5
    public var subplayInitSelection: Int {
        if let bars = subplayInitBars { return min(Self.maxSubplayInitBars, max(1, bars)) * 2 }
        if subplayInitSeconds == 0 { return 0 }
        return Int(min(Double(Self.maxSubplayInitSeconds), max(1, subplayInitSeconds ?? 1))) * 2 - 1
    }
    public var semitones: Int { pitchSemitones ?? 0 }
    public var usesUppercase: Bool { uppercaseName ?? true }
    public var displayName: String {
        guard usesUppercase else { return name }
        var depth = 0
        var result = ""
        for character in name {
            if character == "(" { depth += 1 }
            result += depth > 0 ? String(character) : String(character).uppercased()
            if character == ")" { depth = max(0, depth - 1) }
        }
        return result
    }
}
public struct TimelineMarker: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var position: Double
    public var color: UInt32
    public var unifiedRegionID: UUID? = nil
    public var regionOwnerID: UUID? = nil
    public var sourceRegionID: UUID? = nil
    public var tempoBPM: Double? = nil
    public var tempoBeats: Int? = nil
    public var tempoUnit: Int? = nil
    public var tempoTimebase: TempoMarkerTimebase? = nil
    public var tempoReferenceBPM: Double? = nil
    public var tempoPlaybackRate: Double? = nil
    public var regionTempoAnchor: Bool? = nil
    public var section: Bool? = nil
    public var loopSection: Bool? = nil
    public var automaticSectionTargetID: UUID? = nil
    public var automaticSectionRepeatCount: Int? = nil
    public var tempoCurve: TempoAutomationCurve? = nil
    public static let loopSectionColor: UInt32 = 0xff3030
    public var isLoopSection: Bool { isSection && loopSection == true }
    public var markerEditorName: String { (isLoopSection ? "*" : isSection ? "$" : "") + name }
    public mutating func applySectionPrefix() {
        guard !isTempo else { return }
        let raw = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.hasPrefix("$") || raw.hasPrefix("*") else { return }
        section = true; loopSection = raw.hasPrefix("*")
        let slot = (1...4).contains { raw.hasPrefix("*\($0)") }
        let suffix = String(raw.dropFirst(slot ? 2 : 1)).trimmingCharacters(in: .whitespacesAndNewlines)
        name = suffix.isEmpty ? (slot ? "Loop " + String(raw.dropFirst().prefix(1)) : isLoopSection ? "Loop" : "Trecho") : suffix
    }
    public var isSection: Bool { section == true && !isTempo }
    public var isTempo: Bool { tempoBPM != nil }
    public var isArrangementMarker: Bool { isSection && unifiedRegionID == nil && sourceRegionID == nil }
    public var isNavigationMarker: Bool { !isTempo && !isSection }
    public static let maximumNameLength = 256
    public static let maximumSectionNameLength = 256
    public static func flagWidths(_ markers: [Self], scale: Double, widths: [UUID: Double], regionEnds: [UUID: Double] = [:], facesLeft: Bool = false) -> [UUID: Double] {
        let ordered = markers.enumerated().sorted { $0.element.position == $1.element.position ? $0.offset < $1.offset : $0.element.position < $1.element.position }
        var result: [UUID: Double] = [:]
        if facesLeft {
            var previousEdge = 0.0
            for (index, entry) in ordered.enumerated() {
                let marker = entry.element, x = marker.position * scale
                // At project zero the head stays inside the viewport. Every
                // subsequent tempo head ends at its own vertical line.
                let available = marker.position == 0
                    ? (index + 1 < ordered.count ? ordered[index + 1].element.position * scale - 3 : .infinity)
                    : x - previousEdge - 3
                let width = min((widths[marker.id] ?? 0) + 10, available)
                if width >= 18 { result[marker.id] = width }
                previousEdge = marker.position == 0 ? max(0, width) : x
            }
            return result
        }
        var rightHead = Double.infinity
        for entry in ordered.reversed() {
            let marker = entry.element, x = marker.position * scale
            let boundary = (regionEnds[marker.id] ?? .infinity) * scale
            let width = min((widths[marker.id] ?? 0) + 10, rightHead - x - 3, boundary - x)
            if width >= 18 { result[marker.id] = width }
            rightHead = x
        }
        return result
    }

}
public struct Song: Codable, Identifiable, Equatable, Sendable {
    public var timelineContentEnd: Double {
        var end = 0.0
        for region in parts where region.endTime.isFinite { end = max(end, region.endTime) }
        for marker in markers ?? [] where marker.position.isFinite { end = max(end, marker.position) }
        for track in tracks {
            for item in track.clips {
                let itemEnd = item.startTime + item.duration
                if itemEnd.isFinite { end = max(end, itemEnd) }
            }
        }
        return end
    }

    /// The grid allows editing beyond the last item, marker or region.
    public var timelineScrollEnd: Double { timelineContentEnd + 60 * 60 * 60 }

    /// Complete-project audio export includes leading silence and stops at the
    /// last audio item's end, independently of region or auxiliary-track bounds.
    public var completeAudioExportEnd: Double {
        tracks.filter { $0.kind == .standard }.reduce(0) { end, track in
            track.clips.reduce(end) { latest, clip in
                guard clip.audioFile != nil || track.audioFile != nil else { return latest }
                return max(latest, clip.startTime + clip.duration)
            }
        }
    }

    public var id: UUID; public var name: String; public var duration: Double; public var bpm: Double
    public var tracks: [Track]; public var parts: [Part]
    public var markers: [TimelineMarker]?
    public var beatsPerBar: Int?
    public var beatUnit: Int?
    public var regionOwnershipInitialized: Bool? = nil
    public var regionOwnershipVersion: Int? = nil
    public var timeSettings: ProjectTimeSettings? = nil
    public var projectTime: ProjectTimeSettings { timeSettings ?? .legacy }
    public var meterBeats: Int { beatsPerBar ?? 4 }
    public var meterUnit: Int { beatUnit ?? 4 }
    public var barSeconds: Double { 60 / bpm * Double(meterBeats) * 4 / Double(meterUnit) }
    /// Presentation follows the internal song without changing the transport's
    /// unified boundary or queue. No sorting or list rebuilding during playback.
    public func playingSetlistRegion(_ id: UUID?, position: Double, expanded: Set<UUID>) -> Part? {
        guard let playing = parts.first(where: { $0.id == id }) else { return nil }
        let root = playing.parentRegionID.flatMap { parent in parts.first(where: { $0.id == parent }) } ?? playing
        guard expanded.contains(root.id) else { return root }
        var current: Part?
        for child in parts where child.parentRegionID == root.id && position >= child.startTime && position < child.endTime {
            if current == nil || child.startTime > current!.startTime || (child.startTime == current!.startTime && child.endTime > current!.endTime) { current = child }
        }
        return current ?? root
    }
    /// Show the next internal song until the unified region reaches its final
    /// song. This is presentation only: the armed transport queue stays intact.
    public func nextDrawerRegion(_ id: UUID?, position: Double) -> Part? {
        guard let playing = parts.first(where: { $0.id == id }) else { return nil }
        let parent = playing.parentRegionID ?? playing.id
        var next: Part?
        for child in parts where child.parentRegionID == parent && child.startTime > position {
            if next == nil || child.startTime < next!.startTime ||
                (child.startTime == next!.startTime && child.id.uuidString < next!.id.uuidString) { next = child }
        }
        return next
    }
    public func markerLabel(_ marker: TimelineMarker) -> String {
        if let bpm = marker.tempoBPM { return String(format: "%g  %d/%d", bpm, marker.tempoBeats ?? 4, marker.tempoUnit ?? 4) }
        guard let id = marker.sourceRegionID, let region = parts.first(where: { $0.id == id }) else { return marker.isSection ? marker.name.uppercased() : marker.name }
        return "\(region.semitones)st  " + region.displayName
    }
    /// Program Change heads share the normal marker boundary, while stacked
    /// messages at the same position remain independent on their own lanes.
    public func programChangeHeadWidth(at position: Double, naturalWidth: Double, scale: Double) -> Double {
        let end = parts.lazy.filter {
            $0.parentRegionID == nil && $0.startTime <= position && position < $0.endTime
        }.map(\.endTime).min() ?? .infinity
        let width = min(naturalWidth, (end - position) * scale)
        return width >= 18 ? width : 0
    }
    public func chordRegion(at position: Double) -> Part? {
        guard let id = regionOwner(at: position) else { return nil }
        return parts.first { $0.id == id && $0.startTime <= position && position < $0.endTime }
    }
    public func chord(at position: Double) -> String? {
        guard tracks.contains(where: { $0.kind == .chords && $0.chordMarkers?.isEmpty == false }),
              let region = chordRegion(at: position) else { return nil }
        let offset = position - region.startTime
        var current: ChordMarker?
        for track in tracks where track.kind == .chords {
            for marker in track.chordMarkers ?? [] where marker.regionID == region.id && marker.offset <= offset {
                if current == nil || marker.offset > current!.offset { current = marker }
            }
        }
        return current?.name
    }
    public var markerRegionEnds: [UUID: Double] {
        var result: [UUID: Double] = [:]
        let roots = parts.filter { $0.parentRegionID == nil }.sorted { $0.startTime < $1.startTime }
        let byID = Dictionary(uniqueKeysWithValues: roots.map { ($0.id, $0) })
        var active: [Part] = [], index = 0
        for marker in (markers ?? []).sorted(by: { $0.position < $1.position }) {
            while index < roots.count, roots[index].startTime <= marker.position {
                if roots[index].endTime > marker.position { active.append(roots[index]) }
                index += 1
            }
            active.removeAll { $0.endTime <= marker.position }
            if let group = marker.unifiedRegionID, let region = byID[group] {
                result[marker.id] = region.endTime
            } else if let end = active.map(\.endTime).min() {
                result[marker.id] = end
            }
        }
        return result
    }
    /// Each part ends at the next part in its song or the next song boundary.
    public var sectionMarkerEnds: [UUID: Double] {
        let markers = self.markers ?? []
        let sections = markers.filter(\.isArrangementMarker)
            .sorted { $0.position < $1.position }
        guard !sections.isEmpty else { return [:] }
        let roots = Dictionary(uniqueKeysWithValues: parts.filter { $0.parentRegionID == nil }.map { ($0.id, $0) })
        let ownerRoots = Dictionary(uniqueKeysWithValues: parts.map { ($0.id, $0.parentRegionID ?? $0.id) })
        let linked = Dictionary(grouping: markers.filter { !$0.isTempo && $0.unifiedRegionID != nil }) { $0.unifiedRegionID! }
        let flaggedChildren = Set(linked.values.flatMap { $0.compactMap(\.sourceRegionID) })
        var boundaries = linked.mapValues { $0.map(\.position) }
        for child in parts where !flaggedChildren.contains(child.id) {
            if let root = child.parentRegionID { boundaries[root, default: []].append(child.startTime) }
        }
        boundaries = boundaries.mapValues { $0.sorted() }
        var sectionTimes: [UUID?: (current: Double, next: Double)] = [:]
        var result: [UUID: Double] = [:]
        for section in sections.reversed() {
            let position = section.position
            let owner = section.regionOwnerID.flatMap { ownerRoots[$0] }.flatMap { roots[$0] }
            let root = owner.flatMap { $0.startTime <= position && position < $0.endTime ? $0 : nil }
                ?? regionMovementOwner(at: position).flatMap { roots[$0] }
            let rootID = root?.id
            var end = root?.endTime ?? duration
            let later = sectionTimes[rootID]
            let next = (later?.current == position ? later?.next : later?.current) ?? .infinity
            end = min(end, next)
            if let rootID, let cues = boundaries[rootID] {
                var low = 0, high = cues.count
                while low < high {
                    let middle = (low + high) / 2
                    if cues[middle] <= position { low = middle + 1 } else { high = middle }
                }
                if low < cues.count { end = min(end, cues[low]) }
            }
            if end > position { result[section.id] = end }
            sectionTimes[rootID] = (position, next)
        }
        return result
    }

    public var pitchGroups: [Track] {
        let parents = Set(tracks.compactMap(\.parentTrackID))
        return tracks.filter { $0.kind == .standard && parents.contains($0.id) }
    }
    public var pitchTracks: [Track] { let folders = Set(pitchGroups.map(\.id)); return tracks.filter { $0.kind == .standard && !folders.contains($0.id) } }
    public func pitchTargets(_ region: Part) -> (tracks: Set<UUID>, groups: Set<UUID>) {
        (Set(region.pitchTrackIDs ?? pitchTracks.map(\.id)), Set(region.pitchGroupIDs ?? pitchGroups.map(\.id)))
    }
    public func pitch(for track: UUID, region: Part?) -> Int {
        guard let region, region.semitones != 0, let source = tracks.first(where: { $0.id == track }), source.kind == .standard else { return 0 }
        let targets = pitchTargets(region)
        return targets.tracks.contains(track) || targets.groups.contains(track) || !Set(TrackHierarchy(tracks).ancestors(of: source.id)).isDisjoint(with: targets.groups) ? region.semitones : 0
    }
    public func pitchRegion(at position: Double, fallback: UUID? = nil) -> Part? {
        // Children own their audio even when a previous child's tail overlaps.
        let candidates = parts.filter { position >= $0.startTime && position < $0.endTime }
        return candidates.max { a, b in
            if (a.parentRegionID != nil) != (b.parentRegionID != nil) { return a.parentRegionID == nil }
            return a.startTime < b.startTime
        } ?? parts.first { $0.id == fallback }
    }
    public func isSilenced(_ track: Track) -> Bool {
        if track.kind != .standard { return track.mute }
        return track.mute || !(TrackHierarchy.soloAudibleTracks(tracks)?.contains(track.id) ?? true)
    }
}
extension Song {
    mutating func setTimelineNames(regions: [UUID: String], markers names: [UUID: String]) {
        for index in parts.indices {
            if let name = regions[parts[index].id] { parts[index].name = name }
        }
        for index in markers?.indices ?? 0..<0 {
            if let id = markers?[index].id, let name = names[id] { markers?[index].name = name }
        }
    }
}

public struct Setlist: Codable, Identifiable, Equatable, Sendable { public var id: UUID; public var name: String; public var songIds: [UUID] }
public struct RegionPlaylistDuplicate: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var regionId: UUID
    public init(id: UUID, regionId: UUID) { self.id = id; self.regionId = regionId }
}
public struct RegionPlaylist: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var songId: UUID
    /// Ordered row IDs. Original rows use the physical region ID; copies use an alias.
    public var regionIds: [UUID]
    public var duplicates: [RegionPlaylistDuplicate]? = nil
    public func regionSourceID(forEntry id: UUID) -> UUID {
        duplicates?.first { $0.id == id }?.regionId ?? id
    }
    public func isDuplicate(_ id: UUID) -> Bool { duplicates?.contains { $0.id == id } == true }
    public func region(forEntry id: UUID, in song: Song) -> Part? {
        guard regionIds.contains(id), var region = song.parts.first(where: { $0.id == regionSourceID(forEntry: id) }) else { return nil }
        region.id = id
        return region
    }
    @discardableResult public mutating func duplicateRegion(_ entry: UUID) -> UUID? {
        guard let index = regionIds.firstIndex(of: entry) else { return nil }
        let duplicate = RegionPlaylistDuplicate(id: UUID(), regionId: regionSourceID(forEntry: entry))
        duplicates = (duplicates ?? []) + [duplicate]
        regionIds.insert(duplicate.id, at: index + 1)
        return duplicate.id
    }
}
public struct SetlistBlock: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var songId: UUID
    public var playlistId: UUID?
    public var name: String
    public var color: UInt32
    public var beforeRegionId: UUID?
    public var symbol: Bool?
    public var showsSymbol: Bool { symbol ?? true }
}
public enum SetlistEntry: Identifiable, Equatable, Sendable {
    public static let followBlockColorKey = "jaras.setlist.followBlockColor"

    public static func blockTextColors(in entries: [Self]) -> [UUID: UInt32] {
        var active: UInt32?
        var colors: [UUID: UInt32] = [:]
        for entry in entries {
            switch entry {
            case .block(let block):
                active = block.color
            case .region(let region, _):
                if let active, region.parentRegionID == nil { colors[region.id] = active }
            }
        }
        return colors
    }

    case region(Part, number: Int)
    case block(SetlistBlock)
    public var id: UUID { switch self { case .region(let value, _): return value.id; case .block(let value): return value.id } }
    public var name: String { switch self { case .region(let value, _): return value.name; case .block(let value): return value.name } }
}
public struct RegionSetlist: Codable, Equatable, Sendable {
    public var playlists: [RegionPlaylist] = []
    public var selectedId: UUID?
    public var autoAdvance = false
    /// Limit generated queues to this setlist block; manual choices stay unrestricted.
    public var autoUntilBlockEnd: Bool?
    public var automaticSubplay: Bool?
    public var automaticSubplaySeconds: Double?
    public var automaticSubplayBars: Int?
    public var subplayExclusiveTrackIDs: [UUID]?
    public var automaticSubplayNext: Bool?
    public var subplayLeadSelection: Int {
        if automaticSubplayNext == true { return 11 }
        if let bars = automaticSubplayBars { return min(5, max(1, bars)) * 2 }
        return Int(subplayLeadTime) * 2 - 1
    }
    public var subplayLeadTime: Double { min(5, max(1, automaticSubplaySeconds ?? 1)) }
    public var prepareWithoutPlayback: Bool?
    public var preparesWithoutPlayback: Bool { prepareWithoutPlayback ?? false }
    public var stopAtRegionEnd: Bool?
    public var stopsAtRegionEnd: Bool { stopAtRegionEnd ?? false }
    public var blocks: [SetlistBlock]?
    /// Live performance history is portable with this project, not other sessions.
    public var liveEnabled: Bool?
    public var playedLiveRegionIDs: [UUID]?
}
public extension RegionSetlist {
    @discardableResult mutating func clonePlaylist(_ id: UUID) -> UUID? {
        guard let source = playlists.first(where: { $0.id == id }) else { return nil }
        let names = Set(playlists.filter { $0.songId == source.songId }.map(\.name))
        var base = source.name
        if let dash = base.lastIndex(of: "-"), let suffix = Int(base[base.index(after: dash)...]), suffix >= 2 {
            let candidate = String(base[..<dash])
            if names.contains(candidate) { base = candidate }
        }
        let prefix = base + "-"
        let last = names.compactMap { name -> Int? in
            guard name.hasPrefix(prefix) else { return nil }
            return Int(name.dropFirst(prefix.count))
        }.filter { $0 >= 2 && $0 < Int.max }.max() ?? 1
        var number = last + 1
        while names.contains(prefix + String(number)) { number += 1 }
        var copy = source; copy.id = UUID(); copy.name = prefix + String(number)
        let aliases = Dictionary(uniqueKeysWithValues: (source.duplicates ?? []).map { ($0.id, UUID()) })
        copy.regionIds = source.regionIds.map { aliases[$0] ?? $0 }
        copy.duplicates = source.duplicates?.map { RegionPlaylistDuplicate(id: aliases[$0.id]!, regionId: $0.regionId) }
        playlists.append(copy)
        let copiedBlocks = (blocks ?? []).filter { $0.playlistId == source.id }.map { block -> SetlistBlock in
            var copyBlock = block; copyBlock.id = UUID(); copyBlock.playlistId = copy.id
            copyBlock.beforeRegionId = block.beforeRegionId.map { aliases[$0] ?? $0 }
            return copyBlock
        }
        if !copiedBlocks.isEmpty { blocks = (blocks ?? []) + copiedBlocks }
        return copy.id
    }
    @discardableResult mutating func deletePlaylist(_ id: UUID) -> Bool {
        guard playlists.contains(where: { $0.id == id }) else { return false }
        let removed = Set(playlists.first(where: { $0.id == id })?.duplicates?.map(\.id) ?? [])
        playlists.removeAll { $0.id == id }
        playedLiveRegionIDs?.removeAll { removed.contains($0) }
        blocks?.removeAll { $0.playlistId == id }
        if selectedId == id { selectedId = nil }
        return true
    }
}
public struct SavedProjectCursor: Codable, Equatable, Sendable {
    public let songID: UUID
    public let position: Double
    public init(songID: UUID, position: Double) { self.songID = songID; self.position = position }
}
public struct ResolumeSettings: Codable, Equatable, Sendable {
    public var enabled = false
    public var host = "127.0.0.1"
    public var oscPort = 7000
    public var webPort = 8080
    public var includeMarkers = true
    public var withMarkers: [String: String] = [:]
    public var regionsOnly: [String: String] = [:]
    /// Optional for backward-compatible documents. Receiver paths and MIDI
    /// identifiers belong to CatLive Integration, never to this computer.
    public var integrationEnabled: Bool?
    public var integrationHost: String?
    public var integrationPort: Int?
    public var integrationMTCEnabled: Bool?
    public var integrationMIDIOutput: String?
    public var usesIntegration: Bool { integrationEnabled == true }
    public init() {}
    public static func assignment(_ text: String) -> (deck: Int, column: Int)? {
        let pair = text.split(separator: ":", omittingEmptySubsequences: false)
        guard pair.count == 2, let deck = Int(pair[0]), let column = Int(pair[1]),
              (0..<99999).contains(deck), (0..<99999).contains(column) else { return nil }
        return (deck, column)
    }

    public func validate() throws {
        guard !host.isEmpty, host.count <= 253, !host.contains(where: { $0.isWhitespace || $0 == "/" }),
              (1...65535).contains(oscPort), (1...65535).contains(webPort),
              withMarkers.count <= 100_000, regionsOnly.count <= 100_000 else {
            throw ProjectError.invalid("Invalid Resolume settings")
        }
        if usesIntegration {
            let address = integrationHost ?? ""
            guard !address.isEmpty, address.count <= 253,
                  !address.contains(where: { $0.isWhitespace || "/\\?#@".contains($0) }),
                  (1...65535).contains(integrationPort ?? 48726), (integrationMIDIOutput?.count ?? 0) <= 512 else {
                throw ProjectError.invalid("Invalid CatLive Integration settings")
            }
        }
    }
}
/// Opaque platform settings travel with a document even where their editor is unavailable.
/// Keep integer values exact and preserve nested values, including unknown future settings.
public indirect enum PortableProjectJSON: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case integer(Int64)
    case unsignedInteger(UInt64)
    case number(Double)
    case string(String)
    case array([PortableProjectJSON])
    case object([String: PortableProjectJSON])

    public init(from decoder: Decoder) throws {
        let box = try decoder.singleValueContainer()
        if box.decodeNil() { self = .null }
        else if let value = try? box.decode(Bool.self) { self = .bool(value) }
        else if let value = try? box.decode(Int64.self) { self = .integer(value) }
        else if let value = try? box.decode(UInt64.self) { self = .unsignedInteger(value) }
        else if let value = try? box.decode(Double.self) { self = .number(value) }
        else if let value = try? box.decode(String.self) { self = .string(value) }
        else if let value = try? box.decode([PortableProjectJSON].self) { self = .array(value) }
        else { self = .object(try box.decode([String: PortableProjectJSON].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var box = encoder.singleValueContainer()
        switch self {
        case .null: try box.encodeNil()
        case .bool(let value): try box.encode(value)
        case .integer(let value): try box.encode(value)
        case .unsignedInteger(let value): try box.encode(value)
        case .number(let value): try box.encode(value)
        case .string(let value): try box.encode(value)
        case .array(let value): try box.encode(value)
        case .object(let value): try box.encode(value)
        }
    }
}

public enum TimelineLocks {
    public static let regions = 1, itemPosition = 2
    public static let itemVolume = 8, itemPan = 16, itemMute = 32
    public static let all = regions | itemPosition | itemVolume | itemPan | itemMute
    public static func normalize(_ options: Int) -> Int {
        // Older projects stored one bit for volume and pan.
        (options & all) | (options & 4 == 0 ? 0 : itemVolume | itemPan)
    }
}
public struct Project: Codable, Identifiable, Equatable, Sendable {
    /// Additive packages already applied; repeated imports never restore deleted content.
    public var partialImportIDs: [UUID]? = nil
    /// Unfinished Reduce Project choices travel with the saved document.
    public var reductionDraft: PortableProjectJSON? = nil
    /// Permanent identity shared by copies used for redundant playback. Assigned by Save.
    public var projectSyncID: UUID? = nil
    /// Protect timeline positions and boundaries; nil keeps older projects unlocked.
    public var timelineMovementLocked: Bool? = nil
    /// Independent edit locks: regions/markers=1, item geometry=2, item gain/pan=4.
    public var timelineLockOptions: Int? = nil
    public var configuredTimelineLocks: Int { TimelineLocks.normalize(timelineLockOptions ?? TimelineLocks.all) }
    public var effectiveTimelineLocks: Int { timelineMovementLocked == true ? configuredTimelineLocks : 0 }
    /// Windows grandMA2 assignments and reserved destinations must survive a Mac save.
    public var windowsLighting: PortableProjectJSON? = nil
    public var resolume: ResolumeSettings? = nil
    /// Editing position captured by Save, portable with the document and backups.
    public var savedCursor: SavedProjectCursor? = nil
    /// Migrated arrangements retain their own timing when opening the document.
    public var importedTimeline: Bool? = nil
    public var id: UUID; public var name: String
    public var projectFormatVersion = 1, minimumJarasVersion = "1.0.0"
    public var createdAt: String, updatedAt: String
    public var setlists: [Setlist]; public var songs: [Song]
    public var regionSetlist: RegionSetlist?
    public var masterPan: Double?
    public var masterVolume: Double?
    public var masterMute: Bool?
    public var masterSolo: Bool?
    public var masterMono: Bool?
    public var masterPhaseInverted: Bool?
    public static let defaultMasterColor: UInt32 = 0x414141
    public var masterColor: UInt32? = Project.defaultMasterColor
    public var masterAutomation: TrackAutomation?
    public var masterFX: NativeFXSettings?
    public var masterPatch: OutputPatch?
    public var masterSecondaryPatch: OutputPatch?
    public var masterOutputs: [OutputPatch]?
    public var masterOutputPatches: [OutputPatch] { masterOutputs ?? [masterPatch ?? .stereo] + (masterSecondaryPatch.map { [$0] } ?? []) }
    public static func timecodeItemID(_ region: UUID) -> UUID {
        var text = region.uuidString
        let digit = Int(String(text.removeFirst()), radix: 16)!
        return UUID(uuidString: String(digit ^ 8, radix: 16) + text)!
    }
    public func validate() throws { try validate(reusing: nil) }
    fileprivate func validate(reusing cache: ProjectValidationCache?) throws {
        guard projectFormatVersion == 1, minimumJarasVersion == "1.0.0", !name.isEmpty else { throw ProjectError.invalid("Versão ou nome do projeto inválido.") }
        if let savedCursor {
            guard savedCursor.position.isFinite, savedCursor.position >= 0 else { throw ProjectError.invalid("Invalid saved cursor position") }
        }
        guard (masterVolume ?? 1).isFinite, (0...pow(10.0, 12.0 / 20.0)).contains(masterVolume ?? 1) else { throw ProjectError.invalid("Invalid master volume") }
        guard (masterPan ?? 0).isFinite, (-1...1).contains(masterPan ?? 0) else { throw ProjectError.invalid("Invalid master pan") }
        guard masterColor == nil || masterColor! <= 0xffffff else { throw ProjectError.invalid("Invalid master color") }
        try resolume?.validate()
        try masterFX?.validate()
        try masterAutomation?.validate()
        try masterPatch?.validate(allowMaster: false, allowNone: true)
        try masterSecondaryPatch?.validate(allowMaster: false, allowNone: true)
        for patch in masterOutputPatches { try patch.validate(allowMaster: false, allowNone: true) }
        guard songs.flatMap(\.tracks).filter({ $0.role.rawValue == "vinhetas" }).count <= 1 else { throw ProjectError.invalid("Only one VINHETAS-FX track is allowed") }
        var identifiers: Set<UUID> = [id]
        guard songs.flatMap(\.tracks).filter({ $0.kind == .programChange }).count <= 1 else { throw ProjectError.invalid("Only one Program Change track is allowed") }
        guard songs.flatMap(\.tracks).filter({ $0.kind == .timecode }).count <= 1 else { throw ProjectError.invalid("Only one Timecode track is allowed") }
        guard songs.flatMap(\.tracks).filter({ $0.kind == .click }).count <= 1 else { throw ProjectError.invalid("Only one Click track is allowed") }
        func register(_ id: UUID) throws { guard identifiers.insert(id).inserted else { throw ProjectError.invalid("UUID duplicado.") } }
        for song in songs {
            try song.validateTrackRouting()
            try register(song.id)
            guard (1...32).contains(song.meterBeats), TimelineTempo.beatUnits.contains(song.meterUnit) else { throw ProjectError.invalid("Invalid time signature.") }
            try song.projectTime.validate()
            guard song.duration.isFinite, song.duration > 0, song.bpm.isFinite, song.bpm > 0 else { throw ProjectError.invalid("Tempo de música inválido.") }
            var ancestors: [UUID] = []
            let audioTracks = Set(song.tracks.filter { $0.kind == .standard }.map(\.id))
            for track in song.tracks {
                if let parent = track.parentTrackID {
                    guard let index = ancestors.firstIndex(of: parent), parent != track.id, audioTracks.contains(parent) else { throw ProjectError.invalid("Invalid track group") }
                    ancestors.removeSubrange((index + 1)..<ancestors.count)
                } else { ancestors.removeAll(keepingCapacity: true) }
                ancestors.append(track.id)
                try register(track.id)
                if let fixed = track.fixedName { guard (track.name == fixed || (track.kind == .click && track.name == "Click") || (track.kind == .teleprompt && track.name == "Teleprompter")), (!track.solo || track.kind == .video || track.kind == .click || track.kind == .programChange), track.parentTrackID == nil else { throw ProjectError.invalid("Invalid special track") } }
                guard track.clickSound == nil || track.kind == .click else { throw ProjectError.invalid("Custom click sound requires a Click track") }
                if track.kind == .click { guard track.fx == nil, track.audioFile == nil, track.midiInput == nil, track.inputPatch == nil, track.midiChannel == nil, track.recordingChannels == nil, track.recordingFormat == nil else { throw ProjectError.invalid("Click tracks cannot record or contain FX") } }
                if track.kind.isText { guard !track.mute, track.fx == nil, track.audioFile == nil, track.midiInput == nil, track.midiChannel == nil, track.recordingFormat == nil, track.recordingChannels == nil else { throw ProjectError.invalid("Text tracks cannot contain audio controls") } }
                if let link = track.stereoLink {
                    guard track.kind == .standard, let other = song.tracks.first(where: { $0.id == link.partner }),
                          other.id != track.id, other.stereoLink?.partner == track.id, other.stereoLink?.left != link.left,
                          !song.tracks.contains(where: { $0.parentTrackID == track.id }),
                          track.volume == other.volume, track.pan == -other.pan,
                          let input = track.inputPatch, let otherInput = other.inputPatch,
                          (input == .none && otherInput == .none) ||
                            (input.channelCount == 1 && otherInput.channelCount == 1 &&
                             otherInput.firstChannel == input.firstChannel + (link.left ? 1 : -1)) else { throw ProjectError.invalid("Invalid linked tracks") }
                }
                // Cross-track links, hierarchy and all global IDs are checked
                // on every edit. Only unchanged local metadata can reuse a
                // successful validation; populated waveform arrays never skip.
                if cache?.canReuse(track, song: song, project: id) == true {
                    for clip in track.clips { try register(clip.id) }
                    continue
                }
                if track.kind == .programChange {
                    guard track.clips.isEmpty, track.audioFile == nil, track.fx == nil, track.parentTrackID == nil,
                          track.inputPatch == nil, track.recordingChannels == nil else { throw ProjectError.invalid("Program Change tracks accept only program markers") }
                    var ids = Set<UUID>()
                    guard track.programChangeLaneCount <= 6 else { throw ProjectError.invalid("Only six Program Change markers are allowed at the same position") }
                    for marker in track.programChanges ?? [] {
                        guard marker.position.isFinite, marker.position >= 0, (0...127).contains(marker.program),
                              (1...16).contains(marker.channel), ids.insert(marker.id).inserted, marker.output == nil || (1...6).contains(marker.output!)
                        else { throw ProjectError.invalid("Invalid Program Change marker") }
                    }
                } else if track.programChanges != nil || track.midiOutput != nil { throw ProjectError.invalid("Program Change settings require a Program Change track") }
                if let chords = track.chordMarkers, !chords.isEmpty {
                    guard track.kind == .chords, chords.allSatisfy({
                        $0.offset.isFinite && $0.offset >= 0 && (1...ChordMarker.maximumNameLength).contains($0.name.count)
                    }), Set(chords.map(\.id)).count == chords.count else { throw ProjectError.invalid("Invalid chord marker") }
                }
                if let channel = track.midiOutputChannel {
                    guard track.kind == .standard, track.role.rawValue != "vinhetas", (1...16).contains(channel)
                    else { throw ProjectError.invalid("Invalid track MIDI output channel") }
                }
                if let device = track.midiOutputDevice {
                    guard track.kind == .standard, track.role.rawValue != "vinhetas",
                          !device.identifier.isEmpty, device.identifier.utf8.count <= 4096, device.name.utf8.count <= 4096
                    else { throw ProjectError.invalid("Invalid track MIDI output device") }
                }
                guard track.midiOutput == nil || (1...6).contains(track.midiOutput!) else { throw ProjectError.invalid("Invalid MIDI output") }
                try track.timecode?.validate()
                guard track.color == nil || track.color! <= 0xffffff else { throw ProjectError.invalid("Invalid track color") }
                guard track.heightScale == nil || TrackHeightGeometry.isValidScale(track.heightScale!) else { throw ProjectError.invalid("Invalid track height") }
                try track.fx?.validate()
                try track.automation?.validate()
                if track.kind.isSingleLane {
                    let layers = track.kind.isTeleprompter ? [track.clips.filter(\.isProjectionMedia)] : [track.clips]
                    for layer in layers {
                        let clips = layer.sorted { $0.startTime < $1.startTime }
                        guard zip(clips, clips.dropFirst()).allSatisfy({ $0.startTime + $0.duration <= $1.startTime + 0.0000001 }) else {
                            throw ProjectError.invalid("Teleprompter, Video and Chords items cannot overlap")
                        }
                    }
                }
                guard track.midiChannel == nil || (1...16).contains(track.midiChannel!) else { throw ProjectError.invalid("Invalid MIDI channel") }
                guard track.midiInput == nil || (1...6).contains(track.midiInput!) || (track.kind == .programChange && track.midiInput == -1) else { throw ProjectError.invalid("Invalid MIDI input") }
                try track.inputPatch?.validate(allowMaster: false, allowNone: true)
                guard track.recordingChannels == nil || TrackRecordingMode(rawValue: track.recordingChannels!) != nil else { throw ProjectError.invalid("Invalid recording channel mode") }
                guard track.recordingFormat == nil || ["wav", "wav32", "mp3"].contains(track.recordingFormat!) else { throw ProjectError.invalid("Invalid recording format") }
                try track.patch?.validate(allowMaster: true, allowGroup: track.parentTrackID != nil, allowNone: true)
                try track.secondaryPatch?.validate(allowMaster: true, allowGroup: track.parentTrackID != nil, allowNone: true)
                for patch in track.outputPatches { try patch.validate(allowMaster: true, allowGroup: track.parentTrackID != nil, allowNone: true) }
                guard track.volume.isFinite, (0...pow(10.0, 12.0 / 20.0)).contains(track.volume), track.pan.isFinite, (-1...1).contains(track.pan), track.output > 0 else { throw ProjectError.invalid("Controle de pista inválido.") }
                for clip in track.clips {
                    if clip.frozenMIDI == true || clip.renderedTiming == true || clip.renderedTempo == true {
                        guard track.kind == .standard, clip.audioFile != nil, clip.midi == nil else { throw ProjectError.invalid("Frozen MIDI requires an audio item") }
                    }
                    if let midi = clip.midi {
                        guard track.kind == .standard, clip.audioFile == nil, clip.text == nil else { throw ProjectError.invalid("MIDI items require an instrument track and cannot contain audio") }
                        try midi.validate()
                    }
                    guard track.kind != .click || clip.audioFile == nil || clip.isProjectionMedia else { throw ProjectError.invalid("Click items use the built-in sound") }
                    guard clip.text == nil || track.kind.isText else { throw ProjectError.invalid("Text items require a Teleprompter or Chords track") }
                    // Source timing also locates the visual repeat seams of stretched text.
                    if track.kind.isText && !clip.isProjectionMedia { guard clip.audioFile == nil, clip.gain == nil, clip.muted != true, clip.waveform.isEmpty, (clip.waveformChannels ?? []).isEmpty, clip.loopLength != nil || (clip.sourceOffset == 0 && clip.loopStart == nil) else { throw ProjectError.invalid("Text items cannot contain audio") } }
                    guard clip.fx == nil || track.kind == .standard || clip.isProjectionMedia else { throw ProjectError.invalid("Item FX requires an audio item") }
                    guard clip.fxBypassed == nil || track.kind == .standard || clip.isProjectionMedia else { throw ProjectError.invalid("Item FX requires an audio item") }
                    try clip.fx?.validateForClip()
                    try clip.automation?.validate()
                    if let settings = clip.timecode {
                        guard track.kind == .timecode else { throw ProjectError.invalid("Timecode settings require a Timecode item") }
                        try settings.validate()
                    }
                    let timecodeOffsets = [clip.timecodeStartOffset, clip.timecodeEndOffset].compactMap { $0 }
                    guard timecodeOffsets.allSatisfy(\.isFinite), timecodeOffsets.isEmpty || track.kind == .timecode else { throw ProjectError.invalid("Invalid Timecode span") }
                    guard track.kind != .timecode || clip.isProjectionMedia || (clip.loopStart == nil && clip.loopLength == nil) else { throw ProjectError.invalid("Timecode items cannot repeat their source") }
                    if let start = clip.loopStart, !start.isFinite || start < 0 { throw ProjectError.invalid("Invalid loop start") }
                    if let length = clip.loopLength, !length.isFinite || length <= 0 { throw ProjectError.invalid("Invalid loop length") }
                    try register(clip.id)
                    guard (clip.waveformChannels ?? []).allSatisfy({ $0.allSatisfy { $0.isFinite && (0...1).contains($0) } }) else { throw ProjectError.invalid("Invalid channel waveform") }
                    guard clip.audioRate.isFinite, (1.0/32...32).contains(clip.audioRate) else { throw ProjectError.invalid("Invalid audio playback rate.") }
                    if let visual = clip.adjustedVideo {
                        guard clip.audioFile != nil, visual.points.count >= 2, visual.points[0].time == 0,
                              visual.points.allSatisfy({ $0.time.isFinite && $0.source.isFinite && $0.source >= 0 }),
                              zip(visual.points, visual.points.dropFirst()).allSatisfy({ $0.time < $1.time && $0.source < $1.source }),
                              visual.loopStart.map({ $0.isFinite && $0 >= 0 }) ?? true,
                              visual.loopLength.map({ $0.isFinite && $0 > 0 }) ?? true else { throw ProjectError.invalid("Invalid adjusted video clock") }
                    }
                    guard ElasticPoint.valid(clip.elasticPoints ?? []), clip.elasticSourceScale.map({ $0.isFinite && $0 > 0 }) ?? true else { throw ProjectError.invalid("Invalid elastic points") }
                    let tempoReferences = clip.tempoRateReferences ?? []
                    guard Set(tempoReferences.map(\.markerID)).count == tempoReferences.count, tempoReferences.allSatisfy({ $0.rate.isFinite && $0.rate > 0 }) else { throw ProjectError.invalid("Invalid item tempo reference") }
                    if let reference = clip.tempoBasePlaybackRate { guard reference.isFinite, (1.0/32...32).contains(reference) else { throw ProjectError.invalid("Invalid tempo playback reference.") } }
                    guard clip.channelMode == nil || (0...4).contains(clip.channelMode!) else { throw ProjectError.invalid("Invalid item channel mode") }
                guard (clip.pitchSemitones ?? 0).isFinite, (-12...12).contains(clip.pitchSemitones ?? 0) else { throw ProjectError.invalid("Invalid item pitch") }
                guard clip.normalizationGain == nil || (clip.normalizationGain!.isFinite && clip.normalizationGain! >= 0) else { throw ProjectError.invalid("Invalid normalization gain") }
                    guard [clip.fadeInCurve, clip.fadeInSCurve, clip.fadeOutCurve, clip.fadeOutSCurve].allSatisfy({ $0 == nil || ($0!.isFinite && (-1...1).contains($0!)) }) else { throw ProjectError.invalid("Invalid fade curve") }
                    guard [clip.fadeIn, clip.fadeOut].allSatisfy({ $0 == nil || ($0!.isFinite && $0! >= 0) }) else { throw ProjectError.invalid("Invalid item fade") }
                    guard (clip.pan ?? 0).isFinite, (-1...1).contains(clip.pan ?? 0) else { throw ProjectError.invalid("Invalid item pan") }
                    guard clip.gain == nil || (clip.gain!.isFinite && clip.gain! >= 0) else { throw ProjectError.invalid("Invalid clip gain") }
                    guard clip.startTime.isFinite, clip.duration.isFinite, clip.startTime >= 0, clip.duration > 0, clip.startTime + clip.duration <= song.duration, clip.sourceOffset.isFinite, clip.sourceOffset >= 0, clip.waveform.allSatisfy({ $0.isFinite && (0...1).contains($0) }) else { throw ProjectError.invalid("Bloco de áudio inválido.") }
                }
                for file in [track.audioFile, track.clickSound].compactMap({ $0 }) + track.clips.compactMap(\.audioFile) + track.clips.compactMap({ $0.adjustedVideo.map { AudioFile(path: $0.path) } }) {
                    let parts = file.path.split(separator: "/", omittingEmptySubsequences: false)
                    guard !file.path.isEmpty, !file.path.contains("\\"), !file.path.contains(":"), parts.allSatisfy({ !$0.isEmpty && $0 != ".." && $0 != "." }) else { throw ProjectError.invalid("Use caminhos relativos para o áudio.") }
                    if let hash = file.sha256 { guard hash.count == 64, hash.allSatisfy({ $0.isHexDigit }) else { throw ProjectError.invalid("SHA-256 inválido.") } }
                }
            }
            for marker in song.markers ?? [] {
                guard marker.automaticSectionRepeatCount.map({ (1...20).contains($0) }) ?? true else { throw ProjectError.invalid("Invalid automatic section repeat count") }
                if let bpm = marker.tempoBPM {
                    guard bpm.isFinite, TimelineTempo.bpmRange.contains(bpm), (1...32).contains(marker.tempoBeats ?? 4), TimelineTempo.beatUnits.contains(marker.tempoUnit ?? 4), marker.unifiedRegionID == nil, marker.sourceRegionID == nil else { throw ProjectError.invalid("Invalid tempo marker") }
                    if let reference = marker.tempoReferenceBPM, !reference.isFinite || !TimelineTempo.bpmRange.contains(reference) { throw ProjectError.invalid("Invalid tempo reference") }
                    if let rate = marker.tempoPlaybackRate, !rate.isFinite || rate <= 0 { throw ProjectError.invalid("Invalid tempo playback rate") }
                } else if marker.tempoBeats != nil || marker.tempoUnit != nil || marker.tempoTimebase != nil || marker.tempoReferenceBPM != nil || marker.tempoPlaybackRate != nil || marker.regionTempoAnchor != nil { throw ProjectError.invalid("Invalid tempo marker") }
                try register(marker.id)
                guard !marker.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      (marker.unifiedRegionID != nil || marker.name.count <= (marker.isSection ? TimelineMarker.maximumSectionNameLength : TimelineMarker.maximumNameLength)), marker.color <= 0xffffff,
                      marker.position.isFinite, marker.position >= 0, marker.position <= song.duration else { throw ProjectError.invalid("Invalid marker") }
            }
            guard RegionLanes(parts: song.parts).count <= 2 else { throw ProjectError.invalid("No máximo duas regiões sobrepostas.") }
            for part in song.parts {
                for loop in part.multiLoops ?? [] { try register(loop.id); try loop.validate() }
                try register(part.id)
                if let parentID = part.parentRegionID {
                    guard let parent = song.parts.first(where: { $0.id == parentID }), parent.parentRegionID == nil,
                          parent.id != part.id, part.startTime >= parent.startTime, part.endTime <= parent.endTime else {
                        throw ProjectError.invalid("Invalid unified region")
                    }
                }
                guard (-12...12).contains(part.semitones), Set(part.pitchTrackIDs ?? []).count == (part.pitchTrackIDs ?? []).count, Set(part.pitchGroupIDs ?? []).count == (part.pitchGroupIDs ?? []).count else { throw ProjectError.invalid("Invalid region pitch") }
                guard part.color == nil || part.color! <= 0xFFFFFF else { throw ProjectError.invalid("Invalid region color") }
                guard part.startTime.isFinite, part.endTime.isFinite, part.startTime >= 0, part.endTime > part.startTime, part.endTime <= song.duration else { throw ProjectError.invalid("Intervalo da parte inválido.") }
            }
        }
        if let state = regionSetlist {
            for playlist in state.playlists {
                try register(playlist.id)
                guard !playlist.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      let song = songs.first(where: { $0.id == playlist.songId }),
                      Set(playlist.regionIds).count == playlist.regionIds.count,
                      playlist.regionIds.allSatisfy({ id in song.parts.contains { $0.id == playlist.regionSourceID(forEntry: id) } })
                else { throw ProjectError.invalid("Invalid region playlist") }
                for duplicate in playlist.duplicates ?? [] {
                    try register(duplicate.id)
                    guard playlist.regionIds.contains(duplicate.id),
                          song.parts.contains(where: { $0.id == duplicate.regionId && $0.parentRegionID == nil }) else {
                        throw ProjectError.invalid("Invalid region playlist duplicate")
                    }
                }
            }
            guard state.selectedId == nil || state.playlists.contains(where: { $0.id == state.selectedId }) else { throw ProjectError.invalid("Invalid selected playlist") }
            for block in state.blocks ?? [] {
                try register(block.id)
                guard !block.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, block.color <= 0xffffff,
                      let song = songs.first(where: { $0.id == block.songId }) else { throw ProjectError.invalid("Invalid setlist block") }
                if let playlist = block.playlistId {
                    guard let list = state.playlists.first(where: { $0.id == playlist && $0.songId == block.songId }),
                          block.beforeRegionId == nil || list.regionIds.contains(block.beforeRegionId!) else { throw ProjectError.invalid("Invalid block playlist") }
                } else if let before = block.beforeRegionId {
                    guard song.parts.contains(where: { $0.id == before }) else { throw ProjectError.invalid("Invalid block region") }
                }
            }
        }
        let songIDs = Set(songs.map(\.id))
        for setlist in setlists {
            try register(setlist.id)
            guard Set(setlist.songIds).count == setlist.songIds.count, setlist.songIds.allSatisfy(songIDs.contains) else { throw ProjectError.invalid("Repertório inválido.") }
        }
    }
    public static func empty(name: String) -> Project {
        let date = ISO8601DateFormatter().string(from: Date())
        let song = Song(id: UUID(), name: name, duration: 300, bpm: 120, tracks: [], parts: [], timeSettings: ProjectTimeSettings())
        return Project(id: UUID(), name: name, createdAt: date, updatedAt: date, setlists: [Setlist(id: UUID(), name: name, songIds: [song.id])], songs: [song])
    }
    public static func demo() -> Project {
        let names = ["Abertura", "Música 01", "Música 02", "Música 03", "Final"]
        let roles: [(String,TrackRole)] = [("Click",.click),("Guia",.guide),("Drums",.drums),("Percussão",.drums),("Bass",.bass),("Guitar L",.guitar),("Guitar R",.guitar),("Keys",.keys),("Strings",.keys),("Sanfona",.accordion),("Backing Vocal",.backingVocal),("FX",.fx)]
        let songs = names.enumerated().map { index, name -> Song in
            let duration = [96.0, 216, 240, 192, 120][index]
            let tracks = roles.enumerated().map { trackIndex, pair -> Track in
                var track = Track(id: UUID(), name: pair.0, role: pair.1)
                let sections = trackIndex < 5 ? 4 : 6
                for section in 0..<sections {
                    if trackIndex > 4 && (section + trackIndex) % 3 == 0 { continue }
                    let step = duration / Double(sections)
                    let start = Double(section) * step
                    let length = step * (trackIndex < 5 ? 1 : 0.85)
                    // Explicit demo overview, not analysis of a real audio file.
                    let peaks = (0..<96).map { sample in
                        let pulse = abs(sin(Double(sample * (trackIndex + 3) + section) * 0.43))
                        return 0.08 + pulse * (trackIndex < 5 ? 0.83 : 0.58)
                    }
                    track.clips.append(AudioClip(id: UUID(), name: pair.0, startTime: start, duration: length, waveform: peaks))
                }
                return track
            }
            return Song(id: UUID(), name: name, duration: duration, bpm: [96.0, 124, 108, 132, 90][index], tracks: tracks, parts: [])
        }
        let date = ISO8601DateFormatter().string(from: Date())
        return Project(id: UUID(), name: "Show de demonstração", createdAt: date, updatedAt: date, setlists: [Setlist(id: UUID(), name: "Repertório principal", songIds: songs.map(\.id))], songs: songs)
    }
}
public enum ProjectError: LocalizedError { case invalid(String); public var errorDescription: String? { if case .invalid(let text) = self { return text }; return nil } }
public struct QueueState: Codable, Equatable, Sendable { public var songId: UUID? }
public struct LoopState: Codable, Equatable, Sendable { public var enabled: Bool; public var start: Double? = nil; public var end: Double? = nil }
public struct SubPlayState: Codable, Equatable, Sendable { public var playing: Bool; public var position: Double }
public struct TransportBeatSeek: Codable, Equatable, Sendable {
    public var boundary: Double
    public var destination: Double
}
public struct TransportState: Codable, Equatable, Sendable {
    public var playbackStartRegionId: UUID? = nil
    public var subPlaybackStartRegionId: UUID? = nil
    public var exclusivePlaybackRegionId: UUID? = nil
    public var subExclusivePlaybackRegionId: UUID? = nil
    public var multiLoopsBypassed: Bool? = nil
    public var queuedSectionMarkerId: UUID?
    public var automaticSectionTriggerId: UUID? = nil
    public var automaticSectionNotice: String? = nil
    public var sectionQueueStartedAt: Double?
    public var sectionJumpSerial: UInt64?
    public var repeatWrapSerial: UInt64? = nil
    public var beatSeek: TransportBeatSeek? = nil
    public var multiLoop: MultiLoopPlayback?
    public var ignoreNextAfter: Double?
    public var ignoreNextEnd: Double?
    public var ignoreNextRegionId: UUID?
    public var subPlayPromotion: UInt64?
    public var playing: Bool; public var songId: UUID?; public var position: Double
    public var paused: Bool?
    public var editPosition: Double?
    public var regionId: UUID?; public var queuedRegionId: UUID?; public var queueStartedAt: Double?
    public var playlistEntryId: UUID? = nil
    public var queuedPlaylistEntryId: UUID? = nil
    public var queue: QueueState; public var loop: LoopState; public var subPlay: SubPlayState
}
/// Same membership rule as Core/Transport/PlaybackScope.hpp. Playback entry is
/// supplied by the engine, never recomputed from the advancing playhead.
public struct PlaybackScope: Equatable {
    public var minimum: Double = -.infinity
    public var maximum: Double = .infinity
    public func allows(_ itemStart: Double?) -> Bool {
        guard let itemStart else { return true }
        return itemStart >= minimum - 1e-6 && itemStart < maximum - 1e-6
    }
}
/// Immutable lookup for one audio revision. Avoid scanning every region and
/// every linked marker again for each playback fragment during a tempo edit.
public struct PlaybackItemStartIndex {
    private let initialized: Bool
    private let parts: [UUID: Part]
    private let starts: [UUID: Double]
    private let incoming: [UUID: [Part]]
    public init(song: Song) {
        initialized = song.regionOwnershipInitialized == true
        parts = Dictionary(uniqueKeysWithValues: song.parts.map { ($0.id, $0) })
        var starts: [UUID: Double] = [:], incoming: [UUID: [Part]] = [:]
        for part in song.parts {
            let start = song.playbackRegionStart(part)
            starts[part.id] = start
            if let parent = part.parentRegionID, start < part.startTime - 1e-6 {
                incoming[parent, default: []].append(part)
            }
        }
        self.starts = starts; self.incoming = incoming
    }
    public func start(for clip: AudioClip) -> Double? {
        guard initialized else { return clip.startTime }
        guard let id = clip.regionOwnerID, let part = parts[id] else { return nil }
        guard let parent = part.parentRegionID else { return clip.startTime }
        let candidates = (incoming[parent] ?? []).filter {
            $0.id != part.id && $0.startTime > part.startTime &&
            clip.startTime >= starts[$0.id]! - 1e-6 && clip.startTime < $0.startTime - 1e-6
        }
        if let next = candidates.max(by: { starts[$0.id]! < starts[$1.id]! }) { return starts[next.id] }
        return starts[part.id]
    }
}
public extension Song {
    /// Linked flags are editable playback boundaries; stored child bounds
    /// retain the original song extent for non-destructive arrangement edits.
    func playbackRegionStart(_ part: Part) -> Double {
        guard let parent = part.parentRegionID else { return part.startTime }
        return markers?.first { $0.sourceRegionID == part.id && $0.unifiedRegionID == parent }?.position ?? part.startTime
    }
    func playbackEntryRegion(at position: Double) -> UUID? {
        guard let root = parts.filter({ $0.parentRegionID == nil && position >= $0.startTime - 1e-6 && position < $0.endTime })
            .min(by: { $0.endTime - $0.startTime < $1.endTime - $1.startTime }) else { return nil }
        return parts.filter { $0.parentRegionID == root.id && playbackRegionStart($0) <= position + 1e-6 }
            .sorted { playbackRegionStart($0) == playbackRegionStart($1) ? $0.id.uuidString < $1.id.uuidString : playbackRegionStart($0) > playbackRegionStart($1) }.first?.id
    }
    func playbackItemStart(_ clip: AudioClip) -> Double? {
        guard regionOwnershipInitialized == true else { return clip.startTime }
        let owner = clip.regionOwnerID
        if let part = parts.first(where: { $0.id == owner }) {
            guard let parent = part.parentRegionID else { return clip.startTime }
            // Moving a song flag earlier includes onsets in the newly exposed
            // interval, while previous-song tails and deliberately moved items
            // beyond that interval keep their persisted attachment.
            if let incoming = parts.filter({
                $0.parentRegionID == parent && $0.id != part.id &&
                playbackRegionStart($0) < $0.startTime - 1e-6 &&
                clip.startTime >= playbackRegionStart($0) - 1e-6 && clip.startTime < $0.startTime - 1e-6 &&
                $0.startTime > part.startTime
            }).max(by: { playbackRegionStart($0) < playbackRegionStart($1) }) {
                return playbackRegionStart(incoming)
            }
            return playbackRegionStart(part)
        }
        return regionOwnershipInitialized == true ? nil : clip.startTime
    }
    func allowsExclusiveSubplay(_ transport: TransportState, head: Int, track: UUID, owner: UUID?, selectedTracks: Set<UUID>) -> Bool {
        guard head != 2, selectedTracks.contains(track), let owner else { return true }
        if head == 0, transport.subPlay.playing, transport.subExclusivePlaybackRegionId != nil { return false }
        guard let required = head == 0 ? transport.exclusivePlaybackRegionId : transport.subExclusivePlaybackRegionId else { return true }
        return owner == required
    }
    func playbackScope(_ transport: TransportState, head: Int = 0, destination: Double? = nil) -> PlaybackScope {
        let entry: UUID?
        if let destination { entry = playbackEntryRegion(at: destination) }
        else if head == 0 { entry = transport.playbackStartRegionId ?? transport.regionId }
        else { entry = transport.subPlaybackStartRegionId ?? transport.queuedRegionId }
        let part = parts.first { $0.id == entry && $0.parentRegionID != nil }
        return PlaybackScope(minimum: part.map { playbackRegionStart($0) } ?? -.infinity,
            maximum: head == 0 ? transport.ignoreNextAfter ?? .infinity : .infinity)
    }
}
public struct AudioRoute: Codable, Sendable { public var trackId: UUID; public var output: Int }
public struct AudioRouting: Codable, Sendable { public var routes: [AudioRoute] }
public struct MixerState: Codable, Sendable { public var tracks: [Track]; public var routing: AudioRouting }
public struct ShowSnapshot: Codable, Sendable { public var project: Project; public var transport: TransportState; public var nextSongId: UUID? }

public struct ProjectSyncMixer: Codable, Sendable {
    public struct Track: Codable, Sendable { public var id: UUID; public var volume: Double; public var pan: Double; public var mute: Bool; public var solo: Bool }
    public var masterVolume: Double; public var masterPan: Double; public var masterMute: Bool; public var masterSolo: Bool
    public var tracks: [Track]
}
public struct ProjectSyncHeight: Codable, Sendable { public var id: UUID; public var scale: Double? }
public struct ProjectSyncTuning: Codable, Sendable { public var id: UUID; public var steps: Int?; public var tracks: [UUID]?; public var groups: [UUID]? }
public struct PlaybackSnapshot: Codable, Sendable { public var transport: TransportState; public var nextSongId: UUID?; public var syncSetlist: RegionSetlist? = nil; public var syncMixer: ProjectSyncMixer? = nil; public var syncHeights: [ProjectSyncHeight]? = nil; public var syncTunings: [ProjectSyncTuning]? = nil }

/// Interval partitioning: adjacent items share a lane; simultaneous items never do.
public enum StemLayoutPreferences {
    public static let stackedKey = "jaras.timeline.stackedStems"
    public static let crossfadeKey = "jaras.timeline.crossfadeOverlaps"
    public static let stackedDefault = true
    public static var stacksByDefault: Bool {
        (UserDefaults.standard.object(forKey: stackedKey) as? Bool) ?? stackedDefault
    }
}

public extension Track {
    var usesStackedStems: Bool {
        stackedStems ?? (!kind.isTeleprompter && StemLayoutPreferences.stacksByDefault)
    }

    /// Rotate only the occupied slots. Three overlapping clips must all be reachable.
    mutating func cycleOverlappingStems(at time: Double) -> UUID? {
        guard usesStackedStems else { return nil }
        let hits = clips.indices.filter { clips[$0].startTime <= time && time < clips[$0].startTime + clips[$0].duration }
        guard hits.count > 1, let first = hits.first, let last = hits.last else { return nil }
        let previous = clips[last]
        for (lower, upper) in zip(hits, hits.dropFirst()).reversed() { clips[upper] = clips[lower] }
        clips[first] = previous
        return clips[last].id
    }
}
public struct TrackLanes: Equatable {
    // Imports can round clip boundaries to the nearest audio sample.
    private static let edgeTolerance = 1.0 / 44_100
    public var lanes: [UUID: Int] = [:]
    public var count: Int = 1
    private var localCounts: [UUID: Int] = [:]
    private var localLanes: [UUID: Int] = [:]
    private var stacked = false
    private var stackDepths: [UUID: Int] = [:]
    public init(track: Track) {
        stacked = track.usesStackedStems
        if stacked && track.clips.count < 2 { return }
        let ordered = track.clips.enumerated().sorted {
            if $0.element.startTime != $1.element.startTime { return $0.element.startTime < $1.element.startTime }
            // Equal-position lyrics keep their imported top-to-bottom order.
            if track.kind.isTeleprompter { return $0.offset < $1.offset }
            return $0.element.id.uuidString < $1.element.id.uuidString
        }
        if stacked {
            var first = 0
            while first < ordered.count {
                let clip = ordered[first].element
                var end = clip.startTime + clip.duration
                var last = first + 1
                while last < ordered.count && ordered[last].element.startTime < end - Self.edgeTolerance {
                    let next = ordered[last].element
                    end = max(end, next.startTime + next.duration)
                    last += 1
                }
                if last - first > 1 {
                    let frontToBack = ordered[first..<last].sorted { $0.offset > $1.offset }
                    for (depth, item) in frontToBack.enumerated() { stackDepths[item.element.id] = depth }
                }
                first = last
            }
            return
        }
        let orderedClips = ordered.map(\.element)
        var ends: [Double] = []
        // Lay out existing material first. A new take stays below the material
        // it overlaps, even if recording starts before that material begins.
        for clip in orderedClips where clip.recordingLane == nil {
            let lane = ends.firstIndex(where: { $0 <= clip.startTime + Self.edgeTolerance }) ?? ends.count
            if lane == ends.count { ends.append(0) }
            ends[lane] = clip.startTime + clip.duration
            lanes[clip.id] = lane
        }
        var placed = orderedClips.filter { $0.recordingLane == nil }
        let takes = orderedClips.filter { $0.recordingLane != nil }.sorted {
            if $0.recordingLane != $1.recordingLane { return ($0.recordingLane ?? 0) < ($1.recordingLane ?? 0) }
            if $0.startTime != $1.startTime { return $0.startTime < $1.startTime }
            return $0.id.uuidString < $1.id.uuidString
        }
        for clip in takes {
            let lane = recordingLane(start: clip.startTime, duration: clip.duration, clips: placed)
            lanes[clip.id] = lane
            placed.append(clip)
        }
        count = max(1, (lanes.values.max() ?? 0) + 1)
        // Connected overlap components have independent vertical geometry.
        // A gap (including exactly touching edges) releases the whole height;
        // a long item connecting two overlaps keeps a stable lane throughout.
        var component: [AudioClip] = []
        var componentEnd = -Double.infinity
        func finishComponent() {
            guard !component.isEmpty else { return }
            let used = Set(component.compactMap { lanes[$0.id] }).sorted()
            let compact = Dictionary(uniqueKeysWithValues: used.enumerated().map { ($0.element, $0.offset) })
            for clip in component {
                localCounts[clip.id] = max(1, used.count)
                localLanes[clip.id] = compact[lanes[clip.id] ?? 0] ?? 0
            }
            component.removeAll(keepingCapacity: true)
        }
        for clip in orderedClips {
            if clip.startTime >= componentEnd - Self.edgeTolerance { finishComponent() }
            if component.isEmpty { componentEnd = clip.startTime + clip.duration }
            else { componentEnd = max(componentEnd, clip.startTime + clip.duration) }
            component.append(clip)
        }
        finishComponent()
    }
    public func hasStackedOverlap(_ clipID: UUID) -> Bool { stackDepth(for: clipID) != nil }
    public func stackDepth(for clipID: UUID) -> Int? { stackDepths[clipID] }
    public func localCount(for clipID: UUID) -> Int { localCounts[clipID] ?? count }
    public func localLane(for clipID: UUID) -> Int { localLanes[clipID] ?? lanes[clipID] ?? 0 }
    /// An active take grows independently of the project snapshot. Reserve the
    /// conventional lanes until Stop commits its complete overlap component.
    public mutating func reserveRecordingLanes(count reserved: Int) {
        guard !stacked else { return }
        count = max(count, reserved)
        localCounts.removeAll(keepingCapacity: true)
        localLanes.removeAll(keepingCapacity: true)
    }
    /// No overlapping item means lane zero, regardless of items elsewhere.
    public func recordingLane(start: Double, duration: Double, clips: [AudioClip]) -> Int {
        let end = start + duration
        return clips.lazy.filter { $0.startTime < end - Self.edgeTolerance && $0.startTime + $0.duration > start + Self.edgeTolerance }
            .compactMap { lanes[$0.id] }.max().map { $0 + 1 } ?? 0
    }
}

public struct RegionLanes: Equatable {
    public var lanes: [UUID: Int] = [:]
    public var count: Int = 1
    public init(parts: [Part]) {
        var ends: [Double] = []
        for part in parts.filter({ $0.parentRegionID == nil }).sorted(by: { $0.startTime == $1.startTime ? ($0.endTime == $1.endTime ? $0.id.uuidString < $1.id.uuidString : $0.endTime > $1.endTime) : $0.startTime < $1.startTime }) {
            let lane = ends.firstIndex(where: { $0 <= part.startTime }) ?? ends.count
            if lane == ends.count { ends.append(part.endTime) } else { ends[lane] = part.endTime }
            lanes[part.id] = lane
        }
        count = max(1, ends.count)
    }
}


extension Project {
    mutating func setItemGains(_ ids: Set<UUID>, gain: Double) -> Set<UUID> {
        var changed = Set<UUID>()
        for s in songs.indices {
            for t in songs[s].tracks.indices {
                let clips = songs[s].tracks[t].clips, standard = songs[s].tracks[t].kind == .standard
                for (c, clip) in clips.enumerated() where ids.contains(clip.id) && (standard || clip.isProjectionMedia) && (clip.gain ?? 1) != gain {
                    songs[s].tracks[t].clips[c].gain = gain
                    changed.insert(clip.id)
                }
            }
        }
        return changed
    }
    mutating func setItemMutes(_ ids: Set<UUID>, muted: Bool) -> Set<UUID> {
        var changed = Set<UUID>()
        for song in songs.indices {
            for track in songs[song].tracks.indices {
                let clips = songs[song].tracks[track].clips, standard = songs[song].tracks[track].kind == .standard
                for (index, clip) in clips.enumerated() where ids.contains(clip.id) && (standard || clip.isProjectionMedia) && (clip.muted == true) != muted {
                    songs[song].tracks[track].clips[index].muted = muted
                    changed.insert(clip.id)
                }
            }
        }
        return changed
    }
}

public enum TrackKind: String, CaseIterable, Sendable {
    case standard, video, timecode, teleprompt, teleprompt2, chords, programChange
    case click = "generatedClick"
    public var defaultColor: UInt32? {
        switch self {
        case .click: return 0x77d18b
        case .programChange: return 0x91a8ff
        case .timecode: return 0xffdc52
        case .chords: return 0x529eff
        case .teleprompt, .teleprompt2: return 0x54ff93
        case .video: return 0xb47aff
        case .standard: return nil
        }
    }
    public var title: String { switch self { case .click: return "Metronome"; case .standard: return "Standard"; case .video: return "Video"; case .programChange: return "Program Change"; case .timecode: return "Timecode"; case .teleprompt: return "Teleprompter 1"; case .teleprompt2: return "Teleprompter 2"; case .chords: return "Chords" } }
    var defaultInstrumentIcon: String? {
        switch self {
        case .standard: return "png:Other/waveform"
        case .click: return "png:Other/metronome"
        default: return nil
        }
    }
    public var supportsTrackSolo: Bool { self == .standard || self == .click || self == .video || self == .programChange }
    public var supportsTrackMute: Bool { supportsTrackSolo || self == .timecode }
    public var isTeleprompter: Bool { self == .teleprompt || self == .teleprompt2 }
    public var isText: Bool { isTeleprompter || self == .chords }
    public var showsInstrumentIcon: Bool { !isText && self != .programChange }
    public var isSingleLane: Bool { isText || self == .video }
}
public struct TimecodeSettings: Codable, Equatable, Sendable {
    public var mode = "mtc"
    public var frameRate = 30.0
    public var offset = 0.0
    public var regionRelative = true
    public var midiDestination: Int32 = 0
    public init() {}
    public func validate() throws {
        guard ["mtc", "ltc"].contains(mode), [24.0,25,29.97,30].contains(frameRate), offset.isFinite, (0..<86400).contains(offset) else { throw ProjectError.invalid("Invalid timecode settings") }
    }
}
extension Track {
    public var kind: TrackKind { TrackKind(rawValue: role.rawValue) ?? .standard }
    public var fixedName: String? { kind == .standard ? nil : kind.title }
    public func canPlaceItem(start: Double, duration: Double, excluding id: UUID? = nil, media: Bool? = nil) -> Bool {
        guard kind != .programChange, start.isFinite, duration.isFinite, start >= 0, duration > 0 else { return false }
        guard kind.isSingleLane else { return true }
        let media = media ?? (id.flatMap { id in clips.first { $0.id == id }?.isProjectionMedia } ?? false)
        if kind.isTeleprompter && !media { return true }
        return !clips.contains { $0.id != id && (!kind.isTeleprompter || $0.isProjectionMedia == media) && start < $0.startTime + $0.duration - 0.0000001 && start + duration > $0.startTime + 0.0000001 }
    }
    /// Single-lane items can be dragged past one another, but never stacked.
    public func constrainedItemStart(_ proposed: Double, item: AudioClip) -> Double {
        let proposed = max(0, proposed)
        guard kind.isSingleLane, !canPlaceItem(start: proposed, duration: item.duration, excluding: item.id) else { return proposed }
        let others = clips.filter { $0.id != item.id && (!kind.isTeleprompter || $0.isProjectionMedia == item.isProjectionMedia) }
        let candidates = [0.0] + others.flatMap { [$0.startTime - item.duration, $0.startTime + $0.duration] }
        return candidates.filter { canPlaceItem(start: $0, duration: item.duration, excluding: item.id) }
            .min { abs($0 - proposed) < abs($1 - proposed) } ?? item.startTime
    }
    public func constrainedItemEdges(start: Double, end: Double, item: AudioClip) -> (Double, Double) {
        guard kind.isSingleLane, !kind.isTeleprompter || item.isProjectionMedia else { return (start, end) }
        let others = clips.filter { $0.id != item.id && (!kind.isTeleprompter || $0.isProjectionMedia == item.isProjectionMedia) }
        let left = others.filter { $0.startTime + $0.duration <= item.startTime + 0.0000001 }.map { $0.startTime + $0.duration }.max() ?? 0
        let right = others.filter { $0.startTime >= item.startTime + item.duration - 0.0000001 }.map(\.startTime).min() ?? .infinity
        return (max(left, start), min(right, end))
    }
}

struct VideoItemSelection: Sendable {
    let track: Track
    let clip: AudioClip
}

extension Song {
    func regionImageItems(_ region: Part) -> [VideoItemSelection] {
        tracks.flatMap { track in
            track.clips.compactMap { clip in
                guard clip.isImage, clip.startTime < region.endTime,
                      clip.startTime + clip.duration > region.startTime,
                      itemBelongs(clip, to: region.id) else { return nil }
                return VideoItemSelection(track: track, clip: clip)
            }
        }
    }
}

public extension Song {
    /// Resolve imported material once; nil then means intentionally unattached.
    func regionOwner(at start: Double, end: Double? = nil) -> UUID? {
        // Match core placement precision for rounded imported region edges.
        parts.filter { start >= $0.startTime - 1e-6 && start < $0.endTime - 1e-6 && (end == nil || end! <= $0.endTime + 1e-6) }
            .min {
                if ($0.parentRegionID != nil) != ($1.parentRegionID != nil) { return $0.parentRegionID != nil }
                // Within a unified region the incoming song owns new onsets,
                // even while the shorter outgoing song still has a tail.
                if $0.parentRegionID != nil && $0.parentRegionID == $1.parentRegionID && $0.startTime != $1.startTime {
                    return $0.startTime > $1.startTime
                }
                if $0.endTime - $0.startTime != $1.endTime - $1.startTime { return $0.endTime - $0.startTime < $1.endTime - $1.startTime }
                return $0.id.uuidString < $1.id.uuidString
            }?.id
    }
    func regionOwns(_ root: UUID, owner: UUID?) -> Bool {
        guard let owner else { return false }
        return owner == root || parts.contains { $0.id == owner && $0.parentRegionID == root }
    }
    /// Match the engine's placement rule. Editing a marker in place preserves
    /// its attachment (including intentionally loose markers); moving or
    /// creating it assigns the region at the destination before any retiming.
    func markerWithRegionOwnership(_ marker: TimelineMarker) -> TimelineMarker {
        var result = marker
        if let previous = markers?.first(where: { $0.id == marker.id }), previous.position == marker.position {
            result.regionOwnerID = previous.regionOwnerID
        } else {
            result.regionOwnerID = regionOwner(at: marker.position)
        }
        return result
    }
    func itemBelongs(_ clip: AudioClip, to root: UUID) -> Bool {
        regionOwns(root, owner: regionOwnershipInitialized == true ? clip.regionOwnerID : regionOwner(at: clip.startTime))
    }
    func markerBelongs(_ marker: TimelineMarker, to root: UUID) -> Bool {
        marker.unifiedRegionID == root || regionOwns(root, owner: regionOwnershipInitialized == true ? marker.regionOwnerID : marker.sourceRegionID ?? regionOwner(at: marker.position))
    }
    /// Drag membership follows the largest portion of an item currently
    /// covered by a root region. Existing attachment only resolves equal spans.
    func regionMovementOwner(at start: Double, end: Double? = nil, preferred: UUID? = nil) -> UUID? {
        var selected: Part?
        var largest = 0.0
        for part in parts where part.parentRegionID == nil {
            let overlap = end.map { max(0, min($0, part.endTime) - max(start, part.startTime)) }
                ?? (start >= part.startTime - 1e-6 && start < part.endTime - 1e-6 ? 1 : 0)
            guard overlap > 0 else { continue }
            let same = selected != nil && abs(overlap - largest) <= 1e-9
            let preferredHere = regionOwns(part.id, owner: preferred)
            let preferredBefore = selected.map { regionOwns($0.id, owner: preferred) } ?? false
            let tie = selected.map { previous in
                preferredHere != preferredBefore ? preferredHere :
                    part.endTime - part.startTime != previous.endTime - previous.startTime
                    ? part.endTime - part.startTime < previous.endTime - previous.startTime
                    : part.id.uuidString < previous.id.uuidString
            } ?? false
            if selected == nil || overlap > largest + 1e-9 || same && tie { selected = part; largest = overlap }
        }
        return selected?.id
    }
    /// A unified song is delimited by its flag and the next flag, even when
    /// an outgoing clip extends across that boundary. Assign a media item to
    /// the child containing the largest portion of its duration.
    func dominantUnifiedOwner(at start: Double, end: Double, group: UUID, preferred: UUID? = nil) -> UUID? {
        guard end > start, let root = parts.first(where: { $0.id == group && $0.parentRegionID == nil }) else { return nil }
        let children = parts.filter { $0.parentRegionID == group }.sorted {
            playbackRegionStart($0) == playbackRegionStart($1)
                ? $0.id.uuidString < $1.id.uuidString : playbackRegionStart($0) < playbackRegionStart($1)
        }
        var winner: UUID?, longest = 0.0
        for index in children.indices {
            let left = max(root.startTime, playbackRegionStart(children[index]))
            let right = min(root.endTime, index + 1 < children.count ? playbackRegionStart(children[index + 1]) : root.endTime)
            let overlap = max(0, min(end, right) - max(start, left))
            if overlap > longest + 1e-9 || abs(overlap - longest) <= 1e-9 && overlap > 0 && children[index].id == preferred {
                winner = children[index].id; longest = overlap
            }
        }
        return winner
    }
    func regionOwnerForMedia(at start: Double, end: Double, preferred: UUID? = nil) -> UUID? {
        guard end > start, let root = regionMovementOwner(at: start, end: end, preferred: preferred),
              let region = parts.first(where: { $0.id == root }),
              max(0, min(end, region.endTime) - max(start, region.startTime)) > (end - start) / 2 else { return nil }
        return dominantUnifiedOwner(at: start, end: end, group: root, preferred: preferred) ?? root
    }
    func markerMoves(_ marker: TimelineMarker, with root: UUID) -> Bool {
        marker.unifiedRegionID == root || regionMovementOwner(at: marker.position, preferred: marker.regionOwnerID ?? marker.sourceRegionID) == root
    }
}

public extension Song {
    /// Visual counterpart of Engine::moveRegion. All positions are tested
    /// against the original region before applying the same displacement once.
    func previewMovingRegion(_ id: UUID, to start: Double) -> Song {
        guard start.isFinite, start >= 0,
              let region = parts.first(where: { $0.id == id && $0.parentRegionID == nil }) else { return self }
        let delta = start - region.startTime
        var result = self
        for track in result.tracks.indices {
            if var automation = result.tracks[track].automation {
                for envelope in automation.envelopes.indices {
                    var points = automation.envelopes[envelope].points
                    for point in points.indices where regionMovementOwner(at: points[point].time) == id {
                        points[point].time = max(0, points[point].time + delta)
                    }
                    points.sort { $0.time < $1.time }
                    if points.count > 1 {
                        for point in 1..<points.count where points[point].time <= points[point - 1].time {
                            points[point].time = points[point - 1].time.nextUp
                        }
                    }
                    automation.envelopes[envelope].points = points
                }
                result.tracks[track].automation = automation
            }
            if var changes = result.tracks[track].programChanges {
                for marker in changes.indices where regionMovementOwner(at: changes[marker].position) == id {
                    changes[marker].position = max(0, changes[marker].position + delta)
                }
                result.tracks[track].programChanges = changes.sorted { $0.position < $1.position }
            }
            for index in result.tracks[track].clips.indices {
                let clip = result.tracks[track].clips[index]
                if result.tracks[track].kind == .timecode && result.tracks[track].importedTimecodeItems != true {
                    // Native Timecode may extend past its owning region's edges.
                    guard clip.id == Project.timecodeItemID(id) else { continue }
                    let newStart = max(0, start + (clip.timecodeStartOffset ?? 0))
                    let newEnd = max(newStart + 0.01, region.endTime + delta + (clip.timecodeEndOffset ?? 0))
                    result.tracks[track].clips[index].startTime = newStart
                    result.tracks[track].clips[index].duration = newEnd - newStart
                    result.duration = max(result.duration, newEnd)
                } else if regionMovementOwner(at: clip.startTime, end: clip.startTime + clip.duration, preferred: clip.regionOwnerID) == id {
                    result.tracks[track].clips[index].startTime = max(0, clip.startTime + delta)
                    result.duration = max(result.duration, result.tracks[track].clips[index].startTime + clip.duration)
                }
            }
        }
        for index in result.parts.indices where result.parts[index].id == id || result.parts[index].parentRegionID == id {
            result.parts[index].startTime += delta
            result.parts[index].endTime += delta
            result.duration = max(result.duration, result.parts[index].endTime)
        }
        if var markers = result.markers {
            for index in markers.indices {
                let marker = markers[index]
                if markerMoves(marker, with: id) {
                    markers[index].position = max(0, marker.position + delta)
                    result.duration = max(result.duration, markers[index].position)
                }
            }
            result.markers = markers
        }
        return RegionLanes(parts: result.parts).count <= 2 ? result : self
    }
}

/// Forbidden region-start intervals caused by moving marker points passing
/// stationary points. Prepared once per drag, with a zoom-aware visual margin.
public struct RegionMarkerRepulsion {
    private var intervals: [ClosedRange<Double>] = []
    private let originalStart: Double
    private var minimumStart = 0.0
    public init(song: Song, region: Part, minimumGap: Double = 0.01) {
        originalStart = region.startTime
        let gap = minimumGap.isFinite ? max(0.01, minimumGap) : 0.01
        var offsets: [Double] = [], stationary: [Double] = []
        for marker in song.markers ?? [] {
            if song.markerMoves(marker, with: region.id) { offsets.append(marker.position - region.startTime) }
            else { stationary.append(marker.position) }
        }
        minimumStart = max(0, -(offsets.min() ?? 0))
        var ranges: [ClosedRange<Double>] = []
        for offset in offsets {
            for point in stationary {
                let center = point - offset
                if center + gap > minimumStart { ranges.append((center - gap)...(center + gap)) }
            }
        }
        ranges.sort { $0.lowerBound < $1.lowerBound }
        for range in ranges {
            if let last = intervals.last, range.lowerBound < last.upperBound {
                intervals[intervals.count - 1] = last.lowerBound...max(last.upperBound, range.upperBound)
            } else { intervals.append(range) }
        }
    }
    public func resolve(_ proposed: Double) -> Double {
        guard proposed.isFinite else { return originalStart }
        let start = max(minimumStart, proposed)
        // Binary search avoids rebuilding/scanning marker pairs on each frame.
        var low = 0, high = intervals.count
        while low < high {
            let mid = (low + high) / 2
            if intervals[mid].upperBound <= start + 1e-9 { low = mid + 1 } else { high = mid }
        }
        guard low < intervals.count else { return start }
        let range = intervals[low]
        guard start > range.lowerBound + 1e-9 && start < range.upperBound - 1e-9 else { return start }
        if range.lowerBound < minimumStart { return range.upperBound }
        let left = start - range.lowerBound, right = range.upperBound - start
        if abs(left - right) <= 1e-9 { return proposed >= originalStart ? range.upperBound : range.lowerBound }
        return left < right ? range.lowerBound : range.upperBound
    }
}

public extension Song {
    /// Timeline order is the projection priority. Teleprompters opt into their
    /// own source track; the main video window excludes both teleprompters.
    func firstProjectionItem(at position: Double, trackKind: TrackKind? = nil) -> AudioClip? {
        guard position.isFinite else { return nil }
        for track in tracks where !track.mute && (trackKind.map { track.kind == $0 } ?? !track.kind.isTeleprompter) {
            var first: AudioClip?
            for clip in track.clips where position >= clip.startTime && position < clip.startTime + clip.duration &&
                clip.muted != true && clip.isProjectionMedia && (first == nil || clip.startTime < first!.startTime) {
                first = clip
            }
            if let first { return first.visualClip(at: position) }
        }
        return nil
    }
}

/// Immutable scheduling index rebuilt with the clip revision. Playback asks
/// only for items intersecting its lookahead, rather than scanning every song.
public struct AudioClipPlaybackIndex {
    private struct Entry {
        let source: Int
        let start: Double
        let end: Double
    }
    private struct Node {
        let entry: Entry
        let minimumStart: Double
        let maximumEnd: Double
        let left: Int?
        let right: Int?
    }
    private var nodes: [Node] = []
    private var root: Int?
    public init(clips: [AudioClip]) {
        var entries: [Entry] = []
        entries.reserveCapacity(clips.count)
        for (index, clip) in clips.enumerated() {
            entries.append(Entry(source: index, start: clip.startTime, end: clip.startTime + clip.duration))
        }
        entries.sort { first, second in
            first.start == second.start ? first.source < second.source : first.start < second.start
        }
        nodes.reserveCapacity(entries.count)
        root = build(entries, 0, entries.count)
    }
    private mutating func build(_ entries: [Entry], _ first: Int, _ last: Int) -> Int? {
        guard first < last else { return nil }
        let middle = (first + last) / 2
        let left = build(entries, first, middle), right = build(entries, middle + 1, last)
        let end = max(entries[middle].end, left.map { nodes[$0].maximumEnd } ?? -.infinity, right.map { nodes[$0].maximumEnd } ?? -.infinity)
        let index = nodes.count
        nodes.append(Node(entry: entries[middle], minimumStart: entries[first].start, maximumEnd: end, left: left, right: right))
        return index
    }
    public func candidates(at position: Double, lookahead: Double = 2) -> [Int] {
        guard position.isFinite, lookahead.isFinite else { return [] }
        var result: [Int] = []
        collect(root, from: position, through: position + max(0, lookahead), into: &result)
        // Preserve the existing per-track scheduling order and common onset.
        result.sort()
        return result
    }
    private func collect(_ index: Int?, from position: Double, through end: Double, into result: inout [Int]) {
        guard let index else { return }
        let node = nodes[index]
        guard node.maximumEnd > position, node.minimumStart <= end else { return }
        collect(node.left, from: position, through: end, into: &result)
        if node.entry.start <= end && node.entry.end > position { result.append(node.entry.source) }
        collect(node.right, from: position, through: end, into: &result)
    }
}

/// Local colour overrides travel with an item's text; legacy plain text remains unchanged.
public enum ItemTextColors {
    public struct Run: Codable, Equatable, Sendable {
        public var text: String
        public var color: UInt32?
        public init(text: String, color: UInt32? = nil) { self.text = text; self.color = color }
    }
    public static let columnsPrefix = "\u{001e}CatLiveColumns/1\n"
    public static func columns(_ value: String) -> [String] {
        guard value.hasPrefix(columnsPrefix),
              let data = String(value.dropFirst(columnsPrefix.count)).data(using: .utf8),
              let result = try? JSONDecoder().decode([String].self, from: data), result.count == 2,
              result.allSatisfy({ !$0.hasPrefix(columnsPrefix) }) else { return [value] }
        return result
    }
    public static func encodeColumns(_ values: [String]) -> String {
        guard values.count == 2, let data = try? JSONEncoder().encode(values),
              let json = String(data: data, encoding: .utf8) else { return values.first ?? "" }
        return columnsPrefix + json
    }
    public static let prefix = "\u{001e}CatLiveText/1\n"
    public static let palette: [UInt32] = [0xffffff, 0xff4040, 0xff9638, 0xffe740, 0x54ef86, 0x40dfff, 0x5894ff, 0xd477ff]
    public static func runs(_ value: String) -> [Run] {
        let parts = columns(value)
        if parts.count == 2 { return runs(parts[0]) + [Run(text: "\n")] + runs(parts[1]) }
        guard value.hasPrefix(prefix), let data = String(value.dropFirst(prefix.count)).data(using: .utf8),
              let runs = try? JSONDecoder().decode([Run].self, from: data),
              runs.allSatisfy({ $0.color.map { $0 <= 0xffffff } ?? true }) else { return [Run(text: value)] }
        return runs
    }
    public static func plain(_ value: String) -> String { runs(value).map(\.text).joined() }
    public static func encode(_ values: [Run]) -> String {
        var merged: [Run] = []
        for run in values where !run.text.isEmpty {
            if merged.last?.color == run.color, !merged.isEmpty { merged[merged.count-1].text += run.text }
            else { merged.append(run) }
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        guard merged.contains(where: { $0.color != nil }), let data = try? encoder.encode(merged),
              let json = String(data: data, encoding: .utf8) else { return merged.map(\.text).joined() }
        return prefix + json
    }
}

/// Chord markup is resolved for projection while the editor keeps the source text.
public enum TeleprompterChordNotation {
    private static let previewCache: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 128
        cache.totalCostLimit = 512 * 1024
        return cache
    }()
    private static let naturalPitches = [9, 11, 0, 2, 4, 5, 7] // A through G
    private static let sharpNames = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
    private static let flatNames = ["C", "Db", "D", "Eb", "E", "F", "Gb", "G", "Ab", "A", "Bb", "B"]

    private struct Note {
        let range: NSRange
        let pitch: Int
        let accidental: Int
        let unicode: Bool
    }

    private static func notes(_ text: NSString, from start: Int, to end: Int) -> [Note] {
        func isSpace(_ scalar: UInt16) -> Bool { scalar == 32 || (9...13).contains(scalar) }
        var result: [Note] = []
        var cursor = start
        while cursor < end {
            let root = text.character(at: cursor)
            if isSpace(root) { cursor += 1; continue }
            guard (65...71).contains(root) else { return [] }
            let first = cursor
            cursor += 1
            var accidental = 0
            var unicode = false
            if cursor < end {
                switch text.character(at: cursor) {
                case 35: accidental = 1
                case 98: accidental = -1
                case 0x266f: accidental = 1; unicode = true
                case 0x266d: accidental = -1; unicode = true
                default: break
                }
                if accidental != 0 { cursor += 1 }
            }
            guard cursor == end || isSpace(text.character(at: cursor)) else { return [] }
            result.append(Note(range: NSRange(location: first, length: cursor - first),
                               pitch: naturalPitches[Int(root) - 65] + accidental,
                               accidental: accidental, unicode: unicode))
        }
        return result
    }

    static func gridPreview(_ source: String, semitones: Int = 0) -> String {
        guard source.contains("{") else { return source }
        let key = "\(semitones):\(source)" as NSString
        if let cached = previewCache.object(forKey: key) { return cached as String }
        let result = render(source, semitones: semitones)
        previewCache.setObject(result as NSString, forKey: key, cost: source.utf8.count + result.utf8.count)
        return result
    }

    static func gridPreview(_ source: String, at start: Double, in song: Song?) -> String {
        guard source.contains("{") else { return source }
        return gridPreview(source, semitones: song?.pitchRegion(at: start)?.semitones ?? 0)
    }

    public static func render(_ source: String, semitones: Int, unicodeFlats: Bool = false) -> String {
        guard source.contains("{") else { return source }
        let columns = ItemTextColors.columns(source)
        if columns.count == 2 {
            return ItemTextColors.encodeColumns(columns.map {
                render($0, semitones: semitones, unicodeFlats: unicodeFlats)
            })
        }
        let runs = ItemTextColors.runs(source)
        let plain = runs.map(\.text).joined() as NSString
        let shift = semitones % 12
        var edits: [(NSRange, String)] = []
        var start = 0
        var depth = 0
        var nested = false
        for index in 0..<plain.length {
            switch plain.character(at: index) {
            case 123: // {
                if depth == 0 { start = index; nested = false }
                else { nested = true }
                depth += 1
            case 125 where depth > 0: // }
                depth -= 1
                guard depth == 0, !nested else { continue }
                let group = notes(plain, from: start + 1, to: index)
                guard !group.isEmpty else { continue }
                let sharps = group.contains { $0.accidental > 0 }
                let flats = group.contains { $0.accidental < 0 }
                edits.append((NSRange(location: start, length: 1), ""))
                for note in group {
                    let original = plain.substring(with: note.range)
                    let useFlats = note.accidental != 0 ? note.accidental < 0 : (sharps == flats ? shift < 0 : flats)
                    let pitch = (note.pitch + shift + 24) % 12
                    var name = shift == 0 ? original : (useFlats ? flatNames : sharpNames)[pitch]
                    if note.unicode { name = name.replacingOccurrences(of: "#", with: "♯") }
                    if note.unicode || unicodeFlats { name = name.replacingOccurrences(of: "b", with: "♭") }
                    edits.append((note.range, name))
                }
                edits.append((NSRange(location: index, length: 1), ""))
            default: break
            }
        }
        guard !edits.isEmpty else { return source }
        let result = NSMutableAttributedString(string: "")
        let colorKey = NSAttributedString.Key("CatLiveChordSourceColor")
        for run in runs {
            result.append(NSAttributedString(string: run.text, attributes: run.color.map { [colorKey: NSNumber(value: $0)] }))
        }
        for (range, name) in edits.reversed() {
            if name.isEmpty {
                result.deleteCharacters(in: range)
            } else if name != plain.substring(with: range) {
                let replacement = NSMutableAttributedString(string: name,
                    attributes: result.attributes(at: range.location, effectiveRange: nil))
                // Keep a separate accidental colour when that part survives.
                // An accidental added by transposition inherits the note's colour.
                if range.length > 1, replacement.length > 1 {
                    replacement.setAttributes(result.attributes(at: range.location + 1, effectiveRange: nil),
                                              range: NSRange(location: 1, length: replacement.length - 1))
                }
                result.replaceCharacters(in: range, with: replacement)
            }
        }
        let rendered = result.string as NSString
        var formatted: [ItemTextColors.Run] = []
        result.enumerateAttribute(colorKey, in: NSRange(location: 0, length: result.length)) { value, range, _ in
            formatted.append(.init(text: rendered.substring(with: range), color: (value as? NSNumber)?.uint32Value))
        }
        return ItemTextColors.encode(formatted)
    }

    public static func semitones(in song: Song, transport: TransportState, at position: Double) -> Int {
        if transport.playing, let id = transport.ignoreNextRegionId, let region = song.parts.first(where: { $0.id == id }) {
            return region.semitones
        }
        return song.pitchRegion(at: position, fallback: transport.playing ? transport.regionId : nil)?.semitones ?? 0
    }

    struct Caption {
        private var source = ""
        private var shift = 0
        private var unicodeFlats = false
        private var rendered = ""

        mutating func update(_ text: String?, semitones: Int, uppercase: Bool) -> String {
            let text = text ?? ""
            if source != text || shift != semitones || unicodeFlats != uppercase {
                source = text; shift = semitones; unicodeFlats = uppercase
                rendered = TeleprompterChordNotation.render(text, semitones: semitones, unicodeFlats: uppercase)
            }
            return rendered
        }
    }
}

/// Presentation only: never changes the project timeline or a saved playlist.
public enum SetlistDisplayOrder {
    public static func sorted<T>(_ values: [T], mode: Int, name: (T) -> String, start: (T) -> Double) -> [T] {
        values.enumerated().sorted { a, b in
            if mode != 0 {
                let result = name(a.element).compare(name(b.element), options: [.numeric, .caseInsensitive, .diacriticInsensitive], locale: .current)
                if result != .orderedSame { return mode == 1 ? result == .orderedAscending : result == .orderedDescending }
            }
            if start(a.element) != start(b.element) { return start(a.element) < start(b.element) }
            return a.offset < b.offset
        }.map(\.element)
    }
    public static func entries(_ entries: [SetlistEntry], mode: Int) -> [SetlistEntry] {
        var groups: [(part: Part, blocks: [SetlistEntry])] = []
        var pending: [SetlistEntry] = []
        for entry in entries {
            switch entry {
            case .block: pending.append(entry)
            case .region(let part, _): groups.append((part, pending)); pending = []
            }
        }
        return sorted(groups, mode: mode, name: { $0.part.name }, start: { $0.part.startTime }).enumerated().flatMap {
            $0.element.blocks + [.region($0.element.part, number: $0.offset + 1)]
        } + pending
    }
}

/// Certificates contain only successfully validated metadata. Callers cannot
/// seed or mutate them, and project-wide relationships are never cached.
public final class ProjectValidationCache {
    private struct SongMetadata {
        let duration: Double
        let tracks: [UUID: Track]
    }
    private var project: UUID?
    private var songs: [UUID: SongMetadata] = [:]
    public init() {}
    public func validate(_ value: Project) throws {
        try value.validate(reusing: self)
        var next: [UUID: SongMetadata] = [:]
        for song in value.songs {
            var tracks: [UUID: Track] = [:]
            for source in song.tracks {
                var track = source
                for index in track.clips.indices where !track.clips[index].waveform.isEmpty || track.clips[index].waveformChannels != nil {
                    track.clips[index].waveform = []
                    track.clips[index].waveformChannels = nil
                }
                tracks[track.id] = track
            }
            next[song.id] = SongMetadata(duration: song.duration, tracks: tracks)
        }
        project = value.id; songs = next
    }
    fileprivate func canReuse(_ track: Track, song: Song, project id: UUID) -> Bool {
        guard project == id, let previous = songs[song.id], previous.duration == song.duration,
              track.clips.allSatisfy({ $0.waveform.isEmpty && $0.waveformChannels == nil }) else { return false }
        return previous.tracks[track.id] == track
    }
}


/// Count scheduled file voices, including muted items and both playback heads.
public enum PlaybackCapacity {
    public static let limit = 250
    public static let notice = "250+ — Not available"
    public static let openingNotice = "Some passages exceed 250 simultaneous audio voices. Parts, quantized seeks, Repeat and certain live tempo changes are limited in those passages."
    private static func isFile(_ clip: AudioClip, track: Track) -> Bool {
        guard let file = clip.audioFile ?? track.audioFile, !file.path.isEmpty, !clip.isImage else { return false }
        return clip.midi == nil || clip.frozenMIDI == true
    }
    public static func heads(_ snapshot: ShowSnapshot) -> [Int] {
        guard let song = snapshot.project.songs.first(where: { $0.id == snapshot.transport.songId }) else { return [0, 0] }
        let transport = snapshot.transport
        let starts = PlaybackItemStartIndex(song: song)
        let exclusive = Set(snapshot.project.regionSetlist?.subplayExclusiveTrackIDs ?? [])
        var count = [0, 0]
        for head in 0...1 where head == 0 ? transport.playing : transport.subPlay.playing {
            let position = head == 0 ? transport.position : transport.subPlay.position
            let scope = song.playbackScope(transport, head: head)
            for track in song.tracks { for clip in track.clips {
                if isFile(clip, track: track), clip.startTime <= position, position < clip.startTime + clip.duration,
                   scope.allows(starts.start(for: clip)),
                   song.allowsExclusiveSubplay(transport, head: head, track: track.id, owner: clip.regionOwnerID, selectedTracks: exclusive) { count[head] += 1 }
            } }
        }
        return count
    }
    public static func active(_ snapshot: ShowSnapshot) -> Int { heads(snapshot).reduce(0, +) }
    public static func exceeded(_ snapshot: ShowSnapshot) -> Bool { heads(snapshot).contains { $0 > limit } }
    public static func peak(_ project: Project) -> Int {
        var maximum = 0
        for song in project.songs {
            var edges: [(Double, Int)] = []
            for track in song.tracks { for clip in track.clips where isFile(clip, track: track) && clip.duration > 0 && clip.startTime.isFinite && clip.duration.isFinite {
                edges.append((clip.startTime, 1)); edges.append((clip.startTime + clip.duration, -1))
            } }
            edges.sort { $0.0 == $1.0 ? $0.1 < $1.1 : $0.0 < $1.0 }
            var count = 0
            for edge in edges { count += edge.1; maximum = max(maximum, count) }
        }
        return maximum
    }
}

/// Region-relative, portable lyrics. Encoded item text includes colors and columns.
public struct JLLyricsDocument: Codable, Sendable {
    public struct Item: Codable, Sendable {
        public let offset: Double
        public let duration: Double
        public let name: String
        public let text: String
    }
    public let version: Int
    public let teleprompter: Int
    public let items: [Item]

    public init(teleprompter: Int, clips: [AudioClip], origin: Double) {
        version = 1
        self.teleprompter = teleprompter
        items = clips.compactMap { clip in
            clip.text.map { Item(offset: clip.startTime - origin, duration: clip.duration, name: clip.name, text: $0) }
        }
    }
    public var kind: TrackKind { teleprompter == 2 ? .teleprompt2 : .teleprompt }
    public func clips(at origin: Double, region: UUID? = nil) throws -> [AudioClip] {
        guard version == 1, (1...2).contains(teleprompter), !items.isEmpty, origin.isFinite,
              items.allSatisfy({ $0.offset.isFinite && (origin + $0.offset).isFinite &&
                  origin + $0.offset >= 0 && $0.duration.isFinite && $0.duration >= 0.01 }) else {
            throw ProjectError.invalid("Invalid .jllyrics file.")
        }
        return items.map { value in
            var clip = AudioClip(id: UUID(), name: value.name, startTime: origin + value.offset,
                                 duration: value.duration, text: value.text)
            clip.regionOwnerID = region
            return clip
        }
    }
}


extension Song {
    /// Merge a portable lyrics document onto its channel without changing existing items.
    mutating func insertLyrics(_ document: JLLyricsDocument, at start: Double, region: UUID? = nil) throws {
        let clips = try document.clips(at: start, region: region)
        let kind = document.kind
        if let row = tracks.firstIndex(where: { $0.kind == kind }) {
            tracks[row].clips += clips
        } else {
            var track = Track(id: UUID(), name: kind.title, role: TrackRole(rawValue: kind.rawValue), color: kind.defaultColor)
            track.clips = clips
            tracks.insert(track, at: tracks.firstIndex(where: { $0.kind == .standard }) ?? tracks.endIndex)
        }
        duration = max(duration, clips.map { $0.startTime + $0.duration }.max() ?? 0)
    }
}

/// Display names are allocated on insertion. Loading a document never rewrites the grid.
struct GridItemNames {
    private var used: Set<String> = []
    private var nextSuffix: [String: Int] = [:]

    init(_ tracks: [Track]) {
        for track in tracks { for item in track.clips { used.insert(item.name) } }
    }

    mutating func allocate(_ name: String) -> String {
        guard !used.insert(name).inserted else { return name }
        var stem = name[...]
        var ext = ""
        if let dot = stem.lastIndex(of: "."), dot != stem.startIndex {
            let tail = stem[stem.index(after: dot)...].utf8
            if (1...5).contains(tail.count), tail.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) }) {
                ext = String(stem[dot...]); stem = stem[..<dot]
            }
        }
        if let space = stem.lastIndex(of: " "), space != stem.startIndex {
            let digits = stem[stem.index(after: space)...].utf8
            if digits.count >= 3, digits.allSatisfy({ (48...57).contains($0) }) { stem = stem[..<space] }
        }
        let key = String(stem) + ext
        var number = nextSuffix[key] ?? 0
        var candidate: String
        repeat {
            number += 1
            let digits = String(number)
            candidate = String(stem) + " " + String(repeating: "0", count: max(0, 3 - digits.count)) + digits + ext
        } while !used.insert(candidate).inserted
        nextSuffix[key] = number
        return candidate
    }
}
