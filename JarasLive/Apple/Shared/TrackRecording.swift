import SwiftUI
import Combine
import AVFoundation
#if os(macOS)
import CoreAudio
import AudioToolbox
#endif

private struct CaptureTarget: Sendable {
    let track: UUID
    var input: OutputPatch
    let format: String
    var name = "Recording"
    var id = UUID()
    var lane = 0
    var recordedChannels: Int? = nil
    var postFader = true
    var postFX = true
    var gain: Float = 1
    var effects: NativeFXSettings? = nil
    var channelCount: Int { recordedChannels ?? input.channelCount }
}
private struct CapturedItem: Sendable { let track: UUID; let clip: AudioClip }

/// A single writer queue consumes preallocated PCM from the realtime ring.
private final class CaptureWriter: @unchecked Sendable {
    let ring: JarasCaptureRing
    private let queue = DispatchQueue(label: "live.jaras.recording.writer", qos: .userInitiated)
    private let channels: Int
    private let sampleRate: Double
    private let directory: URL
    private var interleaved: [Float]
    private var takes: [Take] = []
    private let pendingFiles = DispatchGroup()
    private var timer: DispatchSourceTimer?
    private var frames: Int64 = 0
    private var failure: Error?
    private var lastPreview = 0.0
    private var preview: (@Sendable (Double,[UUID:[[Double]]]) -> Void)?
    var takePreview: (@Sendable ([UUID: Double], [UUID: LiveRecordedWaveform]) -> Void)?
    private final class Take {
        let target: CaptureTarget
        let url: URL
        var file: AVAudioFile?
        let buffer: AVAudioPCMBuffer
        var overview: RecordingOverview
        let waveform: LiveRecordedWaveform
        var frames: Int64 = 0
        var writtenFrames: Int64 = 0
        var processor: RecordingInputProcessor?
        var skipFrames: Int
        var gain: Float
        var position: Double?
        var droppedFramesAtStart: UInt = 0
        init(target: CaptureTarget,url: URL,file: AVAudioFile,buffer: AVAudioPCMBuffer, mediaDirectory: URL) throws {
            self.target=target; self.url=url; self.file=file; self.buffer=buffer
            gain = target.postFader ? target.gain : 1
            if target.postFX, let settings = target.effects,
               settings.effectKeys.contains(where: { settings.isEnabled($0) }) {
                processor = try RecordingInputProcessor(format: buffer.format, settings: settings, mediaDirectory: mediaDirectory)
            } else { processor = nil }
            skipFrames = processor?.latency ?? 0
            waveform = try LiveRecordedWaveform(rate: buffer.format.sampleRate, channels: target.channelCount)
            overview=RecordingOverview(channels: target.channelCount,sampleRate: buffer.format.sampleRate)
        }
    }
    init(targets: [CaptureTarget], directory: URL, format: AVAudioFormat, ring: JarasCaptureRing? = nil) throws {
        self.directory = directory; channels = Int(format.channelCount); sampleRate = format.sampleRate
        self.ring = ring ?? JarasCaptureRing(channels: UInt(channels), capacity: UInt(sampleRate * 8))
        interleaved = Array(repeating: 0, count: 4096 * channels)
        for target in targets { takes.append(try makeTake(target)) }
    }
    private func makeTake(_ target: CaptureTarget) throws -> Take {
        let folder = directory.appendingPathComponent("Stems", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            guard target.input.firstChannel >= 1, target.input.firstChannel + target.input.channelCount - 1 <= channels else { throw ProjectError.invalid("Selected recording input is unavailable.") }
            let aiff = target.format.hasPrefix("aiff")
            let url = folder.appendingPathComponent(target.name).appendingPathExtension(aiff ? "aiff" : "wav")
            try Data().write(to: url, options: .withoutOverwriting)
            let settings: [String: Any] = [AVFormatIDKey:kAudioFormatLinearPCM, AVSampleRateKey:sampleRate, AVNumberOfChannelsKey:target.channelCount, AVLinearPCMBitDepthKey:target.format.hasSuffix("16pcm") ? 16 : (target.format == "wav32" || target.format.hasSuffix("32pcm")) ? 32 : 24, AVLinearPCMIsFloatKey:target.format == "wav32", AVLinearPCMIsBigEndianKey:aiff, AVLinearPCMIsNonInterleaved:false]
            let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096) else { throw ProjectError.invalid("Could not allocate recording buffer") }
        let take = try Take(target: target, url: url, file: file, buffer: buffer, mediaDirectory: directory)
        take.droppedFramesAtStart = ring.droppedFrames
        return take
    }
    func setInitialPosition(_ position: Double) -> [UUID] {
        takes.map { take in
            take.position = position
            return take.target.id
        }
    }
    func changeTargets(_ targets: [CaptureTarget], position: Double, completion: @escaping @Sendable ([CapturedItem], String?) -> Void) {
        queue.async {
            self.drain()
            let ids = Set(targets.map(\.track))
            let removed = self.takes.filter { !ids.contains($0.target.track) }
            self.takes.removeAll { !ids.contains($0.target.track) }
            self.finalize(removed, fallbackStart: position, completion: completion)
            do {
                for target in targets where !self.takes.contains(where: { $0.target.track == target.track }) {
                    let take = try self.makeTake(target); take.position = position; self.takes.append(take)
                }
            } catch { completion([], error.localizedDescription) }
        }
    }
    func start(atHostTime host: UInt64 = 0, preview: (@Sendable (Double,[UUID:[[Double]]]) -> Void)? = nil) {
        if host == 0 { ring.beginCapture() }
        else { ring.beginCapture(atHostTime: host) }
        queue.async {
            // beginCapture resets the shared ring's loss counter. Initial
            // takes belong to this new session, even if the ring was reused.
            for take in self.takes { take.droppedFramesAtStart = 0 }
            self.preview = preview
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(3))
            timer.setEventHandler { [weak self] in self?.drain() }
            self.timer = timer; timer.resume()
        }
    }
    private func drain() {
        while true {
            let count = interleaved.withUnsafeMutableBufferPointer { ring.readFrames($0.baseAddress!, maximum: 4096) }
            let time = Double(frames)/sampleRate
            if time-lastPreview >= 0.08 || (count == 0 && time > lastPreview) {
                lastPreview=time
                takePreview?(Dictionary(uniqueKeysWithValues: takes.map { ($0.target.id, Double($0.frames)/sampleRate) }),
                    Dictionary(uniqueKeysWithValues: takes.map { ($0.target.id, $0.waveform) }))
                preview?(time,Dictionary(uniqueKeysWithValues: takes.map { ($0.target.track,$0.overview.snapshot) }))
            }
            if count == 0 { return }
            guard failure == nil else { continue }
            do {
                for take in takes {
                    take.buffer.frameLength = AVAudioFrameCount(count)
                    for frame in 0..<Int(count) {
                        for channel in 0..<take.target.channelCount {
                            let sample = interleaved[frame * channels + take.target.input.firstChannel - 1 + min(channel, take.target.input.channelCount - 1)]
                            take.buffer.floatChannelData![channel][frame] = sample
                        }
                    }
                    take.frames += Int64(count)
                    try process(take)
                }
                frames += Int64(count)
            } catch { failure = error }
        }
    }
    // Fader edits are serialized after previously captured PCM. The recording
    // graph remains independent from the track's playback and monitoring graph.
    func updateGains(_ gains: [UUID: Float]) {
        queue.async {
            self.drain()
            for take in self.takes where take.target.postFader {
                if let gain = gains[take.target.track] { take.gain = gain }
            }
        }
    }
    func updateEffects(_ track: UUID, settings: NativeFXSettings) {
        queue.async {
            self.drain()
            do {
                for take in self.takes where take.target.track == track && take.target.postFX {
                    // Finish PCM already inside the old chain before a latency
                    // change; otherwise removing a lookahead FX shifts the take.
                    try self.flushLatency(take)
                    if let processor = take.processor { try processor.update(settings) }
                    else { take.processor = try RecordingInputProcessor(format: take.buffer.format, settings: settings, mediaDirectory: self.directory) }
                    take.skipFrames = take.processor?.latency ?? 0
                }
            } catch { self.failure = error }
        }
    }
    private func process(_ take: Take) throws {
        try take.processor?.process(take.buffer)
        let count = Int(take.buffer.frameLength)
        let skip = min(count, take.skipFrames); take.skipFrames -= skip
        let kept = min(count - skip, Int(take.frames - take.writtenFrames))
        guard kept > 0 else { return }
        for channel in 0..<take.target.channelCount {
            let data = take.buffer.floatChannelData![channel]
            for frame in 0..<kept { data[frame] = data[frame + skip] * take.gain }
        }
        take.buffer.frameLength = AVAudioFrameCount(kept)
        if preview != nil {
            for frame in 0..<kept {
                for channel in 0..<take.target.channelCount { take.overview.append(take.buffer.floatChannelData![channel][frame], channel: channel) }
                take.overview.endFrame()
            }
        }
        if let file = take.file {
            JarasBeginAudioDiskIO()
            defer { JarasEndAudioDiskIO() }
            try file.write(from: take.buffer)
        }
        try take.waveform.append(take.buffer)
        take.writtenFrames += Int64(kept)
    }
    private func flushLatency(_ take: Take) throws {
        while take.processor != nil && take.writtenFrames < take.frames {
            let count = min(4096, Int(take.frames - take.writtenFrames) + take.skipFrames)
            take.buffer.frameLength = AVAudioFrameCount(count)
            for ch in 0..<take.target.channelCount { take.buffer.floatChannelData![ch].update(repeating: 0, count: count) }
            try process(take)
        }
    }
    private func finalize(_ completed: [Take], fallbackStart: Double, completion: @escaping @Sendable ([CapturedItem], String?) -> Void) {
        guard !completed.isEmpty else { return }
        for take in completed {
            do {
                // Recover the delayed end of the input, retaining the exact
                // captured length. Reverb tails beyond REC are not appended.
                try flushLatency(take)
            } catch { self.failure = error }
            take.file = nil
        }
        let failure = self.failure?.localizedDescription
        let dropped = ring.droppedFrames
        let lostAudio = completed.contains { dropped > $0.droppedFramesAtStart }
        pendingFiles.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { self.pendingFiles.leave() }
            var items: [CapturedItem] = [], message = failure
            for take in completed {
                guard take.frames > 0 else {
                    try? FileManager.default.removeItem(at: take.url)
                    message = message ?? "No audio was received from the recording input."
                    continue
                }
                var url = take.url
                if take.target.format.hasPrefix("mp3") {
                    let mp3 = url.deletingPathExtension().appendingPathExtension("mp3")
                    do { let source = try AVAudioFile(forReading: url)
                        let encoder = try JarasMP3StreamEncoder(url: mp3, sampleRate: Int(source.processingFormat.sampleRate), channels: Int(source.processingFormat.channelCount), bitRate: Int(take.target.format.split(separator: "-").last ?? "320") ?? 320)
                        let pcm = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: 4096)!
                        while source.framePosition < source.length { try source.read(into: pcm, frameCount: 4096); try encoder.write(pcm) }
                        try encoder.finish(); url = mp3; try? FileManager.default.removeItem(at: take.url) }
                    catch { message = error.localizedDescription; try? FileManager.default.removeItem(at: mp3) }
                }
                do {
                    let duration = Double(take.frames) / self.sampleRate
                    let overview = try StemProjectImporter.audioOverview(url, duration: duration)
                    let clip = AudioClip(id: take.target.id, name: take.target.name, startTime: take.position ?? fallbackStart, duration: duration, waveform: overview.waveform,
                        audioFile: AudioFile(path: "Stems/" + url.lastPathComponent), waveformChannels: overview.channels, recordingLane: take.target.lane)
                    items.append(CapturedItem(track: take.target.track, clip: clip))
                } catch { message = error.localizedDescription }
            }
            if lostAudio && !items.isEmpty {
                let warning = JarasLocalization.string("Some audio was lost during recording. The captured audio was preserved, but the recording may be incomplete.")
                message = [message, warning].compactMap { $0 }.joined(separator: "\n")
            }
            completion(items, message)
        }
    }
    func finish(start: Double, completion: @escaping @Sendable ([CapturedItem], String?) -> Void) {
        ring.endCapture()
        queue.async {
            self.ring.waitForPendingCapture()
            self.timer?.cancel(); self.timer = nil; self.drain()
            let completed = self.takes; self.takes = []
            // Finalizers run away from the writer, so one MP3 conversion never
            // stalls the remaining armed tracks or the device callback.
            self.finalize(completed, fallbackStart: start) { items, error in
                self.pendingFiles.notify(queue: self.queue) { completion(items, error) }
            }
            if completed.isEmpty { self.pendingFiles.notify(queue: self.queue) { completion([], nil) } }
        }
    }

}

@MainActor final class TrackArmIndicator: ObservableObject {
    struct State: Equatable {
        let mode: RecordingArmState.Mode
        let active: Bool
    }
    @Published private(set) var state: State
    init(_ state: State) { self.state = state }
    func update(_ value: State) {
        if value != state { state = value }
    }
}

@MainActor final class TrackRecording: ObservableObject {
    static var shared = TrackRecording()
    weak var projectAudio: StemAudioPlayback?
    private var projectTabActive = true
    @Published private(set) var armed: Set<UUID> = [] {
        didSet {
            for id in oldValue.symmetricDifference(armed) {
                armIndicators.object(forKey: id as NSUUID)?.update(indicatorState(for: id))
            }
        }
    }
    private let armIndicators = NSMapTable<NSUUID, TrackArmIndicator>.strongToWeakObjects()
    private func indicatorState(for id: UUID) -> TrackArmIndicator.State {
        .init(mode: armState.mode(for: id), active: armed.contains(id))
    }
    func indicator(for id: UUID) -> TrackArmIndicator {
        if let existing = armIndicators.object(forKey: id as NSUUID) { return existing }
        let indicator = TrackArmIndicator(indicatorState(for: id))
        armIndicators.setObject(indicator, forKey: id as NSUUID)
        return indicator
    }
    private(set) var armState = RecordingArmState() {
        willSet {
            if !armState.hasSamePresentation(as: newValue) { objectWillChange.send() }
        }
        didSet {
            guard !oldValue.hasSameModes(as: armState) else { return }
            for case let key as NSUUID in armIndicators.keyEnumerator() {
                let id = key as UUID
                if oldValue.mode(for: id) != armState.mode(for: id) {
                    armIndicators.object(forKey: key)?.update(indicatorState(for: id))
                }
            }
        }
    }
    private var microphoneTracks: Set<UUID> = []
    private var selectionObservation: AnyCancellable?
    private var requestingMicrophone = false
    #if os(iOS)
    private var localAudioAvailable = false
    private var mobileCaptureStop: MobileAudioHardwareStop?
    func setLocalAudioAvailable(_ available: Bool) {
        localAudioAvailable = available
        if available { reconcileArming() }
        else { finish(); releaseInput() }
    }
    func waitForLocalHardwareSuspension() async throws {
        guard let pending = mobileCaptureStop else { return }
        do { try await pending.wait() }
        catch is CancellationError { throw CancellationError() }
        catch { throw ProjectError.invalid(JarasLocalization.string("Audio device is unavailable. Reconnect it or choose an output in Settings.")) }
        if mobileCaptureStop === pending {
            mobileCaptureStop = nil
            finishInputRelease()
        }
    }
    #endif
    func suspendProjectTab() { projectTabActive = false; releaseInput() }
    func bind(_ show: ShowController) {
        projectTabActive = true;
        self.show = show
        AudioDeviceSettings.shared.canChangeConfiguration = { [weak self] in
            self?.recording != true && self?.busy != true
        }
        AudioDeviceSettings.shared.inputDeviceChanged = { [weak self] in
            guard let self else { return }
            if self.recording { self.finish() }
            self.releaseInput(); self.configuredInput = 0
            self.reconcileArming()
        }
        ControlMappings.shared.onMIDIReceived = { [weak self] device, status, number, value, timestamp in
            self?.receiveMIDI(device: device, status: status, number: number, value: value, timestamp: timestamp)
        }
        (projectAudio ?? StemAudioPlayback.shared).onRecordingFXChanged = { [weak self] track, settings in
            self?.writer?.updateEffects(track, settings: settings)
        }
        (projectAudio ?? StemAudioPlayback.shared).onLiveKeyboardMIDI = { [weak self] track, status, number, value in
            guard let self, self.recording else { return }
            let timestamp = ProcessInfo.processInfo.systemUptime
            guard timestamp >= self.midiStartTime else { return }
            let position = self.recordingPosition(at: timestamp)
            self.midiTakes[track]?.receive(source: Int32.min, status: status, number: number, value: value, position: position)
        }
        selectionObservation = show.mixerTrackSelectionChanges.removeDuplicates().sink { [weak self] selection in
            self?.selectionChanged(selection)
        }
        // Rebinding a suspended tab must restore its manual input monitoring
        // even when the selection and its automatic REC targets did not change.
        reconcileArming()
    }
    private func selectionChanged(_ selection: Set<UUID>) {
        let previous = armState.armed
        armState.select(selection)
        // A selection only changes capture when it hands off automatic REC.
        // Avoid scanning/configuring all tracks for ordinary mixer clicks.
        if previous != armState.armed { reconcileArming() }
    }
    var recordingDisplayPosition: Double? {
        guard recording, let show else { return nil }
        let transport = show.timelinePlaybackTransport
        let song = show.current
        let region = song?.parts.first { $0.id == transport.regionId }
        let boundary = region?.parentRegionID.flatMap { id in song?.parts.first { $0.id == id } }?.endTime ?? region?.endTime
        #if os(macOS)
        let now = ProcessInfo.processInfo.systemUptime
        return TimelinePlaybackPresentation(transport: transport, elapsed: max(0, now - show.timelinePlaybackSampleTime),
            songDuration: song?.duration ?? 0, mainBoundary: boundary,
            audibleMainPosition: transport.playing ? show.audioPresentationPosition(0, now) : nil).mainPosition
        #else
        return TimelinePlaybackPresentation(transport: transport, elapsed: 0,
            songDuration: song?.duration ?? 0, mainBoundary: boundary).mainPosition
        #endif
    }
    struct MIDIPreviewPass {
        let session: UUID
        let index: Int
        let start: Double
        let currentPassReady: Bool
    }

    func midiPreviewPass(at audiblePosition: Double) -> MIDIPreviewPass? {
        guard recording else { return nil }
        guard let cycle = recordingCycle else {
            return MIDIPreviewPass(session: previewSession, index: 0, start: startPosition, currentPassReady: true)
        }
        let elapsed = max(0, ProcessInfo.processInfo.systemUptime - midiStartTime)
        let pass = cycle.pass(start: startPosition, elapsed: elapsed)
        // Capture can cross the boundary slightly ahead of the output device.
        // Only draw the new take once the shared grid cursor has wrapped.
        let length = cycle.range.upperBound - cycle.range.lowerBound
        let synchronized = abs(pass.position - audiblePosition) < length / 2
        return MIDIPreviewPass(session: previewSession, index: pass.index,
                               start: cycle.segment(start: startPosition, index: pass.index).start,
                               currentPassReady: pass.index == capturePass && synchronized)
    }
    @Published private(set) var countingIn = false
    private var pendingCountIn: UUID?
    @Published private(set) var recording = false
    @Published private(set) var busy = false
    @Published var error = ""
    #if os(iOS)
    private let mobileInput = JarasMobileAudioInput()
    private var inputEngineRunning: Bool { mobileInput.running }
    #else
    private let desktopInput = JarasMacAudioInput()
    private var systemCapture: AnyObject?
    private var inputEngineRunning: Bool {
        if #available(macOS 14.2, *), let capture = systemCapture as? MacSystemLoopback { return capture.running }
        return desktopInput.running
    }
    #endif
    private func captureFormat() throws -> AVAudioFormat {
        #if os(iOS)
        guard let format = mobileInput.format else {
            throw ProjectError.invalid(JarasLocalization.string("No audio inputs available."))
        }
        return format
        #else
        if #available(macOS 14.2, *), let capture = systemCapture as? MacSystemLoopback, let format = capture.format { return format }
        guard let format = desktopInput.format else {
            throw ProjectError.invalid(JarasLocalization.string("No audio inputs available."))
        }
        return format
        #endif
    }
    private var captureRing: JarasCaptureRing?
    private struct MonitorConfig: Equatable { let track: UUID; let patch: OutputPatch; let channels: Int }
    private var monitorConfig: [MonitorConfig] = []
    private var monitorRings: [JarasCaptureRing] = []
    private var tapInstalled = false
    private var updatingMonitoring = false
    private func refreshMonitoring() {
        #if os(iOS)
        guard localAudioAvailable, !AudioDeviceSettings.shared.localSessionReconfiguring else { return }
        #endif
        guard !updatingMonitoring else { return }
        updatingMonitoring = true; defer { updatingMonitoring = false }
        let tracks = show?.current?.tracks ?? []
        let playback = (projectAudio ?? StemAudioPlayback.shared)
        playback.armedMIDIRecordingTracks = Set(tracks.filter { armed.contains($0.id) && $0.recordingMode == .midi }.map(\.id))
        playback.setArmedInstrumentTracks(Set(tracks.filter { track in
            track.kind == .standard && track.role.rawValue != "vinhetas" &&
                track.monitorsMIDIInstrument(armed: armed.contains(track.id)) &&
                (track.midiOutputDevice != nil || track.fx?.hasNativeMIDIInstrument == true || track.fx?.instrumentKeys.isEmpty == false ||
                 track.fx?.externalPlugins?.contains { $0.category.localizedCaseInsensitiveContains("Instrument") } == true)
        }.map(\.id)))
        let desired = inputChannels > 0 && (AudioDeviceSettings.shared.usesSystemLoopback || AVCaptureDevice.authorizationStatus(for: .audio) == .authorized) ? tracks.filter {
            $0.monitorsInput(armed: armed.contains($0.id)) && $0.role.rawValue != "vinhetas" &&
                $0.recordingMode != .midi && $0.kind == .standard && hasRecordingInput($0)
        }.map { MonitorConfig(track: $0.id, patch: $0.inputPatch ?? defaultInputPatch, channels: $0.recordingChannels ?? 2) } : []
        guard desired != monitorConfig || desired.contains(where: { !playback.hasInputMonitor($0.track) }) else { return }
        for config in monitorConfig { playback.setInputMonitor(config.track, source: nil) }
        monitorConfig = []; monitorRings = []
        guard !desired.isEmpty else { rebuildInputTap(); releaseInputIfIdle(); return }
        do { try configureInput() }
        catch { self.error = error.localizedDescription; releaseInput(); return }
        guard let format = try? captureFormat() else { releaseInput(); return }
        guard format.channelCount > 0, format.sampleRate > 0 else { releaseInput(); return }
        for config in desired where config.patch.firstChannel >= 1 && config.patch.firstChannel + config.patch.channelCount - 1 <= Int(format.channelCount) {
            // Leave room for a complete incoming batch plus the monitor's
            // scheduling reserve, including system-loopback capture batches.
            let ring = JarasCaptureRing(channels: UInt(format.channelCount), capacity: UInt(max(16384, format.sampleRate / 2)))
            let count = min(config.channels, config.patch.channelCount)
            let source = ring.monitorSource(withSampleRate: format.sampleRate, firstChannel: UInt(config.patch.firstChannel - 1), channelCount: UInt(count))
            playback.setInputMonitor(config.track, source: source, format: AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: AVAudioChannelCount(count)), input: ring, firstChannel: config.patch.firstChannel - 1, channels: count)
            monitorConfig.append(config); monitorRings.append(ring)
        }
        if captureRing == nil {
            captureRing = JarasCaptureRing(channels: UInt(format.channelCount), capacity: UInt(format.sampleRate * 8))
            captureRing?.endCapture()
        }
        rebuildInputTap()
        do { try startInputEngine() }
        catch { self.error = error.localizedDescription; releaseInput() }
    }
    private func rebuildInputTap() {
        guard tapInstalled || captureRing != nil else { return }
        #if os(iOS)
        let wasRunning = mobileInput.running
        mobileInput.pause()
        mobileInput.setCapture(nil); tapInstalled = false
        guard let ring = captureRing else { return }
        let rings = monitorRings
        let capture: @Sendable (AVAudioPCMBuffer, UInt64) -> Void = { buffer, hostTime in
            ring.push(buffer, hostTime: hostTime)
            for monitor in rings { monitor.push(buffer) }
        }
        mobileInput.setCapture(capture)
        tapInstalled = true
        if wasRunning {
            do { try mobileInput.start() } catch { self.error = error.localizedDescription }
        }
        #else
        if #available(macOS 14.2, *), let capture = systemCapture as? MacSystemLoopback {
            let ring = captureRing, rings = monitorRings
            do { try capture.setCapture { buffer in
                ring?.push(buffer)
                for monitor in rings { monitor.push(buffer) }
            } } catch { self.error = error.localizedDescription }
            return
        }
        let wasRunning = desktopInput.running
        desktopInput.pause()
        desktopInput.setCapture(nil); tapInstalled = false
        guard let ring = captureRing else { return }
        let rings = monitorRings
        let capture: @Sendable (AVAudioPCMBuffer, UInt64) -> Void = { buffer, hostTime in
            ring.push(buffer, hostTime: hostTime)
            for monitor in rings { monitor.push(buffer) }
        }
        desktopInput.setCapture(capture)
        tapInstalled = true
        if wasRunning {
            do { try desktopInput.start() } catch { self.error = error.localizedDescription }
        }
        #endif
    }
    private var configuredInput: UInt32 = 0
    private var directory: URL?
    private var project: UUID?
    private var outputWriters: [UUID: CaptureWriter] = [:]
    private var writer: CaptureWriter?
    private var activeTargets: [UUID: CaptureTarget] = [:]
    private var midiTakes: [UUID: MIDIRecordingTake] = [:]
    private var silentTakes: [UUID: AudioClip] = [:]
    private var recordingCycle: RecordingCycle?
    private var capturePass = 0
    private var audioPassIDs: [UUID: [UUID]] = [:]
    private var rollingTakes = false
    private var midiStartTime = 0.0
    private var recordingSong: UUID?
    private var recordingNames = RecordingNames(directory: nil)
    private var pendingTakes = Set<UUID>()
    private weak var show: ShowController?
    private var startPosition = 0.0
    private var previewSession = UUID()
    private var lastPosition = 0.0
    private var lastTime = 0.0
    private var lastPlaybackAdvance = 0.0
    private var lastJumpSerial: UInt64?
    private var lastRepeatWrapSerial: UInt64 = 0
    var defaultInputPatch: OutputPatch { OutputPatch(firstChannel: 1, channelCount: min(2, max(1, inputChannels))) }
    var inputChannels: Int { AudioDeviceSettings.shared.inputDevice?.channels ?? 0 }
    private func configureInput(allowCaptureSetup: Bool = false) throws {
        #if os(macOS)
        let audio = AudioDeviceSettings.shared
        guard let device = try audio.resolveInputDevice(), device.hardwareID != 0 else {
            releaseInput(); configuredInput = 0
            throw ProjectError.invalid(JarasLocalization.string("Choose an audio input device in Settings."))
        }
        if #available(macOS 14.2, *), audio.usesSystemLoopback, let capture = audio.loopback as? MacSystemLoopback {
            if configuredInput != device.hardwareID || systemCapture !== capture {
                releaseInput(); systemCapture = capture; configuredInput = device.hardwareID
            }
            return
        }
        let selected = device.hardwareID
        let canConfigure = (!recording && !busy) || (allowCaptureSetup && writer == nil)
        guard selected == configuredInput || canConfigure else {
            throw ProjectError.invalid(JarasLocalization.string("The audio input changed while preparing the recording. Start recording again."))
        }
        // A remembered selection does not prove which hardware this unit uses.
        // Verify the actual route before reusing an existing input configuration.
        guard selected != configuredInput || desktopInput.device != selected else { return }
        guard canConfigure else {
            throw ProjectError.invalid(JarasLocalization.string("The audio input changed while preparing the recording. Start recording again."))
        }
        releaseInput(); configuredInput = 0
        try desktopInput.prepare(withDevice: selected, bufferFrames: UInt32(audio.bufferFrames))
        guard desktopInput.device == selected else {
            throw ProjectError.invalid(JarasLocalization.string("Could not open the selected audio input device."))
        }
        configuredInput = selected
        #else
        guard localAudioAvailable else {
            throw ProjectError.invalid(JarasLocalization.string("Open Native mode to record audio."))
        }
        try AudioDeviceSettings.shared.requireLocalInput()
        let session = AVAudioSession.sharedInstance()
        try mobileInput.prepare(withSampleRate: session.sampleRate, channels: AVAudioChannelCount(session.inputNumberOfChannels))
        #endif
    }
    private func requireConfiguredInput(expectedUID: String? = nil, expectedDevice: UInt32? = nil) throws {
        #if os(macOS)
        let audio = AudioDeviceSettings.shared
        guard let device = audio.inputDevice, device.hardwareID != 0 else {
            throw ProjectError.invalid(JarasLocalization.string("Choose an audio input device in Settings."))
        }
        guard configuredInput == device.hardwareID,
              expectedUID == nil || expectedUID == audio.inputUID,
              expectedDevice == nil || expectedDevice == device.hardwareID else {
            throw ProjectError.invalid(JarasLocalization.string("The audio input changed while preparing the recording. Start recording again."))
        }
        if #available(macOS 14.2, *), let capture = systemCapture as? MacSystemLoopback,
           audio.usesSystemLoopback, capture.device == device.hardwareID { return }
        guard desktopInput.device == device.hardwareID else {
            throw ProjectError.invalid(JarasLocalization.string("The audio input changed while preparing the recording. Start recording again."))
        }
        #else
        guard localAudioAvailable else {
            throw ProjectError.invalid(JarasLocalization.string("Open Native mode to record audio."))
        }
        try AudioDeviceSettings.shared.requireLocalInput(expectedUID: expectedUID)
        #endif
    }
    private func startInputEngine() throws {
        try requireConfiguredInput()
        #if os(iOS)
        try mobileInput.start()
        #else
        if #available(macOS 14.2, *), let capture = systemCapture as? MacSystemLoopback { try capture.start(); return }
        try desktopInput.start()
        #endif
    }
    func open(directory: URL, project: UUID) {
        if recording { finish() }
        releaseInput()
        self.directory = directory; self.project = project; recordingNames = RecordingNames(directory: directory, clips: show?.snapshot.project.songs.flatMap(\.tracks).flatMap(\.clips) ?? []); armed.removeAll(); armState = RecordingArmState(); microphoneTracks.removeAll(); midiTakes.removeAll(); LiveRecordingPreview.shared.takes = [:]; RecordingLaneLayout.shared.clear()
    }
    func closeProject() {
        guard !recording, !busy else { return }
        releaseInput(); directory = nil; project = nil; armed.removeAll(); armState = RecordingArmState(); microphoneTracks.removeAll(); midiTakes.removeAll()
        LiveRecordingPreview.shared.takes = [:]; RecordingLaneLayout.shared.clear()
    }
    func toggleArm(_ track: UUID, requiresAudioInput: Bool = true) {
        setMode(armState.mode(for: track).afterRecordClick(), tracks: [track], requiresAudioInput: requiresAudioInput)
    }
    func setArmed(_ tracks: Set<UUID>, active: Bool, requiresAudioInput: Bool) {
        setMode(active ? .manual : .off, tracks: tracks, requiresAudioInput: requiresAudioInput)
    }
    func setMode(_ mode: RecordingArmState.Mode, tracks requested: Set<UUID>, requiresAudioInput: Bool) {
        guard !busy else { return }
        // A linked stereo pair arms and disarms together.
        let all = show?.current?.tracks ?? []
        var tracks = requested
        for id in requested {
            if let partner = all.first(where: { $0.id == id })?.stereoLink?.partner,
               all.contains(where: { $0.id == partner && $0.stereoLink?.partner == id }) { tracks.insert(partner) }
        }
        if requiresAudioInput { microphoneTracks.formUnion(tracks) } else { microphoneTracks.subtract(tracks) }
        var next = armState
        next.select(show?.mixerTrackSelection ?? [])
        next.set(mode, tracks: tracks)
        armState = next
        reconcileArming()
    }
    private func reconcileArming() {
        guard projectTabActive else { return }
        #if os(iOS)
        guard localAudioAvailable else { return }
        #endif
        guard !busy else { return }
        let wanted = armState.armed
        if let show {
            microphoneTracks.removeAll(keepingCapacity: true)
            if !wanted.isEmpty {
                for song in show.snapshot.project.songs {
                    for track in song.tracks where wanted.contains(track.id) && !track.recordsOutput &&
                        hasRecordingInput(track) && track.recordingMode != .midi &&
                        track.fx?.hasNativeMIDIInstrument != true && track.fx?.instrumentKeys.isEmpty != false &&
                        track.fx?.externalPlugins?.contains(where: { $0.category.contains("Instrument") }) != true {
                        microphoneTracks.insert(track.id)
                    }
                }
            }
        }
        let authorization: AVAuthorizationStatus = AudioDeviceSettings.shared.usesSystemLoopback ? .authorized : AVCaptureDevice.authorizationStatus(for: .audio)
        let effective = authorization == .authorized || inputChannels == 0 ? wanted : wanted.subtracting(microphoneTracks)
        if armed != effective { armed = effective; updateArmedTargets() }
        refreshMonitoring()
        let monitoring = show?.current?.tracks.contains {
            !$0.receivesMain && $0.inputMonitoring == true && $0.kind == .standard && $0.role.rawValue != "vinhetas" &&
                $0.recordingMode != .midi && hasRecordingInput($0)
        } == true
        guard inputChannels > 0, (monitoring || !wanted.intersection(microphoneTracks).isEmpty), authorization != .authorized else { return }
        guard authorization == .notDetermined else {
            error = "Allow microphone access in System Settings to record audio."; return
        }
        guard !requestingMicrophone else { return }
        requestingMicrophone = true
        let requestedProject = project
        Task {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
            requestingMicrophone = false
            guard project == requestedProject else { return }
            // Re-read the current mode and selection: neither a delayed permission
            // response nor a deselected automatic track may resurrect an old arm.
            reconcileArming()
        }
    }
    private func target(for track: Track, position: Double) -> CaptureTarget {
        let lane = TrackLanes(track: track).recordingLane(start: position, duration: 0.01, clips: track.clips)
        var target = CaptureTarget(track: track.id, input: track.inputPatch ?? defaultInputPatch, format: MediaProcessingFormat.load("record").recordingKey(for: track), name: recordingNames.allocate(track: track.name, clips: track.clips), lane: lane, recordedChannels: track.receivesMain ? track.recordingMode.rawValue : track.recordingChannels ?? 2)
        target.postFader = track.recordsOutput && track.recordingPostFader != false
        target.postFX = track.recordsOutput && track.recordingPostFX != false
        target.gain = Float(track.volume)
        target.effects = track.fx
        #if os(macOS)
        if target.postFX, var fx = target.effects {
            let chain = (projectAudio ?? StemAudioPlayback.shared).effects(for: track.id)
            for index in (fx.externalPlugins ?? []).indices {
                let id = fx.externalPlugins![index].id
                if let node = chain?.externalNode(id), let state = JarasVST3.state(node, identifier: id) {
                    fx.externalPlugins![index].componentState = state["componentState"] as? String
                    fx.externalPlugins![index].controllerState = state["controllerState"] as? String
                }
            }
            target.effects = fx
        }
        #endif
        let clip = AudioClip(id: target.id, name: target.name, startTime: position, duration: 0.01, recordingLane: lane)
        RecordingLaneLayout.shared.reserve(track: track, clip: clip)
        LiveRecordingPreview.shared.takes[target.id] = RecordingPreviewTake(start: position, duration: 0.01, channels: Array(repeating: [0], count: target.channelCount))
        return target
    }
    private func updateArmedTargets() {
        guard recording, let show else { return }
        let allTracks = show.current?.tracks.filter { $0.kind == .standard && armed.contains($0.id) } ?? []
        let position = show.snapshot.transport.position
        updateMIDITargets(allTracks.filter { $0.recordingMode == .midi }, position: position)
        for id in Array(outputWriters.keys) where !allTracks.contains(where: { $0.id == id && $0.recordsOutput }) {
            (projectAudio ?? StemAudioPlayback.shared).detachOutputCapture(id)
            let output = outputWriters.removeValue(forKey: id)!, recordedProject = project
            output.finish(start: startPosition) { [weak self] items, message in Task { @MainActor in self?.accept(items, message: message, project: recordedProject) } }
        }
        // Input target changes drain on the writer queue. Keep removed input
        // tracks silent until that queue has retired their takes.
        (projectAudio ?? StemAudioPlayback.shared).setRecordingItemTracks(Set(allTracks.map(\.id)).union(activeTargets.keys))
        let newOutputs = allTracks.filter { $0.recordsOutput && outputWriters[$0.id] == nil }
        if !newOutputs.isEmpty && !busy {
            busy = true
            Task { do { for track in newOutputs { try await startOutputCapture(track) } } catch { self.error = error.localizedDescription }; busy = false }
        }
        let inputTracks = allTracks.filter { $0.recordingMode != .midi && !$0.recordsOutput }
        let tracks = inputTracks.filter { hasRecordingInput($0) }
        updateSilentTakes(inputTracks.filter { !hasRecordingInput($0) }, at: position)
        guard let writer else {
            guard !tracks.isEmpty, !busy else { return }
            busy = true
            Task {
                do { try await startAudioCapture(tracks: tracks) }
                catch { self.error = error.localizedDescription }
                busy = false; reconcileArming()
            }
            return
        }
        let kept = Set(tracks.map(\.id))
        let removedIDs = Set(activeTargets.filter { !kept.contains($0.key) }.map { $0.value.id })
        for (id, target) in activeTargets where !kept.contains(id) { pendingTakes.insert(target.id); activeTargets[id] = nil }
        for track in tracks where activeTargets[track.id] == nil { activeTargets[track.id] = target(for: track, position: position) }
        let recordedProject = project
        writer.changeTargets(Array(activeTargets.values), position: position) { [weak self] items, message in
            Task { @MainActor [weak self] in
                self?.accept(items, message: message, project: recordedProject)
                if let self, self.recording, self.project == recordedProject {
                    (self.projectAudio ?? StemAudioPlayback.shared).setRecordingItemTracks(self.armed)
                }
                for id in removedIDs { RecordingLaneLayout.shared.remove(id); LiveRecordingPreview.shared.takes[id] = nil; self?.pendingTakes.remove(id) }
            }
        }
    }
    private func updateMIDITargets(_ tracks: [Track], position: Double) {
        let kept = Set(tracks.map(\.id))
        for id in Array(midiTakes.keys) where !kept.contains(id) { finishMIDITake(id, at: position) }
        guard let song = show?.current else { return }
        for track in tracks where midiTakes[track.id] == nil {
            let lane = TrackLanes(track: track).recordingLane(start: position, duration: 0.01, clips: track.clips)
            let take = MIDIRecordingTake(track: track.id, song: song, startTime: position, lane: lane, name: recordingNames.allocate(track: track.name, clips: track.clips))
            midiTakes[track.id] = take
            RecordingLaneLayout.shared.reserve(track: track, clip: AudioClip(id: take.id, name: take.name, startTime: position, duration: 0.01, recordingLane: lane, midi: MIDIItem(sourceBPM: take.sourceBPM)))
            LiveRecordingPreview.shared.takes[take.id] = RecordingPreviewTake(start: position, duration: 0.01, channels: [], midiHistory: take.previewHistory)
        }
    }
    /// Audio input keeps writing continuously. MIDI notes and silent armed tracks
    /// open a new take at the transport boundary, even between two UI updates.
    private func recordingPosition(at timestamp: Double) -> Double {
        let elapsed = max(0, timestamp-midiStartTime)
        guard let cycle = recordingCycle else { return startPosition+elapsed }
        let pass = cycle.pass(start: startPosition, elapsed: elapsed)
        if !rollingTakes, let show {
            rollingTakes = true
            defer { rollingTakes = false }
            while capturePass < pass.index {
                capturePass += 1
                let held = midiTakes
                let silent = Set(silentTakes.keys)
                for track in held.keys { finishMIDITake(track, at: cycle.range.upperBound) }
                updateSilentTakes([], at: cycle.range.upperBound)
                let tracks = show.current?.tracks ?? []
                updateMIDITargets(tracks.filter { held[$0.id] != nil }, position: cycle.range.lowerBound)
                for (track, previous) in held {
                    if var next = midiTakes[track] {
                        previous.continueHeldNotes(into: &next)
                        midiTakes[track] = next
                    }
                }
                updateSilentTakes(tracks.filter { silent.contains($0.id) }, at: cycle.range.lowerBound)
            }
        }
        return pass.position
    }

    private func updateAudioPreview(_ id: UUID, duration: Double, waveform: LiveRecordedWaveform?) {
        let layout = RecordingLaneLayout.shared, preview = LiveRecordingPreview.shared
        guard let base = layout.items[id], let original = preview.takes[id] else { return }
        guard let cycle = recordingCycle, let track = show?.current?.tracks.first(where: { $0.id == base.track }),
              original.start < cycle.range.upperBound else {
            layout.update(id, duration: duration)
            preview.takes[id]?.duration = max(0.01,duration)
            if let waveform { preview.takes[id]?.waveform = waveform }
            return
        }
        var ids = audioPassIDs[id] ?? [id]
        var index = ids.count-1
        while true {
            let segment = cycle.segment(start: original.start, index: index)
            let remaining = duration-segment.offset
            guard remaining > 0 else { break }
            var take = original
            take.start = segment.start
            take.duration = min(remaining,segment.limit)
            take.sourceOffset = segment.offset
            take.completedPass = remaining >= segment.limit
            take.waveform = waveform ?? original.waveform
            if index == ids.count {
                var clip = base.clip
                clip.id = UUID(); clip.startTime = take.start; clip.duration = take.duration
                layout.reserve(track: track, clip: clip); ids.append(clip.id)
            }
            layout.update(ids[index], duration: take.duration)
            preview.takes[ids[index]] = take
            if !take.completedPass { break }
            index += 1
        }
        audioPassIDs[id] = ids
    }
    private func finishMIDITake(_ track: UUID, at position: Double) {
        guard var take = midiTakes.removeValue(forKey: track) else { return }
        if let clip = take.finish(at: position), show?.snapshot.project.id == project { addRecordedClip(clip, track: track) }
        RecordingLaneLayout.shared.remove(take.id); LiveRecordingPreview.shared.takes[take.id] = nil
    }
    private func hasRecordingInput(_ track: Track) -> Bool {
        if track.midiInput != nil { return false }
        let input = track.inputPatch ?? defaultInputPatch
        return input.firstChannel >= 1 && input.channelCount > 0 &&
            input.firstChannel <= inputChannels - input.channelCount + 1
    }
    private func updateSilentTakes(_ tracks: [Track], at position: Double) {
        let remaining = Set(tracks.map(\.id))
        for track in Array(silentTakes.keys) where !remaining.contains(track) {
            guard var clip = silentTakes.removeValue(forKey: track) else { continue }
            clip.duration = max(0, position - clip.startTime)
            if clip.duration >= 0.01, show?.snapshot.project.id == project { addRecordedClip(clip, track: track) }
            RecordingLaneLayout.shared.remove(clip.id)
            LiveRecordingPreview.shared.takes[clip.id] = nil
        }
        for track in tracks where silentTakes[track.id] == nil {
            let target = target(for: track, position: position)
            silentTakes[track.id] = AudioClip(id: target.id, name: target.name, startTime: position,
                                             duration: 0.01, recordingLane: target.lane)
            LiveRecordingPreview.shared.takes[target.id]?.channels = []
        }
    }
    private func receiveMIDI(device: Int32, status: UInt8, number: UInt8, value: UInt8, timestamp: Double) {
        guard recording, timestamp >= midiStartTime, let show else { return }
        let position = recordingPosition(at: timestamp)
        let slots = AudioDeviceSettings.shared.midiSlots
        for track in show.current?.tracks ?? [] {
            guard midiTakes[track.id] != nil, track.acceptsMIDI(status: status), let slot = track.midiInput,
                  slots.indices.contains(slot - 1), slots[slot - 1] == device else { continue }
            midiTakes[track.id]?.receive(source: device, status: status, number: number, value: value, position: position)
        }
    }
    private func addRecordedClip(_ clip: AudioClip, track id: UUID) {
        guard let show, let track = show.current?.tracks.first(where: { $0.id == id }) else { return }
        var clip = clip
        clip.recordingLane = TrackLanes(track: track).recordingLane(start: clip.startTime, duration: clip.duration, clips: track.clips)
        show.addRecordedClip(clip, track: id)
    }
    private func accept(_ items: [CapturedItem], message: String?, project recordedProject: UUID?) {
        if let show, show.snapshot.project.id == recordedProject {
            for item in items {
                let ids = audioPassIDs.removeValue(forKey: item.clip.id) ?? [item.clip.id]
                if let cycle = recordingCycle, item.clip.startTime < cycle.range.upperBound {
                    var index = 0
                    while true {
                        let segment = cycle.segment(start: item.clip.startTime, index: index)
                        let remaining = item.clip.duration-segment.offset
                        guard remaining > 0.000001 else { break }
                        var clip = item.clip
                        clip.id = index < ids.count ? ids[index] : UUID()
                        clip.startTime = segment.start
                        clip.duration = min(remaining,segment.limit)
                        clip.sourceOffset += segment.offset
                        addRecordedClip(clip, track: item.track)
                        index += 1
                    }
                } else { addRecordedClip(item.clip, track: item.track) }
                for id in ids {
                    RecordingLaneLayout.shared.remove(id); LiveRecordingPreview.shared.takes[id] = nil
                }
                pendingTakes.remove(item.clip.id)
                if show.current?.tracks.first(where: { $0.id == item.track })?.clips.contains(where: { $0.id == item.clip.id }) != true {
                    error = show.message
                }
            }
        }
        if let message { error = message }
    }
    func cancelCountIn() {
        pendingCountIn = nil
        if countingIn { countingIn = false }
        (projectAudio ?? StemAudioPlayback.shared).cancelRecordingCountIn()
    }

    private func countIn(_ meter: TimelineTempoSection, song: Song) async throws -> UInt64? {
        let id = UUID()
        pendingCountIn = id
        show?.resetTapTempo()
        countingIn = true
        defer { if pendingCountIn == id { pendingCountIn = nil; countingIn = false } }
        let audio = projectAudio ?? StemAudioPlayback.shared
        let schedule = try await audio.scheduleRecordingCountIn(meter, song: song)
        guard pendingCountIn == id else { audio.cancelRecordingCountIn(); return nil }
        let now = mach_absolute_time()
        let remaining = schedule.host > now ? AVAudioTime.seconds(forHostTime: schedule.host - now) : 0
        try await Task.sleep(nanoseconds: UInt64(max(0, remaining - schedule.lead) * 1_000_000_000))
        return pendingCountIn == id ? schedule.host : nil
    }

    static let stopPlaybackOnDisarmKey = "jaras.record.stopPlaybackOnDisarm"
    /// Click bar before recording from the start of the grid. On by default.
    static let countInKey = "jaras.record.countIn"
    static var countsIn: Bool { UserDefaults.standard.object(forKey: countInKey) as? Bool ?? true }

    func toggle(show: ShowController) {
        if countingIn { cancelCountIn(); return }
        if recording {
            finish()
            if UserDefaults.standard.bool(forKey: Self.stopPlaybackOnDisarmKey) {
                show.send(.stop)
            }
            return
        }
        guard !busy, show.canControl(), let directory, project == show.snapshot.project.id else { return }
        let tracks = show.current?.tracks.filter { $0.kind == .standard && armed.contains($0.id) } ?? []
        let audioTracks = tracks.filter { $0.recordingMode != .midi }
        let checksDestination = audioTracks.contains { $0.recordsOutput || hasRecordingInput($0) }
        let transport = show.snapshot.transport
        let countMeter = Self.countsIn && !transport.playing && !transport.subPlay.playing &&
            (transport.editPosition ?? transport.position) <= 0.000001 ? show.current?.tempoSection(at: 0) : nil
        let songID = transport.songId
        let sessionID = show.projectSessionID
        let recordingProject = show.snapshot.project.id
        func requestStillCurrent() -> Bool {
            project == recordingProject && show.projectSessionID == sessionID && show.snapshot.transport.songId == songID &&
                (!transport.playing || show.snapshot.transport.playing) && show.canControl()
        }
        recordingCycle = RecordingCycle(loop: transport.loop)
        if let cycle = recordingCycle {
            let cursor = transport.playing ? transport.position : transport.editPosition ?? transport.position
            if cursor >= cycle.range.upperBound {
                show.seekForRecording(cycle.range.lowerBound)
                if !transport.playing { show.send(.editSeek, value: cycle.range.lowerBound) }
            }
        }
        capturePass = 0; audioPassIDs.removeAll()
        busy = true; self.show = show; error = ""; previewSession = UUID()
        Task {
            do {
                if checksDestination {
                    let destination = directory.appendingPathComponent("Stems", isDirectory: true)
                    let available = await Task.detached(priority: .userInitiated) {
                        AudioDestinationSpace.availableBytes(at: destination)
                    }.value
                    guard requestStillCurrent(),
                          AudioDestinationSpace.confirm(at: destination, availableBytes: available) else {
                        busy = false
                        return
                    }
                }
                let audio = projectAudio ?? StemAudioPlayback.shared
                audio.setRecordingItemTracks(Set(tracks.map(\.id)))
                if !audioTracks.isEmpty { try await startAudioCapture(tracks: audioTracks) }
                guard requestStillCurrent() else { abortCapturePreparation(); busy = false; return }
                if !show.isPlaying { try await show.prepareRecordingPlayback() }
                if show.snapshot.transport.playing { show.tick() }
                guard requestStillCurrent() else {
                    abortCapturePreparation(); busy = false; return
                }
                let startTransport = show.snapshot.transport
                // The capture writer can yield while being prepared. Use the
                // loop bounds and transport sample that are active at punch-in.
                recordingCycle = RecordingCycle(loop: startTransport.loop)
                startPosition = startTransport.playing ? startTransport.position : startTransport.editPosition ?? startTransport.position
                recordingSong = startTransport.songId
                @MainActor func prepareItems() {
                    updateMIDITargets(tracks.filter { $0.recordingMode == .midi }, position: startPosition)
                    updateSilentTakes(audioTracks.filter { !$0.recordsOutput && !hasRecordingInput($0) }, at: startPosition)
                }
                // With Play already running, tie the input gate to the same
                // sample that supplied the timeline position. With count-in,
                // prepare the items before scheduling its first click.
                let punchInTime = startTransport.playing ? show.timelinePlaybackSampleTime : nil
                if punchInTime == nil { prepareItems() }
                var recordingHost = punchInTime.map { AVAudioTime.hostTime(forSeconds: $0) } ?? 0
                if let countMeter, let countSong = show.current, !show.isPlaying, show.snapshot.transport.songId == songID,
                   startPosition <= 0.000001 {
                    guard let host = try await countIn(countMeter, song: countSong), requestStillCurrent(),
                          (show.snapshot.transport.editPosition ?? show.snapshot.transport.position) == startPosition,
                          !show.isPlaying else { abortCapturePreparation(); busy = false; return }
                    recordingHost = host
                }
                let now = mach_absolute_time()
                let delay = recordingHost > now ? AVAudioTime.seconds(forHostTime: recordingHost - now) : 0
                midiStartTime = punchInTime ?? (ProcessInfo.processInfo.systemUptime + delay)
                lastPosition = startPosition; lastTime = midiStartTime
                lastPlaybackAdvance = show.timelinePlaybackAdvance
                lastJumpSerial = startTransport.sectionJumpSerial
                lastRepeatWrapSerial = startTransport.repeatWrapSerial ?? 0
                if let writer {
                    anchorCaptureWriter(writer, at: startPosition)
                    writer.start(atHostTime: recordingHost)
                }
                for output in outputWriters.values {
                    anchorCaptureWriter(output, at: startPosition)
                    output.start(atHostTime: recordingHost)
                }
                if punchInTime != nil { prepareItems() }
                recording = true
                if !show.snapshot.transport.playing {
                    if recordingHost != 0 {
                        audio.recordingLaunchHost = recordingHost
                        show.startRecordingPlayback(at: midiStartTime)
                        audio.recordingLaunchHost = nil
                    } else { show.send(.play) }
                }
                busy = false
                reconcileArming()
            } catch {
                abortCapturePreparation()
                busy = false
                self.error = error.localizedDescription
            }
        }
    }
    private func abortCapturePreparation() {
        cancelCountIn()
        let audio = projectAudio ?? StemAudioPlayback.shared
        for (id, output) in outputWriters {
            audio.detachOutputCapture(id)
            output.ring.endCapture(); output.finish(start: startPosition) { _, _ in }
        }
        outputWriters.removeAll()
        if let writer { writer.ring.endCapture(); writer.finish(start: startPosition) { _, _ in } }
        writer = nil
        audio.setRecordingItemTracks([])
        activeTargets.removeAll()
        midiTakes.removeAll()
        silentTakes.removeAll()
        LiveRecordingPreview.shared.takes = [:]
        RecordingLaneLayout.shared.clear()
        previewSession = UUID()
    }
    private func startAudioCapture(tracks: [Track]) async throws {
        let inputs = tracks.filter { !$0.recordsOutput && hasRecordingInput($0) }
        if !inputs.isEmpty { try await startInputAudioCapture(tracks: inputs) }
        for track in tracks where track.recordsOutput && outputWriters[track.id] == nil { try await startOutputCapture(track) }
    }
    private func anchorCaptureWriter(_ writer: CaptureWriter, at position: Double) {
        for id in writer.setInitialPosition(position) {
            RecordingLaneLayout.shared.update(id, start: position)
            LiveRecordingPreview.shared.takes[id]?.start = position
        }
    }
    private func startOutputCapture(_ track: Track) async throws {
        guard let show, let directory else { return }
        let audio = projectAudio ?? StemAudioPlayback.shared
        let position = show.snapshot.transport.playing ? show.snapshot.transport.position : show.snapshot.transport.editPosition ?? show.snapshot.transport.position
        var target = target(for: track, position: position)
        target.input = OutputPatch(firstChannel: 1, channelCount: 2)
        // The tap already contains track FX and, when requested, track controls.
        target.postFX = false; target.effects = nil
        target.postFader = !track.receivesMain && track.recordingPostFX == false && track.recordingPostFader != false
        let format = audio.outputCaptureFormat
        let ring = JarasCaptureRing(channels: 2, capacity: UInt(format.sampleRate * 8))
        let captureTarget = target
        let requestedProject = project, wasRecording = recording
        let output = try await Task.detached(priority: .userInitiated) { try CaptureWriter(targets: [captureTarget], directory: directory, format: format, ring: ring) }.value
        guard project == requestedProject, show.snapshot.project.id == requestedProject, !wasRecording || recording else {
            output.finish(start: position) { _, _ in }
            throw ProjectError.invalid("The destination project is no longer available.")
        }
        anchorCaptureWriter(output, at: position)
        let session = previewSession
        output.takePreview = { [weak self] durations, waveforms in
            Task { @MainActor in
                guard let self, self.previewSession == session else { return }
                for (id, duration) in durations {
                    self.updateAudioPreview(id, duration: duration, waveform: waveforms[id])
                }
            }
        }
        // Initial takes start together after every writer and tap is ready.
        ring.endCapture()
        if recording { output.start() }
        do {
            _ = try audio.attachOutputCapture(track.id, postFX: track.recordingPostFX != false,
                                             postFader: track.recordingPostFader != false, main: track.receivesMain, ring: ring)
            outputWriters[track.id] = output
        } catch {
            audio.detachOutputCapture(track.id)
            output.finish(start: position) { _, _ in }
            throw error
        }
    }
    private func startInputAudioCapture(tracks: [Track]) async throws {
        guard let show, let directory, !tracks.isEmpty else { return }
        let requestedProject = project, wasRecording = recording
        let permission: AVAuthorizationStatus = AudioDeviceSettings.shared.usesSystemLoopback ? .authorized : AVCaptureDevice.authorizationStatus(for: .audio)
        let allowed = permission == .authorized ? true : permission == .notDetermined ? await AVCaptureDevice.requestAccess(for: .audio) : false
        guard allowed else { throw ProjectError.invalid("Allow microphone access in System Settings to record audio.") }
        guard inputChannels > 0 else { throw ProjectError.invalid("Choose an audio input device in Settings.") }
        try configureInput(allowCaptureSetup: true)
        let requestedInputUID = AudioDeviceSettings.shared.inputUID
        let requestedInputDevice = configuredInput
        let format = try captureFormat()
        guard format.channelCount > 0 && format.sampleRate > 0 else { throw ProjectError.invalid("No audio input is available.") }
        let position = show.snapshot.transport.playing ? show.snapshot.transport.position : show.snapshot.transport.editPosition ?? show.snapshot.transport.position
        let targets = tracks.map { target(for: $0, position: position) }
        let ring = captureRing ?? JarasCaptureRing(channels: UInt(format.channelCount), capacity: UInt(format.sampleRate * 8))
        ring.endCapture()
        do {
            let writer = try await Task.detached(priority: .userInitiated) { try CaptureWriter(targets: targets, directory: directory, format: format, ring: ring) }.value
            do {
                guard project == requestedProject, project == show.snapshot.project.id, show.canControl(), !wasRecording || recording else {
                    throw ProjectError.invalid("The destination project is no longer available.")
                }
                // Creating files yields to the main actor. The selected input or
                // its format may have changed before the writer is ready.
                try requireConfiguredInput(expectedUID: requestedInputUID, expectedDevice: requestedInputDevice)
                guard format.isEqual(try captureFormat()) else {
                    throw ProjectError.invalid(JarasLocalization.string("The audio input changed while preparing the recording. Start recording again."))
                }
            } catch {
                writer.finish(start: position) { _, _ in }
                throw error
            }
            let actualPosition = show.snapshot.transport.playing ? show.snapshot.transport.position : show.snapshot.transport.editPosition ?? show.snapshot.transport.position
            self.writer = writer
            activeTargets = Dictionary(uniqueKeysWithValues: targets.map { ($0.track, $0) })
            anchorCaptureWriter(writer, at: actualPosition)
            let session = previewSession
            writer.takePreview = { [weak self] durations, waveforms in
                Task { @MainActor in
                    guard let self, self.previewSession == session else { return }
                    for (id, duration) in durations {
                        self.updateAudioPreview(id, duration: duration, waveform: waveforms[id])
                    }
                }
            }
            if wasRecording { writer.start() }
            if captureRing == nil {
                captureRing = ring
                rebuildInputTap()
            }
            do { try startInputEngine() }
            catch {
                releaseInput(); self.writer = nil; activeTargets = [:]
                writer.finish(start: actualPosition) { _, _ in }
                throw error
            }
        } catch {
            for target in targets {
                RecordingLaneLayout.shared.remove(target.id); LiveRecordingPreview.shared.takes[target.id] = nil
            }
            throw error
        }
    }
    private var recordingGains: [UUID: Float] = [:]
    private var outputRecordingGains: [UUID: Float] = [:]
    func observe(_ snapshot: ShowSnapshot, playbackAdvance: Double) {
        if countingIn && (snapshot.transport.playing || snapshot.transport.subPlay.playing) { cancelCountIn() }
        // Playback samples carry no arming changes. With no configured REC
        // tracks or capture resources, there is nothing to reconcile or stop.
        // Automatic REC still takes the normal path while it is deselected.
        if !recording, !busy, !armState.hasConfiguredTracks, armed.isEmpty,
           captureRing == nil, monitorConfig.isEmpty, !tapInstalled, !inputEngineRunning,
           !(projectAudio ?? StemAudioPlayback.shared).hasInstrumentMonitoring,
           !((show?.current?.tracks.contains { $0.inputMonitoring == true }) ?? false) {
            if !(projectAudio ?? StemAudioPlayback.shared).armedMIDIRecordingTracks.isEmpty {
                (projectAudio ?? StemAudioPlayback.shared).armedMIDIRecordingTracks = []
            }
            return
        }
        let validTracks = Set(snapshot.project.songs.flatMap(\.tracks).filter { $0.kind == .standard }.map(\.id))
        var retained = armState; retained.retain(validTracks)
        if retained != armState { armState = retained; microphoneTracks.formIntersection(validTracks); reconcileArming() }
        guard recording else { reconcileArming(); releaseInputIfIdle(); return }
        guard !rollingTakes else { return }
        guard snapshot.transport.songId == recordingSong else { finish(); return }
        guard snapshot.transport.playing else { finish(); return }
        let now = ProcessInfo.processInfo.systemUptime
        let advance = max(0, playbackAdvance - lastPlaybackAdvance)
        let expected = lastPosition + advance
        var deviation = abs(snapshot.transport.position-expected)
        let repeatSerial = snapshot.transport.repeatWrapSerial ?? 0
        if let cycle = recordingCycle {
            guard snapshot.transport.loop.enabled,
                  snapshot.transport.loop.start == cycle.range.lowerBound,
                  snapshot.transport.loop.end == cycle.range.upperBound else { finish(); return }
            let repeats = repeatSerial &- lastRepeatWrapSerial
            let jumps = (snapshot.transport.sectionJumpSerial ?? 0) &- (lastJumpSerial ?? 0)
            let wrapped = repeats > 0 && repeats == jumps
            deviation = cycle.transportDeviation(from: lastPosition, to: snapshot.transport.position, advance: advance, wrapped: wrapped)
        }
        if deviation > 0.2 {
            NSLog("CatLive recording discontinuity position=%.6f previous=%.6f advance=%.6f expected=%.6f deviation=%.6f loop=%@ captureCycle=%@ jump=%@",
                  snapshot.transport.position, lastPosition, playbackAdvance - lastPlaybackAdvance, expected, deviation,
                  String(describing: snapshot.transport.loop), String(describing: recordingCycle?.range),
                  String(describing: snapshot.transport.sectionJumpSerial))
            finish(); error = "Recording stopped at the timeline jump. The take has been preserved."
        }
        lastTime = now; lastPosition = snapshot.transport.position
        lastPlaybackAdvance = playbackAdvance
        lastJumpSerial = snapshot.transport.sectionJumpSerial
        lastRepeatWrapSerial = repeatSerial
        guard recording else { return }
        let capturePosition = recordingCycle == nil ? snapshot.transport.position : recordingPosition(at: now)
        if let song = snapshot.project.songs.first(where: { $0.id == recordingSong }) {
            let gains = Dictionary(uniqueKeysWithValues: song.tracks.filter { activeTargets[$0.id] != nil }.map { ($0.id, Float($0.volume)) })
            if gains != recordingGains { recordingGains = gains; writer?.updateGains(gains) }
            let outputGains = Dictionary(uniqueKeysWithValues: song.tracks.filter { outputWriters[$0.id] != nil }.map { ($0.id, Float($0.volume)) })
            if outputGains != outputRecordingGains {
                outputRecordingGains = outputGains
                for output in outputWriters.values { output.updateGains(outputGains) }
            }
        }
        for take in midiTakes.values {
            let duration = max(0.01, capturePosition - take.startTime)
            RecordingLaneLayout.shared.update(take.id, duration: duration)
            LiveRecordingPreview.shared.takes[take.id] = RecordingPreviewTake(start: take.startTime, duration: duration,
                channels: [], midiHistory: take.previewHistory, heldNotes: take.previewHeld)
        }
        for take in silentTakes.values {
            let duration = max(0.01, capturePosition - take.startTime)
            RecordingLaneLayout.shared.update(take.id, duration: duration)
            LiveRecordingPreview.shared.takes[take.id]?.duration = duration
        }
    }
    func finishAndWait() async {
        cancelCountIn()
        while busy {
            do { try await Task.sleep(nanoseconds: 20_000_000) }
            catch { return }
        }
        guard !Task.isCancelled else { return }
        finish()
        while busy {
            do { try await Task.sleep(nanoseconds: 20_000_000) }
            catch { return }
        }
    }
    func finish() {
        if countingIn { cancelCountIn(); return }
        guard recording else { return }
        cancelCountIn()
        let now = ProcessInfo.processInfo.systemUptime
        let end = recordingCycle == nil ? lastPosition + max(0, now - lastTime) : recordingPosition(at: now)
        recording = false; busy = true
        for track in Array(midiTakes.keys) { finishMIDITake(track, at: end) }
        updateSilentTakes([], at: end)
        var writers = Array(outputWriters.values)
        for id in outputWriters.keys { (projectAudio ?? StemAudioPlayback.shared).detachOutputCapture(id) }
        outputWriters.removeAll()
        if let writer { writers.append(writer) }; self.writer = nil
        for writer in writers { writer.ring.endCapture() }
        (projectAudio ?? StemAudioPlayback.shared).setRecordingItemTracks([])
        guard !writers.isEmpty else { finishCleanup(); return }
        let recordedProject = project
        pendingWriterFinishes = writers.count
        for writer in writers {
            writer.ring.endCapture()
            writer.finish(start: startPosition) { [weak self] items, message in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.accept(items, message: message, project: recordedProject)
                    self.pendingWriterFinishes -= 1
                    if self.pendingWriterFinishes == 0 { self.finishCleanup() }
                    if let message { self.error = message }
                }
            }
        }
    }
    private var pendingWriterFinishes = 0
    private func finishCleanup() {
        (projectAudio ?? StemAudioPlayback.shared).recordingDidFinish()
        recordingCycle = nil; audioPassIDs.removeAll()
        activeTargets = [:]; pendingTakes = []
        previewSession = UUID(); LiveRecordingPreview.shared.takes = [:]; RecordingLaneLayout.shared.clear()
        busy = false; reconcileArming(); releaseInputIfIdle()
    }
    private func releaseInputIfIdle() {
        guard !recording, !busy, monitorConfig.isEmpty else { return }
        releaseInput()
    }
    private func releaseInput() {
        #if os(iOS)
        if AudioDeviceSettings.shared.localSessionReconfiguring {
            // A route callback cannot synchronously stop another RemoteIO
            // engine either. Preserve the tap/rings until its stop finishes.
            captureRing?.endCapture()
            if mobileCaptureStop == nil, captureRing != nil || tapInstalled || !monitorConfig.isEmpty {
                let hardware = mobileInput
                mobileCaptureStop = MobileAudioHardwareStop { hardware.stop() }
            }
            return
        }
        #endif
        guard captureRing != nil || tapInstalled || !monitorConfig.isEmpty || inputEngineRunning else { return }
        #if os(iOS)
        mobileInput.stop()
        #else
        if #available(macOS 14.2, *), let capture = systemCapture as? MacSystemLoopback {
            capture.stop(); try? capture.setCapture(nil)
        }
        systemCapture = nil
        desktopInput.stop()
        #endif
        finishInputRelease()
    }
    private func finishInputRelease() {
        for config in monitorConfig { (projectAudio ?? StemAudioPlayback.shared).setInputMonitor(config.track, source: nil) }
        monitorConfig = []; monitorRings = []
        captureRing?.endCapture()
        #if os(iOS)
        mobileInput.setCapture(nil); tapInstalled = false
        #else
        desktopInput.setCapture(nil); tapInstalled = false
        #endif
        captureRing = nil
    }
}

@MainActor struct StopPlaybackOnRecordDisarm: View {
    @AppStorage(TrackRecording.stopPlaybackOnDisarmKey) private var stopPlayback = false

    var body: some View {
        Toggle("Stop playback when disarming REC", isOn: $stopPlayback)
    }
}

@MainActor struct RecordCountInToggle: View {
    @AppStorage(TrackRecording.countInKey) private var countIn = true

    var body: some View {
        Toggle("Count-in before recording", isOn: $countIn)
    }
}

struct TrackInputMonitorButton: View {
    @Environment(\.trackRowButtonSurface) private var rowSurface
    let show: ShowController
    let track: Track
    var width: CGFloat = 22
    var height: CGFloat = 21
    var fillsRow = false
    var fontSize: CGFloat = 10

    var body: some View {
        let enabled = !track.receivesMain && track.inputMonitoring == true
        Button {
            show.setInputMonitoring(track.id, enabled: !enabled)
        } label: {
            Text(verbatim: "I").font(.jarasSystem(size: fontSize, weight: .semibold))
                .foregroundStyle(enabled ? Color.black : Color.white)
                .frame(width: width, height: fillsRow ? nil : height)
                .frame(maxHeight: fillsRow ? .infinity : nil)
                .background(enabled ? JarasTheme.green : (rowSurface ?? TrackMixerButtonAppearance.trackControl),
                            in: RoundedRectangle(cornerRadius: TrackMixerButtonAppearance.radius))
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
            .disabled(track.receivesMain)
            .accessibilityLabel("Input monitoring")
            .accessibilityValue(enabled ? "On" : "Off")
    }
}

struct TrackRecordButton: View {
    let show: ShowController
    let track: Track
    var touchHeight: CGFloat = 28
    var touchWidth: CGFloat = 28
    let fillsRow: Bool
    private let compactSize: CGSize?
    private let recorder: TrackRecording
    @ObservedObject private var indicator: TrackArmIndicator
    @State private var editingMode = false
    @MainActor init(show: ShowController, track: Track, touchHeight: CGFloat = 28, touchWidth: CGFloat = 28,
                    fillsRow: Bool = false, compactSize: CGSize? = nil) {
        self.show = show
        self.track = track
        self.touchHeight = touchHeight
        self.touchWidth = touchWidth
        self.fillsRow = fillsRow
        self.compactSize = compactSize
        let recorder = TrackRecording.shared
        self.recorder = recorder
        _indicator = ObservedObject(wrappedValue: recorder.indicator(for: track.id))
    }
    private func toggleArm(automatic: Bool) {
        let targets = show.mixerControlTargets(track.id).filter { $0.kind == .standard }
        let requiresInput = targets.contains { $0.recordingMode != .midi && $0.fx?.hasNativeMIDIInstrument != true && $0.fx?.instrumentKeys.isEmpty != false && !($0.fx?.externalPlugins?.contains { $0.category.contains("Instrument") } ?? false) }
        recorder.setMode(recorder.armState.mode(for: track.id).afterRecordClick(automatic: automatic), tracks: Set(targets.map(\.id)), requiresAudioInput: requiresInput)
    }
    var body: some View {
        let width = compactSize?.width ?? 22
        let height = compactSize?.height ?? min(21, touchHeight)
        let fontScale = (compactSize?.height ?? 22) / 22
        Button {
            #if os(macOS)
            toggleArm(automatic: NSApp.currentEvent?.modifierFlags.contains(.shift) == true)
            #else
            toggleArm(automatic: false)
            #endif
        } label: {
            Group {
                if indicator.state.mode == .automatic {
                    Text(verbatim: "A").font(.jarasSystem(size: 11 * fontScale, weight: .bold))
                } else { Image(systemName: "record.circle") }
            }.frame(width: width, height: height)
        }.buttonStyle(RecordingButtonStyle(active: indicator.state.active, width: width, fontSize: 10 * fontScale, fillsRow: fillsRow))
        #if os(macOS)
        .background(TrackControlSelectionExclusion())
        .immediateRightClick { editingMode = true }
        #else
        .frame(minWidth: touchWidth, minHeight: touchHeight).contentShape(Rectangle())
        .overlay {
            IpadTapHoldTouchSurface(tap: { toggleArm(automatic: false) }, hold: { editingMode = true },
                                    shiftTap: { toggleArm(automatic: true) })
        }
        #endif
        .onChange(of: track.id) { _ in editingMode = false }
        .popover(isPresented: $editingMode) {
            TrackRecordingSettings(show: show, trackID: track.id)
        }
        .accessibilityLabel("Arm track for recording")
        .accessibilityValue(Text(indicator.state.mode == .automatic ? "Automatic record arm" : indicator.state.active ? "Armed" : "Off"))
        .accessibilityAction(named: Text("Recording mode")) { editingMode = true }
        .jarasHelp("Record arm: click to arm or disarm, Shift-click for Automatic")
    }
}

/// Both track REC and the native transport configure these same persisted
/// track properties. Observing ShowController keeps every picker current.
struct TrackRecordingSettings: View {
    @ObservedObject var show: ShowController
    let trackID: UUID
    @ObservedObject private var recorder = TrackRecording.shared
    var body: some View {
        if let track = show.current?.tracks.first(where: { $0.id == trackID }) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Recording mode").font(.jarasHeadline)
                Picker("Recording mode", selection: Binding(get: { track.recordingMode.rawValue }, set: { show.setRecordingChannels(track.id, channel: $0) })) {
                    Text("Mono").tag(1)
                    Text("Stereo").tag(2)
                    if track.role.rawValue != "vinhetas" && !track.receivesMain { Text("MIDI").tag(0) }
                }.pickerStyle(.segmented).labelsHidden().disabled(recorder.recording || recorder.busy)
                #if os(macOS)
                // Keep the popover's size and anchor stable when switching to
                // MIDI. Audio settings remain visible but unavailable there.
                let showsAudioSettings = true
                #else
                let showsAudioSettings = track.recordingMode != .midi
                #endif
                if showsAudioSettings {
                    Group {
                        Picker("Recording signal", selection: Binding(get: { track.recordsOutput }, set: { show.setRecordingStage(track.id, output: $0) })) {
                            Text("Input").tag(false); Text(track.receivesMain ? "Main" : "Output").tag(true)
                        }.pickerStyle(.segmented).disabled(track.receivesMain || track.role.rawValue == "vinhetas" || recorder.recording || recorder.busy)
                        Picker("Format", selection: Binding(get: { track.recordingFormat ?? "" }, set: {
                            show.setRecordingFormat(track.id, format: $0.isEmpty ? nil : $0)
                        })) {
                            Text(verbatim: "Default - " + MediaProcessingFormat.load("record").recordingDisplayName).tag("")
                            Text(verbatim: "WAV · 24-bit PCM").tag("wav")
                            Text(verbatim: "WAV · 32-bit float").tag("wav32")
                            Text(verbatim: "MP3 · \(MediaProcessingFormat.load("record").bitrate) kbps").tag("mp3")
                        }.disabled(recorder.recording || recorder.busy)
                        Picker("Recording level", selection: Binding(get: { track.receivesMain || (track.recordsOutput && track.recordingPostFader != false) }, set: { show.setRecordingStage(track.id, postFader: $0) })) {
                            Text("Pre-fader").tag(false)
                            Text("Post-fader").tag(true)
                        }.pickerStyle(.segmented).disabled(track.receivesMain || !track.recordsOutput || recorder.recording || recorder.busy)
                        Picker("Recording effects", selection: Binding(get: { track.receivesMain || (track.recordsOutput && track.recordingPostFX != false) }, set: { show.setRecordingStage(track.id, postFX: $0) })) {
                            Text("Pre-FX").tag(false)
                            Text("Post-FX").tag(true)
                        }.pickerStyle(.segmented).disabled(track.receivesMain || !track.recordsOutput || recorder.recording || recorder.busy)
                    }.disabled(track.recordingMode == .midi)
                }
                if track.role.rawValue != "vinhetas" {
                    Picker("Input monitoring", selection: Binding(get: { !track.receivesMain && track.monitorsRecording }, set: { show.setRecordingMonitoring(track.id, enabled: $0) })) {
                        Text(verbatim: "Monitor On").tag(true)
                        Text(verbatim: "Monitor Off").tag(false)
                    }.pickerStyle(.segmented).labelsHidden().disabled(track.receivesMain)
                }
            }.padding(16)
            #if os(macOS)
            .frame(minWidth: 360)
            #endif

        }
    }
}
/// Recording and track arming use a steady active colour.
struct RecordingButtonStyle: ButtonStyle {
    @Environment(\.trackRowButtonSurface) private var rowSurface
    let active: Bool
    var width: CGFloat = 22
    var height: CGFloat = 21
    var fontSize: CGFloat = 10
    var cornerRadius: CGFloat = 3
    var transport = false
    var idleTransportBackground = JarasTheme.yellow
    var idleTransportForeground = Color.black
    var fillsRow = false
    private let red = Color(red: 1, green: 0.12, blue: 0.12)
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.jarasSystem(size: fontSize, weight: .semibold))
            .lineLimit(1).minimumScaleFactor(0.75)
            .frame(width: width, height: fillsRow ? nil : height)
            .frame(maxHeight: fillsRow ? .infinity : nil)
            .foregroundStyle(active ? Color.black : transport ? idleTransportForeground : Color.red)
            .background {
                if transport {
                    TransportControlSurface(radius: cornerRadius,
                        fill: (active ? JarasTheme.liveOffRed : idleTransportBackground).opacity(configuration.isPressed ? 0.85 : 1), glass: false)
                } else {
                    active ? red.opacity(configuration.isPressed ? 0.75 : 1) :
                        (configuration.isPressed ? Color(hex: 0x282828) : (rowSurface ?? TrackMixerButtonAppearance.trackControl))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
            .contentShape(Rectangle())
            .transaction { $0.animation = nil }
    }
}

struct TransportRecordButton: View {
    let show: ShowController
    var width = TransportControlMetrics.playbackWidth
    @ObservedObject private var recorder = TrackRecording.shared
    var body: some View {
        let idleBackground = Color(hex: 0x454545)
        let idleForeground = Color.white
        Button { recorder.toggle(show: show) } label: {
            Label {
                Text("REC")
            } icon: {
                TransportControlIcon(name: "record", size: 13, color: recorder.recording || recorder.countingIn ? nil : JarasTheme.liveOffRed)
            }
        }.buttonStyle(RecordingButtonStyle(active: recorder.recording || recorder.countingIn, width: width,
            height: TransportControlMetrics.playbackHeight, fontSize: TransportControlMetrics.font, cornerRadius: 6,
            transport: true, idleTransportBackground: idleBackground, idleTransportForeground: idleForeground))
            .disabled(recorder.busy && !recorder.countingIn).jarasHelp("Record armed tracks").accessibilityLabel("Record")
    }
}
