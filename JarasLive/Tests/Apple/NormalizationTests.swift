import AVFoundation
let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: directory) }
for rate in [44100.0, 48000.0] {
    let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
    let name = "tone\(rate).wav", length = Int(rate * 3)
    do {
        let file = try AVAudioFile(forWriting: directory.appendingPathComponent(name), settings: format.settings)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(length))!; buffer.frameLength = UInt32(length)
        for frame in 0..<length { buffer.floatChannelData![0][frame] = Float(0.5 * sin(Double(frame) * 2 * .pi * 997 / rate)) }
        try file.write(from: buffer)
    }
    let clip = AudioClip(id: UUID(), name: "Tone", startTime: 30, duration: 3, audioFile: AudioFile(path: name))
    var reported: [Double] = []
    let peak = try ItemNormalization.measure(clip, directory: directory, mode: .peak) { reported.append($0) }
    precondition(reported.first == 0 && reported.last == 1 && reported.count > 2, "Normalization must report measured progress")
    precondition(zip(reported, reported.dropFirst()).allSatisfy { $0 <= $1 }, "Normalization progress went backwards")
    let rms = try ItemNormalization.measure(clip, directory: directory, mode: .rms)
    let lufs = try ItemNormalization.measure(clip, directory: directory, mode: .lufs)
    let tp = try ItemNormalization.measure(clip, directory: directory, mode: .truePeak)
    precondition(abs(peak + 6.0206) < 0.01, "sample peak \(peak)")
    precondition(abs(rms + 9.0309) < 0.01, "RMS integrated \(rms)")
    precondition(abs(lufs + 9.0309) < 0.15, "LUFS calibration \(lufs)")
    precondition(tp >= peak - 0.01 && tp < peak + 0.3, "true peak \(tp)")
    precondition(abs(ItemNormalization.gain(measured: peak, target: -1) - pow(10,5.0206/20)) < 0.001)
}
precondition(ItemNormalization.gain(measured: -80, target: 12) == pow(10,92.0/20))
precondition(ItemNormalization.gain(measured: -.infinity, target: -1) == 1)
print("NORMALIZATION_LUFS_RMS_PEAK_TRUE_PEAK_44100_48000_AND_GAIN_LIMIT_OK")
let tpFormat = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
do {
    let file = try AVAudioFile(forWriting: directory.appendingPathComponent("intersample.wav"), settings: tpFormat.settings)
    let buffer = AVAudioPCMBuffer(pcmFormat: tpFormat, frameCapacity: 48000)!; buffer.frameLength = 48000
    for frame in 0..<48000 { buffer.floatChannelData![0][frame] = Float(0.5 * sin(Double(frame) * .pi / 2 + .pi / 4)) }
    try file.write(from: buffer)
}
let tpClip = AudioClip(id: UUID(), name: "Intersample", startTime: 0, duration: 1, audioFile: AudioFile(path: "intersample.wav"))
let samplePeak = try ItemNormalization.measure(tpClip, directory: directory, mode: .peak)
let intersamplePeak = try ItemNormalization.measure(tpClip, directory: directory, mode: .truePeak)
precondition(intersamplePeak > samplePeak + 2.5, "true peak detects peaks between samples")
print("TRUE_PEAK_INTERSAMPLE_DETECTION_OK")

// Media on the Teleprompter track keeps its own soundtrack, also inside a movie.
let movies = try makeWaveformMovies(in: directory)
for movie in movies.movies {
    let clip = AudioClip(id: UUID(), name: "Movie", startTime: 0, duration: 1, audioFile: AudioFile(path: movie.lastPathComponent))
    let level = try ItemNormalization.measure(clip, directory: directory, mode: .peak)
    precondition(level.isFinite && level > -60 && level <= 1, "movie soundtrack \(movie.pathExtension) \(level)")
}
do {
    _ = try ItemNormalization.measure(AudioClip(id: UUID(), name: "Silent", startTime: 0, duration: 1, audioFile: AudioFile(path: movies.silent.lastPathComponent)), directory: directory, mode: .peak)
    preconditionFailure("A movie without audio cannot be normalized")
} catch { precondition(AudioFileRead.isVideoWithoutAudio(error)) }
print("NORMALIZATION_MOVIE_SOUNDTRACK_OK")

let preferenceSuite = "jaras-normalization-test-" + UUID().uuidString
let defaults = UserDefaults(suiteName: preferenceSuite)!
defer { defaults.removePersistentDomain(forName: preferenceSuite) }
for mode in NormalizationMode.allCases {
    precondition(NormalizationTargetPreferences.target(for: mode,defaults: defaults) == -1)
}
NormalizationTargetPreferences.remember(-0.75,for: .peak,defaults: defaults)
NormalizationTargetPreferences.remember(-1.25,for: .truePeak,defaults: defaults)
NormalizationTargetPreferences.remember(-18,for: .rms,defaults: defaults)
NormalizationTargetPreferences.remember(-23,for: .lufs,defaults: defaults)
let reopened = UserDefaults(suiteName: preferenceSuite)!
precondition(NormalizationTargetPreferences.target(for: .peak,defaults: reopened) == -0.75)
precondition(NormalizationTargetPreferences.target(for: .truePeak,defaults: reopened) == -1.25)
precondition(NormalizationTargetPreferences.target(for: .rms,defaults: reopened) == -18)
precondition(NormalizationTargetPreferences.target(for: .lufs,defaults: reopened) == -23)
NormalizationTargetPreferences.remember(13,for: .peak,defaults: defaults)
NormalizationTargetPreferences.remember(.nan,for: .truePeak,defaults: defaults)
precondition(NormalizationTargetPreferences.target(for: .peak,defaults: defaults) == -0.75)
precondition(NormalizationTargetPreferences.target(for: .truePeak,defaults: defaults) == -1.25)
precondition(NormalizationTargetPreferences.formatted(-18) == "-18.00")
precondition(NormalizationTargetPreferences.formatted(12) == "12.00")
precondition(NormalizationTargetPreferences.formatted(-1.25) == "-1.25")
print("NORMALIZATION_PER_METRIC_TARGETS_PERSIST_AND_FORMAT_TWO_DECIMALS_OK")

// Optional real-world compressed fixture: never rewrite or include user media in the repo.
// Run with CATLIVE_NORMALIZATION_MP3=/path/to/file.mp3 to cover a short decoded tail.
if let path = ProcessInfo.processInfo.environment["CATLIVE_NORMALIZATION_MP3"] {
    let source = URL(fileURLWithPath: path)
    let input = try AVAudioFile(forReading: source)
    let format = input.processingFormat, declared = input.length
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16384)!
    let reference = directory.appendingPathComponent("decoded.wav")
    var actual: Int64 = 0
    do {
        let output = try AVAudioFile(forWriting: reference, settings: format.settings)
        while actual < declared {
            let requested = AVAudioFrameCount(min(16384, declared - actual))
            buffer.frameLength = 0
            try input.read(into: buffer, frameCount: requested)
            guard buffer.frameLength > 0 else { break }
            actual += Int64(buffer.frameLength)
            try output.write(from: buffer)
            if buffer.frameLength < requested { break }
        }
    }
    precondition(actual > 0 && actual < declared, "Fixture must exercise a short decoded tail")
    for variant in 0..<3 {
        var clip = AudioClip(id: UUID(), name: "Compressed EOF", startTime: 0,
            duration: Double(declared) / format.sampleRate, audioFile: AudioFile(path: source.lastPathComponent))
        if variant == 1 { clip.sourceOffset = 0.1; clip.duration = 0.5 }
        if variant == 2 { clip.loopLength = clip.duration; clip.duration *= 3 }
        var decoded = clip
        decoded.audioFile = AudioFile(path: reference.lastPathComponent)
        if variant == 2 { decoded.loopLength = Double(actual) / format.sampleRate }
        for mode in NormalizationMode.allCases {
            var progress: [Double] = []
            let result = try ItemNormalization.measure(clip, directory: source.deletingLastPathComponent(), mode: mode) { progress.append($0) }
            let expected = try ItemNormalization.measure(decoded, directory: directory, mode: mode)
            precondition(result.isFinite && abs(result - expected) < 0.05, "Compressed EOF \(variant) \(mode): \(result) vs \(expected)")
            precondition(progress.first == 0 && progress.last == 1)
            precondition(zip(progress, progress.dropFirst()).allSatisfy { $0 <= $1 })
        }
    }
    print("NORMALIZATION_COMPRESSED_SHORT_TAIL_FULL_TRIMMED_LOOP_ALL_MODES_OK")
}
