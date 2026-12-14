import Foundation
import AVFoundation
@MainActor func render(_ settings: NativeFXSettings, rate: Double, frequency: Double? = 1000, duration: Double = 1, item: Bool = false, analysis: Bool = true, directDestination: Bool = false, creativeTempo: Double? = nil, minimumReduction: Double? = nil, mediaDirectory: URL? = nil) throws -> [[Float]] {
    let engine = AVAudioEngine()
    let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
    try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
    let player = AVAudioPlayerNode(), chain = NativeEffectsChain(reorderable: !item)
    engine.attach(player)
    chain.mediaDirectory = mediaDirectory
    chain.attach(to: engine, input: player, format: format,
                 destinations: directDestination ? [AVAudioConnectionPoint(node: engine.mainMixerNode, bus: 0)] : [])
    if !directDestination { engine.connect(chain.output, to: engine.mainMixerNode, format: format) }
    chain.apply(settings)
    if let creativeTempo { chain.offlineCreativeTransport(position: 0, tempo: creativeTempo, playing: true) }
    if analysis { chain.observe(["Delay","Reverb","Compressor"]) }
    let count = Int(rate * duration)
    let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
    input.frameLength = AVAudioFrameCount(count)
    for i in 0..<count {
        let sample: Float
        if let frequency { sample = Float(0.5 * sin(2 * .pi * frequency * Double(i) / rate)) }
        else { sample = i == Int(rate * 0.1) ? 1 : 0 }
        input.floatChannelData![0][i] = sample
        input.floatChannelData![1][i] = sample * 0.5
    }
    player.scheduleBuffer(input)
    try engine.start(); player.play()
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
    var result = [[Float](), [Float]()]
    var peakReduction = 0.0
    for _ in 0..<Int(ceil(Double(count)/512)) {
        guard try engine.renderOffline(512, to: buffer) == .success else { fatalError("render failed") }
        if minimumReduction != nil { peakReduction = max(peakReduction, chain.gainReduction(silent: false) ?? 0) }
        for ch in 0..<2 { result[ch].append(contentsOf: UnsafeBufferPointer(start: buffer.floatChannelData![ch], count: Int(buffer.frameLength))) }
    }
    if let minimumReduction { precondition(peakReduction >= minimumReduction, "Mixer did not receive measured reduction") }
    result = result.map { Array($0.prefix(count)) }
    if analysis {
    precondition(chain.spectrum("Reverb")?.count == 4096*MemoryLayout<Float>.size, "reverb spectrum receives stereo PCM")
    // AVAudioNode delivers tap buffers asynchronously even in offline mode.
    // Wait for the first frame, keeping a bound so a missing tap still fails.
    var delayFrame = chain.spectrum("Delay")
    let tapDeadline = Date().addingTimeInterval(0.25)
    while delayFrame == nil && Date() < tapDeadline {
        Thread.sleep(forTimeInterval: 0.001)
        delayFrame = chain.spectrum("Delay")
    }
    precondition(delayFrame?.count == 4096*MemoryLayout<Float>.size, "delay spectrum receives its own output")
    chain.observe([])
    precondition(chain.spectrum("Reverb") == nil, "closing editor stops analysis")
    }
    let meters = chain.compressorPeaks()
    if analysis && settings.compressorEnabled { precondition(meters[0] > meters[2] && meters[1] > meters[3], "compressor meters read its own input and output") }
    precondition(result.joined().allSatisfy { $0.isFinite && abs($0)<2 }, "finite bounded output")
    engine.stop()
    return result
}
func rms(_ values: ArraySlice<Float>) -> Double { sqrt(values.reduce(0) { $0 + Double($1)*Double($1) } / Double(max(1,values.count))) }
func stereoFrame(rate: Double, frequency: Double, gain: Float) -> Data {
    var samples = [Float](repeating: 0, count: 4096)
    for channel in 0..<2 { for i in 0..<2048 { samples[channel * 2048 + i] = gain * Float(sin(2 * .pi * frequency * Double(i) / rate)) } }
    return samples.withUnsafeBytes { Data($0) }
}
func frameRMS(_ data: Data) -> Double {
    data.withUnsafeBytes { bytes in
        let values = bytes.bindMemory(to: Float.self)
        return sqrt(values.reduce(0) { $0 + Double($1) * Double($1) } / Double(values.count))
    }
}
@MainActor func testVoiceGainGate() throws {
    for channels in [1, 2] {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: AVAudioChannelCount(channels))!
        let engine = AVAudioEngine()
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
        var pulls = 0
        let source = AVAudioSourceNode { _, _, frames, buffers in
            pulls += 1
            for buffer in UnsafeMutableAudioBufferListPointer(buffers) {
                let samples = buffer.mData!.assumingMemoryBound(to: Float.self)
                for index in 0..<Int(frames) { samples[index] = 0.125 }
            }
            return noErr
        }
        let gain = JarasVoiceGain.makeNode()
        engine.attach(source); engine.attach(gain)
        engine.connect(source, to: gain, format: format)
        engine.connect(gain, to: engine.mainMixerNode, format: format)
        try engine.start()
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
        func render() throws -> Float {
            let status = try engine.renderOffline(512, to: buffer); precondition(status == .success)
            return buffer.floatChannelData![0][511]
        }
        JarasVoiceGain.setDecibels(gain, decibels: -6)
        let initial = try render()
        precondition(abs(initial - 0.125 * pow(10, -6 / 20.0)) < 0.00001, "native item gain preserves dB for mono/stereo")
        JarasVoiceGain.setRenderEnabled(gain, enabled: false)
        let before = pulls
        for _ in 0..<8 { let value = try render(); precondition(value == 0, "idle voice returns exact silence") }
        precondition(pulls == before, "idle voice must not render its player, stretch or effects")
        JarasVoiceGain.setRenderEnabled(gain, enabled: true)
        let restored = try render()
        precondition(abs(restored - initial) < 0.00001 && pulls > before, "waking keeps the graph and restores PCM immediately")
        JarasVoiceGain.setDecibels(gain, decibels: 6)
        let increased = try render()
        precondition(increased > initial * 3.9 && increased < initial * 4.01, "live gain ramp settles without changing the source graph")
        for decibels in [24.0, -12, 12, 0, -96, -6] {
            JarasVoiceGain.setDecibels(gain, decibels: decibels)
            for _ in 0..<8 { _ = try render() }
            let settled = try render()
            let expected = Float(0.125 * pow(10, decibels / 20))
            precondition(abs(settled - expected) < max(0.000001, abs(expected) * 0.000005),
                         "positive, negative and mute gains settle within float ramp precision")
            for _ in 0..<4 {
                let next = try render()
                precondition(next == settled, "settled gain preserves exact PCM on subsequent blocks")
            }
            JarasVoiceGain.setRenderEnabled(gain, enabled: false)
            let beforeDisable = pulls
            let disabled = try render()
            precondition(disabled == 0 && pulls == beforeDisable, "disabled gain keeps its source asleep")
            JarasVoiceGain.setRenderEnabled(gain, enabled: true)
            let reenabled = try render()
            precondition(reenabled == settled, "re-enabled gain resumes the identical settled PCM")
        }
        engine.stop()
    }
    print("PASS: idle item gate, mono/stereo gain and wake continuity")
}
@MainActor func testIdleRouteGate() throws {
    let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
    let engine = AVAudioEngine()
    try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
    var sourcePulls = 0
    let source = AVAudioSourceNode { _, _, _, buffers in
        sourcePulls += 1
        for buffer in UnsafeMutableAudioBufferListPointer(buffers) {
            guard let data = buffer.mData else { continue }
            let samples = data.assumingMemoryBound(to: Float.self)
            for index in 0..<Int(buffer.mDataByteSize) / MemoryLayout<Float>.size { samples[index] = 0.125 }
        }
        return noErr
    }
    let route = JarasChannelRouter.makeNode()
    engine.attach(source); engine.attach(route)
    engine.connect(source, to: route, format: format)
    engine.connect(route, to: engine.mainMixerNode, format: format)
    JarasChannelRouter.configure(route, first: 1, count: 2)
    try engine.start()
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
    func render() throws -> Float {
        let status = try engine.renderOffline(512, to: buffer)
        precondition(status == .success)
        return (0..<Int(buffer.frameLength)).map { abs(buffer.floatChannelData![0][$0]) }.max() ?? 0
    }
    let audible = try render()
    precondition(audible > 0.1 && sourcePulls > 0, "an enabled route must deliver audio")
    JarasChannelRouter.setRenderEnabled(route, enabled: false)
    let before = sourcePulls
    let releasePeak = try render()
    precondition(releasePeak <= audible && buffer.floatChannelData![0][511] == 0, "stop performs its existing short de-click ramp before sleeping")
    for _ in 0..<8 {
        let silence = try render()
        precondition(silence == 0, "sleeping output remains digitally silent")
    }
    precondition(sourcePulls == before, "sleeping route must not pull the upstream track and effects")
    JarasChannelRouter.setRenderEnabled(route, enabled: true)
    let restored = try render()
    precondition(restored > 0.1 && sourcePulls > before, "waking route immediately restores audio")
    JarasChannelRouter.configure(route, first: -1, count: 2)
    for _ in 0..<4 { _ = try render() }
    let unpatchedPulls = sourcePulls
    for _ in 0..<8 { let silence = try render(); precondition(silence == 0, "an unpatched hardware route must remain silent") }
    precondition(sourcePulls == unpatchedPulls,
                 "a hardware route without destinations stops pulling its upstream processors after the ramp")
    JarasChannelRouter.configure(route, first: 1, count: 2)
    let repatched = try render()
    precondition(repatched > 0.1 && sourcePulls > unpatchedPulls,
                 "assigning a hardware patch resumes audio without rebuilding the graph")
    engine.stop()
    print("UNPATCHED_HARDWARE_ROUTE_RELEASE_SLEEP_AND_LIVE_REPATCH_PCM_OK")
    print("IDLE_ROUTE_STOPS_UPSTREAM_RENDER_WITH_DEVICE_CLOCK_ALIVE_OK")
}
func testRoundedSpectrum() {
    let flat = [Float](repeating: -24, count: EQSpectrum.binCount)
    precondition(EQSpectrum.smoothedBins(flat) == flat, "visual rounding preserves a flat measured spectrum")
    var peak = [Float](repeating: -80, count: EQSpectrum.binCount)
    let center = peak.count / 2; peak[center] = -12
    let rounded = EQSpectrum.smoothedBins(peak)
    precondition(rounded[center] > rounded[center-1] && rounded[center-1] > rounded[center-2] && rounded[center-2] > rounded[center-3], "a narrow FFT spike becomes a rounded hill instead of a square step")
    for offset in 1...6 { precondition(abs(rounded[center-offset]-rounded[center+offset]) < 0.001, "rounding cannot shift a frequency peak") }
    precondition(rounded.allSatisfy { $0 >= -80 && $0 <= -12 }, "curve smoothing cannot invent out-of-range levels")
    precondition(EQSpectrum.smoothedBins([.nan, .infinity, -200, 300]).allSatisfy { $0.isFinite && $0 >= EQSpectrum.minimumDB && $0 <= EQSpectrum.maximumDB })
    precondition(EQSpectrum.smoothedBins([]).isEmpty)
    print("EQ_RTA_ROUNDED_HILLS_BOUNDED_FREQUENCY_ALIGNMENT_OK")
}
func testSpectrumWorker(rate: Double) {
    testRoundedSpectrum()
    // The plot must match the actual filter response after eliminating
    // per-pixel coefficient construction and per-stage logarithms.
    for slope in [6, 12, 24, 48, 96, 192] {
        var low = EQBand(frequency: 240, type: "lowCut"); low.slope = slope
        var high = EQBand(frequency: 5700, type: "highCut"); high.slope = slope
        var bell = EQBand(frequency: 1200); bell.gain = 17; bell.q = 12
        var shelf = EQBand(frequency: 3500, type: "highShelf"); shelf.gain = -11
        let bands = [low, high, bell, shelf]
        let curve = EQResponseCurve(coefficients: bands.flatMap { $0.coefficients(rate: rate) }, rate: rate)
        for index in 0..<EQSpectrum.binCount {
            let frequency = EQSpectrum.frequency(at: index)
            let expected = bands.reduce(0) { $0 + $1.response(frequency: frequency, rate: rate) }
            let actual = curve.response(frequency: frequency)
            precondition(actual.isFinite && abs(actual - expected) < 1e-7,
                         "Prepared display response changed: slope=\(slope) Hz=\(frequency) rate=\(rate)")
        }
    }
    print("EQ_PREPARED_RESPONSE_MATCHES_STEEP_CUTS_AND_BANDS_OK", rate)
    let tone = rate * 46 / 2048
    let input = stereoFrame(rate: rate, frequency: tone, gain: 0.5)
    let output = stereoFrame(rate: rate, frequency: tone, gain: 0.125)
    let analyzer = EQSpectrumAnalyzer()
    let spectrum = analyzer.analyze([EQAnalysisFrame(input: input, output: output, sampleRate: rate)])
    let peak = spectrum.input.indices.max { spectrum.input[$0] < spectrum.input[$1] }!
    precondition(abs(log(EQSpectrum.frequency(at: peak) / tone)) < 0.08, "FFT finds the actual PCM frequency at both sample rates")
    precondition(abs(spectrum.output[peak] - spectrum.input[peak] + 12.0412) < 0.01, "FFT preserves the measured input/output level difference")
    let twoHeads = EQSpectrumAnalyzer().analyze([EQAnalysisFrame(input: input, output: output, sampleRate: rate), EQAnalysisFrame(input: input, output: output, sampleRate: rate)])
    precondition(abs(twoHeads.input[peak] - spectrum.input[peak] - 3.0103) < 0.01, "both simultaneous playback heads contribute to the spectrum")
    let decayed = analyzer.analyze([], elapsed: 0.1)
    precondition(abs(decayed.input[peak] - spectrum.input[peak] + 7.2) < 0.001, "inactive PCM decays smoothly instead of freezing")
    let malformed = EQSpectrumAnalyzer().analyze([EQAnalysisFrame(input: Data([1,2]), output: input, sampleRate: .nan)])
    precondition(malformed.input.allSatisfy { $0 == EQSpectrum.minimumDB } && malformed.output.allSatisfy { $0 == EQSpectrum.minimumDB }, "invalid frames cannot corrupt the display")
    for _ in 0..<32 { _ = analyzer.analyze([], elapsed: 0.25) }
    let alternateRate = rate == 44100 ? 48000.0 : 44100.0
    let alternateInput = stereoFrame(rate: alternateRate, frequency: 1800, gain: 0.25)
    let frame = EQAnalysisFrame(input: alternateInput, output: alternateInput, sampleRate: alternateRate)
    let changedRate = analyzer.analyze([frame])
    precondition(changedRate == EQSpectrumAnalyzer().analyze([frame]),
                 "Cached frequency bins must follow the source rate after a device/source change")
}

@MainActor func testExtendedEqualizer() throws {
    let edges = [20.0, 24.9, 25, 16000, 16001, 20000].map { EQBand(graphFrequency: $0) }
    precondition(edges.map(\.type) == ["lowCut", "lowCut", "bell", "bell", "highCut", "highCut"])
    var flatBands = (0..<170).map { EQBand(frequency: 100 + Double($0)) }
    var audibleBand = EQBand(frequency: 1000)
    audibleBand.gain = -12
    flatBands.append(audibleBand)
    var settings = NativeFXSettings()
    settings.inserted = ["EQ"]
    settings.eqEnabled = true
    settings.bands = flatBands
    try settings.validate()
    let restored = try JSONDecoder().decode(NativeFXSettings.self, from: JSONEncoder().encode(settings))
    precondition(restored.bands == flatBands)

    let rate = 48000.0, block = 480
    let engine = AVAudioEngine()
    let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
    try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: AVAudioFrameCount(block))
    let source = AVAudioSourceNode(format: format) { silent, _, frames, list in
        silent.pointee = false
        for channel in UnsafeMutableAudioBufferListPointer(list) {
            let pcm = channel.mData!.assumingMemoryBound(to: Float.self)
            for frame in 0..<Int(frames) { pcm[frame] = Float(0.25 * sin(2 * .pi * Double(frame) / 48)) }
        }
        return noErr
    }
    let chain = NativeEffectsChain()
    engine.attach(source)
    chain.attach(to: engine, input: source, format: format)
    engine.connect(chain.output, to: engine.mainMixerNode, format: format)
    settings.bands = Array(flatBands.prefix(1))
    chain.apply(settings)
    try engine.start()
    defer { engine.stop() }
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(block))!
    func level() throws -> Double {
        for _ in 0..<15 {
            let status = try engine.renderOffline(AVAudioFrameCount(block), to: buffer)
            precondition(status == .success)
        }
        let pcm = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: block)
        return rms(Array(pcm)[...])
    }
    let before = try level(), attached = engine.attachedNodes
    chain.apply(restored)
    let after = try level()
    precondition(engine.attachedNodes == attached && abs(20 * log10(after / before) + 12) < 0.1,
                 "A band beyond the previous DSP limit is audible without reconnecting the graph")
    print("EQ_171_BANDS_SAVE_REOPEN_AND_LIVE_DSP_GROWTH_OK")
}
@MainActor func testEQCapture(rate: Double, channels: AVAudioChannelCount = 2) throws {
    let engine = AVAudioEngine()
    let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels)!
    try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
    let player = AVAudioPlayerNode(), chain = NativeEffectsChain()
    engine.attach(player); chain.attach(to: engine, input: player, format: format)
    engine.connect(chain.output, to: engine.mainMixerNode, format: format)
    var settings = NativeFXSettings(); settings.eqEnabled = true
    settings.bands = [EQBand(frequency: 1000)]
    settings.bands[0].gain = -12; settings.bands[0].q = 1
    chain.apply(settings)
    precondition(chain.eqSpectrumFrame() == nil, "closed EQ has no analysis source")
    chain.observe(["EQ"])
    let count = Int(rate)
    let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
    pcm.frameLength = AVAudioFrameCount(count)
    for channel in 0..<Int(channels) { for i in 0..<count { pcm.floatChannelData![channel][i] = Float(0.5 * sin(2 * .pi * 1000 * Double(i) / rate)) } }
    player.scheduleBuffer(pcm); try engine.start(); player.play()
    let rendered = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
    func renderBlocks(_ count: Int) throws { for _ in 0..<count { let status = try engine.renderOffline(512, to: rendered); precondition(status == .success) } }
    try renderBlocks(16)
    let frame = chain.eqSpectrumFrame()!
    precondition(frame.input?.count == 4096 * MemoryLayout<Float>.size && frame.output?.count == frame.input?.count, "EQ captures real stereo input and output PCM")
    precondition(frame.sampleRate == rate, "capture carries the actual device sample rate")
    let attenuation = 20 * log10(frameRMS(frame.output!) / frameRMS(frame.input!))
    precondition(abs(attenuation + 12) < 0.1, "output spectrum comes after the actual EQ: \(attenuation)")
    precondition(chain.eqSpectrumFrame() == nil, "an unchanged PCM frame is consumed only once")
    chain.observe([])
    try renderBlocks(8)
    precondition(chain.eqSpectrumFrame() == nil, "closing EQ disables input and output capture while playback continues")
    chain.observe(["EQ"])
    precondition(chain.eqSpectrumFrame() == nil, "reopening cannot replay an old capture")
    try renderBlocks(3)
    precondition(chain.eqSpectrumFrame() == nil, "reopening waits for one complete fresh analysis window")
    try renderBlocks(1)
    precondition(chain.eqSpectrumFrame() != nil, "capture resumes without rebuilding or reconnecting the audio graph")
    settings.eqEnabled = false; chain.apply(settings)
    try renderBlocks(16)
    let bypass = chain.eqSpectrumFrame()!
    precondition(abs(frameRMS(bypass.input!) - frameRMS(bypass.output!)) < 0.00001, "bypassed EQ still reports its actual matching input/output")
    chain.observe([]); engine.stop()
    testSpectrumWorker(rate: rate)
    print("EQ_RTA_REAL_PCM_FFT_BOTH_HEADS_BYPASS_AND_CLOSED_CAPTURE_OK rate=\(rate) channels=\(channels)")
}
@MainActor func testItemFades() throws {
    for rate in [44_100.0, 48_000.0] {
        // Include full interior blocks, overlapping ramps and one-sided fades.
        for (fadeIn, fadeOut) in [(1.0, 1.0), (0.25, 0.375), (1.5, 1.25), (0.0, 0.375), (0.25, 0.0)] {
            for offset in [0.0, 0.5, 1.0] {
                let engine = AVAudioEngine(), player = AVAudioPlayerNode(), chain = NativeEffectsChain(reorderable: false)
                let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
                engine.attach(player); chain.attach(to: engine, input: player, format: format)
                engine.connect(chain.output, to: engine.mainMixerNode, format: format)
                try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
                var clip = AudioClip(id: UUID(), name: "Fade", startTime: 10, duration: 2)
                clip.fadeIn = fadeIn; clip.fadeOut = fadeOut
                // A tempo fragment retains the original item envelope.
                if offset == 1 { clip.startTime = 11; clip.duration = 1; clip.fadeTimelineStart = 10; clip.fadeTimelineDuration = 2 }
                chain.configureItemFade(clip, position: 10 + offset)
                let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
                input.frameLength = 512
                for channel in 0..<2 { for frame in 0..<512 { input.floatChannelData![channel][frame] = 0.6 } }
                player.scheduleBuffer(input, at: nil, options: .loops)
                try engine.start(); player.play()
                let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
                var maximumError = 0.0
                for block in 0..<Int(ceil((2 - offset) * rate / 512)) {
                    let status = try engine.renderOffline(512, to: output)
                    precondition(status == .success)
                    for frame in 0..<Int(output.frameLength) {
                        let time = offset + Double(block * 512 + frame) / rate
                        func curve(_ t: Double) -> Double { let x = min(1, max(0, t)); return x * x * (3 - 2 * x) }
                        let expected = 0.6 * (fadeIn > 0 ? curve(time / fadeIn) : 1) * (fadeOut > 0 ? curve((2 - time) / fadeOut) : 1)
                        for channel in 0..<2 { maximumError = max(maximumError, abs(Double(output.floatChannelData![channel][frame]) - expected)) }
                    }
                }
                precondition(maximumError < 0.0001, "sample-clock fades differ from their drawn curve: \(maximumError)")
                engine.stop()
            }
        }
        print("ITEM_FADE_PCM_STEREO_INTERIOR_OVERLAP_SEEK_REPEAT_AND_TEMPO_FRAGMENT_OK rate=\(rate)")
    }
}
@MainActor func testLimiter() throws {
    var settings = NativeFXSettings()
    precondition(settings.limiterEnabled != true && settings.limiterParameters.ceiling == -0.1)
    settings.appendNative("Limiter")
    settings.limiterParameters.ceiling = -6
    settings.limiterParameters.inputGain = 12
    try settings.validateForClip()
    let duplicate = settings.appendNative("Limiter")
    settings.instances?[0].settings.limiterParameters.ceiling = -9
    let encoded = try JSONEncoder().encode(settings)
    let decoded = try JSONDecoder().decode(NativeFXSettings.self, from: encoded)
    precondition(decoded == settings && decoded.isEnabled(duplicate))
    settings.setEnabled(duplicate, enabled: false)
    precondition(settings.isEnabled("Limiter") && !settings.isEnabled(duplicate))
    var oldJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(NativeFXSettings())) as! [String: Any]
    oldJSON.removeValue(forKey: "limiter"); oldJSON.removeValue(forKey: "limiterEnabled")
    let old = try JSONDecoder().decode(NativeFXSettings.self, from: JSONSerialization.data(withJSONObject: oldJSON))
    precondition(!old.isEnabled("Limiter"))
    for rate in [44100.0, 48000, 96000] {
        for channels in [1, 2] {
            let engine = AVAudioEngine()
            let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: AVAudioChannelCount(channels))!
            try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
            let player = AVAudioPlayerNode(), limiter = JarasDynamics.makeLimiter()
            engine.attach(player); engine.attach(limiter)
            engine.connect(player, to: limiter, format: format)
            engine.connect(limiter, to: engine.outputNode, format: format)
            JarasDynamics.configureLimiter(limiter, enabled: true, gain: 12, ceiling: -6, release: 0.05)
            JarasDynamics.setCompressorMeteringEnabled(limiter, enabled: true)
            let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192)!
            input.frameLength = 8192
            for i in 0..<8192 {
                // Alternating impulses straddle render-block boundaries.
                let value: Float = i % 511 == 0 ? (i % 2 == 0 ? 3 : -3) : 0.7 * sin(Float(i)*0.3)
                input.floatChannelData![0][i] = value
                if channels == 2 { input.floatChannelData![1][i] = -0.25 * value }
            }
            let bypassInput = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate))!
            bypassInput.frameLength = AVAudioFrameCount(rate)
            for ch in 0..<channels {
                bypassInput.floatChannelData![ch].initialize(repeating: 0.75, count: Int(rate))
            }
            player.scheduleBuffer(input)
            // Queue the next block before the player runs out of audio.
            player.scheduleBuffer(bypassInput)
            try engine.start()
            player.play()
            let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
            let ceiling = Float(pow(10.0, -6.0/20))
            var highest: Float = 0
            for _ in 0..<16 {
                let status = try engine.renderOffline(512, to: output); precondition(status == .success)
                for i in 0..<Int(output.frameLength) {
                    let left = output.floatChannelData![0][i]
                    precondition(left.isFinite && abs(left) <= ceiling + 0.000001, "ceiling must hold for the very first sample and block boundaries")
                    highest = max(highest, abs(left))
                    if channels == 2 { precondition(abs(output.floatChannelData![1][i] + left*0.25) < 0.000001, "stereo linking preserves image and phase") }
                }
            }
            precondition(highest > ceiling * 0.999)
            let meters = JarasDynamics.takeCompressorPeaks(limiter).map(\.floatValue)
            precondition(meters[0] > 2 && meters[2] <= ceiling + 0.000001 && meters[2] > 0.49)
            JarasDynamics.configureLimiter(limiter, enabled: false, gain: 12, ceiling: -6, release: 0.01)
            for _ in 0..<Int(rate/512)-1 { let status = try engine.renderOffline(512, to: output); precondition(status == .success) }
            let expected: Float = 0.75
            precondition(abs(output.floatChannelData![0][400] - expected) < 0.00001, "bypass restores unprocessed audio: \(output.floatChannelData![0][400]) expected \(expected)")
            engine.stop()
        }
        var chainSettings = NativeFXSettings(); chainSettings.appendNative("Limiter")
        chainSettings.limiterParameters.inputGain = 12; chainSettings.limiterParameters.ceiling = -6
        let limited = try render(chainSettings, rate: rate)
        precondition(limited[0].map(abs).max()! <= Float(pow(10.0,-6.0/20)) + 0.000001)
        chainSettings.appendNative("Limiter"); chainSettings.instances?[0].settings.limiterParameters.ceiling = -12
        let twice = try render(chainSettings, rate: rate)
        precondition(twice[0].map(abs).max()! <= Float(pow(10.0,-12.0/20)) + 0.000001, "duplicate limiter is processed in chain")
    }
    print("JARAS_LIMITER_CEILING_TRANSIENTS_MONO_STEREO_BYPASS_INSTANCES_AND_PROJECT_ROUNDTRIP_OK")
}

@MainActor func testSparseTrackChainLiveInsertion() throws {
    for rate in [44100.0, 48000] {
        let engine = AVAudioEngine(), player = AVAudioPlayerNode(), mixer = AVAudioMixerNode()
        let chain = NativeEffectsChain()
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
        engine.attach(player); engine.attach(mixer)
        engine.connect(player, to: mixer, format: format)
        chain.attach(to: engine, input: mixer, format: format,
                     destinations: [AVAudioConnectionPoint(node: engine.mainMixerNode, bus: 0)])
        precondition(chain.output === engine.mainMixerNode, "single track destination is the permanent chain sink")
        for node in [chain.compressor, chain.delay, chain.reverb] {
            precondition(engine.outputConnectionPoints(for: node, outputBus: 0).isEmpty,
                         "unused processors must not participate in rendering")
        }
        let source = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate * 4))!
        source.frameLength = source.frameCapacity
        for channel in 0..<2 { for frame in 0..<Int(source.frameLength) { source.floatChannelData![channel][frame] = 0.1 } }
        player.scheduleBuffer(source)
        try engine.start(); player.play()
        let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
        func check(_ expected: Float) throws {
            for block in 0..<24 {
                let status = try engine.renderOffline(512, to: output)
                precondition(status == .success)
                if block >= 16 {
                    for channel in 0..<2 { for frame in 0..<Int(output.frameLength) {
                        precondition(abs(output.floatChannelData![channel][frame] - expected) < 0.0001,
                                     "live insertion and bypass preserve the scheduled PCM")
                    } }
                }
            }
        }
        try check(0.1)
        let nodeCount = engine.attachedNodes.count
        var settings = NativeFXSettings(); settings.appendNative("Compressor")
        settings.threshold = 0; settings.ratio = 1; settings.makeup = -6
        chain.apply(settings)
        try check(0.1 * Float(pow(10, -6.0 / 20)))
        precondition(engine.attachedNodes.count == nodeCount)
        let destination = engine.outputConnectionPoints(for: chain.compressor, outputBus: 0).first?.node
        settings.compressorEnabled = false; chain.apply(settings)
        try check(0.1)
        precondition(engine.outputConnectionPoints(for: chain.compressor, outputBus: 0).first?.node === destination,
                     "bypass keeps the activated processor connected")
        chain.apply(NativeFXSettings()); try check(0.1)
        settings.inserted = ["EQ", "Compressor"]; settings.eqEnabled = true; settings.compressorEnabled = true
        chain.apply(settings)
        settings.inserted.reverse(); chain.apply(settings)
        settings.eqEnabled = false; chain.apply(settings)
        try check(0.1 * Float(pow(10, -6.0 / 20)))
        engine.stop()
        chain.detach(from: engine)
        precondition(engine.attachedNodes.contains(engine.mainMixerNode), "detaching a chain preserves its caller-owned sink")
        print("UNUSED_TRACK_FX_OUTSIDE_RENDER_PATH_AND_LIVE_INSERTION_CONTINUITY_OK rate=\(rate)")
    }
}
@MainActor func run() throws {
    try testSparseTrackChainLiveInsertion()
    try testLimiter()
    setbuf(stdout, nil)
    try testItemFades()
    try testVoiceGainGate()
    try testIdleRouteGate()
    for rate in [44100.0,48000.0] {
        try testEQCapture(rate: rate)
        try testEQCapture(rate: rate, channels: 1)
        var settings = NativeFXSettings()
        let dry = try render(settings, rate: rate)
        precondition(abs(rms(dry[0].suffix(2048)) - 0.3535)<0.01, "bypass RMS: \(rms(dry[0].suffix(2048)))")
        settings.compressorEnabled = true; settings.threshold = -24; settings.ratio = 4; settings.attack = 0.0001; settings.release = 0.1
        let compressed = try render(settings, rate: rate)
        let gain = rms(compressed[0].suffix(2048))/rms(dry[0].suffix(2048))
        precondition(gain > 0.20 && gain < 0.24, "4:1 compression slope: \(gain)")
        precondition(abs(rms(compressed[1].suffix(2048))/rms(compressed[0].suffix(2048)) - 0.5)<0.001, "stereo image stays linked")
        settings.compressorEnabled = false; settings.eqEnabled = true; settings.bands = [EQBand(frequency: 1000,type:"lowCut")]
        settings.bands[0].slope = 24
        let low = try render(settings, rate: rate, frequency: 100)
        precondition(rms(low[0].suffix(2048))<0.0001, "low cut attenuates out-of-band audio")
        let high = try render(settings, rate: rate, frequency: 4000)
        precondition(rms(high[0].suffix(2048))>0.34, "low cut preserves passband")
        settings.eqEnabled = false; settings.reverbEnabled = true; settings.reverbMix = 100
        var signatures = [Double]()
        for space in 0...2 {
            settings.reverbRoom = space; settings.reverbDecay = 2
            let wet = try render(settings, rate: rate, frequency: nil, duration: 2)
            let tail = rms(wet[0][Int(rate/2)..<Int(rate)])
            precondition(tail>0.00001, "each reverb has an audible tail")
            signatures.append(tail)
            settings.reverbDecay = 0.2
            let short = try render(settings, rate: rate, frequency: nil, duration: 2)
            precondition(rms(short[0][Int(rate/2)..<Int(rate)]) < tail * 0.2, "decay controls tail duration")
        }
        precondition(Set(signatures).count == 3, "Room, Hall and Plate are distinct")
        settings.reverbRoom = 1; settings.reverbDecay = 1
        settings.reverbLowCut = 20; settings.reverbHighCut = 20000
        let openHigh = try render(settings, rate: rate, frequency: 12000)
        settings.reverbHighCut = 2000
        let cutHigh = try render(settings, rate: rate, frequency: 12000)
        precondition(rms(cutHigh[0].suffix(2048)) < rms(openHigh[0].suffix(2048))*0.4, "reverb high cut filters the wet signal")
        settings.reverbHighCut = 20000
        let openLow = try render(settings, rate: rate, frequency: 80)
        settings.reverbLowCut = 2000
        let cutLow = try render(settings, rate: rate, frequency: 80)
        precondition(rms(cutLow[0].suffix(2048)) < rms(openLow[0].suffix(2048))*0.1, "reverb low cut filters the wet signal")
        print("NATIVE_FX_PCM_OK rate=\(rate) ratio=\(gain) spaces=\(signatures)")
    }
}
@MainActor func testLiveSettledEQAndLazyCompressorMeters() throws {
    for rate in [44100.0, 48000.0] {
        let engine = AVAudioEngine()
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
        var sample = 0
        let source = AVAudioSourceNode(format: format) { _, _, frames, buffers in
            let channels = UnsafeMutableAudioBufferListPointer(buffers)
            for i in 0..<Int(frames) {
                let value = Float(0.2 * sin(Double(sample + i) * 2 * .pi * 1000 / rate))
                for channel in channels { channel.mData!.assumingMemoryBound(to: Float.self)[i] = value }
            }
            sample += Int(frames); return noErr
        }
        let chain = NativeEffectsChain()
        engine.attach(source); chain.attach(to: engine, input: source, format: format)
        engine.connect(chain.output, to: engine.mainMixerNode, format: format)
        var settings = NativeFXSettings()
        settings.eqEnabled = true; settings.bands = [EQBand(frequency: 1000)]
        chain.apply(settings); try engine.start()
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
        func steadyLevel() throws -> Double {
            for _ in 0..<100 { let status = try engine.renderOffline(512, to: buffer); precondition(status == .success) }
            let pcm = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: 512))
            return rms(pcm[...])
        }
        let original = try steadyLevel()
        settings.bands[0].gain = -18; chain.apply(settings)
        let reduced = try steadyLevel()
        precondition(abs(reduced / original - pow(10, -18 / 20.0)) < 0.01, "settled EQ resumes coefficient ramps after a live edit")
        settings.eqEnabled = false; chain.apply(settings)
        let restored = try steadyLevel()
        precondition(abs(restored / original - 1) < 0.03, "bypass restores dry audio after settling")
        settings.compressorEnabled = true; settings.inserted = ["Compressor", "EQ"]; settings.threshold = -30; settings.ratio = 4
        chain.apply(settings); _ = try steadyLevel()
        precondition(chain.compressorPeaks().allSatisfy { $0 == 0 }, "closed compressor performs no editor meter capture")
        precondition((chain.gainReduction(silent: false) ?? 0) > 5, "The mixer reads compressor reduction with its editor closed")
        precondition(chain.gainReduction(silent: true) == 0, "A stopped mixer retains the empty gain-reduction track")
        chain.observe(["Compressor"]); _ = try steadyLevel()
        let peaks = chain.compressorPeaks()
        precondition(peaks[0] > peaks[2] && peaks[1] > peaks[3], "opening editor restores its input/output meters")
        chain.observe([]); let before = try steadyLevel()
        precondition(chain.compressorPeaks().allSatisfy { $0 == 0 }, "closing editor stops capture again")
        chain.observe(["Compressor"]); let after = try steadyLevel()
        precondition(abs(before - after) < 0.003, "metering does not change DSP output")
        engine.stop()
        print("EQ_LIVE_COEFFICIENT_EDITS_AND_LAZY_COMPRESSOR_METERS_OK rate=\(rate)")
    }
}

@MainActor func testCombinedItemEQCompressor() throws {
    for rate in [44100.0, 48000.0] {
        var settings = NativeFXSettings()
        settings.eqEnabled = true; settings.bands[0].frequency = 200
        settings.compressorEnabled = true; settings.threshold = -24; settings.ratio = 4; settings.makeup = 3
        let reference = try render(settings, rate: rate, analysis: false)
        let combined = try render(settings, rate: rate, item: true, analysis: false)
        for channel in 0..<2 {
            let error = zip(reference[channel], combined[channel]).map { abs($0 - $1) }.max()!
            precondition(error < 0.00001, "combined item processor preserves EQ/compressor PCM: \(error)")
        }
        let engine = AVAudioEngine(), player = AVAudioPlayerNode(), chain = NativeEffectsChain(reorderable: false)
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
        let gain = JarasVoiceGain.makeNode()
        engine.attach(player); engine.attach(gain)
        engine.connect(gain, to: engine.mainMixerNode, format: format)
        chain.attach(to: engine, input: player, format: format,
                     destinations: [AVAudioConnectionPoint(node: gain, bus: 0)])
        precondition(chain.output !== gain, "item FX retains its stable mixer boundaries across live inserts")
        precondition(chain.equalizer === chain.compressor)
        let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate * 2))!
        input.frameLength = input.frameCapacity
        for c in 0..<2 { for i in 0..<Int(input.frameLength) { input.floatChannelData![c][i] = 0.1 } }
        player.scheduleBuffer(input); try engine.start(); player.play()
        let count = engine.attachedNodes.count
        let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
        func check(_ expected: Float) throws {
            for block in 0..<24 {
                let status = try engine.renderOffline(512, to: output); precondition(status == .success)
                if block > 16 { for c in 0..<2 { for i in 0..<Int(output.frameLength) { precondition(abs(output.floatChannelData![c][i] - expected) < 0.0001) } } }
            }
            precondition(engine.attachedNodes.count == count)
        }
        try check(0.1)
        var active = NativeFXSettings(); active.compressorEnabled = true; active.threshold = 0; active.ratio = 1; active.makeup = -6
        chain.apply(active); try check(0.1 * Float(pow(10, -6.0 / 20)))
        chain.setSourcePolarity(true); try check(-0.1 * Float(pow(10, -6.0 / 20)))
        chain.setSourcePolarity(false); chain.apply(NativeFXSettings()); try check(0.1)
        engine.stop()
    }
    print("COMBINED_ITEM_EQ_COMPRESSOR_PCM_AND_LIVE_CONTINUITY_OK")
}
@MainActor func testDirectChainDestinationTails() throws {
    for rate in [44100.0, 48000.0] {
        for item in [false, true] {
            var settings = NativeFXSettings()
            settings.eqEnabled = true; settings.compressorEnabled = true
            settings.delayEnabled = true; settings.delayTime = 0.03; settings.feedback = 35; settings.delayMix = 40
            settings.reverbEnabled = true; settings.reverbDecay = 0.3; settings.reverbMix = 35
            let reference = try render(settings, rate: rate, frequency: nil, item: item, analysis: false)
            let direct = try render(settings, rate: rate, frequency: nil, item: item, analysis: false, directDestination: true)
            for channel in 0..<2 {
                let difference = zip(reference[channel], direct[channel]).map { abs($0 - $1) }.max()!
                precondition(difference < 0.000001, "direct destination preserves dry signal, effect order and tails")
                precondition(direct[channel].suffix(Int(rate * 0.5)).contains { abs($0) > 0.0000001 }, "effect tail still renders after source impulse")
            }
        }
    }
    print("DIRECT_ITEM_AND_TRACK_DESTINATION_PCM_AND_TAILS_OK")
}
@MainActor func testInlineLevelMeterPeaks() throws {
    for rate in [44100.0, 48000.0] {
        func render(metering: Bool) throws -> [[Float]] {
            let engine = AVAudioEngine()
            let stereo = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
            let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 4)!
            let hardware = AVAudioFormat(standardFormatWithSampleRate: rate, channelLayout: layout)
            try engine.enableManualRenderingMode(.offline, format: hardware, maximumFrameCount: 512)
            var pulls = 0
            let values: [[Float]] = [[0.25, -0.375], [0.875, -0.0625], [0.125, -0.625]]
            let source = AVAudioSourceNode { _, _, frames, buffers in
                let value = values[min(pulls, values.count - 1)]
                pulls += 1
                for ch in 0..<2 {
                    let samples = UnsafeMutableAudioBufferListPointer(buffers)[ch].mData!.assumingMemoryBound(to: Float.self)
                    for frame in 0..<Int(frames) { samples[frame] = value[ch] }
                }
                return noErr
            }
            let controls = JarasEqualizer.makeNode(), route = JarasChannelRouter.makeNode()
            engine.attach(source); engine.attach(controls); engine.attach(route)
            engine.connect(source, to: controls, format: stereo)
            engine.connect(controls, to: route, format: stereo)
            engine.connect(route, to: engine.mainMixerNode, format: hardware)
            JarasEqualizer.setInputGain(controls, gain: 0.5)
            JarasEqualizer.setInputPan(controls, pan: 0.25)
            JarasEqualizer.setPolarity(controls, inverted: true)
            JarasEqualizer.setOutputMeteringEnabled(controls, enabled: metering)
            JarasChannelRouter.setInputMeteringEnabled(route, enabled: metering)
            JarasChannelRouter.configurePatches(route, firsts: [1, 3], counts: [1, 2])
            try engine.start()
            let buffer = AVAudioPCMBuffer(pcmFormat: hardware, frameCapacity: 512)!
            var pcm = [[Float]](repeating: [], count: 4)
            for _ in 0..<3 {
                let status = try engine.renderOffline(512, to: buffer); precondition(status == .success)
                for ch in 0..<4 { pcm[ch].append(contentsOf: UnsafeBufferPointer(start: buffer.floatChannelData![ch], count: 512)) }
            }
            for ch in 0..<2 {
                let expected: Float = metering ? (ch == 0 ? 0.875 * 0.375 : 0.625 * 0.5) : 0
                precondition(JarasEqualizer.takeOutputPeak(controls, channel: UInt(ch)) == expected,
                             "track peaks preserve absolute post-pan/gain/polarity PCM maxima across blocks")
                precondition(JarasChannelRouter.takeInputPeak(route, channel: UInt(ch)) == expected,
                             "Master peaks measure stereo input before mono/multiple hardware patches")
                precondition(JarasEqualizer.takeOutputPeak(controls, channel: UInt(ch)) == 0)
                precondition(JarasChannelRouter.takeInputPeak(route, channel: UInt(ch)) == 0)
            }
            if metering {
                JarasChannelRouter.configurePatches(route, firsts: [], counts: [])
                for _ in 0..<24 {
                    let status = try engine.renderOffline(512, to: buffer); precondition(status == .success)
                }
                let before = pulls
                let status = try engine.renderOffline(512, to: buffer); precondition(status == .success)
                precondition(pulls > before, "Master meter keeps its source clocked without hardware patches")
                for ch in 0..<4 {
                    precondition(UnsafeBufferPointer(start: buffer.floatChannelData![ch], count: 512).allSatisfy { $0 == 0 })
                }
                precondition(JarasChannelRouter.takeInputPeak(route, channel: 0) == 0.125 * 0.375)
                precondition(JarasChannelRouter.takeInputPeak(route, channel: 1) == 0.625 * 0.5)
                JarasEqualizer.setOutputMeteringEnabled(controls, enabled: false)
                JarasChannelRouter.setInputMeteringEnabled(route, enabled: false)
                precondition(JarasEqualizer.takeOutputPeak(controls, channel: 0) == 0)
                precondition(JarasChannelRouter.takeInputPeak(route, channel: 1) == 0)
            }
            engine.stop()
            return pcm
        }
        let reference = try render(metering: false), observed = try render(metering: true)
        for ch in 0..<4 {
            precondition(zip(reference[ch], observed[ch]).allSatisfy { $0.bitPattern == $1.bitPattern },
                         "inline level capture leaves hardware PCM bit-identical")
        }
    }
    print("INLINE_TRACK_MASTER_PEAKS_PCM_AND_UNPATCHED_CLOCK_OK")
}
@MainActor func testDefaultEQTrackFanout() throws {
    for rate in [44100.0, 48000.0] {
        for blockSize in [64, 128, 512, 1024, 2048] {
            let engine = AVAudioEngine(), player = AVAudioPlayerNode(), mix = AVAudioMixerNode(), processed = AVAudioMixerNode()
            let controls = JarasEqualizer.makeNode(), master = AVAudioMixerNode(), group = AVAudioMixerNode()
            let chain = NativeEffectsChain(), format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
            try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
            for node in [player, mix, processed, controls, master, group] { engine.attach(node) }
            engine.connect(player, to: mix, format: format)
            chain.attach(to: engine, input: mix, format: format, destinations: [AVAudioConnectionPoint(node: processed, bus: 0)])
            engine.connect(processed, to: controls, format: format)
            engine.connect(controls, to: [AVAudioConnectionPoint(node: master, bus: 0), AVAudioConnectionPoint(node: group, bus: 0)], fromBus: 0, format: format)
            engine.connect(master, to: engine.mainMixerNode, fromBus: 0, toBus: 0, format: format)
            engine.connect(group, to: engine.mainMixerNode, fromBus: 0, toBus: 1, format: format)
            master.outputVolume = 0; group.outputVolume = 1
            let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate * 3))!
            pcm.frameLength = pcm.frameCapacity
            for ch in 0..<2 { for n in 0..<Int(pcm.frameLength) { pcm.floatChannelData![ch][n] = Float(0.3 * sin(Double(n) * 2 * .pi * 1000 / rate)) } }
            player.scheduleBuffer(pcm); try engine.start(); player.play()
            let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
            var settings = NativeFXSettings()
            for stage in 0..<3 {
                if stage == 1 { settings.appendNative("EQ"); chain.apply(settings); chain.observe(["EQ"]) }
                if stage == 2 { settings.eqEnabled = false; chain.apply(settings) }
                var samples = [Float]()
                for block in 0..<max(8, Int(rate * 0.3) / blockSize) {
                    let result = try engine.renderOffline(AVAudioFrameCount(blockSize), to: out)
                    precondition(result == .success, "track fanout render failed at block size \(blockSize)")
                    if block >= 4 { samples.append(contentsOf: UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength))) }
                }
                let level = rms(samples[...]), peak = samples.map { abs($0) }.max() ?? 0
                precondition(level > 0.20 && level < 0.23 && peak < 0.34, "default EQ corrupts track PCM: rate=\(rate) frames=\(blockSize) stage=\(stage) rms=\(level) peak=\(peak)")
            }
            engine.stop()
        }
    }
    print("DEFAULT_EQ_LIVE_INSERT_GROUP_FANOUT_VARIABLE_BUFFERS_OK")
}
@MainActor func testEffectOutputSilenceFlags() throws {
    // A host may skip mixing a block carrying OutputIsSilence. Exercise the
    // real AU boundary, not only PCM math, with impulse -> flagged silence.
    // Input hints must not change PCM or suppress a native processor's tail.
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    for rate in [44100.0, 48000.0, 96000.0] {
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
        let sample = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate * 0.15))!
        sample.frameLength = sample.frameCapacity
        for ch in 0..<2 { for frame in 0..<Int(sample.frameLength) {
            sample.floatChannelData![ch][frame] = Float(0.1 * sin(Double(frame) * 0.12)) * (ch == 0 ? 1 : -0.5)
        } }
        let sampleURL = folder.appendingPathComponent("trigger-\(Int(rate)).wav")
        do { let file = try AVAudioFile(forWriting: sampleURL, settings: format.settings); try file.write(from: sample) }
        for block in [64, 512] {
            for kind in ["EQ", "Item", "Compressor", "Limiter", "Reverb", "Gate", "Trigger"] {
                for enabled in [false, true] {
                    func render(declareSilence: Bool) throws -> [Float] {
                        let node: AVAudioUnitEffect
                        switch kind {
                        case "EQ": node = JarasEqualizer.makeNode()
                        case "Item": node = JarasDynamics.makeItemEqualizerCompressor()
                        case "Compressor": node = JarasDynamics.makeCompressor()
                        case "Limiter": node = JarasDynamics.makeLimiter()
                        case "Reverb": node = JarasDynamics.makeReverb()
                        case "Gate": node = JarasDynamics.makeGate()
                        default: node = JarasDynamics.makeTrigger()
                        }
                        let unit = node.auAudioUnit
                        try unit.inputBusses[0].setFormat(format)
                        try unit.outputBusses[0].setFormat(format)
                        unit.maximumFramesToRender = AVAudioFrameCount(block)
                        switch kind {
                        case "EQ", "Item":
                            JarasEqualizer.configure(node, coefficients: [[0.1, 0, 0, -0.9, 0]], enabled: enabled)
                            if kind == "Item" {
                                JarasDynamics.configureCompressor(node, enabled: enabled, threshold: -12, ratio: 4, attack: 0.005, release: 0.1, gain: 0)
                            }
                        case "Compressor": JarasDynamics.configureCompressor(node, enabled: enabled, threshold: -12, ratio: 4, attack: 0.005, release: 0.1, gain: 0)
                        case "Limiter": JarasDynamics.configureLimiter(node, enabled: enabled, gain: 3, ceiling: -6, release: 0.1)
                        case "Reverb": JarasDynamics.configureReverb(node, enabled: enabled, space: 1, mix: 100, decay: 2, lowCut: 80, highCut: 12000)
                        case "Gate": JarasDynamics.configureGate(node, enabled: enabled, threshold: -60, attack: 0, decay: 0.02, hold: 0.02, release: 0.1, highPass: 20, lowPass: 5000, filterOutput: true)
                        default:
                            try JarasDynamics.loadTriggerSample(node, url: sampleURL)
                            JarasDynamics.configureTrigger(node, enabled: enabled, threshold: -30, retrigger: 0.08, gain: 0, mix: 100, attack: 0, decay: 0, sustain: 1, release: 0.02, dynamics: false)
                        }
                        try unit.allocateRenderResources()
                        defer { unit.deallocateRenderResources() }
                        let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(block))!
                        let renderBlock = unit.renderBlock
                        let impulseBlock = max(8, 4096 / block)
                        let finalBlock = impulseBlock + Int(rate * 0.25) / block + 1
                        var current = 0, tails = 0, result: [Float] = []
                        let pull: AURenderPullInputBlock = { flags, _, frames, _, buffers in
                            for (ch, buffer) in UnsafeMutableAudioBufferListPointer(buffers).enumerated() {
                                let data = buffer.mData!.assumingMemoryBound(to: Float.self)
                                data.initialize(repeating: 0, count: Int(frames))
                                if current == impulseBlock { data[Int(frames) - 1] = ch == 0 ? 0.5 : -0.25 }
                            }
                            if declareSilence && current != impulseBlock { flags.pointee.insert(.unitRenderAction_OutputIsSilence) }
                            return noErr
                        }
                        for index in 0...finalBlock {
                            current = index
                            if index == finalBlock { unit.reset() }
                            pcm.frameLength = AVAudioFrameCount(block)
                            var flags = AudioUnitRenderActionFlags()
                            var time = AudioTimeStamp(); time.mSampleTime = Double(index * block); time.mFlags = .sampleTimeValid
                            precondition(renderBlock(&flags, &time, AVAudioFrameCount(block), 0, pcm.mutableAudioBufferList, pull) == noErr)
                            var peak: Float = 0
                            for ch in 0..<2 { for frame in 0..<block {
                                let value = pcm.floatChannelData![ch][frame]
                                precondition(value.isFinite)
                                peak = max(peak, abs(value)); result.append(value)
                            } }
                            precondition(!flags.contains(.unitRenderAction_OutputIsSilence) || peak == 0,
                                         "\(kind) marks audible PCM as silence: rate=\(rate), block=\(block), peak=\(peak)")
                            if declareSilence && peak == 0 && index != impulseBlock {
                                precondition(flags.contains(.unitRenderAction_OutputIsSilence), "\(kind) lost the idle-silence hint")
                            }
                            if index > impulseBlock && index < finalBlock && peak > 1e-10 { tails += 1 }
                            if index == finalBlock { precondition(peak == 0, "\(kind) reset no longer cuts its tail") }
                        }
                        if enabled && ["EQ", "Item", "Reverb", "Trigger"].contains(kind) {
                            precondition(tails > 0, "\(kind) fixture did not exercise a tail")
                        }
                        return result
                    }
                    let flagged = try render(declareSilence: true), plain = try render(declareSilence: false)
                    precondition(flagged == plain, "\(kind) output changed when the source declared silence")
                }
            }
        }
    }
    print("NATIVE_FX_SILENCE_HINT_TAILS_IDLE_BYPASS_AND_RESET_44100_48000_96000_OK")
}

@MainActor func testChannelSelectionAndCreativeEffects() throws {
    let rate = 48000.0
    let dry = try render(NativeFXSettings(), rate: rate, duration: 0.5, analysis: false)
    for effect in ["EQ", "Compressor", "Delay", "Reverb"] {
        var settings = NativeFXSettings()
        let key = settings.appendNative(effect, asInstance: true)
        var parameters = settings.settings(for: key)
        var band = EQBand(frequency: 1000)
        band.gain = -12
        parameters.bands = [band]
        parameters.threshold = -40
        parameters.delayTime = 0.03
        parameters.delayMix = 100
        parameters.reverbMix = 80
        precondition(parameters.channels(for: effect) == 3)
        for channel in 0..<2 {
            parameters.setChannels(1 << channel, for: effect)
            let selected = settings.merging(effect: key, from: parameters)
            let decoded = try JSONDecoder().decode(NativeFXSettings.self, from: JSONEncoder().encode(selected))
            precondition(decoded.settings(for: key).channels(for: effect) == 1 << channel)
            let output = try render(decoded, rate: rate, duration: 0.5, analysis: false)
            precondition(output[1 - channel] == dry[1 - channel], "\(effect) changed the bypassed channel")
            precondition(output[channel] != dry[channel], "\(effect) did not process the selected channel")
        }
    }
    for effect in NativeCreativeEffect.allCases {
        var settings = NativeFXSettings()
        settings.appendNative(effect.rawValue, asInstance: true)
        if effect == .softClipper, let key = settings.effectKeys.first {
            var draft = settings.settings(for: key)
            draft.setCreativeParameters(["drive": 18], for: .softClipper)
            settings = settings.merging(effect: key, from: draft)
        }
        if effect == .graphicEQ, let key = settings.effectKeys.first {
            let flat = try render(settings, rate: rate, duration: 0.5, analysis: false, creativeTempo: 120)
            precondition(flat == dry, "A flat graphic EQ must preserve the input")
            var draft = settings.settings(for: key)
            draft.setCreativeParameters(["band17": 6, "output": -3], for: effect)
            settings = settings.merging(effect: key, from: draft)
        }
        let output = try render(settings, rate: rate, duration: 0.5, analysis: false, creativeTempo: 120,
                                minimumReduction: effect == .softClipper ? 6 : nil)
        if effect == .amp {
            precondition(output[0] == output[1], "A fully wet Amp must output one mono signal")
        }
        precondition(output[0] != dry[0] && output[1] != dry[1], "\(effect.rawValue) did not affect stereo PCM")
    }
    var limiter = NativeFXSettings()
    limiter.appendNative("Limiter", asInstance: false)
    limiter.limiterParameters.ceiling = -18
    _ = try render(limiter, rate: rate, duration: 0.2, analysis: false, minimumReduction: 10)
    print("NATIVE_FX_CHANNEL_SELECTION_PRESERVES_EXACT_DRY_PCM_AND_CREATIVE_INSERTS_ARE_AUDIBLE")
}

@MainActor func testLivePitchAndFormantLatency() throws {
    for rate in [44100.0, 48000.0] {
        for reorderable in [true, false] {
            let engine = AVAudioEngine()
            let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
            try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
            let player = AVAudioPlayerNode()
            engine.attach(player)
            let chain = NativeEffectsChain(reorderable: reorderable)
            chain.attach(to: engine, input: player, format: format)
            engine.connect(chain.output, to: engine.mainMixerNode, format: format)
            var settings = NativeFXSettings()
            let key = settings.appendNative("Pitch", asInstance: !reorderable)
            let stages: [(pitch: Double, formant: Double, enabled: Bool)] = [
                (0, 0, true), (0, 6, true), (0, 0, true), (12, 0, true), (0, 0, false), (0, 0, true)
            ]
            let block = 512, stageFrames = block * 48, pulse = block * 18
            let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(stageFrames * stages.count))!
            input.frameLength = input.frameCapacity
            for channel in 0..<2 {
                for frame in 0..<Int(input.frameLength) {
                    input.floatChannelData![channel][frame] = frame % stageFrames == pulse ? 0.6 : 0
                }
            }
            chain.apply(settings)
            try engine.start()
            defer { engine.stop() }
            player.scheduleBuffer(input)
            player.play()
            let nodes = engine.attachedNodes
            let unit = nodes.compactMap { $0 as? AVAudioUnitEffect }.first { $0.auAudioUnit.latency > 0 }!
            let delay = Int((unit.auAudioUnit.latency * rate).rounded())
            let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(block))!
            for stage in stages {
                var draft = settings.settings(for: key)
                draft.pitchSemitones = stage.pitch
                draft.pitchFormant = stage.formant
                draft.pitchEnabled = stage.enabled
                settings = settings.merging(effect: key, from: draft)
                chain.apply(settings)
                precondition(engine.attachedNodes == nodes && abs(unit.auAudioUnit.latency * rate - Double(delay)) < 0.01)
                var pcm: [Float] = []
                for _ in 0..<(stageFrames / block) {
                    let status = try engine.renderOffline(AVAudioFrameCount(block), to: output)
                    precondition(status == .success)
                    pcm.append(contentsOf: UnsafeBufferPointer(start: output.floatChannelData![0], count: block))
                }
                let peak = pcm.indices.max(by: { abs(pcm[$0]) < abs(pcm[$1]) })!
                let tolerance = stage.pitch == 0 && stage.formant == 0 ? 1 : 96
                precondition(abs(pcm[peak]) > 0.025 && abs(peak - (pulse + delay)) <= tolerance,
                             "Pitch at \(rate) Hz, \(stage): pulse at \(peak), expected \(pulse + delay)")
            }
        }
    }
    print("PITCH_FORMANT_AND_BYPASS_KEEP_LIVE_PCM_LATENCY_OK")
}

@MainActor func testLiveNativeEffectParameterLatency() throws {
    let effects = ["EQ", "Compressor", "Limiter", "Delay", "Reverb", "Cat Gate", "CatLive Trigger"]
        + NativeCreativeEffect.allCases.map(\.rawValue)
    let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
    let triggerSample = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
    defer { try? FileManager.default.removeItem(at: triggerSample) }
    let sample = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 256)!
    sample.frameLength = 256
    for channel in 0..<2 {
        for frame in 0..<256 { sample.floatChannelData![channel][frame] = frame == 0 ? 0.5 : 0 }
    }
    try AVAudioFile(forWriting: triggerSample, settings: format.settings).write(from: sample)
    for name in effects {
        let engine = AVAudioEngine()
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
        let input = AVAudioPlayerNode()
        engine.attach(input)
        let chain = NativeEffectsChain(reorderable: true)
        chain.attach(to: engine, input: input, format: format)
        engine.connect(chain.output, to: engine.mainMixerNode, format: format)
        var settings = NativeFXSettings()
        let key = settings.appendNative(name, asInstance: true)
        if name == "CatLive Trigger" {
            var draft = settings.settings(for: key)
            draft.triggerParameters.samplePath = triggerSample.path
            settings = settings.merging(effect: key, from: draft)
        }
        chain.apply(settings)
        let block = 512, blocksPerStage = 64, impulseFrame = 64
        let signal = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(block * blocksPerStage * 3))!
        signal.frameLength = signal.frameCapacity
        for channel in 0..<2 {
            for frame in 0..<Int(signal.frameLength) {
                signal.floatChannelData![channel][frame] = frame % (block * blocksPerStage) == impulseFrame ? 0.8 : 0
            }
        }
        let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(block))!
        try engine.start()
        defer { engine.stop() }
        input.scheduleBuffer(signal)
        input.play()
        let nodes = engine.attachedNodes
        func connection(_ node: AVAudioNode) -> [ObjectIdentifier] {
            engine.outputConnectionPoints(for: node, outputBus: 0).compactMap { $0.node.map(ObjectIdentifier.init) }
        }
        let processors = nodes.compactMap { $0 as? AVAudioUnit }
        let latency = processors.map { $0.auAudioUnit.latency }
        let destinations = processors.map(connection)
        for amount in [0.0, 0.75, 0.0] {
            var draft = settings.settings(for: key)
            draft.bands[1].gain = 12 * amount
            draft.threshold = -20 - 20 * amount
            draft.limiterParameters.inputGain = 8 * amount
            draft.delayTime = 0.25 + 0.1 * amount
            draft.reverbDecay = 2 + amount
            draft.gateParameters.threshold = -50 - amount
            draft.gateParameters.attack = 0
            draft.triggerParameters.gain = 5 * amount
            if let creative = NativeCreativeEffect(rawValue: name), let parameter = creative.parameters.first {
                let value = parameter.range.lowerBound + amount * (parameter.range.upperBound - parameter.range.lowerBound)
                var values = [parameter.key: value]
                if creative == .divisionGate { values["depth"] = 50 }
                draft.setCreativeParameters(values, for: creative)
            }
            settings = settings.merging(effect: key, from: draft)
            chain.apply(settings)
            precondition(engine.attachedNodes == nodes && processors.map(connection) == destinations &&
                         processors.map({ $0.auAudioUnit.latency }) == latency,
                         "\(name) changed graph connections or latency during a live parameter edit")
            let first = try engine.renderOffline(AVAudioFrameCount(block), to: output)
            precondition(first == .success)
            let pcm = output.floatChannelData![0]
            precondition(abs(pcm[impulseFrame] - pcm[impulseFrame - 1]) > 0.001,
                         "\(name) moved the impulse during a live parameter edit")
            for _ in 1..<blocksPerStage {
                let status = try engine.renderOffline(AVAudioFrameCount(block), to: output)
                precondition(status == .success)
            }
        }
    }
    print("LIVE_NATIVE_EFFECT_KNOBS_KEEP_CONNECTIONS_AND_LATENCY_OK")
}

@MainActor func testConvolution() throws {
    let kind = NativeFXSettings.reverbConvolution
    let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    var settings = NativeFXSettings()
    settings.appendNative(kind)
    settings.setEnabled(kind, enabled: true)
    settings.convolutionParameters.mix = 100
    var responses: [[Float]] = []
    for (index, name) in NativeConvolutionSettings.presets.enumerated() {
        settings.convolutionParameters.preset = index
        settings.convolutionParameters.impulsePath = "Resources/ConvolutionIR/" + name + ".wav"
        try settings.validate()
        let rendered = try render(settings, rate: 48000, frequency: nil, analysis: false, mediaDirectory: root)
        precondition(rms(rendered[0][6000...]) > 0.001, name + " must produce a tail at the graph's sample rate")
        precondition(rendered[0] != rendered[1], "Stereo responses retain independent channels")
        responses.append(rendered[0])
    }
    for index in responses.indices {
        precondition(!responses[..<index].contains(responses[index]), "Each Bronze Keys response must sound distinct")
    }

    let project = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: project) }
    let impulse = project.appendingPathComponent("External IR.wav")
    let rate = 44100.0
    let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
    buffer.frameLength = 512
    let samples = buffer.floatChannelData![0]
    for frame in 0..<512 { samples[frame] = frame == 300 ? 1 : 0 }
    do {
        let file = try AVAudioFile(forWriting: impulse, settings: format.settings)
        try file.write(from: buffer)
    }
    let path = try ImpulseResponseImport.copy(impulse, to: project)
    settings.convolutionParameters.impulsePath = path
    precondition(settings.samplePaths.contains(path), "Project packages must carry imported responses")
    settings = try JSONDecoder().decode(NativeFXSettings.self, from: JSONEncoder().encode(settings))
    let wet = try render(settings, rate: rate, frequency: nil, item: true, analysis: false, mediaDirectory: project)
    let dryFrame = Int(rate * 0.1)
    precondition(abs(wet[0][dryFrame]) < 0.0001 && abs(wet[0][dryFrame + 300] - 0.7) < 0.001,
                 "The imported response must convolve the actual input with no additional latency")
    precondition(abs(wet[1][dryFrame + 300] - 0.35) < 0.001, "Mono IR applies equally to both signal channels")
    settings.setEnabled(kind, enabled: false)
    let dry = try render(settings, rate: rate, frequency: nil, item: true, analysis: false, mediaDirectory: project)
    precondition(abs(dry[0][dryFrame] - 1) < 0.001 && abs(dry[0][dryFrame + 300]) < 0.0001)
    print("REVERB_CONVOLUTION_BRONZE_RESPONSES_EXTERNAL_IMPORT_ITEM_AUDIO_ROUND_TRIP_AND_BYPASS_OK")
}

try MainActor.assumeIsolated { try testExtendedEqualizer(); try testConvolution(); try testLivePitchAndFormantLatency(); try testLiveNativeEffectParameterLatency(); try testChannelSelectionAndCreativeEffects(); try testEffectOutputSilenceFlags(); try testDefaultEQTrackFanout(); try testInlineLevelMeterPeaks(); try testDirectChainDestinationTails(); try testLiveSettledEQAndLazyCompressorMeters(); try testCombinedItemEQCompressor(); try run() }
