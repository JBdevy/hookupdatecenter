import AVFoundation
import AudioToolbox
import Foundation
import Darwin
setbuf(stdout, nil)

func checkBufferedStartup(url: URL, positions: [Double], allowWarmStart: Bool = false, seekIndex: URL? = nil) throws {
    let reference = try AVAudioFile(forReading: url)
    let format = reference.processingFormat
    let engine = AVAudioEngine()
    let sources = positions.map { _ in JarasPreparedClip(format: format) }
    for source in sources {
        engine.attach(source.node)
        engine.connect(source.node, to: engine.mainMixerNode, format: format)
    }
    try engine.enableManualRenderingMode(.realtime, format: format, maximumFrameCount: 512)
    try engine.start()
    defer { sources.forEach { $0.stop() }; engine.stop() }

    let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
    let expected = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
    func pcmBytes() -> UInt64 { JarasPreparedClip.memoryDiagnostics()["pcmBytes"]?.uint64Value ?? 0 }
    let frameBudget = UInt64(format.sampleRate * 1.5)
    var stagedFrames: [UInt64] = []
    let before = JarasPreparedClip.memoryDiagnostics()
    let readsBefore = before["streamReads"]!.uint64Value
    for (position, source) in zip(positions, sources) {
        let first = AVAudioFramePosition(position * format.sampleRate)
        let before = pcmBytes()
        try source.prepare(url, sourceFrame: Double(first), endFrame: Double(reference.length),
                           rate: 1, pitch: 0, loopStart: 0, loopEnd: 0, generation: 0, peakCache: seekIndex)
        let frames = (pcmBytes() - before) / (UInt64(format.channelCount) * UInt64(MemoryLayout<Float>.size))
        precondition((frames > 0 || (allowWarmStart && position == 0)) && frames < frameBudget, "Unexpected PCM read-ahead budget for \(url.pathExtension): \(frames) frames")
        stagedFrames.append(frames)
    }
    let after = JarasPreparedClip.memoryDiagnostics()
    let reads = after["streamReads"]!.uint64Value - readsBefore
    if seekIndex != nil {
        let bytes = after["streamReadBytes"]!.uint64Value - before["streamReadBytes"]!.uint64Value
        print("INDEXED_MP3_PREPARATION positions=\(positions.count) bytes=\(bytes) diskReads=\(reads)")
    }
    precondition(reads > 0, "Compressed playback fell back to the unbuffered reader")
    for (index, source) in sources.enumerated() {
        reference.framePosition = AVAudioFramePosition(positions[index] * format.sampleRate)
        try reference.read(into: expected, frameCount: 512)
        source.start(atHostTime: 0, ramp: false)
        var status: OSStatus = 0
        output.frameLength = 512
        precondition(engine.manualRenderingBlock(512, output.mutableAudioBufferList, &status) == .success && status == 0)
        source.stop()
        var maximumError: Float = 0
        for channel in 0..<Int(format.channelCount) {
            for sample in 0..<512 {
                maximumError = max(maximumError, abs(output.floatChannelData![channel][sample] - expected.floatChannelData![channel][sample]))
            }
        }
        precondition(source.underruns == 0 && maximumError < 0.00001)
        print("COMPRESSED_PREPARED_STARTUP \(url.pathExtension) position=\(positions[index]) stagedFrames=\(stagedFrames[index]) maxError=\(maximumError)")
    }
}
try checkBufferedStartup(url: URL(fileURLWithPath: "Resources/NativeSamples/FX Brazil/SIRENE.mp3"), positions: [0, 2.5])
if let fixtures = ProcessInfo.processInfo.environment["CATLIVE_TEST_COMPRESSED_FIXTURES"] {
    for path in fixtures.split(separator: "\n") {
        try checkBufferedStartup(url: URL(fileURLWithPath: String(path)), positions: [0, 2.5])
    }
}

let directory = FileManager.default.temporaryDirectory.appendingPathComponent("catlive-storage-latency-" + UUID().uuidString)
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: directory) }
do {
    let original = URL(fileURLWithPath: "Resources/NativeSamples/FX Brazil/SIRENE.mp3")
    let media = directory.appendingPathComponent("persisted.mp3")
    let sidecar = directory.appendingPathComponent("persisted.mp3.waveform")
    try FileManager.default.copyItem(at: original, to: media)
    let audio = try AVAudioFile(forReading: media)
    let rate = audio.processingFormat.sampleRate
    let at = Int64(rate * 2)
    var handle: AudioFileID?
    precondition(AudioFileOpenURL(media as CFURL, .readPermission, 0, &handle) == noErr)
    let parser = handle!
    defer { AudioFileClose(parser) }
    var dataOffset: Int64 = 0
    var bytes = UInt32(MemoryLayout<Int64>.size)
    precondition(AudioFileGetProperty(parser, kAudioFilePropertyDataOffset, &bytes, &dataOffset) == noErr)
    var packetTable = AudioFilePacketTableInfo()
    bytes = UInt32(MemoryLayout<AudioFilePacketTableInfo>.size)
    _ = AudioFileGetProperty(parser, kAudioFilePropertyPacketTableInfo, &bytes, &packetTable)
    var frame = AudioFramePacketTranslation(mFrame: at + Int64(packetTable.mPrimingFrames), mPacket: 0, mFrameOffsetInPacket: 0)
    bytes = UInt32(MemoryLayout<AudioFramePacketTranslation>.size)
    precondition(AudioFileGetProperty(parser, kAudioFilePropertyFrameToPacket, &bytes, &frame) == noErr)
    var packet = AudioBytePacketTranslation(mByte: 0, mPacket: frame.mPacket, mByteOffsetInPacket: 0, mFlags: [])
    bytes = UInt32(MemoryLayout<AudioBytePacketTranslation>.size)
    precondition(AudioFileGetProperty(parser, kAudioFilePropertyPacketToByte, &bytes, &packet) == noErr)
    let attrs = try FileManager.default.attributesOfItem(atPath: media.path)
    let size = (attrs[.size] as! NSNumber).uint64Value
    let modified = (attrs[.modificationDate] as! Date).timeIntervalSinceReferenceDate
    var peakData = Data("JARASPK4".utf8)
    func append(_ value: UInt64) {
        var value = value.littleEndian
        withUnsafeBytes(of: &value) { peakData.append(contentsOf: $0) }
    }
    for value in [size, modified.bitPattern, rate.bitPattern, UInt64(audio.length), 0] { append(value) }
    peakData.append(Data(repeating: 0, count: 24))
    append(UInt64(at)); append(UInt64(dataOffset + packet.mByte))
    peakData.append(contentsOf: "JARSEEK1".utf8); append(1)
    try peakData.write(to: sidecar)
    let stats = { JarasPreparedClip.memoryDiagnostics() }
    let loaded = stats()["persistedSeekIndexes"]!.uint64Value
    let used = stats()["indexedSeeks"]!.uint64Value
    let windowSeeks = stats()["mp3WindowSeeks"]!.uint64Value
    try checkBufferedStartup(url: media, positions: [2.5], seekIndex: sidecar)
    precondition(stats()["persistedSeekIndexes"]!.uint64Value == loaded + 1)
    precondition(stats()["indexedSeeks"]!.uint64Value > used)
    precondition(stats()["mp3WindowSeeks"]!.uint64Value > windowSeeks)
    print("PERSISTED_PEAK_INDEX_LOADED_ON_FRESH_DECODER_OK")
    let fullIndex = JarasPreparedMediaReservation.buildSeekIndex(for: media, frames: audio.length, sampleRate: rate,
                                                                 cancelled: { false })!
    peakData.removeLast(32)
    peakData.append(fullIndex)
    peakData.append(contentsOf: "JARSEEK1".utf8)
    append(UInt64(fullIndex.count / 16))
    try peakData.write(to: sidecar)
    let reservation = JarasPreparedMediaReservation.reserve(audio, peakCache: sidecar)!
    let beforeWarm = stats()
    precondition(reservation.warmIndexStep(cancelled: { false }))
    precondition(stats()["streamReads"] == beforeWarm["streamReads"])
    precondition(stats()["packetWarmups"] == beforeWarm["packetWarmups"])
    print("COMPLETE_MP3_INDEX_RESERVATION_WITHOUT_TAIL_SCAN_OK")
}
let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
let url = directory.appendingPathComponent("continuous.wav")
let samples = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48000 * 30)!
samples.frameLength = samples.frameCapacity
for n in 0..<Int(samples.frameLength) {
    samples.floatChannelData![0][n] = 0.005 * Float(cos(Double(n) / 48000 * 2 * .pi * 330))
    samples.floatChannelData![1][n] = -samples.floatChannelData![0][n]
}
do { let file = try AVAudioFile(forWriting: url, settings: format.settings); try file.write(from: samples) }
func checkReaderReservation(_ fileURL: URL, seekFraction: Double) throws {
    let file = try AVAudioFile(forReading: fileURL)
    let diagnostics = { JarasPreparedClip.memoryDiagnostics() }
    let destinationFrame = Double(file.length) * seekFraction
    if fileURL.pathExtension.lowercased() == "mp3" {
        let cold = JarasPreparedClip(format: file.processingFormat)
        let coldBefore = diagnostics()["streamReadBytes"]!.uint64Value
        let coldStarted = ProcessInfo.processInfo.systemUptime
        try cold.prepare(fileURL, sourceFrame: destinationFrame, endFrame: Double(file.length), rate: 1,
                         pitch: 0, loopStart: 0, loopEnd: 0)
        let coldAfter = diagnostics()["streamReadBytes"]!.uint64Value
        print("COLD_MP3_SEEK ms=\((ProcessInfo.processInfo.systemUptime - coldStarted) * 1000) bytes=\(coldAfter - coldBefore)")
    }
    let before = diagnostics()
    let reserve = JarasPreparedMediaReservation.reserve(file, peakCache: nil)!
    let opened = diagnostics()
    precondition(opened["readers"]!.uint64Value == before["readers"]!.uint64Value + 1)
    if fileURL.pathExtension.lowercased() == "wav" {
        let headerBytes = opened["streamReadBytes"]!.uint64Value - before["streamReadBytes"]!.uint64Value
        precondition(headerBytes > 0 && headerBytes <= 64 * 1024,
                     "Reserving a WAV header must not read an entire 256 KiB streaming window")
        print("WAV_RESERVATION_HEADER_BYTES", headerBytes)
    }
    if fileURL.pathExtension.lowercased() == "mp3" {
        JarasBeginMediaStartup()
        let completed = reserve.warmIndexStep(cancelled: { false })
        let duringStartup = diagnostics()
        JarasEndMediaStartup()
        precondition(!completed && duringStartup["packetWarmups"] == opened["packetWarmups"],
                     "A reserved MP3 decoder must yield to foreground preparation")
        print("MP3_PACKET_WARMUP_YIELDS_TO_FOREGROUND_OK")
    }
    let beganWarming = ProcessInfo.processInfo.systemUptime
    while !reserve.warmIndexStep(cancelled: { false }) {
        precondition(ProcessInfo.processInfo.systemUptime - beganWarming < 20)
    }
    let warmed = diagnostics()
    precondition(warmed["pcmBytes"] == before["pcmBytes"], "Reader reservation decoded PCM before playback")
    if fileURL.pathExtension.lowercased() == "mp3" {
        precondition(warmed["seekIndexPoints"]!.uint64Value > opened["seekIndexPoints"]!.uint64Value)
        precondition(warmed["packetWarmups"]!.uint64Value == opened["packetWarmups"]!.uint64Value + 1,
                     "The reserved MP3 decoder did not complete the end-to-start packet warm-up")
    }
    let source = JarasPreparedClip(format: file.processingFormat)
    let started = ProcessInfo.processInfo.systemUptime
    try source.prepare(fileURL, sourceFrame: destinationFrame,
                       endFrame: Double(file.length), rate: 1, pitch: 0, loopStart: 0, loopEnd: 0)
    let after = diagnostics()
    withExtendedLifetime(reserve) {
        precondition(after["readers"] == opened["readers"], "Seek reopened the reserved file")
    }
    let bytes = after["streamReadBytes"]!.uint64Value - warmed["streamReadBytes"]!.uint64Value
    print("RESERVED_READER_REUSED \(fileURL.pathExtension) position=\(Double(file.length) * seekFraction / file.processingFormat.sampleRate) ms=\((ProcessInfo.processInfo.systemUptime - started) * 1000) bytes=\(bytes)")

    let rate = file.processingFormat.sampleRate
    let cue = Double(file.length) / rate * 0.2
    let cueEnd = min(cue + 2.15, Double(file.length) / rate)
    precondition(reserve.preparePreroll(from: cue, to: cueEnd, byteBudget: 64, cancelled: { false }) == nil)
    precondition(reserve.preparePreroll(from: cue, to: cueEnd, byteBudget: 2 * 1024 * 1024, cancelled: { true }) == nil)
    let preroll = reserve.preparePreroll(from: cue, to: cueEnd, byteBudget: 2 * 1024 * 1024, cancelled: { false })!
    precondition(preroll.byteCount > 0 && preroll.byteCount <= 2 * 1024 * 1024)
    // Seek near the end of the warmed window with a separate playback voice.
    let destination = JarasPreparedClip(format: file.processingFormat)
    let target = min(cue + 1.5, cueEnd - 0.2) * rate
    let beforeCue = diagnostics()
    let beganCue = ProcessInfo.processInfo.systemUptime
    try destination.prepare(fileURL, sourceFrame: target, endFrame: Double(file.length),
                            rate: 1, pitch: 0, loopStart: 0, loopEnd: 0)
    let afterCue = diagnostics()
    withExtendedLifetime((reserve, preroll)) {
        precondition(afterCue["streamReads"] == beforeCue["streamReads"], "Preroll seek read source bytes for \(fileURL.pathExtension)")
        precondition(afterCue["decodedReads"] == beforeCue["decodedReads"], "Preroll seek decoded audio for \(fileURL.pathExtension)")
    }
    print("RESERVED_PREROLL_REUSED \(fileURL.pathExtension) ms=\((ProcessInfo.processInfo.systemUptime - beganCue) * 1000) diskReads=0 decoderReads=0 pcmBytes=\(preroll.byteCount)")
}
try checkReaderReservation(url, seekFraction: 0.65)
if let path = ProcessInfo.processInfo.environment["CATLIVE_TEST_EXTERNAL_RESERVATION_FILE"] {
    let media = URL(fileURLWithPath: path)
    let seekIndex = media.deletingLastPathComponent().appendingPathComponent("WF")
        .appendingPathComponent(media.lastPathComponent + ".waveform")
    let reference = try AVAudioFile(forReading: media)
    do {
        let position = ((reference.length / 3) / 4096) * 4096
        let source = JarasPreparedClip(format: reference.processingFormat)
        let before = JarasPreparedClip.memoryDiagnostics()
        let peakCache = FileManager.default.fileExists(atPath: seekIndex.path) ? seekIndex : nil
        try source.prepare(media, sourceFrame: Double(position), endFrame: Double(reference.length),
                           rate: 1, pitch: 0, loopStart: 0, loopEnd: 0, generation: 0,
                           peakCache: peakCache, shortIdleStart: true, firstPageStart: true)
        let after = JarasPreparedClip.memoryDiagnostics()
        let pageBytes = UInt64(4096 * reference.processingFormat.channelCount) * UInt64(MemoryLayout<Float>.size)
        precondition(after["pcmBytes"]!.uint64Value - before["pcmBytes"]!.uint64Value == 3 * pageBytes)
        precondition(after["decodedReads"]!.uint64Value - before["decodedReads"]!.uint64Value == 1)
        print("EXTERNAL_PLAY_SEEK_THREE_INITIAL_PAGES_ONE_DECODE_OK")
    }
    if media.pathExtension.lowercased() == "mp3", FileManager.default.fileExists(atPath: seekIndex.path) {
        let duration = Double(reference.length) / reference.processingFormat.sampleRate
        try checkBufferedStartup(url: media, positions: [duration * 0.6, duration * 0.32, max(0, duration - 0.4)], seekIndex: seekIndex)
    }
    try checkReaderReservation(media, seekFraction: 0.6)
}
func checkPausedReserve() throws {
    let fileURL = directory.appendingPathComponent("paused.wav")
    try FileManager.default.copyItem(at: url, to: fileURL)
    let source = JarasPreparedClip(format: format)
    let diagnostics = { JarasPreparedClip.memoryDiagnostics()["pcmBytes"]?.uint64Value ?? 0 }
    let before = diagnostics()
    let first = 48000.0 * 5
    try source.prepare(fileURL, sourceFrame: first, endFrame: 48000 * 30,
                       rate: 1, pitch: 0, loopStart: 0, loopEnd: 0)
    let startupFrames = (diagnostics() - before) / 8
    precondition(startupFrames < 48000 * 3 / 2, "Cold WAV preparation waited for the complete reserve")
    source.prefillReserve()
    let deadline = ProcessInfo.processInfo.systemUptime + 3
    while (diagnostics() - before) / 8 < 48000 * 2 && ProcessInfo.processInfo.systemUptime < deadline {
        Thread.sleep(forTimeInterval: 0.005)
    }
    let warmedFrames = (diagnostics() - before) / 8
    precondition(warmedFrames >= 48000 * 2 && source.sourcePosition == first / 48000 && !source.playing,
                 "The two-second reserve must fill while paused without advancing the cursor")
    let beforeSeek = JarasPreparedClip.memoryDiagnostics()["streamReads"]?.uint64Value ?? 0
    for offset in [441.0, 48_000.0 * 1.5] {
        try source.prepare(fileURL, sourceFrame: first + offset, endFrame: 48000 * 30,
                           rate: 1, pitch: 0, loopStart: 0, loopEnd: 0)
        precondition(abs(source.sourcePosition - (first + offset) / 48000) < 0.000_001)
    }
    let afterSeek = JarasPreparedClip.memoryDiagnostics()["streamReads"]?.uint64Value ?? 0
    precondition(afterSeek == beforeSeek, "Seeking inside a warmed range touched the drive")
    source.stop()
    print("PAUSED_PREROLL_OK startupFrames=\(startupFrames) warmedFrames=\(warmedFrames) inRangeSeekReads=\(afterSeek - beforeSeek)")
}
try checkPausedReserve()

do {
    let engine = AVAudioEngine()
    let source = JarasPreparedClip(format: format)
    engine.attach(source.node); engine.connect(source.node, to: engine.mainMixerNode, format: format)
    try engine.enableManualRenderingMode(.realtime, format: format, maximumFrameCount: 512)
    try engine.start()
    defer { source.stop(); engine.stop() }
    let first = 48_000 * 3
    try source.prepare(url, sourceFrame: Double(first), endFrame: 48000 * 30, rate: 1, pitch: 0,
                       loopStart: 0, loopEnd: 0)
    let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
    output.frameLength = 512
    var status: OSStatus = 0
    source.startProgressively(atHostTime: 0)
    precondition(engine.manualRenderingBlock(512, output.mutableAudioBufferList, &status) == .success && status == 0)
    for frame in 0..<512 {
        let expected = samples.floatChannelData![0][first + frame]
        precondition(abs(output.floatChannelData![0][frame] - expected) < 0.000_001)
    }
    print("READY_PROGRESSIVE_START_PRESERVES_FIRST_SAMPLE_OK")
}

do {
    let firstPageFile = directory.appendingPathComponent("first-page.wav")
    try FileManager.default.copyItem(at: url, to: firstPageFile)
    let file = try AVAudioFile(forReading: firstPageFile)
    let engine = AVAudioEngine()
    let source = JarasPreparedClip(format: format)
    engine.attach(source.node); engine.connect(source.node, to: engine.mainMixerNode, format: format)
    try engine.enableManualRenderingMode(.realtime, format: format, maximumFrameCount: 512)
    try engine.start()
    defer { source.stop(); engine.stop() }
    let reserve = JarasPreparedMediaReservation.reserve(file, peakCache: nil)!
    JarasBeginMediaStartup()
    defer { JarasEndMediaStartup() }
    precondition(JarasWaveformSeekIndexShouldYield())
    precondition(reserve.preparePreroll(from: 10, to: 11, byteBudget: 1024 * 1024, cancelled: { false }) == nil)
    let before = JarasPreparedClip.memoryDiagnostics()
    let first = 4_096 * 5 - 256
    try source.prepare(firstPageFile, sourceFrame: Double(first), endFrame: Double(file.length), rate: 1, pitch: 0,
                       loopStart: 0, loopEnd: 0, generation: 0, peakCache: nil, shortIdleStart: true, firstPageStart: true)
    let after = JarasPreparedClip.memoryDiagnostics()
    precondition(after["pcmBytes"]!.uint64Value - before["pcmBytes"]!.uint64Value == 4096 * 8,
                 "Cold activation must decode exactly one stereo PCM page")
    precondition(after["decodedReads"]!.uint64Value - before["decodedReads"]!.uint64Value == 1)
    // Hold the second page back while the callback crosses the page boundary.
    setenv("CATLIVE_TEST_STORAGE_LATENCY", "1", 1)
    defer { unsetenv("CATLIVE_TEST_STORAGE_LATENCY") }
    let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
    output.frameLength = 512
    var status: OSStatus = 0
    source.startProgressively(atHostTime: 0)
    precondition(engine.manualRenderingBlock(512, output.mutableAudioBufferList, &status) == .success && status == 0)
    for frame in 0..<512 {
        let expected = frame < 256 ? samples.floatChannelData![0][first + frame] : 0
        precondition(abs(output.floatChannelData![0][frame] - expected) < 0.000_001,
                     "One ready page must sound even when the following page is still on disk")
    }
    print("COLD_START_SINGLE_PCM_PAGE_AND_FOREGROUND_PRIORITY_OK")
}

do {
    let shortFile = directory.appendingPathComponent("idle-cursor.wav")
    try FileManager.default.copyItem(at: url, to: shortFile)
    let source = JarasPreparedClip(format: format)
    let before = JarasPreparedClip.memoryDiagnostics()["pcmBytes"]!.uint64Value
    try source.prepare(shortFile, sourceFrame: 48000 * 2, endFrame: 48000 * 30, rate: 1, pitch: 0,
                       loopStart: 0, loopEnd: 0, generation: 0, peakCache: nil, shortIdleStart: true)
    let frames = (JarasPreparedClip.memoryDiagnostics()["pcmBytes"]!.uint64Value - before) / 8
    precondition(frames >= 9_600 && frames <= 48_000 / 2 && !source.playing)
    print("STOPPED_CURSOR_SHORT_START_OK pcmFrames=\(frames)")
}

func checkMediaGeneration() throws {
    let engine = AVAudioEngine()
    let timing = JarasPreparedClipTiming(engine: engine)
    let source = JarasPreparedClip(format: format, timing: timing)
    let stale = timing.mediaPreparationGeneration
    timing.advanceMediaPreparationGeneration()
    let before = JarasPreparedClip.memoryDiagnostics()["streamReads"]?.uint64Value ?? 0
    do {
        try source.prepare(url, sourceFrame: 0, endFrame: 48000 * 30, rate: 1, pitch: 0,
                           loopStart: 0, loopEnd: 0, generation: stale)
        preconditionFailure("Obsolete seek was accepted")
    } catch let error as CocoaError {
        precondition(error.code == .userCancelled)
    }
    let after = JarasPreparedClip.memoryDiagnostics()["streamReads"]?.uint64Value ?? 0
    precondition(after == before && !source.playing)
    try source.prepare(url, sourceFrame: 72000, endFrame: 48000 * 30, rate: 1, pitch: 0,
                       loopStart: 0, loopEnd: 0, generation: timing.mediaPreparationGeneration)
    precondition(source.sourcePosition == 1.5)

    // Preroll queued behind a foreground startup must be discarded when a
    // different destination is chosen before the background worker runs.
    JarasBeginMediaStartup()
    source.prefillReserve()
    timing.advanceMediaPreparationGeneration()
    let beforePreroll = JarasPreparedClip.memoryDiagnostics()["streamReads"]!.uint64Value
    JarasEndMediaStartup()
    Thread.sleep(forTimeInterval: 0.04)
    precondition(JarasPreparedClip.memoryDiagnostics()["streamReads"]!.uint64Value == beforePreroll)
    print("SUPERSEDED_BACKGROUND_PREROLL_SKIPS_DISK_OK")

    let transferStarted = JarasAudioDiskOccupiedNanoseconds()
    let readCount = JarasPreparedClip.memoryDiagnostics()["streamReads"]?.uint64Value ?? 0
    let superseded = timing.mediaPreparationGeneration
    let finished = DispatchSemaphore(value: 0)
    setenv("CATLIVE_TEST_STORAGE_LATENCY", "1", 1)
    DispatchQueue.global(qos: .userInitiated).async {
        defer { finished.signal() }
        do {
            try source.prepare(url, sourceFrame: 48000 * 15, endFrame: 48000 * 30, rate: 4, pitch: 0,
                               loopStart: 0, loopEnd: 0, generation: superseded)
            preconditionFailure("An in-flight obsolete seek completed")
        } catch let error as CocoaError {
            precondition(error.code == .userCancelled)
        } catch { preconditionFailure("Unexpected media error: \(error)") }
    }
    let deadline = ProcessInfo.processInfo.systemUptime + 1
    var sawTransfer = false
    while ProcessInfo.processInfo.systemUptime < deadline {
        let occupied = JarasAudioDiskOccupiedNanoseconds()
        if occupied >= transferStarted + 1_000_000 { sawTransfer = true; break }
        Thread.sleep(forTimeInterval: 0.001)
    }
    timing.advanceMediaPreparationGeneration()
    precondition(finished.wait(timeout: .now() + 2) == .success && sawTransfer)
    unsetenv("CATLIVE_TEST_STORAGE_LATENCY")
    let staleReads = (JarasPreparedClip.memoryDiagnostics()["streamReads"]?.uint64Value ?? 0) - readCount
    // Core Audio can cross the physical window boundary inside one decode.
    precondition((1...2).contains(staleReads), "Obsolete preparation continued into another batch")
    print("SEEK_GENERATION_CANCELS_OBSOLETE_WORK_OK staleQueuedReads=\(after - before) inFlightReads=\(staleReads)")
}
try checkMediaGeneration()

if let path = ProcessInfo.processInfo.environment["CATLIVE_TEST_EXTERNAL_KEEPALIVE_FILE"] {
    let fileURL = URL(fileURLWithPath: path)
    let file = try AVAudioFile(forReading: fileURL)
    let engine = AVAudioEngine()
    let timing = JarasPreparedClipTiming(engine: engine)
    let source = JarasPreparedClip(format: file.processingFormat, timing: timing)
    let keepReads = { JarasPreparedClip.memoryDiagnostics()["keepAliveReads"]?.uint64Value ?? 0 }
    try source.prepare(fileURL, sourceFrame: 0, endFrame: Double(file.length), rate: 1, pitch: 0,
                       loopStart: 0, loopEnd: 0, generation: timing.mediaPreparationGeneration)
    let before = keepReads(), started = ProcessInfo.processInfo.systemUptime
    timing.setMediaTransportIdle(true)
    let deadline = started + 2.5
    while keepReads() - before < 3 && ProcessInfo.processInfo.systemUptime < deadline {
        Thread.sleep(forTimeInterval: 0.01)
    }
    let elapsed = ProcessInfo.processInfo.systemUptime - started
    timing.setMediaTransportIdle(false)
    source.stop()
    precondition(keepReads() - before == 3 && elapsed >= 0.98 && elapsed <= 1.7,
                 "External volume did not receive one real probe per half second")
    print("EXTERNAL_PAUSED_KEEPALIVE_OK probes=\(keepReads() - before) seconds=\(elapsed)")
    if fileURL.pathExtension.lowercased() == "mp3", file.length > Int64(file.processingFormat.sampleRate * 4) {
        let indexPoints = JarasPreparedClip.memoryDiagnostics()["seekIndexPoints"]?.uint64Value ?? 0
        let indexedBefore = JarasPreparedClip.memoryDiagnostics()["indexedSeeks"]?.uint64Value ?? 0
        precondition(indexPoints >= 2, "MP3 packet offsets were not indexed during Pause")
        try source.prepare(fileURL, sourceFrame: file.processingFormat.sampleRate * 1.2,
                           endFrame: Double(file.length), rate: 1, pitch: 0, loopStart: 0, loopEnd: 0)
        let indexedAfter = JarasPreparedClip.memoryDiagnostics()["indexedSeeks"]?.uint64Value ?? 0
        precondition(indexedAfter > indexedBefore, "MP3 seek did not use the exact index to stage PCM")
        try checkBufferedStartup(url: fileURL, positions: [0, Double(file.length) / file.processingFormat.sampleRate * 0.6], allowWarmStart: true)
        print("EXTERNAL_MP3_INDEXED_SEEK_OK points=\(indexPoints)")
    }
}

let urls = try (0..<24).map { index -> URL in
    if index == 0 { return url }
    let copy = directory.appendingPathComponent("independent-\(index).wav")
    try FileManager.default.copyItem(at: url, to: copy)
    return copy
}
let engine = AVAudioEngine()
func reads() -> UInt64 { JarasPreparedClip.memoryDiagnostics()["streamReads"]?.uint64Value ?? 0 }
let initialReads = reads()
let timing = JarasPreparedClipTiming(engine: engine)
let sources = (0..<24).map { _ in JarasPreparedClip(format: format, timing: timing) }
for (source, mediaURL) in zip(sources, urls) {
    engine.attach(source.node); engine.connect(source.node, to: engine.mainMixerNode, format: format)
    try source.prepare(mediaURL, sourceFrame: 0, endFrame: 48000 * 30, rate: 1, pitch: 0, loopStart: 0, loopEnd: 0)
}
try engine.enableManualRenderingMode(.realtime, format: format, maximumFrameCount: 512)
try engine.start()
let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
let before = reads()
print("STORAGE_STARTUP_24 readCalls=\(before - initialReads)")
setenv("CATLIVE_TEST_STORAGE_LATENCY", "1", 1)
sources.forEach { $0.start(atHostTime: 0, ramp: false) }
let start = ProcessInfo.processInfo.systemUptime
var maxError: Float = 0
let blocks = 1125 // 12 seconds, long enough to exhaust the initial PCM reserve.
for block in 0..<blocks {
    // A queued cue invalidates speculative work before it becomes audible.
    // The current sources must keep refilling until the transport commits it.
    if block == 300 || block == 600 { timing.advanceMediaPreparationGeneration() }
    var status: OSStatus = 0; output.frameLength = 512
    precondition(engine.manualRenderingBlock(512, output.mutableAudioBufferList, &status) == .success && status == 0)
    for n in 0..<512 {
        let expected = Float(sources.count) * samples.floatChannelData![0][block * 512 + n]
        maxError = max(maxError, abs(output.floatChannelData![0][n] - expected), abs(output.floatChannelData![1][n] + expected))
    }
    let wait = start + Double((block + 1) * 512) / 48000 - ProcessInfo.processInfo.systemUptime
    if wait > 0 { Thread.sleep(forTimeInterval: wait) }
}
let elapsed = ProcessInfo.processInfo.systemUptime - start
let misses = sources.map(\.underruns).reduce(0, +)
let calls = reads() - before
let largest = JarasPreparedClip.memoryDiagnostics()["largestStreamRead"]?.intValue ?? 0
sources.forEach { $0.stop() }; engine.stop()
print("STORAGE_LATENCY_24_INDEPENDENT_STEMS readDelayMs=150 seconds=\(elapsed) readCalls=\(calls) largestReadBytes=\(largest) underruns=\(misses) maxError=\(maxError)")
precondition(calls >= urls.count && largest == 256 * 1024, "The WAV byte reader must exercise full 256 KiB transfers")
precondition(misses == 0 && maxError < 0.00001, "Latency-bound storage exhausted the PCM reserve or changed audio")
print("STORAGE_LATENCY_24_STEMS_EXACT_PCM_NO_DROPOUT_OK")

unsetenv("CATLIVE_TEST_STORAGE_LATENCY")
if let path = ProcessInfo.processInfo.environment["CATLIVE_TEST_EXTERNAL_ONSET_FILE"] {
    let url = URL(fileURLWithPath: path)
    let wf = url.deletingLastPathComponent().appendingPathComponent("WF").appendingPathComponent(url.lastPathComponent + ".waveform")
    let index = FileManager.default.fileExists(atPath: wf.path) ? wf : nil
    let reference = try AVAudioFile(forReading: url)
    let format = reference.processingFormat
    let search = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32768)!
    let base = reference.length / 3
    reference.framePosition = base
    try reference.read(into: search)
    let wanted = 4096
    precondition(search.frameLength > UInt32(wanted + 1))
    let mono = search.floatChannelData![0]
    let attack = (1..<(Int(search.frameLength) - wanted)).max { abs(mono[$0] - mono[$0-1]) < abs(mono[$1] - mono[$1-1]) }!
    let start = base + Int64(attack)
    let engine = AVAudioEngine()
    let voice = JarasPreparedClip(format: format)
    engine.attach(voice.node)
    engine.connect(voice.node, to: engine.mainMixerNode, format: format)
    try engine.enableManualRenderingMode(.realtime, format: format, maximumFrameCount: 512)
    try engine.start()
    defer { voice.stop(); engine.stop() }
    let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
    let reservation = JarasPreparedMediaReservation.reserve(reference, peakCache: index)!
    defer { withExtendedLifetime(reservation) {} }
    func streamBytes() -> UInt64 { JarasPreparedClip.memoryDiagnostics()["streamReadBytes"]!.uint64Value }
    for run in 0..<12 {
        // A new voice cannot reuse its own published pages. Send enough
        // unrelated PCM through the reader to evict a plain 16 MiB FIFO.
        let verifyRecall = run == 1 && reservation.onExternalVolume && Double(reference.length) / format.sampleRate > 150
        if verifyRecall {
            let other = JarasPreparedClip(format: format)
            let later = Double(reference.length) * 0.6
            try voice.prepare(url, sourceFrame: later, endFrame: Double(reference.length), rate: 1,
                              pitch: 0, loopStart: 0, loopEnd: 0, generation: 0, peakCache: index, shortIdleStart: true, firstPageStart: true)
            for second in stride(from: 0, to: 150, by: 2) where abs(Double(second) - Double(start) / format.sampleRate) > 4 {
                precondition(reservation.preparePreroll(from: Double(second), to: Double(second + 2),
                             byteBudget: 2 * 1024 * 1024, cancelled: { false }) != nil)
            }
            let before = streamBytes()
            try other.prepare(url, sourceFrame: Double(start), endFrame: Double(reference.length), rate: 1,
                              pitch: 0, loopStart: 0, loopEnd: 0, generation: 0, peakCache: index, shortIdleStart: true, firstPageStart: true)
            precondition(streamBytes() == before, "Revisiting a recent external cue read the media again")
            print("EXTERNAL_CUE_RECALL_AFTER_STREAMING bytes=0")
        }
        let began = ProcessInfo.processInfo.systemUptime
        try voice.prepare(url, sourceFrame: Double(start), endFrame: Double(reference.length), rate: 1,
                          pitch: 0, loopStart: 0, loopEnd: 0, generation: 0, peakCache: index, shortIdleStart: true, firstPageStart: true)
        let readyMS = (ProcessInfo.processInfo.systemUptime - began) * 1000
        let progressive = run.isMultiple(of: 2)
        if progressive { voice.startProgressively(atHostTime: 0) }
        else { voice.start(atHostTime: 0, ramp: false) }
        var error: Float = 0
        let before = voice.underruns
        for offset in stride(from: 0, to: wanted, by: 512) {
            output.frameLength = 512
            var status: OSStatus = 0
            precondition(engine.manualRenderingBlock(512, output.mutableAudioBufferList, &status) == .success && status == 0)
            for ch in 0..<Int(format.channelCount) {
                for j in 0..<512 {
                    error = max(error, abs(output.floatChannelData![ch][j] - search.floatChannelData![ch][attack + offset + j]))
                }
            }
        }
        print("EXTERNAL_ONSET run=\(run) progressive=\(progressive) frame=\(start) readyMS=\(readyMS) maxError=\(error) underruns=\(voice.underruns-before)")
        precondition(voice.underruns == before && error < 0.00001, "Repeat Play changed the attack of an external percussion stem")
        voice.stop()
    }
}
