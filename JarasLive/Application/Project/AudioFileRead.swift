import AVFoundation

/// Some MP3 gapless headers overstate the final decoded sample count by a
/// fraction of one packet. AVAudioFile then reports EOF (sometimes nilError)
/// after successfully decoding all samples. Other errors remain errors.
enum AudioFileRead {
    static func sourceDuration(_ url: URL) throws -> Double {
        let duration: Double
        if let file = try? AVAudioFile(forReading: url) {
            duration = Double(file.length) / file.processingFormat.sampleRate
        } else {
            let asset = AVURLAsset(url: url)
            guard asset.isReadable, !asset.tracks(withMediaType: .video).isEmpty else {
                throw MediaError.invalidAudioFormat(url)
            }
            duration = asset.duration.seconds
        }
        guard duration.isFinite, duration > 0 else { throw MediaError.invalidAudioFormat(url) }
        return duration
    }
    private static let mediaLock = NSLock()
    // One decoder at a time across project tabs. Cancelling a cursor/project
    // request removes its queued operation and releases the awaiting UI task;
    // an already running decoder checks cancellation between media packets.
    private static let preparationQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "CatLive.idleMediaPreparation"
        queue.qualityOfService = .utility
        queue.maxConcurrentOperationCount = 1
        return queue
    }()
    static let transportPreparationParallelism = 6
    private static let transportPreparationQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "CatLive.transportMediaPreparation"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = transportPreparationParallelism
        return queue
    }()
    private final class Preparation<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private let drainOnCancel: Bool
        private var running = false
        private var cancelled = false
        private var continuation: CheckedContinuation<Value, Error>?
        private weak var operation: Operation?
        var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
        init(drainOnCancel: Bool) { self.drainOnCancel = drainOnCancel }
        func start() -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard !cancelled else { return false }
            running = true
            return true
        }
        func begin(_ continuation: CheckedContinuation<Value, Error>, operation: Operation) {
            lock.lock()
            let wasCancelled = cancelled
            if !wasCancelled { self.continuation = continuation; self.operation = operation }
            lock.unlock()
            if wasCancelled { operation.cancel(); continuation.resume(throwing: CancellationError()) }
        }
        func finish(_ result: Result<Value, Error>) {
            lock.lock()
            let continuation = self.continuation, wasCancelled = cancelled
            self.continuation = nil; operation = nil
            lock.unlock()
            continuation?.resume(with: wasCancelled ? .failure(CancellationError()) : result)
        }
        func cancel() {
            lock.lock()
            cancelled = true
            // A transport worker may still own a reserved audio source.
            // Return it to the graph only after that worker has exited.
            if running && drainOnCancel { lock.unlock(); return }
            let continuation = self.continuation, operation = self.operation
            self.continuation = nil; self.operation = nil
            lock.unlock()
            operation?.cancel()
            continuation?.resume(throwing: CancellationError())
        }
    }
    /// Only immutable requests and exclusively owned readers/buffers cross
    /// this boundary. No AVAudioEngine graph or live player's reader may enter.
    static func prepare<Value: Sendable>(
        forTransport: Bool = false,
        _ work: @escaping @Sendable (_ cancelled: @escaping @Sendable () -> Bool) throws -> Value
    ) async throws -> Value {
        let request = Preparation<Value>(drainOnCancel: forTransport)
        let value: Value = try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let operation = BlockOperation {
                    guard request.start() else { request.finish(.failure(CancellationError())); return }
                    request.finish(Result { try work { request.isCancelled } })
                }
                request.begin(continuation, operation: operation)
                (forTransport ? transportPreparationQueue : preparationQueue).addOperation(operation)
            }
        }, onCancel: { request.cancel() })
        try Task.checkCancellation()
        return value
    }
    enum MediaError: LocalizedError {
        /// Only a readable movie with a video track and no audio track can
        /// produce this result. Decoder and filesystem errors remain errors.
        case noAudioStream(URL)
        case invalidAudioFormat(URL)
        var errorDescription: String? {
            switch self {
            case .noAudioStream(let url): return "This video has no audio stream: \(url.lastPathComponent)"
            case .invalidAudioFormat(let url): return "Cannot decode the audio format: \(url.lastPathComponent)"
            }
        }
    }
    static func isVideoWithoutAudio(_ error: Error) -> Bool {
        guard let mediaError = error as? MediaError else { return false }
        if case .noAudioStream = mediaError { return true }
        return false
    }
    /// Audio-only containers stay on their native decoder. Movie soundtracks
    /// are decoded once into a bounded disk cache, never in the render callback.
    static func openMedia(_ url: URL, cancelled: () -> Bool = { false }) throws -> AVAudioFile {
        if cancelled() { throw CancellationError() }
        try Task.checkCancellation()
        let audioError: Error
        do { return try AVAudioFile(forReading: url) }
        catch { audioError = error }
        // Check the source before asking AVAsset for tracks: a missing or
        // inaccessible file also yields an empty track list, not a silent movie.
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let asset = AVURLAsset(url: url)
        let tracks = asset.tracks
        var assetError: NSError?
        guard asset.statusOfValue(forKey: "tracks", error: &assetError) == .loaded else {
            throw assetError ?? audioError
        }
        guard let track = tracks.first(where: { $0.mediaType == .audio }) else {
            guard asset.isReadable, tracks.contains(where: { $0.mediaType == .video }) else { throw audioError }
            throw MediaError.noAudioStream(url)
        }
        guard let rawDescription = track.formatDescriptions.first,
              let source = CMAudioFormatDescriptionGetStreamBasicDescription(rawDescription as! CMAudioFormatDescription)?.pointee,
              source.mSampleRate.isFinite, source.mSampleRate > 0, source.mChannelsPerFrame > 0 else {
            throw MediaError.invalidAudioFormat(url)
        }
        let signature = url.standardizedFileURL.path + "|" + String(describing: attributes[.size]) + "|" + String((attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
        var hash: UInt64 = 14695981039346656037
        for byte in signature.utf8 { hash = (hash ^ UInt64(byte)) &* 1099511628211 }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("CatLive-MovieAudio", isDirectory: true)
        let cached = folder.appendingPathComponent(String(hash, radix: 16) + ".caf")
        if let file = try? AVAudioFile(forReading: cached) { return file }
        if cancelled() { throw CancellationError() }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let temporary = folder.appendingPathComponent(UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let rate = source.mSampleRate, channels = source.mChannelsPerFrame
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false]
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw NSError(domain: "CatLive.Media", code: 2) }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? NSError(domain: "CatLive.Media", code: 3) }
        do {
            let writer = try AVAudioFile(forWriting: temporary, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: true)
            while let sample = output.copyNextSampleBuffer() {
                try Task.checkCancellation()
                if cancelled() { throw CancellationError() }
                let count = CMSampleBufferGetNumSamples(sample)
                guard count > 0, let data = CMSampleBufferGetDataBuffer(sample),
                      let buffer = AVAudioPCMBuffer(pcmFormat: writer.processingFormat, frameCapacity: AVAudioFrameCount(count)),
                      let samples = buffer.floatChannelData?[0] else { throw NSError(domain: "CatLive.Media", code: 4) }
                buffer.frameLength = AVAudioFrameCount(count)
                let bytes = count * Int(channels) * MemoryLayout<Float>.size
                guard CMBlockBufferGetDataLength(data) == bytes,
                      CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: bytes, destination: samples) == kCMBlockBufferNoErr else { throw NSError(domain: "CatLive.Media", code: 5) }
                try writer.write(from: buffer)
            }
            guard reader.status == .completed else { throw reader.error ?? NSError(domain: "CatLive.Media", code: 6) }
        } catch { reader.cancelReading(); throw error }
        if cancelled() { throw CancellationError() }
        // Conversion is independent per source. Serialize only publication:
        // a cold movie in another tab must not hold this lock for its duration.
        // Concurrent callers can finish the same movie; the first complete
        // cache file wins, and the other caller discards its private temporary.
        mediaLock.lock(); defer { mediaLock.unlock() }
        if cancelled() { throw CancellationError() }
        if let file = try? AVAudioFile(forReading: cached) { return file }
        if FileManager.default.fileExists(atPath: cached.path) { try FileManager.default.removeItem(at: cached) }
        try FileManager.default.moveItem(at: temporary, to: cached)
        return try AVAudioFile(forReading: cached)
    }
    static func hasMP3Padding(_ file: AVAudioFile) -> Bool {
        let format = file.fileFormat.streamDescription.pointee
        let remaining = file.length - file.framePosition
        return format.mFormatID == kAudioFormatMPEGLayer3 && format.mFramesPerPacket > 0 &&
            file.framePosition > 0 && remaining > 0 && remaining < Int64(format.mFramesPerPacket)
    }
    static func toleratesEnd(_ error: Error, file: AVAudioFile, buffer: AVAudioPCMBuffer) -> Bool {
        let error = error as NSError
        let eof = error.domain == NSOSStatusErrorDomain && error.code == -39
        let decoderEOF = error.domain == "Foundation._GenericObjCError" && error.code == 0
        return (eof || decoderEOF) && buffer.frameLength == 0 && hasMP3Padding(file)
    }
    @discardableResult static func read(_ file: AVAudioFile, into buffer: AVAudioPCMBuffer,
                                       frameCount: AVAudioFrameCount? = nil) throws -> Bool {
        buffer.frameLength = 0
        do { try file.read(into: buffer, frameCount: frameCount ?? buffer.frameCapacity) }
        catch {
            guard toleratesEnd(error, file: file, buffer: buffer) else { throw error }
            return false
        }
        if buffer.frameLength == 0, file.framePosition < file.length, !hasMP3Padding(file) {
            throw NSError(domain: NSOSStatusErrorDomain, code: -39)
        }
        return buffer.frameLength > 0
    }
}
