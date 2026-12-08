import SwiftUI
import AudioToolbox

/// Display both non-destructive item gain stages without rewriting source peaks.
enum WaveformAmplitude {
    /// Signed PCM uses one half of the channel lane in each direction from zero.
    /// ±1 (0 dBFS) reaches the lane border, after its half-point clipping inset.
    static func fullScale(channelHeight: Double) -> Double { max(0, channelHeight - 1) / 2 }

    static func panGain(_ pan: Double?, channel: Int, channels: Int) -> Double {
        let pan = min(1, max(-1, pan ?? 0))
        guard channels > 1 else { return 1 }
        return channel == 0 && pan > 0 ? 1 - pan : channel == 1 && pan < 0 ? 1 + pan : 1
    }
    static func gain(item: Double?, normalization: Double?, maximumItemGain: Double, inverted: Bool = false) -> Double {
        min(maximumItemGain, max(0, item ?? 1)) * max(0, normalization ?? 1) * (inverted ? -1 : 1)
    }
}

import AVFoundation
import Accelerate
import Darwin

/// The signed 16-bit RPKL peak scale documented by Cockos. Drawing caches
/// retain two values per interval; audio playback never uses quantized peaks.
enum WaveformPeakCodec {
    static func encode(_ value: Float) -> Int16 {
        guard value.isFinite else { return 0 }
        let magnitude = abs(value)
        let encoded = magnitude <= 1 ? magnitude * 24576 : 24576 + 1024 * log2(magnitude)
        return Int16(max(-32768, min(32767, (value < 0 ? -encoded : encoded).rounded())))
    }
    static func decode(_ value: Int16) -> Float {
        let magnitude = abs(Int(value))
        let decoded = magnitude <= 24576 ? Float(magnitude) / 24576 : exp2(Float(magnitude - 24576) / 1024)
        return value < 0 ? -decoded : decoded
    }
}

/// Dense curves keep their existing weight; resolved source samples become a
/// thin contour without a width jump at a power-of-two geometry transition.
enum TimelineWaveformRasterScale {
    /// The peak cache historically targets half a point. Convert the physical
    /// pixel budget into that coordinate system without rescaling its vertices.
    static func cacheScale(_ scale: Double, pixelDensity: Double) -> Double {
        let density = pixelDensity.isFinite ? min(8, max(1, pixelDensity)) : 1
        return scale * density / 2
    }
}

enum TimelineWaveformStrokeStyle {
    static func lineWidth(sampleRate: Double, pixelsPerSecond: Double) -> Double {
        guard sampleRate.isFinite, sampleRate > 0, pixelsPerSecond.isFinite, pixelsPerSecond > 0 else { return 2 }
        let samplesPerPoint = max(1, sampleRate / pixelsPerSecond)
        let progress = min(1, max(0, (8 - log2(samplesPerPoint)) / 6))
        let smooth = progress * progress * (3 - 2 * progress)
        return 2 - smooth
    }
}

/// A bounded number of decoder owners prepare independent files concurrently.
/// Results and completion notifications retain input order and monotonic progress;
/// no preparation is left running after this function returns.
enum WaveformPreparation {
    static func map<Input, Output>(_ inputs: [Input],
                                   concurrency: Int = min(4, max(1, ProcessInfo.processInfo.activeProcessorCount - 1)),
                                   progress: (Int, Int) -> Void = { _, _ in },
                                   transform: (Input) -> Output) -> [Output] {
        guard !inputs.isEmpty else { return [] }
        let lock = NSLock()
        var next = 0, completed = 0
        var results = Array<Output?>(repeating: nil, count: inputs.count)
        DispatchQueue.concurrentPerform(iterations: min(max(1, concurrency), inputs.count)) { _ in
            while true {
                lock.lock()
                guard next < inputs.count else { lock.unlock(); return }
                let index = next; next += 1
                lock.unlock()
                let result = autoreleasepool { transform(inputs[index]) }
                lock.lock()
                results[index] = result; completed += 1
                progress(completed, inputs.count)
                lock.unlock()
            }
        }
        return results.map { $0! }
    }
}

/// Project peak indices and a small complete overview are prepared before display.
/// Unprepared/live sources use viewport blocks independently of playback.
/// Immutable source geometry is shared by duplicates and zoom levels.
final class TimelineAudioWaveform: ObservableObject {
    static let shared = TimelineAudioWaveform()
    static let blockFrames = 65_536
    static let peakFramesPerInterval = 256
    static func diskCacheURL(_ url: URL) -> URL { WaveformSource.cacheURL(url) }
    static func hasCurrentPeakFile(_ url: URL) -> Bool { WaveformSource.hasCurrentPeakFile(url) }
    @Published private(set) var revision: UInt64 = 0
    @Published private(set) var preparingSourcePaths = Set<String>()
    private var failedSourceKeys: [String: TimeInterval] = [:]

    /// Hash the (often long, Unicode) source path/version once per header.
    /// Project source/overview lookups share this identity, so they avoid
    /// repeating Unicode normalization on every zoom frame. Block lookups hash
    /// only its cached hash and coordinates without bridging a fresh NSString.
    fileprivate final class VertexSource: Hashable {
        let prefix: String
        let hash: Int
        let labelPrefix: String
        init(_ prefix: String) {
            self.prefix = prefix; hash = prefix.hashValue
            // Buffer labels are cache identifiers, not file paths. Encode the
            // canonical source once so every block can hash ASCII directly,
            // instead of repeating Unicode normalization during a cold zoom.
            // Unlike a hash-only label, this encoding cannot alias two sources.
            labelPrefix = Data(prefix.precomposedStringWithCanonicalMapping.utf8).base64EncodedString()
        }
        func hash(into hasher: inout Hasher) { hasher.combine(hash) }
        static func == (lhs: VertexSource, rhs: VertexSource) -> Bool {
            lhs === rhs || lhs.prefix == rhs.prefix
        }
    }
    private final class VertexKey: NSObject {
        let source: VertexSource
        let start: Int64
        let span: Int
        let step: Int
        private let cachedHash: Int
        init(source: VertexSource, start: Int64, span: Int, step: Int) {
            self.source = source; self.start = start; self.span = span; self.step = step
            var hasher = Hasher()
            hasher.combine(source.hash); hasher.combine(start); hasher.combine(span); hasher.combine(step)
            cachedHash = hasher.finalize()
        }
        override var hash: Int { cachedHash }
        override func isEqual(_ object: Any?) -> Bool {
            guard let other = object as? VertexKey else { return false }
            return start == other.start && span == other.span && step == other.step &&
                (source === other.source || source.prefix == other.source.prefix)
        }
        var label: String { "vertices:\(source.labelPrefix):\(start):\(span):\(step)" }
    }

    final class Header: NSObject {
        let rate: Double
        let frames: Int64
        let channels: Int
        let sourcePath: String?
        let cachePrefix: String?
        fileprivate let vertexSource: VertexSource?
        let checkedAt = ProcessInfo.processInfo.systemUptime
        init(rate: Double, frames: Int64, channels: Int = 1, sourcePath: String? = nil, sourceVersion: String? = nil) {
            self.rate = rate; self.frames = frames; self.channels = channels
            self.sourcePath = sourcePath
            cachePrefix = sourcePath.map { "\($0):\(frames):\(rate):\(sourceVersion ?? "")" }
            vertexSource = cachePrefix.map(VertexSource.init)
        }
    }
    /// Immutable samples backed by owned Float storage or one frozen
    /// decoder buffer. A copied channel retains its owner independently of PCM.
    final class PCMChannel: RandomAccessCollection {
        typealias Index = Int
        typealias Element = Float
        private let retainedOwner: AVAudioPCMBuffer?
        private let allocation: UnsafeMutablePointer<Float>?
        private let pointer: UnsafePointer<Float>
        let count: Int
        var startIndex: Int { 0 }
        var endIndex: Int { count }
        init(_ values: [Float]) {
            let allocated = UnsafeMutablePointer<Float>.allocate(capacity: Swift.max(1, values.count))
            if !values.isEmpty {
                values.withUnsafeBufferPointer { allocated.initialize(from: $0.baseAddress!, count: values.count) }
            }
            retainedOwner = nil; allocation = allocated; pointer = UnsafePointer(allocated); count = values.count
        }
        fileprivate init(count: Int, initialize: (UnsafeMutableBufferPointer<Float>) -> Void) {
            let allocated = UnsafeMutablePointer<Float>.allocate(capacity: Swift.max(1, count))
            initialize(UnsafeMutableBufferPointer(start: allocated, count: count))
            retainedOwner = nil; allocation = allocated; pointer = UnsafePointer(allocated); self.count = count
        }
        fileprivate init(buffer: AVAudioPCMBuffer, pointer: UnsafePointer<Float>, count: Int) {
            retainedOwner = buffer; allocation = nil; self.pointer = pointer; self.count = count
        }
        deinit { if let allocation { allocation.deinitialize(count: count); allocation.deallocate() } }
        /// Immutable extrema positions relative to groups of eight samples.
        /// 255 marks a group containing only NaNs; scalar comparison ignores it.
        fileprivate final class ExtremaIndex {
            private let allocation: UnsafeMutablePointer<SIMD2<UInt8>>
            let pairs: UnsafePointer<SIMD2<UInt8>>
            let count: Int
            init(_ source: UnsafeBufferPointer<Float>) {
                count = source.count / 8
                allocation = .allocate(capacity: Swift.max(1, count))
                pairs = UnsafePointer(allocation)
                for group in 0..<count {
                    let first = group * 8
                    var initial = 0
                    if source[first].isNaN {
                        repeat { initial += 1 } while initial < 8 && source[first + initial].isNaN
                    }
                    var low = UInt8(initial), high = UInt8(initial)
                    if initial < 8 {
                        var lowValue = source[first + initial], highValue = lowValue
                        for delta in (initial + 1)..<8 {
                            let value = source[first + delta]
                            if value < lowValue { low = UInt8(delta); lowValue = value }
                            if value > highValue { high = UInt8(delta); highValue = value }
                        }
                    } else { low = 255; high = 255 }
                    allocation.advanced(by: group).initialize(to: SIMD2(low, high))
                }
            }
            deinit { allocation.deinitialize(count: count); allocation.deallocate() }
        }
        private let extremaLock = NSLock()
        private var storedExtrema: ExtremaIndex?
        /// Charge the maximum summary bytes before NSCache takes ownership.
        /// Tiny pages cannot have a complete group and never allocate an index.
        fileprivate var extremaReservedBytes: Int { (count / 8) * MemoryLayout<SIMD2<UInt8>>.stride }
        fileprivate func extremaIndex() -> ExtremaIndex? {
            guard count >= 8 else { return nil }
            extremaLock.lock(); defer { extremaLock.unlock() }
            if let existing = storedExtrema { return existing }
            let result = ExtremaIndex(contiguousSamples)
            storedExtrema = result
            return result
        }
        /// The caller must retain this channel while accessing these samples.
        fileprivate var contiguousSamples: UnsafeBufferPointer<Float> {
            UnsafeBufferPointer(start: pointer, count: count)
        }
        @inline(__always) subscript(index: Int) -> Float {
            precondition(index >= 0 && index < count)
            return withExtendedLifetime(self) { pointer[index] }
        }
        @inline(__always) func index(after index: Int) -> Int { index + 1 }
        @inline(__always) func index(before index: Int) -> Int { index - 1 }
        @inline(__always) func withUnsafeBufferPointer<Result>(_ body: (UnsafeBufferPointer<Float>) throws -> Result) rethrows -> Result {
            try withExtendedLifetime(self) { try body(UnsafeBufferPointer(start: pointer, count: count)) }
        }
        @inline(__always) func withContiguousStorageIfAvailable<Result>(_ body: (UnsafeBufferPointer<Float>) throws -> Result) rethrows -> Result? {
            try withUnsafeBufferPointer(body)
        }
    }
    final class PCM: NSObject {
        let channels: [PCMChannel]
        /// The mixed display channel is prepared only once per frozen page.
        let waveformChannels: [PCMChannel]
        let cost: Int
        private static func displayChannels(_ channels: [PCMChannel]) -> [PCMChannel] {
            guard channels.count > 1 else { return channels }
            let count = min(channels[0].count, channels[1].count)
            let mono = PCMChannel(count: count) { output in
                channels[0].withUnsafeBufferPointer { left in
                    channels[1].withUnsafeBufferPointer { right in
                        for index in 0..<count {
                            output.baseAddress!.advanced(by: index).initialize(to: (left[index] + right[index]) * 0.5)
                        }
                    }
                }
            }
            return channels + [mono]
        }
        init(channels: [[Float]]) {
            self.channels = channels.map(PCMChannel.init)
            waveformChannels = Self.displayChannels(self.channels)
            cost = waveformChannels.reduce(0) { $0 + $1.count * MemoryLayout<Float>.stride + $1.extremaReservedBytes }
        }
        /// Only a complete contiguous Float32 decode can be retained directly.
        /// Interleaved data and synthetic MP3 padding keep their existing copy.
        fileprivate init?(retaining buffer: AVAudioPCMBuffer, frames: Int) {
            guard frames > 0, frames == Int(buffer.frameLength), frames <= Int(buffer.frameCapacity),
                  buffer.format.commonFormat == .pcmFormatFloat32, buffer.stride == 1,
                  let pointers = buffer.floatChannelData else { return nil }
            let channelCount = Int(buffer.format.channelCount)
            channels = (0..<channelCount).map { PCMChannel(buffer: buffer, pointer: UnsafePointer(pointers[$0]), count: frames) }
            waveformChannels = Self.displayChannels(channels)
            // A short EOF page still retains its full decoder allocation.
            let rawBytes = Int(buffer.frameCapacity) * channelCount * MemoryLayout<Float>.stride
            cost = rawBytes + (channelCount > 1 ? frames * MemoryLayout<Float>.stride : 0) +
                waveformChannels.reduce(0) { $0 + $1.extremaReservedBytes }
        }
    }
    /// A view over shared decoder pages, including its endpoint sample. The
    /// vertices consume these slices directly; no per-LOD PCM copy is retained.
    struct PCMView {
        struct Slice {
            let page: PCM
            let range: Range<Int>
        }
        let slices: [Slice]
        var count: Int { slices.reduce(0) { $0 + $1.range.count } }
    }
    /// Keep extrema at their actual sample positions, in time order. A coarser
    /// level removes subpixel detail; it never moves a peak to a bucket boundary.
    struct Sample {
        let frame: Int
        let value: Float
    }
    struct Bucket {
        var first: Sample?
        var last: Sample?
        var minimum: Sample?
        var maximum: Sample?
        mutating func include(first: Sample, last: Sample, minimum: Sample, maximum: Sample) {
            if self.first == nil { self.first = first }
            self.last = last
            if self.minimum == nil || minimum.value < self.minimum!.value { self.minimum = minimum }
            if self.maximum == nil || maximum.value > self.maximum!.value { self.maximum = maximum }
        }
        func append(to path: inout Path, rate: Double, previous: inout Int, final: Bool) {
            guard let first, let last, let minimum, let maximum else { return }
            func append(_ sample: Sample) {
                guard sample.frame > previous else { return }
                let point = CGPoint(x: Double(sample.frame) / rate, y: -CGFloat(sample.value))
                if previous < 0 { path.move(to: point) } else { path.addLine(to: point) }
                previous = sample.frame
            }
            append(first)
            if minimum.frame < maximum.frame { append(minimum); append(maximum) }
            else { append(maximum); append(minimum) }
            append(last)
        }
    }
    final class Geometry: NSObject {
        let paths: [Path]
        let step: Int
        let start: Int64
        let end: Int64
        let rate: Double
        let cost: Int
        let isPeakEnvelope: Bool
        init(vertices: VertexBlock) {
            isPeakEnvelope = vertices.isPeakEnvelope
            step = vertices.step; start = vertices.start; end = vertices.end; rate = vertices.rate
            cost = vertices.cost * 3
            paths = vertices.channels.map { points in
                var path = Path()
                if vertices.isPeakEnvelope {
                    for index in stride(from: 0, to: points.count - 1, by: 2) {
                        let a = points[index], b = points[index + 1]
                        let high = min(a.y, b.y), low = max(a.y, b.y)
                        var leftHigh = high, leftLow = low, rightHigh = high, rightLow = low
                        if index >= 2, points[index - 1].x == a.x {
                            leftHigh = (high + min(points[index - 2].y, points[index - 1].y)) * 0.5
                            leftLow = (low + max(points[index - 2].y, points[index - 1].y)) * 0.5
                        }
                        if index + 3 < points.count, points[index + 2].x == b.x {
                            rightHigh = (high + min(points[index + 2].y, points[index + 3].y)) * 0.5
                            rightLow = (low + max(points[index + 2].y, points[index + 3].y)) * 0.5
                        }
                        let left = Double(a.x) / vertices.rate, right = Double(b.x) / vertices.rate, center = (left + right) * 0.5
                        path.move(to: CGPoint(x: left, y: Double(leftHigh)))
                        path.addLine(to: CGPoint(x: center, y: Double(high)))
                        path.addLine(to: CGPoint(x: right, y: Double(rightHigh)))
                        path.addLine(to: CGPoint(x: right, y: Double(rightLow)))
                        path.addLine(to: CGPoint(x: center, y: Double(low)))
                        path.addLine(to: CGPoint(x: left, y: Double(leftLow)))
                        path.closeSubpath()
                    }
                    return path
                }
                for (index, point) in points.enumerated() {
                    let value = CGPoint(x: Double(point.x) / vertices.rate, y: Double(point.y))
                    if index == 0 { path.move(to: value) } else { path.addLine(to: value) }
                }
                return path
            }
        }
        init(buckets: [[Bucket]], start: Int64, rate: Double, frames: Int64, span: Int, step: Int) {
            isPeakEnvelope = false
            self.step = step
            self.start = start; self.end = start + min(Int64(span), frames); self.rate = rate
            cost = buckets.reduce(0) { $0 + $1.count * 4 * 24 }
            paths = buckets.map { channel in
                var path = Path(), previous = -1
                for (index, bucket) in channel.enumerated() { bucket.append(to: &path, rate: rate, previous: &previous, final: index == channel.count - 1) }
                return path
            }
        }
        init(pcm: PCM, start: Int64, rate: Double, step: Int, span: Int) {
            isPeakEnvelope = false
            self.step = step
            self.start = start; self.end = start + Int64(min(span, pcm.channels.first?.count ?? 0)); self.rate = rate
            cost = pcm.channels.count * (span / step + 2) * (step == 1 ? 24 : 96)
            let channels = pcm.waveformChannels
            paths = channels.map { source in
                // Share exactly one source sample with the next block.
                let count = min(source.count, span + 1)
                var path = Path(), previous = -1
                guard count > 0 else { return path }
                if step == 1 {
                    path.move(to: CGPoint(x: 0, y: -CGFloat(source[0])))
                    for index in 1..<count {
                        path.addLine(to: CGPoint(x: Double(index) / rate, y: -CGFloat(source[index])))
                    }
                } else {
                    for index in stride(from: 0, to: count, by: step) {
                        let last = min(count, index + step) - 1
                        var low = index, high = index
                        for frame in index...last {
                            if source[frame] < source[low] { low = frame }
                            if source[frame] > source[high] { high = frame }
                        }
                        let bucket = Bucket(first: Sample(frame: index, value: source[index]), last: Sample(frame: last, value: source[last]), minimum: Sample(frame: low, value: source[low]), maximum: Sample(frame: high, value: source[high]))
                        bucket.append(to: &path, rate: rate, previous: &previous, final: last == count - 1)
                    }
                }
                return path
            }
        }
    }

    /// GPU-ready source data. These vertices are prepared once on a worker and
    /// shared by every instance of an audio source; zoom only changes uniforms.
    /// x is a frame offset relative to `start`, y is the signed inverted sample.
    final class VertexBlock: NSObject {
        let channels: [[SIMD2<Float>]]
        let start: Int64
        let end: Int64
        let step: Int
        let rate: Double
        let key: String
        let keyHash: Int
        let isPeakEnvelope: Bool
        var cost: Int { channels.reduce(0) { $0 + $1.count * MemoryLayout<SIMD2<Float>>.stride } }

        convenience init(channels: [[SIMD2<Float>]], start: Int64, end: Int64, step: Int, rate: Double, key: String, isPeakEnvelope: Bool = false) {
            let compacted = channels.map { points in
                if isPeakEnvelope { return points }
                // Silence and constant plateaus have one exact straight segment;
                // retaining thousands of coincident capsules wastes GPU fill when
                // many items become visible while zooming out.
                guard points.count > 2 else { return points }
                var result: [SIMD2<Float>] = []; result.reserveCapacity(min(points.count, 256))
                for point in points {
                    if result.count >= 2, result[result.count - 1].y == point.y, result[result.count - 2].y == point.y {
                        result[result.count - 1] = point
                    } else { result.append(point) }
                }
                // Release unused storage for silent blocks as well as vertices.
                return result.count < points.count / 2 ? result.withUnsafeBufferPointer { Array($0) } : result
            }
            self.init(compactedChannels: compacted, start: start, end: end, step: step, rate: rate, key: key, isPeakEnvelope: isPeakEnvelope)
        }
        private init(compactedChannels: [[SIMD2<Float>]], start: Int64, end: Int64, step: Int, rate: Double, key: String, isPeakEnvelope: Bool = false) {
            channels = compactedChannels
            self.isPeakEnvelope = isPeakEnvelope
            self.start = start; self.end = end
            self.step = step; self.rate = rate; self.key = key
            keyHash = key.hashValue
        }
        /// Raster-only envelope; retain the source's exact PCM vertices for
        /// cache coverage, fine-detail transitions and sample-level inspection.
        lazy var rasterEnvelope: VertexBlock = {
            guard !isPeakEnvelope, step > 1 else { return self }
            let intervals = channels.map { points -> [SIMD2<Float>] in
                var result: [SIMD2<Float>] = []
                var first: Float = -1, low: Float = 0, high: Float = 0
                func flush() {
                    guard first >= 0 else { return }
                    result.append(SIMD2(first, low))
                    result.append(SIMD2(min(Float(end - start), first + Float(step)), high))
                }
                for point in points {
                    let bucket = floor(point.x / Float(step)) * Float(step)
                    if bucket != first {
                        flush(); first = bucket; low = point.y; high = point.y
                    } else { low = min(low, point.y); high = max(high, point.y) }
                }
                flush()
                return result
            }
            return VertexBlock(channels: intervals, start: start, end: end,
                step: step, rate: rate, key: key + ":raster-envelope-v1", isPeakEnvelope: true)
        }()
        convenience init(buckets: [[Bucket]], start: Int64, end: Int64, step: Int, rate: Double, key: String) {
            let channels = buckets.map { buckets -> [SIMD2<Float>] in
                var vertices: [SIMD2<Float>] = []
                vertices.reserveCapacity(buckets.count * 4)
                var previous = -1
                func append(_ sample: Sample?) {
                    guard let sample, sample.frame > previous else { return }
                    vertices.append(SIMD2(Float(sample.frame), -sample.value)); previous = sample.frame
                }
                for bucket in buckets {
                    append(bucket.first)
                    if let low = bucket.minimum, let high = bucket.maximum {
                        if low.frame < high.frame { append(low); append(high) }
                        else { append(high); append(low) }
                    }
                    append(bucket.last)
                }
                return vertices
            }
            self.init(channels: channels, start: start, end: end, step: step, rate: rate, key: key)
        }
        convenience init(pcm: PCM, start: Int64, span: Int, step: Int, rate: Double, key: String) {
            let view = PCMView(slices: [PCMView.Slice(page: pcm, range: 0..<(pcm.channels.first?.count ?? 0))])
            self.init(pages: view, start: start, span: span, step: step, rate: rate, key: key)
        }
        convenience init(pages: PCMView, start: Int64, span: Int, step: Int, rate: Double, key: String) {
            let frameCount = pages.count
            let channels = (0..<(pages.slices.first?.page.waveformChannels.count ?? 0)).map { channel -> [SIMD2<Float>] in
                let count = min(frameCount, span + 1)
                guard count > 0 else { return [] }
                var vertices: [SIMD2<Float>] = []
                vertices.reserveCapacity(step == 1 ? count : (count / step + 1) * 4)
                var previous = -1, uncompressedCount = 0
                func append(_ frame: Int, _ value: Float) {
                    guard frame > previous else { return }
                    let point = SIMD2(Float(frame), -value)
                    let last = vertices.count - 1
                    // Compact exact plateaus as points are emitted. The old
                    // path allocated and scanned the entire curve a second time.
                    if last >= 1, vertices[last].y == point.y, vertices[last - 1].y == point.y {
                        vertices[last] = point
                    } else { vertices.append(point) }
                    previous = frame; uncompressedCount += 1
                }
                var consumed = 0
                var first = 0, low = 0, high = 0
                var firstValue: Float = 0, lowValue: Float = 0, highValue: Float = 0
                for slice in pages.slices {
                    guard consumed < count else { break }
                    let storage = slice.page.waveformChannels[channel]
                    precondition(slice.range.lowerBound >= 0 && slice.range.upperBound <= storage.count)
                    let source = storage.contiguousSamples
                    let extrema = step >= 8 ? storage.extremaIndex() : nil
                    defer { withExtendedLifetime(storage) {} }
                    do {
                        var offset = slice.range.lowerBound
                        let end = min(slice.range.upperBound, offset + count - consumed)
                        if step == 1 {
                            while offset < end {
                                append(consumed, source[offset])
                                offset += 1; consumed += 1
                            }
                            continue
                        }
                        while offset < end {
                            let inBucket = consumed - first
                            if inBucket == 0 {
                                low = consumed; high = consumed
                                firstValue = source[offset]; lowValue = firstValue; highValue = firstValue
                            }
                            let length = min(step - inBucket, end - offset)
                            if let extrema {
                                var index = 0
                                while index < length && (offset + index) & 7 != 0 {
                                    let value = source[offset + index]
                                    if value < lowValue { low = consumed + index; lowValue = value }
                                    if value > highValue { high = consumed + index; highValue = value }
                                    index += 1
                                }
                                while index + 8 <= length {
                                    let pair = extrema.pairs[(offset + index) / 8]
                                    if pair.x != 255 {
                                        let position = index + Int(pair.x)
                                        let value = source[offset + position]
                                        if value < lowValue { low = consumed + position; lowValue = value }
                                    }
                                    if pair.y != 255 {
                                        let position = index + Int(pair.y)
                                        let value = source[offset + position]
                                        if value > highValue { high = consumed + position; highValue = value }
                                    }
                                    index += 8
                                }
                                while index < length {
                                    let value = source[offset + index]
                                    if value < lowValue { low = consumed + index; lowValue = value }
                                    if value > highValue { high = consumed + index; highValue = value }
                                    index += 1
                                }
                            } else {
                                for index in 0..<length {
                                    let value = source[offset + index]
                                    if value < lowValue { low = consumed + index; lowValue = value }
                                    if value > highValue { high = consumed + index; highValue = value }
                                }
                            }
                            offset += length; consumed += length
                            if consumed - first == step || consumed == count {
                                append(first, firstValue)
                                if low < high { append(low, lowValue); append(high, highValue) }
                                else { append(high, highValue); append(low, lowValue) }
                                append(consumed - 1, source[offset - 1])
                                first = consumed
                            }
                        }
                    }
                }
                return vertices.count < uncompressedCount / 2 ? vertices.withUnsafeBufferPointer { Array($0) } : vertices
            }
            self.init(compactedChannels: channels, start: start, end: start + Int64(min(span, frameCount)), step: step, rate: rate, key: key)
        }
    }
    struct VertexDrawing {
        let blocks: [VertexBlock]
        let complete: Bool
        let requestedStep: Int
    }

    private let vertexBlocks = NSCache<VertexKey, VertexBlock>()
    private let headers = NSCache<NSString, Header>()
    private final class HeaderAlias: NSObject {
        let url: URL
        let path: String
        init(url: URL, path: String) { self.url = url; self.path = path }
    }
    private let headerAliases = NSCache<NSString, HeaderAlias>()
    private let pcm = NSCache<NSString, PCM>()
    private let geometries = NSCache<NSString, Geometry>()
    private let joinedDrawings = NSCache<NSString, RetainedDrawing>()
    // Weak entries point into the existing byte-bounded drawing caches. They
    // never retain an extra waveform merely because the viewport once used it.
    private let coverageLock = NSLock()
    private var coverageDrawings: [String: [DrawingCoverage]] = [:]
    private final class VertexOverview: NSObject {
        let levels: [Int: [VertexBlock]]
        var cost: Int { levels.values.reduce(0) { $0 + $1.reduce(0) { $0 + $1.cost } } }
        init(_ levels: [Int: [VertexBlock]]) { self.levels = levels }
    }
    // Keep complete lightweight source overviews independently of detail-block
    // churn, so a zoom never exposes audio one newly decoded block at a time.
    private let vertexOverviews = NSCache<NSString, VertexOverview>()
    private let projectCacheLock = NSLock()
    private var projectHeaders: [String: Header] = [:]
    private var projectOverviews: [VertexSource: VertexOverview] = [:]
    private var projectSources: [VertexSource: WaveformSource] = [:]
    private func pinnedSource(_ identity: VertexSource) -> WaveformSource? {
        projectCacheLock.lock(); defer { projectCacheLock.unlock() }
        return projectSources[identity]
    }
    private func pinnedHeader(_ path: String) -> Header? {
        projectCacheLock.lock(); defer { projectCacheLock.unlock() }
        return projectHeaders[path]
    }
    private func pinnedOverview(_ identity: VertexSource) -> VertexOverview? {
        projectCacheLock.lock(); defer { projectCacheLock.unlock() }
        return projectOverviews[identity]
    }
    private func installProjectCache(headers: [String: Header], overviews: [VertexSource: VertexOverview], sources: [VertexSource: WaveformSource]) {
        projectCacheLock.lock(); defer { projectCacheLock.unlock() }
        projectHeaders = headers; projectOverviews = overviews
        projectSources = sources
    }
    private func retainPreparedSource(_ source: WaveformSource, header: Header, overview: VertexOverview) {
        guard let path = header.sourcePath, let identity = header.vertexSource else { return }
        projectCacheLock.lock(); defer { projectCacheLock.unlock() }
        if let previous = projectHeaders[path]?.vertexSource, previous != identity {
            projectSources.removeValue(forKey: previous)
            projectOverviews.removeValue(forKey: previous)
        }
        projectHeaders[path] = header
        projectSources[identity] = source
        projectOverviews[identity] = overview
    }
    /// Map compact .waveform peak levels and prepare a complete small overview.
    /// Detailed pages remain reclaimable file-backed memory; only visible GPU
    /// blocks occupy the bounded drawing cache.
    @MainActor func preload(_ urls: [URL], cachedOnly: Bool = false, cancelled: @escaping @Sendable () -> Bool = { false }, progress: @escaping @MainActor (Int, Int) -> Void = { _, _ in }) async {
        resumeProjectWork()
        resetSourceFailures()
        let files = Array(Set(urls.map { $0.standardizedFileURL })).sorted { $0.path < $1.path }
        // A complete fallback for every file fits a project-wide 32 MiB target.
        // It remains available when detailed vertex blocks are evicted.
        let overviewPixels = max(16, min(512, (32 * 1024 * 1024) / max(1, files.count) / 384))
        let prepared: ([String: Header], [VertexSource: VertexOverview], [VertexSource: WaveformSource]) = await withCheckedContinuation { continuation in
            sourceWorker.async(qos: .userInitiated) { [self] in
                typealias Prepared = (url: URL, header: Header, overview: VertexOverview, source: WaveformSource)
                let entries: [Prepared?] = WaveformPreparation.map(files, progress: { done, total in
                    DispatchQueue.main.async { if !cancelled() { progress(done, total) } }
                }) { url in
                    guard !cancelled() else { return nil }
                    let cached = WaveformSource.cached(url)
                    let header: Header
                    if let cached { header = cached.header }
                    else {
                        guard let audio = try? AudioFileRead.openMedia(url, cancelled: cancelled) else { return nil }
                        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
                        let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
                        let modified = (attributes?[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate ?? 0
                        header = Header(rate: audio.processingFormat.sampleRate, frames: audio.length,
                            channels: Int(audio.processingFormat.channelCount), sourcePath: url.path, sourceVersion: "\(size):\(modified)")
                    }
                    // Publish the current identity even when the peak file is
                    // absent/outdated, so on-demand drawing cannot reuse the
                    // previous audio's cached header at the same path.
                    headers.setObject(header, forKey: url.path as NSString)
                    guard let prefix = header.cachePrefix, let identity = header.vertexSource,
                          let source = try? (pinnedSource(identity) ?? cached?.source ?? WaveformSource.loadOrBuild(url, header: header, buildIfMissing: !cachedOnly || LinkedStemMedia.shared.waveform(inSourceFolderOf: url) != nil, cancelled: cancelled)),
                          let overview = prepareZoomOutVertices(source, header: header, prefix: prefix, overviewPixels: overviewPixels) else { return nil }
                    sources.setObject(source, forKey: prefix as NSString, cost: source.cost)
                    return (url, header, overview, source)
                }
                var preparedHeaders: [String: Header] = [:], preparedOverviews: [VertexSource: VertexOverview] = [:]
                var preparedSources: [VertexSource: WaveformSource] = [:]
                for entry in entries.compactMap({ $0 }) {
                    guard let identity = entry.header.vertexSource else { continue }
                    preparedHeaders[entry.url.path] = entry.header
                    preparedOverviews[identity] = entry.overview
                    preparedSources[identity] = entry.source
                }
                continuation.resume(returning: (preparedHeaders, preparedOverviews, preparedSources))
            }
        }
        guard !cancelled() else { return }
        installProjectCache(headers: prepared.0, overviews: prepared.1, sources: prepared.2)
        revision &+= 1
    }
    private let sources = NSCache<NSString, WaveformSource>()
    private let sourceWorker = DispatchQueue(label: "jaras.waveform.prepare", qos: .utility)
    private var fileVersions: [String: UInt64] = [:]
    private let worker: DispatchQueue
    private let drawingWorker: DispatchQueue
    private let presentations = NSCache<NSString, WaveformPresentation>()
    private final class WeakPresentation {
        weak var value: WaveformPresentation?
        init(_ value: WaveformPresentation) { self.value = value }
    }
    private let presentationIndexLock = NSLock()
    private var presentationIndex: [String: [WeakPresentation]] = [:]
    private static let emptyDrawing = Drawing(values: [], step: 1)
    private let retained = NSCache<NSString, RetainedDrawing>()
    private let lock = NSLock()
    private enum PendingKey: Hashable {
        case named(String)
        case vertex(VertexKey)
    }
    private var pending = Set<PendingKey>()
    private var acceptingWork = true
    private var projectGeneration: UInt64 = 0
    private var notificationPending = false
    private var readyLevels: [String: Set<Int>] = [:]
    // Decoder handles, unlike sample pages, are cheap to retain. Evict only the
    // least recently used handle; clearing the pool at the ninth visible stem
    // used to repeatedly reopen every file throughout a zoom gesture.
    private static let decoderLimit = 32
    private var decoderAccess: UInt64 = 0
    private var files: [String: (audio: AVAudioFile, version: String?, access: UInt64)] = [:] // Worker only.

    private func resumeProjectWork() {
        lock.lock(); acceptingWork = true; lock.unlock()
    }
    private func acceptsProjectWork(_ generation: UInt64? = nil) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return acceptingWork && (generation == nil || generation == projectGeneration)
    }
    private func suspendProjectWork() {
        lock.lock(); acceptingWork = false; projectGeneration &+= 1; lock.unlock()
    }
    /// Drain existing workers off the UI thread before releasing their file
    /// handles and caches. Hidden outgoing views cannot enqueue new work.
    @MainActor func closeProject() async {
        suspendProjectWork()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let drained = DispatchGroup()
            for queue in [worker, drawingWorker, sourceWorker] {
                drained.enter()
                queue.async { drained.leave() }
            }
            drained.notify(queue: .main) { continuation.resume() }
        }
        releaseProjectCaches()
        preparingSourcePaths.removeAll()
        revision &+= 1
    }
    private func releaseProjectCaches() {
        installProjectCache(headers: [:], overviews: [:], sources: [:])
        headers.removeAllObjects(); headerAliases.removeAllObjects()
        vertexBlocks.removeAllObjects(); pcm.removeAllObjects(); geometries.removeAllObjects()
        joinedDrawings.removeAllObjects(); vertexOverviews.removeAllObjects(); sources.removeAllObjects()
        presentations.removeAllObjects(); retained.removeAllObjects()
        files.removeAll(); decoderAccess = 0
        coverageLock.lock(); coverageDrawings.removeAll(); coverageLock.unlock()
        presentationIndexLock.lock(); presentationIndex.removeAll(); presentationIndexLock.unlock()
        lock.lock()
        pending.removeAll(); fileVersions.removeAll(); readyLevels.removeAll(); failedSourceKeys.removeAll()
        lock.unlock()
    }

    init(worker: DispatchQueue = DispatchQueue(label: "jaras.waveform.decode", qos: .utility), drawingWorker: DispatchQueue = DispatchQueue(label: "jaras.waveform.curves", qos: .userInitiated), presentationCacheCostLimit: Int = 64 * 1024 * 1024) {
        self.worker = worker
        self.drawingWorker = drawingWorker
        // Keep the visible curve independently of lower-level preparation.
        presentations.totalCostLimit = presentationCacheCostLimit
        sources.totalCostLimit = 48 * 1024 * 1024
        vertexBlocks.totalCostLimit = 64 * 1024 * 1024
        vertexOverviews.totalCostLimit = 32 * 1024 * 1024
        headers.countLimit = 512
        headerAliases.countLimit = 4096
        pcm.totalCostLimit = 48 * 1024 * 1024
        geometries.totalCostLimit = 24 * 1024 * 1024
        // Bound bytes, not tile count: a wide viewport can need more than 512
        // small tiles, and evicting those while still visible causes reloads.
        retained.totalCostLimit = 16 * 1024 * 1024
        joinedDrawings.totalCostLimit = 16 * 1024 * 1024
    }

    func header(_ url: URL, refresh: Bool = false, sourcePath: String? = nil) -> Header? {
        // Timeline items retain the exact decoded path beside their URL. Reuse
        // it and the loaded header before repeating URL decoding/normalization.
        let path = sourcePath ?? url.path
        if let value = headers.object(forKey: path as NSString) ?? pinnedHeader(path),
           (!refresh && value.rate > 0) || ProcessInfo.processInfo.systemUptime - value.checkedAt < 1 {
            return value.rate > 0 ? value : nil
        }
        // A document opened through /var, /tmp or another alias can retain
        // noncanonical item URLs while preloading installs canonical headers.
        // Remember only that path mapping, never a separate/stale header.
        let alias = headerAliases.object(forKey: path as NSString)
        if let alias, let value = headers.object(forKey: alias.path as NSString) ?? pinnedHeader(alias.path),
           (!refresh && value.rate > 0) || ProcessInfo.processInfo.systemUptime - value.checkedAt < 1 {
            return value.rate > 0 ? value : nil
        }
        let resolvedURL: URL
        if let alias, !refresh {
            resolvedURL = alias.url
        } else {
            // An aged explicit refresh re-resolves the original path, so an
            // alias moved to another source cannot keep its previous target.
            resolvedURL = url.standardizedFileURL
            let resolvedPath = resolvedURL.path
            if resolvedPath != path { headerAliases.setObject(HeaderAlias(url: resolvedURL, path: resolvedPath), forKey: path as NSString) }
            else { headerAliases.removeObject(forKey: path as NSString) }
        }
        let url = resolvedURL
        let key = url.path as NSString
        let previous = headers.object(forKey: key) ?? pinnedHeader(url.path)
        if let value = previous, (!refresh && value.rate > 0) || ProcessInfo.processInfo.systemUptime - value.checkedAt < 1 {
            return value.rate > 0 ? value : nil
        }
        enqueue("header:\(url.path)", url: url) { [self] in
            if refresh { files.removeValue(forKey: url.path) }
            if let audio = try? file(url) {
                let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
                let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
                let modified = (attributes?[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate ?? 0
                let value = Header(rate: audio.processingFormat.sampleRate, frames: audio.length, channels: Int(audio.processingFormat.channelCount), sourcePath: key as String, sourceVersion: "\(size):\(modified)")
                headers.setObject(value, forKey: key)
                return previous?.cachePrefix != value.cachePrefix || previous?.channels != value.channels
            } else {
                headers.setObject(Header(rate: 0, frames: 0), forKey: key)
                return false
            }
        }
        return previous.flatMap { $0.rate > 0 ? $0 : nil }
    }

    func geometry(_ url: URL, header: Header, block: Int, pixelsPerSecond: Double) -> Geometry? {
        let step = Self.step(rate: header.rate, pixelsPerSecond: pixelsPerSecond)
        let span = Self.span(step: step)
        let prefix = header.cachePrefix ?? "\(url.path):\(header.frames)"
        let rawKey = "\(prefix):\(block * span):\(span)"
        let key = "\(rawKey):\(step)" as NSString
        if let value = geometries.object(forKey: key) { return value }
        let sourceKey = prefix as NSString
        let prepared = step >= WaveformSource.baseStep
            ? (header.vertexSource.flatMap { pinnedSource($0) } ?? sources.object(forKey: sourceKey)) : nil
        if step >= WaveformSource.baseStep, prepared == nil {
            prepareSource(url, header: header)
            return nil
        }
        enqueue("geometry:\(key)", url: url) { [self] in
            defer {
                if geometries.object(forKey: key) == nil {
                    geometries.setObject(Geometry(pcm: PCM(channels: []), start: 0, rate: header.rate, step: step, span: span), forKey: key)
                }
            }
            let start = Int64(block) * Int64(span)
            guard start < header.frames else { return false }
            if let prepared {
                let value = prepared.geometry(start: start, step: step, span: span)
                geometries.setObject(value, forKey: key, cost: value.cost)
                registerLevel(prefix, step: step)
                return true
            }
            guard let data = readPCM(url, header: header, start: start, span: span, key: rawKey) else { return false }
            let value = Geometry(pcm: data, start: start, rate: header.rate, step: step, span: span)
            geometries.setObject(value, forKey: key, cost: value.cost)
            registerLevel(prefix, step: step)
            return true
        }
        return nil
    }

    /// Nonblocking, viewport-only GPU lookup. Missing blocks are queued; the
    /// renderer owns the last complete visible drawing until replacement is ready.
    /// Prepared projects copy peak levels from RAM in one frame. Finer levels
    /// queue only visible PCM blocks; no audio read runs on the drawing thread.
    func vertexDrawing(_ url: URL, header: Header, start: Double, end: Double, pixelsPerSecond: Double,
                       prefetch: Bool = false, cachedOnly: Bool = false) -> VertexDrawing {
        guard header.rate > 0, header.frames > 0, start.isFinite, end.isFinite,
              pixelsPerSecond.isFinite, pixelsPerSecond > 0 else {
            return VertexDrawing(blocks: [], complete: false, requestedStep: 1)
        }
        let step = Self.step(rate: header.rate, pixelsPerSecond: pixelsPerSecond)
        let firstFrame = max(0, min(Double(header.frames), start * header.rate))
        let lastFrame = max(firstFrame, min(Double(header.frames), end * header.rate))
        guard lastFrame > firstFrame else { return VertexDrawing(blocks: [], complete: true, requestedStep: step) }
        let span = Self.span(step: step)
        let first = Int(floor(firstFrame / Double(span)))
        // Source intervals move by fractional samples during zoom. Subtracting
        // a whole sample here can omit the next block and never reach complete.
        let last = max(first, Int(ceil(lastFrame / Double(span))) - 1)
        let prefix = header.cachePrefix ?? "\(url.path):\(header.frames)"
        let identity = header.vertexSource ?? VertexSource(prefix)
        if step >= WaveformSource.baseStep, let source = pinnedSource(identity) {
            let preparedStep = step
            if let blocks = pinnedOverview(identity)?.levels[preparedStep] {
                return VertexDrawing(blocks: Self.visibleVertexBlocks(blocks, from: firstFrame, to: lastFrame), complete: true, requestedStep: step)
            }
            let preparedSpan = Self.span(step: preparedStep)
            let first = Int(floor(firstFrame / Double(preparedSpan)))
            let last = max(first, Int(ceil(lastFrame / Double(preparedSpan))) - 1)
            var blocks: [VertexBlock] = []
            for index in first...last {
                let start = Int64(index) * Int64(preparedSpan)
                let key = VertexKey(source: identity, start: start, span: preparedSpan, step: preparedStep)
                if let hit = vertexBlocks.object(forKey: key) { blocks.append(hit); continue }
                let block = source.vertices(start: start, step: preparedStep, span: preparedSpan, key: key.label)
                vertexBlocks.setObject(block, forKey: key, cost: block.cost)
                blocks.append(block)
            }
            return VertexDrawing(blocks: blocks, complete: true, requestedStep: step)
        }
        let source = step >= WaveformSource.baseStep ? sources.object(forKey: prefix as NSString) : nil
        var needsSource = false
        var ready: [VertexBlock] = []
        // A malicious or obsolete viewport request must not enqueue an entire
        // project. Normal viewports need only a few dozen fixed-detail blocks.
        let boundedLast = min(last, first + 511)
        ready.reserveCapacity(min(512, last - first + 1))
        for block in first...boundedLast {
            let start = Int64(block) * Int64(span)
            let key = VertexKey(source: identity, start: start, span: span, step: step)
            if let value = vertexBlocks.object(forKey: key) { ready.append(value); continue }
            if cachedOnly { continue }
            if step >= WaveformSource.baseStep, source == nil { needsSource = true; continue }
            enqueue(.vertex(key), url: url, maximumPending: prefetch ? 8 : 64) { [self] in
                let label = key.label
                let value: VertexBlock
                if let source {
                    value = source.vertices(start: start, step: step, span: span, key: label)
                } else {
                    guard let data = readPCMView(url, header: header, start: start, span: span) else { return false }
                    value = VertexBlock(pages: data, start: start, span: span, step: step, rate: header.rate, key: label)
                }
                guard !value.channels.isEmpty else { return false }
                vertexBlocks.setObject(value, forKey: key, cost: value.cost)
                return true
            }
        }
        // A warm vertex lookup must not reload a (possibly evicted) multi-MB
        // source pyramid. That caused repeated I/O and global redraws on zoom.
        if needsSource { prepareSource(url, header: header) }
        let complete = last == boundedLast && ready.count == last - first + 1 &&
            ready.first.map { Double($0.start) <= firstFrame } == true &&
            ready.last.map { Double($0.end) >= lastFrame } == true
        return VertexDrawing(blocks: ready, complete: complete, requestedStep: step)
    }

    /// Prepared levels have ordered, nonoverlapping source intervals. Search
    /// their boundaries so a visible lookup does not scan the whole recording.
    /// Use actual endpoints: final blocks can be short and a level can have gaps.
    static func visibleVertexBlocks(_ blocks: [VertexBlock], from firstFrame: Double, to lastFrame: Double,
                                    includingBoundaryBlocks: Bool = false) -> [VertexBlock] {
        var lower = 0, upper = blocks.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            let end = Double(blocks[middle].end)
            if includingBoundaryBlocks ? end < firstFrame : end <= firstFrame { lower = middle + 1 }
            else { upper = middle }
        }
        let first = lower
        upper = blocks.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            let start = Double(blocks[middle].start)
            if includingBoundaryBlocks ? start <= lastFrame : start < lastFrame { lower = middle + 1 }
            else { upper = middle }
        }
        return Array(blocks[first..<lower])
    }

    /// Find an already prepared zoom-out level without scheduling or reading.
    /// Used only while the requested detail is pending, to bound GPU work when
    /// shrinking a previously very detailed source into a few screen pixels.
    func cachedCoarserVertices(_ header: Header, url: URL, start: Double, end: Double,
                               requestedStep: Int) -> [VertexBlock] {
        let prefix = header.cachePrefix ?? "\(url.path):\(header.frames)"
        let identity = header.vertexSource ?? VertexSource(prefix)
        let firstFrame = max(0, start * header.rate), lastFrame = min(Double(header.frames), end * header.rate)
        guard lastFrame > firstFrame else { return [] }
        var step = max(WaveformSource.baseStep, requestedStep)
        while step <= 1 << 26 {
            if let overview = (pinnedOverview(identity) ?? vertexOverviews.object(forKey: prefix as NSString))?.levels[step] {
                let visible = Self.visibleVertexBlocks(overview, from: firstFrame, to: lastFrame, includingBoundaryBlocks: true)
                if visible.first.map({ Double($0.start) <= firstFrame }) == true,
                   visible.last.map({ Double($0.end) >= lastFrame }) == true { return visible }
            }
            let span = Self.span(step: step)
            let first = Int(firstFrame / Double(span)), last = Int(ceil(lastFrame / Double(span))) - 1
            if last >= first, last - first < 64 {
                var result: [VertexBlock] = []
                for index in first...last {
                    let key = VertexKey(source: identity, start: Int64(index) * Int64(span), span: span, step: step)
                    guard let value = vertexBlocks.object(forKey: key) else { result.removeAll(); break }
                    result.append(value)
                }
                if !result.isEmpty { return result }
            }
            step *= 2
        }
        return []
    }

    private func prepareZoomOutVertices(_ source: WaveformSource, header: Header, prefix: String, startingStep: Int? = nil, overviewPixels: Int = 512) -> VertexOverview? {
        let duration = Double(header.frames) / header.rate
        guard duration > 0 else { return nil }
        // Project opening prepares the complete peak pyramid from its base
        // resolution. Unprepared sources use a small overview while loading.
        var overview: [Int: [VertexBlock]] = [:]
        let identity = header.vertexSource ?? VertexSource(prefix)
        var step = startingStep ?? max(WaveformSource.baseStep, Self.step(rate: header.rate, pixelsPerSecond: Double(overviewPixels) / duration))
        while step <= 1 << 26 {
            let span = Self.span(step: step)
            for start in stride(from: Int64(0), to: header.frames, by: span) {
                let key = VertexKey(source: identity, start: start, span: span, step: step)
                if let hit = vertexBlocks.object(forKey: key) {
                    overview[step, default: []].append(hit); continue
                }
                let block = source.vertices(start: start, step: step, span: span, key: key.label)
                vertexBlocks.setObject(block, forKey: key, cost: block.cost)
                overview[step, default: []].append(block)
            }
            if Int64(step) >= header.frames { break }
            step *= 2
        }
        let value = VertexOverview(overview)
        vertexOverviews.setObject(value, forKey: prefix as NSString, cost: value.cost)
        return value
    }

    private static let pcmPageFrames = 8192

    private func readPCMView(_ url: URL, header: Header, start: Int64, span: Int) -> PCMView? {
        guard start >= 0, start < header.frames, span >= 0 else { return nil }
        let requested = Int(min(Int64(span) + 1, header.frames - start))
        var slices: [PCMView.Slice] = []
        slices.reserveCapacity((requested + Self.pcmPageFrames - 1) / Self.pcmPageFrames + 1)
        var consumed = 0
        while consumed < requested {
            let position = start + Int64(consumed)
            let pageStart = position / Int64(Self.pcmPageFrames) * Int64(Self.pcmPageFrames)
            let offset = Int(position - pageStart)
            let wanted = min(requested - consumed, Self.pcmPageFrames - offset)
            guard let page = readPCMPage(url, header: header, start: pageStart),
                  let available = page.channels.first?.count else { return nil }
            let count = min(wanted, max(0, available - offset))
            guard count > 0 else { break }
            if let first = slices.first, first.page.channels.count != page.channels.count { return nil }
            slices.append(PCMView.Slice(page: page, range: offset..<(offset + count)))
            consumed += count
            // Keep the same contiguous-prefix/EOF contract as the path reader.
            if count < wanted { break }
        }
        return slices.isEmpty ? nil : PCMView(slices: slices)
    }

    /// Shared PCM pages are decoder-owned, never accessed from the render thread.
    /// Different detail steps overlap the same audio but have nonnested spans.
    /// Cache aligned pages once; assembled span variants are short-lived inputs
    /// to geometry construction and do not duplicate the 48 MiB cache budget.
    private func readPCM(_ url: URL, header: Header, start: Int64, span: Int, key _: String) -> PCM? {
        guard start >= 0, start < header.frames, span >= 0 else { return nil }
        let requested = Int(min(Int64(span) + 1, header.frames - start))
        var channels: [[Float]] = []
        var copied = 0
        while copied < requested {
            let position = start + Int64(copied)
            let pageStart = position / Int64(Self.pcmPageFrames) * Int64(Self.pcmPageFrames)
            let offset = Int(position - pageStart)
            let wanted = min(requested - copied, Self.pcmPageFrames - offset)
            guard let page = readPCMPage(url, header: header, start: pageStart),
                  let available = page.channels.first?.count else { return nil }
            let count = min(wanted, max(0, available - offset))
            guard count > 0 else { break }
            if copied == 0, offset == 0, count == requested, page.channels.allSatisfy({ $0.count == count }) { return page }
            if channels.isEmpty {
                channels = page.channels.map { _ in
                    var values: [Float] = []
                    values.reserveCapacity(requested)
                    return values
                }
            }
            guard channels.count == page.channels.count else { return nil }
            for channel in channels.indices {
                channels[channel].append(contentsOf: page.channels[channel][offset..<(offset + count)])
            }
            copied += count
            // A short decoder page is a contiguous prefix. Keep its real
            // samples, but never stitch a later page across an unread gap.
            if count < wanted { break }
        }
        return channels.isEmpty ? nil : PCM(channels: channels)
    }

    private func readPCMPage(_ url: URL, header: Header, start: Int64) -> PCM? {
        let prefix = header.cachePrefix ?? "\(url.path):\(header.frames):\(header.rate)"
        let key = "pcm-page:\(prefix):\(start)" as NSString
        if let value = pcm.object(forKey: key) { return value }
        guard start >= 0, start < header.frames, let audio = try? file(url, version: prefix) else { return nil }
        if start >= audio.length {
            // Some decoders throw instead of returning zero frames at EOF.
            // A stale header must still preserve the preceding valid page.
            let data = PCM(channels: Array(repeating: [], count: Int(audio.processingFormat.channelCount)))
            pcm.setObject(data, forKey: key, cost: data.channels.count * MemoryLayout<Float>.stride)
            return data
        }
        let count = AVAudioFrameCount(min(Int64(Self.pcmPageFrames), header.frames - start))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: count) else { return nil }
        do { audio.framePosition = start; try AudioFileRead.read(audio, into: buffer, frameCount: count) }
        catch { return nil }
        let decoded = Int(buffer.frameLength)
        // Match peak preparation at a compressed stream’s absent packet tail. The
        // decoder may report that padding in length without returning samples.
        let padsTail = decoded < Int(count) && AudioFileRead.hasPacketPadding(audio, through: header.frames)
        let frames = padsTail ? Int(count) : decoded
        if frames == 0, audio.framePosition >= audio.length {
            // A real EOF on a page boundary is a valid empty suffix. Keep it
            // distinct from a failed read, which must remain retryable.
            let data = PCM(channels: Array(repeating: [], count: Int(buffer.format.channelCount)))
            pcm.setObject(data, forKey: key, cost: data.channels.count * MemoryLayout<Float>.stride)
            return data
        }
        guard let pointers = buffer.floatChannelData, frames > 0 else { return nil }
        let stride = buffer.stride
        let data: PCM
        if let retained = PCM(retaining: buffer, frames: frames) {
            data = retained
        } else {
            data = PCM(channels: (0..<Int(buffer.format.channelCount)).map { channel -> [Float] in
                if stride == 1 {
                    var samples = Array(UnsafeBufferPointer(start: pointers[channel], count: decoded))
                    if frames > decoded { samples.append(contentsOf: repeatElement(0, count: frames - decoded)) }
                    return samples
                }
                return (0..<frames).map { $0 < decoded ? pointers[channel][$0 * stride] : 0 }
            })
        }
        pcm.setObject(data, forKey: key, cost: data.cost)
        return data
    }

    struct Drawing {
        let values: [Geometry]
        let step: Int
        let origin: Int64
        let paths: [Path]
        let cgPaths: [CGPath]
        /// Endpoints alone do not prove coverage: asynchronous block loading
        /// can leave holes between them. Never pin that as a finished waveform.
        func covers(start: Double, end: Double, rate: Double) -> Bool {
            let firstFrame = start * rate, lastFrame = end * rate - 1
            var covered = firstFrame
            for geometry in values {
                guard Double(geometry.start) <= covered + 0.001 else { return false }
                covered = max(covered, Double(geometry.end))
                if covered >= lastFrame { return true }
            }
            return false
        }
        init(values: [Geometry], step: Int) {
            self.values = values; self.step = step
            origin = values.first?.start ?? 0
            let origin = origin
            cgPaths = (0..<(values.first?.paths.count ?? 0)).map { channel in
                let path = CGMutablePath()
                if values.contains(where: \.isPeakEnvelope) {
                    for geometry in values where channel < geometry.paths.count {
                        path.addPath(geometry.paths[channel].cgPath,
                            transform: CGAffineTransform(translationX: Double(geometry.start - origin) / geometry.rate, y: 0))
                    }
                    return path.copy()!
                }
                var lastX = -Double.infinity, previousEnd: Int64?
                // Keep both ends of an exactly horizontal run. Intermediate
                // collinear vertices add no waveform detail, but make every
                // subsequent stroke recalculate thousands of redundant joins.
                var renderedY = Double.nan, horizontalX = Double.nan
                for geometry in values where channel < geometry.paths.count {
                    var begins = true
                    let contiguous = previousEnd == geometry.start
                    geometry.paths[channel].forEach { element in
                        let source: CGPoint
                        switch element { case .move(to: let p), .line(to: let p): source = p; default: return }
                        let point = CGPoint(x: Double(geometry.start - origin) / geometry.rate + source.x, y: source.y)
                        // Preserve the existing Canvas vertex precision, while
                        // avoiding a second SwiftUI path build and conversion.
                        // Seam ordering still compares the original coordinates.
                        let rendered = CGPoint(x: CGFloat(Float(point.x)), y: CGFloat(Float(point.y)))
                        if begins && !contiguous {
                            if !horizontalX.isNaN { path.addLine(to: CGPoint(x: horizontalX, y: renderedY)); horizontalX = .nan }
                            path.move(to: rendered); renderedY = rendered.y; lastX = point.x
                        } else if point.x > lastX {
                            if rendered.y == renderedY { horizontalX = rendered.x }
                            else {
                                if !horizontalX.isNaN { path.addLine(to: CGPoint(x: horizontalX, y: renderedY)); horizontalX = .nan }
                                path.addLine(to: rendered); renderedY = rendered.y
                            }
                            lastX = point.x
                        }
                        begins = false
                    }
                    previousEnd = geometry.end
                }
                if !horizontalX.isNaN { path.addLine(to: CGPoint(x: horizontalX, y: renderedY)) }
                return path.copy()!
            }
            paths = cgPaths.map { Path($0) }
        }
    }
    private final class RetainedDrawing: NSObject {
        let drawing: Drawing
        let cost: Int
        init(_ drawing: Drawing) {
            self.drawing = drawing
            // Retain both the source blocks and the flattened display path.
            cost = drawing.values.reduce(0) { $0 + $1.cost } * 2
        }
    }
    private final class DrawingCoverage {
        weak var value: RetainedDrawing?
        let first: Int
        let last: Int
        init(_ value: RetainedDrawing, first: Int, last: Int) {
            self.value = value; self.first = first; self.last = last
        }
    }
    private func coveredDrawing(_ range: ClosedRange<Int>, key: String) -> RetainedDrawing? {
        coverageLock.lock(); defer { coverageLock.unlock() }
        guard let indexed = coverageDrawings[key] else { return nil }
        let live = indexed.filter { $0.value != nil }
        if live.count != indexed.count { coverageDrawings[key] = live.isEmpty ? nil : live }
        // A little retained geometry avoids rejoining every point when zoom
        // changes a source-block boundary. Limit the extra stroke work too:
        // a tiny visible tail must not stroke a whole previously visible item.
        let maximumCount = range.count + max(4, range.count / 2)
        return live.filter { $0.first <= range.lowerBound && $0.last >= range.upperBound && $0.last - $0.first + 1 <= maximumCount }
            .min { $0.last - $0.first < $1.last - $1.first }?.value
    }
    private func indexCoverage(_ value: RetainedDrawing, range: ClosedRange<Int>, key: String) {
        guard !value.drawing.cgPaths.isEmpty else { return }
        coverageLock.lock(); defer { coverageLock.unlock() }
        if coverageDrawings.count >= 256, coverageDrawings[key] == nil { coverageDrawings.removeAll(keepingCapacity: true) }
        var entries = (coverageDrawings[key] ?? []).filter { $0.value != nil }
        if entries.count >= 8 { entries.removeFirst(entries.count - 7) }
        entries.append(DrawingCoverage(value, first: range.lowerBound, last: range.upperBound))
        coverageDrawings[key] = entries
    }
    private func retain(_ drawing: Drawing, key: NSString) -> Drawing {
        guard !drawing.values.isEmpty else { return drawing }
        let value = RetainedDrawing(drawing)
        retained.setObject(value, forKey: key, cost: value.cost)
        return drawing
    }
    func drawing(_ url: URL, header: Header, start: Double, end: Double, pixelsPerSecond: Double) -> Drawing {
        let desired = Self.step(rate: header.rate, pixelsPerSecond: pixelsPerSecond)
        let prefix = header.cachePrefix ?? "\(url.path):\(header.frames)"
        func drawing(_ values: [Geometry], step: Int) -> Drawing {
            let key = "\(prefix):\(step):\(values.map { String($0.start) }.joined(separator: ","))" as NSString
            if let existing = joinedDrawings.object(forKey: key), existing.drawing.values.count == values.count,
               zip(existing.drawing.values, values).allSatisfy({ $0 === $1 }) { return existing.drawing }
            let result = Drawing(values: values, step: step)
            let retained = RetainedDrawing(result)
            joinedDrawings.setObject(retained, forKey: key, cost: retained.cost)
            return result
        }
        func blocks(_ step: Int) -> ClosedRange<Int> {
            let span = Double(Self.span(step: step))
            let first = max(0, Int(floor(start * header.rate / span)))
            return first...max(first, Int(floor(max(start, end - 1 / header.rate) * header.rate / span)))
        }
        let range = blocks(desired)
        // Once a complete source interval is ready, duplicates and successive
        // zoom frames inside the same detail level share it directly. No URL
        // decoding, per-block cache probes, or joined-path validation is needed.
        let completeKey = "complete:\(prefix):\(desired):\(range.lowerBound):\(range.upperBound)" as NSString
        if let complete = joinedDrawings.object(forKey: completeKey) {
            let sourceKey = prefix as NSString
            if retained.object(forKey: sourceKey) !== complete {
                retained.setObject(complete, forKey: sourceKey, cost: complete.cost)
            }
            return complete.drawing
        }
        let coverageKey = "\(prefix):\(desired)"
        if let complete = coveredDrawing(range, key: coverageKey) {
            let sourceKey = prefix as NSString
            if retained.object(forKey: sourceKey) !== complete {
                retained.setObject(complete, forKey: sourceKey, cost: complete.cost)
            }
            return complete.drawing
        }
        let ready = range.compactMap { geometry(url, header: header, block: $0, pixelsPerSecond: pixelsPerSecond) }
        let key = prefix as NSString
        if ready.count == range.count {
            let complete = Drawing(values: ready, step: desired)
            let value = RetainedDrawing(complete)
            joinedDrawings.setObject(value, forKey: completeKey, cost: value.cost)
            indexCoverage(value, range: range, key: coverageKey)
            retained.setObject(value, forKey: key, cost: value.cost)
            return complete
        }
        lock.lock(); let levels = readyLevels[key as String] ?? []; lock.unlock()
        var partial: Drawing?
        for step in levels.sorted(by: { let a = abs(log2(Double($0) / Double(desired))), b = abs(log2(Double($1) / Double(desired))); return a == b ? $0 < $1 : a < b }) where step != desired && step <= desired * 4 {
            // A finer fallback must still have bounded work per visible pixel.
            guard (end - start) * header.rate / Double(step) <= max(1024, (end - start) * pixelsPerSecond * 4) else { continue }
            let span = Self.span(step: step), candidates = blocks(step)
            let values = candidates.compactMap { block -> Geometry? in
                let key = "\(prefix):\(block * span):\(span):\(step)" as NSString
                return geometries.object(forKey: key)
            }
            if values.count == candidates.count { return retain(drawing(values, step: step), key: key) }
            if partial == nil && !values.isEmpty { partial = drawing(values, step: step) }
        }
        if let previous = retained.object(forKey: key)?.drawing {
            let visible = previous.values.filter { Double($0.end) / header.rate > start && Double($0.start) / header.rate < end }
            if !visible.isEmpty {
                if previous.step == desired {
                    var merged = Dictionary(uniqueKeysWithValues: visible.map { ($0.start, $0) })
                    for value in ready { merged[value.start] = value }
                    return retain(drawing(merged.values.sorted { $0.start < $1.start }, step: desired), key: key)
                }
                // Keep the last visible resolution until its replacement covers
                // the viewport, even when only some new blocks have arrived.
                return drawing(visible, step: previous.step)
            }
        }
        if ready.isEmpty, let partial { return retain(partial, key: key) }
        return retain(drawing(ready, step: desired), key: key)
    }

    /// The display thread only looks up immutable curves. Joining their vertices
    /// belongs to the worker, including a warm zoom that exposes another block.
    func displayDrawing(_ url: URL, header: Header, start: Double, end: Double, pixelsPerSecond: Double) -> Drawing {
        let step = Self.step(rate: header.rate, pixelsPerSecond: pixelsPerSecond)
        let prefix = header.cachePrefix ?? "\(url.path):\(header.frames)"
        let span = Double(Self.span(step: step))
        let first = max(0, Int(floor(start * header.rate / span)))
        let last = max(first, Int(floor(max(start, end - 1 / header.rate) * header.rate / span)))
        let key = "complete:\(prefix):\(step):\(first):\(last)" as NSString
        if let ready = joinedDrawings.object(forKey: key) { return ready.drawing }
        if let ready = coveredDrawing(first...last, key: "\(prefix):\(step)") { return ready.drawing }
        enqueue("display:\(key)", url: url, queue: drawingWorker) { [self] in
            // A fallback is not new drawing data. Publishing it would make the
            // Canvas request it again forever while the requested blocks load.
            let wasReady = joinedDrawings.object(forKey: key) != nil
            _ = drawing(url, header: header, start: start, end: end, pixelsPerSecond: pixelsPerSecond)
            return !wasReady && joinedDrawings.object(forKey: key) != nil
        }
        // Never construct a partial replacement on the UI thread. Continue to
        // transform the last ready curve until a complete replacement exists.
        let previous = retained.object(forKey: prefix as NSString)?.drawing
        if let previous, previous.covers(start: start, end: end, rate: header.rate) { return previous }
        if let previous, previous.values.contains(where: { Double($0.end) / header.rate > start && Double($0.start) / header.rate < end }) { return previous }
        return Self.emptyDrawing
    }

    struct DrawingLayer {
        let drawing: Drawing
        let opacity: Double
    }
    fileprivate final class WaveformPresentation: NSObject {
        let layers: [DrawingLayer]
        let start: Double
        let end: Double
        let scale: Double
        let complete: Bool
        init(_ layers: [DrawingLayer], start: Double, end: Double, scale: Double, complete: Bool = true) { self.layers = layers; self.start = start; self.end = end; self.scale = scale; self.complete = complete }
        var cost: Int { layers.reduce(0) { $0 + $1.drawing.values.reduce(0) { $0 + $1.cost } * 2 } }
    }
    private func coveringPresentation(family: String, start: Double, end: Double, rate: Double, preferredStep: Int? = nil) -> WaveformPresentation? {
        presentationIndexLock.lock(); defer { presentationIndexLock.unlock() }
        guard let entries = presentationIndex[family] else { return nil }
        let live = entries.filter { $0.value != nil }
        if live.count != entries.count { presentationIndex[family] = live.isEmpty ? nil : live }
        return live.compactMap(\.value).reversed().first { presentation in
            if let preferredStep, !presentation.layers.allSatisfy({ layer in
                let ratio = Double(layer.drawing.step) / Double(preferredStep)
                return preferredStep < Self.peakFramesPerInterval ? layer.drawing.step == preferredStep : ratio >= 0.25 && ratio <= 4
            }) { return false }
            return presentation.layers.allSatisfy { layer in
                layer.drawing.covers(start: start, end: end, rate: rate)
            }
        }
    }
    private func indexPresentation(_ value: WaveformPresentation, family: String?) {
        guard let family else { return }
        presentationIndexLock.lock(); defer { presentationIndexLock.unlock() }
        if presentationIndex.count >= 512, presentationIndex[family] == nil { presentationIndex.removeAll(keepingCapacity: true) }
        var entries = (presentationIndex[family] ?? []).filter { $0.value != nil }
        if entries.count >= 8 { entries.removeFirst(entries.count - 7) }
        entries.append(WeakPresentation(value))
        presentationIndex[family] = entries
    }
    /// The mounted surface owns its visible curves. NSCache may discard reusable
    /// data at any time, but must never decide what an already visible item draws.
    /// Entries not drawn in the next frame are released; scrolling offscreen
    /// destroys the surface and all of its pins.
    final class PresentationStore {
        private var values: [String: WaveformPresentation] = [:]
        private var used = Set<String>()
        func beginFrame() { used.removeAll(keepingCapacity: true) }
        func endFrame() { values = values.filter { used.contains($0.key) } }
        fileprivate func get(_ key: String) -> WaveformPresentation? {
            used.insert(key)
            return values[key]
        }
        fileprivate func set(_ value: WaveformPresentation, for key: String) {
            used.insert(key)
            values[key] = value
        }
    }
    /// Keep one visible source curve until its replacement covers the interval.
    func drawingLayers(_ url: URL, header: Header, start: Double, end: Double, pixelsPerSecond: Double, presentationID: String? = nil, familyID: String? = nil, owner: PresentationStore? = nil) -> [DrawingLayer] {
        // Independent visible source intervals (including duplicates and tiles)
        // must not replace each other's presentation. Reuse a completed frame
        // before probing lower-level caches that may already have been evicted.
        let interval = presentationID ?? "\(start.bitPattern):\(end.bitPattern)"
        let prefix = header.cachePrefix ?? "\(url.path):\(header.frames)"
        let key = "\(prefix):\(interval)" as NSString
        func keep(_ value: WaveformPresentation) -> [DrawingLayer] {
            owner?.set(value, for: key as String)
            return value.layers
        }
        let pinned = owner?.get(key as String)
        let previousPresentation = pinned ?? presentations.object(forKey: key)
        let family = familyID.map { "\(prefix):\($0)" }
        if let previous = previousPresentation, previous.complete, previous.scale == pixelsPerSecond, previous.start <= start, previous.end >= end - 1 / header.rate { return keep(previous) }
        let fineStep = Self.step(rate: header.rate, pixelsPerSecond: pixelsPerSecond)
        if let previous = previousPresentation,
           previous.layers.allSatisfy({ layer in
               let ratio = Double(layer.drawing.step) / Double(fineStep)
               return (fineStep < Self.peakFramesPerInterval ? layer.drawing.step == fineStep : ratio >= 0.25 && ratio <= 4) &&
                   layer.drawing.covers(start: start, end: end, rate: header.rate)
           }) { return keep(previous) }
        if let family, let previous = coveringPresentation(family: family, start: start, end: end,
                                                            rate: header.rate, preferredStep: fineStep) { return keep(previous) }
        let fineScale = header.rate / Double(fineStep * 2)
        let fine = displayDrawing(url, header: header, start: start, end: end, pixelsPerSecond: fineScale)
        let complete = fine.step == fineStep && fine.covers(start: start, end: end, rate: header.rate)
        if complete {
            let layers = [DrawingLayer(drawing: fine, opacity: 1)]
            let presentation = WaveformPresentation(layers, start: start, end: end, scale: pixelsPerSecond)
            presentations.setObject(presentation, forKey: key, cost: presentation.cost)
            indexPresentation(presentation, family: family)
            return keep(presentation)
        }
        if let family, let previous = coveringPresentation(family: family, start: start, end: end, rate: header.rate) { return keep(previous) }
        if let previous = previousPresentation, previous.layers.allSatisfy({ layer in
            layer.drawing.covers(start: start, end: end, rate: header.rate)
        }) { return keep(previous) }
        if fine.values.isEmpty, let previous = previousPresentation,
           previous.layers.contains(where: { $0.drawing.values.contains { Double($0.start) / header.rate < end && Double($0.end) / header.rate > start } }) {
            return keep(previous)
        }
        let fallback = fine
        let layers = [DrawingLayer(drawing: fallback, opacity: 1)]
        if !fallback.values.isEmpty {
            let presentation = WaveformPresentation(layers, start: start, end: end, scale: pixelsPerSecond, complete: false)
            presentations.setObject(presentation, forKey: key, cost: presentation.cost)
            indexPresentation(presentation, family: family)
            return keep(presentation)
        }
        return layers
    }

    private func registerLevel(_ key: String, step: Int) {
        lock.lock()
        if readyLevels.count >= 512, readyLevels[key] == nil { readyLevels.removeAll(keepingCapacity: true) }
        readyLevels[key, default: []].insert(step)
        lock.unlock()
    }

    /// Retains one peak source while the caller reads a batch of intervals.
    static func remotePeakReader(for url: URL) -> ((Double, Double) -> Float)? {
        guard let file = try? AudioFileRead.openMedia(url) else { return nil }
        let header = Header(rate: file.processingFormat.sampleRate, frames: file.length,
                            channels: Int(file.processingFormat.channelCount))
        guard let source = try? WaveformSource.loadOrBuild(url, header: header) else { return nil }
        return source.remotePeak
    }

    /// Peak-cache analysis runs on a utility worker. Read tiny PCM windows only
    /// around rising click peaks to recover their exact original sample onset.
    static func clickOnsets(_ url: URL) throws -> [Double] {
        try clickTransients(url).map(\.position)
    }
    static func clickTransients(_ url: URL, cancelled: () -> Bool = { false }) throws -> [(position: Double, peak: Double, shape: [Double])] {
        let file = try AudioFileRead.openMedia(url, cancelled: cancelled)
        let header = Header(rate: file.processingFormat.sampleRate, frames: file.length, channels: Int(file.processingFormat.channelCount))
        let source = try WaveformSource.loadOrBuild(url, header: header)
        let peaks = source.peakLevels()
        let maximum = peaks.max() ?? 0
        guard maximum > 0.00001 else { return [] }
        let threshold = maximum * 0.04
        var result: [(position: Double, peak: Double, shape: [Double])] = []
        var armed = true, previous = -Double.infinity
        // A cache bin only locates a candidate. Inspect the complete attack
        // ahead of it: compression pre-echo can cross a low noise threshold
        // several milliseconds before the audible click.
        let capacity = WaveformSource.baseStep * 2 + Int(ceil(header.rate * 0.03))
        let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(capacity))!
        for (index, peak) in peaks.enumerated() {
            if index % 1024 == 0 {
                try Task.checkCancellation()
                if cancelled() { throw CancellationError() }
            }
            if peak < threshold * 0.3 { armed = true }
            guard armed, peak >= threshold else { continue }
            armed = false
            let first = max(0, (index - 1) * WaveformSource.baseStep)
            guard Double(first) / header.rate - previous >= 0.08 else { continue }
            file.framePosition = Int64(first)
            try file.read(into: pcm, frameCount: AVAudioFrameCount(min(capacity, Int(file.length) - first)))
            guard let channels = pcm.floatChannelData else { continue }
            var attackPeak: Float = 0
            for channel in 0..<header.channels {
                for sample in 0..<Int(pcm.frameLength) {
                    attackPeak = max(attackPeak, abs(channels[channel][sample * pcm.stride]))
                }
            }
            // Use this pulse's amplitude, not the loudest accent in the file.
            // The leading edge stays sample-resolved; neither cache boundaries
            // nor the later maximum of a ringing click become the beat origin.
            let attackThreshold = max(0.00001, attackPeak * 0.2)
            var onset: Int?
            for sample in 0..<Int(pcm.frameLength) {
                if (0..<header.channels).contains(where: { abs(channels[$0][sample * pcm.stride]) >= attackThreshold }) {
                    onset = first + sample; break
                }
            }
            if let onset {
                previous = Double(onset) / header.rate
                let frames = min(Int(file.length) - onset, Int(header.rate * 0.03))
                guard frames > 0, let detail = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(frames)) else { continue }
                file.framePosition = Int64(onset)
                try file.read(into: detail, frameCount: AVAudioFrameCount(frames))
                guard let samples = detail.floatChannelData, detail.frameLength > 0 else { continue }
                let count = Int(detail.frameLength)
                var strongestPeak = 0.0, shape: [Double] = []
                for channel in 0..<header.channels {
                    var peak = 0.0, energy = 0.0, earlyEnergy = 0.0, crossings = 0
                    var previousSample = 0.0
                    for frame in 0..<count {
                        let value = Double(samples[channel][frame * detail.stride])
                        peak = max(peak, abs(value)); energy += value * value
                        if frame < count / 3 { earlyEnergy += value * value }
                        if value * previousSample < 0 { crossings += 1 }
                        previousSample = value
                    }
                    if peak > strongestPeak {
                        strongestPeak = peak
                        shape = [Double(crossings) / Double(count) * header.rate / 4000,
                                 sqrt(energy / Double(count)) / max(peak, 0.000001),
                                 earlyEnergy / max(energy, 0.000000001)]
                    }
                }
                result.append((previous, strongestPeak, shape))
            }
        }
        return result
    }
    // These are real PCM extrema intervals, not alternate envelope shapes.
    // The compact peak pyramid remains dyadic from 256 frames onward.
    static let detailSteps = [1, 2, 3, 4, 6, 8, 12, 16, 24, 32, 48, 64, 80, 96, 128, 192]
    static func step(rate: Double, pixelsPerSecond: Double) -> Int {
        // Keep simplification below half a point, including Retina displays.
        // This also retains every sample at close zoom with the same stroke.
        let framesPerPixel = max(1, rate / max(0.001, pixelsPerSecond) / 2)
        if framesPerPixel < Double(peakFramesPerInterval) {
            return detailSteps.last(where: { Double($0) <= framesPerPixel }) ?? 1
        }
        return 1 << min(26, max(0, Int(floor(log2(framesPerPixel)))))
    }
    static func span(step: Int) -> Int { max(512, step * 128) }

    /// Versions let a prepared file invalidate only the surfaces containing it.
    func version(_ url: URL) -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        return fileVersions[url.path] ?? 0
    }

    private func resetSourceFailures() {
        lock.lock(); failedSourceKeys.removeAll(); lock.unlock()
    }
    private func prepareSource(_ url: URL, header: Header) {
        let sourceKey = (header.cachePrefix ?? "\(url.path):\(header.frames)") as NSString
        lock.lock(); let failedAt = failedSourceKeys[sourceKey as String]; lock.unlock()
        let failed = failedAt.map { ProcessInfo.processInfo.systemUptime - $0 < 1 } ?? false
        guard !failed else { return }
        enqueue("source:\(sourceKey)", url: url, queue: sourceWorker, preparingSource: true) { [self] in
            do {
                let source = try WaveformSource.loadOrBuild(url, header: header, cancelled: { !self.acceptsProjectWork() })
                if let overview = prepareZoomOutVertices(source, header: header, prefix: sourceKey as String) {
                    // Unify/import/recording can add media after preload. Give
                    // its mapped peaks the same project lifetime as opened
                    // media: NSCache may evict a new entry before the native
                    // readiness callback, causing an endless prepare/redraw loop.
                    retainPreparedSource(source, header: header, overview: overview)
                }
                sources.setObject(source, forKey: sourceKey, cost: source.cost)
                return true
            } catch {
                lock.lock(); failedSourceKeys[sourceKey as String] = ProcessInfo.processInfo.systemUptime; lock.unlock()
                return false
            }
        }
    }

    private func file(_ url: URL, version: String? = nil) throws -> AVAudioFile {
        let path = url.path
        decoderAccess &+= 1
        if var existing = files[path], version == nil || existing.version == version {
            existing.access = decoderAccess
            files[path] = existing
            return existing.audio
        }
        let audio = try AudioFileRead.openMedia(url)
        if files.count >= Self.decoderLimit, files[path] == nil,
           let oldest = files.min(by: { $0.value.access < $1.value.access })?.key {
            files.removeValue(forKey: oldest)
        }
        files[path] = (audio, version, decoderAccess)
        return audio
    }

    private func enqueue(_ key: String, url: URL, queue: DispatchQueue? = nil, maximumPending: Int = 64, preparingSource: Bool = false,
                         work: @escaping () -> Bool) {
        enqueue(.named(key), url: url, queue: queue, maximumPending: maximumPending, preparingSource: preparingSource, work: work)
    }

    /// Vertex lookups already own a source/version key with a cached hash.
    /// Reuse it while queued instead of normalizing its Unicode label again
    /// on every duplicate request and on completion. All jobs share one limit.
    private func enqueue(_ key: PendingKey, url: URL, queue: DispatchQueue? = nil, maximumPending: Int = 64, preparingSource: Bool = false,
                         work: @escaping () -> Bool) {
        lock.lock()
        guard acceptingWork, pending.count < maximumPending, pending.insert(key).inserted else { lock.unlock(); return }
        let generation = projectGeneration
        lock.unlock()
        if preparingSource { DispatchQueue.main.async { [self] in preparingSourcePaths.insert(url.path) } }
        (queue ?? worker).async { [self] in
            let changed = acceptsProjectWork(generation) && autoreleasepool { work() }
            lock.lock()
            pending.remove(key)
            if changed { fileVersions[url.path, default: 0] &+= 1 }
            lock.unlock()
            if preparingSource { DispatchQueue.main.async { [self] in preparingSourcePaths.remove(url.path) } }
            guard changed else { return }
            DispatchQueue.main.async { [self] in
                guard !notificationPending else { return }
                notificationPending = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [self] in
                    notificationPending = false
                    revision &+= 1
                }
            }
        }
    }
}

/// REAPER-style signed minimum/maximum pairs: four bytes per interval/channel.
/// The binary directory indexes sparse mip levels. Read-only mapped pages can
/// be reclaimed by macOS; opening a project does not copy every source to RAM.
extension TimelineAudioWaveform {
    static func configureSeekIndexWorker(build: @escaping (URL, Int64, Double, () -> Bool) -> Data?,
                                        shouldYield: @escaping () -> Bool) {
        WaveformSource.configureSeekIndexWorker(build: build, shouldYield: shouldYield)
    }
    /// Without a stored seek index, every jump in a compressed stem decodes it
    /// from the start: seconds per stem on a USB drive. Opening waits for the
    /// missing ones, so the show is never used before its jumps are ready.
    /// Two files at a time: more concurrent whole-file reads slow a USB drive.
    static func prepareSeekIndexes(_ urls: [URL], cancelled: @escaping @Sendable () -> Bool,
                                   progress: @escaping @MainActor (Int, Int) -> Void) async {
        let files = Array(Set(urls.map { $0.standardizedFileURL })).sorted { $0.path < $1.path }
        await Task.detached(priority: .userInitiated) {
            let pending = files.filter { !cancelled() && WaveformSource.needsSeekIndex($0) }
            guard !pending.isEmpty, !cancelled() else { return }
            final class Counters: @unchecked Sendable { let lock = NSLock(); var next = 0, done = 0 }
            let counters = Counters()
            DispatchQueue.main.async { if !cancelled() { progress(0, pending.count) } }
            DispatchQueue.concurrentPerform(iterations: min(2, pending.count)) { _ in
                while true {
                    counters.lock.lock(); let index = counters.next; counters.next += 1; counters.lock.unlock()
                    guard index < pending.count, !cancelled() else { return }
                    WaveformSource.buildSeekIndex(pending[index], cancelled: cancelled)
                    counters.lock.lock(); counters.done += 1; let finished = counters.done; counters.lock.unlock()
                    DispatchQueue.main.async { if !cancelled() { progress(finished, pending.count) } }
                }
            }
        }.value
    }
}

private final class WaveformSource: NSObject {
    static let baseStep = TimelineAudioWaveform.peakFramesPerInterval
    private static let recordBytes = 4
    private static let magic = Array("JARASPK4".utf8)
    private static let seekMagic = Array("JARSEEK1".utf8)
    private static let indexedExtensions: Set<String> = ["mp3", "flac", "ogg", "oga", "opus", "m4a", "aac"]
    private struct Stored: Decodable {
        let version: Int
        let size: Int64
        let modified: TimeInterval
        let rate: Double
        let frames: Int64
        let channels: Int
        let samples: Data
    }
    private struct Level {
        let step: Int
        let samples: Data
    }
    private final class Mapping {
        let pointer: UnsafeMutableRawPointer
        let count: Int
        init?(_ url: URL) {
            let descriptor = Darwin.open(url.path, O_RDONLY)
            guard descriptor >= 0 else { return nil }
            defer { Darwin.close(descriptor) }
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_size >= 48,
                  info.st_size <= Int.max else { return nil }
            count = Int(info.st_size)
            guard let address = mmap(nil, count, PROT_READ, MAP_PRIVATE, descriptor, 0),
                  address != MAP_FAILED else { return nil }
            pointer = address
            // Viewing one song must not read ahead through an entire project.
            madvise(pointer, count, MADV_RANDOM)
        }
        deinit { munmap(pointer, count) }
        func data(offset: Int, count: Int) -> Data {
            Data(bytesNoCopy: pointer.advanced(by: offset), count: count, deallocator: .none)
        }
    }
    let samples: Data
    private let levels: [Level]
    private let mapping: Mapping?
    private let hasSeekIndex: Bool
    var cost: Int { samples.count + levels.reduce(0) { $0 + $1.samples.count } }
    var mappedByteCount: Int { mapping?.count ?? 0 }
    var ownedByteCount: Int { mapping == nil ? cost : 0 }
    let rate: Double
    let frames: Int64
    let channels: Int

    private init(samples: Data, rate: Double, frames: Int64, channels: Int,
                 levels: [Level]? = nil, mapping: Mapping? = nil, hasSeekIndex: Bool = false) {
        self.samples = samples; self.rate = rate; self.frames = frames; self.channels = channels
        self.levels = levels ?? Self.pyramid(samples: samples, frames: frames, channels: channels)
        self.mapping = mapping
        self.hasSeekIndex = hasSeekIndex
    }
    private static func pyramid(samples: Data, frames: Int64, channels: Int) -> [Level] {
        var result: [Level] = []
        var input = samples, sourceStep = baseStep
        var count = Int((frames + Int64(baseStep) - 1) / Int64(baseStep))
        while count > 1 && sourceStep < 1 << 26 {
            let nextStep = sourceStep * 4, nextCount = (count + 3) / 4
            var output = Data(count: nextCount * channels * recordBytes)
            input.withUnsafeBytes { raw in
                output.withUnsafeMutableBytes { out in
                    for bucket in 0..<nextCount {
                        for channel in 0..<channels {
                            var high = Int16.min, low = Int16.max
                            for source in (bucket * 4)..<min(count, bucket * 4 + 4) {
                                let offset = (source * channels + channel) * recordBytes
                                high = max(high, Int16(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: Int16.self)))
                                low = min(low, Int16(littleEndian: raw.loadUnaligned(fromByteOffset: offset + 2, as: Int16.self)))
                            }
                            let offset = (bucket * channels + channel) * recordBytes
                            out.storeBytes(of: high.littleEndian, toByteOffset: offset, as: Int16.self)
                            out.storeBytes(of: low.littleEndian, toByteOffset: offset + 2, as: Int16.self)
                        }
                    }
                }
            }
            result.append(Level(step: nextStep, samples: output))
            input = output; sourceStep = nextStep; count = nextCount
        }
        return result
    }
    private static func appendSeekIndex(_ index: Data, to data: inout Data) {
        guard !index.isEmpty else { return }
        data.append(index)
        data.append(contentsOf: seekMagic)
        var count = UInt64(index.count / 16).littleEndian
        withUnsafeBytes(of: &count) { data.append(contentsOf: $0) }
    }
        typealias SeekIndexBuilder = (URL, Int64, Double, () -> Bool) -> Data?

    static func configureSeekIndexWorker(build: @escaping SeekIndexBuilder, shouldYield: @escaping () -> Bool) {
        seekIndexBuilder.value = build
        seekIndexUpgrades.configure(build: build, shouldYield: shouldYield)
    }
    private final class SeekIndexBuilderBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: SeekIndexBuilder?
        var value: SeekIndexBuilder? {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); stored = newValue; lock.unlock() }
        }
    }
    private static let seekIndexBuilder = SeekIndexBuilderBox()
    /// A compressed stem whose current peak file has no seek index yet.
    static func needsSeekIndex(_ media: URL) -> Bool {
        guard indexedExtensions.contains(media.pathExtension.lowercased()) else { return false }
        return autoreleasepool { cached(media).map { !$0.source.hasSeekIndex } ?? false }
    }
    /// Builds the missing seek index now and stores it in the peak file.
    static func buildSeekIndex(_ media: URL, cancelled: @escaping () -> Bool) {
        guard let build = seekIndexBuilder.value else { return }
        autoreleasepool {
            guard let current = cached(media), !current.source.hasSeekIndex, let mapping = current.source.mapping,
                  let index = build(media, current.header.frames, current.header.rate, cancelled),
                  !index.isEmpty, !cancelled() else { return }
            var upgraded = Data(bytes: mapping.pointer, count: mapping.count)
            appendSeekIndex(index, to: &upgraded)
            try? upgraded.write(to: cacheURL(media), options: .atomic)
        }
    }

    private final class SeekIndexUpgradeQueue: @unchecked Sendable {
        struct Job {
            let media: URL
            let destination: URL
            let header: TimelineAudioWaveform.Header
            let size: Int64
            let modified: TimeInterval
            var key: String { "\(destination.path):\(size):\(modified)" }

            func run(build: SeekIndexBuilder, shouldYield: @escaping () -> Bool) -> Bool {
                func identity(_ url: URL) -> (Int64, Date, UInt64)? {
                    guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                          let bytes = (attrs[.size] as? NSNumber)?.int64Value,
                          let time = attrs[.modificationDate] as? Date,
                          let file = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value else { return nil }
                    return (bytes, time, file)
                }
                guard let originalMedia = identity(media), originalMedia.0 == size,
                      abs(originalMedia.1.timeIntervalSinceReferenceDate - modified) <= 0.002,
                      let originalCache = identity(destination),
                      let source = WaveformSource.mapped(destination, header: header, size: size, modified: modified),
                      !source.hasSeekIndex, let mapping = source.mapping else { return false }
                var interrupted = false
                let index = build(media, header.frames, header.rate) {
                    if shouldYield() { interrupted = true }
                    return interrupted
                }
                if interrupted || shouldYield() { return true }
                guard let index, !index.isEmpty, let currentMedia = identity(media), currentMedia == originalMedia,
                      let currentCache = identity(destination), currentCache == originalCache else { return false }
                // The old mapping stays usable for the existing waveform view.
                // Only this single file's peak bytes are copied for atomic replacement.
                var upgraded = Data(bytes: mapping.pointer, count: mapping.count)
                WaveformSource.appendSeekIndex(index, to: &upgraded)
                if shouldYield() { return true }
                try? upgraded.write(to: destination, options: .atomic)
                return false
            }
        }
        let worker = DispatchQueue(label: "catlive.waveformSeekIndex", qos: .utility)
        private var seen = Set<String>()
        private var pending: [Job] = []
        private var scheduled = false
        private var build: SeekIndexBuilder?
        private var shouldYield: () -> Bool = { false }

        func configure(build: @escaping SeekIndexBuilder, shouldYield: @escaping () -> Bool) {
            worker.async { [self] in
                self.build = build
                self.shouldYield = shouldYield
            }
        }

        func enqueue(_ job: Job) {
            worker.async { [self] in
                guard build != nil, seen.insert(job.key).inserted else { return }
                pending.append(job)
                if !scheduled { schedule(after: .milliseconds(700)) }
            }
        }
        private func schedule(after delay: DispatchTimeInterval) {
            scheduled = true
            worker.asyncAfter(deadline: .now() + delay) { [self] in
                guard let build, !pending.isEmpty else { scheduled = false; return }
                if shouldYield() { schedule(after: .milliseconds(50)); return }
                let job = pending.removeFirst()
                let interrupted = autoreleasepool { job.run(build: build, shouldYield: shouldYield) }
                if interrupted { pending.insert(job, at: 0) }
                schedule(after: .milliseconds(interrupted ? 50 : 130))
            }
        }
    }
    private static let seekIndexUpgrades = SeekIndexUpgradeQueue()
    private static func enqueueSeekIndexUpgrade(_ media: URL, destination: URL, header: TimelineAudioWaveform.Header,
                                                size: Int64, modified: TimeInterval) {
        guard indexedExtensions.contains(media.pathExtension.lowercased()) else { return }
        seekIndexUpgrades.enqueue(.init(media: media, destination: destination, header: header, size: size, modified: modified))
    }
        private func persist(to destination: URL, media: URL, size: Int64, modified: TimeInterval, cancelled: () -> Bool) {
        let entries = [Level(step: Self.baseStep, samples: samples)] + levels
        var encoded = Data(Self.magic)
        func append<T>(_ value: T) { var value = value; withUnsafeBytes(of: &value) { encoded.append(contentsOf: $0) } }
        append(size.littleEndian); append(modified.bitPattern.littleEndian)
        append(rate.bitPattern.littleEndian); append(frames.littleEndian)
        append(UInt32(channels).littleEndian); append(UInt32(entries.count).littleEndian)
        var offset = 48 + entries.count * 24
        for entry in entries {
            append(UInt64(entry.step).littleEndian); append(UInt64(offset).littleEndian)
            append(UInt64(entry.samples.count).littleEndian); offset += entry.samples.count
        }
        for entry in entries { encoded.append(entry.samples) }
        guard !cancelled() else { return }
        try? FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard (try? encoded.write(to: destination, options: .atomic)) != nil else { return }
                let header = TimelineAudioWaveform.Header(rate: rate, frames: frames,
            channels: channels == 1 ? 1 : channels - 1, sourcePath: media.path, sourceVersion: "\(size):\(modified)")
        Self.enqueueSeekIndexUpgrade(media, destination: destination, header: header, size: size, modified: modified)
            }
    private static func mapped(_ destination: URL, header: TimelineAudioWaveform.Header,
                               size: Int64, modified: TimeInterval) -> WaveformSource? {
        guard let mapping = Mapping(destination) else { return nil }
        return mapped(mapping, header: header, size: size, modified: modified)
    }
    private static func mapped(_ mapping: Mapping, header: TimelineAudioWaveform.Header,
                               size: Int64, modified: TimeInterval) -> WaveformSource? {
        let raw = UnsafeRawBufferPointer(start: mapping.pointer, count: mapping.count)
        func u64(_ offset: Int) -> UInt64 { UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self)) }
        func u32(_ offset: Int) -> UInt32 { UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
        guard Array(raw.prefix(8)) == magic, u64(8) == UInt64(bitPattern: size),
              Double(bitPattern: u64(16)).isFinite,
              abs(Double(bitPattern: u64(16)) - modified) <= 0.002,
              u64(24) == header.rate.bitPattern,
              u64(32) == UInt64(bitPattern: header.frames),
              u32(40) == header.channels + (header.channels > 1 ? 1 : 0) else { return nil }
        let count = Int(u32(44)), channels = Int(u32(40))
        guard count > 0, count <= 16, channels > 0, channels <= 256,
              48 + count * 24 <= mapping.count else { return nil }
        var entries: [Level] = [], expectedOffset = 48 + count * 24, expectedStep = baseStep
        for index in 0..<count {
            let position = 48 + index * 24
            let step = u64(position), offset = u64(position + 8), length = u64(position + 16)
            let buckets = (header.frames + Int64(expectedStep) - 1) / Int64(expectedStep)
            guard step == UInt64(expectedStep), offset == UInt64(expectedOffset),
                  buckets <= Int.max / (channels * recordBytes),
                  length == UInt64(buckets) * UInt64(channels * recordBytes),
                  length <= UInt64(mapping.count - expectedOffset) else { return nil }
            entries.append(Level(step: expectedStep, samples: mapping.data(offset: expectedOffset, count: Int(length))))
            expectedOffset += Int(length); expectedStep *= 4
        }
        if expectedOffset != mapping.count {
            let remaining = mapping.count - expectedOffset
            guard remaining >= 32, remaining % 16 == 0,
                  raw[(mapping.count - 16)..<(mapping.count - 8)].elementsEqual(seekMagic),
                  u64(mapping.count - 8) == UInt64((remaining - 16) / 16) else { return nil }
        }
        guard let first = entries.first,
              entries.last!.step >= 1 << 26 || header.frames <= Int64(entries.last!.step) else { return nil }
        return WaveformSource(samples: first.samples, rate: header.rate, frames: header.frames,
            channels: channels, levels: Array(entries.dropFirst()), mapping: mapping, hasSeekIndex: expectedOffset < mapping.count)
    }
    static func cacheURL(_ url: URL) -> URL { WaveformCacheLocation.url(for: url) }
    static func cached(_ url: URL) -> (header: TimelineAudioWaveform.Header, source: WaveformSource)? {
        let destination = cacheURL(url)
        guard let mapping = Mapping(destination),
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.int64Value, size > 0,
              let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate else { return nil }
        let raw = UnsafeRawBufferPointer(start: mapping.pointer, count: mapping.count)
        guard raw.prefix(8).elementsEqual(magic) else { return nil }
        let rate = Double(bitPattern: UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: 24, as: UInt64.self)))
        let frames = Int64(littleEndian: raw.loadUnaligned(fromByteOffset: 32, as: Int64.self))
        let storedChannels = Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 40, as: UInt32.self)))
        // Stereo and up store one additional mono overview. Reject metadata
        // that is impossible for the native peak writer before validating it.
        guard rate.isFinite, rate > 0, frames > 0, frames <= Int64.max - (1 << 32),
              storedChannels == 1 || (3...256).contains(storedChannels) else { return nil }
        let header = TimelineAudioWaveform.Header(rate: rate, frames: frames,
            channels: storedChannels == 1 ? 1 : storedChannels - 1, sourcePath: url.path,
            sourceVersion: "\(size):\(modified)")
        guard let source = mapped(mapping, header: header, size: size, modified: modified) else { return nil }
        if !source.hasSeekIndex { enqueueSeekIndexUpgrade(url, destination: destination, header: header, size: size, modified: modified) }
        return (header, source)
    }
    static func hasCurrentPeakFile(_ url: URL) -> Bool {
        autoreleasepool { cached(url) != nil }
    }

    static func loadOrBuild(_ url: URL, header: TimelineAudioWaveform.Header, buildIfMissing: Bool = true, cancelled: () -> Bool = { false }) throws -> WaveformSource {
        if cancelled() { throw CancellationError() }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate ?? 0
        let destination = cacheURL(url)
        if let cached = mapped(destination, header: header, size: size, modified: modified) {
            if !cached.hasSeekIndex { enqueueSeekIndexUpgrade(url, destination: destination, header: header, size: size, modified: modified) }
            return cached
        }
        let count = Int((header.frames + Int64(baseStep) - 1) / Int64(baseStep))
        let storedChannels = header.channels + (header.channels > 1 ? 1 : 0)
        let expectedBytes = count * storedChannels * recordBytes
        // Read old peak caches once; migration never decodes their audio again.
        // Ignoring old coarser levels also avoids allocating their duplicate data.
        if let data = try? Data(contentsOf: destination, options: .mappedIfSafe),
           let saved = try? PropertyListDecoder().decode(Stored.self, from: data),
           (saved.version == 2 || saved.version == 3), saved.size == size, abs(saved.modified - modified) <= 0.002,
           saved.frames == header.frames, saved.rate == header.rate, saved.channels == storedChannels,
           saved.samples.count == count * storedChannels * 20 {
            var packed = Data(count: expectedBytes)
            saved.samples.withUnsafeBytes { input in
                packed.withUnsafeMutableBytes { output in
                    for index in 0..<(count * storedChannels) {
                        let low = Float(bitPattern: UInt32(littleEndian: input.loadUnaligned(fromByteOffset: index * 20 + 8, as: UInt32.self)))
                        let high = Float(bitPattern: UInt32(littleEndian: input.loadUnaligned(fromByteOffset: index * 20 + 12, as: UInt32.self)))
                        output.storeBytes(of: WaveformPeakCodec.encode(high).littleEndian, toByteOffset: index * 4, as: Int16.self)
                        output.storeBytes(of: WaveformPeakCodec.encode(low).littleEndian, toByteOffset: index * 4 + 2, as: Int16.self)
                    }
                }
            }
            let source = WaveformSource(samples: packed, rate: saved.rate, frames: saved.frames, channels: saved.channels)
            source.persist(to: destination, media: url, size: size, modified: modified, cancelled: cancelled)
            return mapped(destination, header: header, size: size, modified: modified) ?? source
        }
        // Opening a native project may map existing peaks, but must not wait
        // for a full PCM pass over every uncached stem. Visible sources are
        // prepared by prepareSource on its worker and persisted for next time.
        guard buildIfMissing else { throw NSError(domain: "JarasWaveform", code: 3) }
        let audio = try AudioFileRead.openMedia(url)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: AVAudioFrameCount(TimelineAudioWaveform.blockFrames)) else {
            throw NSError(domain: "JarasWaveform", code: 1)
        }
        var data = Data(capacity: expectedBytes)
        func append(_ value: Float) { var packed = WaveformPeakCodec.encode(value).littleEndian; withUnsafeBytes(of: &packed) { data.append(contentsOf: $0) } }
        var position: Int64 = 0
        var minimums = Array(repeating: Float.infinity, count: storedChannels)
        var maximums = Array(repeating: -Float.infinity, count: storedChannels)
        func finishInterval() {
            for channel in 0..<storedChannels {
                append(maximums[channel]); append(minimums[channel])
                maximums[channel] = -.infinity; minimums[channel] = .infinity
            }
        }
        while position < header.frames {
            if cancelled() { throw CancellationError() }
            let requested = AVAudioFrameCount(min(Int64(TimelineAudioWaveform.blockFrames), header.frames - position))
            guard try AudioFileRead.read(audio, into: buffer, frameCount: requested) else {
                if AudioFileRead.hasPacketPadding(audio, through: header.frames) {
                    if position % Int64(baseStep) != 0 {
                        for channel in 0..<storedChannels {
                            minimums[channel] = min(0, minimums[channel])
                            maximums[channel] = max(0, maximums[channel])
                        }
                        finishInterval()
                    }
                    data.append(Data(repeating: 0, count: expectedBytes - data.count))
                }
                break
            }
            guard let pointers = buffer.floatChannelData, buffer.frameLength > 0 else { break }
            var offset = 0
            while offset < Int(buffer.frameLength) {
                let length = min(baseStep - Int(position % Int64(baseStep)), Int(buffer.frameLength) - offset)
                for channel in 0..<header.channels {
                    let pointer = pointers[channel].advanced(by: offset * buffer.stride)
                    var minimum: Float = 0, maximum: Float = 0
                    vDSP_minv(pointer, vDSP_Stride(buffer.stride), &minimum, vDSP_Length(length))
                    vDSP_maxv(pointer, vDSP_Stride(buffer.stride), &maximum, vDSP_Length(length))
                    minimums[channel] = min(minimums[channel], minimum)
                    maximums[channel] = max(maximums[channel], maximum)
                }
                // Mono peaks must come from the signed audio mix. Summing peak
                // magnitudes would lose cancellation between opposite channels.
                if header.channels > 1 {
                    func mixed(_ index: Int) -> Float { (pointers[0][(offset + index) * buffer.stride] + pointers[1][(offset + index) * buffer.stride]) * 0.5 }
                    var minimum = mixed(0), maximum = minimum
                    for index in 1..<length {
                        let sample = mixed(index); minimum = min(minimum, sample); maximum = max(maximum, sample)
                    }
                    minimums[header.channels] = min(minimums[header.channels], minimum)
                    maximums[header.channels] = max(maximums[header.channels], maximum)
                }
                offset += length
                position += Int64(length)
                if position % Int64(baseStep) == 0 || position == header.frames { finishInterval() }
            }
        }
        guard data.count == expectedBytes else { throw NSError(domain: "JarasWaveform", code: 2) }
        let source = WaveformSource(samples: data, rate: header.rate, frames: header.frames, channels: storedChannels)
        if let current = try? FileManager.default.attributesOfItem(atPath: url.path),
           (current[.size] as? NSNumber)?.int64Value == size,
           (current[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate == modified {
            source.persist(to: destination, media: url, size: size, modified: modified, cancelled: cancelled)
            return mapped(destination, header: header, size: size, modified: modified) ?? source
        }
        return source
    }
    func remotePeak(_ start: Double, _ end: Double) -> Float {
        guard start.isFinite, end.isFinite, end > start, end > 0, start < Double(frames) / rate else { return 0 }
        let step = Self.baseStep
        let first = Int(max(0, start) * rate) / step
        let last = Int(min(Double(frames), ceil(end * rate)) + Double(step - 1)) / step
        var cursor = first, peak: Float = 0
        while cursor < last {
            let level = levels.reversed().first {
                let factor = $0.step / step
                return factor <= last - cursor && cursor.isMultiple(of: factor)
            }
            let factor = (level?.step ?? step) / step
            let data = level?.samples ?? samples
            let base = cursor / factor * channels * Self.recordBytes
            if base + channels * Self.recordBytes <= data.count {
                data.withUnsafeBytes { bytes in
                    for field in stride(from: 0, to: channels * Self.recordBytes, by: 2) {
                        let value = bytes.loadUnaligned(fromByteOffset: base + field, as: Int16.self)
                        peak = max(peak, abs(WaveformPeakCodec.decode(Int16(littleEndian: value))))
                    }
                }
            }
            cursor += factor
        }
        return peak
    }

    func peakLevels() -> [Float] {
        let count = samples.count / (channels * Self.recordBytes)
        return samples.withUnsafeBytes { raw in
            (0..<count).map { index in
                var peak: Float = 0
                for channel in 0..<channels {
                    let offset = (index * channels + channel) * Self.recordBytes
                    for field in [0, 2] {
                        let value = WaveformPeakCodec.decode(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: offset + field, as: Int16.self)))
                        peak = max(peak, abs(value))
                    }
                }
                return peak
            }
        }
    }
    /// Materialize only one visible block. At most two intervals of an indexed
    /// level are merged for a power-of-two request; work is bounded by pixels.
    func vertices(start: Int64, step: Int, span: Int, key: String) -> TimelineAudioWaveform.VertexBlock {
        let step = max(Self.baseStep, step)
        let remaining = max(0, min(Int64(span), frames - start))
        let count = Int((remaining + Int64(step) - 1) / Int64(step))
        let level = levels.last { $0.step <= step }
        let sourceStep = level?.step ?? Self.baseStep
        let data = level?.samples ?? samples
        // Build each channel in one local array, avoiding repeated nested-array
        // mutation checks for every emitted peak pair.
        let points = data.withUnsafeBytes { raw -> [[SIMD2<Float>]] in
            (0..<channels).map { channel in
                var points: [SIMD2<Float>] = []
                points.reserveCapacity(count * 2)
                for bucket in 0..<count {
                    let first = (Int(start) + bucket * step) / sourceStep
                    let last = min(Int((frames + Int64(sourceStep) - 1) / Int64(sourceStep)), first + step / sourceStep)
                    var maximum = Int16.min, minimum = Int16.max
                    for source in first..<last {
                        let offset = (source * channels + channel) * Self.recordBytes
                        guard offset + Self.recordBytes <= raw.count else { continue }
                        maximum = max(maximum, Int16(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: Int16.self)))
                        minimum = min(minimum, Int16(littleEndian: raw.loadUnaligned(fromByteOffset: offset + 2, as: Int16.self)))
                    }
                    // Each pair describes the full interval rectangle. Clipping
                    // a one-sample item inside a peak interval keeps it visible.
                    let firstX = Float(bucket * step)
                    let lastX = Float(min(remaining, Int64((bucket + 1) * step)))
                    let high = -WaveformPeakCodec.decode(maximum), low = -WaveformPeakCodec.decode(minimum)
                    points.append(SIMD2(firstX, high))
                    points.append(SIMD2(lastX, low))
                }
                return points
            }
        }
        return TimelineAudioWaveform.VertexBlock(channels: points, start: start,
            end: start + remaining, step: step, rate: rate, key: key, isPeakEnvelope: true)
    }
    func geometry(start: Int64, step: Int, span: Int) -> TimelineAudioWaveform.Geometry {
        let block = vertices(start: start, step: step, span: span, key: "")
        return TimelineAudioWaveform.Geometry(vertices: block)
    }
}
