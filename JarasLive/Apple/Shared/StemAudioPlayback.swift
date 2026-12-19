import AVFoundation
import Accelerate
import SwiftUI
import Combine

#if os(macOS)
// A scheduling batch has a stable graph. Walk each downstream path once instead
// of repeating the output device's synchronous CoreAudio query for every voice.
// Discard this snapshot whenever the graph or its processing settings change.
@MainActor final class AudioGraphLatencySnapshot {
    private let engine: AVAudioEngine
    private var presentationLatencies: [ObjectIdentifier: Double] = [:]
    private var processingLatencies: [ObjectIdentifier: Double] = [:]
    private var visiting: Set<ObjectIdentifier> = []
    private var useNativeFallback = false

    init(engine: AVAudioEngine) { self.engine = engine }

    func presentationLatency(for node: AVAudioNode) -> Double {
        guard node.engine === engine, !useNativeFallback else { return node.outputPresentationLatency }
        if let latency = downstreamLatency(node) { return latency }
        // An incomplete/changing graph or an unexpected cycle must retain the
        // engine's own interpretation rather than underestimating the deadline.
        useNativeFallback = true
        presentationLatencies.removeAll()
        processingLatencies.removeAll()
        return node.outputPresentationLatency
    }

    private func downstreamLatency(_ node: AVAudioNode) -> Double? {
        let key = ObjectIdentifier(node)
        if let latency = presentationLatencies[key] { return latency }
        guard node.engine === engine, visiting.insert(key).inserted else { return nil }
        defer { visiting.remove(key) }
        if node === engine.outputNode {
            let latency = node.outputPresentationLatency
            guard latency.isFinite, latency >= 0 else { return nil }
            presentationLatencies[key] = latency
            return latency
        }
        var latency = 0.0
        for bus in 0..<node.numberOfOutputs {
            for connection in engine.outputConnectionPoints(for: node, outputBus: bus) {
                guard let target = connection.node, target.engine === engine else { return nil }
                let targetKey = ObjectIdentifier(target)
                let processing = processingLatencies[targetKey] ?? target.latency
                guard processing.isFinite, processing >= 0,
                      let downstream = downstreamLatency(target) else { return nil }
                processingLatencies[targetKey] = processing
                let path = processing + downstream
                guard path.isFinite else { return nil }
                latency = max(latency, path)
            }
        }
        // A terminating node has no downstream processing. Include silent
        // branches too: AVAudioNode reports the maximum connected path.
        presentationLatencies[key] = latency
        return latency
    }
}
#endif

/// Audible timeline segments are selected by their output deadline, not by
/// the earlier transport tick that promotes a prepared head. This clock owns
/// presentation only; scheduling continues to use the original host anchors.
struct AudioPresentationClock {
    struct Anchor {
        let position: Double
        let hostTime: Double
    }
    private var anchors: [Anchor]

    init(position: Double, hostTime: Double) {
        anchors = [Anchor(position: position, hostTime: hostTime)]
    }

    mutating func transition(position: Double, hostTime: Double, sampledAt: Double) {
        // A replaced deadline invalidates later pending display segments.
        anchors.removeAll { $0.hostTime >= hostTime }
        anchors.append(Anchor(position: position, hostTime: hostTime))
        // The UI asks for the current transport sample epoch. Retain its
        // active segment and every future handoff, even across short loops.
        if let current = anchors.lastIndex(where: { $0.hostTime <= sampledAt }), current > 0 {
            anchors.removeFirst(current)
        }
    }

    func position(at hostTime: Double, pendingJump: Anchor? = nil) -> Double {
        if let pendingJump, hostTime >= pendingJump.hostTime {
            return max(0, pendingJump.position + (hostTime - pendingJump.hostTime))
        }
        let anchor = anchors.last(where: { $0.hostTime <= hostTime }) ?? anchors[0]
        // First Play/seek can be waiting for its output deadline. Hold the
        // requested position instead of drawing source time before it starts.
        return max(0, anchor.position + max(0, hostTime - anchor.hostTime))
    }
}

private struct MetronomeSoundBuffers: Sendable {
    let accent: Data
    let regular: Data
}

private struct MetronomePreparationKey: Equatable {
    let song: UUID
    let revision: UInt64
    let bpm: Double
    let beats: Int
    let unit: Int
    let duration: Double
    let markers: [TimelineMarker]?
}
// The worker exclusively constructs this immutable payload. Only publication
// crosses back to the control thread; no live graph is accessed by the worker.
private struct PreparedMetronome: @unchecked Sendable {
    let sounds: MetronomeSoundBuffers
    let sections: [TimelineTempoSection]
    let program: JarasPreparedMetronomeProgram
}

private struct MetronomeSoundRequest: Sendable {
    let preset: String
    let pathA: String
    let pathB: String
    let sampleRate: Double

    func make() throws -> MetronomeSoundBuffers {
        let preset = self.preset, sampleRate = self.sampleRate
        let pathA = self.pathA, pathB = self.pathB
        func pcm(_ values: [Float]) -> Data { values.withUnsafeBytes { Data($0) } }
        func custom(_ path: String) throws -> Data {
            guard !path.isEmpty else { return Data() }
            let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
            guard file.length > 0, file.length < AVAudioFramePosition(UInt32.max),
                  let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
                  let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
                  let converter = AVAudioConverter(from: file.processingFormat, to: format),
                  let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(ceil(Double(file.length) * sampleRate / file.processingFormat.sampleRate)) + 256) else { throw ProjectError.invalid("Unable to load click audio") }
            try file.read(into: input)
            converter.downmix = true
            var supplied = false; var failure: NSError?
            let result = converter.convert(to: output, error: &failure) { _, status in
                if supplied { status.pointee = .endOfStream; return nil }
                supplied = true; status.pointee = .haveData; return input
            }
            if let failure { throw failure }
            guard result != .error, let samples = output.floatChannelData?[0] else { throw ProjectError.invalid("Unable to load click audio") }
            return Data(bytes: samples, count: Int(output.frameLength) * MemoryLayout<Float>.size)
        }
        if preset == "User" { return try MetronomeSoundBuffers(accent: custom(pathA), regular: custom(pathB)) }
        func tone(_ accent: Bool) -> Data {
            let length = Int(sampleRate * 0.035)
            let hz = preset == "Wood" ? (accent ? 1000.0 : 700.0) : preset == "Clave" ? (accent ? 2200.0 : 1700.0) : (accent ? 1600.0 : 1000.0)
            let samples: [Float] = (0..<length).map { index in
                let t = Double(index) / sampleRate
                let envelope = min(1, t / 0.0008) * pow(max(0, 1 - t / 0.035), 4)
                let fundamental = sin(2 * Double.pi * hz * t)
                let harmonic = preset == "Digital" ? 0 : sin(2 * Double.pi * hz * 1.67 * t) * (preset == "Wood" ? 0.6 : 0.3)
                return Float((fundamental + harmonic) * envelope)
            }
            let peak = samples.reduce(Float(0)) { max($0, abs($1)) }
            return pcm(peak > 0 ? samples.map { $0 / peak } : samples)
        }
        return MetronomeSoundBuffers(accent: tone(true), regular: tone(false))
    }
}

// Keep frequent transport preferences away from the workspace's @AppStorage
// domain. Even unrelated standard-defaults writes invalidate every mixer row.
private enum MetronomePreferences {
    private struct Write: @unchecked Sendable {
        // Values originate only from the immutable Bool/Int/Double/String/Data
        // settings below. UserDefaults owns its own cross-thread synchronization.
        let store: UserDefaults
        let key: String
        let value: Any
    }
    static let persistenceQueue = DispatchQueue(label: "CatLive.metronomePreferences", qos: .utility)
    static let storage: UserDefaults = {
        let store = UserDefaults(suiteName: "com.hookdeveloper.catlive.metronome")!
        for suffix in ["enabled", "preset", "mode", "gainA", "gainB", "output", "pathA", "pathB"] {
            let key = "jaras.metronome." + suffix
            if store.object(forKey: key) == nil, let old = UserDefaults.standard.object(forKey: key) { store.set(old, forKey: key) }
        }
        return store
    }()
    static func save(_ value: Any, forKey key: String) {
        let write = Write(store: storage, key: key, value: value)
        persistenceQueue.async { write.store.set(write.value, forKey: write.key) }
    }
}

@MainActor final class MetronomeSettings: ObservableObject {
    static let shared = MetronomeSettings()
    @Published var enabled = MetronomePreferences.storage.bool(forKey: "jaras.metronome.enabled") { didSet { if enabled != oldValue { persist("enabled", enabled) } } }
    @Published var preset = MetronomePreferences.storage.string(forKey: "jaras.metronome.preset") ?? "Digital" { didSet { soundRevision &+= 1; persist("preset", preset) } }
    @Published var mode = MetronomePreferences.storage.integer(forKey: "jaras.metronome.mode") { didSet { soundRevision &+= 1; persist("mode", mode) } }
    @Published var gainA = (MetronomePreferences.storage.object(forKey: "jaras.metronome.gainA") as? NSNumber)?.doubleValue ?? -1.0 { didSet { persist("gainA", gainA) } }
    @Published var gainB = (MetronomePreferences.storage.object(forKey: "jaras.metronome.gainB") as? NSNumber)?.doubleValue ?? -1.0 { didSet { persist("gainB", gainB) } }
    @Published var output: OutputPatch = {
        guard let data = MetronomePreferences.storage.data(forKey: "jaras.metronome.output"),
              let patch = try? JSONDecoder().decode(OutputPatch.self, from: data),
              (try? patch.validate(allowMaster: false)) != nil else { return .stereo }
        return patch
    }() { didSet {
        if output != oldValue, let data = try? JSONEncoder().encode(output) { persist("output", data) }
    } }
    @Published private(set) var pathA = MetronomePreferences.storage.string(forKey: "jaras.metronome.pathA") ?? ""
    @Published private(set) var pathB = MetronomePreferences.storage.string(forKey: "jaras.metronome.pathB") ?? ""
    @Published var error = ""
    private(set) var soundRevision: UInt64 = 0
    var changed: (() -> Void)?
    var enabledChanged: ((Bool) -> Void)?
    private func persist(_ key: String, _ value: Any) {
        if key == "enabled" { enabledChanged?(enabled) }
        else { changed?() }
        MetronomePreferences.save(value, forKey: "jaras.metronome." + key)
    }
    func importSound(_ url: URL, a: Bool) {
        Task { [weak self] in
            do {
                let destination = try await AudioFileRead.prepare { cancelled in
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    _ = try AVAudioFile(forReading: url)
                    if cancelled() { throw CancellationError() }
                    let directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true).appendingPathComponent("Jaras Live/Metronome")
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    let destination = directory.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
                    try FileManager.default.copyItem(at: url, to: destination)
                    return destination
                }
                guard let self else { return }
                if a { self.pathA = destination.path } else { self.pathB = destination.path }
                self.soundRevision &+= 1; self.error = ""
                self.persist(a ? "pathA" : "pathB", destination.path)
            } catch { self?.error = error.localizedDescription }
        }
    }
    fileprivate func soundRequest(sampleRate: Double) -> MetronomeSoundRequest {
        MetronomeSoundRequest(preset: preset, pathA: pathA, pathB: pathB, sampleRate: sampleRate)
    }
}

@MainActor final class TrackMIDIActivity: ObservableObject {
    @Published private(set) var level = 0.0
    private var release: Task<Void, Never>?
    func pulse(_ velocity: UInt8) {
        release?.cancel(); level = max(0.2, Double(velocity) / 127)
        release = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 120_000_000) } catch { return }
            withAnimation(.easeOut(duration: 0.12)) { self?.level = 0 }
        }
    }
    func reset() { release?.cancel(); release = nil; level = 0 }
}
@MainActor final class InstrumentKeyboardState: ObservableObject {
    static let shared = InstrumentKeyboardState()
    @Published private(set) var notes: Set<UInt8> = []
    private var held: [UUID: [Int64: UInt8]] = [:]
    private var activities: [UUID: TrackMIDIActivity] = [:]
    func activity(_ id: UUID) -> TrackMIDIActivity {
        if let state = activities[id] { return state }
        let state = TrackMIDIActivity(); activities[id] = state; return state
    }
    func receive(track: UUID, source: Int32, status: UInt8, number: UInt8, value: UInt8) {
        let kind = status & 0xf0
        let channel = Int64(status & 0x0f)
        let key = (Int64(source) << 12) | (channel << 8) | Int64(number)
        if kind == 0x90 && value > 0 {
            held[track, default: [:]][key] = number; activity(track).pulse(value)
        } else if kind == 0x80 || (kind == 0x90 && value == 0) { held[track]?[key] = nil }
        else if kind == 0xb0 && [120,123].contains(number) {
            held[track] = held[track]?.filter { ($0.key >> 12) != Int64(source) || (($0.key >> 8) & 0x0f) != channel }
        } else { return }
        let next = Set(held.values.flatMap { $0.values })
        if notes != next { notes = next }
    }
    func reset(track: UUID) {
        held[track] = nil; activities[track]?.reset()
        let next = Set(held.values.flatMap { $0.values })
        if notes != next { notes = next }
    }
    func reset() { held.removeAll(); if !notes.isEmpty { notes = [] }; activities.values.forEach { $0.reset() } }
}

// The footer monitor follows hardware input independently of armed instruments.
@MainActor final class KeyboardMIDIMonitor: ObservableObject {
    static let shared = KeyboardMIDIMonitor()
    @Published private(set) var notes: Set<UInt8> = []
    @Published private(set) var chord = ""
    private struct Source: Hashable { let device: Int32; let channel: UInt8 }
    private var held: [Source: Set<UInt8>] = [:]
    var channel: Int = max(0, min(16, UserDefaults.standard.integer(forKey: "jaras.keyboard.channel"))) {
        didSet { updateDisplays(); UserDefaults.standard.set(channel, forKey: "jaras.keyboard.channel") }
    }
    func receive(source: Int32, status: UInt8, number: UInt8, value: UInt8) {
        guard status >= 0x80, status < 0xf0 else { return }
        let source = Source(device: source, channel: status & 15)
        switch status & 0xf0 {
        case 0x90 where value > 0: held[source, default: []].insert(number)
        case 0x80, 0x90:
            held[source]?.remove(number)
            if held[source]?.isEmpty == true { held[source] = nil }
        case 0xb0 where number == 120 || number == 123: held[source] = nil
        default: return
        }
        updateDisplays()
    }
    func disconnect(_ devices: Set<Int32>) {
        held = held.filter { !devices.contains($0.key.device) }
        updateDisplays()
    }
    private func updateDisplays() {
        let next = Set(held.filter { channel == 0 || Int($0.key.channel) + 1 == channel }.values.flatMap { $0 })
        if notes != next { notes = next }
        let input = held.values.flatMap { $0 }
        let pitchClasses = input.reduce(UInt16(0)) { $0 | (1 << ($1 % 12)) }
        let name = JarasMIDIChord.name(pitchClasses: pitchClasses, bass: input.min().map { Int($0 % 12) } ?? -1)
        if chord != name { chord = name }
    }
}

// Prepared sources own their PCM cursor. Keep only the lightweight control
// identity in that path; legacy scheduling still owns a real player node.
private final class SourcePlayer: @unchecked Sendable {
    let node: AVAudioPlayerNode?
    private var storedVolume: Float = 0
    private var storedPan: Float = 0
    init(legacy: Bool) {
        // Diagnostic A/B only; normal prepared playback owns no player node.
        let baseline = ProcessInfo.processInfo.environment["CATLIVE_PREPARED_PLAYER_BASELINE"] == "1"
        node = legacy || baseline ? AVAudioPlayerNode() : nil
    }
    var requiredNode: AVAudioPlayerNode {
        precondition(node != nil, "Prepared sources do not schedule legacy player audio")
        return node!
    }
    var volume: Float {
        get { node?.volume ?? storedVolume }
        set { storedVolume = newValue; node?.volume = newValue }
    }
    var pan: Float {
        get { node?.pan ?? storedPan }
        set { storedPan = newValue; node?.pan = newValue }
    }
    var isPlaying: Bool { node?.isPlaying ?? false }
    var lastRenderTime: AVAudioTime? { node?.lastRenderTime }
    func playerTime(forNodeTime time: AVAudioTime) -> AVAudioTime? { node?.playerTime(forNodeTime: time) }
    func stop() { node?.stop() }
    func play() { node?.play() }
    func scheduleBuffer(_ buffer: AVAudioPCMBuffer, at time: AVAudioTime? = nil,
                        options: AVAudioPlayerNodeBufferOptions = [], completionHandler: AVAudioNodeCompletionHandler? = nil) {
        requiredNode.scheduleBuffer(buffer, at: time, options: options, completionHandler: completionHandler)
    }
    func scheduleSegment(_ file: AVAudioFile, startingFrame: AVAudioFramePosition,
                         frameCount: AVAudioFrameCount, at time: AVAudioTime?, completionHandler: AVAudioNodeCompletionHandler?) {
        requiredNode.scheduleSegment(file, startingFrame: startingFrame, frameCount: frameCount, at: time, completionHandler: completionHandler)
    }
}

@MainActor final class TrackMeterLevel: ObservableObject {
    @MainActor final class PeakHold: ObservableObject {
        @Published private(set) var decibels: Double?
        private var maximum = 0.0
        static let displayThreshold = pow(10.0, -24.0 / 20)
        static let muteThreshold = pow(10.0, 30.0 / 20)
        func record(_ amplitude: Double) {
            guard amplitude.isFinite, amplitude >= Self.displayThreshold, amplitude > maximum else { return }
            maximum = amplitude
            let rounded = (20 * log10(amplitude) * 100).rounded() / 100
            let db = amplitude == 1 ? 0 : amplitude < 1 ? min(-0.01, rounded) : max(0.01, rounded)
            if decibels != db { decibels = db }
        }
        func clear() { maximum = 0; if decibels != nil { decibels = nil } }
    }
    let peakHold = PeakHold()
    private let vuSignal = PassthroughSubject<Double, Never>()
    var vuChanges: AnyPublisher<Double, Never> { vuSignal.eraseToAnyPublisher() }
    private(set) var vuLevel = -20.0
    private var vuAmplitude = 0.0
    private var vuVelocity = 0.0
    private var displayedVU = -20.0

    func updateVU(meanMagnitude: Double, elapsed: Double) {
        guard elapsed.isFinite, elapsed > 0 else { return }
        let input = meanMagnitude.isFinite ? max(0, meanMagnitude) : 0
        // The rectified 1 kHz reference is -18 dBFS. The damped pointer reaches
        // 99% in 300 ms with 1.25% overshoot on attack.
        let damping = 10.981360858709374, frequency = 7.872832704200884
        let phase = frequency * elapsed
        let cosine = cos(phase), sine = sin(phase) / frequency
        let decay = exp(-damping * elapsed)
        let error = vuAmplitude - input
        vuAmplitude = input + decay * (error * (cosine + damping * sine) + vuVelocity * sine)
        vuVelocity = decay * (vuVelocity * (cosine - damping * sine)
            - error * (damping * damping + frequency * frequency) * sine)
        let reference = 0.08014568090841664
        let target = min(3, max(-20, 20 * log10(max(0.000001, vuAmplitude) / reference)))
        displayedVU = max(target, displayedVU - 20 / Self.releaseSeconds * elapsed)
        let next = (displayedVU * 10).rounded() / 10
        if next != vuLevel { vuLevel = next; vuSignal.send(next) }
    }
    @Published private(set) var levels = SIMD2<Double>(repeating: 0)
    @Published private(set) var gainReduction: Double?
    var level: Double { max(levels.x, levels.y) }
    func updateGainReduction(_ db: Double?) {
        let next = db.map { (min(24, max(0, $0)) * 10).rounded() / 10 }
        if gainReduction != next { gainReduction = next }
    }
    // A full-scale bar reaches its visible floor at -60 dB in three seconds.
    static let releaseSeconds = 3.0
    static let releaseDecibelsPerSecond = 60 / releaseSeconds
    private var envelope = SIMD2<Double>(repeating: 0)
    func reset() {
        envelope = .zero; if levels != .zero { levels = .zero }
        vuAmplitude = 0; vuVelocity = 0; displayedVU = -20
        if vuLevel != -20 { vuLevel = -20; vuSignal.send(vuLevel) }
    }
    func update(peak: Double, elapsed: Double) { update(left: peak, right: peak, elapsed: elapsed) }
    func update(left: Double, right: Double, elapsed: Double) {
        peakHold.record(max(left, right))
        let decay = pow(10, -Self.releaseDecibelsPerSecond * max(0, elapsed) / 20)
        let measured = SIMD2(left, right)
        for channel in 0..<2 {
            let input = measured[channel].isFinite ? max(0, measured[channel]) : 0
            envelope[channel] = max(input, envelope[channel] * decay)
            if envelope[channel] < 0.001 { envelope[channel] = 0 }
        }
        if levels != envelope { levels = envelope }
    }
}

enum HorizontalTrackFaderScale {
    private static func unityPosition(_ travel: CGFloat) -> Double {
        let width = Double(max(1, travel))
        return (width - min(32, width / 2)) / width
    }

    static func fraction(decibels: Double, travel: CGFloat) -> CGFloat {
        let db = min(12, max(-60, decibels))
        let unity = unityPosition(travel)
        return db <= 0 ? (db + 60) / 60 * unity : unity + db / 12 * (1 - unity)
    }

    static func decibels(fraction: CGFloat, travel: CGFloat) -> Double {
        let fraction = Double(min(1, max(0, fraction)))
        let unity = unityPosition(travel)
        return fraction <= unity ? fraction / unity * 60 - 60 : (fraction - unity) / (1 - unity) * 12
    }
}

enum MixerFaderThumbStyle {
    static let faceTop: UInt32 = 0x513553
    static let faceBottom: UInt32 = 0x402346
    static let rim: UInt32 = 0x9565A0
    static let matteFace: UInt32 = 0x4b3d50
    static let matteRim: UInt32 = 0x7d6b82
    static let mark: UInt32 = 0xFFF9FF
    // Group main tracks: the same yellow handle as a selected fader.
    static let yellowFaceTop: UInt32 = 0xffdc52
    static let yellowFaceBottom: UInt32 = 0xc99622
    static let yellowRim: UInt32 = 0xffec9c
    static let yellowMark: UInt32 = 0x42310b
    // Linked stereo pairs: red handle on both sides.
    static let redFaceTop: UInt32 = 0xff5a4f
    static let redFaceBottom: UInt32 = 0xb3221a
    static let redRim: UInt32 = 0xff9a92
    static let redMark: UInt32 = 0x3d0a07
    static let outlineWidth: CGFloat = 0.85
    private static let points: [CGPoint] = [
        CGPoint(x: -0.35, y: -0.5), CGPoint(x: 0.35, y: -0.5),
        CGPoint(x: 0.5, y: -0.39), CGPoint(x: 0.29, y: 0),
        CGPoint(x: 0.5, y: 0.39), CGPoint(x: 0.35, y: 0.5),
        CGPoint(x: -0.35, y: 0.5), CGPoint(x: -0.5, y: 0.39),
        CGPoint(x: -0.29, y: 0), CGPoint(x: -0.5, y: -0.39)
    ]

    static func size(vertical: Bool, matte: Bool = false) -> CGSize {
        if matte { return CGSize(width: 18, height: 16) }
        return vertical ? CGSize(width: 18, height: 11) : CGSize(width: 11, height: 18)
    }

    static func markSize(vertical: Bool) -> CGSize {
        vertical ? CGSize(width: 9, height: 1.5) : CGSize(width: 1.5, height: 9)
    }

    static func outline(in bounds: CGRect, vertical: Bool) -> CGPath {
        let face = bounds.insetBy(dx: outlineWidth / 2, dy: outlineWidth / 2)
        let polygon = points.map { point in
            CGPoint(x: face.midX + (vertical ? -point.y : point.x) * face.width,
                    y: face.midY + (vertical ? point.x : point.y) * face.height)
        }
        let path = CGMutablePath()
        path.addLines(between: polygon)
        path.closeSubpath()
        return path
    }
}

enum MixerMeterStyle {
    static let railThickness: CGFloat = 14
    static let railRadius: CGFloat = 3
    private static let lightRail = cgColor(JarasTheme.lightDarkBackgroundHex)
    private static let darkRail = cgColor(0x0a0a0a)
    static func railBackground(for theme: JarasInterfaceTheme) -> CGColor {
        theme == .dark ? darkRail : lightRail
    }
    static let railBorder = cgColor(0x2D3236)
    static let linkedBackground = cgColor(0x8158A7)
    static let compactSize = CGSize(width: 8, height: 20)
    static let compactRailRadius = compactSize.width / 2
    private static let signalColors: [UInt32] = [0x239653, 0xFFDC52]
    static let clippingColor = cgColor(0xF44336)
    static func fraction(decibels: Double) -> CGFloat {
        min(1, max(0, (decibels + 60) / 72))
    }
    static let clippingStart = fraction(decibels: 0)
    private static let yellowStartDB = -9.0
    private static let yellowStartAmplitude = pow(10, yellowStartDB / 20)
    static func signalLight(_ amplitude: Double) -> CGColor {
        if amplitude > 1 { return clippingColor }
        if amplitude >= yellowStartAmplitude { return cgColor(signalColors[1]) }
        if amplitude > 0.001 { return cgColor(signalColors[0]) }
        return cgColor(0x151515)
    }
    static let gradientStops: [CGFloat] = [0, fraction(decibels: yellowStartDB - 0.01), fraction(decibels: yellowStartDB), 1]
    static let gradientColors = signalColors.flatMap { [cgColor($0), cgColor($0)] }

    static func gradientAxis(in rail: CGRect, vertical: Bool) -> (start: CGPoint, end: CGPoint) {
        if vertical {
            return (CGPoint(x: rail.midX, y: rail.maxY), CGPoint(x: rail.midX, y: rail.minY))
        }
        return (CGPoint(x: rail.minX, y: rail.midY), CGPoint(x: rail.maxX, y: rail.midY))
    }

    static func cgColor(_ hex: UInt32) -> CGColor {
        CGColor(srgbRed: Double(hex >> 16 & 255) / 255,
                green: Double(hex >> 8 & 255) / 255, blue: Double(hex & 255) / 255, alpha: 1)
    }

    static func fraction(_ amplitude: Double) -> CGFloat {
        guard amplitude.isFinite, amplitude > 0 else { return 0 }
        return fraction(decibels: 20 * log10(amplitude))
    }

    static func gainReductionRail(in bounds: CGRect, near rail: CGRect, vertical: Bool) -> CGRect {
        if vertical {
            let left = rail.maxX + 3
            let inset = min(6, rail.height / 8)
            return CGRect(x: left, y: rail.minY + inset, width: max(0, min(3, bounds.maxX - left)), height: rail.height - 2 * inset)
        }
        return CGRect(x: rail.minX, y: min(bounds.maxY - 2, rail.maxY + 1), width: rail.width, height: 2)
    }
    static func gainReductionFill(in rail: CGRect, db: Double) -> CGRect {
        let fraction = min(1, max(0, db / 24))
        if rail.height > rail.width {
            return CGRect(x: rail.minX, y: rail.minY, width: rail.width, height: rail.height * fraction)
        }
        let width = rail.width * fraction
        return CGRect(x: rail.maxX - width, y: rail.minY, width: width, height: rail.height)
    }
    static func clippingTip(_ fullChannel: CGRect, vertical: Bool) -> CGRect {
        if vertical {
            return CGRect(x: fullChannel.minX, y: fullChannel.minY,
                          width: fullChannel.width, height: fullChannel.height * (1 - clippingStart))
        }
        let width = fullChannel.width * (1 - clippingStart)
        return CGRect(x: fullChannel.maxX - width, y: fullChannel.minY, width: width, height: fullChannel.height)
    }

    static func fill(in rail: CGRect, channel: Int, level: CGFloat, vertical: Bool) -> CGRect {
        if vertical {
            let gap = min(1, rail.width)
            let width = (rail.width - gap) / 2
            let height = rail.height * level
            return CGRect(x: rail.minX + CGFloat(channel) * (width + gap), y: rail.maxY - height,
                          width: width, height: height)
        }
        let gap = min(1, rail.height)
        let height = (rail.height - gap) / 2
        return CGRect(x: rail.minX, y: rail.minY + CGFloat(channel) * (height + gap),
                      width: rail.width * level, height: height)
    }
}

/// A rounded rail clips the two channels while the gradient stays fixed to the dB scale.
final class MixerRailLayers {
    let layer = CALayer()
    private let gradient = CAGradientLayer()
    private let ink = CALayer()
    private let channels = [CALayer(), CALayer()]
    private let clippingTips = [CALayer(), CALayer()]
    private let flipped: Bool
    private var size = CGSize.zero
    private var lastLevels: SIMD2<Double>?
    private var previousCompact = false
    private var previousVertical = false
    private var previousLinked = false
    private var previousFixedUpperSpan = false
    private var previousTheme: JarasInterfaceTheme?

    init(flipped: Bool) {
        self.flipped = flipped
        for meterLayer in channels + clippingTips {
            meterLayer.actions = ["bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
        }
        layer.masksToBounds = true
        layer.borderWidth = 0.75
        layer.borderColor = MixerMeterStyle.railBorder
        gradient.colors = MixerMeterStyle.gradientColors
        gradient.locations = MixerMeterStyle.gradientStops.map { NSNumber(value: Double($0)) }
        gradient.mask = ink
        for channel in channels {
            channel.backgroundColor = CGColor(gray: 1, alpha: 1)
            ink.addSublayer(channel)
        }
        layer.addSublayer(gradient)
        for tip in clippingTips {
            tip.backgroundColor = MixerMeterStyle.clippingColor
            tip.isHidden = true
            layer.addSublayer(tip)
        }
    }

    func update(size nextSize: CGSize, levels: SIMD2<Double>, compact: Bool = false, linked: Bool = false,
                theme: JarasInterfaceTheme = .current, fixedUpperSpan: Bool = false, vertical: Bool = false) {
        let vertical = vertical || compact
        let styleChanged = previousCompact != compact || previousVertical != vertical || previousLinked != linked ||
            previousTheme != theme || previousFixedUpperSpan != fixedUpperSpan
        guard size != nextSize || lastLevels != levels || styleChanged else { return }
        let actionsDisabled = CATransaction.disableActions()
        CATransaction.setDisableActions(true)
        defer { CATransaction.setDisableActions(actionsDisabled) }

        if size != nextSize || lastLevels == nil || styleChanged {
            lastLevels = nil
            let width = compact ? min(MixerMeterStyle.compactSize.width, nextSize.width) : nextSize.width
            let height = compact ? min(MixerMeterStyle.compactSize.height, nextSize.height) : nextSize.height
            let rail = CGRect(x: 0, y: 0, width: width, height: height)
            layer.frame = rail.offsetBy(dx: (nextSize.width - width) / 2, dy: (nextSize.height - height) / 2)
            let radius = compact ? MixerMeterStyle.compactRailRadius : MixerMeterStyle.railRadius
            layer.cornerRadius = min(radius, width / 2, height / 2)
            layer.backgroundColor = linked ? MixerMeterStyle.linkedBackground : MixerMeterStyle.railBackground(for: theme)
            gradient.frame = rail
            gradient.locations = MixerMeterStyle.gradientStops.map { stop in
                let mapped = fixedUpperSpan ? HorizontalTrackFaderScale.fraction(decibels: Double(stop) * 72 - 60, travel: width) : stop
                return NSNumber(value: Double(mapped))
            }
            ink.frame = rail
            gradient.startPoint = vertical ? CGPoint(x: 0.5, y: flipped ? 1 : 0) : CGPoint(x: 0, y: 0.5)
            gradient.endPoint = vertical ? CGPoint(x: 0.5, y: flipped ? 0 : 1) : CGPoint(x: 1, y: 0.5)
        }
        size = nextSize; previousCompact = compact; previousLinked = linked; previousTheme = theme
        previousFixedUpperSpan = fixedUpperSpan; previousVertical = vertical
        updateLevels(levels)
    }

    func updateLevels(_ levels: SIMD2<Double>) {
        guard previousTheme != nil, lastLevels != levels else { return }
        lastLevels = levels
        let fixedUpperSpan = previousFixedUpperSpan, vertical = previousVertical
        for (index, channel) in channels.enumerated() {
            let linear = MixerMeterStyle.fraction(levels[index])
            let level = fixedUpperSpan ? HorizontalTrackFaderScale.fraction(decibels: Double(linear) * 72 - 60, travel: layer.bounds.width) : linear
            var fill = MixerMeterStyle.fill(in: layer.bounds, channel: index, level: level, vertical: vertical)
            if vertical && !flipped { fill.origin.y = 0 }
            if channel.frame != fill { channel.frame = fill }
            let tip = clippingTips[index]
            let hidden = levels[index] <= 1
            if tip.isHidden != hidden { tip.isHidden = hidden }
            if !tip.isHidden {
                let full = MixerMeterStyle.fill(in: layer.bounds, channel: index, level: 1, vertical: vertical)
                var redZone = MixerMeterStyle.clippingTip(full, vertical: vertical)
                if fixedUpperSpan {
                    let unity = HorizontalTrackFaderScale.fraction(decibels: 0, travel: full.width)
                    let width = full.width * (1 - unity)
                    redZone = CGRect(x: full.maxX - width, y: full.minY, width: width, height: full.height)
                }
                if vertical && !flipped { redZone.origin.y = full.maxY - redZone.maxY }
                let frame = redZone.intersection(fill)
                if tip.frame != frame { tip.frame = frame }
            }
        }
    }
}

/// The thumb centre, input coordinates and level scale use the same travel.
enum MixerConsoleFaderGeometry {
    static let horizontalHeight: CGFloat = 18
    static let verticalWidth: CGFloat = 22
    static let verticalInset: CGFloat = 5
    static let verticalGrooveWidth: CGFloat = 4

    static func gripLength(_ length: CGFloat, vertical: Bool) -> CGFloat {
        min(40, max(0, length * (vertical ? 0.42 : 0.24)))
    }
    static func inset(_ length: CGFloat, vertical: Bool) -> CGFloat {
        min(length / 2, vertical ? verticalInset : gripLength(length, vertical: false) / 2 + 2)
    }
    static func gripCenter(_ position: CGFloat, length: CGFloat, vertical: Bool) -> CGFloat {
        let half = gripLength(length, vertical: vertical) / 2
        return min(length - half, max(half, position))
    }
    static func travel(_ length: CGFloat, vertical: Bool) -> CGFloat {
        max(1, length - 2 * inset(length, vertical: vertical))
    }
}

/// Static surfaces and the grip are retained. Meter updates move only the two signal fills.
final class MixerConsoleFaderLayers {
    let root = CALayer()
    private var gripTheme: JarasInterfaceTheme?
    private var gripYellow: Bool?
    private var gripRed: Bool?
    private static let verticalGrooveColors = [0x111112, 0x282829, 0x171718].map(MixerMeterStyle.cgColor)
    private let well = CAGradientLayer()
    private var signal: MixerRailLayers?
    private let guide = CALayer()
    private let active = CALayer()
    private let grip = CAGradientLayer()
    private let mark = CALayer()

    init() {
        well.startPoint = CGPoint(x: 0, y: 0.5)
        well.endPoint = CGPoint(x: 1, y: 0.5)
        well.backgroundColor = MixerMeterStyle.cgColor(0x191919)
        guide.backgroundColor = MixerMeterStyle.cgColor(0x655034)
        active.backgroundColor = MixerMeterStyle.cgColor(0xba7c22)
        grip.borderWidth = 0.8
        mark.backgroundColor = MixerMeterStyle.cgColor(0xffba45)
        for part in [well, guide, active, grip, mark] as [CALayer] { root.addSublayer(part) }
    }

    func update(frame: CGRect, vertical: Bool, fraction: CGFloat, linked: Bool = false,
                selected: Bool = false, levels: SIMD2<Double> = .zero, theme: JarasInterfaceTheme = .defaultTheme,
                fixedUpperSpan: Bool = true, yellow: Bool = false) {
        let length = vertical ? frame.height : frame.width
        guard length > 0, frame.width > 0, frame.height > 0 else { return }
        let inset = MixerConsoleFaderGeometry.inset(length, vertical: vertical)
        let travel = MixerConsoleFaderGeometry.travel(length, vertical: vertical)
        let gripLength = MixerConsoleFaderGeometry.gripLength(length, vertical: vertical)
        let position = inset + (vertical ? 1 - fraction : fraction) * travel
        let box = CGRect(origin: .zero, size: frame.size)
        let gripPosition = MixerConsoleFaderGeometry.gripCenter(position, length: length, vertical: vertical)
        let center = vertical ? CGPoint(x: box.midX, y: gripPosition) : CGPoint(x: gripPosition, y: box.midY)
        let cross = vertical ? box.width : box.height
        let thickness = max(1, min(vertical ? MixerConsoleFaderGeometry.verticalWidth - 2 : 14.5, cross - 2))
        let thumb = vertical ? CGSize(width: thickness, height: gripLength) : CGSize(width: gripLength, height: thickness)
        let old = CATransaction.disableActions()
        CATransaction.setDisableActions(true)
        defer { CATransaction.setDisableActions(old) }
        root.frame = frame
        let grooveWidth = min(box.width, MixerConsoleFaderGeometry.verticalGrooveWidth)
        well.frame = vertical ? CGRect(x: box.midX - grooveWidth / 2, y: inset, width: grooveWidth, height: travel) : box
        well.cornerRadius = vertical ? 0 : cross / 2
        root.cornerRadius = well.cornerRadius
        root.masksToBounds = !vertical
        signal?.layer.isHidden = vertical
        if vertical != (well.colors != nil) {
            well.colors = vertical ? Self.verticalGrooveColors : nil
        }
        if !vertical {
            if signal == nil {
                let meter = MixerRailLayers(flipped: true)
                root.insertSublayer(meter.layer, above: well)
                signal = meter
            }
            signal?.update(size: box.size, levels: levels, linked: linked, theme: theme, fixedUpperSpan: fixedUpperSpan)
            signal?.layer.frame = box
            signal?.layer.backgroundColor = nil
            signal?.layer.borderWidth = 0
        } else {
            guide.frame = CGRect(x: box.midX - 0.5, y: inset, width: 1, height: travel)
            active.frame = CGRect(x: guide.frame.minX, y: position, width: 1, height: max(0, well.frame.maxY - position))
        }
        guide.isHidden = !vertical
        active.isHidden = !vertical
        grip.frame = CGRect(x: center.x - thumb.width/2, y: center.y - thumb.height/2, width: thumb.width, height: thumb.height)
        grip.cornerRadius = min(5, thickness / 2)
        // A linked stereo pair has a red handle; a group's main track keeps its yellow one.
        let red = linked && !yellow
        if gripTheme != theme || gripYellow != yellow || gripRed != red {
            gripTheme = theme; gripYellow = yellow; gripRed = red
            // A group's main track has a yellow handle in both mixers.
            let colors: [UInt32] = yellow ? [0xffdc52, 0xe6b83c, 0xc99622]
                : red ? [MixerFaderThumbStyle.redFaceTop, 0xd8382e, MixerFaderThumbStyle.redFaceBottom]
                : theme == .lightDark ? [0xa6a6a8, 0x909092, 0x767678] : [0x3a3a3b, 0x272728, 0x222223]
            grip.colors = colors.map(MixerMeterStyle.cgColor)
            mark.backgroundColor = MixerMeterStyle.cgColor(yellow ? 0x42310b : red ? MixerFaderThumbStyle.redMark : 0xffba45)
        }
        // Handles in every mixer let the groove and meter show through.
        grip.opacity = yellow || red ? 0.85 : 0.75
        grip.borderColor = MixerMeterStyle.cgColor(selected ? 0xffb848 : yellow ? 0xffec9c : (red ? MixerFaderThumbStyle.redRim : 0x151516))
        let stripe = min(9, max(1, thickness - 4))
        mark.frame = CGRect(x: center.x - (vertical ? stripe : 2) / 2, y: (vertical ? position : center.y) - (vertical ? 2 : stripe) / 2,
                            width: vertical ? stripe : 2, height: vertical ? 2 : stripe)
        mark.cornerRadius = 1
    }

    func updateLevels(_ levels: SIMD2<Double>) { signal?.updateLevels(levels) }
}

struct MixerFaderMeter: View {
    @AppStorage(JarasInterfaceTheme.preferenceKey) private var theme = JarasInterfaceTheme.defaultTheme
    @ObservedObject var meter: TrackMeterLevel
    var vertical = false
    var showsGainReduction = true
    var linked = false

    private static let gradient = Gradient(stops: zip(MixerMeterStyle.gradientColors, MixerMeterStyle.gradientStops).map {
        Gradient.Stop(color: Color(cgColor: $0.0), location: $0.1)
    })

    var body: some View {
        Canvas { context, size in
            let rail = CGRect(origin: .zero, size: size)
            let corner = showsGainReduction ? MixerMeterStyle.railRadius : MixerMeterStyle.compactRailRadius
            let radius = min(corner, rail.width / 2, rail.height / 2)
            let shape = Path(roundedRect: rail, cornerRadius: radius)
            let background = linked ? MixerMeterStyle.linkedBackground : MixerMeterStyle.railBackground(for: theme)
            context.fill(shape, with: .color(Color(cgColor: background)))
            context.clip(to: shape)
            var ink = Path()
            for channel in 0..<2 {
                ink.addRect(MixerMeterStyle.fill(in: rail, channel: channel,
                    level: MixerMeterStyle.fraction(meter.levels[channel]), vertical: vertical))
            }
            let axis = MixerMeterStyle.gradientAxis(in: rail, vertical: vertical)
            context.fill(ink, with: .linearGradient(Self.gradient, startPoint: axis.start, endPoint: axis.end))
            for channel in 0..<2 where meter.levels[channel] > 1 {
                let full = MixerMeterStyle.fill(in: rail, channel: channel, level: 1, vertical: vertical)
                let signal = MixerMeterStyle.fill(in: rail, channel: channel,
                                                  level: MixerMeterStyle.fraction(meter.levels[channel]), vertical: vertical)
                let red = MixerMeterStyle.clippingTip(full, vertical: vertical).intersection(signal)
                context.fill(Path(red), with: .color(Color(cgColor: MixerMeterStyle.clippingColor)))
            }
            let border = Path(roundedRect: rail.insetBy(dx: 0.5, dy: 0.5), cornerRadius: max(0, radius - 0.5))
            context.stroke(border, with: .color(Color(cgColor: MixerMeterStyle.railBorder)), lineWidth: 1)
        }
        .overlay(alignment: .trailing) {
            if showsGainReduction && vertical {
                GainReductionBar(db: meter.gainReduction ?? 0).frame(width: 3).padding(.vertical, 6).offset(x: 6)
            }
        }
        .allowsHitTesting(false).accessibilityHidden(true)
    }
}

struct GainReductionBar: View {
    let db: Double

    var body: some View {
        Canvas { context, size in
            let rail = CGRect(origin: .zero, size: size)
            context.fill(Path(roundedRect: rail, cornerRadius: 1), with: .color(.black.opacity(0.6)))
            let fill = MixerMeterStyle.gainReductionFill(in: rail, db: db)
            if !fill.isEmpty {
                context.fill(Path(roundedRect: fill, cornerRadius: 1),
                             with: .color(Color(cgColor: MixerMeterStyle.clippingColor)))
            }
        }.allowsHitTesting(false).accessibilityHidden(true)
    }
}

struct CompactMixerMeter: View {
    @ObservedObject var meter: TrackMeterLevel

    var body: some View {
        MixerFaderMeter(meter: meter, vertical: true, showsGainReduction: false)
            .frame(width: MixerMeterStyle.compactSize.width)
            .frame(maxHeight: MixerMeterStyle.compactSize.height)
    }
}

/// Item edges gate timecode output; the owning region keeps its clock origin.
struct TimecodePlaybackSpan {
    let clip: AudioClip
    let time: Double
    let end: Double
    let delay: Double
    let speed: Double
    init?(song: Song, track: Track, position: Double, settings: TimecodeSettings, preferredRegion: UUID?) {
        let preferred = preferredRegion.map(Project.timecodeItemID)
        var current: AudioClip?, upcoming: AudioClip?
        for clip in track.clips where !clip.isProjectionMedia {
            let contains = position >= clip.startTime && position < clip.startTime + clip.duration
            if clip.id == preferred && contains { current = clip; break }
            if contains && (current == nil || clip.startTime < current!.startTime) { current = clip }
            if clip.startTime <= position + 2 && clip.startTime + clip.duration > position && (upcoming == nil || clip.startTime < upcoming!.startTime) { upcoming = clip }
        }
        guard let clip = current ?? upcoming else { return nil }
        self.clip = clip
        let settings = clip.timecode ?? settings
        // XOR namespace is reversible; avoid converting every region UUID.
        let regionID = Project.timecodeItemID(clip.id)
        let region = song.parts.first { $0.id == regionID }
        let origin = settings.regionRelative ? region?.startTime ?? clip.startTime : 0
        delay = max(0, clip.startTime - position)
        let at = max(position, clip.startTime)
        let fragments = song.timecodePlaybackSegments(clip, origin: origin)
        guard let fragment = fragments.first(where: { at >= $0.startTime && at < $0.startTime + $0.duration }) else { return nil }
        speed = fragment.audioRate
        time = fragment.sourceOffset + (at - fragment.startTime) * speed + settings.offset
        end = fragment.sourceOffset + fragment.duration * speed + settings.offset
    }
}

/// The UI schedules file segments. AVAudioEngine streams and mixes off the UI thread.
@MainActor final class StemAudioPlayback {
    static var shared = StemAudioPlayback(engine: AudioDeviceSettings.shared.engine)
    private let auxiliarySelectedHardware: Bool
    private let engine: AVAudioEngine
    private let preparedTiming: JarasPreparedClipTiming
    private var mobileOutput: JarasMobileAudioOutput?
    #if os(macOS)
    private let bufferedOutput: JarasBufferedAudioOutput?
    #endif
    private var manualHardwareRenderTime: AVAudioTime? {
        #if os(macOS)
        if let bufferedOutput { return bufferedOutput.renderTime }
        #endif
        return mobileOutput?.renderTime
    }
    private var usesManualHardwareOutput: Bool {
        #if os(macOS)
        if bufferedOutput != nil { return true }
        #endif
        return mobileOutput != nil
    }
    private var outputIsRunning: Bool {
        #if os(macOS)
        if let bufferedOutput { return engine.isRunning && bufferedOutput.hardwareEngine.isRunning }
        #elseif os(iOS)
        if let mobileOutput { return engine.isRunning && mobileOutput.isRunning }
        #endif
        return engine.isRunning
    }
    private func stopEngine() {
        #if os(macOS)
        bufferedOutput?.stop()
        #endif
        engine.stop()
    }
    private func pauseEngine() {
        #if os(macOS)
        bufferedOutput?.stop()
        #endif
        engine.pause()
    }
    func bufferedAudioDiagnostics() -> [String: Any]? {
        #if os(macOS)
        return bufferedOutput?.diagnostics()
        #else
        return nil
        #endif
    }
    #if os(iOS)
    private var mobileTrackGraphNeedsRestart = false
    #endif
    private var licenseAllowed = true
    private var usesSelectedHardware: Bool {
        #if os(iOS)
        realtime && (engine === AudioDeviceSettings.shared.engine || auxiliarySelectedHardware)
        #else
        realtime && ((bufferedOutput != nil && (bufferedOutput?.hardwareEngine === AudioDeviceSettings.shared.engine || auxiliarySelectedHardware)) || (!engine.isInManualRenderingMode && (engine === AudioDeviceSettings.shared.engine || auxiliarySelectedHardware)))
        #endif
    }
    private var outputAllowed: Bool {
        guard usesSelectedHardware else { return true }
        #if os(iOS)
        guard deviceSessionActive, mobileHardwareStop == nil, AudioDeviceSettings.shared.localSessionEnabled,
              !AudioDeviceSettings.shared.localSessionInterrupted,
              !AudioDeviceSettings.shared.localSessionReconfiguring else { return false }
        #endif
        return AudioDeviceSettings.shared.selectedUID != "none"
    }
    #if os(macOS)
    private func requireSelectedOutput() throws {
        try AudioDeviceSettings.shared.requireSelectedOutput()
        guard auxiliarySelectedHardware else { return }
        guard let device = AudioDeviceSettings.shared.devices.first(where: { $0.id == AudioDeviceSettings.shared.selectedUID }),
              let unit = (bufferedOutput?.hardwareEngine ?? engine).outputNode.audioUnit else { throw ProjectError.invalid("Audio output is unavailable") }
        var actual: AudioDeviceID = 0
        var bytes = UInt32(MemoryLayout<AudioDeviceID>.size)
        let read = AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &actual, &bytes)
        if read == noErr, actual == device.hardwareID { return }
        stopEngine()
        var selected = AudioDeviceID(device.hardwareID)
        let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &selected, bytes)
        guard status == noErr else { throw ProjectError.invalid(String(format: "Unable to open audio device (%d).", status)) }
    }
    #endif
    func setLicenseAllowed(_ allowed: Bool) {
        licenseAllowed = allowed
        // Every hardware channel (master, direct outs, click, LTC and instruments)
        // converges here. Track/master controls never write this final gain.
        #if os(macOS)
        let routeConfirmed = !usesSelectedHardware || AudioDeviceSettings.shared.outputDeviceIsBound
        #else
        let routeConfirmed = true
        #endif
        engine.mainMixerNode.outputVolume = allowed && outputAllowed && routeConfirmed ? 1 : 0
        #if os(macOS)
        bufferedOutput?.setOutputEnabled(allowed && outputAllowed && routeConfirmed)
        #endif
    }
    // An independent silent source keeps the hardware rendering even with an
    // empty project, a muted Master, or no transport voices scheduled.
    private let deviceSilence = AVAudioSourceNode { silent, _, _, buffers in
        silent.pointee = true
        for buffer in UnsafeMutableAudioBufferListPointer(buffers) {
            if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
        }
        return noErr
    }
    private var deviceSilenceAttached = false
    private var deviceSessionActive = false
    private var lastDeviceHealthCheck = 0.0
    private var lastBufferedDiagnostics = 0.0
    private var deviceActivity: NSObjectProtocol?
    private var clickGenerators: [JarasMetronomeGenerator] = []
    private var clickTrackID: UUID?
    private var clickSections: [Int: [ClickTrackSection]] = [:]
    private var clickPlaybackContexts: [Int: ClickTrackProgram.PlaybackContext] = [:]
    private var clickSample: Data?
    private var clickSoundPath: String?
    private var metronome: JarasMetronomeGenerator?
    private let metronomeRoute = JarasChannelRouter.makeNode()
    private var metronomeSoundRevision: UInt64?
    private var metronomeSoundLoadingRevision: UInt64?
    private var metronomeSoundPreparation: Task<Void, Never>?
    private var metronomePreparationKey: MetronomePreparationKey?
    private var metronomeTiming: [TimelineTempoSection] = []
    private var metronomeMarkers: [TimelineMarker]?
    private var metronomeBPM: Double?
    private var metronomeMeter = [Int]()
    private var metronomeSounds: (Data, Data) = (Data(), Data())
    private var masterBus = AVAudioMixerNode()
    private var masterEffects = NativeEffectsChain()
    private var analysisEffects: [String:Set<String>] = [:]
    var instrumentFile: ((String) -> (URL,Bool)?)?
    private struct InstrumentVoiceKey: Hashable { let track: UUID; let effect: String }
    private var samplers: [InstrumentVoiceKey:JarasSoundFont] = [:]
    private var instrumentRequests: [InstrumentVoiceKey:UUID] = [:]
    private var instrumentNames: [InstrumentVoiceKey:String] = [:]
    private var instrumentGeneration = UUID()
    private var masterFXSettings = NativeFXSettings()
    private var masterChannelMode = JarasEqualizer.makeNode()
    private var masterGain = AVAudioUnitEQ(numberOfBands: 0)
    private var masterRoutes = [JarasChannelRouter.makeNode()]
    private var timecodePhaseInverted = false
    private var masterPatches: [OutputPatch] = [.stereo]
    private var logicalPatchSelectors: [ObjectIdentifier: AVAudioUnitEffect] = [:]
    private var appliedRoutes: [ObjectIdentifier: [OutputPatch]] = [:]
    let masterMeter = TrackMeterLevel()
    private var masterConfigured = false
    private let masterSlot: UInt = 0
    private let peaks = JarasMeterBank()
    private var directory: URL?
    var mediaDirectory: URL? { directory }
    private var preparedOutputFormat: AVAudioFormat?
    private var latestPlayback: (snapshot: ShowSnapshot, revision: UInt64)?
    private var deviceRecovery: Task<Void, Never>?
    private var configurationObserver: NSObjectProtocol?
    var prepareAfterDeviceChange: (() throws -> Void)?
    var beforeAudioGraphReset: () -> Void = {}
    var afterAudioGraphReset: () -> Void = {}
    // Voices and pending preparations own their readers. Keep those shareable
    // while bounding idle readers so visiting a long set cannot exhaust open files.
    private struct MediaReaders {
        private let live = NSMapTable<NSString, AVAudioFile>.strongToWeakObjects()
        private var recent: [(path: String, file: AVAudioFile)] = []
        var retainedCount: Int { recent.count }

        func file(for path: String) -> AVAudioFile? { live.object(forKey: path as NSString) }

        mutating func remember(_ file: AVAudioFile, for path: String) {
            live.setObject(file, forKey: path as NSString)
            recent.removeAll { $0.path == path }
            recent.append((path, file))
            if recent.count > 32 { recent.removeFirst() }
        }

        mutating func removeValue(forKey path: String) -> AVAudioFile? {
            let old = file(for: path)
            live.removeObject(forKey: path as NSString)
            recent.removeAll { $0.path == path }
            return old
        }

        mutating func removeAll() {
            live.removeAllObjects()
            recent.removeAll()
        }
    }
    private var files = MediaReaders()
    private struct OnsetKey: Hashable {
        let path: String
        let first: AVAudioFramePosition
        let frames: AVAudioFrameCount
        var transportStart: Bool = false
    }
    private var onsetPreparationKey: String?
    private var preparedOnsets: [OnsetKey: AVAudioPCMBuffer] = [:]
    private let syncDiagnosticsEnabled = ProcessInfo.processInfo.environment["CATLIVE_AUDIO_SYNC_DIAGNOSTICS"] == "1"
    private let syncDiagnosticsQueue = DispatchQueue(label: "CatLive.audioSyncDiagnostics", qos: .utility)
    private func recordSyncDiagnostics(_ keys: [VoiceKey], phase: String) {
        guard syncDiagnosticsEnabled else { return }
        let now = mach_absolute_time()
        let records: [[String: Any]] = keys.compactMap { key in
            guard let voice = voices[key] else { return nil }
            let node = voice.player.lastRenderTime
            // iOS can publish a placeholder render timestamp while a new
            // source is warming. AVAudioPlayerNode raises an Objective-C
            // exception if diagnostics asks it to convert an invalid sample time.
            let player = node.flatMap { $0.isSampleTimeValid ? voice.player.playerTime(forNodeTime: $0) : nil }
            return ["phase": phase, "host": now, "head": key.head, "item": voice.clip.id.uuidString,
                    "name": voice.clip.name, "track": voice.track.uuidString,
                    "clipStart": voice.clip.startTime, "offset": voice.clip.sourceOffset,
                    "rate": voice.clip.audioRate, "pitchCents": voice.pitch,
                    "fileRate": voice.file.processingFormat.sampleRate,
                    "firstSourceFrame": voice.scheduledSourceStart,
                    "onsetSample": voice.scheduledOnset?.sampleTime ?? -1,
                    "onsetHost": voice.scheduledOnset?.hostTime ?? 0,
                    "nodeSample": node?.sampleTime ?? -1, "nodeHost": node?.hostTime ?? 0,
                    "playerSample": player?.sampleTime ?? -1, "playerRate": player?.sampleRate ?? 0,
                    "processingDelay": voice.scheduledProcessingDelay,
                    "headHost": headAudioClock[key.head]?.host ?? 0,
                    "headPosition": headAudioClock[key.head]?.position ?? -1,
                    "sourceClock": sourcePositionAtRenderClock(voice) ?? -1,
                    "gainHost": voice.gain.lastRenderTime?.hostTime ?? 0,
                    "gainSample": voice.gain.lastRenderTime?.sampleTime ?? -1,
                    "stretchHost": voice.stretch?.lastRenderTime?.hostTime ?? 0,
                    "stretchSample": voice.stretch?.lastRenderTime?.sampleTime ?? -1,
                    "masterHost": engine.outputNode.lastRenderTime?.hostTime ?? 0,
                    "masterSample": engine.outputNode.lastRenderTime?.sampleTime ?? -1]
        }
        guard !records.isEmpty, let data = try? JSONSerialization.data(withJSONObject: records) else { return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("catlive-audio-sync-\(ProcessInfo.processInfo.processIdentifier).jsonl")
        syncDiagnosticsQueue.async {
            if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
            guard let file = try? FileHandle(forWritingTo: url) else { return }
            defer { try? file.close() }
            do { try file.seekToEnd(); try file.write(contentsOf: data); try file.write(contentsOf: Data([10])) } catch { }
        }
    }
    private var voices: [VoiceKey: Voice] = [:]
    private var retiredVoices: [Voice] = []
    // Deleted tracks become silent immediately. Tear down their many CoreAudio
    // units between UI events instead of disposing the entire selection inside
    // the Delete action (AU listener disposal can take seconds in large sets).
    private var deletedVoices: [Voice] = []
    private var deletedVoiceCleanup: Task<Void, Never>?
    private enum ProgressiveClip {
        case pending
        case ready(position: Double)
    }
    private final class DestinationPreparation {
        var task: Task<Void, Never>?
        var generation = UUID()
        var key: String?
        var warmSources = Set<ObjectIdentifier>()
        // Dry stems can join a running head on its original host clock.
        var progressivePosition: Double?
        var progressiveFromPlayback = false
        #if os(macOS)
        var usesShortOutputReserve = false
        #endif
        var progressiveClips: [UUID: ProgressiveClip] = [:]
        var progressiveCommitted = false
        private(set) var onsetClips = Set<UUID>()
        private(set) var onsetReady: Task<Void, Never>?
        private var onsetSignal: AsyncStream<Void>.Continuation?

        func armOnset(_ clips: Set<UUID>) {
            finishOnset()
            guard !clips.isEmpty else { return }
            onsetClips = clips
            let stream = AsyncStream<Void> { self.onsetSignal = $0 }
            onsetReady = Task { for await _ in stream {} }
        }
        func readyForOnset(_ clip: UUID) {
            if onsetClips.remove(clip) != nil && onsetClips.isEmpty { finishOnset() }
        }
        func finishOnset() {
            onsetSignal?.finish()
            onsetSignal = nil
            onsetReady = nil
            onsetClips.removeAll(keepingCapacity: true)
        }

        func cancel() {
            task?.cancel()
            onsetReady?.cancel()
            finishOnset()
            task = nil
            key = nil
            generation = UUID()
            warmSources.removeAll(keepingCapacity: true)
            progressivePosition = nil
            progressiveFromPlayback = false
            #if os(macOS)
            usesShortOutputReserve = false
            #endif
            progressiveClips.removeAll(keepingCapacity: true)
            progressiveCommitted = false
        }
    }
    private let subplayDestination = DestinationPreparation()
    private let seekDestination = DestinationPreparation()
    private let beatDestination = DestinationPreparation()
    private var subplayReserved: [UUID: [Voice]] = [:]
    private var readySourcePreparations: [ObjectIdentifier: SourcePreparation] = [:]
    /// File sources still retained by the graph must survive timeline cleanup,
    /// including voices retiring after an edit and voices prepared for a seek.
    var activeMediaURLs: Set<URL> {
        let retained = Array(voices.values) + retiredVoices + deletedVoices + idleVoices.values.flatMap { $0 } + effectTails.values.map(\.voice)
        return Set((retained + subplayReserved.values.flatMap { $0 }).map { $0.file.url.standardizedFileURL.resolvingSymlinksInPath() })
    }
    // Idle sources retain their graph connections. Transport commands only stop
    // and reschedule PCM; graph ownership changes on project/device teardown.
    private var pitchClipRevision: UInt64?
    private var pitchParts: [Part] = []
    // Linked items on different tracks often share this range. Region ownership
    // uses the whole source range even when tempo markers split it for playback.
    private struct PitchRange: Hashable {
        let start: Double
        let end: Double
        let preferred: UUID?
    }
    private var clipPitches: [UUID: Float] = [:]
    private var suspendedVoiceOutputs = Set<ObjectIdentifier>()
    private var idleVoices: [UUID: [Voice]] = [:]
    private var voicePreparation: Task<Void, Never>?
    private var preparationKey: String?
    private var preparationGeneration = UUID()
    #if os(macOS)
    private var preparationGraphGeneration: UUID?
    private var idleCursorDebounce: Task<Void, Never>?
    private var lightIdleCursorKey: String?
    #endif
    // Worker-owned until delivery, then main-actor-owned. Neither reader is
    // shared with an active player while file I/O is in progress.
    private struct IdleMedia: @unchecked Sendable {
        var file: AVAudioFile
        var playbackFile: AVAudioFile
        var first: AVAudioFramePosition
        var frames: AVAudioFrameCount
        var onset: AVAudioPCMBuffer?
        var startOnset: AVAudioPCMBuffer?
    }
    private nonisolated static var mediaPreparationParallelism: Int {
        #if os(macOS)
        4
        #else
        min(4, max(1, ProcessInfo.processInfo.activeProcessorCount / 2))
        #endif
    }
    #if os(macOS)
    private struct MediaReservationKey: Equatable {
        let song: UUID
        let revision: UInt64
        let region: UUID?
        let occurrence: UUID?
        let queued: UUID?
        let queuedOccurrence: UUID?
        let section: UUID?
        let playlist: UUID?
        let unboundCursor: Double?
    }
    private struct MediaReservation: @unchecked Sendable {
        let reader: JarasPreparedMediaReservation
        let header: AVAudioFile
    }
    private struct MediaReservationRequest: @unchecked Sendable {
        let path: String
        let header: AVAudioFile?
    }
    private struct MediaCue: Hashable, Sendable {
        let path: String
        let start: Double
        let end: Double
    }
    private struct MediaCueRequest: @unchecked Sendable {
        let cue: MediaCue
        let reservation: MediaReservation
        let byteBudget: UInt
    }
    private struct OpenedMediaCue: @unchecked Sendable {
        let cue: MediaCue
        let preroll: JarasPreparedMediaPreroll
    }
    private struct OpenedMediaReservation: @unchecked Sendable {
        let reservation: MediaReservation
        let path: String
    }
    private enum MediaReservationWork: Sendable {
        case opened(OpenedMediaReservation?)
        case warmed
    }
    private var mediaReservationKey: MediaReservationKey?
    private var mediaReservationNeedsRefresh = false
    private var mediaReservationTask: Task<Void, Never>?
    private var projectVolumeObservers: [NSObjectProtocol] = []
    private var disconnectedProjectVolume: String?
    private var mediaReservations: [String: MediaReservation] = [:]
    private var mediaCuePrerolls: [MediaCue: JarasPreparedMediaPreroll] = [:]

    private func projectVolumeChanged(_ volume: URL, mounted: Bool) {
        let path = volume.standardizedFileURL.path
        guard let directory, directory.standardizedFileURL.path.hasPrefix(path + "/") ||
                directory.standardizedFileURL.path == path else { return }
        if ProcessInfo.processInfo.environment["CATLIVE_BUFFERED_MAC_AUDIO_DIAGNOSTICS"] == "1" {
            NSLog("CATLIVE_PROJECT_MEDIA_VOLUME %@", mounted ? "mounted" : "unmounted")
        }
        if mounted {
            guard disconnectedProjectVolume == path else { return }
            disconnectedProjectVolume = nil
            // A remounted volume can have the same path while every old
            // descriptor still refers to the removed device.
            let pending = latestPlayback
            configureGraph(directory: directory)
            if let pending {
                do { try update(pending.snapshot, revision: pending.revision) }
                catch { onError(error) }
            }
        } else {
            disconnectedProjectVolume = path
            cancelMediaReservations()
            cancelVoicePreparation()
            cancelDestinationPreparations()
            for (key, voice) in voices where !mediaPathIsAvailable(voice.file.url.path) {
                voices[key] = nil
                retireSilently(voice)
            }
            for (key, tail) in effectTails where !mediaPathIsAvailable(tail.voice.file.url.path) {
                effectTails[key] = nil
                retireSilently(tail.voice)
            }
            boundaryTails.removeAll { voice, _ in
                guard !mediaPathIsAvailable(voice.file.url.path) else { return false }
                retireSilently(voice)
                return true
            }
        }
    }

    private func cancelMediaReservations() {
        mediaReservationTask?.cancel()
        mediaReservationKey = nil
        mediaReservationNeedsRefresh = false
        mediaReservations.removeAll()
        mediaCuePrerolls.removeAll()
    }

    private func reserveUpcomingMedia(_ snapshot: ShowSnapshot, song: Song, revision: UInt64) {
        guard bufferedOutput != nil, preparedSourceEnabled, let directory else { return }
        let transport = snapshot.transport
        let setlist = snapshot.project.regionSetlist
        let position = transport.playing ? transport.position : transport.editPosition ?? transport.position
        let key = MediaReservationKey(song: song.id, revision: revision, region: transport.regionId,
            occurrence: transport.playlistEntryId, queued: transport.queuedRegionId, queuedOccurrence: transport.queuedPlaylistEntryId,
            section: transport.queuedSectionMarkerId,
            playlist: setlist?.selectedId, unboundCursor: transport.regionId == nil && !transport.playing ? position : nil)
        guard mediaReservationKey != key || mediaReservationNeedsRefresh else { return }
        let previous = mediaReservationTask
        previous?.cancel()
        if mediaReservationKey?.revision != revision || mediaReservationKey?.song != song.id {
            mediaReservations.removeAll()
            mediaCuePrerolls.removeAll()
        }
        mediaReservationKey = key
        mediaReservationNeedsRefresh = false

        let current = song.parts.first { $0.id == transport.regionId }
        let currentRoot = current?.parentRegionID ?? current?.id
        let selectedRegion = song.parts.first { $0.id == currentRoot }
        let playlist = setlist?.playlists.first { $0.id == setlist?.selectedId && $0.songId == song.id }
        let queued = song.parts.first { $0.id == transport.queuedRegionId }
        let next: [Part]
        if let playlist {
            let entry = transport.queuedPlaylistEntryId ?? transport.queuedRegionId ?? transport.playlistEntryId ?? currentRoot
            let index = entry.flatMap { playlist.regionIds.firstIndex(of: $0) }
            let remaining = playlist.regionIds.dropFirst(index.map { $0 + 1 } ?? 0)
            next = Array(remaining.lazy.compactMap { playlist.region(forEntry: $0, in: song) }.prefix(2))
        } else {
            let after = queued?.startTime ?? current?.startTime ?? position
            next = Array(song.parts.filter { $0.parentRegionID == nil && $0.id != currentRoot && $0.startTime > after }
                .sorted { $0.startTime < $1.startTime }.prefix(2))
        }
        let section = transport.queuedSectionMarkerId.flatMap { song.sectionDestinationPosition($0) }
        // The stopped cursor has its own PCM reserve. Also hold the region
        // entrance independently so returning there does not recycle its PCM.
        let targets = [current?.startTime ?? position, section ?? queued?.startTime, next.first?.startTime,
                       next.dropFirst().first?.startTime].compactMap { $0 }
        var seen = Set<String>()
        var seenCues = Set<MediaCue>()
        var cues: [MediaCue] = []
        var requests: [MediaReservationRequest] = []
        let selectedPaths: Set<String>
        if let selectedRegion {
            selectedPaths = Set(playbackClipIndex.candidates(at: selectedRegion.startTime,
                lookahead: selectedRegion.endTime - selectedRegion.startTime).compactMap { index -> String? in
                let clip = clips[index].1
                guard clip.startTime < selectedRegion.endTime, !clip.isProjectionMedia, let path = clip.audioFile?.path,
                      !failedPlaybackFiles.contains(path), mediaPathIsAvailable(path) else { return nil }
                if seen.insert(path).inserted { requests.append(MediaReservationRequest(path: path, header: files.file(for: path))) }
                return path
            })
        } else { selectedPaths = [] }
        for target in targets {
            var added = 0
            for index in playbackClipIndex.candidates(at: target, lookahead: 2) {
                let clip = clips[index].1
                guard !clip.isProjectionMedia, let path = clip.audioFile?.path,
                      !failedPlaybackFiles.contains(path), mediaPathIsAvailable(path),
                      clip.audioRate.isFinite, clip.audioRate > 0 else { continue }
                if seen.insert(path).inserted {
                    requests.append(MediaReservationRequest(path: path, header: files.file(for: path)))
                }
                // Looping sources already have a separate wrap-aware reserve.
                if (clip.loopLength ?? 0) <= 0 {
                    let start = clip.sourceOffset + max(0, target - clip.startTime) * clip.audioRate
                    let end = min(start + 2.15 * clip.audioRate,
                                  contiguousSourceEnd[clip.id] ?? (clip.sourceOffset + clip.duration * clip.audioRate))
                    let cue = MediaCue(path: path, start: start, end: end)
                    if end > start, seenCues.insert(cue).inserted { cues.append(cue) }
                }
                added += 1
                if added == 32 { break }
            }
        }
        mediaReservations = mediaReservations.filter { seen.contains($0.key) }
        mediaCuePrerolls = mediaCuePrerolls.filter { seenCues.contains($0.key) }
        let missing = requests.filter { mediaReservations[$0.path] == nil }
        let paths = requests.map(\.path)
        let selectedMissing = missing.filter { selectedPaths.contains($0.path) }
        let remainingMissing = missing.filter { !selectedPaths.contains($0.path) }
        mediaReservationTask = Task(priority: .utility) { @MainActor [weak self] in
            // Startup/command preparation gets the first access to the device.
            // Reservations are opportunistic and never awaited by transport.
            await previous?.value
            do { try await Task.sleep(nanoseconds: 150_000_000) } catch { return }
            if let initialPlayback = self?.voicePreparation { await initialPlayback.value }
            if let destination = self?.seekDestination.task { await destination.value }
            guard !Task.isCancelled, self?.mediaReservationKey == key else { return }
            let profile = ProcessInfo.processInfo.environment["CATLIVE_PROFILE_LAYOUT"] == "1"
            @MainActor func reserve(_ requests: [MediaReservationRequest], warming existing: [MediaReservation]? = nil) async {
                await withTaskGroup(of: MediaReservationWork.self) { group in
                    var remaining = requests.makeIterator()
                    var pendingWarmups = existing ?? []
                    var nextWarmup = 0
                    var activeWarmups = 0
                    func startWarmups() {
                        while activeWarmups < 2 && nextWarmup < pendingWarmups.count {
                            let reservation = pendingWarmups[nextWarmup]
                            nextWarmup += 1
                            activeWarmups += 1
                            group.addTask(priority: .utility) {
                                await Self.warmMediaReservation(reservation)
                                return .warmed
                            }
                        }
                    }
                    startWarmups()
                    for _ in 0..<min(4, requests.count) {
                        guard let request = remaining.next() else { break }
                        group.addTask(priority: .utility) { .opened(await Self.openMediaReservation(request, in: directory)) }
                    }
                    while let work = await group.next() {
                        guard !Task.isCancelled, let self, self.mediaReservationKey == key else { group.cancelAll(); return }
                        switch work {
                        case .opened(let result):
                            if let result {
                                self.mediaReservations[result.path] = result.reservation
                                self.files.remember(result.reservation.header, for: result.path)
                                if existing != nil {
                                    if profile { NSLog("CATLIVE_SELECTED_READER_OPEN file=%@", result.reservation.header.url.lastPathComponent) }
                                    pendingWarmups.append(result.reservation)
                                    startWarmups()
                                }
                            }
                            if let request = remaining.next() {
                                group.addTask(priority: .utility) { .opened(await Self.openMediaReservation(request, in: directory)) }
                            }
                        case .warmed:
                            activeWarmups -= 1
                            startWarmups()
                        }
                    }
                }
            }
            let retainedSelected = paths.filter(selectedPaths.contains).compactMap { self?.mediaReservations[$0] }
            await reserve(selectedMissing, warming: retainedSelected)
            guard !Task.isCancelled, self?.mediaReservationKey == key else { return }
            if !selectedPaths.isEmpty && profile {
                let reserved = selectedPaths.count { self?.mediaReservations[$0] != nil }
                NSLog("CATLIVE_SELECTED_READERS reserved=%d requested=%d position=%.6f",
                      reserved, selectedPaths.count, selectedRegion?.startTime ?? position)
            }
            await reserve(remainingMissing)
            guard !Task.isCancelled, self?.mediaReservationKey == key else { return }
            var cueRequests: [MediaCueRequest] = []
            let retainedBytes = self?.mediaCuePrerolls.values.reduce(0) { $0 + Int($1.byteCount) } ?? 0
            var remainingBytes = 64 * 1024 * 1024 - retainedBytes
            for cue in cues where self?.mediaCuePrerolls[cue] == nil {
                guard let reservation = self?.mediaReservations[cue.path] else { continue }
                let file = reservation.header
                let page = 4096.0
                let rate = file.processingFormat.sampleRate
                let first = floor(cue.start * rate / page)
                let last = ceil(cue.end * rate / page)
                let bytes = (last - first) * page * Double(file.processingFormat.channelCount) * 4
                guard bytes.isFinite, bytes > 0, bytes <= Double(remainingBytes) else { continue }
                let budget = Int(bytes)
                cueRequests.append(MediaCueRequest(cue: cue, reservation: reservation, byteBudget: UInt(budget)))
                remainingBytes -= budget
            }
            // Cue caches are speculative. Leave bandwidth on the external volume for
            // interactive seeks and live refills; their worker budgets are independent.
            let externalCues = cueRequests.contains { $0.reservation.reader.onExternalVolume }
            let cueWorkers = externalCues ? 1 : 4
            await withTaskGroup(of: OpenedMediaCue?.self) { group in
                var remaining = cueRequests.makeIterator()
                for _ in 0..<min(cueWorkers, cueRequests.count) {
                    guard let request = remaining.next() else { break }
                    group.addTask(priority: .utility) { await Self.prepareMediaCue(request) }
                }
                for await result in group {
                    guard !Task.isCancelled, let self, self.mediaReservationKey == key else { return }
                    if let result { self.mediaCuePrerolls[result.cue] = result.preroll }
                    if let request = remaining.next() {
                        group.addTask(priority: .utility) {
                            if request.reservation.reader.onExternalVolume {
                                do { try await Task.sleep(nanoseconds: 25_000_000) } catch { return nil }
                            }
                            return await Self.prepareMediaCue(request)
                        }
                    }
                }
            }
            guard !Task.isCancelled, self?.mediaReservationKey == key else { return }
            if profile, let prerolls = self?.mediaCuePrerolls, !prerolls.isEmpty {
                NSLog("CATLIVE_MEDIA_PREROLL cues=%d bytes=%d", prerolls.count, prerolls.values.reduce(0) { $0 + Int($1.byteCount) })
            }
            await reserve([], warming: paths.filter { !selectedPaths.contains($0) }.compactMap { self?.mediaReservations[$0] })
        }
    }

    private nonisolated static func openMediaReservation(_ request: MediaReservationRequest, in directory: URL) async -> OpenedMediaReservation? {
        while JarasWaveformSeekIndexShouldYield() {
            do { try await Task.sleep(nanoseconds: 50_000_000) } catch { return nil }
        }
        guard !Task.isCancelled else { return nil }
        let url = request.header?.url ?? directory.projectMedia(request.path)
        guard ["wav", "wave", "mp3", "flac", "m4a", "aac", "ogg", "oga", "opus"].contains(url.pathExtension.lowercased()),
              let file = request.header ?? (try? AVAudioFile(forReading: url)),
              !Task.isCancelled,
              let reader = JarasPreparedMediaReservation.reserve(file, peakCache: WaveformCacheLocation.url(for: url)) else { return nil }
        return OpenedMediaReservation(reservation: MediaReservation(reader: reader, header: file), path: request.path)
    }

    private nonisolated static func warmMediaReservation(_ reservation: MediaReservation) async {
        while !Task.isCancelled {
            if JarasWaveformSeekIndexShouldYield() {
                do { try await Task.sleep(nanoseconds: 50_000_000) } catch { return }
                continue
            }
            if reservation.reader.warmIndexStep(cancelled: { Task.isCancelled }) { return }
            do { try await Task.sleep(nanoseconds: 8_000_000) } catch { return }
        }
    }

    private nonisolated static func prepareMediaCue(_ request: MediaCueRequest) async -> OpenedMediaCue? {
        for _ in 0..<3 where !Task.isCancelled {
            while JarasWaveformSeekIndexShouldYield() {
                do { try await Task.sleep(nanoseconds: 50_000_000) } catch { return nil }
            }
            if let preroll = request.reservation.reader.preparePreroll(from: request.cue.start,
                to: request.cue.end, byteBudget: request.byteBudget, cancelled: { Task.isCancelled }) {
                return OpenedMediaCue(cue: request.cue, preroll: preroll)
            }
            do { try await Task.sleep(nanoseconds: 20_000_000) } catch { return nil }
        }
        return nil
    }

    private struct MediaHeader: @unchecked Sendable {
        let path: String
        let file: AVAudioFile
    }

    private nonisolated static func readMediaHeaders(_ requests: [(path: String, url: URL)],
                                                         priority: TaskPriority) async -> [MediaHeader] {
        let workerCount = min(requests.count, mediaPreparationParallelism)
        guard workerCount > 0 else { return [] }
        return await withTaskGroup(of: [MediaHeader].self) { group in
            for worker in 0..<workerCount {
                group.addTask(priority: priority) {
                    var headers: [MediaHeader] = []
                    for index in stride(from: worker, to: requests.count, by: workerCount) {
                        if Task.isCancelled { break }
                        let request = requests[index]
                        if let file = try? AVAudioFile(forReading: request.url), file.processingFormat.channelCount <= 2 {
                            headers.append(MediaHeader(path: request.path, file: file))
                        }
                    }
                    return headers
                }
            }
            var headers: [MediaHeader] = []
            for await batch in group { headers.append(contentsOf: batch) }
            return headers
        }
    }
    private func unopenedMediaHeaders(_ candidates: [(UUID, AudioClip)], in directory: URL) -> [(path: String, url: URL)] {
        var seen = Set<String>()
        var requests: [(path: String, url: URL)] = []
        for (_, clip) in candidates {
            guard !clip.isProjectionMedia, let path = clip.audioFile?.path,
                  !failedPlaybackFiles.contains(path), mediaReservations[path] == nil, files.file(for: path) == nil,
                  seen.insert(path).inserted else { continue }
            requests.append((path, directory.projectMedia(path)))
            if requests.count == 64 { break }
        }
        return requests
    }
    #endif
    private struct EffectTail { var voice: Voice; let until: Double }
    private var effectTails: [VoiceKey: EffectTail] = [:]
    private let emptyFX = NativeFXSettings()
    private var sectionJumpSerial: UInt64 = 0
    private struct PreparedJump {
        var boundary: Double
        var destination: Double
        var host: UInt64
        var section: UUID?
        var region: UUID?
        var revision: UInt64
    }
    private var preparedJump: PreparedJump?
    private var appliedJumpBoundaries: [ObjectIdentifier: UInt64] = [:]
    private var boundaryTails: [(Voice, UInt64)] = []
    // Keep future-head work below one long UI stall. All batches retain the
    // same sample-clock deadline; this changes preparation, never onset time.
    static func jumpPreparationBatchSize(pending: Int, seconds: Double, interval: Double) -> Int {
        guard pending > 0 else { return 0 }
        let cadence = max(1.0 / 30.0, min(0.25, interval))
        let passes = max(1, Int(max(0, seconds - 0.15) / (cadence * 2)))
        return max(1, (pending + passes - 1) / passes)
    }
    private func suspendSource(_ source: JarasPreparedClip) {
        let id = ObjectIdentifier(source)
        readySourcePreparations.removeValue(forKey: id)
        source.suspendIdleStreaming()
    }

    private func retireSilently(_ voice: Voice, suspendingSource: Bool = true) {
        JarasVoiceGain.setRenderEnabled(voice.gain, enabled: false)
        if let source = voice.prepared {
            if suspendingSource { suspendSource(source) }
            else { source.stop() }
        }
        retiredVoices.append(voice)
    }
    private func cancelPreparedJump() {
        if preparedJump != nil { metronome?.cancelJump(); clickGenerators.first?.cancelJump() }
        appliedJumpBoundaries.removeAll(keepingCapacity: true)
        for key in Array(voices.keys) where key.head == 2 {
            if let voice = voices.removeValue(forKey: key) { retireSilently(voice) }
        }
        for voice in voices.values { voice.effects?.setPlaybackBoundary() }
        setHeadAudioClock(nil, head: 2); lastPosition[2] = nil; preparedJump = nil
    }
    private func upcomingJump(_ transport: TransportState, song: Song, setlist: RegionSetlist?) -> (Double, Double, UUID?, UUID?)? {
        guard transport.playing else { return nil }
        var result: (Double, Double, UUID?, UUID?)?
        if transport.loop.enabled, let a = transport.loop.start, let b = transport.loop.end, b > a, b > transport.position,
           transport.multiLoop?.released != true { result = (b, a, nil, nil) }
        if let seek = transport.beatSeek, result == nil || seek.boundary <= result!.0 {
            return (seek.boundary, seek.destination, nil, nil)
        }
        // Queues share the sample-clock scheduling/promotion used for section
        // jumps. A loop still owns its boundary; an already-running Sub Play
        // owns its handoff. Prepare-only must never schedule incoming audio.
        if result == nil, !transport.subPlay.playing, setlist?.preparesWithoutPlayback != true,
           let queued = song.parts.first(where: { $0.id == transport.queuedRegionId }),
           let active = song.parts.first(where: { $0.id == transport.regionId }) {
            let parent = active.parentRegionID.flatMap { id in song.parts.first(where: { $0.id == id }) }
            let boundary = transport.ignoreNextEnd ?? parent?.endTime ?? active.endTime
            if boundary > transport.position { result = (boundary, queued.startTime, nil, queued.id) }
        }
        if let id = transport.queuedSectionMarkerId,
           let destination = song.sectionDestinationPosition(id),
           let trigger = song.nextSectionTrigger(for: transport),
           result == nil || trigger <= result!.0 { result = (trigger, destination, id, nil) }
        return result
    }
    private var subPlayPromotion: UInt64 = 0
    private var transportWasRunning = false
    private var resettingStoppedConverters = false
    private var stoppedConverterMixers: [ObjectIdentifier: AVAudioMixerNode] = [:]
    private var recordingGraphNeedsRestart = false
    private var recordingItemTracks = Set<UUID>()
    func setRecordingItemTracks(_ ids: Set<UUID>) {
        guard ids != recordingItemTracks else { return }
        recordingItemTracks = ids
        for (key, voice) in voices {
            let transport = latestPlayback?.snapshot.transport
            let position = key.head == 0 ? transport?.position : transport?.subPlay.position
            let values = voice.clip.automatedValues(at: position ?? voice.clip.startTime)
            applyItemGain(voice, gain: values.gain, muted: values.muted)
        }
        for tail in effectTails.values { applyItemGain(tail.voice) }
        if let playback = latestPlayback,
           let song = playback.snapshot.project.songs.first(where: { $0.id == playback.snapshot.transport.songId }) {
            updateMIDISequenceClocks(playback.snapshot.transport)
            updateMIDITakes(playback.snapshot.transport, song: song, preserveHeld: false)
        }
    }
    func recordingDidFinish() {
        #if os(macOS)
        recordingGraphNeedsRestart = true
        #endif
    }
    #if os(macOS)
    private func recoverGraphAfterRecording() throws {
        guard recordingGraphNeedsRestart, !hasPadPlayback, recordingTaps.isEmpty else { return }
        // An input-only session may have added its first player branch.
        // Allocate its render resources before the next playback.
        stopEngine()
        voiceClockAnchors.removeAll()
        try startEngineIfNeeded()
        recordingGraphNeedsRestart = false
    }
    #endif
    // Keep live sources and their unknown plugin tails clocked until Stop.
    // An open device alone needs only deviceSilence, not every track's FX.
    private var renderEnabled = false
    private var instrumentRenderPending = false
    private var liveRenderPending = false
    @MainActor private struct TrackBus {
        let format: AVAudioFormat
        var padSource: JarasPadSource?
        let mix = AVAudioMixerNode()
        // Merge printed MIDI after the ordered track FX, before live controls.
        let processedMix = AVAudioMixerNode()
        func input(for clip: AudioClip) -> AVAudioMixerNode { clip.frozenMIDI == true ? processedMix : mix }
        // Keep each route alive between clips, including tracks entering later regions.
        let silence = AVAudioSourceNode { silent, _, _, buffers in
            silent.pointee = true
            for buffer in UnsafeMutableAudioBufferListPointer(buffers) {
                if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
            }
            return noErr
        }
        let masterSend = AVAudioMixerNode()
        let groupSend = AVAudioMixerNode()
        var preFXSend: AVAudioMixerNode?
        var preFaderSend: AVAudioMixerNode?
        var hasPreFXSend = false
        var hasPreFaderSend = false
        let internalSend = AVAudioMixerNode()
        /// Sends routed to 3+4 meet here and feed the plugins' sidechain input.
        var sidechain: AVAudioMixerNode?
        // One existing native kernel applies fader, stereo balance, phase and
        // mute/solo. It also captures peaks directly from the post-control PCM.
        let controls = JarasEqualizer.makeNode()
        let hardware = [JarasChannelRouter.makeNode()]
        let effects = NativeEffectsChain(preparesInactiveEffects: false)
    }
    private var trackBuses: [UUID: TrackBus] = [:]
    private var recordingTaps: [UUID: AVAudioNode] = [:]
    private var mainCaptureRings: [UUID: JarasCaptureRing] = [:]
    private var mainCaptureTapInstalled = false
    private var remoteMainAudioCapture: JarasRemoteMainAudio?
    func setRemoteMainAudioCapture(_ capture: JarasRemoteMainAudio?) {
        guard remoteMainAudioCapture !== capture else { return }
        remoteMainAudioCapture = capture
        if masterConfigured { updateMainCaptureTap() }
    }
    func attachOutputCapture(_ track: UUID, postFX: Bool, postFader: Bool, main: Bool = false, ring: JarasCaptureRing) throws -> AVAudioFormat {
        try prepareDevice()
        detachOutputCapture(track)
        let node: AVAudioNode
        if main {
            node = masterGain
            mainCaptureRings[track] = ring
            updateMainCaptureTap()
        } else {
            let bus = trackBus(for: track)
            node = postFX ? (postFader ? bus.controls : bus.processedMix) : bus.mix
            node.installTap(onBus: 0, bufferSize: 512, format: node.outputFormat(forBus: 0)) { buffer, time in
                ring.push(buffer, hostTime: time.isHostTimeValid ? time.hostTime : 0)
            }
        }
        recordingTaps[track] = node
        refreshGraphRendering()
        if !engine.isRunning { try engine.start() }
        return node.outputFormat(forBus: 0)
    }
    func detachOutputCapture(_ track: UUID) {
        let node = recordingTaps.removeValue(forKey: track)
        if mainCaptureRings.removeValue(forKey: track) != nil { updateMainCaptureTap() }
        else { node?.removeTap(onBus: 0) }
        refreshGraphRendering()
    }
    private func updateMainCaptureTap() {
        if mainCaptureTapInstalled { masterGain.removeTap(onBus: 0); mainCaptureTapInstalled = false }
        let rings = Array(mainCaptureRings.values)
        let remote = remoteMainAudioCapture
        guard !rings.isEmpty || remote != nil else { return }
        masterGain.installTap(onBus: 0, bufferSize: 512, format: masterGain.outputFormat(forBus: 0)) { buffer, time in
            for ring in rings { ring.push(buffer, hostTime: time.isHostTimeValid ? time.hostTime : 0) }
            remote?.capture(buffer)
        }
        mainCaptureTapInstalled = true
    }
    var processingSampleRate: Double { preparedOutputFormat?.sampleRate ?? AudioDeviceSettings.shared.sampleRate }
    var outputCaptureFormat: AVAudioFormat { AVAudioFormat(standardFormatWithSampleRate: hardwareFormat.sampleRate, channels: 2)! }
    private struct PadVoice {
        let source: JarasPadSource
        let token: UInt64
    }
    private var padVoices: [UUID: PadVoice] = [:]
    private var padTracks: [UUID: UUID] = [:]
    private var padCompletions: [UUID: @MainActor () -> Void] = [:]
    private var librarySamplerSource: JarasPadSource?
    struct PreparedLibrarySampler: @unchecked Sendable {
        let source: JarasPreparedClip
        let format: AVAudioFormat
        let duration: Double

        static func open(_ url: URL) throws -> Self {
            let file = try AVAudioFile(forReading: url)
            let rate = file.processingFormat.sampleRate
            let frames = file.length
            guard frames > 0, rate.isFinite, rate > 0,
                  let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let source = JarasPreparedClip(format: format)
            try source.prepare(url, sourceFrame: 0, endFrame: Double(frames), rate: 1,
                               pitch: 0, loopStart: 0, loopEnd: 0)
            return Self(source: source, format: format, duration: Double(frames) / rate)
        }
    }
    private var librarySamplerMix: AVAudioMixerNode?
    private var librarySamplerFile: (id: UUID, prepared: PreparedLibrarySampler, finished: @MainActor () -> Void)?
    private var hasPadPlayback: Bool { !padVoices.isEmpty || librarySamplerFile != nil }

    private var countInToken: UUID?
    private var countInCleanup: Task<Void, Never>?
    var recordingLaunchHost: UInt64?

    func scheduleRecordingCountIn(_ meter: TimelineTempoSection, song: Song) async throws -> (host: UInt64, lead: Double) {
        guard realtime, outputAllowed, licenseAllowed, let metronome else {
            throw ProjectError.invalid(JarasLocalization.string("Audio output is unavailable"))
        }
        let token = UUID()
        countInToken = token
        countInCleanup?.cancel()
        refreshGraphRendering()
        var scheduled = false
        defer { if !scheduled && countInToken == token { cancelRecordingCountIn() } }
        #if os(macOS)
        try recoverGraphAfterRecording()
        #endif
        if !outputIsRunning || !deviceSessionActive { try prepareDevice() }
        prepareMetronomeProgram(song: song, generator: metronome)
        while let task = metronomeSoundPreparation {
            await task.value
            guard countInToken == token, self.metronome === metronome, outputAllowed, licenseAllowed else {
                throw CancellationError()
            }
        }
        guard metronomeSoundRevision == MetronomeSettings.shared.soundRevision else {
            throw ProjectError.invalid(MetronomeSettings.shared.error)
        }
        let rate = hardwareFormat.sampleRate
        let block = Double(AudioDeviceSettings.shared.bufferFrames) / max(1, rate)
        let renderHost = manualHardwareRenderTime?.hostTime ?? engine.outputNode.lastRenderTime?.hostTime ?? 0
        let start = max(renderHost, mach_absolute_time()) + AVAudioTime.hostTime(forSeconds: max(0.02, block * 2))
        metronome.setCountInStart(start, period: meter.barSeconds / Double(meter.beats), beats: UInt(meter.beats))
        let duration = (meter.barSeconds * rate).rounded() / rate
        let end = start + AVAudioTime.hostTime(forSeconds: duration)
        let now = mach_absolute_time()
        let wait = end > now ? AVAudioTime.seconds(forHostTime: end - now) : 0
        countInCleanup = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64((wait + block) * 1e9))
            guard let self, !Task.isCancelled, self.countInToken == token else { return }
            self.countInToken = nil
            self.countInCleanup = nil
            self.refreshGraphRendering()
        }
        scheduled = true
        return (end, min(duration / 2, max(0.12, block * 4)))
    }

    func cancelRecordingCountIn() {
        guard countInCleanup != nil || countInToken != nil || recordingLaunchHost != nil else { return }
        countInCleanup?.cancel()
        countInCleanup = nil
        countInToken = nil
        refreshGraphRendering()
        recordingLaunchHost = nil
        metronome?.setCountInStart(0, period: 0, beats: 0)
    }

    func playLibrarySampler(_ id: UUID, buffer: AVAudioPCMBuffer, gain: Float, finished: @escaping @MainActor () -> Void) throws {
        guard outputAllowed, licenseAllowed, let librarySamplerSource else {
            throw ProjectError.invalid(JarasLocalization.string("Audio output is unavailable"))
        }
        try startPadVoice(id, source: librarySamplerSource, buffer: buffer, gain: gain, track: nil, finished: finished)
    }

    func playLibrarySampler(_ id: UUID, prepared: PreparedLibrarySampler, gain: Float,
                            finished: @escaping @MainActor () -> Void) throws {
        guard outputAllowed, licenseAllowed, let mix = librarySamplerMix else {
            throw ProjectError.invalid(JarasLocalization.string("Audio output is unavailable"))
        }
        if !engine.isRunning || !deviceSessionActive { try prepareDevice() }
        stopLibrarySamplerFile()
        engine.attach(prepared.source.node)
        engine.connect(prepared.source.node, to: mix, format: prepared.format)
        mix.outputVolume = gain
        librarySamplerFile = (id, prepared, finished)
        prepared.source.start(atHostTime: 0, ramp: false)
        liveRenderPending = true
        startMeterClock()
    }

    private func stopLibrarySamplerFile() {
        guard let playback = librarySamplerFile else { return }
        librarySamplerFile = nil
        playback.prepared.source.stop()
        engine.detach(playback.prepared.source.node)
        playback.finished()
    }

    func playPad(_ id: UUID, buffer: AVAudioPCMBuffer, gain: Float, track: UUID?, finished: @escaping @MainActor () -> Void) throws {
        guard let track, let playback = latestPlayback,
              playback.snapshot.project.songs.first(where: { $0.id == playback.snapshot.transport.songId })?
                .tracks.contains(where: { $0.id == track && $0.role.rawValue == "vinhetas" }) == true,
              let source = trackBuses[track]?.padSource else { finished(); return }
        try startPadVoice(id, source: source, buffer: buffer, gain: gain, track: track, finished: finished)
    }
    private func startPadVoice(_ id: UUID, source: JarasPadSource, buffer: AVAudioPCMBuffer, gain: Float, track: UUID?,
                               finished: @escaping @MainActor () -> Void) throws {
        // The running device is already prepared. Starting the pad must not
        // wait for a session check, meter scan or cleanup of unrelated tracks.
        if !engine.isRunning || !deviceSessionActive { try prepareDevice() }
        let token = source.play(buffer, gain: gain)
        guard token != 0 else {
            finished()
            throw NSError(domain: "CatLive.Pads", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Não foi possível iniciar outra voz do pad."])
        }
        padVoices[id] = PadVoice(source: source, token: token)
        padTracks[id] = track; padCompletions[id] = finished
        liveRenderPending = true
        source.reclaimFinishedBuffers()
        startMeterClock()
    }
    func stopPad(_ id: UUID) {
        if librarySamplerFile?.id == id {
            stopLibrarySamplerFile()
            startMeterClock()
            return
        }
        guard let voice = padVoices.removeValue(forKey: id) else { return }
        voice.source.stopVoice(voice.token)
        padTracks[id] = nil
        let finished = padCompletions.removeValue(forKey: id)
        startMeterClock(); finished?()
    }
    func releasePad(_ id: UUID) {
        guard engine.isRunning, let voice = padVoices[id] else { stopPad(id); return }
        voice.source.releaseVoice(voice.token)
        startMeterClock()
    }
    // Rendering owns completion and the exact 10 ms gate release. This UI
    // timer only retires bookkeeping; it cannot interrupt a playing voice.
    func finishReleasedPads() {
        if let playback = librarySamplerFile,
           !playback.prepared.source.playing || playback.prepared.source.sourcePosition >= playback.prepared.duration {
            stopPad(playback.id)
        }
        for (id, voice) in Array(padVoices) where !voice.source.isPlaying(voice.token) { stopPad(id) }
        for bus in trackBuses.values { bus.padSource?.reclaimFinishedBuffers() }
        librarySamplerSource?.reclaimFinishedBuffers()
    }
    func setPadGain(_ id: UUID, gain: Float) {
        if librarySamplerFile?.id == id {
            librarySamplerMix?.outputVolume = gain
            return
        }
        guard let voice = padVoices[id] else { return }
        voice.source.setVoice(voice.token, gain: gain)
    }

    private var transportFadeEndpointReached = false
    private var transportFadeSchedule: (tracks: Set<UUID>, duration: Double, host: UInt64, sample: Double)?
    /// The existing sample-clock envelope lives after the track insert chain.
    /// Schedule it once: UI stalls, automation and meter refreshes cannot step
    /// the ramp or let effect tails escape it.
    func startTransportFade(tracks ids: Set<UUID>, duration: Double) {
        transportFadeEndpointReached = false
        let seconds = duration.isFinite ? min(5, max(1, duration)) : 3
        let manual = engine.isInManualRenderingMode
        transportFadeSchedule = (ids, seconds, manual ? 0 : mach_absolute_time(),
            manual ? Double(engine.manualRenderingSampleTime) : 0)
        for id in ids { if let bus = trackBuses[id] { configureTransportFade(bus, id: id) } }
    }
    private func configureTransportFade(_ bus: TrackBus, id: UUID) {
        guard let fade = transportFadeSchedule, fade.tracks.contains(id) else { return }
        JarasEqualizer.setInputFade(bus.controls, fadeIn: 0, fadeOut: fade.duration,
            fadeInCurve: 0, fadeInSCurve: 0, fadeOutCurve: 0, fadeOutSCurve: 0,
            duration: fade.duration, position: 0, hostTime: fade.host, sampleTime: fade.sample)
    }
    func setTransportFadeGains(_ gains: [UUID: Double]) {
        // Intermediate gains are presentation samples; the audio kernel already
        // owns the continuous envelope. An empty map restores unity immediately.
        guard gains.isEmpty else { transportFadeEndpointReached = gains.values.allSatisfy { $0 <= 0 }; return }
        // After automatic Stop, keep the audio envelope at zero until the next
        // Play. Restoring the fader display must not revive a plugin tail.
        if transportFadeEndpointReached && !transportWasRunning { return }
        clearTransportFade()
    }
    private func clearTransportFade() {
        guard let fade = transportFadeSchedule else { return }
        transportFadeEndpointReached = false; transportFadeSchedule = nil
        for id in fade.tracks { if let bus = trackBuses[id] {
            JarasEqualizer.setInputFade(bus.controls, fadeIn: 0, fadeOut: 0,
                duration: 0, position: 0, hostTime: 0, sampleTime: 0)
        } }
    }
    var armedMIDIRecordingTracks: Set<UUID> = []
    private struct InputMonitor {
        let source: AVAudioSourceNode
        let gate: AVAudioMixerNode
        let input: JarasCaptureRing?
        let firstChannel: Int
        let channels: Int
    }
    private var inputMonitors: [UUID: InputMonitor] = [:]
    func setInputMonitor(_ track: UUID, source: AVAudioSourceNode?, format: AVAudioFormat? = nil, input: JarasCaptureRing? = nil, firstChannel: Int = 0, channels: Int = 2) {
        if inputMonitors[track]?.source === source { return }
        if let old = inputMonitors.removeValue(forKey: track) { engine.detach(old.source); engine.detach(old.gate) }
        if let source, let format {
            guard masterConfigured, outputAllowed else { return }
            let bus = trackBus(for: track)
            let gate = AVAudioMixerNode()
            gate.outputVolume = tracks[track]?.silencesInput == true || soloRoutingOnlyTracks.contains(track) ? 0 : 1
            engine.attach(source); engine.attach(gate)
            engine.connect(source, to: gate, format: format)
            engine.connect(gate, to: bus.mix, fromBus: 0, toBus: availableInputBus(track: track, node: bus.mix), format: format)
            inputMonitors[track] = InputMonitor(source: source, gate: gate, input: input, firstChannel: firstChannel, channels: channels)
            liveRenderPending = true
        }
        refreshGraphRendering()
        if deviceSessionActive { startMeterClock() }
    }
    func hasInputMonitor(_ track: UUID) -> Bool { inputMonitors[track] != nil }
    private var armedInstrumentTracks: Set<UUID> = []
    private var synthPreviews: [SynthPreviewTarget: SynthPreview] = [:]
    /// Piano-roll keys held per track (note → zero-based channel), and the
    /// tracks still rendering their release after the last key went up.
    private var auditionHeld: [UUID: [UInt8: UInt8]] = [:]
    private var auditionTracks: Set<UUID> = []
    private var auditionTail: Task<Void, Never>?
    var hasInstrumentMonitoring: Bool { !armedInstrumentTracks.isEmpty }
    func setArmedInstrumentTracks(_ armed: Set<UUID>) {
        guard armedInstrumentTracks != armed else { return }
        let changed = armedInstrumentTracks.symmetricDifference(armed)
        for id in armedInstrumentTracks.subtracting(armed) { hardwareMIDIRoutes[id]?.sender.releaseLive() }
        armedInstrumentTracks = armed
        #if os(macOS)
        bufferedOutput?.setLiveInstrumentMonitoring(!armed.isEmpty || !synthPreviews.isEmpty || !auditionTracks.isEmpty)
        #endif
        if !armed.isEmpty { instrumentRenderPending = true }
        setGraphRenderEnabled(transportWasRunning || instrumentRenderPending)
        if deviceSessionActive { startMeterClock() }
        #if os(macOS)
        for id in changed { trackBuses[id]?.effects.enableInstrumentMIDI(armed.contains(id)) }
        #endif
    }
    private func setGraphRenderEnabled(_ requested: Bool, keepStandbyForStart: Bool = false) {
        #if os(macOS)
        // PreparedClip sources start against the device's host clock. Keep the
        // device running, but stop pulling silent track/plugin graphs. Legacy
        // multichannel players still need their continuously warmed converter
        // clocks; never suspend those, live input, captures or sounding tails.
        // External processors can generate audio without transport or REC,
        // including a keyboard in their own editor or an effect generator.
        // Their capability is unknown, so retain their existing render policy.
        let enabled = requested || countInToken != nil || instrumentRenderPending || liveRenderPending
            || !synthPreviews.isEmpty || !auditionTracks.isEmpty
            || !inputMonitors.isEmpty || !recordingTaps.isEmpty || hasPadPlayback
            || !effectTails.isEmpty || !boundaryTails.isEmpty || !clockedIdlePlayers.isEmpty
            || !masterEffects.externalNodes.isEmpty
            || trackBuses.values.contains { !$0.effects.externalNodes.isEmpty }
        if !keepStandbyForStart { bufferedOutput?.setStandby(!enabled) }
        bufferedOutput?.setPreparingSeek(seekDestination.usesShortOutputReserve)
        #else
        let enabled = requested || countInToken != nil || deviceSessionActive
        #endif
        guard realtime, renderEnabled != enabled else { return }
        renderEnabled = enabled
        for route in masterRoutes { JarasChannelRouter.setRenderEnabled(route, enabled: enabled) }
        for bus in trackBuses.values {
            for route in bus.hardware { JarasChannelRouter.setRenderEnabled(route, enabled: enabled) }
        }
        for route in timecodeRoutes { JarasChannelRouter.setRenderEnabled(route, enabled: enabled) }
        if metronome != nil { JarasChannelRouter.setRenderEnabled(metronomeRoute, enabled: enabled) }
    }
    private func refreshGraphRendering() {
        setGraphRenderEnabled(transportWasRunning)
    }
    private var groupConnections: [UUID: UUID] = [:]
    private struct SendRoute: Equatable { var tap: TrackSendTap; var channel: TrackSendChannel }
    private var trackConnections: [TrackConnection: SendRoute] = [:]
    private var trackSendDestinations: [TrackConnection: AVAudioMixingDestination] = [:]
    private var tracks: [UUID: Track] = [:]
    // Keep routing connections stable for Undo, but release deleted tracks'
    // processors and model workers once instead of resetting them on every edit.
    private var retiredTrackEffects = Set<UUID>()
    /// nil means every track is eligible; a solo permits its complete subtree and the ancestors that carry its audio.
    private var soloAudibleTracks: Set<UUID>?
    private var soloRoutingOnlyTracks: Set<UUID> = []
    private var clips: [(UUID, AudioClip)] = []
    private var playbackClipIndex = AudioClipPlaybackIndex(clips: [])
    private var missingAudioPaths = Set<String>()
    private var fragmentPlaybackStarts: [UUID: Double] = [:]
    private var clipIndices: [UUID: Int] = [:]
    private var overlapEnvelopes: [UUID: Data] = [:]
    private var clipFragments: [UUID: [UUID]] = [:]
    private var contiguousNext: [UUID: UUID] = [:]
    private var itemContinuations: [UUID: UUID] = [:]
    private var contiguousPrevious: [UUID: UUID] = [:]
    private var contiguousSourceEnd: [UUID: Double] = [:]
    private var fragmentStarts: [UUID: Double] = [:]
    private var trackPeaks: [UUID: JarasMeterBank] = [:]
    private var meters: [UUID: TrackMeterLevel] = [:]
    private var lastTempoEditTime = -Double.infinity
    private struct AutomatedMix {
        var gain: Double?
        var pan: Double?
        var mute: Bool?
        var trim = true
        var baseGain = 1.0
        var basePan = 0.0
    }
    private var automatedMix: [UUID: AutomatedMix] = [:]
    private var automationPlan: [(UUID, TrackAutomation)] = []
    private var automationTransport: TransportState?
    private var automationPlanRevision: UInt64?
    private var automationSong: UUID?
    private var itemAutomationVoiceKeys = Set<VoiceKey>()
    private var automationOverrides: [UUID: [UUID: Double]] = [:]
    private var externalAutomationValues: [String: Double] = [:]
    private var externalAutomationBase: [String: (UUID, String, UInt32, Double)] = [:]
    func overrideAutomation(_ track: UUID?, envelope: UUID, value: Double?) {
        let id = track ?? MultiLoopTrack.masterID
        automationOverrides[id, default: [:]][envelope] = value
    }
    private func automationGain(_ id: UUID, manual: Double) -> Double {
        guard let mix = automatedMix[id], let value = mix.gain else { return manual }
        return mix.trim ? manual * value / max(0.000001, mix.baseGain) : value
    }
    private func automationPosition(_ transport: TransportState) -> Double {
        let head = transport.subPlay.playing ? 1 : 0
        if realtime, transport.playing || transport.subPlay.playing, let anchor = headAudioClock[head] {
            let now = mach_absolute_time()
            return anchor.position + (now >= anchor.host ? AVAudioTime.seconds(forHostTime: now-anchor.host) : -AVAudioTime.seconds(forHostTime: anchor.host-now))
        }
        return transport.subPlay.playing ? transport.subPlay.position : transport.playing ? transport.position : transport.editPosition ?? transport.position
    }
    /// An edit of one processor must not drop the other parameters of the
    /// chain back to their manual values until the next automation update:
    /// parameters driven by an enabled envelope keep their automated value.
    private func automatedFX(_ settings: NativeFXSettings, for id: UUID) -> NativeFXSettings {
        guard let transport = automationTransport, automatedMix[id] != nil,
              let automation = automationPlan.first(where: { $0.0 == id })?.1, automation.enabled else { return settings }
        let position = automationPosition(transport)
        var fx = settings
        for envelope in automation.active where envelope.target.kind == .nativeFX {
            _ = envelope.target.native?.apply(normalized: automationOverrides[id]?[envelope.id] ?? envelope.value(at: position), to: &fx)
        }
        return fx
    }
    private func applyAutomation(_ snapshot: ShowSnapshot, song: Song, revision: UInt64) {
        let masterID = MultiLoopTrack.masterID
        if automationPlanRevision != revision || automationSong != song.id {
            automationSong = song.id
            automationPlan = song.tracks.compactMap { track in track.automation.map { (track.id, $0) } }
            if let automation = snapshot.project.masterAutomation { automationPlan.append((masterID, automation)) }
            automationPlanRevision = revision
        }
        automationTransport = snapshot.transport
        guard !automationPlan.isEmpty || !automatedMix.isEmpty || !externalAutomationBase.isEmpty else { return }
        let position = automationPosition(snapshot.transport)
        var active = Set<UUID>(), externalActive = Set<String>()
        for (id, automation) in automationPlan {
            let target: UUID? = id == masterID ? nil : id
            let baseFX = target.flatMap { tracks[$0]?.fx } ?? (target == nil ? masterFXSettings : nil) ?? NativeFXSettings()
            var fx = baseFX, mix = AutomatedMix(); mix.trim = automation.mode == .trimRead
            if automation.enabled {
                active.insert(id)
                for envelope in automation.active {
                    let value = automationOverrides[id]?[envelope.id] ?? envelope.value(at: position)
                    switch envelope.target.kind {
                    case .volume: mix.gain = TrackEnvelope.gain(value); mix.baseGain = TrackEnvelope.gain(envelope.defaultValue)
                    case .pan: mix.pan = value * 2 - 1; mix.basePan = envelope.defaultValue * 2 - 1
                    case .mute: mix.mute = value >= 0.5
                    case .nativeFX: _ = envelope.target.native?.apply(normalized: value, to: &fx)
                    case .externalFX:
                        #if os(macOS)
                        guard let plugin = envelope.target.plugin, let parameter = envelope.target.parameter,
                              baseFX.externalPlugins?.contains(where: { $0.id == plugin && baseFX.inserted.contains($0.effectKey) }) == true,
                              let node = effects(for: target)?.externalNode(plugin) else { continue }
                        let key = id.uuidString + "/" + envelope.target.key
                        externalActive.insert(key)
                        if externalAutomationBase[key] == nil {
                            let original = JarasVST3.parameters(node, identifier: plugin).first { ($0["id"] as? UInt32) == parameter }?["value"] as? Double
                            if let original { externalAutomationBase[key] = (id, plugin, parameter, original) }
                        }
                        if externalAutomationValues[key] != value {
                            JarasVST3.setParameter(node, identifier: plugin, parameter: parameter, value: value)
                            externalAutomationValues[key] = value
                        }
                        #endif
                    }
                }
            }
            automatedMix[id] = mix
            effects(for: target)?.apply(fx)
            if id == masterID {
                applyMasterGain()
                JarasEqualizer.setInputPan(masterChannelMode, pan: min(1, max(-1, mix.pan.map { mix.trim ? masterPan + $0 - mix.basePan : $0 } ?? masterPan)))
            } else if let track = tracks[id], let bus = trackBuses[id] {
                applyTrackGain(id)
                JarasEqualizer.setInputPan(bus.controls, pan: min(1, max(-1, mix.pan.map { mix.trim ? track.pan + $0 - mix.basePan : $0 } ?? track.pan)))
            }
        }
        for id in Set(automatedMix.keys).subtracting(active) {
            automatedMix[id] = nil
            if id == masterID {
                applyMasterGain(); JarasEqualizer.setInputPan(masterChannelMode, pan: masterPan); masterEffects.apply(masterFXSettings)
            } else if let track = tracks[id], let bus = trackBuses[id] {
                applyTrackGain(id); JarasEqualizer.setInputPan(bus.controls, pan: track.pan); bus.effects.apply(track.fx ?? NativeFXSettings())
            }
        }
        #if os(macOS)
        for key in Set(externalAutomationBase.keys).subtracting(externalActive) {
            if let (id, plugin, parameter, value) = externalAutomationBase.removeValue(forKey: key),
               let node = effects(for: id == masterID ? nil : id)?.externalNode(plugin) {
                JarasVST3.setParameter(node, identifier: plugin, parameter: parameter, value: value)
            }
            externalAutomationValues[key] = nil
        }
        #endif
    }
    /// Take automation is evaluated on its own voice and transport head. A
    /// neighbouring/overlapping item on the same track must never inherit it.
    private func applyItemAutomation(_ transport: TransportState) {
        guard !itemAutomationVoiceKeys.isEmpty else { return }
        for key in itemAutomationVoiceKeys {
            guard var voice = voices[key] else { itemAutomationVoiceKeys.remove(key); continue }
            let position: Double
            if realtime, let anchor = headAudioClock[key.head] {
                let now = mach_absolute_time()
                position = anchor.position + (now >= anchor.host ? AVAudioTime.seconds(forHostTime: now-anchor.host) : -AVAudioTime.seconds(forHostTime: anchor.host-now))
            } else { position = key.head == 0 ? transport.position : key.head == 1 ? transport.subPlay.position : voice.clip.startTime }
            let clip = voice.clip, values = clip.automatedValues(at: min(voice.clip.startTime + voice.clip.duration, position))
            var externalActive = Set<String>()
            #if os(macOS)
            for entry in values.external {
                guard let plugin = entry.target.plugin, let parameter = entry.target.parameter,
                      values.fx.externalPlugins?.contains(where: { $0.id == plugin && values.fx.inserted.contains($0.effectKey) }) == true,
                      let node = voice.effects?.externalNode(plugin) else { continue }
                let id = entry.target.key, value = entry.value
                externalActive.insert(id)
                if voice.automationExternalBase[id] == nil {
                    let original = JarasVST3.parameters(node, identifier: plugin).first { ($0["id"] as? UInt32) == parameter }?["value"] as? Double
                    if let original { voice.automationExternalBase[id] = (plugin, parameter, original) }
                }
                if voice.automationExternalValues[id] != value {
                    JarasVST3.setParameter(node, identifier: plugin, parameter: parameter, value: value)
                    voice.automationExternalValues[id] = value
                }
            }
            #endif
            #if os(macOS)
            for id in Set(voice.automationExternalBase.keys).subtracting(externalActive) {
                if let (plugin, parameter, value) = voice.automationExternalBase.removeValue(forKey: id),
                   let node = voice.effects?.externalNode(plugin) { JarasVST3.setParameter(node, identifier: plugin, parameter: parameter, value: value) }
                voice.automationExternalValues[id] = nil
            }
            #endif
            if values.nativeActive || voice.automationNativeApplied { applyClipFX(values.fx, to: &voice) }
            voice.automationNativeApplied = values.nativeActive
            voice.automationApplied = clip.automation?.enabled == true
            voice.pan = Float(values.pan)
            applyItemGain(voice, gain: values.gain, muted: values.muted)
            setVoice(voice, for: key)
        }
    }
    private func setVoice(_ voice: Voice?, for key: VoiceKey) {
        voices[key] = voice
        if let voice, voice.automationApplied || (voice.clip.automation?.enabled == true && voice.clip.automation?.envelopes.contains(where: \.enabled) == true) {
            if !itemAutomationVoiceKeys.contains(key) { itemAutomationVoiceKeys.insert(key) }
        } else if itemAutomationVoiceKeys.contains(key) { itemAutomationVoiceKeys.remove(key) }
    }
    private func restoreItemAutomation(_ voice: inout Voice) {
        #if os(macOS)
        for (_, (plugin, parameter, value)) in voice.automationExternalBase {
            if let node = voice.effects?.externalNode(plugin) { JarasVST3.setParameter(node, identifier: plugin, parameter: parameter, value: value) }
        }
        #endif
        voice.automationExternalBase.removeAll(); voice.automationExternalValues.removeAll()
        if voice.automationNativeApplied { applyClipFX(voice.clip.fx ?? emptyFX, to: &voice) }
        voice.automationApplied = false; voice.automationNativeApplied = false
    }
    private var revision: UInt64?
    private var songID: UUID?
    private var timecodeTrackID: UUID?
    private var timecodePreviewGain: (value: Double, original: Double)?
    private var lastVideoNoAudio: Bool?
    private var silentVideoFiles = Set<String>()
    // A damaged/disconnected stem must not abort the other players or be
    // reopened on every UI tick. Stop or a project edit permits a fresh retry.
    private var failedPlaybackFiles = Set<String>()
    private var tempo: Double?
    private var preparedSourcesByPlayer: [ObjectIdentifier: JarasPreparedClip] = [:]
    private var preparedSourceEnabled: Bool { realtime && ProcessInfo.processInfo.environment["CATLIVE_PREPARED_SOURCE"] != "0" }
    private var allowsTempoChanges = false
    private var voiceClockAnchors: [ObjectIdentifier: (node: AVAudioTime, player: AVAudioTime)] = [:]
    private var clockedIdlePlayers = Set<ObjectIdentifier>()
    private var programChangeSender: JarasProgramChangeSender?
    private var programChangeSignature = ""
    private var timecodeGenerator: JarasTimecodeGenerator?
    private var timecodeRoutes: [AVAudioUnitEffect] = []
    private var timecodeAnchor: (key: String, position: Double, host: Double)?
    private var masterPan = 0.0
    private var master = 1.0
    private var loopGainState: MultiLoopPlayback?
    private var loopGainPlan = MultiLoopGainPlan()
    private var loopGainPlanKey: (song: UUID, revision: UInt64, rules: [MultiLoopTrack])?
    private var masterMono = false
    private var masterMuted = false
    private var masterSolo = false
    private var lastPosition: [Int: Double] = [:]
    private var headAudioClock: [Int: (position: Double, host: UInt64)] = [:]
    private var headPresentationClocks: [Int: AudioPresentationClock] = [:]
    private var pluginTempoRevision: UInt64?
    private var pluginTempoSong: UUID?
    private var pluginBaseTempo: Double?
    private var pluginBaseMeter: (Int, Int) = (4, 4)
    private var pluginTempoSections: [TimelineTempoSection] = []
    #if os(macOS)
    private var araPlaybackBlocked = Set<UUID>()

    private func configureTrackARA(_ id: UUID, settings: NativeFXSettings, effects: NativeEffectsChain) {
        guard let track = tracks[id], track.kind == .standard, let directory,
              let key = settings.araEffectKeys.first,
              let plugin = settings.externalPlugins?.first(where: { $0.effectKey == key }),
              plugin.usesARA else {
            effects.configureARATimeline(nil)
            return
        }
        let sources = track.clips.filter { $0.muted != true && !$0.isImage && $0.text == nil }
        let receivesTrackAudio = tracks.values.contains {
            ($0.parentTrackID == id && $0.outputPatches.containsDestination(.masterGroup)) ||
                $0.routing?.transmitters.contains(id) == true
        }
        // A track renderer replaces its input with the ARA document. When the
        // document cannot represent another source or an item treatment, keep
        // the mixed input intact while leaving the ARA editor available.
        let trackCompatible = !track.receivesMain && !receivesTrackAudio &&
            track.role.rawValue != "vinhetas" && settings.instrumentKeys.isEmpty &&
            !(settings.externalPlugins ?? []).contains { $0.category.contains("Instrument") && settings.inserted.contains($0.effectKey) }
        let mediaCompatible = sources.allSatisfy {
            $0.audioFile != nil && $0.midi == nil && !$0.isProjectionMedia &&
                ($0.gain ?? 1) == 1 && ($0.normalizationGain ?? 1) == 1 &&
                ($0.pan ?? 0) == 0 && ($0.pitchSemitones ?? 0) == 0 &&
                ($0.fadeIn ?? 0) == 0 && ($0.fadeOut ?? 0) == 0 &&
                ($0.channelMode ?? 0) == 0 && $0.phaseInverted != true &&
                $0.loopLength == nil && $0.elasticPoints?.isEmpty != false &&
                $0.automation?.enabled != true && ($0.fxBypassed == true || $0.fx?.inserted.isEmpty != false)
        }
        let media: [[String: Any]] = sources.compactMap { item in
            guard let file = item.audioFile, !item.isProjectionMedia, item.midi == nil else { return nil }
            return ["id": item.id.uuidString, "name": item.name, "path": file.path,
                    "file": directory.projectMedia(file.path).path, "start": item.startTime,
                    "duration": item.duration, "offset": item.sourceOffset, "rate": item.audioRate]
        }
        let activeSong = latestPlayback?.snapshot.project.songs.first { $0.id == latestPlayback?.snapshot.transport.songId }
        let timing = activeSong?.tempoSections(until: max(1, activeSong?.duration ?? 1)).map {
            ["start": $0.start, "bpm": $0.bpm, "beats": Double($0.beats), "unit": Double($0.unit)]
        } ?? []
        effects.configureARATimeline(["name": track.name, "clips": media, "tempo": timing,
                                      "playbackCompatible": trackCompatible && mediaCompatible] as NSDictionary)
    }
    #endif
    private func updateExternalTransports(song: Song, transport: TransportState, revision: UInt64) {
        if pluginTempoRevision != revision || pluginTempoSong != song.id || pluginBaseTempo != song.bpm ||
            pluginBaseMeter.0 != song.meterBeats || pluginBaseMeter.1 != song.meterUnit {
            pluginTempoSections = song.tempoSections(until: max(1, song.duration))
            pluginTempoRevision = revision; pluginTempoSong = song.id
            pluginBaseTempo = song.bpm; pluginBaseMeter = (song.meterBeats, song.meterUnit)
        }
        let mainHead = transport.playing || !transport.subPlay.playing ? 0 : 1
        func publish(_ chain: NativeEffectsChain, head: Int) {
            guard chain.hasClockedEffects else { return }
            chain.externalTimeline(pluginTempoSections)
            let running = head == 2 ? headAudioClock[2] != nil : (head == 0 ? transport.playing : transport.subPlay.playing)
            let position = running ? (head == 0 ? transport.position : transport.subPlay.position) : transport.editPosition ?? transport.position
            let anchor = headAudioClock[head]
            // Use the same audio epoch as scheduled stems/MIDI, never a UI-tick
            // estimate. The callback advances it even when drawing is delayed.
            let origin = realtime && running ? anchor?.position ?? position : position
            let clock = realtime ? anchor.map { AVAudioTime.seconds(forHostTime: $0.host) } ?? AVAudioTime.seconds(forHostTime: mach_absolute_time()) : Double(engine.manualRenderingSampleTime) / hardwareFormat.sampleRate
            chain.externalTimelineTransport(position: origin, clock: clock, playing: running,
                loopStart: head == 0 && transport.loop.enabled ? transport.loop.start ?? 0 : 0,
                loopEnd: head == 0 && transport.loop.enabled ? transport.loop.end ?? 0 : 0)
        }
        publish(masterEffects, head: mainHead)
        for (id, bus) in trackBuses {
            publish(bus.effects, head: mainHead)
            #if os(macOS)
            if bus.effects.hasARATimeline {
                let scoped = song.playbackScope(transport, head: mainHead) != PlaybackScope() ||
                    transport.exclusivePlaybackRegionId != nil || transport.subExclusivePlaybackRegionId != nil
                let singleHead = !(transport.playing && transport.subPlay.playing) && !scoped
                let monitored = inputMonitors[id] != nil && tracks[id]?.silencesInput != true
                bus.effects.allowARAPlayback(singleHead && !monitored && !araPlaybackBlocked.contains(id))
            }
            #endif
        }
        for (key, voice) in voices { if let effects = voice.effects { publish(effects, head: key.head) } }
        for (key, voice) in midiTakeVoices { publish(voice.effects, head: key.head) }
    }

    /// Position scheduled at the output, expressed at the UI sample epoch.
    /// The transport is ahead while players fill their processing latency.
    func presentationPosition(head: Int, sampledAt: Double) -> Double? {
        guard realtime, let clock = headPresentationClocks[head] else { return nil }
        // The prepared head can reach the output before the next transport
        // update promotes it. A canceled jump disappears with preparedJump.
        let pendingJump = head == 0 ? preparedJump.map {
            AudioPresentationClock.Anchor(position: $0.destination, hostTime: AVAudioTime.seconds(forHostTime: $0.host))
        } : nil
        return clock.position(at: presentationHostTime(sampledAt: sampledAt), pendingJump: pendingJump)
    }
    private func presentationHostTime(sampledAt: Double) -> Double {
        AVAudioTime.seconds(forHostTime: mach_absolute_time()) - (ProcessInfo.processInfo.systemUptime - sampledAt)
    }
    private func setHeadAudioClock(_ anchor: (position: Double, host: UInt64)?, head: Int) {
        headAudioClock[head] = anchor
        headPresentationClocks[head] = anchor.map {
            AudioPresentationClock(position: $0.position, hostTime: AVAudioTime.seconds(forHostTime: $0.host))
        }
    }
    private func audioHostTime(position: Double, head: Int) -> UInt64? {
        guard let anchor = headAudioClock[head] else { return nil }
        let delta = position - anchor.position
        let ticks = AVAudioTime.hostTime(forSeconds: abs(delta))
        return delta >= 0 ? anchor.host + ticks : anchor.host - min(anchor.host, ticks)
    }
    private func nodeSampleTime(host: UInt64, anchor: AVAudioTime?) -> AVAudioFramePosition? {
        guard let anchor, anchor.isSampleTimeValid, anchor.sampleRate > 0 else { return nil }
        if let clock = manualHardwareRenderTime, !anchor.isHostTimeValid {
            let elapsed = host >= clock.hostTime ? AVAudioTime.seconds(forHostTime: host - clock.hostTime) : -AVAudioTime.seconds(forHostTime: clock.hostTime - host)
            return AVAudioFramePosition(((Double(clock.sampleTime) / clock.sampleRate + elapsed) * anchor.sampleRate).rounded())
        }
        guard anchor.isHostTimeValid else { return nil }
        let elapsed = host >= anchor.hostTime ? AVAudioTime.seconds(forHostTime: host - anchor.hostTime) : -AVAudioTime.seconds(forHostTime: anchor.hostTime - host)
        return anchor.sampleTime + AVAudioFramePosition((elapsed * anchor.sampleRate / (anchor.audioTimeStamp.mRateScalar > 0 ? anchor.audioTimeStamp.mRateScalar : 1)).rounded())
    }
    private func configureStretch(_ voice: Voice, rate: Double, pitch: Float) {
        if let source = voice.prepared { source.setRate(rate, pitch: Double(pitch) / 100) }
        else if let stretch = voice.stretch, let clock = voice.rateClock {
            configureStretch(stretch, clock: clock, rate: rate, pitch: pitch)
        }
    }
    private func configureStretch(_ stretch: AVAudioUnitTimePitch, clock: AVAudioUnitVarispeed, rate: Double, pitch: Float) {
        let rate = Float(rate)
        // TimePitch rounds fractional rates to its analysis hop: 61/60 can
        // render as 521/512, accumulating ~54 ms/min against the sample clock.
        // Use an exact binary-fraction stretch and resample the remainder.
        // Keep already-exact ratios (1, 1.25, 1.5, 2...) unchanged. Compensate
        // resampling's pitch, using small corrections within the pitch range.
        let quantum = pow(Float(2), floor(log2(rate)) - 3)
        var coarseRate = (rate / quantum).rounded() * quantum
        // A rapid drag can alternate around a quantisation boundary on every
        // UI tick. Keep the existing exact coarse ratio within a small band
        // and let Varispeed supply the remainder. This avoids repeatedly
        // reconfiguring TimePitch's analysis hop without delaying BPM edits or
        // changing their exact source-clock ratio.
        let existing = stretch.rate
        if realtime, transportWasRunning, existing > 0 {
            let ratio = rate / existing
            let compensatedPitch = pitch - 1200 * log2(ratio)
            if ratio >= 0.91, ratio <= 1.10, abs(compensatedPitch) <= 2400 {
                coarseRate = existing
            }
        }
        var remainder = rate / coarseRate
        var tuning = pitch - 1200 * log2(remainder)
        if tuning > 2400 { coarseRate -= quantum }
        if tuning < -2400 { coarseRate += quantum }
        coarseRate = min(32, max(1.0/32, coarseRate))
        remainder = rate / coarseRate
        tuning = pitch - 1200 * log2(remainder)
        if existing != coarseRate { stretch.rate = coarseRate }
        if stretch.pitch != tuning { stretch.pitch = tuning }
        if clock.rate != remainder { clock.rate = remainder }
        if stretch.bypass { stretch.bypass = false }
    }
    private var lastUpdate = ProcessInfo.processInfo.systemUptime
    private var lastMeterUpdate = 0.0
    private var meterTimer: Timer?
    private var meterTimerActive = false
    private let realtime: Bool
    private let pauseForRoutingChanges: Bool
    private struct VoiceKey: Hashable { let clip: UUID; let head: Int }
    private struct Voice {
        let player: SourcePlayer
        let gain: AVAudioUnitEffect
        let stretch: AVAudioUnitTimePitch?
        let rateClock: AVAudioUnitVarispeed?
        var pitch: Float
        let usesStretch: Bool
        let track: UUID
        var clip: AudioClip
        var file: AVAudioFile
        var effects: NativeEffectsChain?
        var scheduledUntil = 0.0
        var scheduledOnset: AVAudioTime?
        var scheduledProcessingDelay = 0.0
        var scheduledSourceStart: AVAudioFramePosition = 0
        var scheduledSourceEnd: AVAudioFramePosition = 0
        var continuousSource = false
        var mixInputBus: AVAudioNodeBus = 0
        var prepared: JarasPreparedClip?
        var preparedMix: AVAudioMixerNode?
        var preparedFormat: AVAudioFormat?
        var needsPreparedMixerReset = false
        var processingFormat: AVAudioFormat {
            if let preparedFormat { return preparedFormat }
            return file.processingFormat
        }
        var volume: Float {
            get { player.volume }
            nonmutating set {
                player.volume = newValue
                preparedMix?.outputVolume = newValue
            }
        }
        var pan: Float {
            get { player.pan }
            nonmutating set {
                player.pan = newValue
                preparedMix?.pan = newValue
            }
        }
        func stopSource(silenceOutput: Bool = true, resetPreparedMixer: Bool = true) {
            player.stop()
            if prepared != nil && silenceOutput { JarasVoiceGain.setStartHostTime(gain, hostTime: UInt64.max) }
            prepared?.stop()
            if resetPreparedMixer { preparedMix?.reset() }
        }
        mutating func resetPreparedMixerIfNeeded() {
            guard needsPreparedMixerReset else { return }
            preparedMix?.reset()
            needsPreparedMixerReset = false
        }
        var effectsInput: AVAudioNode {
            if let preparedMix { return preparedMix }
            if usesStretch, let rateClock { return rateClock }
            return player.requiredNode
        }
        var automationApplied = false
        var automationNativeApplied = false
        var automationExternalBase: [String: (String, UInt32, Double)] = [:]
        var automationExternalValues: [String: Double] = [:]
    }
    private func sourcePositionAtRenderClock(_ voice: Voice, protectingOnsetFor leadTime: Double = 0) -> Double? {
        if let source = voice.prepared, let onset = voice.scheduledOnset, onset.isHostTimeValid {
            let now = mach_absolute_time() + AVAudioTime.hostTime(forSeconds: max(0, leadTime))
            return now >= onset.hostTime ? source.sourcePosition : nil
        }
        guard let onset = voice.scheduledOnset, let node = voice.player.lastRenderTime,
              node.isSampleTimeValid,
              let clock = voice.player.playerTime(forNodeTime: node) else { return nil }
        let first: AVAudioFramePosition
        if onset.isSampleTimeValid { first = onset.sampleTime }
        else if onset.isHostTimeValid, let sample = nodeSampleTime(host: onset.hostTime, anchor: node) {
            first = clock.sampleTime + sample - node.sampleTime
        } else { return nil }
        let lead = AVAudioFramePosition((leadTime * clock.sampleRate).rounded(.up))
        guard clock.sampleTime + lead >= first else { return nil }
        return Double(voice.scheduledSourceStart + max(0, clock.sampleTime - first)) / voice.file.processingFormat.sampleRate
    }
    init(engine: AVAudioEngine, realtime: Bool = true, mobileOutput: JarasMobileAudioOutput? = nil, auxiliarySelectedHardware: Bool = false, pauseForRoutingChanges: Bool? = nil) {
        self.auxiliarySelectedHardware = auxiliarySelectedHardware
        self.realtime = realtime
        #if os(macOS)
        // Hardware playback uses the preallocated PCM ring by default. Keep an
        // explicit diagnostic opt-out; manual/offline engines retain their clock.
        if realtime, !engine.isInManualRenderingMode,
           engine === AudioDeviceSettings.shared.engine || auxiliarySelectedHardware,
           ProcessInfo.processInfo.environment["CATLIVE_BUFFERED_MAC_AUDIO"] != "0" {
            let graph = AVAudioEngine()
            self.engine = graph
            bufferedOutput = JarasBufferedAudioOutput(engine: graph, hardwareEngine: engine)
        } else { self.engine = engine; bufferedOutput = nil }
        if #available(macOS 13, *) { self.pauseForRoutingChanges = pauseForRoutingChanges ?? false }
        else { self.pauseForRoutingChanges = pauseForRoutingChanges ?? true }
        #else
        self.engine = engine
        self.pauseForRoutingChanges = pauseForRoutingChanges ?? false
        #endif
        self.mobileOutput = mobileOutput
        self.preparedTiming = JarasPreparedClipTiming(engine: self.engine)
        #if os(iOS)
        if mobileOutput == nil, realtime, engine === AudioDeviceSettings.shared.engine {
            self.mobileOutput = JarasMobileAudioOutput(engine: engine)
        }
        #endif
        #if os(macOS)
        if bufferedOutput != nil {
            let center = NSWorkspace.shared.notificationCenter
            for (name, mounted) in [(NSWorkspace.didUnmountNotification, false), (NSWorkspace.didMountNotification, true)] {
                projectVolumeObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] event in
                    guard let volume = event.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
                    Task { @MainActor [weak self] in self?.projectVolumeChanged(volume, mounted: mounted) }
                })
            }
        }
        #endif
        if realtime {
            configurationObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
                Task { @MainActor [weak self] in self?.scheduleDeviceRecovery() }
            }
        }
    }
    deinit {
        #if os(macOS)
        for observer in projectVolumeObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        mediaReservationTask?.cancel()
        #endif
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        deviceRecovery?.cancel()
        if let deviceActivity { ProcessInfo.processInfo.endActivity(deviceActivity) }
    }
    private var outputFormatChanged: Bool {
        guard let previous = preparedOutputFormat else { return true }
        #if os(macOS)
        // Some HAL drivers keep the engine running when another client changes
        // the physical clock. AVAudioEngine's cached format is not sufficient.
        let deviceRate = bufferedOutput?.configuredHardwareSampleRate ?? previous.sampleRate
        if usesSelectedHardware, let rate = AudioDeviceSettings.shared.currentOutputSampleRate,
           abs(deviceRate - rate) > 0.5 { return true }
        if let bufferedOutput {
            let current = bufferedOutput.hardwareEngine.outputNode.outputFormat(forBus: 0)
            return bufferedOutput.configuredHardwareSampleRate != current.sampleRate ||
                bufferedOutput.configuredHardwareChannels != current.channelCount
        }
        #endif
        #if os(iOS)
        if mobileOutput != nil {
            let session = AVAudioSession.sharedInstance()
            return previous.sampleRate != session.sampleRate || previous.channelCount != session.outputNumberOfChannels
        }
        #endif
        let current = engine.isInManualRenderingMode ? engine.manualRenderingFormat : engine.outputNode.outputFormat(forBus: 0)
        return previous.sampleRate != current.sampleRate || previous.channelCount != current.channelCount
    }
    private func scheduleDeviceRecovery() {
        #if os(macOS)
        // Connecting a stopped cold graph can emit configuration changes.
        // Its missing output clock is intentional until the batch is complete;
        // rebuilding here cancels preparation and leaves the first Play cold.
        // The final start still validates the selected device and its format.
        if preparationGraphGeneration != nil && !renderEnabled { return }
        #endif
        #if os(iOS)
        // This graph is driven by our hardware adapter. Manual graph changes
        // aren't hardware changes; AVAudioSession owns the single recovery path.
        if mobileOutput != nil { return }
        // Session recovery owns a gated engine. A second engine notification
        // must not stop it synchronously while its HAL worker is suspended.
        guard !AudioDeviceSettings.shared.localSessionReconfiguring else { return }
        #endif
        #if os(macOS)
        if usesSelectedHardware && !AudioDeviceSettings.shared.outputDeviceIsBound {
            engine.mainMixerNode.outputVolume = 0
            stopEngine()
        }
        #endif
        guard deviceSessionActive, realtime else { return }
        if outputFormatChanged {
            // Gate the old-rate graph during the coalesced control-thread rebuild.
            // No format preparation or allocation belongs to the render callback.
            engine.mainMixerNode.outputVolume = 0
            stopEngine()
        }
        deviceRecovery?.cancel()
        guard outputAllowed else { deviceRecovery = nil; stop(); stopEngine(); return }
        // Core Audio may finish the output format change after CurrentDevice is
        // set. Coalesce that notification and the settings callback into one rebuild.
        deviceRecovery = Task { @MainActor [weak self] in
            #if os(iOS)
            let settlingTime: UInt64 = 150_000_000
            #else
            let settlingTime: UInt64 = 30_000_000
            #endif
            do { try await Task.sleep(nanoseconds: settlingTime) } catch { return }
            guard let self, self.deviceSessionActive else { return }
            self.deviceRecovery = nil
            #if os(macOS)
            // A notification queued before the batch began can settle later.
            if self.preparationGraphGeneration != nil && !self.renderEnabled { return }
            #endif
            do {
                #if os(macOS)
                if self.usesSelectedHardware { try self.requireSelectedOutput() }
                #endif
                self.engine.mainMixerNode.outputVolume = self.licenseAllowed && self.outputAllowed ? 1 : 0
                guard !self.outputIsRunning || self.outputFormatChanged else { return }
                try self.reconfigureDevice()
            } catch {
                #if os(macOS)
                if self.usesSelectedHardware && !AudioDeviceSettings.shared.outputDeviceIsBound {
                    self.stop(); self.stopEngine(); self.onOutputDisconnected?()
                }
                #endif
                self.onError(error)
            }
        }
    }
    /// Reconnect the output and resume both heads from the current transport.
    /// Same-format switches retain plugin instances and their open native editors.
    func reconfigureDevice() throws {
        guard deviceSessionActive || directory != nil, outputAllowed else { return }
        #if os(macOS)
        if usesSelectedHardware { try requireSelectedOutput() }
        #endif
        let previous = latestPlayback
        let rebuild = !masterConfigured || outputFormatChanged
        if rebuild { beforeAudioGraphReset() }
        defer { if rebuild { afterAudioGraphReset() } }
        stop(); stopEngine()
        discardNativeMeterPeaks()
        if rebuild {
            configureGraph(directory: directory, prepareMaster: false)
            try configureMaster()
        }
        else { engine.mainMixerNode.outputVolume = licenseAllowed && outputAllowed ? 1 : 0
            preparedOutputFormat = try JarasAudioOutputConnection.connect(engine)
        }
        if let prepareAfterDeviceChange { try prepareAfterDeviceChange() }
        else if let previous { try update(previous.snapshot, revision: previous.revision) }
        if realtime { try prepareDevice() }
    }
    /// Plan a large file session before building its graph. Most source files
    /// then keep their native clock; one final conversion follows the selected
    /// output device. Media and the hardware's sample-rate setting are retained.
    func openPreparedProject(directory: URL, project: Project, unreadableAudioPaths: Set<String> = []) async throws {
        var preferredRate: Double?
        #if os(macOS)
        if bufferedOutput != nil {
            var uses: [String: Int] = [:]
            for song in project.songs {
                for track in song.tracks {
                    for clip in track.clips where !clip.isImage {
                        guard let path = clip.audioFile?.path, !unreadableAudioPaths.contains(path) else { continue }
                        uses[path, default: 0] += 1
                    }
                }
            }
            let mediaCount = uses.values.reduce(0, +)
            if mediaCount >= 256 {
                preferredRate = try await AudioFileRead.prepare { [uses] cancelled in
                    var counts: [Double: Int] = [:]
                    for (path, count) in uses {
                        if cancelled() { throw CancellationError() }
                        // This pass reads headers only. Playback/recovery owns
                        // reporting missing or unsupported media to the user.
                        try? autoreleasepool {
                            let file = try AVAudioFile(forReading: directory.projectMedia(path))
                            let rate = file.processingFormat.sampleRate
                            if rate.isFinite && rate >= 8000 && rate <= 192000 { counts[rate, default: 0] += count }
                        }
                    }
                    // Mixed full-band material must never inherit a speech-
                    // quality clock from a majority of low-rate source files.
                    guard let choice = counts.max(by: { $0.value < $1.value }), choice.key >= 44100,
                          choice.value * 4 >= mediaCount * 3 else { return nil }
                    return choice.key
                }
            }
        }
        #endif
        try Task.checkCancellation()
        open(directory: directory, processingSampleRate: preferredRate)
    }
    func open(directory: URL, processingSampleRate: Double? = nil) {
        #if os(iOS)
        guard mobileHardwareStop == nil else {
            onError(ProjectError.invalid(JarasLocalization.string("Audio device is unavailable. Reconnect it or choose an output in Settings.")))
            return
        }
        #endif
        deviceRecovery?.cancel(); deviceRecovery = nil
        #if os(macOS)
        bufferedOutput?.preferredProcessingSampleRate = processingSampleRate ?? 0
        #endif
        configureGraph(directory: directory, resetProject: true)
    }
    func setMissingAudioPaths(_ paths: Set<String>) { missingAudioPaths = paths }
    private func configureGraph(directory: URL?, resetProject: Bool = false, prepareMaster: Bool = true) {
        preparedTiming.setMediaTransportIdle(false)
        #if os(macOS)
        cancelMediaReservations()
        if resetProject || self.directory != directory { disconnectedProjectVolume = nil }
        #endif
        advanceMediaPreparationGeneration()
        #if os(iOS)
        // Stop RemoteIO before replacing the graph it renders into. Otherwise
        // the old callback can pull from an engine while its nodes are detached.
        mobileOutput?.stop()
        #endif
        stopEngine()
        cancelDestinationPreparations()
        readySourcePreparations.removeAll()
        // These silent voices can still have a worker inside prepareURL. Drop
        // their graph connections without touching the worker's decoder state.
        for reserved in subplayReserved.values {
            for voice in reserved { detach(voice, reservedForPreparation: true) }
        }
        subplayReserved.removeAll()
        drainDeletedVoices()
        for id in Array(recordingTaps.keys) { detachOutputCapture(id) }
        stopLibrarySamplerFile()
        for id in Array(padVoices.keys) { stopPad(id) }
        stop()
        discardIdleVoices()
        if let generator = timecodeGenerator { engine.detach(generator.node) }
        for route in timecodeRoutes { engine.detach(route) }
        timecodeGenerator = nil; timecodeRoutes = []; timecodeAnchor = nil
        appliedRoutes.removeAll()
        // A project swap rebuilds the graph before it is warmed again by update.
        stopEngine()
        discardMIDITakeVoices()
        discardNativeMeterPeaks()
        instrumentGeneration = UUID(); instrumentRequests.removeAll(); instrumentNames.removeAll()

for sampler in samplers.values { engine.detach(sampler.node) }; samplers.removeAll()

        detachClickTrack()
        clickSample = nil; clickSoundPath = nil
        for monitor in inputMonitors.values { engine.detach(monitor.source); engine.detach(monitor.gate) }; inputMonitors.removeAll()
        for bus in trackBuses.values {
            #if os(macOS)
            if resetProject { bus.effects.releaseExternal() }
            #endif
            if let source = bus.padSource { engine.detach(source.node) }
            engine.detach(bus.silence); engine.detach(bus.mix); engine.detach(bus.processedMix); engine.detach(bus.masterSend); engine.detach(bus.groupSend); engine.detach(bus.internalSend)
            if let send = bus.preFXSend { engine.detach(send) }
            if let send = bus.preFaderSend { engine.detach(send) }
            if let sidechain = bus.sidechain { engine.detach(sidechain) }
            engine.detach(bus.controls); for route in bus.hardware { engine.detach(route) }; bus.effects.detach(from: engine)
        }
        #if os(macOS)
        for branches in trackInputBranches.values {
            for branch in branches { engine.detach(branch) }
        }
        trackInputBranches.removeAll()
        #endif
        for node in logicalPatchSelectors.values { engine.detach(node) }
        logicalPatchSelectors.removeAll()
        trackBuses.removeAll(); groupConnections.removeAll(); retiredTrackEffects.removeAll()
        #if os(iOS)
        mobileTrackGraphNeedsRestart = false
        #endif
        metronomeSoundPreparation?.cancel(); metronomeSoundPreparation = nil; metronomeSoundLoadingRevision = nil
        metronomePreparationKey = nil
        if let metronome { engine.detach(metronome.node); engine.detach(metronomeRoute) }; metronome = nil; metronomeSoundRevision = nil; metronomeTiming = []
        if masterConfigured {
            #if os(macOS)
            if resetProject { masterEffects.releaseExternal() }
            #endif
            if let librarySamplerSource { engine.detach(librarySamplerSource.node) }
            if let librarySamplerMix { engine.detach(librarySamplerMix) }
            librarySamplerSource = nil
            librarySamplerMix = nil
            for route in masterRoutes { engine.detach(route) }
            masterEffects.detach(from: engine); engine.detach(masterGain); engine.detach(masterChannelMode); engine.detach(masterBus)
            masterConfigured = false
        }
        self.directory = directory; latestPlayback = nil; automationPlanRevision = nil; automationPlan.removeAll(); automatedMix.removeAll(); automationOverrides.removeAll(); externalAutomationValues.removeAll(); externalAutomationBase.removeAll(); files.removeAll(); silentVideoFiles.removeAll(); timecodePreviewGain = nil; preparedOnsets.removeAll(); onsetPreparationKey = nil; pitchClipRevision = nil; pitchParts.removeAll(); clipPitches.removeAll(); clipFragments.removeAll(); fragmentStarts.removeAll(); trackPeaks.removeAll(); trackConnections.removeAll(); trackSendDestinations.removeAll(); revision = nil; songID = nil; tempo = nil; subPlayPromotion = 0; sectionJumpSerial = 0
        loopGainState = nil; loopGainPlan = MultiLoopGainPlan(); loopGainPlanKey = nil
        if resetProject { clearProjectState() }
        if prepareMaster && outputAllowed {
            do { try configureMaster() }
            catch { onError(error) }
        }
        if realtime && prepareMaster {
            AudioDeviceSettings.shared.deviceChanged = { [weak self] in
                self?.scheduleDeviceRecovery()
            }
        }
    }
    /// A new document owns no item, MIDI target, editor analysis or media
    /// decision from the previous one. Device format rebuilds intentionally
    /// retain those same-project values and do not call this reset.
    private func clearProjectState() {
        #if os(macOS)
        bufferedOutput?.setPlaybackSourceCount(0)
        #endif
        transportFadeSchedule = nil; transportFadeEndpointReached = false
        tracks.removeAll(); soloAudibleTracks = nil
        clips.removeAll(); playbackClipIndex = AudioClipPlaybackIndex(clips: [])
        missingAudioPaths.removeAll(); fragmentPlaybackStarts.removeAll(); clipIndices.removeAll()
        contiguousNext.removeAll(); contiguousPrevious.removeAll(); contiguousSourceEnd.removeAll(); itemContinuations.removeAll()
        analysisEffects.removeAll(); armedMIDIRecordingTracks.removeAll(); armedInstrumentTracks.removeAll()
        synthPreviews.removeAll()
        auditionHeld.removeAll(); auditionTracks.removeAll(); auditionTail?.cancel(); auditionTail = nil
        #if os(macOS)
        bufferedOutput?.setLiveInstrumentMonitoring(false)
        #endif
        instrumentRenderPending = false; liveRenderPending = false; setGraphRenderEnabled(false)
        hardwareMIDIRoutes.removeAll(); hardwareMIDIPlans.removeAll(); hardwareMIDIValues.removeAll()
        midiPlans.removeAll(); appliedSharedMIDIValues.removeAll(); sharedMIDIIsolation = nil; midiPlanRevision = nil; midiPlanSong = nil; midiTakeCacheTick = 0
        automationSong = nil; itemAutomationVoiceKeys.removeAll(); voiceClockAnchors.removeAll()
        allowsTempoChanges = false; lastTempoEditTime = -.infinity
        timecodeTrackID = nil; timecodePhaseInverted = false; lastVideoNoAudio = nil
        metronomeMarkers = nil; metronomeBPM = nil; metronomeMeter.removeAll(); metronomeSounds = (Data(), Data())
        master = 1; masterPan = 0; masterMono = false; masterMuted = false; masterSolo = false
        masterFXSettings = NativeFXSettings(); masterPatches = [.stereo]
        // These detached units belong to the project, unlike the hardware
        // engine/session. Recreate them so native tails, analysis buffers and
        // external-plugin references cannot survive a document switch.
        masterBus = AVAudioMixerNode(); masterEffects = NativeEffectsChain()
        masterChannelMode = JarasEqualizer.makeNode(); masterGain = AVAudioUnitEQ(numberOfBands: 0)
        mainCaptureTapInstalled = false
        masterRoutes = [JarasChannelRouter.makeNode()]
        masterMeter.peakHold.clear()
        for meter in meters.values { meter.peakHold.clear() }
        meters.removeAll(); preparedOutputFormat = nil
        lastUpdate = ProcessInfo.processInfo.systemUptime; lastMeterUpdate = 0
    }
    #if os(macOS)
    private var trackInputBranches: [ObjectIdentifier: [AVAudioMixerNode]] = [:]
    #endif
    /// Expanding a mixer with hundreds of input buses repeatedly recompiles
    /// its formats on Core Audio. Small unity-gain branches bound that work
    /// when adding tracks, without pausing the device or existing sources.
    private func connectTrackBusInput(_ source: AVAudioNode, to mixer: AVAudioMixerNode, format: AVAudioFormat) {
        #if os(macOS)
        let key = ObjectIdentifier(mixer)
        let destination: AVAudioMixerNode
        let port: AVAudioNodeBus
        if let branch = trackInputBranches[key]?.last, branch.nextAvailableInputBus < 16 {
            destination = branch
            port = branch.nextAvailableInputBus
        } else {
            let branch = AVAudioMixerNode()
            engine.attach(branch)
            // The caller has already connected the complete source path.
            // A live engine drops connections between two empty mixers, so
            // establish the input before connecting this new branch's output.
            engine.connect(source, to: branch, fromBus: 0, toBus: 0, format: format)
            engine.connect(branch, to: mixer, fromBus: 0, toBus: mixer.nextAvailableInputBus, format: format)
            trackInputBranches[key, default: []].append(branch)
            return
        }
        engine.connect(source, to: destination, fromBus: 0, toBus: port, format: format)
        #else
        engine.connect(source, to: mixer, fromBus: 0, toBus: mixer.nextAvailableInputBus, format: format)
        #endif
    }
    private func trackBus(for id: UUID) -> TrackBus {
        if let bus = trackBuses[id] { return bus }
        let parent = tracks[id].flatMap { track -> UUID? in
            guard track.outputPatches.containsDestination(.masterGroup), let parent = track.parentTrackID,
                  parent != id, tracks[parent] != nil else { return nil }
            return parent
        }
        let parentBus = parent.map { trackBus(for: $0) }
        #if os(iOS)
        // RemoteIO can keep pulling the old manual render graph after tracks
        // are attached to a running iOS engine. Its output clock advances, but
        // the new source paths never render. Reallocate only at a silent stop.
        if realtime, mobileOutput != nil, engine.isRunning { mobileTrackGraphNeedsRestart = true }
        #endif
        let format = AVAudioFormat(standardFormatWithSampleRate: hardwareFormat.sampleRate, channels: 2)!
        var bus = TrackBus(format: format)
        engine.attach(bus.silence); engine.attach(bus.mix); engine.attach(bus.processedMix); engine.attach(bus.masterSend); engine.attach(bus.groupSend)
        engine.attach(bus.controls); engine.attach(bus.internalSend)
        for route in bus.hardware {
            JarasChannelRouter.setRenderEnabled(route, enabled: !realtime || renderEnabled)
            engine.attach(route)
            #if !os(macOS)
            connectTrackBusInput(route, to: engine.mainMixerNode, format: hardwareFormat)
            #endif
        }
        #if !os(macOS)
        connectTrackBusInput(bus.masterSend, to: masterBus, format: format)
        #endif
        // The permanent Master send keeps this source graph clocked. Group
        // and internal sends acquire an output in connectTrackRouting
        // when first routed, so unused branches need no silent mixer render.
        for send in [bus.groupSend, bus.internalSend] {
            #if !os(macOS)
            if send === bus.groupSend, let parentBus {
                // A newly attached fanout needs its group destination before
                // the controls are connected below. Adding that output only
                // afterwards can leave the new branch silent on a live graph.
                engine.connect(send, to: parentBus.mix, fromBus: 0,
                               toBus: parentBus.mix.nextAvailableInputBus, format: format)
                continue
            }
            #endif
            do {
                // An unconnected mixer defaults to 44.1 kHz. Prepare its output
                // now so first use at another rate preserves the live input.
                try send.auAudioUnit.outputBusses[0].setFormat(format)
            } catch {
                // Keep the established clocked path if the device rejects
                // preparing a disconnected mixer while its graph is running.
                #if os(macOS)
                let destination = send === bus.groupSend ? (parentBus?.mix ?? masterBus) : masterBus
                #else
                let destination = masterBus
                #endif
                engine.connect(send, to: destination, fromBus: 0, toBus: destination.nextAvailableInputBus, format: format)
            }
        }
        bus.internalSend.outputVolume = 0
        let destinations = [AVAudioConnectionPoint(node: bus.masterSend, bus: 0), AVAudioConnectionPoint(node: bus.groupSend, bus: 0), AVAudioConnectionPoint(node: bus.internalSend, bus: 0)] + bus.hardware.map { AVAudioConnectionPoint(node: $0, bus: 0) }
        engine.connect(bus.processedMix, to: bus.controls, format: format)
        bus.effects.mediaDirectory = directory
        // Terminate the silent FX clock branch at Main. Rejoining processedMix
        // here gives Core Audio two paths through every track in a send chain.
        // A diagonal Matrix Patch then multiplies the paths at each hop.
        bus.effects.attach(to: engine, input: bus.mix, format: format,
                           destinations: [AVAudioConnectionPoint(node: bus.processedMix, bus: 0)],
                           clockDestination: bus.masterSend)
        engine.connect(bus.silence, to: bus.mix, fromBus: 0, toBus: 0, format: format)
        if tracks[id]?.role.rawValue == "vinhetas" {
            let source = JarasPadSource(format: format)
            engine.attach(source.node)
            engine.connect(source.node, to: bus.mix, fromBus: 0, toBus: bus.mix.nextAvailableInputBus, format: format)
            bus.padSource = source
        }
        // Build the upstream path before its fanout. On an already running
        // AVAudioEngine, installing the splitter before it has an input leaves
        // newly added tracks unclocked (including their native Click source).
        engine.connect(bus.controls, to: destinations, fromBus: 0, format: format)
        #if os(macOS)
        // New summing branches must receive a complete upstream path. If the
        // sends and the branch are both empty when connected, Core Audio drops
        // their pending edges while running; later tracks then reuse bus zero
        // and never reach Master. Existing sounding tracks stay connected.
        for route in bus.hardware { connectTrackBusInput(route, to: engine.mainMixerNode, format: hardwareFormat) }
        connectTrackBusInput(bus.masterSend, to: masterBus, format: format)
        if let parentBus, engine.outputConnectionPoints(for: bus.groupSend, outputBus: 0).isEmpty {
            connectTrackBusInput(bus.groupSend, to: parentBus.mix, format: format)
        }
        #endif
        let effects = tracks[id]?.fx ?? NativeFXSettings()
        #if os(macOS)
        configureTrackARA(id, settings: effects, effects: bus.effects)
        #endif
        bus.effects.apply(effects)
        configureTransportFade(bus, id: id)
        #if os(macOS)
        bus.effects.enableInstrumentMIDI(armedInstrumentTracks.contains(id))
        #endif
        bus.effects.observe(analysisEffects[id.uuidString] ?? [])
        bus.masterSend.outputVolume = 0; bus.groupSend.outputVolume = 0
        JarasEqualizer.setOutputMeteringEnabled(bus.controls, enabled: trackPeaks[id] != nil)
        trackBuses[id] = bus
        if let parent { groupConnections[id] = parent }
        return bus
    }
    private var hardwareFormat: AVAudioFormat {
        // Every node in a prepared graph uses the same validated format. HAL
        // can change underneath us between calls; only device recovery reads
        // a fresh hardware snapshot and rebuilds the graph for it.
        preparedOutputFormat!
    }
    private func connectTrackRouting() {
        let groups = Dictionary(uniqueKeysWithValues: tracks.values.compactMap { row -> (UUID, UUID)? in
            guard row.outputPatches.containsDestination(.masterGroup), let parent = row.parentTrackID,
                  trackBuses[row.id] != nil, trackBuses[parent] != nil else { return nil }
            return (row.id, parent)
        })
        let changedGroups = trackBuses.keys.filter { groups[$0] != groupConnections[$0] }
        var next: Set<TrackConnection> = []
        for row in tracks.values {
            for destination in row.routing?.transmitters.compactMap({ $0 }) ?? [] { next.insert(TrackConnection(source: row.id, destination: destination)) }
            for source in row.routing?.receives.compactMap({ $0 }) ?? [] { next.insert(TrackConnection(source: source, destination: row.id)) }
        }
        next = next.filter {
            guard trackBuses[$0.source] != nil, trackBuses[$0.destination] != nil else { return false }
            let source = tracks[$0.source]
            return source?.parentTrackID != $0.destination || (source?.outputPatches.containsDestination(.masterGroup) != true)
        }
        let taps = Dictionary(uniqueKeysWithValues: next.map { edge in
            (edge, SendRoute(tap: tracks[edge.source]?.routing?.sendTap(to: edge.destination) ?? .postFader,
                             channel: tracks[edge.source]?.routing?.sendChannel(to: edge.destination) ?? .main))
        })
        let changed = Set(Set(taps.keys).union(trackConnections.keys).compactMap { edge in
            taps[edge] == trackConnections[edge] ? nil : edge.source
        })
        if !changed.isEmpty { trackSendDestinations = trackSendDestinations.filter { !changed.contains($0.key.source) } }
        defer {
            for (edge, destination) in trackSendDestinations {
                let gain = Float(tracks[edge.source]?.routing?.sendGain(to: edge.destination) ?? 1)
                if destination.volume != gain { destination.volume = gain }
            }
        }
        guard !changedGroups.isEmpty || !changed.isEmpty else { return }
        // Monterey must not reconnect a live mixer fanout. Pause only for an
        // actual topology edit, keeping scheduled players and FX state intact.
        // Hardware channel changes use the existing atomic matrix and never
        // reach this transaction. Do not stop/reset or rebuild the project.
        let resume = pauseForRoutingChanges && engine.isRunning
        if resume { pauseEngine() }
        defer {
            if resume {
                do { try startEngineIfNeeded() }
                catch { onError(error) }
            }
        }
        let format = AVAudioFormat(standardFormatWithSampleRate: hardwareFormat.sampleRate, channels: 2)!
        // Remove both kinds of old edges before adding either kind of new
        // edge: a valid final routing must never pass through a feedback loop.
        for id in changedGroups { if let bus = trackBuses[id] { engine.disconnectNodeOutput(bus.groupSend) } }
        for id in changed {
            guard let bus = trackBuses[id] else { continue }
            for send in [bus.internalSend, bus.preFXSend, bus.preFaderSend].compactMap({ $0 }) {
                engine.disconnectNodeOutput(send)
            }
        }
        for id in changedGroups {
            guard let bus = trackBuses[id] else { continue }
            let destination = groups[id].flatMap { trackBuses[$0]?.mix } ?? masterBus
            // A routing edit can target a group with no prepared summing branch.
            // Reconnect its existing send without attaching nodes to the graph.
            engine.connect(bus.groupSend, to: destination, fromBus: 0, toBus: destination.nextAvailableInputBus, format: format)
        }
        for id in changed {
            guard var bus = trackBuses[id] else { continue }
            let edges = taps.filter { $0.key.source == id }
            func connectSend(_ send: AVAudioMixerNode, to matches: (TrackSendTap) -> Bool) {
                let routes = edges.compactMap { edge, route -> (TrackConnection, SendRoute, AVAudioConnectionPoint)? in
                    guard matches(route.tap), trackBuses[edge.destination] != nil else { return nil }
                    let input = route.channel.isSidechain ? sidechainInput(edge.destination, format: format) : trackBuses[edge.destination]!.mix
                    return (edge, route, AVAudioConnectionPoint(node: input, bus: input.nextAvailableInputBus))
                }
                var destinations = routes.map { $0.2 }
                send.outputVolume = destinations.isEmpty ? 0 : 1
                if destinations.isEmpty {
                    destinations = [AVAudioConnectionPoint(node: masterBus, bus: masterBus.nextAvailableInputBus)]
                }
                engine.connect(send, to: destinations, fromBus: 0, format: format)
                for (edge, route, point) in routes {
                    guard let node = point.node, let mixing = send.destination(forMixer: node, bus: point.bus) else { continue }
                    // A single channel places the send on its side of the pair.
                    mixing.pan = route.channel.pan
                    if route.tap.isPreFader { trackSendDestinations[edge] = mixing }
                }
            }
            func connectTap(_ existing: AVAudioMixerNode?, source: AVAudioMixerNode,
                            matching: (TrackSendTap) -> Bool) -> AVAudioMixerNode? {
                guard existing != nil || edges.values.contains(where: { matching($0.tap) }) else { return nil }
                let send = existing ?? AVAudioMixerNode()
                if existing == nil { engine.attach(send) }
                connectSend(send, to: matching)
                if existing == nil {
                    let connections = engine.outputConnectionPoints(for: source, outputBus: 0)
                    let volumes = connections.map { point in
                        point.node.flatMap { source.destination(forMixer: $0, bus: point.bus)?.volume }
                    }
                    engine.connect(source, to: connections + [AVAudioConnectionPoint(node: send, bus: 0)],
                                   fromBus: 0, format: format)
                    for (point, volume) in zip(connections, volumes) {
                        if let node = point.node, let volume { source.destination(forMixer: node, bus: point.bus)?.volume = volume }
                    }
                }
                return send
            }
            connectSend(bus.internalSend, to: { $0 == .postFader })
            let isPreFX: (TrackSendTap) -> Bool = { $0 == .preFX }
            let isPreFader: (TrackSendTap) -> Bool = { $0 == .preFader || $0 == .postFX }
            bus.preFXSend = connectTap(bus.preFXSend, source: bus.mix, matching: isPreFX)
            bus.preFaderSend = connectTap(bus.preFaderSend, source: bus.processedMix, matching: isPreFader)
            bus.hasPreFXSend = edges.values.contains { isPreFX($0.tap) }
            bus.hasPreFaderSend = edges.values.contains { isPreFader($0.tap) }
            trackBuses[id] = bus
            applyTrackGain(id)
        }
        groupConnections = groups
        trackConnections = taps
    }
    /// The sidechain summing node of a track, created on first use and
    /// handed to its effects chain, which feeds it to every plugin's 3+4.
    private func sidechainInput(_ id: UUID, format: AVAudioFormat) -> AVAudioMixerNode {
        #if os(macOS)
        // The effects chain owns the live sidechain node; a stale copy of
        // the track bus must never make a second, disconnected one.
        if let existing = trackBuses[id]?.effects.sidechain {
            trackBuses[id]?.sidechain = existing
            return existing
        }
        #endif
        if let existing = trackBuses[id]?.sidechain { return existing }
        let mixer = AVAudioMixerNode()
        engine.attach(mixer)
        // An unconnected mixer defaults to 44.1 kHz until it has an output.
        try? mixer.auAudioUnit.outputBusses[0].setFormat(format)
        trackBuses[id]?.sidechain = mixer
        #if os(macOS)
        trackBuses[id]?.effects.setSidechain(mixer)
        #endif
        return mixer
    }
    func previewMatrixPatch(routes: [UUID: TrackRouting], outputs: [UUID: [OutputPatch]], master: [OutputPatch]?) {
        // Group and send edges must describe the same final graph before reconnecting.
        for (id, patches) in outputs { tracks[id]?.outputs = patches }
        previewRouting(routes)
        for id in outputs.keys {
            if let row = tracks[id], let bus = trackBuses[id] { applyTrackRoutes(row, bus: bus) }
        }
        if let master { masterPatches = master; applyMasterRoutes() }
    }
    func previewRouting(_ routes: [UUID: TrackRouting]) {
        for (id, routing) in routes { tracks[id]?.routing = routing }
        connectTrackRouting()
    }
    func previewTrackSendGain(_ edge: TrackConnection, gain: Double) {
        trackSendDestinations[edge]?.volume = Float(gain)
    }
    private func configureMaster() throws {
        guard !masterConfigured else { return }
        engine.mainMixerNode.outputVolume = 0
        let output: AVAudioFormat
        #if os(macOS)
        if let bufferedOutput { _ = try bufferedOutput.configure() }
        #endif
        #if os(iOS)
        if let mobileOutput {
            let session = AVAudioSession.sharedInstance()
            _ = try mobileOutput.configure(withSampleRate: session.sampleRate, channels: AVAudioChannelCount(session.outputNumberOfChannels))
        }
        #endif
        output = try JarasAudioOutputConnection.connect(engine)
        preparedOutputFormat = output
        engine.mainMixerNode.outputVolume = licenseAllowed && outputAllowed ? 1 : 0
        if realtime {
            if !deviceSilenceAttached { engine.attach(deviceSilence); deviceSilenceAttached = true }
            engine.connect(deviceSilence, to: engine.mainMixerNode, fromBus: 0, toBus: engine.mainMixerNode.nextAvailableInputBus, format: hardwareFormat)
        }
        engine.attach(masterBus); engine.attach(masterGain); engine.attach(masterChannelMode)
        let format = AVAudioFormat(standardFormatWithSampleRate: output.sampleRate, channels: 2)!
        if realtime {
            let generator = JarasMetronomeGenerator(format: format)
            engine.attach(generator.node)
            engine.attach(metronomeRoute)
            JarasChannelRouter.setRenderEnabled(metronomeRoute, enabled: renderEnabled)
            engine.connect(generator.node, to: metronomeRoute, format: format)
            engine.connect(metronomeRoute, to: engine.mainMixerNode, fromBus: 0, toBus: engine.mainMixerNode.nextAvailableInputBus, format: hardwareFormat)
            configureRoutes([metronomeRoute], patches: [MetronomeSettings.shared.output])
            generator.setEnabled(MetronomeSettings.shared.enabled)
            metronome = generator
            MetronomeSettings.shared.changed = { [weak self] in self?.refreshMetronome() }
            MetronomeSettings.shared.enabledChanged = { [weak generator] enabled in generator?.setEnabled(enabled) }
        }
        masterEffects.mediaDirectory = directory
        masterEffects.attach(to: engine, input: masterBus, format: format)
        if realtime {
            let source = JarasPadSource(format: format)
            engine.attach(source.node)
            engine.connect(source.node, to: masterBus, fromBus: 0, toBus: masterBus.nextAvailableInputBus, format: format)
            librarySamplerSource = source
            let mix = AVAudioMixerNode()
            engine.attach(mix)
            engine.connect(mix, to: masterBus, fromBus: 0, toBus: masterBus.nextAvailableInputBus, format: format)
            librarySamplerMix = mix
        }
        engine.connect(masterEffects.output, to: masterChannelMode, format: format)
        engine.connect(masterChannelMode, to: masterGain, format: format)
        for route in masterRoutes {
            JarasChannelRouter.setRenderEnabled(route, enabled: !realtime || renderEnabled)
            engine.attach(route); engine.connect(route, to: engine.mainMixerNode, fromBus: 0, toBus: engine.mainMixerNode.nextAvailableInputBus, format: hardwareFormat)
        }
        engine.connect(masterGain, to: masterRoutes.map { AVAudioConnectionPoint(node: $0, bus: 0) }, fromBus: 0, format: format)
        for (index, route) in masterRoutes.enumerated() {
            JarasChannelRouter.configure(route, first: index == 0 ? 1 : -1, count: 2)
            JarasChannelRouter.setInputMeteringEnabled(route, enabled: index == 0)
        }
        masterConfigured = true
        if !mainCaptureRings.isEmpty || remoteMainAudioCapture != nil { updateMainCaptureTap() }
    }
    var onPeakLimit: ((UUID) -> Void)?
    var onOutputDisconnected: (() -> Void)?
    var onError: (Error) -> Void = { _ in }
    private var suspendedEffectChains: [NativeEffectsChain] = []
    #if os(iOS)
    private var mobileHardwareStop: MobileAudioHardwareStop?
    /// Let an in-flight ML prediction return on its worker before admitting a
    /// replacement session. The main thread stays available during this wait.
    func waitForSuspendedProcessors() async throws {
        if let pending = mobileHardwareStop {
            do { try await pending.wait() }
            catch is CancellationError { throw CancellationError() }
            catch {
                throw ProjectError.invalid(JarasLocalization.string("Audio device is unavailable. Reconnect it or choose an output in Settings."))
            }
            if mobileHardwareStop === pending {
                mobileHardwareStop = nil
                finishDeviceSuspension()
            }
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 30
        while suspendedEffectChains.contains(where: { $0.stemSeparatorWorkerRunning }) {
            if ProcessInfo.processInfo.systemUptime >= deadline {
                throw ProjectError.invalid(JarasLocalization.string("CatStem is still finishing its previous session. Try again shortly."))
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }
    #endif
    func startDeviceSession() throws {
        guard realtime else { return }
        deviceSessionActive = true
        #if os(iOS)
        if mobileOutput != nil {
            AudioDeviceSettings.shared.deviceChanged = {
                AudioDeviceSettings.shared.mobileSessionEvent?(.routeChanged(outputRemoved: false))
            }
        } else {
            AudioDeviceSettings.shared.deviceChanged = { [weak self] in self?.scheduleDeviceRecovery() }
        }
        #else
        AudioDeviceSettings.shared.deviceChanged = { [weak self] in self?.scheduleDeviceRecovery() }
        #endif
        // Retain the device-health clock even if a route is temporarily absent
        // at launch. It can recover the saved output when HAL finishes binding.
        defer { startMeterClock() }
        guard outputAllowed else { return }
        #if os(macOS)
        if usesSelectedHardware { try requireSelectedOutput() }
        #endif
        if masterConfigured && outputFormatChanged {
            // These processors belong to the graph being replaced. Their
            // workers have drained; only the rebuilt chains should resume.
            suspendedEffectChains.removeAll()
            try reconfigureDevice()
        }
        try configureMaster()
        for effects in suspendedEffectChains { effects.resumeStemSeparator() }
        suspendedEffectChains.removeAll()
        try prepareDevice()
    }
    /// Suspend the hardware session without discarding the opened project or
    /// its decoded media. Switching to Remote cannot leave a health timer that
    /// silently restarts local playback behind the remote interface.
    func suspendDeviceSession() {
        deviceSessionActive = false
        #if os(macOS)
        cancelMediaReservations()
        #endif
        deviceRecovery?.cancel(); deviceRecovery = nil
        meterTimer?.invalidate(); meterTimer = nil
        #if os(iOS)
        if usesSelectedHardware {
            setGraphRenderEnabled(false)
            mobileOutput?.gate()
            if mobileHardwareStop == nil {
                let hardware = engine
                let output = mobileOutput
                mobileHardwareStop = MobileAudioHardwareStop { output?.stop(); hardware.stop() }
            }
            return
        }
        #endif
        stopEngine()
        finishDeviceSuspension()
    }
    private func finishDeviceSuspension() {
        // The hardware may already have lost its render format. Stop pulls
        // before resetting players, detaching monitoring or stopping workers.
        var chains = [masterEffects] + trackBuses.values.map(\.effects)
        chains += voices.values.compactMap(\.effects)
        chains += idleVoices.values.flatMap { $0 }.compactMap(\.effects)
        chains += effectTails.values.compactMap { $0.voice.effects }
        chains += retiredVoices.compactMap(\.effects) + boundaryTails.compactMap { $0.0.effects }
        chains += midiTakeVoices.values.map(\.effects) + retiredMIDITakeVoices.map(\.effects)
        var seen = Set(suspendedEffectChains.map(ObjectIdentifier.init))
        for chain in chains where chain.stemSeparatorWorkerRunning && seen.insert(ObjectIdentifier(chain)).inserted {
            suspendedEffectChains.append(chain)
        }
        suspendedEffectChains.forEach { $0.stopStemSeparator() }
        releaseMIDINotes()
        armedMIDIRecordingTracks = []
        setArmedInstrumentTracks([])
        stop()
        stopEngine()
        if let deviceActivity { ProcessInfo.processInfo.endActivity(deviceActivity); self.deviceActivity = nil }
    }
    private func startEngineIfNeeded() throws {
        guard outputAllowed else { return }
        #if os(macOS)
        if preparationGraphGeneration != nil {
            // Cold file voices are connected as one stopped batch. A newly
            // armed instrument/input can resume immediately; silent health
            // polls must not turn every connection into a live graph rebuild.
            guard renderEnabled else { return }
            preparationGraphGeneration = nil
        }
        // Rebinding a HAL device may stop an engine that was running on entry.
        // Validate first; never return from the running fast path with a newly
        // stopped graph and wait for the one-second health timer to notice.
        if usesSelectedHardware { try requireSelectedOutput() }
        #endif
        if engine.isRunning {
            try mobileOutput?.start()
            #if os(macOS)
            bufferedOutput?.setOutputEnabled(licenseAllowed && outputAllowed)
            try bufferedOutput?.start()
            // Binding/license transitions can mute this final gain while the
            // device remains clocked. Reconcile it only after the selected
            // physical output was validated above; track/Master gains and
            // channel patches keep their own independent controls.
            let allowedGain: Float = licenseAllowed && outputAllowed ? 1 : 0
            if engine.mainMixerNode.outputVolume != allowedGain {
                engine.mainMixerNode.outputVolume = allowedGain
            }
            #endif
            return
        }
        // prepare/start can resolve the system's default route again. Keep
        // output silent until its physical device is confirmed after both.
        engine.mainMixerNode.outputVolume = 0
        do {
            engine.prepare()
            #if os(macOS)
            if usesSelectedHardware { try requireSelectedOutput() }
            #endif
            try engine.start()
            try mobileOutput?.start()
            #if os(macOS)
            if usesSelectedHardware { try requireSelectedOutput() }
            bufferedOutput?.setOutputEnabled(licenseAllowed && outputAllowed)
            try bufferedOutput?.start()
            #endif
            guard engine.isRunning else {
                throw ProjectError.invalid(JarasLocalization.string("Audio output is unavailable"))
            }
            engine.mainMixerNode.outputVolume = licenseAllowed && outputAllowed ? 1 : 0
        } catch {
            engine.mainMixerNode.outputVolume = 0; stopEngine()
            throw error
        }
    }
    private func prepareDevice() throws {
        guard outputAllowed else { return }
        _ = engine.mainMixerNode
        try startEngineIfNeeded()
        if realtime {
            deviceSessionActive = true
            #if os(macOS)
            if deviceActivity == nil, !engine.isInManualRenderingMode || bufferedOutput != nil {
                deviceActivity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "CatLive realtime audio")
            }
            #endif
        }
        startMeterClock()
    }
    #if os(iOS)
    func requireMobilePlaybackOutput() throws {
        guard outputAllowed else {
            throw ProjectError.invalid(JarasLocalization.string("Audio output is unavailable"))
        }
        if !outputIsRunning {
            try configureMaster()
            try startEngineIfNeeded()
        }
    }
    private func prepareChangedMobileTrackGraph() throws {
        guard mobileTrackGraphNeedsRestart, let mobileOutput, outputAllowed,
              !transportWasRunning, voices.isEmpty, !hasPadPlayback, synthPreviews.isEmpty, auditionTracks.isEmpty,
              inputMonitors.isEmpty, !instrumentRenderPending else { return }
        // prepare() and pause/start retain the stale topology on iOS 16.
        // Stop hardware pulls before releasing the render resources; retain
        // all tracks, processors and decoded onsets for the next Play.
        mobileOutput.stop()
        stopEngine()
        voiceClockAnchors.removeAll()
        try startEngineIfNeeded()
        mobileTrackGraphNeedsRestart = false
    }
    #endif
    private func startMeterClock() {
        guard realtime else { return }
        #if os(iOS)
        guard !usesSelectedHardware || AudioDeviceSettings.shared.localSessionEnabled else { return }
        #endif
        refreshGraphRendering()
        let active = transportWasRunning || instrumentRenderPending || !synthPreviews.isEmpty || !auditionTracks.isEmpty || !inputMonitors.isEmpty || hasPadPlayback
            || masterMeter.level > 0 || masterMeter.vuLevel > -20
            || meters.values.contains { $0.level > 0 || $0.vuLevel > -20 }
        guard meterTimer == nil || meterTimerActive != active else { return }
        meterTimer?.invalidate()
        meterTimerActive = active
        let timer = Timer(timeInterval: active ? 1.0 / 30.0 : 1.0, repeats: true) { [weak self] _ in
            // Foundation timer callbacks are not Swift executor jobs. Hop explicitly
            // instead of asking assumeIsolated to inspect the callback's executor.
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.maintainDeviceSession()
                self.pollMeters()
            }
        }
        timer.tolerance = active ? 0.003 : 0.1; meterTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }
    private func maintainDeviceSession() {
        guard deviceSessionActive, realtime else { return }
        let now = ProcessInfo.processInfo.systemUptime
        #if os(macOS)
        if now - lastBufferedDiagnostics >= 5,
           ProcessInfo.processInfo.environment["CATLIVE_BUFFERED_MAC_AUDIO_DIAGNOSTICS"] == "1",
           let bufferedOutput {
            lastBufferedDiagnostics = now
            var report = bufferedOutput.diagnostics()
            report["voices"] = voices.count
            report["sourceUnderruns"] = voices.values.reduce(UInt64(0)) { $0 + ($1.prepared?.underruns ?? 0) }
            report["playing"] = transportWasRunning
            report["masterLevel"] = masterMeter.level
            report["sourceMemory"] = JarasPreparedClip.memoryDiagnostics()
            report["idleVoiceGraphs"] = idleVoices.values.reduce(0) { $0 + $1.count }
            report["deletedVoiceGraphs"] = deletedVoices.count
            report["metadataReaders"] = files.retainedCount
            report["mediaReservations"] = mediaReservations.count
            let processing = voices.compactMap { key, voice -> [String: Any]? in
                guard let source = voice.prepared else { return nil }
                var record: [String: Any] = source.processingDiagnostics
                record["track"] = tracks[voice.track]?.name
                record["item"] = voice.clip.name
                record["head"] = key.head
                record["sourceSeconds"] = source.sourcePosition
                record["running"] = source.playing
                record["underruns"] = source.underruns
                record["trackLevel"] = meters[voice.track]?.level
                return record
            }
            report["sourceProcessing"] = processing
            NSLog("CATLIVE_BUFFERED_AUDIO %@", report as NSDictionary)
        }
        if preparationGraphGeneration != nil {
            guard renderEnabled else { return }
            preparationGraphGeneration = nil
            do { try startEngineIfNeeded() } catch { onError(error) }
        }
        #endif
        guard now - lastDeviceHealthCheck >= 1 else { return }
        lastDeviceHealthCheck = now
        guard outputAllowed, deviceRecovery == nil else { return }
        #if os(macOS)
        if usesSelectedHardware, !AudioDeviceSettings.shared.outputDeviceIsBound {
            scheduleDeviceRecovery()
            return
        }
        #endif
        #if os(iOS)
        if let mobileOutput, usesSelectedHardware {
            if !outputIsRunning || outputFormatChanged || (renderEnabled && mobileOutput.hasStalled()) {
                // NativeProjectTabs already coordinates the shared AVAudioSession.
                // Use the same recovery as a route change and stop the timeline
                // while that hardware is unavailable.
                AudioDeviceSettings.shared.mobileSessionEvent?(.routeChanged(outputRemoved: false))
            }
            return
        }
        #endif
        if !outputIsRunning || outputFormatChanged { scheduleDeviceRecovery() }
    }
    func effects(for target: UUID?) -> NativeEffectsChain? {
        guard masterConfigured else { return nil }
        guard let target else { return masterEffects }
        if tracks[target] != nil, let track = trackBuses[target] { return track.effects }
        let fragments = clipFragments[target] ?? [target]
        for fragment in fragments {
            for head in 0...2 {
                let key = VoiceKey(clip: fragment, head: head)
                if let chain = voices[key]?.effects ?? effectTails[key]?.voice.effects ?? midiTakeVoices[key]?.effects { return chain }
            }
        }
        for fragment in fragments {
            guard let index = clipIndices[fragment] else { continue }
            let (track, clip) = clips[index]
            if let voice = idleVoices[track]?.first(where: { $0.clip.id == fragment }) { return voice.effects }
            guard let source = clip.audioFile else { continue }
            do {
                // An item FX editor can be opened away from the transport. Keep
                // its unscheduled voice in the normal pool so Play adopts the
                // same plugin instance, without rendering it while stopped.
                let voice = try takeVoice(track: track, clip: clip, file: audioFile(source))
                JarasVoiceGain.setRenderEnabled(voice.gain, enabled: false)
                idleVoices[track, default: []].append(voice)
                return voice.effects
            } catch { onError(error); return nil }
        }
        #if os(macOS)
        if let source = midiTakeSources[target], let voice = preparedMIDITakeVoice(for: VoiceKey(clip: target, head: 0), track: source.track) {
            voice.effects.apply(source.clip.fx ?? emptyFX)
            return voice.effects
        }
        #endif
        return nil
    }
    func observeEffect(_ target: UUID?, effect: String, active: Bool) {
        let key = target?.uuidString ?? "master"
        if active { analysisEffects[key, default: []].insert(effect) }
        else { analysisEffects[key]?.remove(effect) }
        let observed = analysisEffects[key] ?? []
        if !active { scheduleMIDITakeCleanup() }
        if target == nil || target.flatMap({ trackBuses[$0] }) != nil {
            effects(for: target)?.observe(observed)
        } else if let target {
            for fragment in clipFragments[target] ?? [target] {
                analysisEffects[fragment.uuidString] = observed
                for head in 0...2 {
                    let voiceKey = VoiceKey(clip: fragment, head: head)
                    voices[voiceKey]?.effects?.observe(observed)
                    midiTakeVoices[voiceKey]?.effects.observe(observed)
                    effectTails[voiceKey]?.voice.effects?.observe(observed)
                }
                if let index = clipIndices[fragment] {
                    for voice in idleVoices[clips[index].0] ?? [] where voice.clip.id == fragment { voice.effects?.observe(observed) }
                }
            }
        }
    }
    func spectrumFrame(_ track: UUID?, effect: String) -> Data? { effects(for: track)?.spectrum(effect) }
    func eqSpectrumFrames(_ target: UUID?, effect: String = "EQ") -> [EQAnalysisFrame] {
        if target == nil || target.flatMap({ trackBuses[$0] }) != nil {
            return effects(for: target)?.eqSpectrumFrame(effect).map { [$0] } ?? []
        }
        guard let target else { return [] }
        var frames: [EQAnalysisFrame] = []
        for head in 0...2 {
            let key = VoiceKey(clip: target, head: head)
            if let frame = voices[key]?.effects?.eqSpectrumFrame(effect) { frames.append(frame) }
            if let frame = effectTails[key]?.voice.effects?.eqSpectrumFrame(effect) { frames.append(frame) }
        }
        return frames
    }
    func takeEQOutputPeaks(_ target: UUID?, effect: String) -> SIMD2<Double> {
        if target == nil || target.flatMap({ trackBuses[$0] }) != nil {
            return effects(for: target)?.takeEQOutputPeaks(effect) ?? .zero
        }
        guard let target else { return .zero }
        var peaks = SIMD2<Double>.zero
        func read(_ chain: NativeEffectsChain?) {
            guard let values = chain?.takeEQOutputPeaks(effect) else { return }
            peaks = SIMD2(max(peaks.x, values.x), max(peaks.y, values.y))
        }
        for fragment in clipFragments[target] ?? [target] {
            for head in 0...2 {
                let key = VoiceKey(clip: fragment, head: head)
                read(voices[key]?.effects)
                #if os(macOS)
                read(midiTakeVoices[key]?.effects)
                #endif
                read(effectTails[key]?.voice.effects)
            }
        }
        return peaks
    }
    func effectSampleError(_ target: UUID?, effect: String) -> String? { effects(for: target)?.sampleErrors[effect] }
    func effectPeaks(_ track: UUID?, effect: String) -> [Float] { effects(for: track)?.effectPeaks(effect) ?? [0,0,0,0] }
    func compressorReduction(_ track: UUID?, effect: String) -> Double {
        effects(for: track)?.compressorReduction(for: effect) ?? 0
    }
    func compressorPeaks(for target: UUID?) -> [Float] { effects(for: target)?.compressorPeaks() ?? [0,0,0,0] }
    func meter(for id: UUID) -> TrackMeterLevel {
        if let meter = meters[id] { return meter }
        let meter = TrackMeterLevel(); meters[id] = meter; return meter
    }
    func stop() {
        #if os(macOS)
        // Gate queued output before any source/FX resets can reach the worker.
        // The device fades only the already-prepared pre-Stop waveform.
        bufferedOutput?.beginStop()
        defer { bufferedOutput?.endStop() }
        #endif
        let stoppingRoutes = realtime ? masterRoutes + trackBuses.values.flatMap(\.hardware) + timecodeRoutes + (metronome == nil ? [] : [metronomeRoute]) : []
        for route in stoppingRoutes { JarasChannelRouter.beginStop(route) }
        defer { for route in stoppingRoutes { JarasChannelRouter.endStop(route) } }
        failedPlaybackFiles.removeAll(keepingCapacity: true)
        programChangeSender?.stop()
        clockedIdlePlayers.removeAll(keepingCapacity: true)
        resettingStoppedConverters = true
        defer { resettingStoppedConverters = false; stoppedConverterMixers.removeAll(keepingCapacity: true) }
        stopMIDISequences()
        // The clock is stopped above. Note plans remain valid until the song,
        // graph or audio revision changes; avoid rebuilding them in Stop.
        for click in clickGenerators { click.configurePosition(0, hostTime: mach_absolute_time(), running: false, loopStart: 0, loopEnd: 0, sampleTime: .nan) }
        metronome?.configurePosition(0, hostTime: mach_absolute_time(), running: false, loopStart: 0, loopEnd: 0, sampleTime: .nan)
        cancelVoicePreparation()
        cancelDestinationPreparations()
        timecodeGenerator?.configurePosition(0, end: 0, hostTime: mach_absolute_time(), rate: 30, mode: "", running: false, destination: 0)
        timecodeAnchor = nil
        releaseMIDINotes()
        transportWasRunning = false
        // Close the native output gates in one pass before resetting processors.
        for voice in voices.values { JarasVoiceGain.setRenderEnabled(voice.gain, enabled: false) }
        for tail in effectTails.values { JarasVoiceGain.setDecibels(tail.voice.gain, decibels: -96) }
        for pooled in idleVoices.values {
            for voice in pooled {
                // Recycled sources have already been stopped and reset. A
                // prepared source still in the pool needs a stop only if it
                // was primed again. Legacy players can keep an idle clock.
                if realtime, let source = voice.prepared,
                   readySourcePreparations[ObjectIdentifier(source)] == nil { continue }
                voice.stopSource()
                JarasVoiceGain.setRenderEnabled(voice.gain, enabled: false)
                voice.stretch?.auAudioUnit.reset()
                voice.rateClock?.auAudioUnit.reset()
                voiceClockAnchors[ObjectIdentifier(voice.player)] = nil
            }
        }
        for key in Array(voices.keys) { remove(key) }
        for voice in retiredVoices { recycle(voice) }
        retiredVoices.removeAll()
        for tail in effectTails.values { recycle(tail.voice) }; effectTails.removeAll()
        for (voice, _) in boundaryTails { recycle(voice) }; boundaryTails.removeAll()
        // Clear the mixer-owned sample-rate converter once per affected input.
        // Keep nodes attached: rebuilding them here stalls Stop and the next Play.
        for mixer in stoppedConverterMixers.values { mixer.auAudioUnit.reset() }
        resetEffectTails()
        instrumentRenderPending = !armedInstrumentTracks.isEmpty
        // Stop does not stop live input or pads. They can create fresh tails
        // immediately after this reset, including after their later removal.
        liveRenderPending = !inputMonitors.isEmpty || hasPadPlayback
        setGraphRenderEnabled(instrumentRenderPending)
        if !realtime {
            // Stop releases the converters' render resources but retains the
            // manual sample counter. Reset it as well: the next Play's players
            // and converter clocks must all begin on the same timeline.
            stopEngine()
            engine.reset()
        }
        preparedJump = nil
        appliedJumpBoundaries.removeAll(keepingCapacity: true)
        lastPosition.removeAll(); headAudioClock.removeAll(); headPresentationClocks.removeAll()
        // Audio stops now; keep the last displayed levels only for their
        // short visual descent, driven by the UI clock after rendering stops.
        if !realtime { for meter in meters.values { meter.reset() }; masterMeter.reset() }
        drainNativeMeterPeaks()
        _ = peaks.takePeak(masterSlot); _ = peaks.takePeak(masterSlot + 1)
        for bank in trackPeaks.values { _ = bank.takePeak(0); _ = bank.takePeak(1) }
        // Offline rendering uses sample time, not the device's uptime clock.
        lastMeterUpdate = realtime ? ProcessInfo.processInfo.systemUptime : 0
        if deviceSessionActive { startMeterClock() }
    }
    func prepareForApplicationTermination() {
        deviceSessionActive = false
        deviceRecovery?.cancel(); deviceRecovery = nil
        meterTimer?.invalidate(); meterTimer = nil
        cancelVoicePreparation()
        cancelDestinationPreparations()
        programChangeSender?.stop()
        releaseMIDINotes()
        setGraphRenderEnabled(false)
        stopEngine()
        if let deviceActivity { ProcessInfo.processInfo.endActivity(deviceActivity); self.deviceActivity = nil }
    }
    func prepareForClosing() {
        for id in Array(recordingTaps.keys) { detachOutputCapture(id) }
        stopLibrarySamplerFile()
        for id in Array(padVoices.keys) { stopPad(id) }
        #if os(iOS)
        // A timed-out HAL stop is still owned by its worker. Do not acquire
        // that same engine lock from a project-close/UI callback.
        guard mobileHardwareStop == nil else { return }
        #endif
        deviceSessionActive = false
        deviceRecovery?.cancel(); deviceRecovery = nil
        meterTimer?.invalidate(); meterTimer = nil
        configureGraph(directory: nil, resetProject: true, prepareMaster: false)
        // Route recovery retains suspended chains for reuse. A closed project
        // must release the drained chains instead of resuming its old effects.
        suspendedEffectChains.removeAll { !$0.stemSeparatorWorkerRunning }
        if let deviceActivity { ProcessInfo.processInfo.endActivity(deviceActivity); self.deviceActivity = nil }
        if deviceSilenceAttached { engine.detach(deviceSilence); deviceSilenceAttached = false }
    }
    private func resetEffectTails() {
        for bus in trackBuses.values { bus.effects.resetTails() }
        masterEffects.resetTails()
    }
    private func cancelVoicePreparation() {
        #if os(macOS)
        preparationGraphGeneration = nil
        idleCursorDebounce?.cancel()
        idleCursorDebounce = nil
        #endif
        preparationGeneration = UUID()
        voicePreparation?.cancel(); voicePreparation = nil; preparationKey = nil
    }
    func pendingPlaybackPreparation(_ snapshot: ShowSnapshot, revision: UInt64) throws -> Task<Void, Never>? {
        JarasDeferWaveformSeekIndex()
        let transport = snapshot.transport
        guard realtime, !transport.playing, !transport.subPlay.playing else { return nil }
        let position = transport.editPosition ?? transport.position
        let key = idlePreparationKey(song: transport.songId, position: position, revision: revision)
        if seekDestination.key == key, seekDestination.progressivePosition == position { return seekDestination.onsetReady }
        if (preparationKey != key || voicePreparation != nil),
           prepareProgressiveStart(snapshot, revision: revision, position: position) { return seekDestination.onsetReady }
        #if os(macOS)
        if lightIdleCursorKey == key, idleCursorDebounce != nil {
            idleCursorDebounce?.cancel()
            idleCursorDebounce = nil
            prepareIdleVoices(position: position, revision: revision, afterStop: false, shortIdleStart: true)
            return voicePreparation
        }
        #endif
        if preparationKey == key, let latestPlayback, latestPlayback.revision == revision,
           latestPlayback.snapshot.transport == transport, lastVideoNoAudio == VideoMediaSettings.shared.noAudio {
            return voicePreparation
        }
        try update(snapshot, revision: revision)
        return voicePreparation
    }
    private func discardIdleVoices() {
        cancelVoicePreparation()
        for pooled in idleVoices.values { for voice in pooled { detach(voice) } }
        idleVoices.removeAll(); suspendedVoiceOutputs.removeAll()
    }
    private func recycle(_ voice: Voice) {
        var voice = voice
        if let source = voice.prepared { readySourcePreparations[ObjectIdentifier(source)] = nil }
        clockedIdlePlayers.remove(ObjectIdentifier(voice.player))
        restoreItemAutomation(&voice)
        // A deleted track cannot reuse its item pool. Detaching also cancels
        // item-owned model workers rather than retaining them until project close.
        guard tracks[voice.track] != nil else { disposeDeletedVoice(voice); return }
        voiceClockAnchors[ObjectIdentifier(voice.player)] = nil
        JarasVoiceGain.setRenderEnabled(voice.gain, enabled: false)
        JarasVoiceGain.setDecibels(voice.gain, decibels: Double(-96))
        // The item gate silences the upstream mixer immediately. Leave its
        // volume in place until applyItemGain sets the next item's level.
        // Reinitialize its converter when reserving the voice for playback.
        voice.needsPreparedMixerReset = realtime && voice.preparedMix != nil
        if !voice.needsPreparedMixerReset { voice.volume = 0 }
        voice.stopSource(resetPreparedMixer: !voice.needsPreparedMixerReset)
        voice.stretch?.auAudioUnit.reset()
        voice.rateClock?.auAudioUnit.reset()
        voice.effects?.resetTails()
        _ = JarasRequestNativePlaybackReset(voice.gain)
        // A mixer format converter can retain PCM after a stopped source.
        // Release just this connection so neither an ended item nor Sub Play
        // leaks buffered sound. Keep the processors ready for reuse.
        if let bus = trackBuses[voice.track], !voice.processingFormat.isEqual(bus.format) {
            // Stop can clear the destination mixer after all its sources are
            // silent. Preserve the pool and connection instead of recreating them.
            if realtime && resettingStoppedConverters {
                let mixer = bus.input(for: voice.clip)
                stoppedConverterMixers[ObjectIdentifier(mixer)] = mixer
                idleVoices[voice.track, default: []].append(voice)
                return
            }
            if suspendedVoiceOutputs.insert(ObjectIdentifier(voice.gain)).inserted {
                engine.disconnectNodeOutput(voice.gain)
            }
        }
        idleVoices[voice.track, default: []].append(voice)
    }
    private func mediaPathIsAvailable(_ path: String) -> Bool {
        #if os(macOS)
        if let volume = disconnectedProjectVolume {
            if path.hasPrefix("/") { return !path.hasPrefix(volume + "/") && path != volume }
            if !LinkedStemMedia.isReference(path) { return false }
            if let resolved = files.file(for: path)?.url.path {
                return !resolved.hasPrefix(volume + "/") && resolved != volume
            }
        }
        #endif
        return true
    }
    private func audioFile(_ audio: AudioFile) throws -> AVAudioFile {
        #if os(macOS)
        if let reservation = mediaReservations[audio.path] { return reservation.header }
        #endif
        if let file = files.file(for: audio.path) { return file }
        guard let directory else { throw ProjectError.invalid("No project media directory") }
        let file = try AudioFileRead.openMedia(directory.projectMedia(audio.path))
        files.remember(file, for: audio.path)
        return file
    }
    private func handlePlaybackMediaFailure(_ error: Error, audio: AudioFile) throws {
        // Exports must fail explicitly rather than silently deliver incomplete
        // audio. Cancellation also must not become a missing-media warning.
        guard realtime, !(error is CancellationError) else { throw error }
        guard failedPlaybackFiles.insert(audio.path).inserted else { return }
        #if os(macOS)
        if ProcessInfo.processInfo.environment["CATLIVE_BUFFERED_MAC_AUDIO_DIAGNOSTICS"] == "1" {
            let failure = error as NSError
            NSLog("CATLIVE_MEDIA_PREPARATION_FAILURE %@ %@ %ld %@", audio.path, failure.domain, failure.code, failure.localizedDescription)
        }
        #endif
        let previousURL = files.removeValue(forKey: audio.path)?.url
        if let previousURL {
            for key in Array(preparedOnsets.keys) where key.path == previousURL.path { preparedOnsets[key] = nil }
        }
        onError(error)
    }
    // Built by one producer, handed to the graph owner once. No node has an
    // engine while the worker owns it, including on cancellation.
    private struct UnattachedVoice: @unchecked Sendable {
        let player: SourcePlayer
        let gain: AVAudioUnitEffect
        let stretch: AVAudioUnitTimePitch?
        let rateClock: AVAudioUnitVarispeed?
        let prepared: JarasPreparedClip?
        let mixer: AVAudioMixerNode?

        init(format: AVAudioFormat, timing: JarasPreparedClipTiming, preparedSource: Bool,
             outputSliceFrames: AVAudioFrameCount) {
            player = SourcePlayer(legacy: !preparedSource)
            gain = JarasVoiceGain.makeNode()
            stretch = preparedSource ? nil : AVAudioUnitTimePitch()
            rateClock = preparedSource ? nil : AVAudioUnitVarispeed()
            prepared = preparedSource ? JarasPreparedClip(format: format, timing: timing) : nil
            mixer = preparedSource ? AVAudioMixerNode() : nil
            for node in ([player.node, stretch, rateClock] as [AVAudioNode?]).compactMap({ $0 }) {
                node.auAudioUnit.maximumFramesToRender = 8192
            }
            // Prepared items place this gate after conversion to the output rate.
            // The manual render graph sets the largest block it can ever request.
            gain.auAudioUnit.maximumFramesToRender = preparedSource ? outputSliceFrames : 8192
            player.volume = 0
            mixer?.outputVolume = 0
        }
    }

    private var voiceOutputSliceFrames: AVAudioFrameCount {
        guard engine.isInManualRenderingMode else { return 8192 }
        let limit = engine.manualRenderingMaximumFrameCount
        return limit > 0 ? limit : 8192
    }

    private func makeVoice(track: UUID, clip: AudioClip, file: AVAudioFile, preparedPlaybackFile: AVAudioFile? = nil,
                           nodes: UnattachedVoice? = nil) throws -> Voice {
        let usesPreparedSource = preparedSourceEnabled && file.processingFormat.channelCount <= 2
        let playbackFile = try usesPreparedSource ? file : preparedPlaybackFile ?? AVAudioFile(forReading: file.url)
        let parts = nodes ?? UnattachedVoice(format: file.processingFormat, timing: preparedTiming,
                                             preparedSource: usesPreparedSource, outputSliceFrames: voiceOutputSliceFrames)
        let player = parts.player, gain = parts.gain, stretch = parts.stretch, rateClock = parts.rateClock
        let pitch = clipPitches[clip.id] ?? 0
        let usesStretch = allowsTempoChanges || abs(clip.audioRate - 1) >= 0.000001 || abs(pitch) >= 0.000001
        if let node = player.node { engine.attach(node) }
        engine.attach(gain)
        if let stretch, let rateClock {
            configureStretch(stretch, clock: rateClock, rate: clip.audioRate, pitch: pitch)
            stretch.overlap = 8
            engine.attach(stretch); engine.attach(rateClock)
        }
        let bus = trackBus(for: track).input(for: clip)
        let inputBus = availableInputBus(track: track, node: bus)
        if usesStretch, let stretch, let rateClock {
            engine.connect(player.requiredNode, to: stretch, format: file.processingFormat)
            engine.connect(stretch, to: rateClock, format: file.processingFormat)
        }
        var voice = Voice(player: player, gain: gain, stretch: stretch, rateClock: rateClock, pitch: pitch, usesStretch: usesStretch, track: track, clip: clip, file: playbackFile)
        voice.mixInputBus = inputBus
        if let prepared = parts.prepared, let mix = parts.mixer {
            engine.attach(prepared.node); engine.attach(mix)
            engine.connect(prepared.node, to: mix, format: file.processingFormat)
            JarasVoiceGain.setStartHostTime(gain, hostTime: UInt64.max)
            voice.prepared = prepared; voice.preparedMix = mix
            // Convert source rates before the final item render gate. If the
            // converter follows that gate, buffered PCM can escape a fast Stop
            // and re-enter track delays after their state has been cleared.
            voice.preparedFormat = AVAudioFormat(standardFormatWithSampleRate: hardwareFormat.sampleRate, channels: 2)!
            preparedSourcesByPlayer[ObjectIdentifier(player)] = prepared
        }
        applyClipFX(clip.fx ?? emptyFX, to: &voice)
        engine.connect(gain, to: bus, fromBus: 0, toBus: inputBus, format: voice.processingFormat)
        return voice
    }
    private func availableInputBus(track: UUID, node: AVAudioMixerNode) -> AVAudioNodeBus {
        var occupied = Set<AVAudioNodeBus>()
        for reserved in subplayReserved.values { for voice in reserved where voice.track == track { occupied.insert(voice.mixInputBus) } }
        for voice in voices.values where voice.track == track { occupied.insert(voice.mixInputBus) }
        for tail in effectTails.values where tail.voice.track == track { occupied.insert(tail.voice.mixInputBus) }
        for voice in idleVoices[track] ?? [] { occupied.insert(voice.mixInputBus) }
        for voice in retiredVoices where voice.track == track { occupied.insert(voice.mixInputBus) }
        for (voice, _) in boundaryTails where voice.track == track { occupied.insert(voice.mixInputBus) }
        var inputBus: AVAudioNodeBus = 1
        while occupied.contains(inputBus) || engine.inputConnectionPoint(for: node, inputBus: inputBus) != nil { inputBus += 1 }
        return inputBus
    }
    private func takeVoice(track: UUID, clip: AudioClip, file: AVAudioFile, position: Double? = nil) throws -> Voice {
        func matches(_ voice: Voice) -> Bool {
            guard (voice.clip.frozenMIDI == true) == (clip.frozenMIDI == true),
                  voice.file.processingFormat.isEqual(file.processingFormat) else { return false }
            if let source = voice.prepared, let warmed = readySourcePreparations[ObjectIdentifier(source)],
               protectsPreparedSource(source) {
                guard let position else { return false }
                var candidate = voice
                candidate.file = file; candidate.clip = clip
                return sourcePreparation(candidate, position: position) == warmed
            }
            // Prepared sources support live rate/pitch changes without a new
            // graph. A previous BPM is not a reason to discard an idle voice.
            if voice.prepared != nil { return true }
            return abs(voice.clip.audioRate - clip.audioRate) < 0.000001 &&
                abs(voice.pitch - (clipPitches[clip.id] ?? 0)) < 0.000001 &&
                voice.usesStretch == (allowsTempoChanges || abs(clip.audioRate - 1) >= 0.000001 || abs(clipPitches[clip.id] ?? 0) >= 0.000001)
        }
        if !(idleVoices[track]?.contains(where: matches) ?? false),
           let retired = retiredVoices.firstIndex(where: { $0.track == track && matches($0) }) {
            // The outgoing head has already crossed its audible boundary and
            // is gated. Reclaim the needed track now rather than allocating a
            // replacement while hundreds wait in the one-per-tick cleanup queue.
            recycle(retiredVoices.remove(at: retired))
        }
        let pool = idleVoices[track] ?? []
        let ready = position.flatMap { position in
            pool.firstIndex { candidate in
                guard matches(candidate), let source = candidate.prepared,
                      let warmed = readySourcePreparations[ObjectIdentifier(source)] else { return false }
                var voice = candidate
                voice.clip = clip; voice.file = file
                return sourcePreparation(voice, position: position) == warmed
            }
        }
        let preferred = pool.firstIndex { $0.clip.id == clip.id && matches($0) }
        let reusable = pool.firstIndex { matches($0) && analysisEffects[$0.clip.id.uuidString]?.isEmpty != false }
        if let index = ready ?? preferred ?? reusable {
            // A cached AVAudioFile can outlive a removed/disconnected media
            // path. Open its replacement before taking ownership of the pooled
            // graph; a failed read must leave all attached nodes tracked so
            // they can be reused or released when the project closes.
            let playbackFile = pool[index].prepared != nil ? file
                : pool[index].file.url == file.url ? pool[index].file : try AVAudioFile(forReading: file.url)
            var voice = idleVoices[track]!.remove(at: index)
            voice.resetPreparedMixerIfNeeded()
            // A pooled player's render gate may have been suspended for an
            // entire song. Format converters can then report a fresh sample
            // count with an old host timestamp. Rebase this silent player before
            // scheduling; extrapolating that stale pair delays PCM by the idle time.
            let wasClockedWhileIdle = clockedIdlePlayers.remove(ObjectIdentifier(voice.player)) != nil
            if voice.player.isPlaying && !wasClockedWhileIdle {
                voice.stopSource()
                voiceClockAnchors[ObjectIdentifier(voice.player)] = nil
                voice.stretch?.auAudioUnit.reset()
                voice.rateClock?.auAudioUnit.reset()
                voice.effects?.resetTails()
            }
            voice.file = playbackFile
            voice.clip = clip
            voice.scheduledOnset = nil
            JarasVoiceGain.setRenderEnabled(voice.gain, enabled: true)
            voice.effects?.setPlaybackBoundary()
            if suspendedVoiceOutputs.remove(ObjectIdentifier(voice.gain)) != nil {
                engine.connect(voice.gain, to: trackBus(for: track).input(for: clip), fromBus: 0, toBus: voice.mixInputBus, format: voice.processingFormat)
            }
            voice.effects?.observe(analysisEffects[clip.id.uuidString] ?? [])
            applyClipFX(clip.fx ?? emptyFX, to: &voice)
            return voice
        }
        return try makeVoice(track: track, clip: clip, file: file)
    }
    private struct SourcePreparation: @unchecked Sendable, Equatable {
        let source: JarasPreparedClip
        let file: AVAudioFile
        let url: URL
        let first: Double, end: Double, rate: Double, pitch: Double, loopFirst: Double, loopEnd: Double
        let generation: UInt64
        static func == (left: Self, right: Self) -> Bool {
            left.source === right.source && left.url == right.url && left.first == right.first && left.end == right.end &&
                left.rate == right.rate && left.pitch == right.pitch && left.loopFirst == right.loopFirst && left.loopEnd == right.loopEnd
        }
        func perform(shortIdleStart: Bool = false, firstPageStart: Bool = false) throws {
            do {
                try source.prepare(url, sourceFrame: first, endFrame: end, rate: rate,
                                   pitch: pitch, loopStart: loopFirst, loopEnd: loopEnd,
                                   generation: generation, peakCache: WaveformCacheLocation.url(for: url),
                                   shortIdleStart: shortIdleStart, firstPageStart: firstPageStart, mediaHeader: firstPageStart ? file : nil)
            } catch let error as CocoaError where error.code == .userCancelled { throw CancellationError() }
        }
    }
    private func sourcePreparation(_ voice: Voice, position: Double) -> SourcePreparation? {
        guard let source = voice.prepared else { return nil }
        let clip = voice.clip, sampleRate = voice.file.processingFormat.sampleRate
        let first = floor((clip.sourceOffset + max(0, position - clip.startTime) * clip.audioRate) * sampleRate)
        let sourceEnd = (contiguousSourceEnd[clip.id] ?? (clip.sourceOffset + clip.duration * clip.audioRate)) * sampleRate
        let loopFirst = max(0, (clip.loopStart ?? 0) * sampleRate)
        let loopEnd = clip.loopLength.map { min(Double(voice.file.length), loopFirst + $0 * sampleRate) } ?? 0
        return SourcePreparation(source: source, file: voice.file, url: voice.file.url, first: first,
            end: loopEnd > loopFirst ? sourceEnd : min(Double(voice.file.length), sourceEnd),
            rate: clip.audioRate, pitch: Double(clipPitches[clip.id] ?? voice.pitch) / 100,
            loopFirst: loopFirst, loopEnd: loopEnd, generation: preparedTiming.mediaPreparationGeneration)
    }
    private func prepareSource(_ voice: Voice, position: Double) throws {
        guard let request = sourcePreparation(voice, position: position) else { return }
        if readySourcePreparations.removeValue(forKey: ObjectIdentifier(request.source)) == request { return }
        try request.perform()
    }
    func advanceMediaPreparationGeneration() {
        preparedTiming.advanceMediaPreparationGeneration()
        JarasDeferWaveformSeekIndex()
        if seekDestination.progressivePosition != nil { seekDestination.cancel() }
        #if os(macOS)
        if idleCursorDebounce != nil { cancelVoicePreparation() }
        #endif
        if voicePreparation != nil { cancelVoicePreparation() }
    }
    func cancelDestinationPreparations() {
        subplayDestination.cancel()
        seekDestination.cancel()
        beatDestination.cancel()
    }

    private func protectsPreparedSource(_ source: JarasPreparedClip) -> Bool {
        let id = ObjectIdentifier(source)
        return seekDestination.warmSources.contains(id) || subplayDestination.warmSources.contains(id)
            || beatDestination.warmSources.contains(id)
    }

    func pendingSubplayPreparation(_ snapshot: ShowSnapshot, revision: UInt64) -> Task<Void, Never>? {
        guard !snapshot.transport.subPlay.playing else { return nil }
        return prepareDestination(subplayDestination, snapshot, revision: revision, position: snapshot.transport.subPlay.position)
    }

    func pendingSeekPreparation(_ snapshot: ShowSnapshot, revision: UInt64, position: Double) -> Task<Void, Never>? {
        JarasDeferWaveformSeekIndex()
        let key = idlePreparationKey(song: snapshot.transport.songId, position: position, revision: revision)
        if seekDestination.key == key, seekDestination.progressivePosition == position { return seekDestination.onsetReady }
        if prepareProgressiveStart(snapshot, revision: revision, position: position) { return seekDestination.onsetReady }
        return prepareDestination(seekDestination, snapshot, revision: revision, position: position)
    }
    private func prepareProgressiveStart(_ snapshot: ShowSnapshot, revision: UInt64, position: Double) -> Bool {
        guard realtime, usesManualHardwareOutput, preparedSourceEnabled, self.revision == revision, directory != nil,
              !snapshot.transport.subPlay.playing,
              let song = snapshot.project.songs.first(where: { $0.id == snapshot.transport.songId }) else { return false }
        let playing = snapshot.transport.playing
        let scope = song.playbackScope(snapshot.transport, head: playing ? 1 : 0, destination: playing ? position : nil)
        let candidates = playbackClipIndex.candidates(at: position, lookahead: 2).filter {
            let clip = clips[$0].1
            guard let path = clip.audioFile?.path else { return false }
            return mediaPathIsAvailable(path) && !failedPlaybackFiles.contains(path) && scope.allows(fragmentPlaybackStarts[clip.id])
        }
        guard !candidates.isEmpty, candidates.allSatisfy({ index in
            let clip = clips[index].1
            guard let path = clip.audioFile?.path else { return false }
            #if os(macOS)
            let file = mediaReservations[path]?.header ?? files.file(for: path)
            #else
            let file = files.file(for: path)
            #endif
            let compatible = file.map { $0.processingFormat.channelCount <= 2 } ??
                ["wav", "wave", "aiff", "aif", "mp3", "flac", "m4a", "aac", "ogg", "oga", "opus"].contains(URL(fileURLWithPath: path).pathExtension.lowercased())
            return !clip.isProjectionMedia && compatible &&
                clip.audioRate == 1 && (clipPitches[clip.id] ?? 0) == 0
        }) else { return false }
        cancelVoicePreparation()
        #if os(macOS)
        mediaReservationTask?.cancel()
        mediaReservationNeedsRefresh = true
        #endif
        return prepareDestination(seekDestination, snapshot, revision: revision, position: position,
                                  progressive: true) != nil
    }

    /// Reserve silent nodes until the decoder has finished. The outgoing head
    /// remains available while another destination is being prepared.
    private func prepareDestination(_ destination: DestinationPreparation, _ snapshot: ShowSnapshot,
                                    revision: UInt64, position: Double, progressive: Bool = false) -> Task<Void, Never>? {
        guard realtime, preparedSourceEnabled, snapshot.transport.playing || progressive,
              self.revision == revision, let directory = self.directory,
              let song = snapshot.project.songs.first(where: { $0.id == snapshot.transport.songId }) else { return nil }
        let key = idlePreparationKey(song: song.id, position: position, revision: revision)
        if destination.key == key { return destination.task }
        destination.cancel()
        let generation = destination.generation
        destination.key = key
        // Incoming heads use the destination's attachment bounds; a manual
        // seek also clears Ignore Next in the transport before it is committed.
        let playing = snapshot.transport.playing
        let scope = song.playbackScope(snapshot.transport, head: playing ? 1 : 0, destination: playing ? position : nil)
        let candidates = playbackClipIndex.candidates(at: position, lookahead: 2).filter {
            let clip = clips[$0].1
            guard let path = clip.audioFile?.path else { return false }
            return mediaPathIsAvailable(path) && !failedPlaybackFiles.contains(path) && scope.allows(fragmentPlaybackStarts[clip.id])
        }.map { clips[$0] }
        guard !candidates.isEmpty else { return nil }
        if progressive {
            // All audible stems covering the cursor start at the same hardware time.
            // Later items and muted stems may finish opening after this boundary.
            let onsets = candidates.compactMap { track, clip -> UUID? in
                guard clip.startTime <= position, position < clip.startTime + clip.duration, clip.muted != true,
                      !(automatedMix[track]?.mute ?? tracks[track]?.mute ?? false) ||
                        trackBuses[track].map({ $0.hasPreFaderSend || $0.hasPreFXSend }) == true,
                      soloAudibleTracks?.contains(track) ?? true, !soloRoutingOnlyTracks.contains(track) else { return nil }
                return clip.id
            }
            destination.armOnset(Set(onsets))
            destination.progressivePosition = position
            destination.progressiveFromPlayback = playing
            #if os(macOS)
            // Let already mixed audio drain on the device clock during a live seek.
            // Sessions with short device buffers, live inputs or external effects retain their reserve.
            if playing, let output = bufferedOutput, voices.count <= 32, onsets.count <= 32,
               Double(AudioDeviceSettings.shared.bufferFrames) >= hardwareFormat.sampleRate * 0.010,
               inputMonitors.isEmpty, recordingTaps.isEmpty, !hasPadPlayback, !instrumentRenderPending, !liveRenderPending,
               !masterEffects.hasClockedEffects, !trackBuses.values.contains(where: { $0.effects.hasClockedEffects }) {
                destination.usesShortOutputReserve = true
                output.setPreparingSeek(true)
            }
            #endif
            destination.progressiveClips = Dictionary(candidates.map { ($0.1.id, .pending) }, uniquingKeysWith: { first, _ in first })
        }
        if progressive { JarasBeginMediaStartup() }
        let batchBegan = ProcessInfo.processInfo.systemUptime
        destination.task = Task { @MainActor [weak self] in
            var completed = false
            defer {
                if progressive { JarasEndMediaStartup() }
                if let self {
                    let reserved = self.subplayReserved.removeValue(forKey: generation) ?? []
                    for voice in reserved where voice.gain.engine === self.engine {
                        if self.directory == directory, self.tracks[voice.track] != nil {
                            self.idleVoices[voice.track, default: []].insert(voice, at: 0)
                        } else { self.detach(voice) }
                    }
                    if destination.generation == generation {
                        if completed {
                            destination.task = nil
                            destination.finishOnset()
                        } else {
                            destination.cancel()
                        }
                    }
                }
            }
            #if os(macOS)
            guard let requests = self?.unopenedMediaHeaders(candidates, in: directory) else { return }
            if !progressive && !requests.isEmpty {
                // A cold USB handle can take longer to open than to prime.
                // Open independent files together instead of awaiting each
                // header before the next destination track can start.
                let headers = await Self.readMediaHeaders(requests, priority: .userInitiated)
                guard !Task.isCancelled, let self, destination.generation == generation,
                      self.directory == directory, self.revision == revision else { return }
                for header in headers { self.files.remember(header.file, for: header.path) }
            }
            #endif
            // Replenish a slot as soon as any independent reader finishes.
            // A slow file must not leave the entire next batch waiting.
            let parallelism = progressive ? AudioFileRead.transportPreparationParallelism : Self.mediaPreparationParallelism
            let profile = progressive && ProcessInfo.processInfo.environment["CATLIVE_PROFILE_LAYOUT"] == "1"
            if profile { NSLog("CATLIVE_STARTUP_WORKERS %d", parallelism) }
            var ready: [JarasPreparedClip] = []
            @MainActor func fail(_ clip: AudioClip, _ error: Error) {
                guard !Task.isCancelled, let self, destination.generation == generation,
                      self.directory == directory, self.revision == revision else { return }
                if let media = clip.audioFile, !(error is CancellationError) {
                    if clip.isProjectionMedia && AudioFileRead.isVideoWithoutAudio(error) {
                        self.silentVideoFiles.insert(media.path)
                    } else { try? self.handlePlaybackMediaFailure(error, audio: media) }
                }
                if progressive { destination.progressiveClips[clip.id] = nil; destination.readyForOnset(clip.id) }
            }
            @MainActor func stage(_ track: UUID, _ clip: AudioClip, _ opened: IdleMedia) throws -> (SourcePreparation, Double)? {
                try Task.checkCancellation()
                guard let self, destination.generation == generation, self.directory == directory,
                      self.revision == revision, let path = clip.audioFile?.path else { return nil }
                self.files.remember(opened.file, for: path)
                let live = progressive && destination.progressiveCommitted ? self.presentationPosition(
                    head: 0, sampledAt: ProcessInfo.processInfo.systemUptime) ?? position : position
                let onset = max(clip.startTime, position, live)
                if progressive && onset >= clip.startTime + clip.duration {
                    destination.progressiveClips[clip.id] = nil
                    return nil
                }
                var voice = try self.takeVoice(track: track, clip: clip, file: opened.file, position: progressive ? onset : nil)
                if progressive { voice.pitch = 0 }
                JarasVoiceGain.setRenderEnabled(voice.gain, enabled: false)
                self.subplayReserved[generation, default: []].append(voice)
                guard let request = self.sourcePreparation(voice, position: onset) else {
                    if progressive { destination.progressiveClips[clip.id] = nil }
                    return nil
                }
                self.readySourcePreparations[ObjectIdentifier(request.source)] = nil
                return (request, onset)
            }
            @MainActor func accept(_ request: SourcePreparation, _ clip: AudioClip, _ onset: Double) {
                guard !Task.isCancelled, let self, destination.generation == generation,
                      self.directory == directory, self.revision == revision else { return }
                let owner = ObjectIdentifier(request.source)
                self.readySourcePreparations[owner] = request
                if progressive, let index = self.subplayReserved[generation]?.firstIndex(where: { $0.prepared === request.source }),
                   let voice = self.subplayReserved[generation]?.remove(at: index) {
                    destination.warmSources.insert(owner)
                    destination.progressiveClips[clip.id] = .ready(position: onset)
                    self.idleVoices[voice.track, default: []].insert(voice, at: 0)
                }
                ready.append(request.source)
                destination.readyForOnset(clip.id)
            }
            await withTaskGroup(of: Void.self) { group in
                defer { group.cancelAll() }
                var inFlight = 0
                #if os(macOS)
                // Start cached/reserved stems before waiting for a first
                // header read on any other file.
                let cold = Set(requests.map(\.path))
                let ordered = progressive && !cold.isEmpty
                    ? candidates.filter { !cold.contains($0.1.audioFile?.path ?? "") }
                        + candidates.filter { cold.contains($0.1.audioFile?.path ?? "") } : candidates
                #else
                let ordered = candidates
                #endif
                let onsets = destination.onsetClips
                let prioritized = onsets.isEmpty ? ordered :
                    ordered.filter { onsets.contains($0.1.id) } + ordered.filter { !onsets.contains($0.1.id) }
                for (track, clip) in prioritized {
                    guard !Task.isCancelled, let self, self.directory == directory, self.revision == revision else { return }
                    guard let media = clip.audioFile, !self.failedPlaybackFiles.contains(media.path),
                          !clip.isProjectionMedia || !self.silentVideoFiles.contains(media.path) else {
                        destination.readyForOnset(clip.id); continue
                    }
                    let path = media.path
                    #if os(macOS)
                    let reservedHeader = self.mediaReservations[path]?.header
                    #else
                    let reservedHeader: AVAudioFile? = nil
                    #endif
                    let cached = (reservedHeader ?? self.files.file(for: path)).map {
                        IdleMedia(file: $0, playbackFile: $0, first: 0, frames: 0)
                    }
                    group.addTask(priority: .userInitiated) {
                        do {
                            let dispatched = ProcessInfo.processInfo.systemUptime
                            let opened: IdleMedia
                            if let cached { opened = cached }
                            else {
                                opened = try await AudioFileRead.prepare(forTransport: progressive) { cancelled in
                                    let reader = try AudioFileRead.openMedia(directory.projectMedia(path), cancelled: cancelled)
                                    return IdleMedia(file: reader, playbackFile: reader, first: 0, frames: 0)
                                }
                            }
                            let headerReady = ProcessInfo.processInfo.systemUptime
                            guard let (request, onset) = try await stage(track, clip, opened) else {
                                await MainActor.run {
                                    if destination.generation == generation { destination.readyForOnset(clip.id) }
                                }
                                return
                            }
                            let graphReady = ProcessInfo.processInfo.systemUptime
                            if progressive {
                                try await AudioFileRead.prepare(forTransport: true) { cancelled in
                                    if cancelled() { throw CancellationError() }
                                    try request.perform(shortIdleStart: true, firstPageStart: true)
                                }
                            } else {
                                try Task.checkCancellation()
                                try request.perform()
                            }
                            let decoded = ProcessInfo.processInfo.systemUptime
                            await accept(request, clip, onset)
                            if profile {
                                NSLog("CATLIVE_STARTUP_STEM file=%@ queued=%.2fms header=%.2fms graph=%.2fms prepare=%.2fms ready=%.2fms",
                                      request.url.lastPathComponent, (dispatched - batchBegan) * 1000,
                                      (headerReady - dispatched) * 1000, (graphReady - headerReady) * 1000,
                                      (decoded - graphReady) * 1000, (ProcessInfo.processInfo.systemUptime - batchBegan) * 1000)
                            }
                        } catch { await fail(clip, error) }
                    }
                    inFlight += 1
                    if inFlight == parallelism {
                        _ = await group.next()
                        inFlight -= 1
                    }
                }
                await group.waitForAll()
            }
            guard !Task.isCancelled, let self, destination.generation == generation,
                  self.directory == directory, self.revision == revision else { return }
            if !progressive {
                destination.warmSources = Set((self.subplayReserved[generation] ?? []).compactMap {
                    $0.prepared.map(ObjectIdentifier.init)
                })
            }
            // Read the first playable window of every stem before any
            // background worker extends it to the full rolling reserve.
            if destination !== self.seekDestination {
                for source in ready { source.prefillReserve() }
            }
            completed = true
        }
        return destination.task
    }
    private func idlePreparationKey(song: UUID?, position: Double, revision: UInt64) -> String {
        "\(song?.uuidString ?? "")/\(revision)/\(position)"
    }
    #if os(macOS)
    private func scheduleLightIdleCursor(position: Double, revision: UInt64, key: String) {
        guard idleCursorDebounce == nil, preparationKey != key else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let delay: UInt64 = now - lastIdleCursorPreparation < 0.12 ? 100_000_000 : 0
        lastIdleCursorPreparation = now
        idleCursorDebounce = Task(priority: .utility) { @MainActor [weak self] in
            if delay > 0 { do { try await Task.sleep(nanoseconds: delay) } catch { return } }
            guard !Task.isCancelled else { return }
            guard let self, self.lightIdleCursorKey == key, !self.transportWasRunning else { return }
            self.idleCursorDebounce = nil
            self.prepareIdleVoices(position: position, revision: revision, afterStop: false, shortIdleStart: true)
        }
    }
    private var lastIdleCursorPreparation: TimeInterval = 0
    #endif
    private func prepareIdleVoices(position: Double, revision: UInt64, afterStop: Bool, shortIdleStart: Bool = false) {
        let key = idlePreparationKey(song: songID, position: position, revision: revision)
        guard preparationKey != key else { return }
        cancelVoicePreparation(); preparationKey = key
        let generation = preparationGeneration
        if onsetPreparationKey != key { preparedOnsets.removeAll(keepingCapacity: true); onsetPreparationKey = key }
        let candidates: [(UUID, AudioClip)] = playbackClipIndex.candidates(at: position).compactMap { index in
            let entry = clips[index]
            guard let path = entry.1.audioFile?.path, mediaPathIsAvailable(path), !failedPlaybackFiles.contains(path),
                  !entry.1.isProjectionMedia || !silentVideoFiles.contains(path) else { return nil }
            return entry
        }
        #if os(macOS)
        bufferedOutput?.setPlaybackSourceCount(UInt(candidates.count))
        #endif
        if candidates.isEmpty && clockedIdlePlayers.isEmpty { return }
        // Large sessions need both sides of the next transition ready before
        // playback. Preparing a second graph at a short loop boundary is late.
        let reserveTransition = !shortIdleStart && preparedSourceEnabled && candidates.count >= 32
        let upcoming = reserveTransition ? candidates.flatMap { [$0, $0] } : candidates
        // Idle warming starts at a lower priority just after Stop. A new Play
        // awaiting this task can boost it through the existing preparation gate.
        let priority: TaskPriority = afterStop || shortIdleStart ? .utility : .userInitiated
        voicePreparation = Task(priority: priority) { @MainActor [weak self] in
            #if os(macOS)
            let logTiming = ProcessInfo.processInfo.environment["CATLIVE_BUFFERED_MAC_AUDIO_DIAGNOSTICS"] == "1"
            let startedAt = ProcessInfo.processInfo.systemUptime
            var mediaTime = 0.0, sourceTime = 0.0, allocationTime = 0.0, graphTime = 0.0
            #endif
            defer {
                if let self {
                    for voice in self.subplayReserved.removeValue(forKey: generation) ?? [] where voice.gain.engine === self.engine {
                        if self.tracks[voice.track] != nil { self.idleVoices[voice.track, default: []].append(voice) }
                        else { self.detach(voice) }
                    }
                }
                #if os(macOS)
                if let self, self.preparationGraphGeneration == generation {
                    self.preparationGraphGeneration = nil
                    if self.deviceSessionActive, self.directory != nil {
                        do { try self.startEngineIfNeeded() } catch { self.onError(error) }
                    }
                }
                #endif
                if self?.preparationGeneration == generation { self?.voicePreparation = nil }
                self?.refreshGraphRendering()
                #if os(macOS)
                if logTiming {
                    NSLog("CATLIVE_PLAY_PREPARATION sources=%d slots=%d total=%.1fms media=%.1fms source=%.1fms allocation=%.1fms graph=%.1fms cancelled=%@",
                          candidates.count, upcoming.count, (ProcessInfo.processInfo.systemUptime - startedAt) * 1000,
                          mediaTime * 1000, sourceTime * 1000, allocationTime * 1000, graphTime * 1000, Task.isCancelled ? "yes" : "no")
                }
                #endif
            }
            #if os(macOS)
            if let self, !shortIdleStart, self.preparedSourceEnabled, self.bufferedOutput != nil,
               ProcessInfo.processInfo.environment["CATLIVE_COLD_GRAPH_PREPARATION"] != "0",
               !self.renderEnabled, self.voices.isEmpty, self.idleVoices.isEmpty,
               !upcoming.isEmpty {
                self.preparationGraphGeneration = generation
                self.bufferedOutput?.suspendGraph()
                self.engine.stop()
            }
            #endif
            #if os(macOS)
            if let self, self.preparedSourceEnabled, let directory = self.directory {
                // Video and unsupported sources keep their cancellable fallback.
                let requests = self.unopenedMediaHeaders(candidates, in: directory)
                if !requests.isEmpty {
                    let began = logTiming ? ProcessInfo.processInfo.systemUptime : 0
                    let headers = await Self.readMediaHeaders(requests, priority: priority)
                    if logTiming { mediaTime += ProcessInfo.processInfo.systemUptime - began }
                    guard !Task.isCancelled, self.preparationGeneration == generation,
                          self.directory == directory, !self.transportWasRunning else { return }
                    for header in headers { self.files.remember(header.file, for: header.path) }
                }
            }
            #endif
            var required: [UUID: [(AVAudioFormat, Double)]] = [:]
            var preparedPlayers = Set<ObjectIdentifier>()
            var playersToWarm: [Voice] = []
            var pending: [(voice: Voice, request: SourcePreparation)] = []
            var idleSourcesToPrefill: [JarasPreparedClip] = []
            let parallelism = Self.mediaPreparationParallelism
            @MainActor func finishBatch() async {
                guard let self, !Task.isCancelled, self.preparationGeneration == generation,
                      !self.transportWasRunning else { return }
                #if os(macOS)
                let sourceStarted = logTiming ? ProcessInfo.processInfo.systemUptime : 0
                defer { if logTiming { sourceTime += ProcessInfo.processInfo.systemUptime - sourceStarted } }
                #endif
                let work = pending.compactMap { entry -> (request: SourcePreparation, clip: AudioClip, index: Int)? in
                    var voice = entry.voice
                    guard let index = self.idleVoices[voice.track]?.firstIndex(where: { $0.player === voice.player })
                    else { return nil }
                    self.idleVoices[voice.track]!.remove(at: index)
                    voice.resetPreparedMixerIfNeeded()
                    self.subplayReserved[generation, default: []].append(voice)
                    self.readySourcePreparations[ObjectIdentifier(entry.request.source)] = nil
                    return (entry.request, voice.clip, index)
                }
                pending.removeAll(keepingCapacity: true)
                await withTaskGroup(of: (Int, Result<Void, Error>).self) { group in
                    for (index, entry) in work.enumerated() {
                        let request = entry.request
                        group.addTask(priority: priority) {
                            (index, Result { try Task.checkCancellation(); try request.perform(shortIdleStart: shortIdleStart) })
                        }
                    }
                    for await (index, result) in group {
                        guard !Task.isCancelled, self.preparationGeneration == generation else { continue }
                        let entry = work[index]
                        switch result {
                        case .success:
                            self.readySourcePreparations[ObjectIdentifier(entry.request.source)] = entry.request
                            idleSourcesToPrefill.append(entry.request.source)
                        case .failure(let error):
                            guard let media = entry.clip.audioFile, !(error is CancellationError) else { continue }
                            if entry.clip.isProjectionMedia && AudioFileRead.isVideoWithoutAudio(error) {
                                self.silentVideoFiles.insert(media.path)
                            } else if self.realtime {
                                try? self.handlePlaybackMediaFailure(error, audio: media)
                            } else { self.onError(error) }
                        }
                    }
                }
                // Keep each graph reserved until its child has fully drained.
                // Restore selection order even with multiple clips on a track.
                let reserved = self.subplayReserved.removeValue(forKey: generation) ?? []
                for (voice, entry) in zip(reserved.reversed(), work.reversed()) where voice.gain.engine === self.engine {
                    if self.tracks[voice.track] != nil {
                        let index = min(entry.index, self.idleVoices[voice.track, default: []].count)
                        self.idleVoices[voice.track, default: []].insert(voice, at: index)
                    } else { self.detach(voice) }
                }
            }
            var yieldedAt = ProcessInfo.processInfo.systemUptime
            for (track, clip) in upcoming {
                // Bound control-thread work without forcing a complete SwiftUI
                // layout between every cached metadata/voice preparation.
                if ProcessInfo.processInfo.systemUptime - yieldedAt >= 0.008 {
                    await Task.yield()
                    yieldedAt = ProcessInfo.processInfo.systemUptime
                }
                guard !Task.isCancelled, let self, self.preparationKey == key, self.preparationGeneration == generation,
                      self.latestPlayback?.snapshot.transport.playing != true,
                      self.latestPlayback?.snapshot.transport.subPlay.playing != true else { return }
                do {
                    let source = clip.audioFile!
                    if self.failedPlaybackFiles.contains(source.path) { continue }
                    if clip.isProjectionMedia && self.silentVideoFiles.contains(source.path) { continue }
                    guard let directory = self.directory else { return }
                    // Prepared sources only inspect this file's metadata. Keep
                    // one reference per media path; their PCM reader is shared
                    // separately. Legacy players still own mutable readers.
                    let url = self.files.file(for: source.path)?.url ?? directory.projectMedia(source.path)
                    let transportStart = self.realtime
                    let allowsPreparedSource = self.preparedSourceEnabled
                    let cachedFile = allowsPreparedSource ? self.files.file(for: source.path).flatMap {
                        $0.processingFormat.channelCount <= 2 ? $0 : nil
                    } : nil
                    let media: IdleMedia
                    if let file = cachedFile {
                        // Prepared playback computes its source cursor below.
                        // This cached entry needs no PCM/onset read. Avoid a
                        // serial disk-queue round trip for every reserved voice.
                        media = IdleMedia(file: file, playbackFile: file, first: 0, frames: 0)
                    } else {
                    #if os(macOS)
                    let mediaStarted = logTiming ? ProcessInfo.processInfo.systemUptime : 0
                    defer { if logTiming { mediaTime += ProcessInfo.processInfo.systemUptime - mediaStarted } }
                    #endif
                    media = try await AudioFileRead.prepare { cancelled in
                        let file = try cachedFile ?? AudioFileRead.openMedia(url, cancelled: cancelled)
                        let rate = file.processingFormat.sampleRate
                        var first = AVAudioFramePosition((clip.sourceOffset + max(0, position - clip.startTime) * clip.audioRate) * rate)
                        var available = file.length - first
                        if let length = clip.loopLength {
                            let loopFirst = max(0, AVAudioFramePosition((clip.loopStart ?? 0) * rate))
                            let loopEnd = min(file.length, loopFirst + AVAudioFramePosition(length * rate))
                            let frames = loopEnd - loopFirst
                            if frames > 0 {
                                first = loopFirst + ((first - loopFirst) % frames + frames) % frames
                                available = loopEnd - first
                            }
                        }
                        if cancelled() { throw CancellationError() }
                        if allowsPreparedSource && file.processingFormat.channelCount <= 2 {
                            return IdleMedia(file: file, playbackFile: file, first: first, frames: 0)
                        }
                        let playbackFile = try AVAudioFile(forReading: file.url)
                        var media = IdleMedia(file: file, playbackFile: playbackFile, first: first, frames: 0)
                        if first >= 0, available > 0 {
                            media.frames = AVAudioFrameCount(min(available, Int64(ceil(rate * 0.1))))
                            media.onset = try Self.readOnset(file: file, first: first, frames: media.frames)
                            #if os(macOS)
                            if transportStart {
                                media.startOnset = first > 0 ? media.onset
                                    : try Self.readOnset(file: file, first: first, frames: media.frames, transportStart: true)
                            }
                            #endif
                        }
                        if cancelled() { throw CancellationError() }
                        return media
                    }
                    }
                    guard !Task.isCancelled, self.preparationGeneration == generation, self.preparationKey == key,
                          self.directory == directory, !self.transportWasRunning else { return }
                    let file = media.file
                    self.files.remember(file, for: source.path)
                    required[track, default: []].append((file.processingFormat, clip.audioRate))
                    let count = required[track]!.filter { $0.0.isEqual(file.processingFormat) && (allowsPreparedSource || abs($0.1 - clip.audioRate) < 0.000001) }.count
                    let ready = self.idleVoices[track, default: []].filter { $0.file.processingFormat.isEqual(file.processingFormat) && ($0.prepared != nil || abs($0.clip.audioRate - clip.audioRate) < 0.000001) }.count
                    if let onset = media.onset {
                        let onsetKey = OnsetKey(path: file.url.path, first: media.first, frames: media.frames)
                        self.preparedOnsets[onsetKey] = onset
                        #if os(macOS)
                        if let startOnset = media.startOnset {
                            // Play uses the short anti-click ramp even at file
                            // frame zero. Prepare that distinct onset while idle,
                            // keeping natural future/queued attacks untouched.
                            let startKey = OnsetKey(path: file.url.path, first: media.first, frames: media.frames, transportStart: true)
                            self.preparedOnsets[startKey] = startOnset
                        }
                        #endif
                    }
                    if ready < count {
                        let format = file.processingFormat
                        let timing = self.preparedTiming
                        let preparedSource = allowsPreparedSource && format.channelCount <= 2
                        let outputSliceFrames = self.voiceOutputSliceFrames
                        #if os(macOS)
                        let allocationStarted = logTiming ? ProcessInfo.processInfo.systemUptime : 0
                        #endif
                        let nodes = await Task.detached(priority: priority) {
                            UnattachedVoice(format: format, timing: timing, preparedSource: preparedSource,
                                            outputSliceFrames: outputSliceFrames)
                        }.value
                        guard !Task.isCancelled, self.preparationGeneration == generation, self.preparationKey == key,
                              self.directory == directory, !self.transportWasRunning else { return }
                        #if os(macOS)
                        if logTiming { allocationTime += ProcessInfo.processInfo.systemUptime - allocationStarted }
                        let graphStarted = logTiming ? ProcessInfo.processInfo.systemUptime : 0
                        defer { if logTiming { graphTime += ProcessInfo.processInfo.systemUptime - graphStarted } }
                        #endif
                        let voice = try self.makeVoice(track: track, clip: clip, file: file, preparedPlaybackFile: media.playbackFile, nodes: nodes)
                        JarasVoiceGain.setRenderEnabled(voice.gain, enabled: false)
                        self.idleVoices[track, default: []].append(voice)
                        #if os(iOS)
                        do { try self.warmIdleVoice(voice) }
                        catch { self.onError(error); return }
                        #endif
                    }
                    if var voice = self.idleVoices[track, default: []].filter({
                        $0.file.processingFormat.isEqual(file.processingFormat) && ($0.prepared != nil || abs($0.clip.audioRate - clip.audioRate) < 0.000001)
                    }).prefix(count).last, voice.prepared != nil {
                        voice.clip = clip; voice.file = file
                        if let request = self.sourcePreparation(voice, position: max(position, clip.startTime)),
                           self.readySourcePreparations[ObjectIdentifier(request.source)] != request {
                            pending.append((voice, request))
                            if pending.count == parallelism { await finishBatch() }
                        }
                        continue
                    }
                    #if os(macOS)
                    if self.realtime, self.deviceSessionActive, self.outputAllowed, abs(clip.audioRate - 1) < 0.000001,
                       let voice = self.idleVoices[track, default: []].filter({
                           $0.file.processingFormat.isEqual(file.processingFormat) && ($0.prepared != nil || abs($0.clip.audioRate - clip.audioRate) < 0.000001)
                       }).prefix(count).last {
                        let identity = ObjectIdentifier(voice.player)
                        preparedPlayers.insert(identity)
                        if !self.clockedIdlePlayers.contains(identity) {
                            playersToWarm.append(voice)
                        }
                    }
                    #endif
                } catch {
                    guard !Task.isCancelled, self.preparationGeneration == generation, self.preparationKey == key,
                          !(error is CancellationError) else { return }
                    if clip.isProjectionMedia, AudioFileRead.isVideoWithoutAudio(error) {
                        self.silentVideoFiles.insert(clip.audioFile!.path); continue
                    }
                    if self.realtime {
                        try? self.handlePlaybackMediaFailure(error, audio: clip.audioFile!)
                    } else { self.onError(error) }
                    // Keep warming valid stems after an inaccessible source.
                    continue
                }
            }
            if !pending.isEmpty { await finishBatch() }
            guard !Task.isCancelled, self?.preparationGeneration == generation else { return }
            if !shortIdleStart {
                for source in idleSourcesToPrefill { source.prefillReserve() }
            }
            #if os(macOS)
            guard !Task.isCancelled, let self, self.preparationGeneration == generation, !self.transportWasRunning else { return }
            // Only the current cursor's imminent sources remain clocked. Do not
            // keep every previously visited song's processors rendering silence.
            for pooled in self.idleVoices.values {
                for voice in pooled {
                    let identity = ObjectIdentifier(voice.player)
                    if self.clockedIdlePlayers.contains(identity), !preparedPlayers.contains(identity) {
                        self.clockedIdlePlayers.remove(identity)
                        voice.stopSource()
                        JarasVoiceGain.setRenderEnabled(voice.gain, enabled: false)
                    }
                }
            }
            do {
                if self.preparationGraphGeneration == generation {
                    self.preparationGraphGeneration = nil
                    // Pull the finished topology once while every source is
                    // stopped. The final host gate suppresses item generators
                    // too; no PCM cursor advances during converter warmup.
                    let warming = self.idleVoices.values.flatMap { $0 }.filter { $0.prepared != nil }
                    let levels = warming.map(\.volume)
                    for voice in warming {
                        voice.volume = 1
                        JarasVoiceGain.setStartHostTime(voice.gain, hostTime: UInt64.max)
                        JarasVoiceGain.setRenderEnabled(voice.gain, enabled: true)
                    }
                    defer {
                        for (voice, level) in zip(warming, levels) {
                            voice.volume = level
                            JarasVoiceGain.setRenderEnabled(voice.gain, enabled: false)
                        }
                        self.refreshGraphRendering()
                    }
                    self.setGraphRenderEnabled(true)
                    try self.startEngineIfNeeded()
                }
                // Finish graph edits before starting these clocks. Connecting
                // another source while earlier ones are warming can invalidate
                // their format-converter epochs before the first Play.
                for voice in playersToWarm where voice.player.isPlaying { voice.stopSource() }
                // The first stopped update may activate the device after its
                // routes were gated. A warm source needs an actual render pull.
                if !playersToWarm.isEmpty { self.setGraphRenderEnabled(true) }
                try self.warmPlayers(playersToWarm, restoringLevels: false)
                self.clockedIdlePlayers.formUnion(preparedPlayers)
            } catch { self.onError(error) }
            #endif
        }
    }
    #if os(iOS)
    /// Exercise cold decoder/stretch/FX paths while stopped, before the first
    /// audible deadline. A finite silent buffer bounds CPU work and never touches
    /// the source file, transport position or the user's first transient.
    private func warmIdleVoice(_ voice: Voice) throws {
        guard voice.prepared == nil, realtime, deviceSessionActive, outputAllowed, !transportWasRunning else { return }
        // Opening a document rebuilds and stops the engine. Do not postpone its
        // first render until Play or the one-second device-health timer.
        try startEngineIfNeeded()
        guard let silence = AVAudioPCMBuffer(pcmFormat: voice.file.processingFormat, frameCapacity: 4096) else { return }
        silence.frameLength = silence.frameCapacity
        for buffer in UnsafeMutableAudioBufferListPointer(silence.mutableAudioBufferList) {
            if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
        }
        voice.volume = 0
        JarasVoiceGain.setRenderEnabled(voice.gain, enabled: true)
        voice.player.scheduleBuffer(silence)
        voice.player.play()
        let player = voice.player, track = voice.track
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard let self,
                  let idle = self.idleVoices[track]?.first(where: { $0.player === player }) else { return }
            // A Play may already have taken this voice. Only pooled sources can
            // be silenced here; never change an active player's render gate.
            JarasVoiceGain.setRenderEnabled(idle.gain, enabled: false)
        }
    }
    #endif
    static func requiresSourceClockRenewal(source: AVAudioTime?, reference: AVAudioTime?, latency: Double) -> Bool {
        guard let source, let reference, source.isHostTimeValid, reference.isHostTimeValid,
              reference.hostTime > source.hostTime else { return false }
        let age = AVAudioTime.seconds(forHostTime: reference.hostTime - source.hostTime)
        return age > max(0.1, max(0, latency) + 0.05)
    }
    private func preparePlayerWarmup(_ voice: Voice) {
        JarasVoiceGain.setRenderEnabled(voice.gain, enabled: true)
        guard let silence = AVAudioPCMBuffer(pcmFormat: voice.file.processingFormat, frameCapacity: 256) else { return }
        silence.frameLength = 256
        for buffer in UnsafeMutableAudioBufferListPointer(silence.mutableAudioBufferList) {
            if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
        }
        voice.player.scheduleBuffer(silence, at: nil, options: .loops)
    }
    private func capturePlayerClock(_ voice: Voice) {
        guard let node = voice.player.lastRenderTime, node.isSampleTimeValid,
              let player = voice.player.playerTime(forNodeTime: node) else { return }
        #if os(macOS)
        // With mixed sample rates, a continuously running player's synthetic
        // host clock can drift from the device while TimePitch requests rounded
        // input blocks. Its output timestamp remains on the render clock.
        // Translate that timestamp to the player's sample epoch, accounting for
        // callbacks that updated the two nodes in different render blocks.
        if voice.usesStretch, abs(voice.clip.audioRate - 1) < 0.000001,
           let reference = voice.stretch?.lastRenderTime,
           reference.isHostTimeValid, reference.isSampleTimeValid,
           reference.sampleRate == node.sampleRate {
            let sample = player.sampleTime + reference.sampleTime - node.sampleTime
            voiceClockAnchors[ObjectIdentifier(voice.player)] =
                (reference, AVAudioTime(sampleTime: sample, atRate: player.sampleRate))
            return
        }
        #endif
        voiceClockAnchors[ObjectIdentifier(voice.player)] = (node, player)
    }
    private func warmPlayer(_ voice: Voice) throws {
        try startEngineIfNeeded()
        if voice.prepared != nil { return }
        preparePlayerWarmup(voice)
        try JarasAudioOutputConnection.start(voice.player.requiredNode)
        capturePlayerClock(voice)
    }
    private func warmPlayers(_ voices: [Voice], restoringLevels: Bool = true) throws {
        let voices = voices.filter { $0.prepared == nil }
        guard !voices.isEmpty else { return }
        try startEngineIfNeeded()
        for voice in voices {
            voice.volume = 0
            JarasVoiceGain.setDecibels(voice.gain, decibels: -96)
            preparePlayerWarmup(voice)
        }
        try JarasAudioOutputConnection.start(voices.map { $0.player.requiredNode })
        for voice in voices {
            capturePlayerClock(voice)
            guard restoringLevels else { continue }
            applyItemGain(voice)
        }
    }
    private func detach(_ voice: Voice, reservedForPreparation: Bool = false) {
        if let source = voice.prepared { readySourcePreparations[ObjectIdentifier(source)] = nil }
        clockedIdlePlayers.remove(ObjectIdentifier(voice.player))
        voiceClockAnchors[ObjectIdentifier(voice.player)] = nil
        suspendedVoiceOutputs.remove(ObjectIdentifier(voice.gain))
        if !reservedForPreparation || voice.prepared == nil { voice.stopSource() }
        voice.effects?.detach(from: engine)
        if let prepared = voice.prepared {
            preparedSourcesByPlayer[ObjectIdentifier(voice.player)] = nil
            engine.detach(prepared.node)
            if let mix = voice.preparedMix { engine.detach(mix) }
        }
        if let node = voice.player.node { engine.detach(node) }
        engine.detach(voice.gain)
        if let stretch = voice.stretch { engine.detach(stretch) }
        if let clock = voice.rateClock { engine.detach(clock) }
    }
    private func disposeDeletedVoice(_ voice: Voice) {
        guard realtime else { detach(voice); return }
        JarasVoiceGain.setRenderEnabled(voice.gain, enabled: false)
        voice.prepared?.stop()
        voice.player.stop()
        deletedVoices.append(voice)
        guard deletedVoiceCleanup == nil else { return }
        deletedVoiceCleanup = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                // Let the deletion publish and AppKit paint the remaining rows
                // before releasing another detached source and its processors.
                try? await Task.sleep(nanoseconds: 2_000_000)
                guard !Task.isCancelled, let self else { return }
                guard let voice = self.deletedVoices.popLast() else {
                    self.deletedVoiceCleanup = nil
                    return
                }
                self.detach(voice)
            }
        }
    }
    private func drainDeletedVoices() {
        deletedVoiceCleanup?.cancel(); deletedVoiceCleanup = nil
        for voice in deletedVoices { detach(voice) }
        deletedVoices.removeAll()
    }
    private func remove(_ key: VoiceKey, keepingTailAt position: Double? = nil) {
        guard let voice = voices.removeValue(forKey: key) else { return }
        if let position, voice.clip.muted != true, voice.clip.fxBypassed != true, (voice.clip.gain ?? 1) > 0,
           voice.clip.fx != nil, let duration = voice.effects?.sampleEffectTailDuration {
            if duration > 0 {
                voice.stopSource(silenceOutput: false)
                if let old = effectTails.removeValue(forKey: key) { recycle(old.voice) }
                effectTails[key] = EffectTail(voice: voice, until: position + duration)
                return
            }
        }
        if realtime, position != nil {
            // A row of stems can end on the same sample. Close their gates
            // together, then reuse the existing bounded retirement queue for
            // converter and effect resets. Rendered exports stay synchronous.
            retireSilently(voice, suspendingSource: false)
        } else { recycle(voice) }
    }
    private func updateItemContinuations(previousSong: Song?) {
        let oldContinuations = itemContinuations
        itemContinuations.removeAll(keepingCapacity: true)
        guard let previousSong, previousSong.id == songID else { return }
        let priorTracks = Dictionary(uniqueKeysWithValues: previousSong.tracks.map { ($0.id, $0) })
        let changedTracks = Set(tracks.values.lazy.filter { priorTracks[$0.id]?.clips != $0.clips }.map(\.id))
        let previousSuccessors = Set(oldContinuations.values)
        var byTrack: [UUID: [AudioClip]] = [:]
        for (track, clip) in clips where clipFragments[clip.id]?.count == 1 &&
            (changedTracks.contains(track) || oldContinuations[clip.id] != nil || previousSuccessors.contains(clip.id)) {
            byTrack[track, default: []].append(clip)
        }
        for (track, items) in byTrack where items.count > 1 && tracks[track]?.fx?.activeWaveLFO == nil {
            let originals = Dictionary(uniqueKeysWithValues: (priorTracks[track]?.clips ?? []).map { ($0.id, $0) })
            let ordered = items.sorted { $0.startTime < $1.startTime }
            var chainSourceEnd: Double?
            for (left, right) in zip(ordered, ordered.dropFirst()).reversed() {
                let leftEnd = left.sourceOffset + left.duration * left.audioRate
                guard (oldContinuations[left.id] == right.id ||
                       wasSplit(left, right: right, before: originals[left.id], isNew: originals[right.id] == nil)),
                      left.audioFile == right.audioFile, left.loopLength == nil, right.loopLength == nil,
                      left.midi == nil, right.midi == nil, left.elasticPoints?.isEmpty != false, right.elasticPoints?.isEmpty != false,
                      abs(left.startTime + left.duration - right.startTime) < 0.000001,
                      abs(leftEnd - right.sourceOffset) < 0.000001,
                      abs(left.audioRate - right.audioRate) < 0.000001,
                      left.regionOwnerID == right.regionOwnerID,
                      left.fx == right.fx, left.fxBypassed == right.fxBypassed, left.fx?.activeWaveLFO == nil,
                      left.automation?.enabled != true, right.automation?.enabled != true,
                      left.gain == right.gain, left.muted == right.muted, left.pan == right.pan,
                      left.channelMode == right.channelMode, left.phaseInverted == right.phaseInverted,
                      left.normalizationGain == right.normalizationGain,
                      (left.fadeOut ?? 0) == 0, (right.fadeIn ?? 0) == 0 else {
                    chainSourceEnd = nil
                    continue
                }
                let end = chainSourceEnd ?? right.sourceOffset + right.duration * right.audioRate
                contiguousNext[left.id] = right.id
                contiguousPrevious[right.id] = left.id
                contiguousSourceEnd[left.id] = end
                contiguousSourceEnd[right.id] = end
                itemContinuations[left.id] = right.id
                chainSourceEnd = end
            }
        }
        // Replace an old source queue if its successor moved, shrank, or
        // changed processing after it had already been scheduled.
        for (key, voice) in Array(voices) where voice.continuousSource &&
            (oldContinuations[key.clip] != nil || itemContinuations[key.clip] != nil) {
            let end = contiguousSourceEnd[key.clip] ?? 0
            let expected = min(voice.file.length, AVAudioFramePosition(end * voice.file.processingFormat.sampleRate))
            if abs(expected - voice.scheduledSourceEnd) > 1 { remove(key) }
        }
    }

    private func wasSplit(_ left: AudioClip, right: AudioClip, before: AudioClip?, isNew: Bool) -> Bool {
        guard let before, isNew else { return false }
        return before.audioFile == left.audioFile && abs(before.startTime - left.startTime) < 0.000001 &&
            abs(before.sourceOffset - left.sourceOffset) < 0.000001 &&
            abs(before.startTime + before.duration - right.startTime - right.duration) < 0.000001
    }

    /// Tempo sections of one continuous file share the decoder and stretcher.
    /// Only their rate changes; there is no new preroll at an internal marker.
    private func advanceContiguousVoices(head: Int, position: Double) {
        for originalKey in Array(voices.keys) where originalKey.head == head {
            guard var voice = voices[originalKey], voice.continuousSource else { continue }
            var key = originalKey
            while voice.clip.startTime + voice.clip.duration <= position,
                  let next = contiguousNext[key.clip], let index = clipIndices[next], voices[VoiceKey(clip: next, head: head)] == nil {
                let successor = clips[index].1
                let crossesItemBoundary = itemContinuations[key.clip] != nil
                setVoice(nil, for: key)
                key = VoiceKey(clip: next, head: head)
                voice.clip = successor
                if crossesItemBoundary { applyNormalization(to: &voice); applyItemGain(voice) }
                voice.pitch = clipPitches[next] ?? voice.pitch
                configureStretch(voice, rate: successor.audioRate, pitch: voice.pitch)
                setVoice(voice, for: key)
            }
        }
    }
    private func hasContinuousPredecessor(_ clip: UUID, head: Int) -> Bool {
        var previous = contiguousPrevious[clip]
        while let id = previous {
            if voices[VoiceKey(clip: id, head: head)]?.continuousSource == true { return true }
            previous = contiguousPrevious[id]
        }
        return false
    }
    private func clearEffectTails(head: Int) {
        for key in Array(effectTails.keys) where key.head == head {
            if let tail = effectTails.removeValue(forKey: key) { recycle(tail.voice) }
        }
    }
    private func applyNormalization(to voice: inout Voice) {
        voice.effects?.trackWaveLFO = tracks[voice.track]?.fx?.activeWaveLFO
        voice.effects?.setOverlapEnvelope(overlapEnvelopes[voice.clip.id])
        voice.effects?.updateItemFade(voice.clip)
        voice.effects?.setSourceGain(voice.clip.normalizationGain ?? 1)
        voice.effects?.setSourceChannelMode(voice.clip.channelMode ?? 0)
        voice.effects?.setSourcePolarity(voice.clip.phaseInverted == true)
        voice.pan = Float(voice.clip.pan ?? 0)
    }
    private func applyItemGain(_ voice: Voice, gain: Double? = nil, muted: Bool? = nil) {
        let linear = gain ?? voice.clip.gain ?? 1
        let silent = recordingItemTracks.contains(voice.track) || soloRoutingOnlyTracks.contains(voice.track) ||
            (muted ?? (voice.clip.muted == true)) || linear <= 0
        // Use the stable source stage, before every item insert. The final
        // voice node remains a unity/mute render gate; it must not amplify a
        // limiter's output or reconnect a player that already has queued PCM.
        voice.effects?.setItemGain(linear)
        voice.volume = silent ? 0 : 1
        JarasVoiceGain.setDecibels(voice.gain, decibels: silent ? -96 : 0)
    }
    func previewItemPhase(_ id: UUID, inverted: Bool) { previewItemMix(id, inverted: inverted, pan: nil) }
    func previewItemPan(_ id: UUID, pan: Double) {
        guard pan.isFinite else { return }
        previewItemMix(id, inverted: nil, pan: min(1, max(-1, pan)))
    }
    private func previewItemMix(_ id: UUID, inverted: Bool?, pan: Double?) {
        func update(_ clip: inout AudioClip) {
            if let inverted { clip.phaseInverted = inverted }
            if let pan { clip.pan = pan == 0 ? nil : pan }
        }
        previewMIDITake(id, change: update)
        for fragment in clipFragments[id] ?? [id] {
            if let index = clipIndices[fragment] { update(&clips[index].1) }
            for head in 0...2 {
                let key = VoiceKey(clip: fragment, head: head)
                if var voice = voices[key] { update(&voice.clip); applyNormalization(to: &voice); setVoice(voice, for: key) }
                if var tail = effectTails[key] { update(&tail.voice.clip); applyNormalization(to: &tail.voice); effectTails[key] = tail }
            }
        }
    }
    func previewWaveLFO(_ id: UUID, envelope: WaveLFOEnvelope) {
        previewFade(id) { $0.fx?.waveLFO = envelope }
    }
    func previewItemFade(_ id: UUID, fadeIn: Bool, seconds: Double) {
        guard seconds.isFinite, seconds >= 0 else { return }
        previewFade(id) { clip in
            if fadeIn { clip.fadeIn = seconds } else { clip.fadeOut = seconds }
        }
    }
    func previewItemFadeShape(_ id: UUID, fadeIn: Bool, curvature: Double, sCurve: Double) {
        previewFade(id) { clip in
            if fadeIn { clip.fadeInCurve = curvature; clip.fadeInSCurve = sCurve }
            else { clip.fadeOutCurve = curvature; clip.fadeOutSCurve = sCurve }
        }
    }
    private func previewFade(_ id: UUID, change: (inout AudioClip) -> Void) {
        previewMIDITake(id, refreshNotes: true, change: change)
        for fragment in clipFragments[id] ?? [id] {
            if let index = clipIndices[fragment] { change(&clips[index].1) }
            for head in 0...2 {
                let key = VoiceKey(clip: fragment, head: head)
                if var voice = voices[key] {
                    change(&voice.clip)
                    voice.effects?.updateItemFade(voice.clip); setVoice(voice, for: key)
                }
            }
        }
    }
    func previewItemNormalization(_ id: UUID, gain: Double) {
        guard gain.isFinite, gain >= 0 else { return }
        for fragment in clipFragments[id] ?? [id] {
            if let index = clipIndices[fragment] { clips[index].1.normalizationGain = gain }
            for head in 0...2 {
                let key = VoiceKey(clip: fragment, head: head)
                if var voice = voices[key] { voice.clip.normalizationGain = gain; applyNormalization(to: &voice); setVoice(voice, for: key) }
                if var tail = effectTails[key] { tail.voice.clip.normalizationGain = gain; applyNormalization(to: &tail.voice); effectTails[key] = tail }
            }
        }
    }
    func previewItemChannelMode(_ id: UUID, mode: Int) {
        guard (0...3).contains(mode) else { return }
        for fragment in clipFragments[id] ?? [id] {
            if let index = clipIndices[fragment] { clips[index].1.channelMode = mode }
            for head in 0...2 {
                let key = VoiceKey(clip: fragment, head: head)
                if var voice = voices[key] { voice.clip.channelMode = mode; applyNormalization(to: &voice); setVoice(voice, for: key) }
                if var tail = effectTails[key] { tail.voice.clip.channelMode = mode; applyNormalization(to: &tail.voice); effectTails[key] = tail }
            }
        }
    }
    private func applyClipFX(_ settings: NativeFXSettings, to voice: inout Voice) {
        // Prepare the complete path before scheduling PCM. AVAudioEngine graph
        // rewiring can invalidate an active player's scheduled file segments.
        if voice.effects == nil {
            let chain = NativeEffectsChain(reorderable: false, preparesInactiveEffects: voice.prepared == nil)
            chain.mediaDirectory = directory
            chain.attach(to: engine, input: voice.effectsInput, format: voice.processingFormat,
                         destinations: [AVAudioConnectionPoint(node: voice.gain, bus: 0)])
            chain.observe(analysisEffects[voice.clip.id.uuidString] ?? [])
            voice.effects = chain
        }
        #if os(macOS)
        if let effects = voice.effects, let directory, let file = voice.clip.audioFile,
           settings.externalPlugins?.contains(where: { $0.usesARA && settings.inserted.contains($0.effectKey) }) == true {
            let item = voice.clip
            let url = file.path.hasPrefix("/") ? URL(fileURLWithPath: file.path) : directory.projectMedia(file.path)
            let media: [String: Any] = ["id": item.id.uuidString, "name": item.name, "path": file.path,
                "file": url.path, "start": item.startTime, "duration": item.duration,
                "offset": item.sourceOffset, "rate": item.audioRate]
            let timing = pluginTempoSections.map {
                ["start": $0.start, "bpm": $0.bpm, "beats": Double($0.beats), "unit": Double($0.unit)]
            }
            let compatible = item.loopLength == nil && item.elasticPoints?.isEmpty != false &&
                (item.pitchSemitones ?? 0) == 0 && (item.channelMode ?? 0) == 0 && item.phaseInverted != true
            effects.configureARATimeline(["name": item.name, "clips": [media], "tempo": timing,
                "playbackCompatible": compatible, "itemScoped": true] as NSDictionary)
            effects.allowARAPlayback(compatible)
        } else { voice.effects?.configureARATimeline(nil) }
        #endif
        var effective = settings
        if voice.clip.fxBypassed == true {
            effective.eqEnabled = false; effective.compressorEnabled = false; effective.limiterEnabled = false
            effective.delayEnabled = false; effective.reverbEnabled = false; effective.pitchEnabled = false
            for key in effective.effectKeys { effective.setEnabled(key, enabled: false) }
            if let plugins = effective.externalPlugins { effective.externalPlugins = plugins.map { var plugin = $0; plugin.bypassed = true; return plugin } }
        }
        voice.effects?.apply(effective)
        applyNormalization(to: &voice)
    }
    func previewClipFXBypass(_ id: UUID, bypassed: Bool) {
        previewMIDITake(id) { $0.fxBypassed = bypassed }
        appliedJumpBoundaries.removeAll(keepingCapacity: true)
        for fragment in clipFragments[id] ?? [id] { previewClipFXBypassFragment(fragment, bypassed: bypassed) }
    }
    private func previewClipFXBypassFragment(_ id: UUID, bypassed: Bool) {
        if let index = clipIndices[id] { clips[index].1.fxBypassed = bypassed }
        previewIdleClipFX(id) { $0.fxBypassed = bypassed }
        for head in 0...2 {
            let key = VoiceKey(clip: id, head: head)
            if var voice = voices[key], voice.clip.fxBypassed != bypassed {
                voice.clip.fxBypassed = bypassed
                applyClipFX(voice.clip.fx ?? emptyFX, to: &voice); setVoice(voice, for: key)
            }
            if var tail = effectTails[key], tail.voice.clip.fxBypassed != bypassed {
                tail.voice.clip.fxBypassed = bypassed
                applyClipFX(tail.voice.clip.fx ?? emptyFX, to: &tail.voice); effectTails[key] = tail
            }
        }
    }
    func previewClipFX(_ id: UUID, settings: NativeFXSettings) {
        do { try settings.validateForClip() } catch { return }
        previewMIDITake(id) { $0.fx = settings }
        appliedJumpBoundaries.removeAll(keepingCapacity: true)
        for fragment in clipFragments[id] ?? [id] { previewClipFXFragment(fragment, settings: settings) }
    }
    private func previewClipFXFragment(_ id: UUID, settings: NativeFXSettings) {
        do { try settings.validateForClip() } catch { return }
        if let index = clipIndices[id] { clips[index].1.fx = settings }
        previewIdleClipFX(id) { $0.fx = settings }
        for head in 0...2 {
            let key = VoiceKey(clip: id, head: head)
            if var voice = voices[key] {
                voice.clip.fx = settings; applyClipFX(settings, to: &voice); setVoice(voice, for: key)
            }
            if var tail = effectTails[key] {
                tail.voice.clip.fx = settings; applyClipFX(settings, to: &tail.voice); effectTails[key] = tail
            }
        }
    }
    private func previewIdleClipFX(_ id: UUID, change: (inout AudioClip) -> Void) {
        guard let index = clipIndices[id] else { return }
        let track = clips[index].0
        guard var pool = idleVoices[track] else { return }
        for index in pool.indices where pool[index].clip.id == id {
            change(&pool[index].clip)
            applyClipFX(pool[index].clip.fx ?? emptyFX, to: &pool[index])
        }
        idleVoices[track] = pool
    }
    var onRecordingFXChanged: ((UUID, NativeFXSettings) -> Void)?
    func previewFX(_ track: UUID?, settings: NativeFXSettings) {
        if let track, tracks[track] == nil { return }
        appliedJumpBoundaries.removeAll(keepingCapacity: true)
        if let track {
            let previous = tracks[track]?.fx ?? NativeFXSettings()
            let instrumentsChanged = previous.instrumentKeys != settings.instrumentKeys || settings.instrumentKeys.contains { key in
                let before = previous.settings(for: key), after = settings.settings(for: key)
                return before.instrumentID != after.instrumentID || before.instrumentParameters != after.instrumentParameters ||
                    previous.isEnabled(key) != settings.isEnabled(key)
            }
            for (key, sampler) in samplers where key.track == track && !settings.isEnabled(key.effect) { sampler.silence() }
            if previous.arpeggiatesMIDI != settings.arpeggiatesMIDI { releaseTrackMIDI(track) }
            if previous.midiArpeggio != settings.midiArpeggio { midiPlanRevision = nil }
            tracks[track]?.fx = settings
            if previous.activeWaveLFO != settings.activeWaveLFO {
                let envelope = settings.activeWaveLFO
                for voice in voices.values where voice.track == track {
                    voice.effects?.trackWaveLFO = envelope
                    voice.effects?.updateItemFade(voice.clip)
                }
                for voice in idleVoices[track] ?? [] {
                    voice.effects?.trackWaveLFO = envelope
                    voice.effects?.updateItemFade(voice.clip)
                }
            }
            #if os(macOS)
            if let effects = trackBuses[track]?.effects { configureTrackARA(track, settings: settings, effects: effects) }
            #endif
            trackBuses[track]?.effects.apply(automatedFX(settings, for: track))
            if instrumentsChanged {
                syncInstruments(only: track)
                applyInstrumentLevels(only: track)
            }
            onRecordingFXChanged?(track, settings)
        } else {
            masterFXSettings = settings
            masterEffects.apply(automatedFX(settings, for: MultiLoopTrack.masterID))
        }
        // An FX edit changes this chain only. Reapplying the complete mixer on
        // every knob event reconfigured unrelated plugins/instruments and reset
        // their automated pan to the manual value between transport updates.
        #if os(macOS)
        if let error = effects(for: track)?.externalError { onError(error) }
        #endif
    }
    #if os(macOS)
    /// Save captured the live node; mirror its serialized state in the playback
    /// descriptions without touching processors, connections, clocks or jumps.
    func rememberCapturedPluginState(track: UUID?, clip: UUID?, plugin: ExternalPlugin, source: AVAudioUnitEffect) {
        func remember(_ settings: inout NativeFXSettings) {
            guard let index = settings.externalPlugins?.firstIndex(where: { $0.id == plugin.id }) else { return }
            settings.externalPlugins?[index].componentState = plugin.componentState
            settings.externalPlugins?[index].controllerState = plugin.controllerState
            settings.externalPlugins?[index].araState = plugin.araState
        }
        func remember(_ settings: inout NativeFXSettings?) {
            guard var value = settings else { return }; remember(&value); settings = value
        }
        guard let clip else {
            if let track {
                if var row = tracks[track] { remember(&row.fx); tracks[track] = row }
                trackBuses[track]?.effects.rememberCapturedPluginState(plugin, source: source)
            } else {
                remember(&masterFXSettings)
                masterEffects.rememberCapturedPluginState(plugin, source: source)
            }
            return
        }
        for id in Array(tracks.keys) {
            if let index = tracks[id]?.clips.firstIndex(where: { $0.id == clip }), var row = tracks[id] {
                remember(&row.clips[index].fx); tracks[id] = row; break
            }
        }
        if var value = midiTakeSources[clip] { remember(&value.clip.fx); midiTakeSources[clip] = value }
        if var plan = midiTakePlans[clip] {
            remember(&plan.clip.fx)
            for index in plan.segments.indices { remember(&plan.segments[index].fx) }
            midiTakePlans[clip] = plan
        }
        let fragments = Set(clipFragments[clip] ?? [clip])
        for fragment in fragments {
            if let index = clipIndices[fragment] { remember(&clips[index].1.fx) }
            for head in 0...2 {
                let key = VoiceKey(clip: fragment, head: head)
                if var voice = voices[key] {
                    remember(&voice.clip.fx); voice.effects?.rememberCapturedPluginState(plugin, source: source)
                    setVoice(voice, for: key)
                }
                if var tail = effectTails[key] {
                    remember(&tail.voice.clip.fx); tail.voice.effects?.rememberCapturedPluginState(plugin, source: source)
                    effectTails[key] = tail
                }
                midiTakeVoices[key]?.effects.rememberCapturedPluginState(plugin, source: source)
            }
        }
        for id in Array(idleVoices.keys) {
            guard var pool = idleVoices[id] else { continue }
            for index in pool.indices where fragments.contains(pool[index].clip.id) {
                remember(&pool[index].clip.fx); pool[index].effects?.rememberCapturedPluginState(plugin, source: source)
            }
            idleVoices[id] = pool
        }
        for index in retiredVoices.indices where fragments.contains(retiredVoices[index].clip.id) {
            remember(&retiredVoices[index].clip.fx); retiredVoices[index].effects?.rememberCapturedPluginState(plugin, source: source)
        }
        for index in boundaryTails.indices where fragments.contains(boundaryTails[index].0.clip.id) {
            remember(&boundaryTails[index].0.clip.fx); boundaryTails[index].0.effects?.rememberCapturedPluginState(plugin, source: source)
        }
        for voice in retiredMIDITakeVoices where fragments.contains(voice.clipID) {
            voice.effects.rememberCapturedPluginState(plugin, source: source)
        }
    }
    #endif
    func previewItemGain(_ id: UUID, gain: Double) {
        guard gain.isFinite, gain >= 0 else { return }
        previewMIDITake(id) { $0.gain = gain }
        for fragment in clipFragments[id] ?? [id] { previewItemGainFragment(fragment, gain: gain) }
    }
    private func previewItemGainFragment(_ id: UUID, gain: Double) {
        guard gain.isFinite, gain >= 0 else { return }
        if let index = clipIndices[id], clips[index].1.gain != gain { clips[index].1.gain = gain }
        // Include the prepared jump voice as well as Play and Sub Play. Lookup keeps each
        // pointer motion independent of the number of other playing tracks.
        for head in 0...2 {
            let key = VoiceKey(clip: id, head: head)
            if var voice = voices[key], voice.clip.gain != gain {
                voice.clip.gain = gain
                applyItemGain(voice)
                setVoice(voice, for: key)
            }
            if var tail = effectTails[key], tail.voice.clip.gain != gain {
                tail.voice.clip.gain = gain
                applyItemGain(tail.voice)
                effectTails[key] = tail
            }
        }
    }
    func previewVolume(_ track: UUID?, gain: Double) {
        guard gain.isFinite, gain >= 0 else { return }
        if let track, track == timecodeTrackID {
            let original = latestPlayback?.snapshot.project.songs.flatMap(\.tracks).first { $0.id == track }?.volume ?? 1
            timecodePreviewGain = (gain, original)
            timecodeGenerator?.setGain(Float(effectiveLoopGain(track, manual: gain)) * (timecodePhaseInverted ? -1 : 1)); return
        }
        if let track {
            guard tracks[track] != nil else { return }
            tracks[track]?.volume = gain
            applyTrackGain(track)
        } else {
            master = gain
            applyMasterGain()
        }
    }
    func previewMasterPan(_ pan: Double) {
        masterPan = min(1, max(-1, pan))
        JarasEqualizer.setInputPan(masterChannelMode, pan: masterPan)
    }
    func previewPan(_ id: UUID, pan: Double) {
        tracks[id]?.pan = pan
        if let bus = trackBuses[id] { JarasEqualizer.setInputPan(bus.controls, pan: pan) }
    }
    func previewProgramChangeMute(_ muted: Bool) {
        programChangeSignature = ""
        programChangeSender?.setOutputMuted(muted)
    }
    func previewMute(_ id: UUID?, muted: Bool) {
        if let id {
            guard let track = tracks[id], track.mute != muted else { return }
            tracks[id]?.mute = muted; applyTrackGate(id)
        } else if masterMuted != muted {
            masterMuted = muted
            applyMasterGain()
        }
    }
    func previewPhase(_ id: UUID?, inverted: Bool) {
        if let id {
            if latestPlayback?.snapshot.project.songs.flatMap(\.tracks).contains(where: { $0.id == id && $0.kind == .timecode }) == true {
                timecodePhaseInverted = inverted
                let gain = timecodePreviewGain?.value ?? latestPlayback?.snapshot.project.songs.flatMap(\.tracks).first(where: { $0.id == id })?.volume ?? 1
                let effective = Float(effectiveLoopGain(id, manual: gain))
                timecodeGenerator?.setGain(inverted ? -effective : effective)
            } else {
                tracks[id]?.phaseInverted = inverted
                if let bus = trackBuses[id] { JarasEqualizer.setPolarity(bus.controls, inverted: inverted) }
            }
        }
    }
    func previewMasterMono(_ mono: Bool) {
        masterMono = mono
        JarasEqualizer.setInputChannelMode(masterChannelMode, mode: mono ? 3 : 0)
    }
    func previewMasterSolo(_ solo: Bool) {
        guard masterSolo != solo else { return }
        masterSolo = solo
        // Gate only the hardware branches. Track meters, group buses and
        // transmit/receive paths remain active, without rescheduling audio.
        for (id, bus) in trackBuses {
            if let track = tracks[id] { applyTrackRoutes(track, bus: bus) }
        }
        if let latestPlayback { updateTimecode(latestPlayback.0) }
    }
    func previewSolo(_ id: UUID, solo: Bool) {
        guard let track = tracks[id], track.solo != solo else { return }
        let previous = soloAudibleTracks
        tracks[id]?.solo = solo; refreshSoloEligibility()
        // Only gates whose solo eligibility changed need an audio-unit write.
        for track in tracks.keys where (previous?.contains(track) ?? true) != (soloAudibleTracks?.contains(track) ?? true) {
            applyTrackGate(track)
        }
    }
    func previewClipMute(_ id: UUID, muted: Bool) {
        for fragment in clipFragments[id] ?? [id] { previewClipMuteFragment(fragment, muted: muted) }
    }
    private func previewClipMuteFragment(_ id: UUID, muted: Bool) {
        if let index = clipIndices[id] { clips[index].1.muted = muted }
        for head in 0...2 {
            let key = VoiceKey(clip: id, head: head)
            if var voice = voices[key], voice.clip.muted != muted {
                voice.clip.muted = muted
                applyItemGain(voice)
                setVoice(voice, for: key)
            }
            if var tail = effectTails[key], tail.voice.clip.muted != muted {
                tail.voice.clip.muted = muted
                applyItemGain(tail.voice)
                effectTails[key] = tail
            }
        }
    }
    func previewPatches(_ id: UUID?, patches: [OutputPatch]) {
        if let id {
            guard let track = tracks[id], patches.allSatisfy({ (try? $0.validate(allowMaster: true, allowGroup: track.parentTrackID != nil, allowNone: true)) != nil }) else { return }
            tracks[id]?.outputs = patches
            if let updated = tracks[id], let bus = trackBuses[id] { connectTrackRouting(); applyTrackRoutes(updated, bus: bus) }
        } else {
            guard patches.allSatisfy({ (try? $0.validate(allowMaster: false, allowNone: true)) != nil }) else { return }
            masterPatches = patches; applyMasterRoutes()
        }
    }
    func previewPatch(_ id: UUID?, patch: OutputPatch, slot: Int) {
        guard slot == 0 || slot == 1 else { return }
        var values = id.flatMap { tracks[$0]?.outputPatches } ?? masterPatches
        while values.count <= slot { values.append(.none) }
        values[slot] = patch; previewPatches(id, patches: values)
    }
    func previewMIDIInput(_ id: UUID, slot: Int) {
        guard (0...6).contains(slot), let track = tracks[id] else { return }
        let input: Int? = slot == 0 ? nil : slot
        guard track.midiInput != input else { return }
        releaseTrackMIDI(id)
        tracks[id]?.midiInput = input
    }
    func previewMIDIChannel(_ id: UUID, channel: Int) {
        guard (0...16).contains(channel), let track = tracks[id] else { return }
        let selected: Int? = channel == 0 ? nil : channel
        guard track.midiChannel != selected else { return }
        releaseTrackMIDI(id)
        tracks[id]?.midiChannel = selected
    }
    private func releaseTrackMIDI(_ id: UUID) {
        hardwareMIDIRoutes[id]?.sender.releaseLive()
        stopLiveArpeggiator(id)
        // Queue releases ahead of the new input, without flushing new notes.
        for channel in 0..<16 {
            let status = UInt8(0xb0 | channel)
            for controller: UInt8 in [120, 64] {

for (key, sampler) in samplers where key.track == id {
                    sampler.sendStatus(status, data1: controller, data2: 0)
                }

                #if os(macOS)
                trackBuses[id]?.effects.sendExternalMIDI(status: status, number: controller, value: 0)
                #endif
            }
        }
        InstrumentKeyboardState.shared.reset(track: id)
    }
    private func refreshSoloEligibility() {
        let routing = TrackHierarchy.soloRouting(Array(tracks.values))
        soloAudibleTracks = routing?.audible
        let routingOnly = routing?.routingOnly ?? []
        let changed = soloRoutingOnlyTracks.symmetricDifference(routingOnly)
        soloRoutingOnlyTracks = routingOnly
        guard !changed.isEmpty else { return }
        for voice in voices.values where changed.contains(voice.track) { applyItemGain(voice) }
        for tail in effectTails.values where changed.contains(tail.voice.track) { applyItemGain(tail.voice) }
        for id in changed {
            inputMonitors[id]?.gate.outputVolume = !routingOnly.contains(id) && tracks[id]?.silencesInput != true ? 1 : 0
            if routingOnly.contains(id) { releaseTrackMIDI(id) }
            applyInstrumentLevels(only: id)
        }
    }
    private func updateLoopGainContext(song: Song, transport: TransportState, revision: UInt64) -> Set<UUID> {
        let rules = transport.multiLoop?.tracks ?? []
        let rebuild = loopGainPlanKey?.song != song.id || loopGainPlanKey?.revision != revision || loopGainPlanKey?.rules != rules
        guard rebuild || loopGainState != transport.multiLoop else { return [] }
        let previous = Set(loopGainPlan.internalRules.keys)
        if rebuild {
            loopGainPlan = MultiLoopGainPlan(loop: transport.multiLoop, tracks: song.tracks)
            loopGainPlanKey = (song.id, revision, rules)
        }
        loopGainState = transport.multiLoop
        return previous.union(loopGainPlan.internalRules.keys)
    }
    private func effectiveLoopGain(_ id: UUID, manual: Double) -> Double {
        // Resolve on the control thread using the original curve. Writing the
        // existing gain target preserves its interpolation and sample math.
        loopGainState?.gain(manual, rule: loopGainPlan.internalRules[id]) ?? manual
    }
    private func applyMasterGain() {
        let gain = effectiveLoopGain(MultiLoopTrack.masterID, manual: automationGain(MultiLoopTrack.masterID, manual: master))
        // The fader ramps inside the master controls, like track faders.
        // AVAudioUnitEQ.globalGain jumps per step and clicked while dragging.
        JarasEqualizer.setInputGain(masterChannelMode, gain: min(pow(10, 12.0 / 20), max(0, gain)))
        // Preserve the existing zero/mute gate before master FX as well as
        // the post-FX gain, including how effect tails behave at zero.
        masterBus.outputVolume = (automatedMix[MultiLoopTrack.masterID]?.mute ?? masterMuted) || gain <= 0 ? 0 : 1
    }
    private func applyTrackGain(_ id: UUID) {
        guard let track = tracks[id], let bus = trackBuses[id] else { return }
        let gain = effectiveLoopGain(id, manual: automationGain(id, manual: track.volume))
        let soloed = soloAudibleTracks?.contains(id) ?? true
        let audible = !(automatedMix[id]?.mute ?? track.mute) && soloed
        JarasEqualizer.setInputGain(bus.controls, gain: audible ? min(pow(10, 12.0 / 20), gain) : 0)
        // Pre sends tap the signal before the fader and the mute: a muted
        // track still feeds its pre-fader buses (a sidechain key, for one).
        if let send = bus.preFXSend {
            let level: Float = soloed && bus.hasPreFXSend ? 1 : 0
            if send.outputVolume != level { send.outputVolume = level }
        }
        if let send = bus.preFaderSend {
            let level: Float = soloed && bus.hasPreFaderSend ? 1 : 0
            if send.outputVolume != level { send.outputVolume = level }
        }
    }
    private func applyTrackGate(_ id: UUID) {
        guard let track = tracks[id], let bus = trackBuses[id] else { return }
        applyTrackGain(id)
        JarasEqualizer.setPolarity(bus.controls, inverted: track.phaseInverted == true)
    }
    private func configureRoutes(_ nodes: [AVAudioUnitEffect], patches: [OutputPatch]) {
        for node in nodes {
            let key = ObjectIdentifier(node)
            guard appliedRoutes[key] != patches else { continue }
            JarasChannelRouter.configurePatches(node, firsts: patches.map { NSNumber(value: $0.firstChannel) }, counts: patches.map { NSNumber(value: $0.channelCount) }, sources: patches.map { NSNumber(value: $0.sourceChannel.rawValue) }, outputChannels: UInt(hardwareFormat.channelCount))
            appliedRoutes[key] = patches
        }
    }
    private func applyMasterRoutes() { configureRoutes(masterRoutes, patches: masterPatches) }
    private func applyTrackRoutes(_ track: Track, bus: TrackBus) {
        let outputs = track.outputPatches
        let main = outputs.first { $0.firstChannel == 0 }
        let group = track.parentTrackID == nil ? nil : outputs.first { $0.firstChannel == -2 }
        configureLogicalPatch(main, mixer: bus.masterSend, bus: bus)
        configureLogicalPatch(group, mixer: bus.groupSend, bus: bus)
        configureRoutes(bus.hardware, patches: masterSolo ? [] : outputs)
    }
    private func configureLogicalPatch(_ patch: OutputPatch?, mixer: AVAudioMixerNode, bus: TrackBus) {
        mixer.outputVolume = patch == nil ? 0 : 1
        let key = ObjectIdentifier(mixer)
        let mode = patch?.sourceChannel ?? .stereo
        if let selector = logicalPatchSelectors[key] {
            JarasEqualizer.setInputChannelMode(selector, mode: Int32(mode.rawValue))
            return
        }
        guard mode != .stereo else { return }
        var points = engine.outputConnectionPoints(for: bus.controls, outputBus: 0)
        guard let index = points.firstIndex(where: { $0.node === mixer }) else { return }
        let port = points[index].bus
        let resume = pauseForRoutingChanges && engine.isRunning
        if resume { pauseEngine() }
        let selector = JarasEqualizer.makeNode()
        JarasEqualizer.setInputChannelMode(selector, mode: Int32(mode.rawValue))
        engine.attach(selector)
        points[index] = AVAudioConnectionPoint(node: selector, bus: 0)
        engine.connect(bus.controls, to: points, fromBus: 0, format: bus.format)
        engine.connect(selector, to: mixer, fromBus: 0, toBus: port, format: bus.format)
        logicalPatchSelectors[key] = selector
        if resume {
            do { try startEngineIfNeeded() } catch { onError(error) }
        }
    }
    private func discardRetiredVoicesForDeletedTracks() {
        for voice in retiredVoices where tracks[voice.track] == nil { disposeDeletedVoice(voice) }
        retiredVoices.removeAll { tracks[$0.track] == nil }
        for (voice, _) in boundaryTails where tracks[voice.track] == nil { disposeDeletedVoice(voice) }
        boundaryTails.removeAll { tracks[$0.0.track] == nil }
        for key in Array(midiTakeVoices.keys) {
            guard let voice = midiTakeVoices[key], tracks[voice.track] == nil else { continue }
            midiTakeVoices[key] = nil
            voice.effects.detach(from: engine)
            engine.detach(voice.source); engine.detach(voice.controls); engine.detach(voice.gain)
        }
        for voice in retiredMIDITakeVoices where tracks[voice.track] == nil {
            voice.effects.detach(from: engine)
            engine.detach(voice.source); engine.detach(voice.controls); engine.detach(voice.gain)
        }
        retiredMIDITakeVoices.removeAll { tracks[$0.track] == nil }
    }
    private func applyInstrumentLevels(only target: UUID? = nil) {
        for (key, sampler) in samplers where target == nil || key.track == target {
            guard let track = tracks[key.track], let fx = track.fx else { continue }
            let voice = fx.settings(for: key.effect)
            let settings = voice.instrumentParameters ?? InstrumentLibrary.parameters(voice.instrumentID)
            let controllerVolume = settings.controllers?.volume ?? 0
            let silent = soloRoutingOnlyTracks.contains(key.track) || !fx.isEnabled(key.effect) || controllerVolume <= -96
            sampler.setGain(silent ? -96 : settings.gain + controllerVolume, pan: 0)
            sampler.setEnvelopeAttack(settings.attack, hold: settings.hold, decay: settings.decay, sustain: settings.sustain, release: settings.release)
            let category = InstrumentLibrary.category(voice.instrumentID)
            let controllers = settings.controllers ?? InstrumentLibrary.controllers(category)
            sampler.setControllersModulation(controllers.modulation, pitchBend: controllers.pitchBend)
            let velocity = settings.velocity ?? InstrumentVelocityParameters()
            let cutoff = settings.cutoff ?? InstrumentCutoffParameters()
            sampler.setPerformanceMonophonic(controllers.monophonic ?? (category == .lead), drums: category == .drum, velocityCurve: Int32(velocity.curve.index))
            sampler.setFilterCutoff(cutoff.frequency, velocityMinimum: velocity.cutoffMinimum, attack: cutoff.attack, hold: cutoff.hold, decay: cutoff.decay, sustain: cutoff.sustain, release: cutoff.release, depth: cutoff.depth)
        }
    }
    private func applyLevels() {
        syncInstruments()
        masterEffects.apply(masterFXSettings)
        JarasEqualizer.setInputPan(masterChannelMode, pan: masterPan)
        JarasEqualizer.setPolarity(masterChannelMode, inverted: false)
        JarasEqualizer.setInputChannelMode(masterChannelMode, mode: masterMono ? 3 : 0)
        applyMasterGain()
        applyMasterRoutes(); refreshSoloEligibility()
        for (id, bus) in trackBuses {
            guard let track = tracks[id] else {
                if retiredTrackEffects.insert(id).inserted {
                    JarasEqualizer.setInputGain(bus.controls, gain: 0)
                    bus.effects.observe([])
                    bus.effects.apply(NativeFXSettings())
                    bus.effects.resetTails()
                }
                continue
            }
            retiredTrackEffects.remove(id)
            let effects = track.fx ?? NativeFXSettings()
            #if os(macOS)
            configureTrackARA(id, settings: effects, effects: bus.effects)
            #endif
            bus.effects.apply(effects)
            applyTrackGate(id)
            JarasEqualizer.setInputPan(bus.controls, pan: track.pan)
            applyTrackRoutes(track, bus: bus)
        }

        applyInstrumentLevels()

        for voice in voices.values {
            voice.pan = Float(voice.clip.pan ?? 0)
            applyItemGain(voice)
        }
    }
    private func syncInstruments(only target: UUID? = nil) {
        var wanted: [InstrumentVoiceKey: String] = [:]
        for (track, row) in tracks where target == nil || track == target {
            guard let fx = row.fx else { continue }
            for key in fx.instrumentKeys {
                wanted[InstrumentVoiceKey(track: track, effect: key)] = fx.settings(for: key).instrumentID
            }
        }
        for id in Set(samplers.keys).union(instrumentRequests.keys) where (target == nil || id.track == target) && wanted[id] == nil {
            instrumentRequests[id] = nil; instrumentNames[id] = nil
            if let sampler = samplers.removeValue(forKey: id) { sampler.silence(); engine.detach(sampler.node) }
        }
        for (id, name) in wanted {
            guard instrumentNames[id] != name, let (url,_) = instrumentFile?(name) else { continue }
            instrumentNames[id] = name
            let request = UUID(), generation = instrumentGeneration
            let sampleRate = masterBus.outputFormat(forBus: 0).sampleRate
            instrumentRequests[id] = request
            // Decode the SF2 on a worker queue, then attach its prepared node
            // on the main queue alongside other audio graph changes.
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let result = Result { PreparedSoundFont(try JarasSoundFont(url: url, sampleRate: sampleRate)) }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.instrumentGeneration == generation, self.instrumentRequests[id] == request else { return }
                    do {
                        let sampler = try result.get().unit
                        if let old = self.samplers.removeValue(forKey: id) { self.engine.detach(old.node) }
                        self.engine.attach(sampler.node)
                        let bus = self.trackBus(for: id.track)
                        let format = sampler.node.outputFormat(forBus: 0)
                        guard let instrument = bus.effects.instrumentInput(for: id.effect) else { self.engine.detach(sampler.node); self.instrumentRequests[id] = nil; self.instrumentNames[id] = nil; return }
                        self.engine.connect(sampler.node, to: instrument, fromBus: 0, toBus: 1, format: format)
                        self.samplers[id] = sampler
                        sampler.setSequenceNotes(self.appliedSharedMIDIValues[id.track] ?? self.midiPlans[id.track] ?? [])
                        if let playback = self.latestPlayback { self.updateMIDISequenceClocks(playback.snapshot.transport) }
                        self.instrumentRequests[id] = nil
                        self.applyLevels()
                        if !self.engine.isRunning { try self.prepareDevice() }
                    } catch {
                        self.instrumentRequests[id] = nil; self.instrumentNames[id] = nil
                        self.onError(error)
                    }
                }
            }
        }

}
    func isInstrumentReady(_ track: UUID) -> Bool {
        guard let fx = tracks[track]?.fx, !fx.instrumentKeys.isEmpty else { return false }
        return fx.instrumentKeys.allSatisfy {
            let key = InstrumentVoiceKey(track: track, effect: $0)
            return samplers[key] != nil && instrumentRequests[key] == nil
        }

}
    private var midiPlanRevision: UInt64?
    private var midiPlanSong: UUID?
    private var midiPlans: [UUID: [[String: Double]]] = [:]
    private struct HardwareMIDIRoute {
        let sender: JarasTrackMIDISender
        let endpoint: Int32
        var channel: Int32
        var allowed = true
    }
    private var hardwareMIDIRoutes: [UUID: HardwareMIDIRoute] = [:]
    private var hardwareMIDIPlans: [UUID: [[String: Double]]] = [:]
    private var hardwareMIDIValues: [UUID: [[String: Double]]] = [:]

    private func hardwareMIDIAudible(_ id: UUID) -> Bool {
        guard realtime, outputAllowed, licenseAllowed, !masterMuted,
              soloAudibleTracks?.contains(id) ?? true, !soloRoutingOnlyTracks.contains(id) else { return false }
        var parent: UUID? = id
        while let next = parent, let track = tracks[next] {
            if automatedMix[next]?.mute ?? track.mute { return false }
            parent = track.parentTrackID
        }
        return true
    }

    private func resolveHardwareMIDI() {
        for id in hardwareMIDIPlans.keys {
            let endpoint = tracks[id]?.midiOutputDevice.flatMap { AudioDeviceSettings.shared.trackMIDIEndpoint($0) }
            let channel = Int32(tracks[id]?.midiOutputChannel ?? 0)
            if hardwareMIDIRoutes[id]?.endpoint != endpoint {
                hardwareMIDIRoutes[id] = nil
                guard let endpoint else { continue }
                let sender = JarasTrackMIDISender()
                sender.setDestinationID(endpoint, channel: channel)
                sender.setNotes(hardwareMIDIValues[id] ?? hardwareMIDIPlans[id] ?? [])
                hardwareMIDIRoutes[id] = HardwareMIDIRoute(sender: sender, endpoint: endpoint, channel: channel)
            } else if let endpoint, hardwareMIDIRoutes[id]?.channel != channel {
                hardwareMIDIRoutes[id]?.sender.setDestinationID(endpoint, channel: channel)
                hardwareMIDIRoutes[id]?.channel = channel
            }
            if let old = hardwareMIDIRoutes[id]?.allowed {
                let allowed = hardwareMIDIAudible(id)
                if old != allowed {
                    if !allowed { hardwareMIDIRoutes[id]?.sender.releaseLive() }
                    hardwareMIDIRoutes[id]?.allowed = allowed
                }
            }
        }
    }
    private var appliedSharedMIDIValues: [UUID: [[String: Double]]] = [:]
    private struct SharedMIDIIsolation: Equatable {
        let main: UUID?, secondary: UUID?
        let secondaryRunning: Bool
        let tracks: Set<UUID>
    }
    private var sharedMIDIIsolation: SharedMIDIIsolation?
    private func arpeggiatedNotes(song: Song, track: UUID, clip: AudioClip) -> [MIDIPlaybackNote] {
        song.instrumentPlaybackNotes(in: clip, track: tracks[track])
    }
    private func sharedMIDIValues(song: Song, track: UUID, clip: AudioClip) -> [[String: Double]] {
        let owner = song.parts.firstIndex { $0.id == clip.regionOwnerID }.map { $0 + 1 } ?? 0
        return arpeggiatedNotes(song: song, track: track, clip: clip).map { note in
            var value = note.sequenceValues; value["ownerIndex"] = Double(owner); return value
        }
    }
    private func applySharedMIDIIsolation(_ transport: TransportState) {
        guard let snapshot = latestPlayback?.snapshot,
              let song = snapshot.project.songs.first(where: { $0.id == transport.songId }) else { return }
        let next = SharedMIDIIsolation(main: transport.exclusivePlaybackRegionId, secondary: transport.subExclusivePlaybackRegionId,
            secondaryRunning: transport.subPlay.playing, tracks: Set(snapshot.project.regionSetlist?.subplayExclusiveTrackIDs ?? []))
        guard sharedMIDIIsolation != next else { return }
        let affected = next.tracks.union(sharedMIDIIsolation?.tracks ?? [])
        sharedMIDIIsolation = next
        let main = song.parts.firstIndex { $0.id == next.main }.map { $0 + 1 } ?? 0
        let secondary = song.parts.firstIndex { $0.id == next.secondary }.map { $0 + 1 } ?? 0
        func scoped(_ notes: [[String: Double]], track: UUID) -> [[String: Double]] {
            notes.map { note -> [String: Double] in
                guard next.tracks.contains(track), let owner = note["ownerIndex"], owner > 0 else { return note }
                var value = note
                let first = !(next.secondaryRunning && next.secondary != nil) && (main == 0 || Int(owner) == main)
                let second = secondary == 0 || Int(owner) == secondary
                let mask = (first ? 1 : 0) | (second ? 2 : 0)
                if mask != 3 { value["headMask"] = Double(mask) }
                return value
            }
        }
        for (track, notes) in hardwareMIDIPlans {
            let values = next.tracks.contains(track) ? scoped(notes, track: track) : notes
            if hardwareMIDIValues[track] != values {
                hardwareMIDIValues[track] = values
                hardwareMIDIRoutes[track]?.sender.setNotes(values)
            }
        }
        for track in affected {
            let values = scoped(midiPlans[track] ?? [], track: track)
            guard appliedSharedMIDIValues[track] != values else { continue }
            appliedSharedMIDIValues[track] = values
            for (key, sampler) in samplers where key.track == track { sampler.setSequenceNotes(values) }
            trackBuses[track]?.effects.setDrumSequence(values)
            #if os(macOS)
            trackBuses[track]?.effects.setMIDISequence(values)
            #endif
        }
    }
    private struct MIDITakePlan {
        let track: UUID
        var clip: AudioClip
        var segments: [AudioClip]
        let notes: [[String: Double]]
    }
    @MainActor private final class MIDITakeVoice {
        let source = AVAudioSourceNode { silent, _, _, buffers in
            silent.pointee = true
            for buffer in UnsafeMutableAudioBufferListPointer(buffers) {
                if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
            }
            return noErr
        }
        let effects = NativeEffectsChain()
        let controls = JarasEqualizer.makeNode()
        let gain = JarasVoiceGain.makeNode()
        let track: UUID
        var clipID: UUID
        var lastUsed: UInt64 = 0
        var running = false
        var planRevision: UInt64?
        var planSong: UUID?
        var reportedError: String?
        var externalBase: [String: (String, UInt32, Double)] = [:]
        var externalValues: [String: Double] = [:]
        init(track: UUID, clip: UUID) { self.track = track; self.clipID = clip }
    }
    private var midiTakePlans: [UUID: MIDITakePlan] = [:]
    private var midiTakeSources: [UUID: (track: UUID, clip: AudioClip)] = [:]
    private var midiTakeVoices: [VoiceKey: MIDITakeVoice] = [:]
    private var retiredMIDITakeVoices: [MIDITakeVoice] = []
    private var midiTakeCacheTick: UInt64 = 0
    private var midiTakeCleanup: Task<Void, Never>?
    private func pruneMIDITakeCache() {
        // Keep a small warm cache. An explicitly open take FX editor owns its
        // instance until it closes, and running/nearby heads cannot be evicted.
        let idle = (Array(midiTakeVoices.values) + retiredMIDITakeVoices).filter {
            !$0.running && (analysisEffects[$0.clipID.uuidString]?.isEmpty != false)
        }.sorted { $0.lastUsed < $1.lastUsed }
        let count = max(0, idle.count - 8)
        guard count > 0 else { return }
        for voice in idle.prefix(count) {
            for key in Array(midiTakeVoices.keys) where midiTakeVoices[key] === voice { midiTakeVoices[key] = nil }
            retiredMIDITakeVoices.removeAll { $0 === voice }
            voice.effects.detach(from: engine)
            engine.detach(voice.source); engine.detach(voice.controls); engine.detach(voice.gain)
        }
    }
    private func scheduleMIDITakeCleanup() {
        guard midiTakeVoices.count + retiredMIDITakeVoices.count > 8 else { return }
        if !realtime { pruneMIDITakeCache(); return }
        guard midiTakeCleanup == nil else { return }
        midiTakeCleanup = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled, let self else { return }
            self.midiTakeCleanup = nil
            self.pruneMIDITakeCache()
        }
    }
    private func discardMIDITakeVoices() {
        midiTakeCleanup?.cancel(); midiTakeCleanup = nil
        for voice in Array(midiTakeVoices.values) + retiredMIDITakeVoices {
            voice.effects.detach(from: engine)
            engine.detach(voice.source); engine.detach(voice.controls); engine.detach(voice.gain)
        }
        midiTakeVoices.removeAll(); retiredMIDITakeVoices.removeAll(); midiTakePlans.removeAll(); midiTakeSources.removeAll()
    }
    private func preparedMIDITakeVoice(for key: VoiceKey, track: UUID) -> MIDITakeVoice? {
        if let voice = midiTakeVoices[key], voice.track == track { return voice }
        guard let bus = trackBuses[track] else { return nil }
        if let old = midiTakeVoices.removeValue(forKey: key) {
            old.effects.detach(from: engine); engine.detach(old.source); engine.detach(old.controls); engine.detach(old.gain)
        }
        let voice: MIDITakeVoice
        if let index = retiredMIDITakeVoices.firstIndex(where: { $0.track == track && analysisEffects[$0.clipID.uuidString]?.isEmpty != false }) {
            voice = retiredMIDITakeVoices.remove(at: index)
            voice.planRevision = nil; voice.planSong = nil
            #if os(macOS)
            for (plugin, parameter, value) in voice.externalBase.values {
                if let node = voice.effects.externalNode(plugin) { JarasVST3.setParameter(node, identifier: plugin, parameter: parameter, value: value) }
            }
            #endif
            voice.externalBase.removeAll(keepingCapacity: true)
            voice.externalValues.removeAll(keepingCapacity: true)
            voice.reportedError = nil
        } else {
            voice = MIDITakeVoice(track: track, clip: key.clip)
            engine.attach(voice.source); engine.attach(voice.controls); engine.attach(voice.gain)
            voice.effects.mediaDirectory = directory
            voice.effects.attach(to: engine, input: voice.source, format: hardwareFormat,
                destinations: [AVAudioConnectionPoint(node: voice.controls, bus: 0)])
            engine.connect(voice.controls, to: voice.gain, format: hardwareFormat)
            engine.connect(voice.gain, to: bus.mix, fromBus: 0, toBus: bus.mix.nextAvailableInputBus, format: hardwareFormat)
        }
        // Editors may prepare an item before Play. No generator/DSP is pulled
        // until a transport head actually activates it.
        JarasVoiceGain.setRenderEnabled(voice.gain, enabled: false)
        voice.clipID = key.clip
        voice.effects.observe(analysisEffects[key.clip.uuidString] ?? [])
        midiTakeVoices[key] = voice
        return voice
    }
    private func previewMIDITake(_ id: UUID, refreshNotes: Bool = false, change: (inout AudioClip) -> Void) {
        guard var source = midiTakeSources[id] else { return }
        let wasInstrument = source.clip.hasTakeInstrument
        change(&source.clip); midiTakeSources[id] = source
        if var plan = midiTakePlans[id] {
            change(&plan.clip)
            for index in plan.segments.indices { change(&plan.segments[index]) }
            midiTakePlans[id] = source.clip.hasTakeInstrument ? plan : nil
        }
        if let song = latestPlayback?.snapshot.project.songs.first(where: { $0.id == midiPlanSong }) {
            if source.clip.hasTakeInstrument && (midiTakePlans[id] == nil || refreshNotes) {
                var notes = source.clip; notes.gain = 1
                midiTakePlans[id] = MIDITakePlan(track: source.track, clip: source.clip,
                    segments: song.tempoAudioSegments(source.clip), notes: arpeggiatedNotes(song: song, track: source.track, clip: notes).map(\.sequenceValues))
            }
            if wasInstrument != source.clip.hasTakeInstrument || refreshNotes {
                let notes = midiTakeSources.values.filter { $0.track == source.track && !$0.clip.hasTakeInstrument }
                    .flatMap { sharedMIDIValues(song: song, track: source.track, clip: $0.clip) }
                midiPlans[source.track] = notes; appliedSharedMIDIValues[source.track] = notes; sharedMIDIIsolation = nil

for (key, sampler) in samplers where key.track == source.track { sampler.setSequenceNotes(notes) }

                trackBuses[source.track]?.effects.setDrumSequence(notes)

                #if os(macOS)
                trackBuses[source.track]?.effects.setMIDISequence(notes)
                #endif
            }
        }
        for head in 0..<2 {
            guard let voice = midiTakeVoices[VoiceKey(clip: id, head: head)] else { continue }
            let transport = latestPlayback?.snapshot.transport
            let position = head == 0 ? transport?.position ?? source.clip.startTime : transport?.subPlay.position ?? source.clip.startTime
            let clip = midiTakePlans[id]?.segments.last(where: { $0.startTime <= position }) ?? source.clip
            let values = clip.automatedValues(at: position)
            #if os(macOS)
            if refreshNotes, let notes = midiTakePlans[id]?.notes { voice.effects.setMIDISequence(notes) }
            #endif
            voice.effects.apply(values.fx)
            JarasEqualizer.setInputPan(voice.controls, pan: values.pan)
            JarasEqualizer.setPolarity(voice.controls, inverted: clip.phaseInverted == true)
            JarasVoiceGain.setDecibels(voice.gain, decibels: values.muted || values.gain <= 0 ? -96 : min(24, max(-96, 20*log10(values.gain))))
            if !source.clip.hasTakeInstrument {
                #if os(macOS)
                voice.effects.setMIDISequenceClock(head: 0, position: 0, clock: 0, running: false, loopStart: 0, loopEnd: 0)
                voice.effects.silenceExternal()
                #endif
                JarasVoiceGain.setRenderEnabled(voice.gain, enabled: false); voice.running = false
            }
        }
    }
    private func updateMIDITakes(_ transport: TransportState, song: Song, preserveHeld: Bool) {
#if os(macOS)
        #if os(macOS)
        guard !midiTakePlans.isEmpty || !midiTakeVoices.isEmpty else { return }
        var active = Set<VoiceKey>(), cacheChanged = false
        midiTakeCacheTick &+= 1
        for head in 0..<2 {
            let running = head == 0 ? transport.playing : transport.subPlay.playing
            guard running else { continue }
            let position = head == 0 ? transport.position : transport.subPlay.position
            let host = audioHostTime(position: position, head: head) ?? mach_absolute_time()
            let anchor = realtime ? headAudioClock[head] : nil
            let startPosition = anchor?.position ?? position
            // Share the fixed playback epoch with the stems. A fresh anchor at
            // each UI position can briefly put the render callback before Play.
            let clock = realtime ? AVAudioTime.seconds(forHostTime: anchor?.host ?? mach_absolute_time()) : Double(engine.manualRenderingSampleTime) / hardwareFormat.sampleRate
            let loopStart = head == 0 && transport.loop.enabled ? transport.loop.start ?? 0 : 0
            let loopEnd = head == 0 && transport.loop.enabled ? transport.loop.end ?? 0 : 0
            for (id, plan) in midiTakePlans {
                let clip = plan.clip, key = VoiceKey(clip: id, head: head)
                // Prepare only nearby takes. Ended/idle instances keep their
                // graph but the gate stops all upstream plugin render work.
                guard song.playbackScope(transport, head: head).allows(song.playbackItemStart(clip)),
                      song.allowsExclusiveSubplay(transport,head:head,track:plan.track,owner:clip.regionOwnerID,selectedTracks:Set(latestPlayback?.snapshot.project.regionSetlist?.subplayExclusiveTrackIDs ?? [])),
                      !recordingItemTracks.contains(plan.track), !soloRoutingOnlyTracks.contains(plan.track),
                      clip.muted != true, clip.startTime < position + 2,
                      clip.startTime + clip.duration > position - 1 else { continue }
                let existed = midiTakeVoices[key] != nil
                guard let voice = preparedMIDITakeVoice(for: key, track: plan.track) else { continue }
                if !existed { cacheChanged = true }
                voice.lastUsed = midiTakeCacheTick
                active.insert(key)
                let segment = plan.segments.last(where: { $0.startTime <= position }) ?? clip
                let values = segment.automatedValues(at: min(clip.startTime + clip.duration, max(clip.startTime, position)))
                voice.effects.apply(values.fx)
                let error = voice.effects.externalError?.localizedDescription
                if error != voice.reportedError {
                    voice.reportedError = error
                    if let failure = voice.effects.externalError { onError(failure) }
                }
                if voice.planRevision != midiPlanRevision || voice.planSong != midiPlanSong {
                    voice.effects.setMIDISequence(plan.notes, instrumentsOnly: true, preserveHeld: preserveHeld)
                    voice.planRevision = midiPlanRevision; voice.planSong = midiPlanSong
                }
                voice.effects.setMIDISequenceClock(head: 0, position: startPosition, clock: clock, running: true, loopStart: loopStart, loopEnd: loopEnd)
                var externalActive = Set<String>()
                for entry in values.external {
                    guard let plugin = entry.target.plugin, let parameter = entry.target.parameter,
                          values.fx.externalPlugins?.contains(where: { $0.id == plugin && values.fx.inserted.contains($0.effectKey) }) == true,
                          let node = voice.effects.externalNode(plugin) else { continue }
                    let id = entry.target.key
                    externalActive.insert(id)
                    if voice.externalBase[id] == nil,
                       let original = JarasVST3.parameters(node, identifier: plugin).first(where: { ($0["id"] as? UInt32) == parameter })?["value"] as? Double {
                        voice.externalBase[id] = (plugin, parameter, original)
                    }
                    if voice.externalValues[id] != entry.value {
                        JarasVST3.setParameter(node, identifier: plugin, parameter: parameter, value: entry.value)
                        voice.externalValues[id] = entry.value
                    }
                }
                for id in Set(voice.externalBase.keys).subtracting(externalActive) {
                    if let (plugin, parameter, value) = voice.externalBase.removeValue(forKey: id), let node = voice.effects.externalNode(plugin) {
                        JarasVST3.setParameter(node, identifier: plugin, parameter: parameter, value: value)
                    }
                    voice.externalValues[id] = nil
                }
                JarasEqualizer.setInputPan(voice.controls, pan: values.pan)
                JarasEqualizer.setPolarity(voice.controls, inverted: clip.phaseInverted == true)
                JarasEqualizer.setInputChannelMode(voice.controls, mode: Int32(clip.channelMode ?? 0))
                JarasEqualizer.setInputGain(voice.controls, gain: clip.normalizationGain ?? 1)
                JarasEqualizer.setInputFade(voice.controls, fadeIn: 0, fadeOut: 0,
                    duration: clip.duration, position: position - clip.startTime,
                    hostTime: realtime ? host : 0, sampleTime: realtime ? 0 : Double(engine.manualRenderingSampleTime))
                JarasVoiceGain.setDecibels(voice.gain, decibels: values.muted || values.gain <= 0 ? -96 : min(24, max(-96, 20 * log10(values.gain))))
                JarasVoiceGain.setRenderEnabled(voice.gain, enabled: true)
                voice.running = true
            }
        }
        for (key, voice) in midiTakeVoices where !active.contains(key) && voice.running {
            voice.effects.setMIDISequenceClock(head: 0, position: 0, clock: 0, running: false, loopStart: 0, loopEnd: 0)
            voice.effects.silenceExternal(); voice.effects.resetTails()
            JarasVoiceGain.setRenderEnabled(voice.gain, enabled: false)
            voice.running = false
            cacheChanged = true
        }
        if cacheChanged { scheduleMIDITakeCleanup() }
        #endif

#endif
}
    private func prepareMIDISequences(song: Song) {
        var plans: [UUID: [[String: Double]]] = [:]
        var hardware: [UUID: [[String: Double]]] = [:]
        midiTakePlans.removeAll(keepingCapacity: true)
        midiTakeSources.removeAll(keepingCapacity: true)
        for track in song.tracks where track.kind == .standard {
            let values = track.clips.flatMap { clip -> [[String: Double]] in
                guard clip.midi != nil else { return [] }
                midiTakeSources[clip.id] = (track.id, clip)
                if clip.hasTakeInstrument {
                    var source = clip; source.gain = 1
                    let notes = arpeggiatedNotes(song: song, track: track.id, clip: source).map(\.sequenceValues)
                    midiTakePlans[clip.id] = MIDITakePlan(track: track.id, clip: clip, segments: song.tempoAudioSegments(clip), notes: notes)
                    return []
                }
                return sharedMIDIValues(song: song, track: track.id, clip: clip)
            }
            plans[track.id] = values
            if realtime && track.midiOutputDevice != nil {
                hardware[track.id] = values + track.clips.filter { $0.midi != nil && $0.frozenMIDI != true && $0.hasTakeInstrument }
                    .flatMap { sharedMIDIValues(song: song, track: track.id, clip: $0) }
            }
            if midiPlans[track.id] != values {
                appliedSharedMIDIValues[track.id] = values
                for (key, sampler) in samplers where key.track == track.id { sampler.setSequenceNotes(values) }
            }
            trackBuses[track.id]?.effects.setDrumSequence(appliedSharedMIDIValues[track.id] ?? values)
            #if os(macOS)
            trackBuses[track.id]?.effects.setMIDISequence(appliedSharedMIDIValues[track.id] ?? values)
            #endif
        }
        hardwareMIDIRoutes = hardwareMIDIRoutes.filter { hardware[$0.key] != nil }
        hardwareMIDIPlans = hardware
        hardwareMIDIValues = hardwareMIDIValues.filter { hardware[$0.key] != nil }
        midiPlans = plans
        appliedSharedMIDIValues = appliedSharedMIDIValues.filter { plans[$0.key] != nil }
        sharedMIDIIsolation = nil

}
    private func updateMIDISequenceClocks(_ transport: TransportState) {
        applySharedMIDIIsolation(transport)
        resolveHardwareMIDI()
        for head in 0..<2 {
            let position = head == 0 ? transport.position : transport.subPlay.position
            let running = head == 0 ? transport.playing : transport.subPlay.playing
            let anchor = realtime ? headAudioClock[head] : nil
            let startPosition = anchor?.position ?? position
            let clock = realtime ? AVAudioTime.seconds(forHostTime: anchor?.host ?? mach_absolute_time()) : Double(engine.manualRenderingSampleTime) / hardwareFormat.sampleRate
            let start = head == 0 && transport.loop.enabled ? transport.loop.start ?? 0 : 0
            let end = head == 0 && transport.loop.enabled ? transport.loop.end ?? 0 : 0
            func runs(_ track: UUID) -> Bool {
                running && !recordingItemTracks.contains(track) && !soloRoutingOnlyTracks.contains(track)
            }

            for (id, route) in hardwareMIDIRoutes {
                route.sender.setHead(Int32(head), position: startPosition, clock: clock, running: route.allowed && runs(id), loopStart: start, loopEnd: end)
            }
            for (key, sampler) in samplers { sampler.sequenceHead(Int32(head), position: startPosition, clock: clock, running: runs(key.track), loopStart: start, loopEnd: end) }

            for (id, bus) in trackBuses { bus.effects.drumClock(head: head, position: startPosition, clock: clock, running: runs(id), loopStart: start, loopEnd: end) }

            #if os(macOS)
            for (id, bus) in trackBuses { bus.effects.setMIDISequenceClock(head: head, position: startPosition, clock: clock, running: runs(id), loopStart: start, loopEnd: end) }
            #endif
        }
    }
    private func stopMIDISequences() {
        for route in hardwareMIDIRoutes.values {
            for head: Int32 in [0,1] { route.sender.setHead(head, position: 0, clock: 0, running: false, loopStart: 0, loopEnd: 0) }
        }
        for voice in midiTakeVoices.values {
            #if os(macOS)
            voice.effects.setMIDISequenceClock(head: 0, position: 0, clock: 0, running: false, loopStart: 0, loopEnd: 0)
            voice.effects.silenceExternal()
            voice.effects.externalTransport(position: 0, tempo: tempo ?? 120, beats: 4, unit: 4, playing: false)
            #endif
            voice.effects.resetTails(); voice.running = false
            JarasVoiceGain.setRenderEnabled(voice.gain, enabled: false)
        }
        scheduleMIDITakeCleanup()
        for head in 0..<2 {

for sampler in samplers.values { sampler.sequenceHead(Int32(head), position: 0, clock: 0, running: false, loopStart: 0, loopEnd: 0) }

            for bus in trackBuses.values { bus.effects.drumClock(head: head, position: 0, clock: 0, running: false, loopStart: 0, loopEnd: 0) }

            #if os(macOS)
            for bus in trackBuses.values { bus.effects.setMIDISequenceClock(head: head, position: 0, clock: 0, running: false, loopStart: 0, loopEnd: 0) }
            #endif
        }
    }
    private var virtualNoteTargets: [UInt8: [UUID: UInt8]] = [:]
    private struct LiveArpeggiator {
        var held: [UInt16: UInt8] = [:]
        var pressed: [UInt16] = []
        var step = 0
        var parameters: NativeArpeggiatorSettings?
        var sounding: UInt16?
        var task: Task<Void, Never>?
    }
    private var liveArpeggiators: [UUID: LiveArpeggiator] = [:]

    func playDrumPad(_ track: UUID?, effect: String, index: Int) {
        guard let voice = effects(for: track)?.drummerVoices[effect], voice.enabled else { return }
        do { if !engine.isRunning { try prepareDevice() }; setGraphRenderEnabled(true); voice.source.hit(UInt(index)) }
        catch { onError(error) }
    }
    private struct SynthPreviewTarget: Hashable { let track: UUID?; let effect: String }
    private struct SynthPreview {
        let voice: JarasCatSynth
        var keys: Set<UInt> = []
        var releasedAt: TimeInterval?
    }
    @discardableResult func playCatSynthKey(_ track: UUID?, effect: String, key: Int, velocity: Int) -> Bool {
        let target = SynthPreviewTarget(track: track, effect: effect)
        let note = UInt(key)
        if velocity == 0 {
            guard var preview = synthPreviews[target] else { return false }
            preview.voice.screenKey(note, velocity: 0)
            preview.keys.remove(note)
            if preview.keys.isEmpty { preview.releasedAt = ProcessInfo.processInfo.systemUptime }
            synthPreviews[target] = preview
            return true
        }
        do {
            guard outputAllowed, licenseAllowed else { return false }
            #if os(iOS)
            try prepareChangedMobileTrackGraph()
            #endif
            if !outputIsRunning { try prepareDevice() }
            guard let voice = effects(for: track)?.catSynthVoices[effect] else { return false }
            var preview = synthPreviews[target].flatMap { $0.voice === voice ? $0 : nil } ?? SynthPreview(voice: voice)
            preview.keys.insert(note)
            preview.releasedAt = nil
            synthPreviews[target] = preview
            setGraphRenderEnabled(true)
            #if os(macOS)
            bufferedOutput?.setLiveInstrumentMonitoring(true)
            #endif
            voice.screenKey(note, velocity: UInt(velocity))
            startMeterClock()
            return true
        } catch { onError(error); return false }
    }
    private func finishReleasedSynthPreviews(now: TimeInterval) {
        guard !synthPreviews.isEmpty else { return }
        for (target, preview) in synthPreviews {
            guard let released = preview.releasedAt, now - released >= 0.10 else { continue }
            if !preview.voice.screenVoiceIsActive || now - released > 8.5 { synthPreviews[target] = nil }
        }
        guard synthPreviews.isEmpty else { return }
        #if os(macOS)
        bufferedOutput?.setLiveInstrumentMonitoring(!armedInstrumentTracks.isEmpty || !auditionTracks.isEmpty)
        #endif
        refreshGraphRendering()
    }
    static let drumLearningNote = Notification.Name("CatLive.Drummer.learn")
    private func sendInstrumentMIDI(_ track: UUID, status: UInt8, number: UInt8, value: UInt8) {
        if let route = hardwareMIDIRoutes[track], route.allowed {
            route.sender.sendStatus(status, data1: number, data2: value)
        }
        if status & 0xf0 == 0x90, value > 0, soloRoutingOnlyTracks.contains(track) { return }
        trackBuses[track]?.effects.drumMIDI(status, number, value)
        #if os(macOS)
        trackBuses[track]?.effects.sendExternalMIDI(status: status, number: number, value: value)
        #endif
        for (key, sampler) in samplers where key.track == track && tracks[track]?.fx?.isEnabled(key.effect) == true {
            sampler.sendStatus(status, data1: number, data2: value)
        }
    }
    private func stopArpeggioNote(_ id: UUID) {
        guard let note = liveArpeggiators[id]?.sounding else { return }
        liveArpeggiators[id]?.sounding = nil
        sendInstrumentMIDI(id, status: 0x80 | UInt8(note >> 7), number: UInt8(note & 127), value: 0)
    }
    private func stopLiveArpeggiator(_ id: UUID) {
        stopArpeggioNote(id)
        liveArpeggiators.removeValue(forKey: id)?.task?.cancel()
    }

    private func arpeggiatorMIDI(_ id: UUID, status: UInt8, number: UInt8, value: UInt8) {
        let kind = status & 0xf0
        let key = (UInt16(status & 0x0f) << 7) | UInt16(number & 127)
        if kind == 0x90, value > 0 {
            if liveArpeggiators[id]?.held[key] == nil {
                liveArpeggiators[id, default: LiveArpeggiator()].pressed.append(key)
                liveArpeggiators[id]?.step = 0
            }
            liveArpeggiators[id]?.held[key] = value
        } else if kind == 0x80 || kind == 0x90 {
            if liveArpeggiators[id]?.held.removeValue(forKey: key) != nil {
                liveArpeggiators[id]?.pressed.removeAll { $0 == key }
                liveArpeggiators[id]?.step = 0
            }
            if liveArpeggiators[id]?.held.isEmpty == true { stopLiveArpeggiator(id) }
            return
        } else {
            if kind == 0xb0 && (number == 120 || number == 123) { stopLiveArpeggiator(id) }
            sendInstrumentMIDI(id, status: status, number: number, value: value)
            return
        }
        guard liveArpeggiators[id]?.task == nil else { return }
        liveArpeggiators[id]?.task = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled, let state = self.liveArpeggiators[id], !state.held.isEmpty {
                guard self.armedInstrumentTracks.contains(id), let parameters = self.tracks[id]?.fx?.midiArpeggio else {
                    self.stopLiveArpeggiator(id); return
                }
                let notes = parameters.direction == 3 ? state.pressed : state.pressed.sorted {
                    ($0 & 127, $0 >> 7) < ($1 & 127, $1 >> 7)
                }
                let step = state.parameters == parameters ? state.step : 0
                let choice = parameters.step(step, count: notes.count) { Int(notes[$0] & 127) }
                let source = notes[choice.note]
                guard let velocity = state.held[source] else { return }
                let note = source + UInt16(choice.transpose)
                let snapshot = self.latestPlayback?.snapshot
                let song = snapshot?.project.songs.first { $0.id == snapshot?.transport.songId }
                let position = self.presentationPosition(head: 0, sampledAt: CACurrentMediaTime()) ?? snapshot?.transport.position ?? 0
                let bpm = song?.tempoSection(at: position).bpm ?? self.tempo ?? 120
                let length = parameters.interval(transportBPM: bpm)
                self.liveArpeggiators[id]?.parameters = parameters
                self.liveArpeggiators[id]?.step = step + 1
                self.liveArpeggiators[id]?.sounding = note
                let started = DispatchTime.now().uptimeNanoseconds
                self.sendInstrumentMIDI(id, status: 0x90 | UInt8(note >> 7), number: UInt8(note & 127), value: velocity)
                do {
                    let gateEnd = started + UInt64(length * parameters.gateFraction * 1e9)
                    let next = started + UInt64(length * 1e9)
                    let beforeGate = DispatchTime.now().uptimeNanoseconds
                    if gateEnd > beforeGate { try await Task.sleep(nanoseconds: gateEnd - beforeGate) }
                    guard !Task.isCancelled else { return }
                    self.stopArpeggioNote(id)
                    let afterGate = DispatchTime.now().uptimeNanoseconds
                    if next > afterGate { try await Task.sleep(nanoseconds: next - afterGate) }
                } catch { return }
            }
        }
    }
    var onLiveKeyboardMIDI: ((UUID, UInt8, UInt8, UInt8) -> Void)?
    func releaseMIDINotes() {
        for route in hardwareMIDIRoutes.values { route.sender.releaseLive() }
        releaseKeyboardNotes()
        for id in Array(liveArpeggiators.keys) { stopLiveArpeggiator(id) }
        virtualNoteTargets.removeAll(); InstrumentKeyboardState.shared.reset()
        auditionHeld.removeAll()
        #if os(macOS)
        for bus in trackBuses.values { bus.effects.silenceExternal() }
        #endif

        for bus in trackBuses.values { bus.effects.drumMIDI(0xb0, 123, 0) }
        for sampler in samplers.values { sampler.silence() }

    }
    var midiSlotsProvider: () -> [Int32] = { AudioDeviceSettings.shared.midiSlots }
    /// Sem REC nem I a pista não recebe atividade MIDI (nota, CC, pitch bend,
    /// program...). Só passa o que encerra um som já tocando: note-off, pedal de
    /// sustain solto e All Notes/Sound Off. Igual ao Windows.
    nonisolated static func midiReleasesWhileDisarmed(status: UInt8, number: UInt8, value: UInt8) -> Bool {
        switch status & 0xf0 {
        case 0x80: return true
        case 0x90: return value == 0
        case 0xb0: return (number == 64 && value < 64) || number == 120 || number == 123
        default: return false
        }
    }
    func receiveMIDI(device: Int32,status: UInt8,number: UInt8,value: UInt8) {
        #if os(iOS)
        guard !usesSelectedHardware || (deviceSessionActive && outputAllowed) else { return }
        #endif
        let slots = midiSlotsProvider()
        let noteOn = status & 0xf0 == 0x90 && value > 0
        let releases = Self.midiReleasesWhileDisarmed(status: status, number: number, value: value)
        if noteOn && DrummerMIDILearn.pending { NotificationCenter.default.post(name: Self.drumLearningNote, object: self, userInfo: ["note": Int(number)]) }
        func accepts(_ track: Track) -> Bool {
            guard track.acceptsMIDI(status: status), let slot = track.midiInput,
                  (1...6).contains(slot), slots.indices.contains(slot - 1) else { return false }
            return slots[slot - 1] == device
        }

        for (id, row) in tracks where accepts(row) {
            if row.fx?.arpeggiatesMIDI == true {
                if armedInstrumentTracks.contains(id) { arpeggiatorMIDI(id, status: status, number: number, value: value) }
            } else {
                #if os(macOS)
                trackBuses[id]?.effects.sendExternalMIDI(status: status, number: number, value: value)
                #endif
                if armedInstrumentTracks.contains(id) {
                    trackBuses[id]?.effects.drumMIDI(status, number, value)
                    if let route = hardwareMIDIRoutes[id], route.allowed { route.sender.sendStatus(status, data1: number, data2: value) }
                }
            }
        }
        for (key, sampler) in samplers {
            guard let row = tracks[key.track], accepts(row), row.fx?.arpeggiatesMIDI != true,
                  row.fx?.isEnabled(key.effect) == true, releases || armedInstrumentTracks.contains(key.track) else { continue }
            sampler.sendStatus(status, data1: number, data2: value)
        }
        // Submit the audio events before publishing key highlights and meter activity.
        for (id, row) in tracks where accepts(row) && (releases || armedInstrumentTracks.contains(id)) {
            InstrumentKeyboardState.shared.receive(track: id, source: device, status: status, number: number, value: value)
        }
    }
    func playKeyboardNote(_ note: UInt8, velocity: UInt8 = 100) {
        #if os(iOS)
        guard !usesSelectedHardware || (deviceSessionActive && outputAllowed) else { return }
        #endif
        guard (21...108).contains(note) else { return }
        releaseKeyboardNote(note)
        let targets = armedInstrumentTracks.union(armedMIDIRecordingTracks).filter { tracks[$0]?.kind == .standard }
        let selected = max(0, min(16, UserDefaults.standard.integer(forKey: "jaras.keyboard.channel")))
        for id in targets {
            let channel = UInt8((selected == 0 ? max(1, tracks[id]?.midiChannel ?? 1) : selected) - 1)
            let status: UInt8 = 0x90 | channel
            guard tracks[id]?.acceptsMIDI(status: status) == true else { continue }
            virtualNoteTargets[note, default: [:]][id] = channel
            onLiveKeyboardMIDI?(id, status, note, velocity)
            guard armedInstrumentTracks.contains(id) else { continue }
            if tracks[id]?.fx?.arpeggiatesMIDI == true { arpeggiatorMIDI(id, status: status, number: note, value: velocity) }
            else { sendInstrumentMIDI(id, status: status, number: note, value: velocity) }

            InstrumentKeyboardState.shared.receive(track: id, source: Int32.min, status: status, number: note, value: velocity)
        }

}
    func releaseKeyboardNote(_ note: UInt8) {
        for (id, channel) in virtualNoteTargets.removeValue(forKey: note) ?? [:] {
            let status: UInt8 = 0x80 | channel
            onLiveKeyboardMIDI?(id, status, note, 0)
            if tracks[id]?.fx?.arpeggiatesMIDI == true { arpeggiatorMIDI(id, status: status, number: note, value: 0) }
            else { sendInstrumentMIDI(id, status: status, number: note, value: 0) }

            InstrumentKeyboardState.shared.receive(track: id, source: Int32.min, status: status, number: note, value: 0)
        }
    }
    func releaseKeyboardNotes() { for note in Array(virtualNoteTargets.keys) { releaseKeyboardNote(note) } }

    /// Plays a piano-roll key on the item's own track, armed or not.
    func auditionNote(_ track: UUID, note: UInt8, velocity: UInt8, channel: Int) {
        guard tracks[track]?.kind == .standard, outputAllowed, licenseAllowed, note < 128 else { return }
        do {
            #if os(iOS)
            try prepareChangedMobileTrackGraph()
            #endif
            if !outputIsRunning { try prepareDevice() }
        } catch { onError(error); return }
        releaseAuditionNote(track, note: note)
        auditionTail?.cancel(); auditionTail = nil
        if auditionTracks.insert(track).inserted {
            #if os(macOS)
            if !armedInstrumentTracks.contains(track) { trackBuses[track]?.effects.enableInstrumentMIDI(true) }
            bufferedOutput?.setLiveInstrumentMonitoring(true)
            #endif
        }
        refreshGraphRendering()
        let ch = UInt8(max(1, min(16, channel)) - 1)
        auditionHeld[track, default: [:]][note] = ch
        sendInstrumentMIDI(track, status: 0x90 | ch, number: note, value: max(1, min(127, velocity)))
        startMeterClock()
    }
    func releaseAuditionNote(_ track: UUID, note: UInt8) {
        guard let ch = auditionHeld[track]?.removeValue(forKey: note) else { return }
        if auditionHeld[track]?.isEmpty == true { auditionHeld[track] = nil }
        sendInstrumentMIDI(track, status: 0x80 | ch, number: note, value: 0)
        guard auditionHeld.isEmpty else { return }
        // Keep the graph rendering through the instrument's release tail.
        auditionTail = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let self, !Task.isCancelled, self.auditionHeld.isEmpty else { return }
            self.finishAudition()
        }
    }
    private func finishAudition() {
        let ended = auditionTracks
        auditionTracks.removeAll(); auditionTail = nil
        #if os(macOS)
        for id in ended where !armedInstrumentTracks.contains(id) { trackBuses[id]?.effects.enableInstrumentMIDI(false) }
        bufferedOutput?.setLiveInstrumentMonitoring(!armedInstrumentTracks.isEmpty || !synthPreviews.isEmpty)
        #endif
        refreshGraphRendering()
    }
    // Only a few milliseconds are read on the scheduling thread. The remaining
    // file continues streaming through AVAudioPlayerNode, without a PCM copy.
    private func scheduleLoop(file: AVAudioFile, player: SourcePlayer, clip: AudioClip, from start: Double, until end: Double, onset: Bool, at playbackTime: AVAudioTime? = nil) throws -> Double {
        let prepared = try prepareLoop(file: file, player: player, clip: clip, from: start, until: end, onset: onset)
        prepared.command(playbackTime)
        return prepared.end
    }
    private func prepareLoop(file: AVAudioFile, player: SourcePlayer, clip: AudioClip, from start: Double, until end: Double, onset: Bool, rampSeek: Bool = true, transportStart: Bool = false) throws -> (end: Double, command: @Sendable (AVAudioTime?) -> Void) {
        let rate = file.processingFormat.sampleRate
        let loopFirst = max(0, AVAudioFramePosition((clip.loopStart ?? 0) * rate))
        let loopEnd = min(file.length, loopFirst + AVAudioFramePosition((clip.loopLength ?? Double(file.length) / rate) * rate))
        let length = loopEnd - loopFirst
        guard length > 0 else { return (start, { _ in }) }
        var time = start
        var segments: [(first: AVAudioFramePosition, count: AVAudioFrameCount)] = []
        let limit = min(end, clip.startTime + clip.duration)
        while time < limit - 0.5 / rate / clip.audioRate && segments.count < 1024 {
            let elapsed = AVAudioFramePosition((((time - clip.startTime) * clip.audioRate + clip.sourceOffset) * rate).rounded())
            let first = loopFirst + ((elapsed - loopFirst) % length + length) % length
            let count = min(loopEnd - first, max(1, AVAudioFramePosition(((limit - time) * rate * clip.audioRate).rounded())), Int64(UInt32.max))
            segments.append((first, AVAudioFrameCount(count)))
            time += Double(count) / rate / clip.audioRate
        }
        let initial = try onset ? segments.first.map { try startCommand(file: file, player: player, first: $0.first, count: $0.count, rampSeek: rampSeek, transportStart: transportStart) } : nil
        let queued = initial == nil ? segments[...] : segments.dropFirst()
        return (time, { at in
            initial?(at)
            for segment in queued { player.scheduleSegment(file, startingFrame: segment.first, frameCount: segment.count, at: nil, completionHandler: nil) }
        })
    }
    nonisolated private static func readOnset(file: AVAudioFile, first: AVAudioFramePosition, frames: AVAudioFrameCount, rampSeek: Bool = true, transportStart: Bool = false) throws -> AVAudioPCMBuffer {
        guard let onset = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames) else {
            throw ProjectError.invalid("Could not prepare audio onset")
        }
        file.framePosition = first
        try file.read(into: onset, frameCount: frames)
        guard onset.frameLength > 0, let channels = onset.floatChannelData else {
            throw ProjectError.invalid("Could not read audio onset")
        }
        // A file's natural attack is already intentional PCM: a blanket ramp
        // erases short drum/click impulses. Ramp seeks and the explicit Stop-to-Play
        // boundary; keep future item/queue attacks and offline exports intact.
        let length = !rampSeek || (first == 0 && !transportStart) ? 0 : min(Int(onset.frameLength), Int(ceil(file.processingFormat.sampleRate * 0.003)))
        for channel in 0..<Int(onset.format.channelCount) {
            for sample in 0..<length { channels[channel][sample * onset.stride] *= Float(sample) / Float(max(1, length - 1)) }
        }
        return onset
    }
    private func startCommand(file: AVAudioFile, player: SourcePlayer, first: AVAudioFramePosition, count: AVAudioFrameCount, rampSeek: Bool = true, transportStart: Bool = false) throws -> @Sendable (AVAudioTime?) -> Void {
        let frames = min(count, AVAudioFrameCount(ceil(file.processingFormat.sampleRate * 0.1)))
        let key = OnsetKey(path: file.url.path, first: first, frames: frames, transportStart: transportStart)
        let onset: AVAudioPCMBuffer
        if transportStart || rampSeek {
            onset = try preparedOnsets[key] ?? Self.readOnset(file: file, first: first, frames: frames, transportStart: transportStart)
        } else {
            onset = try Self.readOnset(file: file, first: first, frames: frames, rampSeek: false)
        }
        return { playbackTime in
            let continuation: AVAudioTime?
            if let playbackTime, playbackTime.isSampleTimeValid {
                continuation = AVAudioTime(sampleTime: playbackTime.sampleTime + AVAudioFramePosition(onset.frameLength), atRate: playbackTime.sampleRate)
            } else { continuation = nil }
            player.scheduleBuffer(onset, at: playbackTime, options: .interrupts, completionHandler: nil)
            if count > onset.frameLength {
                player.scheduleSegment(file, startingFrame: first + AVAudioFramePosition(onset.frameLength), frameCount: count - onset.frameLength, at: continuation, completionHandler: nil)
            }
        }
    }
    func updateTimecode(_ snapshot: ShowSnapshot) {
        guard let song = snapshot.project.songs.first(where: { $0.id == snapshot.transport.songId }) else { return }
        if !masterConfigured || directory == nil { updateProgramChanges(song: song, transport: snapshot.transport); return }
        guard outputAllowed else { programChangeSender?.stop(); return }
        updateTimecode(song: song, transport: snapshot.transport)
    }
    private func updateProgramChanges(song: Song, transport: TransportState) {
        guard realtime, outputAllowed else { programChangeSender?.stop(); return }
        guard let track = song.tracks.first(where: { $0.kind == .programChange }) else {
            programChangeSender?.stop(); programChangeSignature = ""; return
        }
        if programChangeSender == nil { programChangeSender = JarasProgramChangeSender() }
        let muted = track.mute || (song.tracks.contains(where: { $0.solo }) && !track.solo)
        let markers = track.programChanges ?? []
        let destinations = (0..<6).map { AudioDeviceSettings.shared.resolvedMIDIDestination(AudioDeviceSettings.midiOutputSlotID($0)) }
        let prepared: [[String: Any]] = markers.map { marker in
            let slot = (marker.output ?? track.midiOutput ?? 0) - 1
            let destination: Int32 = (0..<6).contains(slot) ? destinations[slot] : 0
            return ["id": marker.id.uuidString, "position": marker.position, "program": marker.program, "channel": marker.channel, "destination": destination]
        }
        let signature = "\(track.id)-\(muted)-" + prepared.map { "\($0["id"]!):\($0["position"]!):\($0["program"]!):\($0["channel"]!):\($0["destination"]!)" }.joined(separator: ";")
        if signature != programChangeSignature {
            programChangeSignature = signature
            programChangeSender?.setMarkers(prepared, destination: 0, muted: muted)
        }
        programChangeSender?.setPosition(transport.position, subPosition: transport.subPlay.position, running: transport.playing,
            subRunning: transport.subPlay.playing, hostTime: mach_absolute_time(), promotion: UInt64(max(0, transport.subPlayPromotion ?? 0)))
    }
    private func updateTimecode(song: Song, transport: TransportState) {
        updateProgramChanges(song: song, transport: transport)
        guard let track = song.tracks.first(where: { $0.kind == .timecode }) else {
            if timecodeAnchor != nil {
                timecodeGenerator?.configurePosition(0, end: 0, hostTime: mach_absolute_time(), rate: 30, mode: "", running: false, destination: 0)
                timecodeAnchor = nil
            }
            return
        }
        if timecodeGenerator == nil {
            let format = AVAudioFormat(standardFormatWithSampleRate: hardwareFormat.sampleRate, channels: 2)!
            let generator = JarasTimecodeGenerator(format: format)
            let routes = [JarasChannelRouter.makeNode()]
            engine.attach(generator.node)
            for route in routes {
                JarasChannelRouter.setRenderEnabled(route, enabled: !realtime || renderEnabled)
                engine.attach(route); engine.connect(route, to: engine.mainMixerNode, fromBus: 0, toBus: engine.mainMixerNode.nextAvailableInputBus, format: hardwareFormat)
            }
            engine.connect(generator.node, to: routes.map { AVAudioConnectionPoint(node: $0, bus: 0) }, fromBus: 0, format: format)
            timecodeGenerator = generator; timecodeRoutes = routes
        }
        timecodeTrackID = track.id
        var settings = track.timecode ?? TimecodeSettings()
        let position = transport.playing || transport.paused == true ? transport.position : transport.editPosition ?? transport.position
        let span = TimecodePlaybackSpan(song: song, track: track, position: position, settings: settings, preferredRegion: transport.regionId)
        settings = span?.clip.timecode ?? settings
        let now = ProcessInfo.processInfo.systemUptime
        let delay = span?.delay ?? 0
        let time = span?.time ?? position + settings.offset
        let end = span?.end ?? time
        let speed = span?.speed ?? 1
        let active = transport.playing && span != nil && !track.mute && span?.clip.muted != true
        let mode = track.mute || span == nil || span?.clip.muted == true ? "" : settings.mode
        let destination = AudioDeviceSettings.shared.resolvedMIDIDestination(settings.midiDestination)
        let key = "\(span?.clip.id.uuidString ?? "")-\(span?.clip.startTime ?? 0)-\(active)-\(mode)-\(settings.frameRate)-\(destination)-\(settings.regionRelative)-\(settings.offset)-\(end)-\(speed)"
        let changed = timecodeAnchor.map { $0.key != key || (!mode.isEmpty && abs(time - ($0.position + (active ? (now + delay - $0.host) * speed : 0))) > (active ? 0.08 : 0.000001)) } ?? true
        // Re-anchoring clears the generator's native peak. Consume the audio
        // already rendered before a seek or delayed transport update resets it.
        // Inactive/MTC states discard pending readings immediately instead.
        if let bank = trackPeaks[track.id] {
            let peak = timecodeGenerator?.takePeak() ?? 0
            if active && mode == "ltc" {
                bank.recordPeak(peak, slot: 0); bank.recordPeak(peak, slot: 1)
            } else {
                _ = bank.takePeak(0); _ = bank.takePeak(1)
                meters[track.id]?.reset()
            }
        }
        if changed {
            timecodeGenerator?.configurePosition(time, end: end, hostTime: mach_absolute_time() + AVAudioTime.hostTime(forSeconds: delay), rate: settings.frameRate, speed: speed, mode: mode, running: active, destination: destination)
            timecodeAnchor = (key,time,now + delay)
        }
        if timecodePreviewGain?.original != track.volume { timecodePreviewGain = nil }
        timecodePhaseInverted = track.phaseInverted == true
        let manual = timecodePreviewGain?.value ?? track.volume
        timecodeGenerator?.setGain(Float(effectiveLoopGain(track.id, manual: manual)) * (timecodePhaseInverted ? -1 : 1))
        configureRoutes(timecodeRoutes, patches: mode == "ltc" && !masterSolo ? track.outputPatches : [])
    }
    func refreshMetronome() {
        // Apply the user switch directly to the render thread, even without a
        // current transport snapshot. Clock updates cannot reopen this gate.
        metronome?.setEnabled(MetronomeSettings.shared.enabled)
        if metronome != nil { configureRoutes([metronomeRoute], patches: [MetronomeSettings.shared.output]) }
        if let metronome, let latestPlayback,
           let song = latestPlayback.snapshot.project.songs.first(where: { $0.id == latestPlayback.snapshot.transport.songId }) {
            prepareMetronomeProgram(song: song, generator: metronome)
        }
        let settings = MetronomeSettings.shared
        func gain(_ db: Double) -> Float { db <= -60 ? 0 : Float(pow(10, min(6, db) / 20)) }
        metronome?.setGainA(gain(settings.gainA), gainB: gain(settings.gainB))
    }
    private func detachClickTrack() {
        for click in clickGenerators { engine.detach(click.node) }
        clickGenerators.removeAll(); clickTrackID = nil; clickSections.removeAll(); clickPlaybackContexts.removeAll()
    }
    private func prepareClickTrack(song: Song) throws {
        guard let track = song.tracks.first(where: { $0.kind == .click }) else {
            if clickTrackID != nil { detachClickTrack() }
            return
        }
        let soundChanged = clickSoundPath != track.clickSound?.path || clickSample == nil
        if soundChanged {
            let url = track.clickSound.map { directory!.projectMedia($0.path) }
            if let url, !FileManager.default.fileExists(atPath: url.path) {
                clickSample = Data() // Opening with missing media keeps the custom click silent.
            } else { clickSample = try ClickAudioSample.load(sampleRate: hardwareFormat.sampleRate, url: url) }
            clickSoundPath = track.clickSound?.path
        }
        if clickTrackID != track.id {
            detachClickTrack()
            let bus = trackBus(for: track.id)
            let format = AVAudioFormat(standardFormatWithSampleRate: hardwareFormat.sampleRate, channels: 2)!
            for _ in 0..<2 {
                let click = JarasMetronomeGenerator(format: format)
                engine.attach(click.node)
                engine.connect(click.node, to: bus.mix, fromBus: 0, toBus: bus.mix.nextAvailableInputBus, format: format)
                clickGenerators.append(click)
            }
            clickTrackID = track.id
        }
        // Structural edits invalidate membership; actual programs are committed
        // per head with its current transport scope before configuring the clock.
        clickPlaybackContexts.removeAll()
        if soundChanged { clickSections.removeAll() }
    }
    private func updateClickPosition(_ transport: TransportState, only head: Int? = nil) {
        guard let playback = latestPlayback,
              let song = playback.snapshot.project.songs.first(where: { $0.id == transport.songId }),
              let track = song.tracks.first(where: { $0.id == clickTrackID }) else { return }
        let selectedTracks = Set(playback.snapshot.project.regionSetlist?.subplayExclusiveTrackIDs ?? [])
        for (index, click) in clickGenerators.enumerated() where head == nil || head == index {
            let context = ClickTrackProgram.playbackContext(song: song, track: track, transport: transport,
                head: index, selectedTracks: selectedTracks)
            if clickPlaybackContexts[index] != context {
                let sections = ClickTrackProgram.sections(song: song, track: track, transport: transport,
                    head: index, selectedTracks: selectedTracks)
                if clickSections[index] != sections {
                    let values = sections.map { ["start": $0.start, "end": $0.end, "origin": $0.origin, "bpm": $0.bpm, "bpmSlope": $0.bpmSlope,
                        "beats": Double($0.beats), "unit": Double($0.unit)] }
                    click.setClickSections(values, sound: clickSample ?? Data())
                    clickSections[index] = sections
                }
                clickPlaybackContexts[index] = context
            }
            let position = index == 0 ? transport.position : transport.subPlay.position
            let host = audioHostTime(position: position, head: index) ?? mach_absolute_time()
            let sample = realtime ? nodeSampleTime(host: host, anchor: click.node.lastRenderTime ?? manualHardwareRenderTime ?? engine.outputNode.lastRenderTime).map(Double.init) ?? .nan : Double(engine.manualRenderingSampleTime)
            click.configurePosition(position, hostTime: host, running: index == 0 ? transport.playing : transport.subPlay.playing,
                loopStart: index == 0 && transport.loop.enabled ? transport.loop.start ?? 0 : 0,
                loopEnd: index == 0 && transport.loop.enabled ? transport.loop.end ?? 0 : 0, sampleTime: sample)
        }
    }
    private func prepareMetronomeProgram(song: Song, generator metronome: JarasMetronomeGenerator) {
        let settings = MetronomeSettings.shared
        let key = MetronomePreparationKey(song: song.id, revision: settings.soundRevision, bpm: song.bpm,
            beats: song.meterBeats, unit: song.meterUnit, duration: song.duration, markers: song.markers)
        if metronomePreparationKey != key {
            metronomePreparationKey = key
            let request = settings.soundRequest(sampleRate: hardwareFormat.sampleRate), mode = settings.mode
            let cached = metronomeSoundRevision == settings.soundRevision
                ? MetronomeSoundBuffers(accent: metronomeSounds.0, regular: metronomeSounds.1) : nil
            metronomeSoundPreparation?.cancel()
            metronomeSoundPreparation = Task { @MainActor [weak self] in
                do {
                    let prepared = try await AudioFileRead.prepare { cancelled in
                        let sounds = try cached ?? request.make()
                        let sections = song.tempoSections(until: max(song.duration, (song.markers?.map(\.position).max() ?? 0) + 1))
                        let program = JarasMetronomeGenerator.prepareSections(sections.map {
                            ["start": $0.start, "bpm": $0.bpm, "bpmSlope": $0.bpmSlope, "beats": $0.beats, "unit": $0.unit]
                        }, soundA: sounds.accent, soundB: sounds.regular, mode: mode)
                        if cancelled() { throw CancellationError() }
                        return PreparedMetronome(sounds: sounds, sections: sections, program: program)
                    }
                    guard let self, self.metronome === metronome, self.metronomePreparationKey == key,
                          !Task.isCancelled else { return }
                    metronome.applyPreparedSections(prepared.program)
                    self.metronomeSounds = (prepared.sounds.accent, prepared.sounds.regular)
                    self.metronomeSoundRevision = key.revision
                    self.metronomeTiming = prepared.sections
                    self.metronomeSoundPreparation = nil
                } catch {
                    guard let self, self.metronome === metronome, self.metronomePreparationKey == key,
                          !(error is CancellationError) else { return }
                    MetronomeSettings.shared.error = error.localizedDescription
                    self.metronomeSoundPreparation = nil
                    self.metronomePreparationKey = nil
                }
            }
        }
    }
    private func updateMetronome(song: Song, transport: TransportState) {
        guard let metronome else { return }
        let settings = MetronomeSettings.shared
        prepareMetronomeProgram(song: song, generator: metronome)
        func gain(_ db: Double) -> Float { db <= -60 ? 0 : Float(pow(10, min(6, db) / 20)) }
        metronome.setGainA(gain(settings.gainA), gainB: gain(settings.gainB))
        let host = audioHostTime(position: transport.position, head: 0) ?? mach_absolute_time()
        let sample = nodeSampleTime(host: host, anchor: metronome.node.lastRenderTime ?? manualHardwareRenderTime ?? engine.outputNode.lastRenderTime)
        // Keep the lightweight clock armed while disabled. The UI toggle only
        // changes the generator's atomic gate, never querying graph render time.
        metronome.configurePosition(transport.position, hostTime: host, running: transport.playing,
            loopStart: transport.loop.enabled ? transport.loop.start ?? 0 : 0, loopEnd: transport.loop.enabled ? transport.loop.end ?? 0 : 0,
            sampleTime: sample.map(Double.init) ?? .nan)
    }

    private func updateClipPitches(_ song: Song) {
        clipPitches.removeAll(keepingCapacity: true)
        clipPitches.reserveCapacity(clips.count)
        for (_, clip) in clips {
            clipPitches[clip.id] = Float((clip.pitchSemitones ?? 0) * 100)
        }

        let pitched = song.parts.filter { $0.semitones != 0 }
        guard !pitched.isEmpty else { return }
        let hierarchy = TrackHierarchy(song.tracks)
        var regionsByTrack: [UUID: [UUID: Int]] = [:]
        for region in pitched {
            let targets = song.pitchTargets(region)
            var included = targets.tracks.union(targets.groups)
            for group in targets.groups { included.formUnion(hierarchy.descendants(of: group)) }
            for track in included { regionsByTrack[track, default: [:]][region.id] = region.semitones }
        }

        var owners: [PitchRange: UUID?] = [:]
        for track in song.tracks where track.kind == .standard {
            guard let regions = regionsByTrack[track.id] else { continue }
            for source in track.clips where source.frozenMIDI != true && source.renderedTiming != true {
                guard let fragments = clipFragments[source.id] else { continue }
                let range = PitchRange(start: source.startTime, end: source.startTime + source.duration, preferred: source.regionOwnerID)
                let owner: UUID?
                if let cached = owners[range] {
                    owner = cached
                } else {
                    owner = song.regionOwnerForMedia(at: range.start, end: range.end, preferred: range.preferred)
                    owners.updateValue(owner, forKey: range)
                }
                guard let owner, let semitones = regions[owner] else { continue }
                for fragment in fragments {
                    clipPitches[fragment] = Float(((source.pitchSemitones ?? 0) + Double(semitones)) * 100)
                }
            }
        }
    }

    func update(_ snapshot: ShowSnapshot, revision: UInt64, sampledAt: Double = ProcessInfo.processInfo.systemUptime) throws {
        if snapshot.transport.subPlay.playing, subplayDestination.task == nil, subplayDestination.key != nil {
            subplayDestination.cancel()
        }
        guard directory != nil else { return }
        #if os(macOS)
        // A clocked empty tab has already allocated its hardware graph without
        // any track branches. Replace that empty topology before its first
        // tracks are attached; adding them live can silence the entire output.
        // Existing tracks, monitored input, instruments and playing tabs keep
        // their prepared graph and plugin instances.
        if realtime, engine.isRunning, tracks.isEmpty, trackBuses.isEmpty,
           !transportWasRunning, voices.isEmpty, !hasPadPlayback,
           inputMonitors.isEmpty, recordingTaps.isEmpty, !instrumentRenderPending,
           let song = snapshot.project.songs.first(where: { $0.id == snapshot.transport.songId }),
           song.tracks.contains(where: { $0.kind == .standard || $0.kind == .click || $0.clips.contains(where: \.isProjectionMedia) }) {
            configureGraph(directory: directory)
        }
        #endif
        if !outputAllowed {
            latestPlayback = (snapshot, revision)
        let padDestination = snapshot.project.songs.first { $0.id == snapshot.transport.songId }?
            .tracks.first { $0.role.rawValue == "vinhetas" }?.id
        for (voice, destination) in Array(padTracks) where destination != padDestination { stopPad(voice) }
            stop()
            return
        }
        #if os(macOS)
        if usesSelectedHardware, !engine.isRunning { try requireSelectedOutput() }
        #endif
        // Project loading is permitted without an available audio device.
        // Build its graph only after a valid hardware format is available.
        try configureMaster()
        var tempoResetCommands: [@Sendable () -> Void] = []
        preparedTiming.beginUpdates()
        defer { preparedTiming.endUpdates() }
        func cancelPendingTempoVoice(_ key: VoiceKey, _ voice: Voice) {
            // Stop only pending sources: interrupting a buffer does not clear
            // the separately queued file continuation. Keep the graph attached.
            voice.volume = 0
            JarasVoiceGain.setRenderEnabled(voice.gain, enabled: false)
            let player = voice.player
            tempoResetCommands.append { voice.stopSource() }
            voiceClockAnchors[ObjectIdentifier(player)] = nil
            voices[key] = nil
            idleVoices[voice.track, default: []].append(voice)
        }
        let previousPlayback = latestPlayback
        let previousTransportPositions = lastPosition
        var previousSourcePositions = lastPosition
        if realtime {
            let host = mach_absolute_time()
            for (head, anchor) in headAudioClock {
                let elapsed = host >= anchor.host ? AVAudioTime.seconds(forHostTime: host - anchor.host) : -AVAudioTime.seconds(forHostTime: anchor.host - host)
                previousSourcePositions[head] = anchor.position + elapsed
            }
        }
        latestPlayback = (snapshot, revision)
        let padDestination = snapshot.project.songs.first { $0.id == snapshot.transport.songId }?
            .tracks.first { $0.role.rawValue == "vinhetas" }?.id
        for (voice, destination) in Array(padTracks) where destination != padDestination { stopPad(voice) }
        // An edit can republish the last transport sample after plugin loading
        // or history work. Compare positions at their sample epochs; receipt
        // time would turn that unchanged position into a false backward seek.
        // Offline rendering advances on the render clock. File I/O, plugin
        // preparation and shared CI scheduling must never resemble a seek.
        let now = realtime ? sampledAt : Double(engine.manualRenderingSampleTime) / engine.manualRenderingFormat.sampleRate
        let elapsed = now - lastUpdate; lastUpdate = now
        let transport = snapshot.transport
        let exclusiveSubplayTracks = Set(snapshot.project.regionSetlist?.subplayExclusiveTrackIDs ?? [])
        let running = transport.playing || transport.subPlay.playing
        let stoppedOnThisUpdate = transportWasRunning && !running
        if stoppedOnThisUpdate {
            // Clear both players and effect memory, while keeping the device warm.
            stop()
        }
        guard let song = snapshot.project.songs.first(where: { $0.id == transport.songId }) else { stop(); return }
        #if os(macOS)
        let idlePosition = transport.editPosition ?? transport.position
        let currentIdleKey = idlePreparationKey(song: song.id, position: idlePosition, revision: revision)
        if realtime, bufferedOutput != nil, !running, !stoppedOnThisUpdate,
           let previousPlayback, previousPlayback.revision == revision,
           previousPlayback.snapshot.transport.songId == song.id {
            let previous = previousPlayback.snapshot.transport
            if (previous.editPosition ?? previous.position) != idlePosition {
                cancelVoicePreparation()
                lightIdleCursorKey = currentIdleKey
                // A cursor move inside the selected song leaves its reader
                // reservation in place. The foreground gate pauses warm-up.
            }
        } else {
            lightIdleCursorKey = nil
        }
        #endif
        let changedLoopGains = updateLoopGainContext(song: song, transport: transport, revision: revision)
        let timelineScale = songID == song.id && song.projectTime.timebase == .relative ? (tempo ?? song.bpm) / song.bpm : 1
        let tempoChanged = abs(timelineScale - 1) > 0.0000001
        let previousSong = previousPlayback?.snapshot.project.songs.first { $0.id == song.id }
        let markerTempoChanged = self.revision != revision && songID == song.id && previousSong.map { old in
            let before = Dictionary(uniqueKeysWithValues: (old.markers ?? []).filter(\.isTempo).map { ($0.id, $0) })
            let after = (song.markers ?? []).filter(\.isTempo)
            return before.count != after.count || after.contains { marker in
                guard let prior = before[marker.id] else { return true }
                return prior.tempoBPM != marker.tempoBPM || prior.tempoTimebase != marker.tempoTimebase || prior.tempoCurve != marker.tempoCurve ||
                    prior.tempoReferenceBPM != marker.tempoReferenceBPM
            }
        } == true
        if tempoChanged || markerTempoChanged { lastTempoEditTime = now }
        if tempoChanged {
            for head in Array(lastPosition.keys) {
                let old = lastPosition[head]!
                if let host = audioHostTime(position: old, head: head) { setHeadAudioClock((old * timelineScale, host), head: head) }
                lastPosition[head] = old * timelineScale
            }
        }
        tempo = song.bpm
        if tempoChanged || markerTempoChanged {
            for (head, position) in previousSourcePositions { advanceContiguousVoices(head: head, position: position) }
        }
        if self.revision != revision || songID != song.id || lastVideoNoAudio != VideoMediaSettings.shared.noAudio {
            failedPlaybackFiles.removeAll(keepingCapacity: true)
            lastVideoNoAudio = VideoMediaSettings.shared.noAudio
            if songID != song.id { stop() }
            if song.tracks.contains(where: { tracks[$0.id]?.midiInput != $0.midiInput || tracks[$0.id]?.midiChannel != $0.midiChannel }) { releaseMIDINotes() }
            tracks = Dictionary(uniqueKeysWithValues: song.tracks.filter { $0.kind == .standard || $0.kind == .click || $0.clips.contains(where: \.isProjectionMedia) }.map { ($0.id, $0) })
            // Gate only live input, before track FX/routing. Keep the source and
            // capture tap running so toggling monitoring cannot interrupt a take.
            for (id, monitor) in inputMonitors {
                monitor.gate.outputVolume = tracks[id] == nil || tracks[id]?.silencesInput == true || soloRoutingOnlyTracks.contains(id) ? 0 : 1
            }
            allowsTempoChanges = song.projectTime.timebase == .relative || song.tempoMarkersAffectAudio || song.tracks.contains { $0.clips.contains { $0.elasticPoints?.isEmpty == false } }
            var tempoPrograms = AudioTempoPrograms(song: song)
            let playbackStarts = PlaybackItemStartIndex(song: song)
            let previousFragmentOwners = Dictionary(uniqueKeysWithValues: clipFragments.flatMap { original, fragments in
                fragments.map { ($0, original) }
            })
            clipFragments.removeAll(keepingCapacity: true); fragmentStarts.removeAll(keepingCapacity: true); fragmentPlaybackStarts.removeAll(keepingCapacity: true)
            contiguousNext.removeAll(keepingCapacity: true); contiguousPrevious.removeAll(keepingCapacity: true); contiguousSourceEnd.removeAll(keepingCapacity: true)
            overlapEnvelopes.removeAll(keepingCapacity: true)
            clips = song.tracks.flatMap { track in
                let envelopes = NativeEffectsChain.overlapEnvelopes(for: track)
                return track.clips.filter { clip in
                    guard let path = clip.audioFile?.path, !clip.isImage, track.kind == .standard || clip.isProjectionMedia else { return false }
                    if clip.isProjectionMedia && VideoMediaSettings.shared.noAudio { return false }
                    return !missingAudioPaths.contains(path)
                }.flatMap { clip in
                    let fragments = tempoPrograms.fragments(for: clip)
                    if let envelope = envelopes[clip.id.uuidString.lowercased()] {
                        for fragment in fragments { overlapEnvelopes[fragment.id] = envelope }
                    }
                    clipFragments[clip.id] = fragments.map(\.id)
                    if let last = fragments.last {
                        let sourceEnd = last.sourceOffset + last.duration * last.audioRate
                        let continuous = zip(fragments, fragments.dropFirst()).allSatisfy { a, b in
                            abs(a.startTime + a.duration - b.startTime) < 0.000001 &&
                            abs(a.sourceOffset + a.duration*a.audioRate - b.sourceOffset) < 0.000001
                        } && (clip.loopLength == nil || sourceEnd <= (clip.loopStart ?? 0) + clip.loopLength! + 0.000001)
                        if continuous {
                            for fragment in fragments { contiguousSourceEnd[fragment.id] = sourceEnd }
                            for (a, b) in zip(fragments, fragments.dropFirst()) { contiguousNext[a.id] = b.id; contiguousPrevious[b.id] = a.id }
                        }
                    }
                    let playbackStart = playbackStarts.start(for: clip)
                    for fragment in fragments {
                        fragmentStarts[fragment.id] = clip.startTime
                        fragmentPlaybackStarts[fragment.id] = playbackStart
                    }
                    return fragments.map { (track.id, $0) }
                }
            }
            for voice in voices.values {
                voice.effects?.setOverlapEnvelope(overlapEnvelopes[voice.clip.id])
            }
            updateItemContinuations(previousSong: previousSong)
            playbackClipIndex = AudioClipPlaybackIndex(clips: clips.map { $0.1 })
            clipIndices = Dictionary(uniqueKeysWithValues: clips.enumerated().map { ($0.element.1.id, $0.offset) })
            let metered = song.tracks.filter { $0.kind == .standard || $0.kind == .timecode || $0.kind == .click || $0.clips.contains(where: \.isProjectionMedia) }
            let activeIDs = Set(metered.map(\.id))
            for id in trackPeaks.keys where !activeIDs.contains(id) {
                if let bus = trackBuses[id] { JarasEqualizer.setOutputMeteringEnabled(bus.controls, enabled: false) }
            }
            trackPeaks = trackPeaks.filter { activeIDs.contains($0.key) }
            for track in metered where trackPeaks[track.id] == nil {
                trackPeaks[track.id] = JarasMeterBank()
                // Monitoring may create a bus before its track becomes metered.
                // Reusing a removed track must also discard its former peaks.
                if let bus = trackBuses[track.id] {
                    _ = JarasEqualizer.takeOutputPeak(bus.controls, channel: 0)
                    _ = JarasEqualizer.takeOutputPeak(bus.controls, channel: 1)
                    JarasEqualizer.setOutputMeteringEnabled(bus.controls, enabled: true)
                }
            }
            // Prepare routing before Play so starting a file only adds its source.
            for track in song.tracks where track.kind == .standard || track.kind == .click || track.clips.contains(where: \.isProjectionMedia) { _ = trackBus(for: track.id) }
            try prepareClickTrack(song: song)
            connectTrackRouting()
            for id in Array(idleVoices.keys) where tracks[id] == nil {
                for voice in idleVoices.removeValue(forKey: id) ?? [] { disposeDeletedVoice(voice) }
            }
            self.revision = revision; songID = song.id
            masterFXSettings = snapshot.project.masterFX ?? NativeFXSettings()
            masterPatches = snapshot.project.masterOutputPatches
            masterPan = snapshot.project.masterPan ?? 0
            master = snapshot.project.masterVolume ?? 1; masterMuted = snapshot.project.masterMute ?? false
            masterSolo = snapshot.project.masterSolo ?? false
            masterMono = snapshot.project.masterMono ?? false
            let byID = Dictionary(uniqueKeysWithValues: clips.map { ($0.1.id, $0) })
            // Tempo-marker edits retime only their occupied regions; song.bpm
            // need not change. Match the same source span after that retiming
            // instead of stopping its player because its timeline bounds moved.
            var retainedTempoVoices = Set<VoiceKey>()
            var tempoAppendCommands: [@Sendable () -> Void] = []
            var rebasedHeads = Set<Int>()
            let previousHeadPositions = previousSourcePositions
            var committedTempoSources: [ObjectIdentifier: Double] = [:]
            var audibleTempoPlayers = Set<ObjectIdentifier>()
            if tempoChanged || markerTempoChanged {
                // An edit can arrive after the old fragment ended but before
                // the next ordinary update retired it. Free that identity
                // before the sounding successor claims a merged fragment.
                for key in Array(voices.keys) {
                    if let voice = voices[key], let old = previousHeadPositions[key.head],
                       voice.clip.startTime + voice.clip.duration <= old { remove(key, keepingTailAt: old) }
                }
                for (key, voice) in voices {
                    let identity = ObjectIdentifier(voice.player)
                    // A replacement needs the same preroll as a fresh start.
                    // Keep an imminent queued onset even before the player has
                    // consumed it; stopping/rewarming all stems can otherwise
                    // spend its remaining deadline and create a silent edge.
                    let lead = realtime ? 0.05 + voice.scheduledProcessingDelay : 0
                    committedTempoSources[identity] = sourcePositionAtRenderClock(voice, protectingOnsetFor: lead)
                    if let old = previousHeadPositions[key.head], old >= voice.clip.startTime,
                       old < voice.clip.startTime + voice.clip.duration { audibleTempoPlayers.insert(identity) }
                }
            }
            func hasCommittedOnset(_ voice: Voice) -> Bool {
                committedTempoSources[ObjectIdentifier(voice.player)] != nil
            }
            if tempoChanged || markerTempoChanged {
                // Remove pending identities before remapping sounding voices.
                // When fragments merge, a future source must never claim the
                // merged item's key ahead of the player already being heard.
                for key in Array(voices.keys) {
                    guard let voice = voices[key], let old = previousHeadPositions[key.head],
                          voice.clip.startTime > old, !hasCommittedOnset(voice) else { continue }
                    cancelPendingTempoVoice(key, voice)
                }
            }
            if markerTempoChanged {
                let nextFragmentOwners = Dictionary(uniqueKeysWithValues: clipFragments.flatMap { original, fragments in
                    fragments.map { ($0, original) }
                })
                let fragmentsByOwner = Dictionary(grouping: clips, by: { nextFragmentOwners[$0.1.id] ?? $0.1.id })
                // The audible source owns a merged fragment before a source
                // whose onset has only reached the stretcher's preroll.
                let orderedKeys = voices.keys.sorted { left, right in
                    let a = voices[left]!, b = voices[right]!
                    let aAudible = audibleTempoPlayers.contains(ObjectIdentifier(a.player))
                    let bAudible = audibleTempoPlayers.contains(ObjectIdentifier(b.player))
                    if aAudible != bAudible { return aAudible }
                    return a.clip.startTime < b.clip.startTime
                }
                for key in orderedKeys {
                    guard var voice = voices[key], let owner = previousFragmentOwners[key.clip],
                          let old = previousHeadPositions[key.head], old < voice.clip.startTime + voice.clip.duration else { continue }
                    let identity = ObjectIdentifier(voice.player)
                    let audible = audibleTempoPlayers.contains(identity)
                    let sourcePosition: Double
                    if audible {
                        sourcePosition = voice.clip.sourceOffset + (old - voice.clip.startTime) * voice.clip.audioRate
                    } else if let rendered = committedTempoSources[identity] {
                        let end = voice.clip.sourceOffset + voice.clip.duration * voice.clip.audioRate
                        sourcePosition = min(max(voice.clip.sourceOffset, rendered), end - 0.5 / voice.file.processingFormat.sampleRate)
                    } else { continue }
                    guard let current = fragmentsByOwner[owner]?.first(where: { track, clip in
                        track == voice.track && clip.audioFile?.path == voice.clip.audioFile?.path &&
                        sourcePosition >= clip.sourceOffset && sourcePosition < clip.sourceOffset + clip.duration * clip.audioRate
                    }) else { continue }
                    let nextKey = VoiceKey(clip: current.1.id, head: key.head)
                    if nextKey != key {
                        guard voices[nextKey] == nil else { continue }
                        setVoice(voices.removeValue(forKey: key), for: nextKey)
                    }
                    // Returning markers to the same rate may merge fragments.
                    // Append any newly exposed source frames to the running
                    // queue instead of restarting its decoder and stretcher.
                    if voice.continuousSource || current.1.loopLength == nil {
                        let end = min(voice.file.length, AVAudioFramePosition((contiguousSourceEnd[current.1.id] ?? (current.1.sourceOffset + current.1.duration * current.1.audioRate)) * voice.file.processingFormat.sampleRate))
                        let count = end - voice.scheduledSourceEnd
                        if count > 0 && count <= Int64(UInt32.max) {
                            let player = voice.player, file = voice.file, first = voice.scheduledSourceEnd
                            tempoAppendCommands.append {
                                if let source = voice.prepared { source.setEndFrame(Double(end)); return }
                                player.scheduleSegment(file, startingFrame: first,
                                    frameCount: AVAudioFrameCount(count), at: nil, completionHandler: nil)
                            }
                            voice.scheduledSourceEnd = end
                        }
                    }
                    setVoice(voice, for: nextKey)
                    retainedTempoVoices.insert(nextKey)
                    if audible, !tempoChanged, !rebasedHeads.contains(key.head), let old = previousHeadPositions[key.head],
                       old >= voice.clip.startTime, old < voice.clip.startTime + voice.clip.duration {
                        let mapped = current.1.startTime + (sourcePosition - current.1.sourceOffset) / current.1.audioRate
                        if abs(mapped - old) > 0.0000001 {
                            if let host = audioHostTime(position: old, head: key.head) { setHeadAudioClock((mapped, host), head: key.head) }
                            // Keep the UI snapshot's age separate from the
                            // audible head. Initial source preparation/preroll
                            // can put them on opposite sides of a tempo edge.
                            if let previous = previousTransportPositions[key.head] {
                                let source = voice.clip.sourceOffset + (previous - voice.clip.startTime) * voice.clip.audioRate
                                lastPosition[key.head] = current.1.startTime + (source - current.1.sourceOffset) / current.1.audioRate
                            }
                            rebasedHeads.insert(key.head)
                        }
                    }
                }
            }
            for command in tempoAppendCommands { command() }
            for key in Array(voices.keys) {
                guard let voice = voices[key] else { continue }
                let retainedSplit: Bool
                if !tempoChanged, !markerTempoChanged, let current = byID[key.clip],
                   itemContinuations[key.clip] != nil,
                   let sourceEnd = contiguousSourceEnd[key.clip],
                   abs(current.1.audioRate - voice.clip.audioRate) < 0.000001,
                   abs(current.1.duration - voice.clip.duration) > 0.000001 {
                    retainedSplit = sourceEnd + 0.000001 >= voice.clip.sourceOffset + voice.clip.duration * voice.clip.audioRate
                } else { retainedSplit = false }
                guard let current = byID[key.clip], current.0 == voice.track,
                      (retainedTempoVoices.contains(key) ||
                       (abs(current.1.startTime - voice.clip.startTime * timelineScale) < 0.000001 &&
                        (retainedSplit || abs(current.1.duration - voice.clip.duration * timelineScale) < 0.000001))),
                      (retainedTempoVoices.contains(key) || abs(current.1.sourceOffset - voice.clip.sourceOffset) < 0.000001), current.1.loopStart == voice.clip.loopStart, current.1.loopLength == voice.clip.loopLength,
                      current.1.audioFile?.path == voice.clip.audioFile?.path,
                      (current.1.frozenMIDI == true) == (voice.clip.frozenMIDI == true) else {
                    if (tempoChanged || markerTempoChanged), let previous = previousHeadPositions[key.head],
                       voice.clip.startTime > previous, !hasCommittedOnset(voice) {
                        cancelPendingTempoVoice(key, voice)
                    } else { remove(key) }
                    continue
                }
                // A scheduled future onset has a wall-clock deadline, so only
                // that pending voice needs a new deadline after a tempo edit.
                let position = key.head == 0 ? transport.position : transport.subPlay.position
                if (tempoChanged || markerTempoChanged) && current.1.startTime > position &&
                    !retainedTempoVoices.contains(key) && !hasCommittedOnset(voice) {
                    // This pending source has only rendered silence. Cancel its
                    // old deadline without disconnecting the track converter.
                    // Rebuilding that graph for every future stem stalls the UI.
                    cancelPendingTempoVoice(key, voice)
                    continue
                }
                let requiresStretch = allowsTempoChanges || abs(current.1.audioRate - 1) >= 0.000001 || abs(voice.pitch) >= 0.000001
                if voice.usesStretch != requiresStretch { remove(key); continue }
                if current.1.audioRate != voice.clip.audioRate {
                    configureStretch(voice, rate: current.1.audioRate, pitch: voice.pitch)
                }
                var updated = voice
                if current.1.loopLength != nil && (tempoChanged || markerTempoChanged) {
                    // The player already owns these source frames. Its queue
                    // endpoint is not a wall-clock position after a tempo edit.
                    // Remap it before scheduling the next chunk; otherwise a
                    // slowdown enqueues earlier audio again several seconds later.
                    let queuedSource = voice.clip.sourceOffset + (voice.scheduledUntil - voice.clip.startTime) * voice.clip.audioRate
                    updated.scheduledUntil = current.1.startTime + (queuedSource - current.1.sourceOffset) / current.1.audioRate
                }
                if retainedSplit { updated.continuousSource = true }
                updated.clip = current.1
                applyClipFX(current.1.fx ?? emptyFX, to: &updated)
                setVoice(updated, for: key)

            }
            for (head, position) in previousSourcePositions { advanceContiguousVoices(head: head, position: position) }
            // Pending DSP has only processed silence. Resetting those audio
            // units synchronously can stall the graph; clearing the source
            // queue is sufficient, and warmPlayer establishes a fresh clock.
            for command in tempoResetCommands { command() }
            for key in Array(effectTails.keys) {
                guard var tail = effectTails[key], let current = byID[key.clip], current.0 == tail.voice.track,
                      (current.1.frozenMIDI == true) == (tail.voice.clip.frozenMIDI == true) else {
                    if let tail = effectTails.removeValue(forKey: key) { recycle(tail.voice) }; continue
                }
                tail.voice.clip = current.1; applyClipFX(current.1.fx ?? emptyFX, to: &tail.voice)
                applyItemGain(tail.voice)
                effectTails[key] = tail
            }
            discardRetiredVoicesForDeletedTracks()
            applyLevels()
        }
        for id in changedLoopGains where id != MultiLoopTrack.masterID { applyTrackGain(id) }
        if changedLoopGains.contains(MultiLoopTrack.masterID) { applyMasterGain() }
        if pitchParts != song.parts || pitchClipRevision != revision {
            pitchParts = song.parts; pitchClipRevision = revision
            updateClipPitches(song)
            #if os(macOS)
            araPlaybackBlocked = Set(clips.compactMap { track, clip in
                (clipPitches[clip.id] ?? 0) != 0 || overlapEnvelopes[clip.id] != nil ? track : nil
            })
            for track in song.tracks where track.clips.contains(where: { (clipFragments[$0.id]?.count ?? 1) > 1 }) {
                araPlaybackBlocked.insert(track.id)
            }
            #endif
        }
        #if os(iOS)
        try prepareChangedMobileTrackGraph()
        #endif
        #if os(macOS)
        if running, !transportWasRunning { try recoverGraphAfterRecording() }
        #endif
        if running {
            cancelVoicePreparation()
            if !transportWasRunning {
                clearTransportFade()
                // Prepared players keep their graph/clock ready, but unused
                // slots must not render an entire silent item-effects chain.
                for pooled in idleVoices.values {
                    for voice in pooled where !clockedIdlePlayers.contains(ObjectIdentifier(voice.player)) {
                        JarasVoiceGain.setRenderEnabled(voice.gain, enabled: false)
                    }
                }
            }
        }
        let startingFromStop = realtime && running && !transportWasRunning
        transportWasRunning = running
        preparedTiming.setMediaTransportIdle(!running && directory != nil)
        setGraphRenderEnabled(running || instrumentRenderPending, keepStandbyForStart: startingFromStop)
        #if os(macOS)
        // Keep the short silent reserve until the transport has placed every
        // voice on the common host clock, then restore normal playback headroom.
        defer {
            if startingFromStop { bufferedOutput?.setStandby(false) }
        }
        let selectedRegionChanged = transport.regionId != nil && previousPlayback?.snapshot.transport.regionId != transport.regionId
        if lightIdleCursorKey == nil || selectedRegionChanged { reserveUpcomingMedia(snapshot, song: song, revision: revision) }
        #endif
        updateTimecode(song: song, transport: transport)
        if (transport.subPlayPromotion ?? 0) != subPlayPromotion {
            subPlayPromotion = transport.subPlayPromotion ?? 0
            // Keep the secondary players and their scheduled PCM alive. Changing
            // ownership must never stop, reschedule or fade the incoming song.
            for key in Array(voices.keys) where key.head == 0 {
                if let voice = voices.removeValue(forKey: key) {
                    voice.stopSource()
                    JarasVoiceGain.setRenderEnabled(voice.gain, enabled: false)
                    // Silence latency buffered by time stretching on the retired
                    // head; the promoted voice and its processing stay untouched.
                    JarasVoiceGain.setDecibels(voice.gain, decibels: Double(-96))
                    // Recycle after Stop, not during the live handoff.
                    retiredVoices.append(voice)
                }
            }
            for key in Array(voices.keys) where key.head == 1 {
                setVoice(voices.removeValue(forKey: key), for: VoiceKey(clip: key.clip, head: 0))
            }
            clearEffectTails(head: 0)
            for key in Array(effectTails.keys) where key.head == 1 {
                effectTails[VoiceKey(clip: key.clip, head: 0)] = effectTails.removeValue(forKey: key)
            }
            for key in Array(midiTakeVoices.keys) where key.head == 1 {
                let promoted = midiTakeVoices.removeValue(forKey: key)
                let main = VoiceKey(clip: key.clip, head: 0)
                if let old = midiTakeVoices.removeValue(forKey: main) {
                    // No graph mutation on a live handoff. Retire the old
                    // head and reuse its already connected chain later.
                    #if os(macOS)
                    old.effects.setMIDISequenceClock(head: 0, position: 0, clock: 0, running: false, loopStart: 0, loopEnd: 0)
                    old.effects.silenceExternal()
                    old.effects.externalTransport(position: 0, tempo: song.bpm, beats: Int32(song.meterBeats), unit: Int32(song.meterUnit), playing: false)
                    #endif
                    old.effects.resetTails(); old.running = false
                    JarasVoiceGain.setRenderEnabled(old.gain, enabled: false)
                    retiredMIDITakeVoices.append(old)
                }
                midiTakeVoices[main] = promoted
            }
            if clickGenerators.count == 2 {
                clickGenerators.swapAt(0, 1)
                // The immutable program/cache belongs to the generator, not
                // its previous head index. Keep the promoted click continuous.
                let previousSections = clickSections[0]
                clickSections[0] = clickSections[1]; clickSections[1] = previousSections
                let previousContext = clickPlaybackContexts[0]
                clickPlaybackContexts[0] = clickPlaybackContexts[1]; clickPlaybackContexts[1] = previousContext
            }
            // SubPlay is already audible: its display clock follows the same
            // promotion immediately, including any still-pending first onset.
            headPresentationClocks[0] = headPresentationClocks.removeValue(forKey: 1)
            headAudioClock[0] = headAudioClock[1]; headAudioClock[1] = nil
            lastPosition[0] = lastPosition[1]
            lastPosition[1] = nil
        }
        if tempoChanged || markerTempoChanged {
            // An edit publishes a remapped transport sample, not a fresh clock
            // tick. Preserve that sample's age, including time spent computing
            // the edit, so the following tick cannot look like a forward seek.
            let head = transport.playing ? 0 : 1
            let position = head == 0 ? transport.position : transport.subPlay.position
            if let previous = lastPosition[head] {
                lastUpdate = now - max(0, elapsed - max(0, position - previous))
            }
        }
        let nowHost = mach_absolute_time()
        for (voice, end) in boundaryTails where nowHost >= end { retireSilently(voice) }
        boundaryTails.removeAll { nowHost >= $0.1 }
        // A buffered render can be in flight as the previous item ends.
        // Leave its graph gated and reclaim it only on demand or after Stop,
        // rather than resetting Audio Units next to an unrelated audible stem.
        #if os(macOS)
        let canRecycleDuringPlayback = bufferedOutput == nil
        #else
        let canRecycleDuringPlayback = true
        #endif
        if realtime, running, canRecycleDuringPlayback, let index = retiredVoices.firstIndex(where: { voice in
            trackBuses[voice.track].map { voice.processingFormat.isEqual($0.format) } ?? false
        }) { recycle(retiredVoices.remove(at: index)) }
        var promotedJump = false
        if let jump = preparedJump, let previous = lastPosition[0] {
            let expected = jump.destination + max(0, previous + elapsed - jump.boundary)
            if transport.playing && abs(transport.position - expected) < 0.08 &&
               (transport.sectionJumpSerial ?? 0) != sectionJumpSerial {
                for key in Array(voices.keys) where key.head == 0 {
                    if let voice = voices.removeValue(forKey: key) { boundaryTails.append((voice, jump.host + AVAudioTime.hostTime(forSeconds: 0.08))) }
                }
                clearEffectTails(head: 0)
                for key in Array(voices.keys) where key.head == 2 { setVoice(voices.removeValue(forKey: key), for: VoiceKey(clip: key.clip, head: 0)) }
                if let incoming = headAudioClock[2] {
                    if var clock = headPresentationClocks[0] {
                        clock.transition(position: incoming.position, hostTime: AVAudioTime.seconds(forHostTime: incoming.host),
                                         sampledAt: presentationHostTime(sampledAt: sampledAt))
                        headPresentationClocks[0] = clock
                    } else { headPresentationClocks[0] = headPresentationClocks[2] }
                } else { headPresentationClocks[0] = nil }
                headPresentationClocks[2] = nil
                headAudioClock[0] = headAudioClock[2]; headAudioClock[2] = nil
                lastPosition[0] = transport.position - elapsed; lastPosition[2] = nil
                preparedJump = nil; promotedJump = true
            }
        }
        if (transport.sectionJumpSerial ?? 0) != sectionJumpSerial {
            sectionJumpSerial = transport.sectionJumpSerial ?? 0
            if !promotedJump {
                cancelPreparedJump()
                setHeadAudioClock(nil, head: 0); lastPosition[0] = nil
                clearEffectTails(head: 0)
                for key in Array(voices.keys) where key.head == 0 { remove(key) }
            }
        }
        let nextJump = upcomingJump(transport, song: song, setlist: snapshot.project.regionSetlist)
        if transport.beatSeek == nil, beatDestination.key != nil { beatDestination.cancel() }
        if let jump = preparedJump, !transport.playing || jump.revision != revision || nextJump == nil ||
            nextJump!.0 != jump.boundary || nextJump!.1 != jump.destination || nextJump!.2 != jump.section || nextJump!.3 != jump.region {
            cancelPreparedJump()
        }
        if realtime, preparedJump == nil, let next = nextJump, next.0 - transport.position <= 2.0,
           let host = audioHostTime(position: next.0, head: 0), host > nowHost + AVAudioTime.hostTime(forSeconds: 0.015),
           // A promoted head can still be queued ahead of the speakers. Wait
           // for the previous head's short tail before preparing another one,
           // so it can reuse that graph instead of allocating a third set of
           // hundreds of processors at every loop. Very short transitions
           // retain the immediate preparation path when there is no time left.
           boundaryTails.isEmpty || host <= (boundaryTails.map(\.1).max() ?? nowHost) + AVAudioTime.hostTime(forSeconds: 0.15) {
            appliedJumpBoundaries.removeAll(keepingCapacity: true)
            preparedJump = PreparedJump(boundary: next.0, destination: next.1, host: host, section: next.2, region: next.3, revision: revision)
            setHeadAudioClock((next.1, host), head: 2)
        }
        var heads = [(0, transport.playing, transport.position), (1, transport.subPlay.playing, transport.subPlay.position)]
        if let jump = preparedJump { heads.append((2, true, jump.destination)) }
        let destinationReady = seekDestination.progressivePosition == nil
            ? seekDestination.task == nil : seekDestination.onsetClips.isEmpty
        let committingSeek = transport.playing && destinationReady && !seekDestination.progressiveCommitted
            && seekDestination.key == idlePreparationKey(song: song.id, position: transport.position, revision: revision)
        #if os(macOS)
        let restoreOutputReserve = committingSeek && seekDestination.usesShortOutputReserve
        defer {
            if restoreOutputReserve {
                seekDestination.usesShortOutputReserve = false
                bufferedOutput?.setPreparingSeek(false)
            }
        }
        #endif
        if committingSeek, seekDestination.progressivePosition != nil {
            seekDestination.progressiveCommitted = true
            #if os(macOS)
            if ProcessInfo.processInfo.environment["CATLIVE_PROFILE_LAYOUT"] == "1" {
                NSLog("CATLIVE_PROGRESSIVE_START position=%.6f stems=%d", transport.position, seekDestination.progressiveClips.count)
            }
            #endif
        }
        for (head, playing, position) in heads {
            if !playing {
                clearEffectTails(head: head)
                for key in Array(voices.keys) where key.head == head { remove(key) }
                lastPosition[head] = nil; setHeadAudioClock(nil, head: head)
                continue
            }
            if head == 2, let beat = transport.beatSeek, let jump = preparedJump,
               beat.destination == jump.destination, beat.boundary == jump.boundary {
                // A ruler click has already committed the next beat in the core.
                // Prime in the background while the outgoing audio continues;
                // keep the original deadline for last-instant clicks.
                let lead = jump.host > nowHost ? AVAudioTime.seconds(forHostTime: jump.host - nowHost) : 0
                // The previous UI tick can be late even when this beat is
                // still far enough away to prepare asynchronously.
                if lead > 0.10 {
                    if prepareDestination(beatDestination, snapshot, revision: revision, position: beat.destination) != nil { continue }
                } else if beatDestination.task != nil { beatDestination.cancel() }
            }
            // A tempo edit remaps project time explicitly. Time spent applying
            // that edit is not a user seek: restarting here interrupts every
            // stem and synchronously rebuilds the live audio graph.
            if head != 2, !tempoChanged, !markerTempoChanged,
               let previous = lastPosition[head], (head == 0 && committingSeek) || abs(position - previous - elapsed) > 0.15 {
                setHeadAudioClock(nil, head: head)
                clearEffectTails(head: head)
                for key in Array(voices.keys) where key.head == head { remove(key) }
                #if os(macOS)
                if head == 0 && committingSeek && !transport.subPlay.playing {
                    bufferedOutput?.discardPreparedOutput()
                }
                #endif
            }
            lastPosition[head] = position
            // A loop is continuous playback; queues and section jumps establish
            // a new entry. Match the core before promoting the prepared head.
            let preparingLoop = head == 2 && preparedJump?.section == nil && preparedJump?.region == nil
            let scope = preparingLoop ? song.playbackScope(transport) : song.playbackScope(transport, head: head,
                destination: head == 2 ? preparedJump?.destination : nil)
            // Cancel already scheduled sources as well as rejecting new ones.
            // Fragment onsets can differ from the original item's attachment.
            for key in Array(voices.keys) where key.head == head {
                if let voice = voices[key], !scope.allows(fragmentPlaybackStarts[voice.clip.id]) || !song.allowsExclusiveSubplay(transport,head:head,track:voice.track,owner:voice.clip.regionOwnerID,selectedTracks:exclusiveSubplayTracks) { remove(key) }
            }
            for key in Array(effectTails.keys) where key.head == head {
                if let tail = effectTails[key], !scope.allows(fragmentPlaybackStarts[tail.voice.clip.id]) || !song.allowsExclusiveSubplay(transport,head:head,track:tail.voice.track,owner:tail.voice.clip.regionOwnerID,selectedTracks:exclusiveSubplayTracks) {
                    effectTails[key] = nil; recycle(tail.voice)
                }
            }
            let audiblePosition: Double
            if realtime, let anchor = headAudioClock[head] {
                let now = mach_absolute_time()
                let offset = now >= anchor.host ? AVAudioTime.seconds(forHostTime: now - anchor.host) : -AVAudioTime.seconds(forHostTime: anchor.host - now)
                audiblePosition = anchor.position + offset
            } else { audiblePosition = position }
            advanceContiguousVoices(head: head, position: audiblePosition)
            for key in Array(voices.keys) where key.head == head {
                if let voice = voices[key], voice.clip.startTime + voice.clip.duration <= audiblePosition { remove(key, keepingTailAt: audiblePosition) }
            }
            for key in Array(effectTails.keys) where key.head == head {
                if let tail = effectTails[key], audiblePosition >= tail.until {
                    effectTails[key] = nil
                    if realtime { retireSilently(tail.voice, suspendingSource: false) }
                    else { recycle(tail.voice) }
                }
            }
            for key in Array(voices.keys) where key.head == head {
                if var voice = voices[key] {
                    let cents = clipPitches[voice.clip.id] ?? 0
                    if voice.prepared == nil && voice.usesStretch != (allowsTempoChanges || abs(voice.clip.audioRate - 1) >= 0.000001 || abs(cents) >= 0.000001) { remove(key); continue }
                    if voice.pitch != cents {
                        configureStretch(voice, rate: voice.clip.audioRate, pitch: cents)
                        voice.pitch = cents; setVoice(voice, for: key)
                    }
                }
            }
            let prepareEnd: Double? = head == 0 && snapshot.project.regionSetlist?.preparesWithoutPlayback == true && transport.queuedRegionId != nil
                ? song.parts.first(where: { $0.id == transport.regionId }).map { part in
                    part.parentRegionID.flatMap { id in song.parts.first(where: { $0.id == id }) }?.endTime ?? part.endTime
                } : nil
            // Preparation/preroll can leave the UI ahead of rendered audio.
            // A not-yet-audible fragment still needs its full onset and its
            // original deadline even when the UI has crossed its start.
            // A future head's host clock extrapolates BEFORE its destination
            // during preroll. Do not schedule that earlier source material:
            // it would sound before the jump and overlap the outgoing head.
            // After the deadline the audible clock advances normally.
            let schedulingPosition = max(audiblePosition, headAudioClock[head]?.position ?? position)
            var progressiveOnsets: [VoiceKey: Double] = [:]
            var scheduled: [(VoiceKey, Voice, AVAudioFramePosition, AVAudioFrameCount, Double)] = []
            var batchCommitted = false
            defer {
                if !batchCommitted {
                    // Any device/decoder error before enqueue must release the
                    // reservations. Otherwise the next update sees a voice as
                    // active even though it never received a start command.
                    for (key, _, _, _, _) in scheduled {
                        if let voice = voices[key] { setVoice(nil, for: key); recycle(voice) }
                    }
                }
            }
            let lookahead = 2 + max(0, position - schedulingPosition)
            let candidates = playbackClipIndex.candidates(at: schedulingPosition, lookahead: lookahead)
            let pending = head == 2 ? candidates.filter {
                let clip = clips[$0].1
                return voices[VoiceKey(clip: clip.id, head: head)] == nil && clip.audioFile != nil && scope.allows(fragmentPlaybackStarts[clip.id]) && song.allowsExclusiveSubplay(transport,head:head,track:clips[$0].0,owner:clip.regionOwnerID,selectedTracks:exclusiveSubplayTracks)
            }.count : 0
            let secondsToJump = preparedJump.map { jump in
                let now = mach_absolute_time()
                return jump.host > now ? AVAudioTime.seconds(forHostTime: jump.host - now) : 0
            } ?? 0
            let preparationBudget = head == 2 ? Self.jumpPreparationBatchSize(pending: pending, seconds: secondsToJump, interval: elapsed) : Int.max
            for index in candidates {
                let (track, clip) = clips[index]
                guard scope.allows(fragmentPlaybackStarts[clip.id]), song.allowsExclusiveSubplay(transport,head:head,track:track,owner:clip.regionOwnerID,selectedTracks:exclusiveSubplayTracks) else { continue }
                if let prepareEnd, clip.startTime >= prepareEnd { continue }
                let key = VoiceKey(clip: clip.id, head: head)
                if var voice = voices[key], clip.loopLength != nil {
                    if voice.prepared != nil { continue }
                    let deadline = min(clip.startTime + clip.duration, schedulingPosition + 5)
                    if !voice.continuousSource && voice.scheduledUntil < deadline - 1 {
                        voice.scheduledUntil = try scheduleLoop(file: voice.file, player: voice.player, clip: clip, from: voice.scheduledUntil, until: deadline, onset: false)
                        setVoice(voice, for: key)
                    }
                    continue
                }
                guard voices[key] == nil, !hasContinuousPredecessor(clip.id, head: head), let audio = clip.audioFile else { continue }
                if !mediaPathIsAvailable(audio.path) || failedPlaybackFiles.contains(audio.path) { continue }
                let progressiveClip = head == 0 && seekDestination.progressiveCommitted
                    ? seekDestination.progressiveClips[clip.id] : nil
                if case .pending? = progressiveClip { continue }
                let sourcePosition: Double
                if case .ready(let position)? = progressiveClip { sourcePosition = position }
                else { sourcePosition = schedulingPosition }
                if scheduled.count >= preparationBudget { break }
                // While the tempo is being dragged, distant onsets have no
                // stable deadline. Reserve only the imminent audio horizon;
                // ordinary lookahead resumes as soon as editing settles.
                if realtime, now - lastTempoEditTime < 0.12, clip.startTime - schedulingPosition > 0.65 { continue }
                if clip.isProjectionMedia && silentVideoFiles.contains(audio.path) { continue }
                let file: AVAudioFile
                do { file = try audioFile(audio) }
                catch {
                    if clip.isProjectionMedia, AudioFileRead.isVideoWithoutAudio(error) { silentVideoFiles.insert(audio.path) }
                    else { try handlePlaybackMediaFailure(error, audio: audio) }
                    continue
                }
                let offset = clip.sourceOffset + max(0, sourcePosition - clip.startTime) * clip.audioRate
                let first = AVAudioFramePosition(offset * file.processingFormat.sampleRate)
                let sourceEnd = contiguousSourceEnd[clip.id] ?? (clip.sourceOffset + clip.duration * clip.audioRate)
                let count = min(file.length - first, AVAudioFramePosition(sourceEnd * file.processingFormat.sampleRate) - first)
                guard clip.loopLength != nil || (first >= 0 && count > 0 && count <= Int64(UInt32.max)) else { continue }
                var voice: Voice
                do { voice = try takeVoice(track: track, clip: clip, file: file, position: sourcePosition) }
                catch { try handlePlaybackMediaFailure(error, audio: audio); continue }
                if case .ready? = progressiveClip {
                    seekDestination.progressiveClips[clip.id] = nil
                    if let source = voice.prepared { seekDestination.warmSources.remove(ObjectIdentifier(source)) }
                    progressiveOnsets[key] = sourcePosition
                }
                voice.continuousSource = contiguousSourceEnd[clip.id] != nil
                let player = voice.player
                // Recycled processors are reset before warming. Do not reset a
                // running prepared stretcher here: that breaks its input clock.
                voice.pitch = clipPitches[clip.id] ?? 0
                configureStretch(voice, rate: clip.audioRate, pitch: voice.pitch)
                #if !os(macOS)
                if realtime && !player.isPlaying {
                    do { try warmPlayer(voice) }
                    catch { recycle(voice); throw error }
                }
                #endif
                // Set only this new item's levels before its scheduled start.
                // Reapplying every track/FX after scheduling could consume the
                // start deadline and mute the first samples of later voices.
                voice.pan = Float(clip.pan ?? 0)
                applyItemGain(voice)
                // Register the reserved bus before preparing another overlapping item.
                setVoice(voice, for: key)
                scheduled.append((key, voice, first, AVAudioFrameCount(max(0, min(Int64(UInt32.max), count))), max(0, clip.startTime - schedulingPosition)))
            }
            #if os(macOS)
            if realtime { try warmPlayers(scheduled.map { $0.1 }.filter { !$0.player.isPlaying }) }
            #endif
            if !engine.isRunning { try startEngineIfNeeded() }
            startMeterClock()
            // This query can synchronously ask CoreAudio for device latency.
            // Reuse it within this scheduling batch, never across graph changes.
            #if os(macOS)
            var graphLatencies = realtime ? AudioGraphLatencySnapshot(engine: engine) : nil
            #endif
            func presentationLatency(_ node: AVAudioNode) -> Double {
                #if os(macOS)
                if let graphLatencies { return graphLatencies.presentationLatency(for: node) }
                #endif
                return node.outputPresentationLatency
            }
            var playerLatencies: [ObjectIdentifier: Double] = [:]
            func playerLatency(_ player: SourcePlayer) -> Double {
                let key = ObjectIdentifier(player)
                if let latency = playerLatencies[key] { return latency }
                let latency = presentationLatency(preparedSourcesByPlayer[key]?.node ?? player.requiredNode)
                playerLatencies[key] = latency
                return latency
            }
            // A suspended TimePitch/Varispeed path can resume with a current
            // sample counter but a host timestamp from its previous rate epoch.
            // stop()/AU reset does not necessarily clear that converter epoch.
            // Never extrapolate this pair into an audible onset: renew only the
            // affected idle path before choosing the shared playback deadline.
            if realtime, !usesManualHardwareOutput, let outputTime = engine.outputNode.lastRenderTime, outputTime.isHostTimeValid {
                for index in scheduled.indices {
                    let (key, old, first, count, delay) = scheduled[index]
                    let sourceTime = old.player.lastRenderTime
                    // A fresh timestamp cannot require renewal at any latency.
                    guard Self.requiresSourceClockRenewal(source: sourceTime, reference: outputTime, latency: 0),
                          Self.requiresSourceClockRenewal(source: sourceTime, reference: outputTime,
                                                         latency: playerLatency(old.player)) else { continue }
                    setVoice(nil, for: key)
                    detach(old)
                    var fresh = try makeVoice(track: old.track, clip: old.clip, file: old.file)
                    fresh.continuousSource = old.continuousSource
                    fresh.player.volume = old.player.volume
                    fresh.player.pan = old.player.pan
                    applyItemGain(fresh)
                    setVoice(fresh, for: key)
                    scheduled[index] = (key, fresh, first, count, delay)
                    try warmPlayer(fresh)
                    playerLatencies.removeAll(keepingCapacity: true)
                    #if os(macOS)
                    graphLatencies = AudioGraphLatencySnapshot(engine: engine)
                    #endif
                }
            }
            let referenceLatency = realtime && !scheduled.isEmpty ? (metronome.map { presentationLatency($0.node) } ?? presentationLatency(masterBus)) : 0
            func processingDelay(_ voice: Voice) -> Double {
                guard realtime else { return 0 }
                return max(0, playerLatency(voice.player) - referenceLatency)
            }
            // Finish file reads and latency queries before choosing a common deadline.
            let preparedDelays = scheduled.map { processingDelay($0.1) }
            // Keep an accurate fade clock even when a fade is added during Play.
            let preparedFadeDelays = scheduled.map { entry -> Double in
                guard realtime else { return 0 }
                return max(0, (entry.1.effects.map { presentationLatency($0.equalizer) } ?? referenceLatency) - referenceLatency)
            }
            let continuingHead = headAudioClock[head] != nil
            var commands = try scheduled.map { entry -> (end: Double, command: @Sendable (AVAudioTime?) -> Void)? in
                let voice = entry.1, clip = voice.clip
                do {
                    if let source = voice.prepared {
                        let originalOnset = progressiveOnsets[entry.0]
                        try prepareSource(voice, position: originalOnset ?? schedulingPosition)
                        return (clip.startTime + clip.duration, { time in
                            let host = time?.hostTime ?? mach_absolute_time()
                            if originalOnset != nil { source.startProgressively(atHostTime: host) }
                            else { source.start(atHostTime: host, ramp: false) }
                        })
                    }
                    if let length = clip.loopLength {
                        let sampleRate = voice.file.processingFormat.sampleRate
                        let loopFirst = AVAudioFramePosition((clip.loopStart ?? 0) * sampleRate)
                        let loopEnd = min(voice.file.length, loopFirst + AVAudioFramePosition(length * sampleRate))
                        // REAPER enables looping by default even on ordinary stems.
                        // A contiguous source span needs one decoder queue, exactly
                        // like a non-looped file, not periodic five-second appends.
                        if entry.2 < loopFirst || entry.2 + Int64(entry.3) > loopEnd ||
                            (clip.sourceOffset + clip.duration * clip.audioRate) * sampleRate > Double(loopEnd) + 0.5 {
                            let start = max(clip.startTime, schedulingPosition)
                            return try prepareLoop(file: voice.file, player: voice.player, clip: clip, from: start, until: start + 5, onset: true, transportStart: startingFromStop && head < 2 && entry.4 < 0.000001)
                        }
                    }
                    return (clip.startTime + clip.duration, try startCommand(file: voice.file, player: voice.player, first: entry.2, count: entry.3, transportStart: startingFromStop && head < 2 && entry.4 < 0.000001))
                } catch {
                    setVoice(nil, for: entry.0)
                    recycle(voice)
                    guard let audio = clip.audioFile else { throw error }
                    try handlePlaybackMediaFailure(error, audio: audio)
                    return nil
                }
            }
            if realtime && headAudioClock[head] == nil {
                let preroll = preparedDelays.max() ?? 0
                // Rendering can already be ahead of wall time by an I/O buffer.
                let renderHost = manualHardwareRenderTime?.hostTime ?? engine.outputNode.lastRenderTime?.hostTime ?? 0
                let base = max(mach_absolute_time(), renderHost)
                #if os(macOS)
                // Prepared sources have already decoded/primed their onset;
                // their deadline can follow the selected hardware buffer.
                // Legacy player/stretch queues retain their measured budget.
                let preparedBatch = !scheduled.isEmpty && scheduled.allSatisfy { $0.1.prepared != nil }
                let enqueueMargin = max(!preparedBatch && scheduled.count > 1 ? 0.05 : 0.003,
                    Double(AudioDeviceSettings.shared.bufferFrames) / max(1, AudioDeviceSettings.shared.sampleRate))
                #else
                let enqueueMargin = 0.05
                #endif
                let normalDeadline = base + AVAudioTime.hostTime(forSeconds: enqueueMargin + preroll)
                let deadline = head == 0 ? recordingLaunchHost ?? normalDeadline : normalDeadline
                if head == 0 { recordingLaunchHost = nil }
                setHeadAudioClock((position, deadline), head: head)
            }
            var scheduledPositions = scheduled.map { progressiveOnsets[$0.0] ?? (schedulingPosition + $0.4) }
            if realtime, continuingHead, let anchor = headAudioClock[head] {
                // Creating/priming a copied item can consume its original
                // deadline while the other sources keep playing. Rebase only
                // these new prepared voices onto a future shared clock point;
                // starting their old PCM immediately would leave them behind.
                let bufferSeconds = Double(AudioDeviceSettings.shared.bufferFrames) / max(1, AudioDeviceSettings.shared.sampleRate)
                var preparationBudget = max(0.008, bufferSeconds)
                for _ in 0..<3 {
                    let host = max(mach_absolute_time(), manualHardwareRenderTime?.hostTime ?? engine.outputNode.lastRenderTime?.hostTime ?? 0)
                    let earliest = host + AVAudioTime.hostTime(forSeconds: bufferSeconds)
                    let late = scheduled.indices.filter { index in
                        commands[index] != nil && scheduled[index].1.prepared != nil && progressiveOnsets[scheduled[index].0] == nil &&
                            (audioHostTime(position: scheduledPositions[index] - preparedDelays[index], head: head) ?? 0) < earliest
                    }
                    if late.isEmpty { break }
                    let targetHost = host + AVAudioTime.hostTime(forSeconds: bufferSeconds + preparationBudget + (preparedDelays.max() ?? 0))
                    let target = anchor.position + (targetHost >= anchor.host
                        ? AVAudioTime.seconds(forHostTime: targetHost - anchor.host)
                        : -AVAudioTime.seconds(forHostTime: anchor.host - targetHost))
                    let began = ProcessInfo.processInfo.systemUptime
                    for index in late {
                        let (key, voice, _, _, _) = scheduled[index]
                        let clip = voice.clip, start = max(clip.startTime, target)
                        guard start < clip.startTime + clip.duration else {
                            commands[index] = nil; setVoice(nil, for: key); recycle(voice); continue
                        }
                        do {
                            try prepareSource(voice, position: start)
                            let rate = voice.file.processingFormat.sampleRate
                            let first = AVAudioFramePosition((clip.sourceOffset + (start - clip.startTime) * clip.audioRate) * rate)
                            let end = AVAudioFramePosition((contiguousSourceEnd[clip.id] ?? (clip.sourceOffset + clip.duration * clip.audioRate)) * rate)
                            let count = AVAudioFrameCount(max(0, min(Int64(UInt32.max), min(voice.file.length, end) - first)))
                            scheduled[index] = (key, voice, first, count, start - schedulingPosition)
                            scheduledPositions[index] = start
                        } catch {
                            commands[index] = nil; setVoice(nil, for: key); recycle(voice)
                            if let media = clip.audioFile { try handlePlaybackMediaFailure(error, audio: media) }
                        }
                    }
                    preparationBudget = max(preparationBudget, 2 * (ProcessInfo.processInfo.systemUptime - began))
                }
                // A slow storage read must not commit stale audio. Retry only
                // the affected new source on the following transport update.
                let earliest = max(mach_absolute_time(), manualHardwareRenderTime?.hostTime ?? engine.outputNode.lastRenderTime?.hostTime ?? 0)
                for index in scheduled.indices where commands[index] != nil && scheduled[index].1.prepared != nil && progressiveOnsets[scheduled[index].0] == nil {
                    if (audioHostTime(position: scheduledPositions[index] - preparedDelays[index], head: head) ?? 0) < earliest {
                        commands[index] = nil
                        setVoice(nil, for: scheduled[index].0); recycle(scheduled[index].1)
                    }
                }
            }
            if head == 0 { updateMetronome(song: song, transport: transport) }
            if head < 2 { updateClickPosition(transport, only: head) }
            var startCommands: [@Sendable () -> Void] = []
            for (index, entry) in scheduled.enumerated() {
                guard let preparedCommand = commands[index] else { continue }
                let (key, prepared, first, count, delay) = entry
                var voice = prepared
                let clip = voice.clip
                let onsetPosition = scheduledPositions[index]
                var playbackTime = realtime ? AVAudioTime(hostTime: audioHostTime(position: onsetPosition - preparedDelays[index], head: head)!) : nil
                if !realtime && delay > 0 {
                    playbackTime = AVAudioTime(sampleTime: AVAudioFramePosition((delay * voice.file.processingFormat.sampleRate * clip.audioRate).rounded()), atRate: voice.file.processingFormat.sampleRate)
                }
                let needsPlayerClock = voice.prepared == nil
                if realtime, needsPlayerClock, let hostTime = playbackTime {
                    let key = ObjectIdentifier(voice.player)
                    capturePlayerClock(voice)
                    if let anchor = voiceClockAnchors[key], let sample = nodeSampleTime(host: hostTime.hostTime, anchor: anchor.node) {
                        playbackTime = AVAudioTime(sampleTime: anchor.player.sampleTime + sample - anchor.node.sampleTime, atRate: anchor.player.sampleRate)
                    }
                    if usesManualHardwareOutput, playbackTime?.isHostTimeValid == true {
                        // A just-created player may not have rendered its warm
                        // buffer yet. Its player timeline starts at zero now.
                        let now = mach_absolute_time()
                        let elapsed = hostTime.hostTime >= now ? AVAudioTime.seconds(forHostTime: hostTime.hostTime - now) : -AVAudioTime.seconds(forHostTime: now - hostTime.hostTime)
                        playbackTime = AVAudioTime(sampleTime: AVAudioFramePosition(max(0, elapsed * voice.file.processingFormat.sampleRate).rounded()), atRate: voice.file.processingFormat.sampleRate)
                    }
                }
                voice.scheduledOnset = playbackTime ?? AVAudioTime(sampleTime: 0, atRate: voice.file.processingFormat.sampleRate)
                voice.scheduledProcessingDelay = preparedDelays[index]
                if voice.prepared != nil {
                    let gainLatency = max(0, presentationLatency(voice.gain) - referenceLatency)
                    JarasVoiceGain.setStartHostTime(voice.gain,
                        hostTime: audioHostTime(position: onsetPosition - gainLatency, head: head) ?? 0)
                }
                voice.scheduledSourceStart = first
                let fadeLatency = preparedFadeDelays[index]
                let fadeHost = realtime ? (audioHostTime(position: onsetPosition - fadeLatency, head: head) ?? 0) : 0
                let fadeSample = realtime ? 0 : (Double(engine.manualRenderingSampleTime) / engine.manualRenderingFormat.sampleRate + delay) * voice.file.processingFormat.sampleRate
                voice.effects?.setOverlapEnvelope(overlapEnvelopes[clip.id])
                voice.effects?.configureItemFade(clip, position: onsetPosition, hostTime: fadeHost, sampleTime: fadeSample)
                let command = preparedCommand.command
                let time = playbackTime
                startCommands.append { command(time) }
                voice.scheduledUntil = preparedCommand.end
                if voice.continuousSource || clip.loopLength == nil { voice.scheduledSourceEnd = first + AVAudioFramePosition(count) }
                setVoice(voice, for: key)
            }
            // Independent players enqueue together instead of spending an I/O
            // synchronization interval per track before the last one is ready.
            if realtime && startCommands.count > 1 {
                let commands = startCommands
                DispatchQueue.concurrentPerform(iterations: commands.count) { commands[$0]() }
            } else { for command in startCommands { command() } }
            if !realtime { for (_, voice, _, _, _) in scheduled { voice.player.play() } }
            batchCommitted = true
            if syncDiagnosticsEnabled && !scheduled.isEmpty {
                let keys = scheduled.map { $0.0 }, generation = headAudioClock[head]?.host
                recordSyncDiagnostics(keys, phase: "scheduled")
                Task { @MainActor [weak self] in
                    for delay: UInt64 in [300_000_000, 1_700_000_000, 3_000_000_000] {
                        try? await Task.sleep(nanoseconds: delay)
                        guard let self, self.headAudioClock[head]?.host == generation else { return }
                        self.recordSyncDiagnostics(keys, phase: "rendering")
                    }
                }
            }
        }
        if let jump = preparedJump {
            // The generator deduplicates this deadline. Retry until its previous
            // edge has rendered, so a short loop cannot overwrite the first beat
            // while the UI is already preparing the following jump.
            for generator in [metronome, clickGenerators.first].compactMap({ $0 }) {
                let sample = nodeSampleTime(host: jump.host, anchor: generator.node.lastRenderTime ?? manualHardwareRenderTime ?? engine.outputNode.lastRenderTime)
                generator.scheduleJump(jump.destination, hostTime: jump.host, sampleTime: sample.map(Double.init) ?? .nan,
                    loopStart: jump.section == nil && jump.region == nil ? transport.loop.start ?? 0 : 0,
                    loopEnd: jump.section == nil && jump.region == nil ? transport.loop.end ?? 0 : 0)
            }
            // Both heads use the same host clock. Rendering fades the outgoing
            // source at the boundary; no UI timer stops or restarts the audio.
            var reference: Double?
            let pendingBoundaries = voices.filter { key, voice in
                key.head == 0 && voice.effects.map { appliedJumpBoundaries[ObjectIdentifier($0.equalizer)] != jump.host } == true
            }.count
            let boundaryNow = mach_absolute_time()
            let seconds = jump.host > boundaryNow ? AVAudioTime.seconds(forHostTime: jump.host - boundaryNow) : 0
            var boundaryBudget = Self.jumpPreparationBatchSize(pending: pendingBoundaries, seconds: seconds, interval: elapsed)
            for (key, voice) in voices where key.head == 0 {
                guard let effects = voice.effects else { continue }
                let id = ObjectIdentifier(effects.equalizer)
                guard appliedJumpBoundaries[id] != jump.host else { continue }
                guard boundaryBudget > 0 else { break }
                boundaryBudget -= 1
                // Device latency queries synchronize with the audio I/O unit.
                // A prepared boundary is immutable: apply it once per voice,
                // including newly scheduled voices, instead of every UI tick.
                if reference == nil { reference = masterBus.outputPresentationLatency }
                let delay = max(0, effects.equalizer.outputPresentationLatency - reference!)
                let ticks = AVAudioTime.hostTime(forSeconds: delay)
                effects.setPlaybackBoundary(jump.host > ticks ? jump.host - ticks : jump.host)
                appliedJumpBoundaries[id] = jump.host
            }
        }
        applyAutomation(snapshot, song: song, revision: revision)
        applyItemAutomation(transport)
        updateMetronome(song: song, transport: transport)
        updateClickPosition(transport)
        if midiPlanRevision != revision || midiPlanSong != song.id {
            prepareMIDISequences(song: song); midiPlanRevision = revision; midiPlanSong = song.id
        }
        updateMIDISequenceClocks(transport)
        updateMIDITakes(transport, song: song, preserveHeld: tempoChanged || markerTempoChanged)
        updateExternalTransports(song: song, transport: transport, revision: revision)
        if !transport.playing && !transport.subPlay.playing {
            #if os(macOS)
            if lightIdleCursorKey == currentIdleKey {
                scheduleLightIdleCursor(position: idlePosition, revision: revision, key: currentIdleKey)
            } else {
                prepareIdleVoices(position: idlePosition, revision: revision, afterStop: stoppedOnThisUpdate)
            }
            #else
            prepareIdleVoices(position: transport.editPosition ?? transport.position, revision: revision,
                              afterStop: stoppedOnThisUpdate)
            #endif
            for voice in retiredVoices { recycle(voice) }
            retiredVoices.removeAll()
        } else {
            // Keep prepared sources clocked through the entire scheduling
            // batch. Gating them briefly before takeVoice freezes converter
            // clocks between tracks. Suspend only slots that were not used.
            for pooled in idleVoices.values {
                for voice in pooled {
                    if let source = voice.prepared, !protectsPreparedSource(source) {
                        suspendSource(source)
                    }
                    if clockedIdlePlayers.contains(ObjectIdentifier(voice.player)) {
                        JarasVoiceGain.setRenderEnabled(voice.gain, enabled: false)
                    }
                }
            }
            clockedIdlePlayers.removeAll(keepingCapacity: true)
            #if os(macOS)
            bufferedOutput?.setPlaybackSourceCount(UInt(voices.count))
            #endif
        }
        if let progressiveStart = seekDestination.progressivePosition {
            if seekDestination.progressiveCommitted {
                if seekDestination.task == nil && (seekDestination.progressiveClips.isEmpty || transport.position > progressiveStart + 2.5) {
                    seekDestination.cancel()
                }
            } else if transport.playing != seekDestination.progressiveFromPlayback {
                // A tick of the outgoing head can land anywhere, including past a backward seek.
                // Only a transport change invalidates an uncommitted request here.
                seekDestination.cancel()
            }
        } else if committingSeek { seekDestination.cancel() }
        // Instruments can generate audio while the transport is stopped.
        // Keep polling the existing stereo taps whenever the device is running.
        if !realtime && !transport.playing && !transport.subPlay.playing && !hasPadPlayback {
            if engine.isRunning { pauseEngine() }
            for meter in meters.values { meter.reset() }
            drainNativeMeterPeaks()
            masterMeter.reset(); _ = peaks.takePeak(masterSlot); _ = peaks.takePeak(masterSlot + 1)
            for bank in trackPeaks.values { _ = bank.takePeak(0); _ = bank.takePeak(1) }
            lastMeterUpdate = 0
        } else {
            if realtime { try prepareDevice() }
            // Stop already drains the old peaks and keeps the meter timer alive.
            // Let that clock publish the decay instead of repainting every meter
            // in the same event that updates the transport and edit needle.
            if !stoppedOnThisUpdate || !deviceSessionActive { pollMeters(now: now) }
        }
    }
    func observeTrackPeak(_ id: UUID, left: Double, right: Double, elapsed: Double) {
        let peak = max(left, right)
        if let meter = meters[id] { meter.update(left: left, right: right, elapsed: elapsed) }
        else if peak >= TrackMeterLevel.PeakHold.displayThreshold { meter(for: id).update(left: left, right: right, elapsed: elapsed) }
        if peak >= TrackMeterLevel.PeakHold.muteThreshold, tracks[id]?.mute == false, let onPeakLimit {
            previewMute(id, muted: true)
            onPeakLimit(id)
        }
    }
    // Call only after the engine stops: no in-flight render may republish a
    // peak from the previous graph after Stop has cleared the visible meters.
    private func discardNativeMeterPeaks() {
        for route in masterRoutes {
            _ = JarasChannelRouter.takeInputPeak(route, channel: 0)
            _ = JarasChannelRouter.takeInputPeak(route, channel: 1)
            _ = JarasChannelRouter.takeInputMeanMagnitude(route)
        }
        for bus in trackBuses.values {
            _ = JarasEqualizer.takeOutputPeak(bus.controls, channel: 0)
            _ = JarasEqualizer.takeOutputPeak(bus.controls, channel: 1)
            _ = JarasEqualizer.takeOutputMeanMagnitude(bus.controls)
        }
    }
    private func drainNativeMeterPeaks() {
        if let route = masterRoutes.first {
            peaks.recordPeak(JarasChannelRouter.takeInputPeak(route, channel: 0), slot: masterSlot)
            peaks.recordPeak(JarasChannelRouter.takeInputPeak(route, channel: 1), slot: masterSlot + 1)
        }
        for (id, bank) in trackPeaks {
            guard let bus = trackBuses[id] else { continue }
            bank.recordPeak(JarasEqualizer.takeOutputPeak(bus.controls, channel: 0), slot: 0)
            bank.recordPeak(JarasEqualizer.takeOutputPeak(bus.controls, channel: 1), slot: 1)
        }
    }
    private func decayIdleMeterLevels(now: Double) {
        // Stop/disarm must silence audio immediately, while the display finishes
        // its short release even when no audio callback is running.
        let elapsed = lastMeterUpdate == 0 ? 1.0 / 30 : max(0, now - lastMeterUpdate)
        lastMeterUpdate = now
        for (id, meter) in meters {
            meter.update(peak: 0, elapsed: elapsed)
            meter.updateVU(meanMagnitude: 0, elapsed: elapsed)
            meter.updateGainReduction(trackBuses[id]?.effects.gainReduction(silent: true))
        }
        masterMeter.update(peak: 0, elapsed: elapsed)
        masterMeter.updateVU(meanMagnitude: 0, elapsed: elapsed)
        masterMeter.updateGainReduction(masterEffects.gainReduction(silent: true))
        for bank in trackPeaks.values { _ = bank.takePeak(0); _ = bank.takePeak(1) }
        _ = peaks.takePeak(masterSlot); _ = peaks.takePeak(masterSlot + 1)
        // Return to the low-frequency idle clock once every bar reaches zero.
        if deviceSessionActive { startMeterClock() }
    }
    private func pollMeters(now: Double = ProcessInfo.processInfo.systemUptime) {
        finishReleasedPads()
        finishReleasedSynthPreviews(now: now)
        #if os(iOS)
        guard !AudioDeviceSettings.shared.localSessionReconfiguring else { return }
        #endif
        guard engine.isRunning, transportWasRunning || instrumentRenderPending || !synthPreviews.isEmpty || !inputMonitors.isEmpty || hasPadPlayback else {
            decayIdleMeterLevels(now: now)
            return
        }
        if now - lastMeterUpdate >= 1.0 / 30.0 - 0.002 {
            let elapsed = lastMeterUpdate == 0 ? 1.0 / 30.0 : now - lastMeterUpdate
            lastMeterUpdate = now
            drainNativeMeterPeaks()
            masterMeter.update(left: Double(peaks.takePeak(masterSlot)), right: Double(peaks.takePeak(masterSlot + 1)), elapsed: elapsed)
            let masterMean = masterRoutes.first.map { JarasChannelRouter.takeInputMeanMagnitude($0) } ?? 0
            masterMeter.updateVU(meanMagnitude: Double(masterMean), elapsed: elapsed)
            masterMeter.updateGainReduction(masterEffects.gainReduction(silent: false))
            for (id, bank) in trackPeaks {
                var left = Double(bank.takePeak(0)), right = Double(bank.takePeak(1))
                if let monitor = inputMonitors[id], let input = monitor.input {
                    let rawLeft = Double(input.takeInputPeak(UInt(monitor.firstChannel)))
                    let rawRight = monitor.channels > 1 ? Double(input.takeInputPeak(UInt(monitor.firstChannel + 1))) : rawLeft
                    left = max(left, rawLeft); right = max(right, rawRight)
                }
                observeTrackPeak(id, left: left, right: right, elapsed: elapsed)
                let mean = trackBuses[id].map { Double(JarasEqualizer.takeOutputMeanMagnitude($0.controls)) }
                    ?? (id == timecodeTrackID ? max(left, right) * 0.5 : 0)
                meters[id]?.updateVU(meanMagnitude: mean, elapsed: elapsed)
                meters[id]?.updateGainReduction(trackBuses[id]?.effects.gainReduction(silent: false))
            }
        }
    }
}

/// Uses the existing stereo readings; no additional polling or audio taps.
#if os(macOS)
import AppKit
import Combine

struct VerticalTrackMeter: NSViewRepresentable {
    let meter: TrackMeterLevel
    let showScale: Bool
    var foreground: Color = .white
    var peakOnly = false
    func makeNSView(context: Context) -> NativeVerticalTrackMeterView {
        let view = NativeVerticalTrackMeterView()
        view.bind(meter, showScale: showScale, foreground: NSColor(foreground), peakOnly: peakOnly)
        return view
    }
    func updateNSView(_ view: NativeVerticalTrackMeterView, context: Context) {
        view.bind(meter, showScale: showScale, foreground: NSColor(foreground), peakOnly: peakOnly)
    }
}

/// One native clip observer services every meter in the same scroll container.
@MainActor private final class NativeMeterClipObserver {
    private static let observers = NSMapTable<NSClipView, NativeMeterClipObserver>.weakToStrongObjects()
    private let views = NSHashTable<NativeVerticalTrackMeterView>.weakObjects()
    private var token: NSObjectProtocol?
    static func forClip(_ clip: NSClipView) -> NativeMeterClipObserver {
        if let observer = observers.object(forKey: clip) { return observer }
        let observer = NativeMeterClipObserver(clip)
        observers.setObject(observer, forKey: clip)
        return observer
    }
    static func refreshExisting(in clip: NSClipView) {
        guard let observer = observers.object(forKey: clip) else { return }
        for view in observer.views.allObjects { view.refreshVisibleDrawing() }
    }
    private init(_ clip: NSClipView) {
        clip.postsBoundsChangedNotifications = true
        token = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                for view in self?.views.allObjects ?? [] { view.refreshVisibleDrawing() }
            }
        }
    }
    func add(_ view: NativeVerticalTrackMeterView) { views.add(view) }
    func remove(_ view: NativeVerticalTrackMeterView) { views.remove(view) }
    deinit { if let token { NotificationCenter.default.removeObserver(token) } }
}

/// Window visibility changes must wake cached meters even when the amplitude
/// is constant and Combine has no new value to publish (notably the Master).
@MainActor private final class NativeMeterWindowObserver {
    private static let observers = NSMapTable<NSWindow, NativeMeterWindowObserver>.weakToStrongObjects()
    private let views = NSHashTable<NativeVerticalTrackMeterView>.weakObjects()
    private var tokens: [NSObjectProtocol] = []
    private var visibility: NSKeyValueObservation?
    private var screenRefreshPending = false
    static func forWindow(_ window: NSWindow) -> NativeMeterWindowObserver {
        if let observer = observers.object(forKey: window) { return observer }
        let observer = NativeMeterWindowObserver(window)
        observers.setObject(observer, forKey: window)
        return observer
    }
    private init(_ window: NSWindow) {
        visibility = window.observe(\.isVisible, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated {
                for view in self?.views.allObjects ?? [] { view.resumeVisibleDrawing() }
            }
        }
        let events: [Notification.Name] = [NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didDeminiaturizeNotification, NSWindow.didChangeScreenNotification,
            NSWindow.didChangeBackingPropertiesNotification, NSWindow.didResizeNotification]
        tokens = events.map { name in
            NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if name == NSWindow.didChangeScreenNotification || name == NSWindow.didChangeBackingPropertiesNotification {
                        self.refreshAfterScreenChange()
                    } else {
                        for view in self.views.allObjects { view.refreshVisibleDrawing() }
                    }
                }
            }
        }
    }
    private func refreshAfterScreenChange() {
        guard !screenRefreshPending else { return }
        screenRefreshPending = true
        // AppKit can publish both notifications in the same display change.
        // Rebind visible meter layers after the window has its new backing scale.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.screenRefreshPending = false
            for view in self.views.allObjects { view.resumeVisibleDrawing() }
        }
    }
    func add(_ view: NativeVerticalTrackMeterView) { views.add(view) }
    func remove(_ view: NativeVerticalTrackMeterView) { views.remove(view) }
    deinit { for token in tokens { NotificationCenter.default.removeObserver(token) } }
}

@MainActor final class NativeVerticalTrackMeterView: NSView {
    /// Virtualized hosts may add meters after the clip's resize notification.
    /// Flush cached amplitudes only after those channel frames are committed.
    static func refreshVisibleMeters(in clip: NSClipView) {
        NativeMeterClipObserver.refreshExisting(in: clip)
    }
    private weak var meter: TrackMeterLevel?
    private var subscription: AnyCancellable?
    private var peakSubscription: AnyCancellable?
    private var peakDB: Double?
    private var levels = SIMD2<Double>(repeating: 0)
    private var showScale = false
    private var textColor = NSColor.white
    private var peakOnly = false
    private var pendingDrawing = true
    private var pendingPeak = true
    private weak var observedWindow: NSWindow?
    private weak var windowObserver: NativeMeterWindowObserver?
    private weak var installedLayer: CALayer?
    private weak var observedClip: NSClipView?
    private weak var clipObserver: NativeMeterClipObserver?
    private let backgrounds = [CALayer(), CALayer()]
    private let levelClips = [CALayer(), CALayer()]
    private let gradients = [CAGradientLayer(), CAGradientLayer()]
    private let barClippingTips = [CALayer(), CALayer()]
    private let scaleLabels = [CATextLayer(), CATextLayer(), CATextLayer()]
    private let peakLabel = CATextLayer()
    private let compactRail = MixerRailLayers(flipped: false)
    private let signalLight = CALayer()
    enum Presentation { case bars, peak, peakLabel, compact, dot }
    var presentation = Presentation.bars {
        didSet {
            guard presentation != oldValue else { return }
            geometryScale = 0
            pendingDrawing = true; pendingPeak = true
            refreshVisibleDrawing()
        }
    }
    private var geometrySize = CGSize.zero
    private var geometryScale: CGFloat = 0
    private var geometryShowsScale: Bool?
    private static let scaleAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.jarasMonospacedSystemFont(ofSize: 7, weight: .semibold),
        .foregroundColor: NSColor.white
    ]
    private static let peakFont = NSFont.jarasMonospacedSystemFont(ofSize: 8, weight: .bold)
    private static let compactScalePeakFont = NSFont.jarasMonospacedSystemFont(ofSize: 6.5, weight: .bold)
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let actions = Dictionary(uniqueKeysWithValues:
            ["position", "bounds", "hidden", "string", "contentsScale", "colors", "locations", "opacity", "backgroundColor", "borderColor"].map { ($0, NSNull()) })
        let layerGroups: [[CALayer]] = [backgrounds, levelClips, gradients, barClippingTips, scaleLabels, [compactRail.layer, peakLabel, signalLight]]
        for group in layerGroups {
            for content in group { content.actions = actions }
        }
        wantsLayer = true
        layer?.masksToBounds = true
        // All visible content belongs to retained sublayers; the NSView itself
        // has no bitmap to redraw when Core Animation updates its children.
        layerContentsRedrawPolicy = .never
        for channel in 0..<2 {
            let background = backgrounds[channel], clip = levelClips[channel], gradient = gradients[channel]
            background.name = "meter-background-\(channel)"
            background.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
            clip.name = "meter-level-\(channel)"; clip.masksToBounds = true
            gradient.name = "meter-gradient-\(channel)"
            gradient.colors = MixerMeterStyle.gradientColors
            gradient.locations = MixerMeterStyle.gradientStops.map { NSNumber(value: Double($0)) }
            gradient.startPoint = CGPoint(x: 0.5, y: 0); gradient.endPoint = CGPoint(x: 0.5, y: 1)
            clip.addSublayer(gradient)
            let tip = barClippingTips[channel]
            tip.backgroundColor = MixerMeterStyle.clippingColor; tip.isHidden = true
            clip.addSublayer(tip)
            layer?.addSublayer(background); layer?.addSublayer(clip)
        }
        for (index, text) in ["0", "−24", "−∞"].enumerated() {
            let label = scaleLabels[index]
            label.name = "meter-scale-\(index)"
            label.string = NSAttributedString(string: text, attributes: Self.scaleAttributes)
            layer?.addSublayer(label)
        }
        peakLabel.name = "meter-peak"; peakLabel.isHidden = true
        peakLabel.alignmentMode = .center
        layer?.addSublayer(peakLabel)
        compactRail.layer.name = "meter-compact"
        compactRail.layer.isHidden = true
        layer?.addSublayer(compactRail.layer)
        signalLight.isHidden = true
        layer?.addSublayer(signalLight)
        installedLayer = layer
        setAccessibilityRole(.image)
        setAccessibilityLabel("Stereo meter, L and R")
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    override var layer: CALayer? {
        didSet {
            // SwiftUI/AppKit can replace a channel host's backing surface while
            // scrolling or revealing the footer, without resizing the meter or
            // publishing another amplitude. Reattach retained bars right here.
            if installedLayer !== layer { refreshVisibleDrawing() }
        }
    }
    override func viewWillDraw() {
        super.viewWillDraw()
        refreshVisibleDrawing()
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        // Only a visible peak number consumes a click. Its reserved rectangle
        // must remain available to track selection when the readout is empty.
        let local = convert(point, from: superview)
        guard showScale, peakDB != nil, !peakLabel.isHidden, !isHiddenOrHasHiddenAncestor,
              bounds.contains(local), let text = peakLabel.string as? NSAttributedString else { return nil }
        let width = min(peakLabel.frame.width, ceil(text.size().width) + 4)
        let hitRect = CGRect(x: peakLabel.frame.midX - width / 2, y: peakLabel.frame.minY,
                             width: width, height: peakLabel.frame.height)
        guard hitRect.contains(local) else { return nil }
        return self
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        guard showScale, peakLabel.frame.contains(convert(event.locationInWindow, from: nil)) else { return }
        meter?.peakHold.clear()
    }
    func bind(_ meter: TrackMeterLevel, showScale: Bool, foreground: NSColor = .white, peakOnly: Bool = false) {
        let color = foreground
        if self.peakOnly != peakOnly || !textColor.isEqual(color) {
            if self.peakOnly != peakOnly { geometryScale = 0 }
            self.peakOnly = peakOnly; textColor = color
            layer?.backgroundColor = nil
            var attributes = Self.scaleAttributes
            attributes[.foregroundColor] = color
            for (index, text) in ["0", "−24", "−∞"].enumerated() {
                scaleLabels[index].string = NSAttributedString(string: text, attributes: attributes)
            }
            pendingPeak = true
        }
        if self.showScale != showScale { self.showScale = showScale; pendingDrawing = true; pendingPeak = true }
        if self.meter !== meter {
            self.meter = meter
            peakSubscription = meter.peakHold.$decibels.sink { [weak self] value in
                guard let self, self.peakDB != value else { return }
                self.peakDB = value; self.pendingPeak = true; self.refreshVisibleDrawing()
            }
            subscription = meter.$levels.sink { [weak self] value in
                guard let self, self.levels != value else { return }
                self.levels = value; self.pendingDrawing = true
                self.refreshVisibleDrawing()
            }
        }
        updateClipObserver(); refreshVisibleDrawing()
    }
    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview(); updateClipObserver(); refreshVisibleDrawing()
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if observedWindow !== window {
            windowObserver?.remove(self); observedWindow = window
            windowObserver = window.map { NativeMeterWindowObserver.forWindow($0) }
            windowObserver?.add(self)
        }
        updateClipObserver(); resumeVisibleDrawing()
    }
    override func viewDidUnhide() {
        super.viewDidUnhide(); resumeVisibleDrawing()
    }
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        geometryScale = 0; pendingDrawing = true; pendingPeak = true; refreshVisibleDrawing()
    }
    override func layout() {
        super.layout()
        if geometrySize != bounds.size { pendingDrawing = true; pendingPeak = true }
        refreshVisibleDrawing()
    }
    private func updateClipObserver() {
        let clip = enclosingScrollView?.contentView
        guard clip !== observedClip else { return }
        clipObserver?.remove(self); observedClip = clip
        clipObserver = clip.map { NativeMeterClipObserver.forClip($0) }
        clipObserver?.add(self)
    }
    private func updateLayerGeometry() {
        let scale = window?.backingScaleFactor ?? 1
        guard geometrySize != bounds.size || geometryScale != scale || geometryShowsScale != showScale else { return }
        geometrySize = bounds.size; geometryScale = scale; geometryShowsScale = showScale
        let width = floor(max(0, min(4.5, (bounds.width - 1) / 2)) * scale) / scale
        // The Track Mixer keeps full-height bars and a transparent peak number
        // after the separate MIDI meter, leaving four points between the bars.
        let sidePeak = peakOnly && showScale
        let peakHeight = min(12, bounds.height)
        let barHeight = bounds.height
        for channel in 0..<2 {
            let rect = CGRect(x: CGFloat(channel) * (width + 1), y: 0, width: width, height: barHeight)
            backgrounds[channel].frame = rect
            backgrounds[channel].isHidden = presentation != .bars
            levelClips[channel].frame = rect
            levelClips[channel].isHidden = presentation != .bars
            // A fixed full-height gradient is clipped from the bottom. Scaling
            // the gradient with amplitude would turn quiet peaks red too.
            gradients[channel].frame = CGRect(origin: .zero, size: rect.size)
            gradients[channel].contentsScale = scale
            let tipHeight = rect.height * (1 - MixerMeterStyle.clippingStart)
            barClippingTips[channel].frame = CGRect(x: 0, y: rect.height - tipHeight, width: rect.width, height: tipHeight)
        }
        compactRail.layer.isHidden = presentation != .compact
        signalLight.isHidden = presentation != .dot
        let diameter = min(10, bounds.width, bounds.height)
        signalLight.frame = CGRect(x: bounds.midX - diameter / 2, y: bounds.midY - diameter / 2,
                                   width: diameter, height: diameter)
        signalLight.cornerRadius = diameter / 2
        signalLight.borderWidth = 0.5
        signalLight.borderColor = MixerMeterStyle.railBorder
        for (index, fraction) in [1.0, 0.5, 0.0].enumerated() {
            let label = scaleLabels[index]
            let size = (label.string as! NSAttributedString).size()
            let x = 13 + max(0, (bounds.width - 13 - size.width) / 2)
            label.frame = CGRect(x: x, y: max(0, bounds.height - size.height) * fraction, width: size.width, height: size.height)
            label.contentsScale = scale; label.isHidden = !showScale || peakOnly || presentation != .bars
        }
        peakLabel.contentsScale = scale
        peakLabel.backgroundColor = nil
        // The meter starts 4pt below the row top. Its native coordinates
        // run upwards: center 33pt below its top aligns with the fader at y=37.
        if presentation == .peakLabel {
            peakLabel.frame = bounds
        } else {
            peakLabel.frame = sidePeak
                ? CGRect(x: 21, y: max(0, bounds.height - 33 - peakHeight / 2), width: max(0, bounds.width - 21), height: peakHeight)
                : CGRect(x: 13, y: max(0, bounds.height - peakHeight) * 0.75,
                         width: max(0, bounds.width - 13), height: peakHeight)
        }
        pendingDrawing = true; pendingPeak = true
    }
    fileprivate func resumeVisibleDrawing() {
        geometryScale = 0; pendingDrawing = true; pendingPeak = true
        refreshVisibleDrawing()
    }
    fileprivate func refreshVisibleDrawing() {
        if let layer, installedLayer !== layer || signalLight.superlayer !== layer ||
            backgrounds.contains(where: { $0.superlayer !== layer }) || levelClips.contains(where: { $0.superlayer !== layer }) {
            layer.masksToBounds = true
            layer.backgroundColor = nil
            for channel in 0..<2 { layer.addSublayer(backgrounds[channel]); layer.addSublayer(levelClips[channel]) }
            for label in scaleLabels { layer.addSublayer(label) }
            layer.addSublayer(peakLabel)
            layer.addSublayer(compactRail.layer)
            layer.addSublayer(signalLight)
            installedLayer = layer
            geometryScale = 0; pendingDrawing = true; pendingPeak = true
        }
        guard pendingDrawing || pendingPeak || geometrySize != bounds.size || geometryShowsScale != showScale,
              let window, window.isVisible, !window.isMiniaturized,
              !isHiddenOrHasHiddenAncestor, !visibleRect.isEmpty else { return }
        // Every retained content layer disables its implicit actions once.
        // Let all meters share the window's display commit rather than forcing
        // a global layout/commit separately for every track's amplitude tick.
        updateLayerGeometry()
        if pendingDrawing, presentation == .dot {
            signalLight.backgroundColor = MixerMeterStyle.signalLight(max(levels.x, levels.y))
        }
        if pendingDrawing, presentation == .compact {
            compactRail.update(size: CGSize(width: min(bounds.width, 10), height: bounds.height), levels: levels, compact: true)
        }
        if pendingDrawing, presentation == .bars {
            for channel in 0..<2 {
                let fraction = MixerMeterStyle.fraction(levels[channel])
                var rect = levelClips[channel].frame
                rect.size.height = backgrounds[channel].bounds.height * fraction
                if levelClips[channel].frame != rect { levelClips[channel].frame = rect }
                barClippingTips[channel].isHidden = levels[channel] <= 1
            }
        }
        pendingDrawing = false
        if pendingPeak {
            peakLabel.isHidden = !showScale || presentation == .compact || presentation == .dot
            if !peakLabel.isHidden {
                let clipping = (peakDB ?? -24) > 0
                let text = NSAttributedString(string: peakDB.map { String(format: "%+.2f", $0) } ?? "",
                    attributes: [.font: peakOnly ? Self.peakFont : Self.compactScalePeakFont,
                                 .foregroundColor: clipping ? NSColor.red : textColor])
                let left: CGFloat = presentation == .peakLabel ? 0 : (peakOnly ? 21 : 13)
                let available = max(0, bounds.width - left)
                let width = clipping ? min(available, ceil(text.size().width) + 4) : available
                peakLabel.frame.origin.x = left + (available - width) / 2
                peakLabel.frame.size.width = width
                peakLabel.backgroundColor = clipping ? NSColor.black.cgColor : nil
                peakLabel.cornerRadius = 2
                if (peakLabel.string as? NSAttributedString) != text { peakLabel.string = text }
            }
            pendingPeak = false
        }
    }
}

#else
struct VerticalTrackMeter: View {
    @ObservedObject var meter: TrackMeterLevel
    let showScale: Bool
    var foreground: Color = .white
    var peakOnly = false
    private var textColor: Color { foreground }
    var body: some View {
        HStack(spacing: 3) {
            HStack(spacing: 1) {
                channel(meter.levels.x)
                channel(meter.levels.y)
            }.frame(width: 10)
            if showScale {
                VStack(spacing: 0) {
                    scaleSlot("0")
                    Spacer(minLength: 0)
                    TrackPeakReadout(peak: meter.peakHold, compact: true, foreground: textColor)
                    Spacer(minLength: 0)
                    scaleSlot("−24")
                    Spacer(minLength: 0)
                    scaleSlot("−∞")
                }.font(.jarasSystem(size: 7, design: .monospaced)).foregroundStyle(textColor)
            }
        }.frame(maxWidth: peakOnly ? .infinity : nil)
            .accessibilityLabel("Stereo meter, L and R")
    }
    private func scaleSlot(_ text: String) -> some View {
        // Blank typography preserves the existing peak position without drawing
        // or exposing the fixed scale numbers in the Track Mixer style.
        Text(verbatim: peakOnly ? " " : text).font(.jarasSystem(size: 7, weight: .semibold, design: .monospaced))
            .foregroundStyle(textColor).accessibilityHidden(peakOnly)
    }
    private func channel(_ level: Double) -> some View {
        GeometryReader { geometry in
            let fraction = level <= 0 ? 0 : min(1, max(0, (20 * log10(level) + 60) / 60))
            ZStack(alignment: .bottom) {
                Rectangle().fill(Color.black.opacity(0.55))
                Rectangle().fill(LinearGradient(colors: [Color(hex: 0x0a84ff), .yellow, .red], startPoint: .bottom, endPoint: .top))
                    .mask(alignment: .bottom) { Rectangle().frame(height: geometry.size.height * fraction) }
            }
        }
    }
}
#endif

private final class PreparedSoundFont: @unchecked Sendable {
    let unit: JarasSoundFont
    init(_ unit: JarasSoundFont) { self.unit = unit }
}


struct TrackPeakReadout: View {
    @ObservedObject var peak: TrackMeterLevel.PeakHold
    var compact = false
    var foreground: Color = .white
    var minimumDB: Double? = nil
    private var displayedDB: Double? {
        guard let db = peak.decibels, db >= (minimumDB ?? -.infinity) else { return nil }
        return db
    }
    private var fontSize: CGFloat {
        #if os(macOS)
        return 8
        #else
        return compact ? 6.5 : 8
        #endif
    }
    private var readoutWidth: CGFloat {
        #if os(macOS)
        return compact ? 30 : 34
        #else
        return compact ? 27 : 34
        #endif
    }
    var body: some View {
        Button { peak.clear() } label: {
            Text(verbatim: displayedDB.map { String(format: "%+.2f", $0) } ?? "")
                .font(.jarasSystem(size: fontSize, weight: .bold, design: .monospaced))
                .lineLimit(1).minimumScaleFactor(0.8)
                .foregroundStyle((displayedDB ?? -24) > 0 ? Color.red : foreground)
                .padding(.horizontal, 2).padding(.vertical, 1)
                .background(RoundedRectangle(cornerRadius: 2).fill((displayedDB ?? -24) > 0 ? Color.black : .clear))
                .frame(width: readoutWidth, height: 12)
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel("Reset peak")
            .accessibilityValue(displayedDB.map { String(format: "%+.2f dB", $0) } ?? "")
    }
}
