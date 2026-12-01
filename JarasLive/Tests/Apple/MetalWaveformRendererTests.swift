import Foundation
import Metal
import QuartzCore

setbuf(stdout, nil)
guard let device = MTLCreateSystemDefaultDevice() else { fatalError("Metal device required for GPU waveform validation") }
let engine = MetalWaveformEngine(device: device, synchronousPreparation: true)
precondition(engine.isReady, engine.preparationError ?? "Metal pipeline unavailable")
let size = CGSize(width: 128, height: 128)
let item = CGRect(x: 10, y: 10, width: 108, height: 108)
let block = TimelineAudioWaveform.VertexBlock(
    channels: [[SIMD2(0, 0), SIMD2(16, -0.75), SIMD2(32, 0), SIMD2(48, 0.75), SIMD2(64, 0)],
               [SIMD2(0, 0.5), SIMD2(16, 0.5), SIMD2(32, 0.5), SIMD2(48, 0.5), SIMD2(64, 0.5)]],
    start: 96_000, end: 96_065, step: 1, rate: 48_000, key: "actual-pcm-test")
let unit = TimelineAudioWaveform.VertexBlock(channels: [[SIMD2(0, 0), SIMD2(1, 0)]],
    start: 0, end: 1, step: 1, rate: 1, key: "unit-segment")
var retained: MetalWaveformEngine.SourceBuffers = [:]

struct Pixels {
    let bytes: [UInt8]
    let width: Int
    let height: Int
    func alpha(_ x: Int, _ y: Int) -> Int { Int(bytes[(y * width + x) * 4 + 3]) }
    func maximumAlpha(_ x: Int, _ y: Int, radius: Int = 1) -> Int {
        var maximum = 0
        for row in max(0, y - radius)...min(height - 1, y + radius) {
            for column in max(0, x - radius)...min(width - 1, x + radius) { maximum = max(maximum, alpha(column, row)) }
        }
        return maximum
    }
}

func render(_ strokes: [MetalWaveformStroke], density: Float = 1, items: [MetalTimelineItem] = []) -> Pixels {
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
        width: Int(size.width * CGFloat(density)), height: Int(size.height * CGFloat(density)), mipmapped: false)
    descriptor.usage = [.renderTarget, .shaderRead]
    descriptor.storageMode = .shared
    let texture = device.makeTexture(descriptor: descriptor)!
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = texture
    pass.colorAttachments[0].loadAction = .clear
    pass.colorAttachments[0].storeAction = .store
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
    let command = engine.commandQueue!.makeCommandBuffer()!
    precondition(engine.encode(MetalWaveformFrame(size: size, strokes: strokes, items: items), pass: pass,
        command: command, density: density, retaining: &retained))
    command.commit()
    command.waitUntilCompleted() // Test readback only; never used in application drawing.
    precondition(command.status == .completed, String(describing: command.error))
    var pixels = [UInt8](repeating: 0, count: texture.width * texture.height * 4)
    texture.getBytes(&pixels, bytesPerRow: texture.width * 4,
        from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
    return Pixels(bytes: pixels, width: texture.width, height: texture.height)
}

// Read actual GPU pixels, including a sparse flat sample segment: a fade must
// reshape amplitude and invalidate presentation while reusing the PCM buffer.
let flat = TimelineAudioWaveform.VertexBlock(channels: [[SIMD2<Float>(0, -1), SIMD2<Float>(100, -1)]],
    start: 0, end: 101, step: 1, rate: 1, key: "fade-flat-pcm")
var faded = MetalWaveformStroke(block: flat, channel: 0, scale: SIMD2(1, 32), translation: SIMD2(10, 64),
    clip: item, color: SIMD4(1, 1, 1, 1), itemRect: item, lineWidth: 1,
    fadeRange: SIMD4(10, 100, 50, 50), fadeShape: SIMD4(1, 0, 1, 0))
let linearPixels = render([faded])
precondition(linearPixels.maximumAlpha(35, 48) > 120 && linearPixels.maximumAlpha(85, 48) > 120,
    "Linear fades reshape PCM amplitude at both ends")
precondition(linearPixels.maximumAlpha(35, 32) == 0, "Unattenuated waveform must disappear inside the fade")
let linearFrame = MetalWaveformFrame(size: size, strokes: [faded])
let fadeUploads = engine.uploadedBufferCount
faded.fadeShape = SIMD4(16, 1, 1.0 / 16.0, -1)
let curvedPixels = render([faded])
precondition(curvedPixels.maximumAlpha(35, 62) > 120 && curvedPixels.maximumAlpha(85, 34) > 120,
    "Both fine controls reach the GPU envelope")
precondition(!linearFrame.hasSameContent(as: MetalWaveformFrame(size: size, strokes: [faded])), "Fade edits invalidate presentation")
precondition(engine.uploadedBufferCount == fadeUploads, "Dragging fades must reuse source audio vertices")
print("METAL_WAVEFORM_FADE_IN_OUT_FINE_CURVES_AND_SPARSE_PCM_PIXELS_OK")

let amplifiedPCM = TimelineAudioWaveform.VertexBlock(channels: [[
    SIMD2<Float>(0, 0), SIMD2<Float>(20, -1), SIMD2<Float>(40, -1),
    SIMD2<Float>(60, 1), SIMD2<Float>(80, 1), SIMD2<Float>(100, 0)
]], start: 0, end: 101, step: 1, rate: 1, key: "amplified-pcm")
let boundedStroke = MetalWaveformStroke(block: amplifiedPCM, channel: 0, scale: SIMD2(1, 80),
    translation: SIMD2(10, 64), clip: CGRect(x: 10, y: 24, width: 108, height: 80),
    color: SIMD4(repeating: 1), itemRect: item, lineWidth: 1, amplitudeBounds: SIMD2(25, 103))
for density: Float in [1, 2] {
    let pixels = render([boundedStroke], density: density)
    precondition(pixels.maximumAlpha(Int(40 * density), Int(25 * density)) > 120,
        "Amplified negative PCM keeps a visible contour at the top of its channel")
    precondition(pixels.maximumAlpha(Int(80 * density), Int(103 * density)) > 120,
        "Amplified positive PCM keeps a visible contour at the bottom of its channel")
    precondition(pixels.maximumAlpha(Int(40 * density), Int(19 * density)) == 0)
}
print("METAL_AMPLIFIED_PCM_CONTOUR_STAYS_IN_CHANNEL_OK")

// Per-channel pan changes presentation, retaining the original PCM buffers.
let panBlock = TimelineAudioWaveform.VertexBlock(channels: [[SIMD2<Float>(0, -1), SIMD2<Float>(100, -1)],
    [SIMD2<Float>(0, -1), SIMD2<Float>(100, -1)]], start: 0, end: 101, step: 1, rate: 1, key: "pan-stereo-pcm")
func panStrokes(_ pan: Double) -> [MetalWaveformStroke] {
    (0..<2).map { channel in
        MetalWaveformStroke(block: panBlock, channel: channel,
            scale: SIMD2(1, Float(20 * WaveformAmplitude.panGain(pan, channel: channel, channels: 2))),
            translation: SIMD2(10, Float(40 + channel * 50)), clip: item, color: SIMD4(1,1,1,1), itemRect: item, lineWidth: 1)
    }
}
let centerPan = render(panStrokes(0)), panUploads = engine.uploadedBufferCount
let rightPan = render(panStrokes(1)), leftPan = render(panStrokes(-1)), halfPan = render(panStrokes(0.5))
precondition(centerPan.maximumAlpha(60,20)>120 && centerPan.maximumAlpha(60,70)>120)
precondition(rightPan.maximumAlpha(60,20)==0 && rightPan.maximumAlpha(60,40)>120 && rightPan.maximumAlpha(60,70)>120)
precondition(leftPan.maximumAlpha(60,20)>120 && leftPan.maximumAlpha(60,70)==0 && leftPan.maximumAlpha(60,90)>120)
precondition(halfPan.maximumAlpha(60,30)>120 && halfPan.maximumAlpha(60,70)>120)
precondition(engine.uploadedBufferCount == panUploads, "Pan must reuse source waveform buffers")
print("METAL_WAVEFORM_PAN_CHANNEL_ATTENUATION_WITHOUT_PCM_REUPLOAD_OK")

func red(_ image: Pixels, _ x: Int, _ y: Int) -> Int { Int(image.bytes[(y * image.width + x) * 4 + 2]) }
func green(_ image: Pixels, _ x: Int, _ y: Int) -> Int { Int(image.bytes[(y * image.width + x) * 4 + 1]) }
var decoration = MetalTimelineItem(rect: CGRect(x: 10, y: 10, width: 100, height: 100),
    topColor: SIMD4(1, 0, 0, 1), bottomColor: SIMD4(1, 0, 0, 0.5), borderColor: SIMD4(0, 1, 0, 1),
    cornerRadius: 3, borderWidth: 1, headerHeight: 20)
let bodyPixels = render([], items: [decoration])
precondition(engine.lastEncodedItemCount == 1 && engine.lastEncodedStrokeCount == 0)
precondition(red(bodyPixels, 50, 40) > red(bodyPixels, 50, 100), "GPU preserves vertical item gradient")
precondition(abs(red(bodyPixels, 50, 20) - 72) <= 1 && red(bodyPixels, 50, 20) == green(bodyPixels, 50, 20), "item header is lighter gray, independent of track color")
precondition(bodyPixels.alpha(3, 20) == 0 && bodyPixels.alpha(10, 10) < 140, "rounded item must not fill outside its bounds")
precondition(green(bodyPixels, 10, 50) > 80, "selected/item border must remain visible")
let noWave = MetalWaveformFrame(size: size, strokes: [], items: [decoration])
precondition(!noWave.isEmpty && !noWave.hasSameContent(as: MetalWaveformFrame(size: size, strokes: [])), "item exists before any waveform is decoded")
decoration.firstSeamX = 40; decoration.repeatSpacing = 40
let notchedBody = render([], items: [decoration])
precondition(notchedBody.alpha(40, 109) == 0 && notchedBody.alpha(50, 108) > 100, "GPU keeps bottom triangular repeat cuts")
let retinaBody = render([], density: 2, items: [decoration])
precondition(retinaBody.alpha(80, 218) == 0 && retinaBody.alpha(100, 216) > 100)
// Many instances must cross the inline-byte batch boundary without losing items.
let smallItems = (0..<100).map { index in
    MetalTimelineItem(rect: CGRect(x: (index % 10) * 12, y: (index / 10) * 12, width: 8, height: 8),
        topColor: SIMD4(0, 1, 0, 1), bottomColor: SIMD4(0, 1, 0, 1), borderColor: .zero,
        cornerRadius: 0, borderWidth: 0)
}
let batchPixels = render([], items: smallItems)
precondition(engine.lastEncodedItemCount == 100 && green(batchPixels, 112, 112) == 255)
var enormous = decoration
enormous = MetalTimelineItem(rect: CGRect(x: -100_000_000, y: 10, width: 200_000_000, height: 100),
    topColor: SIMD4(1, 0, 0, 1), bottomColor: SIMD4(1, 0, 0, 1), borderColor: .zero, borderWidth: 0)
let farZoom = render([], items: [enormous])
precondition(red(farZoom, 64, 50) == 255 && farZoom.alpha(64, 3) == 0, "extreme zoom draws only bounded visible geometry")
print("METAL_ITEM_GRADIENT_HEADER_OUTLINE_NOTCH_RETINA_BATCH_AND_PRE_WAVEFORM_OK")

// Selection remains distinct even when the track itself is bright green. The
// dark backing separates the outline from both the item and the grid at 1x/2x.
for density: Float in [1, 2] {
    let selected = MetalTimelineItem(rect: CGRect(x: 10, y: 10, width: 100, height: 100),
        topColor: SIMD4(0, 1, 0, 1), bottomColor: SIMD4(0, 1, 0, 1),
        borderColor: SIMD4(128.0 / 255, 1, 156.0 / 255, 1),
        cornerRadius: 3, borderWidth: 3, borderBackdropWidth: 5)
    let pixels = render([], density: density, items: [selected])
    let y = Int(60 * density)
    precondition(green(pixels, Int(10 * density), y) > 240 && red(pixels, Int(10 * density), y) > 115,
        "Selected item must have a bright, opaque outline")
    precondition(green(pixels, Int(12 * density), y) < 170,
        "Dark backing must separate the selected outline from a green item")
    precondition(pixels.alpha(Int(6 * density), y) == 0 && green(pixels, Int(20 * density), y) == 255,
        "Selection must stay bounded and leave the interior color unchanged")
}
print("METAL_SELECTION_OUTLINE_CONTRAST_ON_GREEN_AT_1X_AND_2X_OK")

func waveform(scale: SIMD2<Float> = SIMD2(1, 32), translation: SIMD2<Float> = SIMD2(20, 50), channel: Int = 0,
              clip: CGRect = item, colour: SIMD4<Float> = SIMD4(0.7, 0.7, 0.7, 0.8)) -> MetalWaveformStroke {
    MetalWaveformStroke(block: block, channel: channel, scale: scale, translation: translation,
        clip: clip, color: colour, itemRect: item)
}
// Two sources may have the same start, span and LOD. Their derived envelopes
// must retain source identity or the semantic GPU cache reuses the other audio.
func envelopeFixture(_ name: String, _ level: Float) -> TimelineAudioWaveform.VertexBlock {
    TimelineAudioWaveform.VertexBlock(channels: [[SIMD2(0, -level), SIMD2(3, level),
        SIMD2(4, -level), SIMD2(7, level)]], start: 0, end: 8, step: 4, rate: 48000, key: name).rasterEnvelope
}
let loudEnvelope = envelopeFixture("different-source-loud", 0.8)
let quietEnvelope = envelopeFixture("different-source-quiet", 0.1)
precondition(loudEnvelope.key != quietEnvelope.key)
func envelopeFrame(_ source: TimelineAudioWaveform.VertexBlock) -> MetalWaveformStroke {
    MetalWaveformStroke(block: source, channel: 0, scale: SIMD2(10, 40), translation: SIMD2(20, 64),
        clip: item, color: SIMD4(repeating: 1), itemRect: item)
}
let loudSource = render([envelopeFrame(loudEnvelope)])
let quietSource = render([envelopeFrame(quietEnvelope)])
precondition(loudSource.alpha(40, 40) > 200 && quietSource.alpha(40, 40) == 0,
    "same-position source envelopes must never reuse another file's GPU pixels")
precondition(render([envelopeFrame(loudEnvelope)]).bytes == loudSource.bytes)
print("METAL_DERIVED_ENVELOPES_PRESERVE_SOURCE_IDENTITY_AND_GPU_PIXELS_OK")
// At overview zoom, a transient shorter than a display pixel still reaches
// its real amplitude. Fractional scroll translations move whole columns without
// breathing, and adjacent source blocks share one peak-column partition.
for density: Float in [1, 2] {
    var points: [SIMD2<Float>] = []
    for frame in stride(from: 0, to: 8192, by: 256) {
        let level: Float = frame == 256 || frame == 4096 ? 0.8 : 0.1
        points.append(SIMD2(Float(frame), -level))
        points.append(SIMD2(Float(frame + 256), level))
    }
    let overview = TimelineAudioWaveform.VertexBlock(channels: [points], start: 0, end: 8192,
        step: 256, rate: 48000, key: "subpixel-transients", isPeakEnvelope: true)
    var totals: [Double] = []
    for phase: Float in [0, 0.1, 0.25, 0.49, 0.75, 1] {
        let stroke = MetalWaveformStroke(block: overview, channel: 0, scale: SIMD2(0.001, 40),
            translation: SIMD2(20 + phase, 64), clip: item, color: SIMD4(repeating: 1), itemRect: item)
        let pixels = render([stroke], density: density)
        let x = Int(round((20 + phase) * density))
        precondition(pixels.alpha(x, Int(34 * density)) > 240,
            "A subpixel transient must retain its full peak in its output column")
        totals.append(Double(stride(from: 3, to: pixels.bytes.count, by: 4).reduce(0) { $0 + Int(pixels.bytes[$1]) }))
        precondition(engine.lastEncodedSegmentCount <= Int(ceil(9 * density)),
            "Overview work must be bounded by physical columns, not source samples")
    }
    precondition((totals.max()! - totals.min()!) / totals.max()! < 0.001,
        "Scrolling must not pulse the overview's peak coverage")
}
let coarseFallback = TimelineAudioWaveform.VertexBlock(channels: [[SIMD2<Float>(0, -0.5), SIMD2<Float>(65536, 0.5)]],
    start: 0, end: 65536, step: 65536, rate: 48000, key: "zoomed-coarse-fallback", isPeakEnvelope: true)
let coarseStroke = MetalWaveformStroke(block: coarseFallback, channel: 0, scale: SIMD2(1000, 40),
    translation: SIMD2(-100000, 64), clip: item, color: SIMD4(repeating: 1), itemRect: item)
_ = render([coarseStroke], density: 2)
precondition(engine.lastEncodedSegmentCount < 225, "A zoomed coarse fallback must draw only visible pixel columns")
print("METAL_OVERVIEW_SUBPIXEL_TRANSIENTS_KEEP_FULL_AMPLITUDE_AND_SCROLL_COVERAGE_OK")

// Constant signed PCM envelopes test actual GPU pixels at known dBFS.
for level: Float in [0.25, 0.5, pow(10, -1.4 / 20), 1] {
    let source = envelopeFixture("calibration-\(level)", level)
    let lane = CGRect(x: 10, y: 20, width: 108, height: 80)
    let stroke = MetalWaveformStroke(block: source, channel: 0,
        scale: SIMD2(10, Float(WaveformAmplitude.fullScale(channelHeight: lane.height))),
        translation: SIMD2(20, 60), clip: lane, color: SIMD4(repeating: 1), itemRect: lane)
    let pixels = render([stroke])
    let rows = (20..<100).filter { pixels.alpha(40, $0) > 100 }
    precondition(abs(Float(rows.count) - 79 * level) <= 2, "waveform must show absolute PCM amplitude, not twice its gain")
    precondition(pixels.alpha(40, 19) == 0 && pixels.alpha(40, 100) == 0, "full scale remains inside its own lane")
}
print("METAL_WAVEFORM_ABSOLUTE_DBFS_CALIBRATION_OK")
let original = render([waveform()])
precondition(original.maximumAlpha(36, 26) > 180 && original.maximumAlpha(68, 74) > 180)
precondition(original.maximumAlpha(36, 50) == 0, "do not replace actual samples by a synthetic centerline")
let uploads = engine.uploadedBufferCount
let shifted = render([waveform(translation: SIMD2(25, 53))])
precondition(shifted.maximumAlpha(41, 29) > 180)
precondition(engine.uploadedBufferCount == uploads, "pan/zoom must reuse immutable MTLBuffers")
let amplified = render([waveform(scale: SIMD2(1, 48))])
precondition(amplified.maximumAlpha(36, 14) > 180 && amplified.maximumAlpha(68, 86) > 180)
precondition(amplified.maximumAlpha(36, 26) == 0, "positive item gain must change displayed amplitude")
let normalized = render([waveform(scale: SIMD2(1, 32 * Float(WaveformAmplitude.gain(item: 1, normalization: 1.5, maximumItemGain: 1))))])
precondition(normalized.bytes == amplified.bytes, "normalization and item gain must draw the same amplitude")
let compensated = render([waveform(scale: SIMD2(1, 32 * Float(WaveformAmplitude.gain(item: 0.5, normalization: 2, maximumItemGain: 1))))])
precondition(compensated.bytes == original.bytes, "item and normalization gains combine multiplicatively")
precondition(engine.uploadedBufferCount == uploads, "normalization must reuse source PCM buffers")
let duplicate = render([waveform(), waveform(), waveform()])
precondition(duplicate.bytes == original.bytes, "overlapping joins/duplicates must not accumulate alpha or darken peaks")
print("METAL_ACTUAL_VERTICES_TRANSFORM_GAIN_AND_MAX_COVERAGE_OK")

var sampleContour = waveform()
sampleContour.lineWidth = Float(TimelineWaveformStrokeStyle.lineWidth(sampleRate: 48_000, pixelsPerSecond: 48_000))
let thinSamples = render([sampleContour], density: 2)
let thickSamples = render([waveform()], density: 2)
func coveredPixels(_ pixels: Pixels) -> Int {
    stride(from: 3, to: pixels.bytes.count, by: 4).reduce(0) { $0 + (pixels.bytes[$1] > 0 ? 1 : 0) }
}
precondition(sampleContour.lineWidth == 1 && thinSamples.maximumAlpha(72, 52, radius: 1) > 180 &&
             thinSamples.maximumAlpha(136, 148, radius: 1) > 180 && coveredPixels(thinSamples) < coveredPixels(thickSamples),
             "thin close-zoom strokes preserve actual peak positions while reducing their raster width")
precondition(engine.uploadedBufferCount == uploads, "stroke thinning must not rebuild source geometry or GPU buffers")
print("METAL_THIN_SAMPLE_CONTOUR_PRESERVES_PEAK_LOCATIONS_AND_GPU_SOURCE_REUSE_OK")

let stereo = render([waveform(), waveform(translation: SIMD2(20, 80), channel: 1)])
precondition(stereo.maximumAlpha(36, 26) > 180 && stereo.maximumAlpha(50, 96) > 180)
precondition(engine.uploadedBufferCount == uploads + 1, "channels share source identity with independent immutable buffers")
let clipped = render([waveform(clip: CGRect(x: 42, y: 10, width: 20, height: 100))])
for y in 0..<128 {
    for x in 0..<128 where x < 42 || x >= 62 { precondition(clipped.alpha(x, y) == 0) }
}
precondition(clipped.maximumAlpha(52, 50) > 180)
let empty = render([waveform(clip: CGRect(x: 140, y: 0, width: 40, height: 40))])
precondition(empty.bytes.allSatisfy { $0 == 0 } && engine.lastEncodedStrokeCount == 0)
let retina = render([waveform()], density: 2)
precondition(retina.maximumAlpha(72, 52, radius: 2) > 180)
precondition(retina.bytes.contains { $0 > 0 && $0 < 180 }, "Retina edges must be antialiased")
print("METAL_CHANNELS_PIXEL_CLIPPING_CULLING_AND_RETINA_OK")

var notch = MetalWaveformStroke(block: unit, channel: 0, scale: SIMD2(100, 1), translation: SIMD2(10, 57),
    clip: CGRect(x: 10, y: 10, width: 100, height: 50), color: SIMD4(1, 1, 1, 1),
    itemRect: CGRect(x: 10, y: 10, width: 100, height: 50), firstSeamX: 50, repeatSpacing: 40,
    lineWidth: 20, itemCornerRadius: 8)
let notched = render([notch])
precondition(notched.alpha(50, 58) == 0 && notched.alpha(48, 53) > 200 && notched.alpha(60, 58) > 200)
notch = MetalWaveformStroke(block: unit, channel: 0, scale: SIMD2(100, 1), translation: SIMD2(10, 12),
    clip: CGRect(x: 10, y: 10, width: 100, height: 50), color: SIMD4(1, 1, 1, 1),
    itemRect: CGRect(x: 10, y: 10, width: 100, height: 50), firstSeamX: 50, repeatSpacing: 40,
    lineWidth: 20, itemCornerRadius: 8)
let top = render([notch])
precondition(top.alpha(10, 10) == 0 && top.alpha(20, 11) > 200 && top.alpha(50, 11) > 200,
    "round item corners must clip; repetition notch belongs only to the bottom edge")
print("METAL_ROUNDED_ITEM_AND_FIXED_BOTTOM_REPETITION_NOTCH_OK")

let peakBlock = TimelineAudioWaveform.VertexBlock(channels: [
    [SIMD2(0, -0.75), SIMD2(64, 0.5), SIMD2(64, -0.25), SIMD2(128, 0.25)]
], start: 0, end: 128, step: 64, rate: 48_000, key: "interval-peak-test", isPeakEnvelope: true)
func peakStroke(clip: CGRect = item, block: TimelineAudioWaveform.VertexBlock = peakBlock) -> MetalWaveformStroke {
    MetalWaveformStroke(block: block, channel: 0, scale: SIMD2(1, 32), translation: SIMD2(0, 64),
        clip: clip, color: SIMD4(repeating: 1), itemRect: item)
}
let peaks = render([peakStroke()])
precondition(peaks.alpha(20, 41) > 240 && peaks.alpha(60, 75) > 240 && peaks.alpha(80, 57) > 240)
precondition(peaks.alpha(80, 45) == 0, "a later interval must preserve its own smaller extrema")
precondition(peaks.alpha(32, 41) > 240 && peaks.alpha(60, 42) > 240,
             "joining interval edges must not attenuate a transient before its next bucket")
precondition(peaks.alpha(96, 45) == 0, "the next bucket retains its own smaller extrema at its center")
let trimmedPeak = render([peakStroke(clip: CGRect(x: 34, y: 10, width: 3, height: 108))])
precondition(trimmedPeak.alpha(35, 41) > 240 && trimmedPeak.alpha(35, 78) > 240,
             "a trim inside one bucket must retain its continuous peak contour")
precondition(trimmedPeak.alpha(33, 64) == 0 && trimmedPeak.alpha(37, 64) == 0)
let equalPeaks = TimelineAudioWaveform.VertexBlock(channels: [
    [SIMD2(0, -0.5), SIMD2(64.5, 0.5), SIMD2(64.5, -0.5), SIMD2(128, 0.5)]
], start: 0, end: 128, step: 64, rate: 48_000, key: "equal-intervals", isPeakEnvelope: true)
let seamless = render([peakStroke(block: equalPeaks)])
precondition(seamless.alpha(64, 64) == 255 && seamless.alpha(65, 64) == 255,
             "adjacent envelopes must meet without transparent vertical seams")
let subpixelPeak = TimelineAudioWaveform.VertexBlock(channels: [[SIMD2(20.05, -0.5), SIMD2(20.3, 0.5)]],
    start: 0, end: 128, step: 1, rate: 48_000, key: "subpixel-interval", isPeakEnvelope: true)
let tinyPeak = render([peakStroke(block: subpixelPeak)])
precondition(tinyPeak.alpha(20, 50) > 240, "an interval below one pixel must preserve its visible peak")
let silentPeak = TimelineAudioWaveform.VertexBlock(channels: [[SIMD2(0, 0), SIMD2(128, 0)]],
    start: 0, end: 128, step: 128, rate: 48_000, key: "silent-interval", isPeakEnvelope: true)
let quiet = render([peakStroke(block: silentPeak)], density: 2)
precondition(quiet.maximumAlpha(80, 128) > 100 && quiet.maximumAlpha(80, 132) == 0,
             "phase-cancelled silence keeps only a one-device-pixel centerline")
print("METAL_PEAK_INTERVALS_SUBBUCKET_TRIMS_SEAMLESS_JOINS_AND_SUBPIXEL_PEAKS_OK")

let manyPoints = TimelineAudioWaveform.VertexBlock(channels: [(0..<100_000).map { SIMD2(Float($0), sin(Float($0) * 0.01)) }],
    start: 0, end: 100_000, step: 1, rate: 48_000, key: "large-culled-source")
let narrow = MetalWaveformStroke(block: manyPoints, channel: 0, scale: SIMD2(1, 10), translation: SIMD2(-50_000, 64),
    clip: CGRect(x: 30, y: 0, width: 32, height: 128), color: SIMD4(1, 1, 1, 1), itemRect: CGRect(origin: .zero, size: size))
_ = render([narrow])
precondition(engine.lastEncodedStrokeCount == 1 && engine.lastEncodedSegmentCount < 40,
    "a partly visible 100k point block must submit only visible segments in one draw")
print("METAL_VISIBLE_SOURCE_RANGE_BATCHING_OK segments=\(engine.lastEncodedSegmentCount)")

// Independent linear lookup checks the optimized whole-block decision against
// the exact endpoint rules of partial contour segments and peak intervals.
func referenceSegments(_ stroke: MetalWaveformStroke, clip: CGRect) -> Range<Int> {
    guard stroke.block.channels.indices.contains(stroke.channel) else { return 0..<0 }
    let points = stroke.block.channels[stroke.channel]
    guard points.count > 1 else { return 0..<0 }
    let count = stroke.block.isPeakEnvelope ? points.count / 2 : points.count - 1
    guard abs(stroke.scale.x) > .leastNormalMagnitude else { return 0..<count }
    let padding = stroke.lineWidth * 0.5 + 1
    let first = (Float(clip.minX) - padding - stroke.translation.x) / stroke.scale.x
    let last = (Float(clip.maxX) + padding - stroke.translation.x) / stroke.scale.x
    let minimum = min(first, last), maximum = max(first, last)
    if stroke.block.isPeakEnvelope {
        let first = (0..<count).first { !(points[$0 * 2 + 1].x < minimum) } ?? count
        let last = (first..<count).first { !(points[$0 * 2].x <= maximum) } ?? count
        return first..<last
    }
    let start = max(0, (points.firstIndex { !($0.x < minimum) } ?? points.count) - 1)
    let end = min(points.count - 1, points.firstIndex { !($0.x < maximum) } ?? points.count)
    return start..<max(start, end)
}
var cullRandom: UInt64 = 0xCA711FE
func randomCull(_ limit: Int) -> Int {
    cullRandom = cullRandom &* 6_364_136_223_846_793_005 &+ 1
    return Int((cullRandom >> 17) % UInt64(limit))
}
var cullCases = 0
for peak in [false, true] {
    for step in TimelineAudioWaveform.detailSteps {
        // Repeated x positions include the exact last-point boundary that must
        // not enter the complete-contour fast path on equality alone.
        var points: [SIMD2<Float>] = []
        for index in 0..<128 {
            let x = Float(index / 2) * Float(step) + 0.25
            if peak {
                points.append(SIMD2(x, -0.5)); points.append(SIMD2(x + Float(step) / 2, 0.5))
            } else { points.append(SIMD2(x, index.isMultiple(of: 2) ? -0.5 : 0.5)) }
        }
        let source = TimelineAudioWaveform.VertexBlock(channels: [points], start: 0,
            end: Int64(64 * step), step: step, rate: 48_000, key: "cull-\(peak)-\(step)", isPeakEnvelope: peak)
        for scale: Float in [-8192, -0.75, -0.0001, -.leastNormalMagnitude, 0, .leastNormalMagnitude, 0.0001, 0.75, 8192] {
            for query in 0..<64 {
                let first = query.isMultiple(of: 4) ? -2 * step : randomCull(80 * step) - 8 * step
                let last = query.isMultiple(of: 4) ? 70 * step : first + randomCull(20 * step) + 1
                let a = Float(first) * scale + 17.25, b = Float(last) * scale + 17.25
                let clip = CGRect(x: CGFloat(min(a, b)), y: 0, width: CGFloat(abs(b - a)), height: 128)
                let stroke = MetalWaveformStroke(block: source, channel: 0, scale: SIMD2(scale, 30),
                    translation: SIMD2(17.25, 64), clip: clip, color: SIMD4(repeating: 1), itemRect: clip)
                precondition(MetalWaveformEngine.visibleSegments(stroke, clip: clip) == referenceSegments(stroke, clip: clip),
                             "full-block culling must match partial lookup for reversed, tiny and large transforms")
                cullCases += 1
            }
        }
        for last in [points.last!.x.nextDown, points.last!.x, points.last!.x.nextUp] {
            let clip = CGRect(x: -10, y: 0, width: CGFloat(last) + 8, height: 128)
            let stroke = MetalWaveformStroke(block: source, channel: 0, scale: SIMD2(1, 30),
                translation: SIMD2(0, 64), clip: clip, color: SIMD4(repeating: 1), itemRect: clip)
            precondition(MetalWaveformEngine.visibleSegments(stroke, clip: clip) == referenceSegments(stroke, clip: clip))
            cullCases += 1
        }
    }
}
print("METAL_FULL_BLOCK_CULL_EQUALS_LINEAR_ORACLE_16_LODS_FRACTIONAL_ENDPOINTS_AND_REVERSED_SCALES_OK cases=\(cullCases)")

for density: Float in [1, 2] {
    let left = waveform(clip: CGRect(x: 10.25, y: 10, width: 38.5, height: 108))
    let right = waveform(clip: CGRect(x: 60.25, y: 10, width: 42.5, height: 108))
    let a = render([left], density: density), b = render([right], density: density)
    let expected = zip(a.bytes, b.bytes).map { max($0.0, $0.1) }
    let alternating = render([left, left, right, right, left, left], density: density)
    precondition(alternating.bytes == expected,
                 "reusing a scissor must preserve duplicate coverage and every clip transition at native/Retina scale")
}
print("METAL_REPEATED_SCISSORS_AND_CLIP_TRANSITIONS_IDENTICAL_GPU_PIXELS_OK")

let outside = TimelineAudioWaveform.VertexBlock(channels: [[SIMD2(0, 0), SIMD2(1, 0)]],
    start: 0, end: 2, step: 1, rate: 1, key: "outside-source-range")
let beforeCulling = engine.uploadedBufferCount
_ = render([MetalWaveformStroke(block: outside, channel: 0, scale: SIMD2(1, 1), translation: SIMD2(200, 64),
    clip: item, color: SIMD4(repeating: 1), itemRect: item)])
precondition(engine.uploadedBufferCount == beforeCulling && engine.lastEncodedStrokeCount == 0,
             "a visible clip rectangle must not upload a source range lying wholly outside that rectangle")

// Model transient GPU memory pressure deterministically without exhausting the
// machine. A failed pass remains uncommitted and retains the previous resources.
var allowAllocation = true
let pressureEngine = MetalWaveformEngine(device: device, synchronousPreparation: true) { bytes, count in
    allowAllocation ? device.makeBuffer(bytes: bytes, length: count, options: .storageModeShared) : nil
}
let pressureDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 128, height: 128, mipmapped: false)
pressureDescriptor.usage = .renderTarget
let pressurePass = MTLRenderPassDescriptor()
pressurePass.colorAttachments[0].texture = device.makeTexture(descriptor: pressureDescriptor)!
pressurePass.colorAttachments[0].loadAction = .clear
pressurePass.colorAttachments[0].storeAction = .store
var pressureRetained: MetalWaveformEngine.SourceBuffers = [:]
let firstPressureCommand = pressureEngine.commandQueue!.makeCommandBuffer()!
precondition(pressureEngine.encode(MetalWaveformFrame(size: size, strokes: [waveform()]), pass: pressurePass,
    command: firstPressureCommand, density: 1, retaining: &pressureRetained))
firstPressureCommand.commit(); firstPressureCommand.waitUntilCompleted()
let previousBuffers = pressureRetained
allowAllocation = false
let failedCommand = pressureEngine.commandQueue!.makeCommandBuffer()!
let pendingPressureFrame = MetalWaveformFrame(size: size, strokes: [waveform(), waveform(channel: 1)])
precondition(!pressureEngine.encode(pendingPressureFrame, pass: pressurePass,
    command: failedCommand, density: 1, retaining: &pressureRetained),
    "an unavailable buffer must reject the whole frame instead of clearing missing waveforms")
precondition(failedCommand.status == .notEnqueued && pressureRetained.count == previousBuffers.count &&
    previousBuffers.allSatisfy { pressureRetained[$0.key] === $0.value })
allowAllocation = true
let recoveredCommand = pressureEngine.commandQueue!.makeCommandBuffer()!
precondition(pressureEngine.encode(pendingPressureFrame, pass: pressurePass,
    command: recoveredCommand, density: 1, retaining: &pressureRetained))
recoveredCommand.commit(); recoveredCommand.waitUntilCompleted()
precondition(recoveredCommand.status == .completed && pressureRetained.count == 2)
print("METAL_CULLS_BEFORE_UPLOAD_AND_PRESERVES_COMPLETE_FRAME_UNDER_MEMORY_PRESSURE_OK")

// Warm repeated transforms must never allocate another source GPU buffer.
let beforeStress = engine.uploadedBufferCount
for index in 0..<40 {
    _ = render([waveform(scale: SIMD2(Float(index) * 0.005 + 1, 32), translation: SIMD2(20, 50))])
}
precondition(engine.uploadedBufferCount == beforeStress)
print("METAL_REPEATED_ZOOM_BUFFER_REUSE_OK device=\(device.name)")

// Identity lookup must preserve the semantic cache when a source block is
// reconstructed, while a changed source version receives a fresh GPU buffer.
func identityStroke(_ source: TimelineAudioWaveform.VertexBlock) -> MetalWaveformStroke {
    MetalWaveformStroke(block: source, channel: 0, scale: SIMD2(1, 32), translation: SIMD2(20, 50),
        clip: item, color: SIMD4(0.7, 0.7, 0.7, 0.8), itemRect: item)
}
let unicodeKey = "/Volumes/Projetos/Canções/Apresentação ao vivo/Stems/Violão e percussão.wav:192000:version-1:vertices:96000:512:1"
    .decomposedStringWithCanonicalMapping
let unicodeBlock = TimelineAudioWaveform.VertexBlock(channels: block.channels, start: block.start, end: block.end,
    step: block.step, rate: block.rate, key: unicodeKey)
let unicodePixels = render([identityStroke(unicodeBlock)])
let unicodeBuffer = retained.values.first!
let unicodeUploads = engine.uploadedBufferCount
let reconstructedBlock = TimelineAudioWaveform.VertexBlock(channels: block.channels, start: block.start, end: block.end,
    step: block.step, rate: block.rate, key: unicodeKey)
let reconstructedPixels = render([identityStroke(reconstructedBlock), identityStroke(reconstructedBlock)])
precondition(engine.uploadedBufferCount == unicodeUploads && retained.count == 1 && retained.values.first === unicodeBuffer &&
             reconstructedPixels.bytes == unicodePixels.bytes,
             "a reconstructed block with the same source key must share its existing GPU buffer")
let bothIdentities = render([identityStroke(unicodeBlock), identityStroke(reconstructedBlock)])
precondition(engine.uploadedBufferCount == unicodeUploads && retained.count == 2 && retained.values.allSatisfy { $0 === unicodeBuffer } &&
             bothIdentities.bytes == unicodePixels.bytes,
             "distinct live block identities may share one semantically identical source buffer")
let changedBlock = TimelineAudioWaveform.VertexBlock(channels: [[SIMD2(0, 0.5), SIMD2(64, 0.5)]],
    start: block.start, end: block.end, step: block.step, rate: block.rate, key: unicodeKey + ":version-2")
let changedPixels = render([identityStroke(changedBlock)])
precondition(engine.uploadedBufferCount == unicodeUploads + 1 && retained.values.first !== unicodeBuffer &&
             changedPixels.maximumAlpha(36, 26) == 0 && changedPixels.maximumAlpha(36, 66) > 180,
             "a source version change cannot reuse stale vertex data")
print("METAL_IDENTITY_LOOKUP_UNICODE_PATH_RECONSTRUCTION_DUPLICATES_AND_SOURCE_REPLACEMENT_OK")

weak var visibleSource: TimelineAudioWaveform.VertexBlock?
func renderTemporarySource() {
    let temporary = TimelineAudioWaveform.VertexBlock(channels: block.channels, start: block.start, end: block.end,
        step: block.step, rate: block.rate, key: "temporary-identity-lifetime")
    visibleSource = temporary
    _ = render([identityStroke(temporary)])
}
renderTemporarySource()
precondition(visibleSource != nil, "a visible identity must retain its block so another block cannot reuse its address")
_ = render([])
precondition(visibleSource == nil, "the shared GPU cache must not pin source vertices after they leave the viewport")
print("METAL_VISIBLE_IDENTITY_RETAINS_SOURCE_UNTIL_CULLED_WITHOUT_GLOBAL_VERTEX_RETENTION_OK")

// Measure the actual command path for 200 visible strokes, including the same
// queue-scheduling fence used by the view. Completion waits are for measurement
// isolation/readback in this test only, and are excluded from encode timing.
let benchmarkSize = CGSize(width: 2200, height: 1200)
let benchmarkTextureDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
    width: 2200, height: 1200, mipmapped: false)
benchmarkTextureDescriptor.usage = .renderTarget
benchmarkTextureDescriptor.storageMode = .private
let benchmarkTexture = device.makeTexture(descriptor: benchmarkTextureDescriptor)!
let benchmarkBlock = TimelineAudioWaveform.VertexBlock(channels: [(0..<4096).map {
    SIMD2(Float($0), sin(Float($0) * 0.17) * sin(Float($0) * 0.003))
}], start: 0, end: 4096, step: 1, rate: 48_000, key: "200-visible-strokes")
func measureBatch(_ benchmarkBlock: TimelineAudioWaveform.VertexBlock, label: String,
                  sourceBlocks: [TimelineAudioWaveform.VertexBlock] = [], sourceScale: Float = 0.053) {
var encodeTimes: [Double] = [], scheduleTimes: [Double] = [], gpuTimes: [Double] = []
for frameIndex in 0..<16 {
    var strokes: [MetalWaveformStroke] = []
    for row in 0..<20 {
        for column in 0..<10 {
            let rect = CGRect(x: column * 220, y: row * 60, width: 218, height: 58)
            let source = sourceBlocks.isEmpty ? benchmarkBlock : sourceBlocks[(row * 10 + column) % sourceBlocks.count]
            strokes.append(MetalWaveformStroke(block: source, channel: 0,
                scale: SIMD2(sourceScale * (1 + Float(frameIndex) * 0.0002), 22),
                translation: SIMD2(Float(rect.minX), Float(rect.midY)), clip: rect,
                color: SIMD4(0.65, 0.65, 0.65, 1), itemRect: rect))
        }
    }
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = benchmarkTexture
    pass.colorAttachments[0].loadAction = .clear
    pass.colorAttachments[0].storeAction = .store
    let command = engine.commandQueue!.makeCommandBuffer()!
    let started = CACurrentMediaTime()
    precondition(engine.encode(MetalWaveformFrame(size: benchmarkSize, strokes: strokes), pass: pass,
        command: command, density: 1, retaining: &retained))
    let encoded = CACurrentMediaTime()
    command.commit()
    let committed = CACurrentMediaTime()
    command.waitUntilScheduled()
    let scheduled = CACurrentMediaTime()
    command.waitUntilCompleted()
    precondition(command.status == .completed)
    if frameIndex > 0 {
        encodeTimes.append((encoded - started) * 1000)
        scheduleTimes.append((scheduled - committed) * 1000)
        gpuTimes.append((command.gpuEndTime - command.gpuStartTime) * 1000)
    }
}
func percentile(_ values: [Double], _ percent: Double) -> Double {
    values.sorted()[min(values.count - 1, Int(Double(values.count - 1) * percent))]
}
print(String(format: label + " encode_p50_ms=%.3f encode_p95_ms=%.3f schedule_p95_ms=%.3f gpu_p95_ms=%.3f primitives=%d",
    percentile(encodeTimes, 0.5), percentile(encodeTimes, 0.95), percentile(scheduleTimes, 0.95),
    percentile(gpuTimes, 0.95), engine.lastEncodedSegmentCount))
}
measureBatch(benchmarkBlock, label: "METAL_200_STROKES_2200x1200_MEASURED")
var legacyPeakPoints: [SIMD2<Float>] = [], intervalPeakPoints: [SIMD2<Float>] = []
let benchmarkSamples = benchmarkBlock.channels[0]
for start in stride(from: 0, to: benchmarkSamples.count, by: 8) {
    let end = min(benchmarkSamples.count, start + 8)
    let minimum = (start..<end).min { benchmarkSamples[$0].y < benchmarkSamples[$1].y }!
    let maximum = (start..<end).max { benchmarkSamples[$0].y < benchmarkSamples[$1].y }!
    for index in Set([start, minimum, maximum, end - 1]).sorted() { legacyPeakPoints.append(benchmarkSamples[index]) }
    intervalPeakPoints.append(SIMD2(Float(start), benchmarkSamples[minimum].y))
    intervalPeakPoints.append(SIMD2(Float(end), benchmarkSamples[maximum].y))
}
let legacyPeakBlock = TimelineAudioWaveform.VertexBlock(channels: [legacyPeakPoints], start: 0,
    end: 4096, step: 8, rate: 48_000, key: "legacy-four-vertex-peaks")
let intervalPeakBlock = TimelineAudioWaveform.VertexBlock(channels: [intervalPeakPoints], start: 0,
    end: 4096, step: 8, rate: 48_000, key: "two-vertex-peak-intervals", isPeakEnvelope: true)
measureBatch(legacyPeakBlock, label: "METAL_200_LEGACY_PEAK_STROKES_2200x1200_MEASURED")
measureBatch(intervalPeakBlock, label: "METAL_200_INTERVAL_PEAK_STROKES_2200x1200_MEASURED")
let unicodeBenchmarkBlocks = (0..<200).map { index in
    TimelineAudioWaveform.VertexBlock(channels: intervalPeakBlock.channels, start: 0, end: 4096,
        step: 8, rate: 48_000, key: unicodeKey + ":block:\(index)", isPeakEnvelope: true)
}
measureBatch(unicodeBenchmarkBlocks[0], label: "METAL_200_REPEATED_UNICODE_STROKES_2200x1200_MEASURED")
measureBatch(unicodeBenchmarkBlocks[0], label: "METAL_200_DISTINCT_UNICODE_STROKES_2200x1200_MEASURED",
    sourceBlocks: unicodeBenchmarkBlocks)
let overviewBenchmark = TimelineAudioWaveform.VertexBlock(channels: [intervalPeakPoints.map { SIMD2($0.x * 256, $0.y) }],
    start: 0, end: 4096 * 256, step: 8 * 256, rate: 48000, key: "overview-200", isPeakEnvelope: true)
measureBatch(overviewBenchmark, label: "METAL_200_OVERVIEW_PIXEL_COLUMN_STROKES_MEASURED", sourceScale: 0.053 / 256)

if ProcessInfo.processInfo.environment["JARAS_METAL_OFFSCREEN_ONLY"] == "1" { exit(0) }

#if os(macOS)
import AppKit
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let testWindow = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 128, height: 128),
    styleMask: [.borderless], backing: .buffered, defer: false)
testWindow.isReleasedWhenClosed = false
let surface = MetalWaveformSurface()
surface.frame = NSRect(origin: .zero, size: size)
testWindow.contentView = surface
testWindow.orderBack(nil)
let snapshot = MetalWaveformFrame(size: size, strokes: [waveform()])
// Redundant model publications must leave Core Animation idle as well as Metal.
let idleSurface = MetalWaveformSurface()
let idleSnapshot = MetalWaveformFrame(size: size, strokes: (0..<800).map { index in
    var stroke = waveform()
    stroke.clip = CGRect(x: index % 64, y: index / 64, width: 32, height: 16)
    return stroke
})
idleSurface.submit(idleSnapshot)
let idleMask = idleSurface.layer?.mask as! CAShapeLayer
let initialClipPath = idleMask.path!
let idleStart = CACurrentMediaTime()
for _ in 0..<100 { idleSurface.submit(idleSnapshot) }
print(String(format: "METAL_DUPLICATE_800_STROKE_FRAME_MEAN_MS=%.4f", (CACurrentMediaTime() - idleStart) * 10))
precondition(idleMask.path === initialClipPath, "Identical snapshots must preserve the compositor clip path")
surface.submit(snapshot)
let deadline = Date().addingTimeInterval(15)
while surface.submittedFrameCount == 0 && Date() < deadline {
    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
}
precondition(surface.submittedFrameCount > 0, "on-demand MTKView must render a supplied snapshot")
RunLoop.main.run(until: Date().addingTimeInterval(0.15))
let idleCount = surface.submittedFrameCount
for _ in 0..<100 { surface.submit(snapshot) }
RunLoop.main.run(until: Date().addingTimeInterval(0.15))
precondition(surface.isPaused && surface.submittedFrameCount == idleCount,
    "idle and unrelated SwiftUI updates must never continuously redraw the waveform")
for index in 0..<30 {
    surface.submit(MetalWaveformFrame(size: size, strokes: [waveform(translation: SIMD2(20 + Float(index) * 0.1, 50))]))
}
RunLoop.main.run(until: Date().addingTimeInterval(0.2))
precondition(surface.submittedFrameCount > idleCount)
let stopped = surface.submittedFrameCount
RunLoop.main.run(until: Date().addingTimeInterval(0.15))
precondition(surface.submittedFrameCount == stopped)
print(String(format: "METAL_ON_DEMAND_IDLE_AND_LATEST_FRAME_COALESCING_OK submitted=%llu coalesced=%llu encode_ms=%.3f schedule_ms=%.3f",
    surface.submittedFrameCount, surface.coalescedFrameCount, surface.lastEncodeMilliseconds, surface.lastScheduleMilliseconds))

func locatedFrame(origin: CGPoint, scale: Double, revision: Int = 1) -> MetalWaveformFrame {
    MetalWaveformFrame(size: size, strokes: [waveform(scale: SIMD2(Float(scale), 32))],
        coordinateSpace: MetalWaveformCoordinateSpace(documentOrigin: origin, pixelsPerSecond: scale, contentRevision: revision))
}
// Zoom redraws vertices into the current viewport. No cached texture may be
// scaled, including large jumps and immediate reversals before the next layout.
let sharedEngine = MetalWaveformEngine.shared
var nativeZoomTimes: [Double] = []
for scale in [1.0, 200.0, 0.1, 80.0, 2.0, 400.0, 1.0] {
    let before = surface.submittedFrameCount
    let begin = CACurrentMediaTime()
    surface.submit(locatedFrame(origin: CGPoint(x: scale * 12, y: 256), scale: scale))
    nativeZoomTimes.append((CACurrentMediaTime() - begin) * 1000)
    precondition(surface.submittedFrameCount == before + 1,
                 "a coordinate change must submit a current-scale vertex frame immediately")
    precondition(surface.presentedContentFrame == CGRect(origin: .zero, size: size),
                 "zoom must never stretch or translate a previous waveform bitmap")
    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
}
surface.submit(locatedFrame(origin: .zero, scale: 14, revision: 2))
precondition(surface.presentedContentFrame == CGRect(origin: .zero, size: size))
print("METAL_ZOOM_REDRAWS_SOURCE_VERTICES_WITHOUT_TEXTURE_REPROJECTION_OK ms=\(nativeZoomTimes)")

// Read the compositor's actual window pixels. Rendering into an offscreen MTL
// texture alone cannot catch MTKView handing its delegate a previous-size
// drawable after a viewport resize.
func visibleWhitePixels() -> Int? {
    guard let image = CGWindowListCreateImage(.null, .optionIncludingWindow,
        CGWindowID(testWindow.windowNumber), [.boundsIgnoreFraming, .bestResolution]) else { return nil }
    var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
    bytes.withUnsafeMutableBytes { raw in
        let context = CGContext(data: raw.baseAddress, width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    }
    return stride(from: 0, to: bytes.count, by: 4).reduce(0) { count, offset in
        count + (bytes[offset] > 220 && bytes[offset + 1] > 220 && bytes[offset + 2] > 220 ? 1 : 0)
    }
}
let filledInterval = TimelineAudioWaveform.VertexBlock(channels: [[SIMD2<Float>(0, -0.5), SIMD2<Float>(1, 0.5)]],
    start: 0, end: 1, step: 1, rate: 1, key: "resizing-filled-viewport", isPeakEnvelope: true)
func resizedFrame(_ width: CGFloat) -> MetalWaveformFrame {
    let rect = CGRect(x: 0, y: 0, width: width, height: size.height)
    return MetalWaveformFrame(size: rect.size, strokes: [MetalWaveformStroke(block: filledInterval,
        channel: 0, scale: SIMD2(Float(width), 64), translation: SIMD2(0, 64), clip: rect,
        color: SIMD4(repeating: 1), itemRect: rect, itemCornerRadius: 0)],
        coordinateSpace: MetalWaveformCoordinateSpace(documentOrigin: .zero, pixelsPerSecond: 1, contentRevision: 4))
}
testWindow.backgroundColor = .black
surface.submit(resizedFrame(512))
RunLoop.main.run(until: Date().addingTimeInterval(0.1))
if let baseline = visibleWhitePixels(), baseline > 0 {
    var counts: [Int] = [baseline]
    for width: CGFloat in [128, 300, 160, 128, 512, 128] {
        surface.submit(resizedFrame(width))
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        let count = visibleWhitePixels() ?? 0
        counts.append(count)
        precondition(abs(count - baseline) <= max(4, baseline / 100),
                     "resizing a Metal viewport must not clip/blank its displayed waveform: baseline=\(baseline), actual=\(count), width=\(width)")
    }
    print("METAL_NATIVE_DRAWABLE_RESIZE_VISIBLE_PIXEL_COVERAGE_OK pixels=\(counts)")
} else { print("METAL_NATIVE_DRAWABLE_RESIZE_PIXEL_CAPTURE_UNAVAILABLE") }
// Regression for the visible failure: a large zoom jump must not leave any
// waveform pixels before/after the item's current clipping rectangle.
func nativeWhiteBounds() -> CGRect? {
    guard let image = CGWindowListCreateImage(.null, .optionIncludingWindow,
        CGWindowID(testWindow.windowNumber), [.boundsIgnoreFraming, .bestResolution]) else { return nil }
    var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
    bytes.withUnsafeMutableBytes { raw in
        let context = CGContext(data: raw.baseAddress, width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    }
    var left = image.width, right = -1, top = image.height, bottom = -1
    for y in 0..<image.height { for x in 0..<image.width {
        let i = (y * image.width + x) * 4
        if bytes[i] > 220 && bytes[i + 1] > 220 && bytes[i + 2] > 220 {
            left = min(left, x); right = max(right, x); top = min(top, y); bottom = max(bottom, y)
        }
    } }
    guard right >= left else { return .null }
    return CGRect(x: Double(left) / Double(image.width) * 128,
                  y: Double(top) / Double(image.height) * 128,
                  width: Double(right - left + 1) / Double(image.width) * 128,
                  height: Double(bottom - top + 1) / Double(image.height) * 128)
}
let itemClip = CGRect(x: 64, y: 32, width: 32, height: 64)
for zoom in [1.0, 100.0, 0.1, 2800.0, 2.0] {
    surface.submit(MetalWaveformFrame(size: size, strokes: [MetalWaveformStroke(block: filledInterval,
        channel: 0, scale: SIMD2(128, 64), translation: SIMD2(0, 64), clip: itemClip,
        color: SIMD4(repeating: 1), itemRect: itemClip, itemCornerRadius: 0)],
        coordinateSpace: MetalWaveformCoordinateSpace(documentOrigin: CGPoint(x: zoom * 10, y: 0),
            pixelsPerSecond: zoom, contentRevision: 8)))
    RunLoop.main.run(until: Date().addingTimeInterval(0.06))
    if let visible = nativeWhiteBounds() {
        precondition(!visible.isNull && visible.width >= 30 && visible.minX >= 63 && visible.maxX <= 97,
                     "zoom must keep the complete sharp waveform inside its current item: \(visible)")
    }
}
print("METAL_NATIVE_HIGH_ZOOM_REVERSALS_STAY_INSIDE_ITEM_PIXEL_BOUNDS_OK")
let beforeEmpty = surface.submittedFrameCount
for index in 0..<120 {
    surface.submit(MetalWaveformFrame(size: CGSize(width: 128 + index, height: 128), strokes: [],
        coordinateSpace: .init(documentOrigin: CGPoint(x: index * 512, y: index * 256),
            pixelsPerSecond: Double(index + 1), contentRevision: 90 + index)))
}
RunLoop.main.run(until: Date().addingTimeInterval(0.15))
precondition(surface.submittedFrameCount == beforeEmpty, "empty zoom/scroll must not acquire or clear any Metal drawable")
precondition(surface.subviews.first?.alphaValue == 0, "old waveform is hidden immediately on deletion or empty viewport")
if let pixels = visibleWhitePixels() { precondition(pixels == 0, "empty viewport must not retain old waveform pixels") }
surface.submit(resizedFrame(128))
RunLoop.main.run(until: Date().addingTimeInterval(0.08))
precondition(surface.submittedFrameCount == beforeEmpty + 1 && surface.subviews.first?.alphaValue == 1,
    "returning to audio must present the new waveform immediately")
if let pixels = visibleWhitePixels() { precondition(pixels > 0, "waveform returns after an empty viewport") }
// A delayed fine-detail replacement must never resurrect deleted audio.
var detailReplacement = resizedFrame(128)
var replacementStroke = detailReplacement.strokes[0]
replacementStroke.lineWidth = 1.9
detailReplacement = MetalWaveformFrame(size: detailReplacement.size, strokes: [replacementStroke], coordinateSpace: detailReplacement.coordinateSpace)
surface.submit(detailReplacement)
surface.submit(MetalWaveformFrame(size: size, strokes: []))
RunLoop.main.run(until: Date().addingTimeInterval(0.15))
precondition(surface.subviews.first?.alphaValue == 0)
if let pixels = visibleWhitePixels() { precondition(pixels == 0) }
print("METAL_EMPTY_VIEWPORT_ZERO_SUBMISSIONS_NO_STALE_PIXELS_AND_AUDIO_RETURN_OK")
let fillBefore = surface.submittedFrameCount
surface.submit(MetalWaveformFrame(size: size, strokes: [], items: [decoration]))
RunLoop.main.run(until: Date().addingTimeInterval(0.08))
precondition(surface.submittedFrameCount == fillBefore + 1 && surface.subviews.first?.alphaValue == 1,
    "fill-only surface presents the item before PCM readiness")
surface.submit(MetalWaveformFrame(size: size, strokes: []))
precondition(surface.subviews.first?.alphaValue == 0, "deleting the last item hides its GPU fill immediately")
print("METAL_NATIVE_FILL_ONLY_PRESENT_AND_DELETE_OK")
// The compositor must adopt item clipping synchronously, before a queued
// drawable can present pixels belonging to the previous item geometry.
let maskDestination = CGRect(x: 75, y: 20, width: 25, height: 70)
surface.submit(MetalWaveformFrame(size: size, strokes: [MetalWaveformStroke(block: filledInterval,
    channel: 0, scale: SIMD2(128, 64), translation: SIMD2(0, 64), clip: maskDestination,
    color: SIMD4(repeating: 1), itemRect: maskDestination)],
    coordinateSpace: .init(documentOrigin: .zero, pixelsPerSecond: 100, contentRevision: 101)))
let currentMask = (surface.layer?.mask as? CAShapeLayer)?.path
precondition(currentMask?.contains(CGPoint(x: 85, y: 50)) == true)
precondition(currentMask?.contains(CGPoint(x: 30, y: 50)) == false,
    "current item clips must reject stale drawable pixels before presentation")
print("METAL_COMPOSITOR_ITEM_MASK_UPDATES_BEFORE_DRAWABLE_PRESENTATION_OK")
testWindow.close()

#endif
