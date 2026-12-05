// Opt-in hardware benchmark using a saved project and its original media.
import AVFoundation
import Foundation
import Darwin

setbuf(stdout, nil)
func footprint() -> UInt64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? info.phys_footprint : 0
}
@MainActor func run() async throws {
    let env = ProcessInfo.processInfo.environment
    guard let path = env["CATLIVE_STRESS_PROJECT"] ?? env["CATLIVE_STRESS_PROJECT_JSON"] else {
        fatalError("Set CATLIVE_STRESS_PROJECT to a saved .jl file")
    }
    let document = URL(fileURLWithPath: path)
    let folder = env["CATLIVE_STRESS_MEDIA_DIRECTORY"].map { URL(fileURLWithPath: $0) } ?? document.deletingLastPathComponent()
    let project = try ProjectDocumentCodec.decode(Data(contentsOf: document))
    guard let song = project.songs.first else { fatalError("The project must contain a song") }
    let position = Double(env["CATLIVE_STRESS_START_SECONDS"] ?? "0") ?? 0
    let seconds = max(5, min(120, Double(env["CATLIVE_STRESS_SECONDS"] ?? "20") ?? 20))
    let loopSeconds = max(0, Double(env["CATLIVE_STRESS_LOOP_SECONDS"] ?? "0") ?? 0)
    let baseline = env["CATLIVE_PREPARED_PLAYER_BASELINE"] == "1"
    // The app loads the device catalog asynchronously while its window opens.
    // Bind the selected output before measuring the headless transport.
    AudioDeviceSettings.shared.refresh()
    let engine = AVAudioEngine()
    let audio = StemAudioPlayback(engine: engine, auxiliarySelectedHardware: true)
    audio.setLicenseAllowed(false) // Silence physical output, retaining the graph's actual processing.
    var failures: [String] = []
    audio.onError = { failures.append($0.localizedDescription) }
    try audio.startDeviceSession()
    let opening = ProcessInfo.processInfo.systemUptime
    try await audio.openPreparedProject(directory: folder, project: project)
    print("LARGE_OPEN_MS", (ProcessInfo.processInfo.systemUptime - opening) * 1000)
    var state = ShowSnapshot(project: project, transport: TransportState(playing: false,
        songId: song.id, position: position, queue: QueueState(), loop: LoopState(enabled: loopSeconds > 0, start: position, end: position + loopSeconds),
        subPlay: SubPlayState(playing: false, position: 0)))
    let began = ProcessInfo.processInfo.systemUptime
    try audio.update(state, revision: 1)
    let graph = Mirror(reflecting: audio).children.first { $0.label == "engine" }!.value as! AVAudioEngine
    let master = Mirror(reflecting: audio).children.first { $0.label == "masterBus" }!.value as! AVAudioMixerNode
    let capture = JarasCaptureRing(channels: 2, capacity: 262144)
    capture.beginCapture()
    master.installTap(onBus: 0, bufferSize: 512, format: master.outputFormat(forBus: 0)) { buffer, _ in capture.push(buffer) }
    var samples = [Float](repeating: 0, count: 32768)
    var capturedFrames = 0, nonzeroFrames = 0
    var silentFrames = 0, longestSilence = 0
    var capturedPeak: Float = 0
    var firstObservedSignal: TimeInterval?
    func drainCapture() {
        while true {
            let frames = samples.withUnsafeMutableBufferPointer { capture.readFrames($0.baseAddress!, maximum: 16384) }
            if frames == 0 { return }
            capturedFrames += Int(frames)
            for n in 0..<Int(frames) {
                let level = max(abs(samples[n * 2]), abs(samples[n * 2 + 1]))
                capturedPeak = max(capturedPeak, level)
                if level > 0.000001 {
                    if firstObservedSignal == nil { firstObservedSignal = ProcessInfo.processInfo.systemUptime }
                    nonzeroFrames += 1; silentFrames = 0
                }
                else if nonzeroFrames > 0 {
                    silentFrames += 1; longestSilence = max(longestSilence, silentFrames)
                }
            }
        }
    }
    for track in song.tracks { _ = audio.meter(for: track.id) }
    let idleMilliseconds = min(30_000, max(0, Int(env["CATLIVE_STRESS_PLAY_IDLE_MS"] ?? "250") ?? 250))
    try await Task.sleep(nanoseconds: UInt64(idleMilliseconds) * 1_000_000)
    let players = graph.attachedNodes.filter { $0 is AVAudioPlayerNode }.count
    precondition(baseline || players == 0, "Prepared voices must own no unused legacy player nodes")
    print("LARGE_PREPARED baseline=\(baseline) tracks=\(song.tracks.count) nodes=\(graph.attachedNodes.count) players=\(players) seconds=\(ProcessInfo.processInfo.systemUptime - began) footprint=\(footprint()) pcm=\(JarasPreparedClip.memoryDiagnostics()) failures=\(failures.count)")
    print("LARGE_OUTPUT_BEFORE", audio.bufferedAudioDiagnostics() ?? [:])
    let missedAtStart = JarasPreparedClip.memoryDiagnostics()["missedSourceBlocks"]?.uint64Value ?? 0
    let playRequest = ProcessInfo.processInfo.systemUptime
    if let preparation = try audio.pendingPlaybackPreparation(state, revision: 1) { await preparation.value }
    let start = ProcessInfo.processInfo.systemUptime
    print("LARGE_PLAY_PREPARE_MS", (start - playRequest) * 1000)
    state.transport.playing = true
    try audio.update(state, revision: 1, sampledAt: start)
    print("LARGE_PLAY_START_MS", (ProcessInfo.processInfo.systemUptime - playRequest) * 1000)
    var lastReport = start
    while ProcessInfo.processInfo.systemUptime - start < seconds {
        try await Task.sleep(nanoseconds: 40_000_000)
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - start
        state.transport.position = position + (loopSeconds > 0 ? elapsed.truncatingRemainder(dividingBy: loopSeconds) : elapsed)
        if loopSeconds > 0 { state.transport.sectionJumpSerial = UInt64(elapsed / loopSeconds) }
        let updateBegan = ProcessInfo.processInfo.systemUptime
        try audio.update(state, revision: 1, sampledAt: now)
        let updateMs = (ProcessInfo.processInfo.systemUptime - updateBegan) * 1000
        if updateMs > 30 { print("LARGE_SLOW_UPDATE seconds=\(elapsed) updateMs=\(updateMs) loop=\(state.transport.sectionJumpSerial ?? 0)") }
        drainCapture()
        if now - lastReport >= 5 {
            lastReport = now
            print("LARGE_PLAYING seconds=\(now - start) audible=\(song.tracks.filter { audio.meter(for: $0.id).level > 0.0001 }.count) footprint=\(footprint()) pcm=\(JarasPreparedClip.memoryDiagnostics())")
            print("LARGE_OUTPUT", audio.bufferedAudioDiagnostics() ?? [:])
        }
    }
    let seekTargets = (env["CATLIVE_STRESS_SEEK_SECONDS"] ?? "").split(separator: ",").compactMap { Double($0) }
    var outgoing = (position: position, host: start)
    let seekIO = JarasPreparedClip.memoryDiagnostics()
    var peakDiskLoad = 0.0
    let diskSampler = Task { @MainActor in
        var before = (time: ProcessInfo.processInfo.systemUptime, occupied: JarasAudioDiskOccupiedNanoseconds())
        while !Task.isCancelled {
            try await Task.sleep(nanoseconds: 250_000_000)
            let now = (time: ProcessInfo.processInfo.systemUptime, occupied: JarasAudioDiskOccupiedNanoseconds())
            if now.time > before.time {
                let percent = Double(now.occupied - before.occupied) / 10_000_000 / (now.time - before.time)
                peakDiskLoad = max(peakDiskLoad, min(100, percent))
            }
            before = now
        }
    }
    for target in seekTargets {
        precondition(target.isFinite && target >= 0 && target < song.duration)
        let command = ProcessInfo.processInfo.systemUptime
        audio.advanceMediaPreparationGeneration()
        if let preparation = audio.pendingSeekPreparation(state, revision: 1, position: target) {
            // The real show clock keeps feeding the old position until the destination is ready.
            let ticks = Task { @MainActor in
                while true {
                    try await Task.sleep(nanoseconds: 33_333_333)
                    try Task.checkCancellation()
                    let now = ProcessInfo.processInfo.systemUptime
                    let elapsed = now - outgoing.host
                    state.transport.position = outgoing.position + (loopSeconds > 0 ? elapsed.truncatingRemainder(dividingBy: loopSeconds) : elapsed)
                    try audio.update(state, revision: 1, sampledAt: now)
                }
            }
            await preparation.value
            ticks.cancel()
            do { try await ticks.value } catch is CancellationError {}
            precondition(!preparation.isCancelled && audio.pendingSeekPreparation(state, revision: 1, position: target) == nil,
                         "An outgoing transport tick discarded the prepared seek")
        }
        let ready = ProcessInfo.processInfo.systemUptime
        outgoing = (position: target, host: ready)
        drainCapture()
        let nonzeroBefore = nonzeroFrames
        state.transport.position = target
        try audio.update(state, revision: 1, sampledAt: ready)
        let committed = ProcessInfo.processInfo.systemUptime
        var presentation: Double?
        for _ in 0..<100 {
            try await Task.sleep(nanoseconds: 5_000_000)
            let now = ProcessInfo.processInfo.systemUptime
            state.transport.position = target + now - ready
            try audio.update(state, revision: 1, sampledAt: now)
            drainCapture()
            // The physical output can be several hardware buffers behind preparation.
            // Wait for the new head to actually advance past the requested position.
            if let head = audio.presentationPosition(head: 0, sampledAt: now),
               head > target + 0.001, head <= target + (now - ready) + 0.02 {
                presentation = (now - command) * 1000
                break
            }
        }
        try await Task.sleep(nanoseconds: 150_000_000)
        drainCapture()
        print("LARGE_SEEK target=\(target) prepareMs=\((ready - command) * 1000) commitMs=\((committed - ready) * 1000) presentationMs=\(presentation ?? -1) nonzeroFrames=\(nonzeroFrames - nonzeroBefore)")
        precondition(presentation != nil, "The output clock did not reach the requested position")
    }
    diskSampler.cancel()
    _ = try? await diskSampler.value
    let endIO = JarasPreparedClip.memoryDiagnostics()
    let reads = (endIO["streamReads"]?.int64Value ?? 0) - (seekIO["streamReads"]?.int64Value ?? 0)
    let bytes = (endIO["streamReadBytes"]?.int64Value ?? 0) - (seekIO["streamReadBytes"]?.int64Value ?? 0)
    print("LARGE_SEEK_IO reads=\(reads) bytes=\(bytes) peakPercent=\(peakDiskLoad)")
    print("LARGE_OUTPUT_FINAL", audio.bufferedAudioDiagnostics() ?? [:])
    drainCapture()
    if let firstObservedSignal { print("LARGE_FIRST_CAPTURED_SIGNAL_MS", (firstObservedSignal - playRequest) * 1000) }
    print("LARGE_CAPTURE frames=\(capturedFrames) nonzeroFrames=\(nonzeroFrames) peak=\(capturedPeak) longestSilenceFrames=\(longestSilence)")
    precondition(capturedFrames > 0 && nonzeroFrames > 0, "Moving meters alone do not prove actual output PCM")
    let missedBlocks = (JarasPreparedClip.memoryDiagnostics()["missedSourceBlocks"]?.uint64Value ?? 0) - missedAtStart
    print("LARGE_MISSED_SOURCE_BLOCKS", missedBlocks)
    if env["CATLIVE_STRESS_REQUIRE_HEALTHY"] == "1" {
        precondition(missedBlocks == 0, "Even a single starved stem must be detected while the output stays active")
        let diagnostics = audio.bufferedAudioDiagnostics() ?? [:]
        precondition((diagnostics["underruns"] as? NSNumber)?.intValue == 0, "The output must meet every hardware deadline")
        precondition((diagnostics["renderFailures"] as? NSNumber)?.intValue == 0, "Every graph render must succeed")
        precondition(failures.isEmpty, "Playback must not report source/preparation failures")
    }
    if let first = seekTargets.first, let last = seekTargets.last, first != last {
        audio.advanceMediaPreparationGeneration()
        let superseded = audio.pendingSeekPreparation(state, revision: 1, position: first)
        audio.advanceMediaPreparationGeneration()
        let stopped = audio.pendingSeekPreparation(state, revision: 1, position: last)
        state.transport.playing = false
        try audio.update(state, revision: 1)
        for request in [superseded, stopped].compactMap({ $0 }) {
            await request.value
            precondition(request.isCancelled, "Replacing a seek or stopping must cancel its waiter")
        }
        precondition(audio.presentationPosition(head: 0, sampledAt: ProcessInfo.processInfo.systemUptime) == nil)
    } else {
        state.transport.playing = false
        try audio.update(state, revision: 1)
    }
    audio.stop()
    master.removeTap(onBus: 0)
    print("LARGE_STOPPED footprint=\(footprint()) failures=\(failures)")
    // Exit the isolated benchmark after Stop; do not include disposal of
    // thousands of platform nodes in the measured playback/preparation times.
    exit(0)
}
Task { @MainActor in
    do { try await run(); exit(0) }
    catch { print("LARGE_ERROR", error); exit(1) }
}
dispatchMain()
