import AVFoundation
import CoreImage
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// Which sound goes into a region video export.
enum RegionVideoAudio: String, CaseIterable, Identifiable, Sendable {
    case original = "Original video audio", region = "Region audio", none = "No audio"
    var id: String { rawValue }
}

/// Exports what the projection shows inside one region as a single video, like an editor:
/// the first unmuted track wins from the top down, gaps stay black and the file always
/// lasts exactly as long as the region.
enum RegionVideoExport {
    struct Segment: Sendable {
        let start: Double
        let end: Double
        /// The visual item at this time (adjusted video already resolved), or nil for black.
        let clip: AudioClip?
    }

    /// The region's projection items. Images are left out when the user declines them.
    static func visualSong(_ song: Song, region: Part, includeImages: Bool) -> Song {
        var copy = song
        copy.tracks = song.tracks.compactMap { track in
            guard !track.kind.isTeleprompter else { return nil }
            var kept = track
            kept.clips = track.clips.filter { clip in
                clip.isProjectionMedia && (includeImages || !clip.isImage) &&
                    clip.startTime < region.endTime && clip.startTime + clip.duration > region.startTime &&
                    song.itemBelongs(clip, to: region.id)
            }
            return kept.clips.isEmpty ? nil : kept
        }
        return copy
    }

    static func hasImages(_ song: Song, region: Part) -> Bool {
        visualSong(song, region: region, includeImages: true).tracks.contains { $0.clips.contains(where: \.isImage) }
    }

    /// Splits the region where the visible item can change and asks the projection rule
    /// (`firstProjectionItem`) which item is on screen in each piece.
    static func segments(_ song: Song, range: Range<Double>) -> [Segment] {
        var cuts: Set<Double> = [range.lowerBound, range.upperBound]
        for track in song.tracks {
            for clip in track.clips {
                cuts.insert(clip.startTime)
                cuts.insert(clip.startTime + clip.duration)
                for point in clip.adjustedVideo?.points ?? [] { cuts.insert(clip.startTime + point.time) }
            }
        }
        let sorted = cuts.filter { $0 >= range.lowerBound && $0 <= range.upperBound }.sorted()
        return zip(sorted, sorted.dropFirst()).compactMap { start, end in
            guard end - start > 0.000001 else { return nil }
            return Segment(start: start, end: end, clip: song.firstProjectionItem(at: (start + end) / 2))
        }
    }

    /// The source time shown at a timeline position, following the projection's loop rule.
    static func sourceTime(_ clip: AudioClip, at position: Double) -> Double {
        var source = clip.sourceOffset + (position - clip.startTime) * clip.audioRate
        if let length = clip.loopLength, length > 0 {
            let start = clip.loopStart ?? clip.sourceOffset
            var phase = (source - start).truncatingRemainder(dividingBy: length)
            if phase < 0 { phase += length }
            source = start + phase
        }
        return source
    }

    static func uniqueURL(_ name: String, in directory: URL) -> URL {
        var names = MediaFileNames(directory: directory)
        return directory.appendingPathComponent(names.allocate(MultitrackRenderer.safeName(name) + ".mp4"))
    }

    private static func time(_ value: Double) -> CMTime { CMTime(seconds: value, preferredTimescale: 600000) }
    private static func failure(_ key: String) -> Error { ProjectError.invalid(JarasLocalization.string(key)) }
    private static func check(_ cancellation: AudioExportCancellation) throws {
        if cancellation.cancelled { throw CancellationError() }
    }

    /// Reads decoded frames of one video in order, restarting only on a backward or long jump.
    private final class FrameReader {
        let track: AVAssetTrack
        private let asset: AVURLAsset
        private let orientation: CGImagePropertyOrientation
        private var reader: AVAssetReader?
        private var output: AVAssetReaderTrackOutput?
        private var current: (time: Double, image: CIImage)?
        private var upcoming: (time: Double, image: CIImage)?
        private var position = 0.0
        private var ended = false

        init(url: URL) throws {
            asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            guard let track = asset.tracks(withMediaType: .video).first else { throw RegionVideoExport.failure("The video stream could not be read.") }
            self.track = track
            let t = track.preferredTransform
            if t.a == 0 && t.b == 1 && t.c == -1 && t.d == 0 { orientation = .right }
            else if t.a == 0 && t.b == -1 && t.c == 1 && t.d == 0 { orientation = .left }
            else if t.a == -1 && t.d == -1 { orientation = .down }
            else { orientation = .up }
        }

        private func restart(at source: Double) throws {
            reader?.cancelReading()
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ])
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { throw RegionVideoExport.failure("The video stream could not be read.") }
            reader.add(output)
            let start = max(track.timeRange.start.seconds, source - 0.1)
            reader.timeRange = CMTimeRange(start: RegionVideoExport.time(start), end: CMTimeRangeGetEnd(track.timeRange))
            guard reader.startReading() else { throw reader.error ?? RegionVideoExport.failure("The video stream could not be read.") }
            self.reader = reader; self.output = output
            current = nil; upcoming = nil; ended = false; position = start
        }

        private func read() -> (time: Double, image: CIImage)? {
            guard let output, let sample = output.copyNextSampleBuffer() else { return nil }
            guard let pixels = CMSampleBufferGetImageBuffer(sample) else { return read() }
            let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            return (time, CIImage(cvPixelBuffer: pixels).oriented(orientation))
        }

        /// The frame on screen at a source time; past the end the last frame stays.
        func frame(at source: Double) throws -> CIImage? {
            let shown = current?.time ?? position
            if reader == nil || source < shown - 0.0001 || source > shown + 3 { try restart(at: source) }
            while true {
                if upcoming == nil, !ended {
                    upcoming = read()
                    if upcoming == nil { ended = true }
                }
                guard let next = upcoming, next.time <= source + 0.0005 else { break }
                current = next; upcoming = nil
            }
            return current?.image ?? upcoming?.image
        }

        deinit { reader?.cancelReading() }
    }

    /// Renders the region frame by frame to an H.264 movie without audio.
    static func renderVideo(_ segments: [Segment], range: Range<Double>, directory: URL, size: CGSize, output: URL,
                            cancellation: AudioExportCancellation, progress: (Double) -> Void) throws {
        let duration = range.upperBound - range.lowerBound
        let width = max(2, Int(size.width) / 2 * 2), height = max(2, Int(size.height) / 2 * 2)
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        var readers: [String: FrameReader] = [:]
        func reader(_ path: String) throws -> FrameReader {
            if let existing = readers[path] { return existing }
            let created = try FrameReader(url: directory.projectMedia(path))
            readers[path] = created
            return created
        }
        // The fastest video on screen sets the frame rate (24 to 60 fps, 30 without video).
        var rate = 0.0
        for segment in segments {
            guard let clip = segment.clip, !clip.isImage, let path = clip.audioFile?.path else { continue }
            rate = max(rate, Double(try reader(path).track.nominalFrameRate))
        }
        let fps = rate > 0 ? min(60, max(24, rate.rounded())) : 30
        let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: Int(Double(width * height) * fps * 0.15),
                AVVideoExpectedSourceFrameRateKey: Int(fps),
                AVVideoMaxKeyFrameIntervalKey: Int(fps * 2),
            ] as [String: Any],
        ])
        input.expectsMediaDataInRealTime = false
        let adapter = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ])
        guard writer.canAdd(input) else { throw failure("Cannot encode the video at this size.") }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? failure("Video export failed.") }
        defer { if writer.status == .writing { writer.cancelWriting() } }
        writer.startSession(atSourceTime: .zero)

        let context = CIContext(options: [.cacheIntermediates: false])
        let black = CIImage(color: .black).cropped(to: bounds)
        var stills: [String: CIImage] = [:]
        func fitted(_ image: CIImage) -> CIImage {
            let extent = image.extent
            guard extent.width > 0, extent.height > 0 else { return black }
            let scale = min(bounds.width / extent.width, bounds.height / extent.height)
            let placed = image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
                .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            return placed.transformed(by: CGAffineTransform(translationX: (bounds.width - placed.extent.width) / 2,
                                                            y: (bounds.height - placed.extent.height) / 2))
        }
        func still(_ path: String) throws -> CIImage {
            if let cached = stills[path] { return cached }
            guard let image = CIImage(contentsOf: directory.projectMedia(path), options: [.applyOrientationProperty: true]) else {
                throw failure("An image could not be read.")
            }
            // Scale a large photo once instead of on every frame.
            let placed = fitted(image).cropped(to: bounds)
            let rendered = context.createCGImage(placed, from: bounds).map { CIImage(cgImage: $0) } ?? placed
            stills[path] = rendered
            return rendered
        }

        let frames = max(1, Int((duration * fps - 0.000001).rounded(.up)))
        var index = 0
        for frame in 0..<frames {
            try check(cancellation)
            let position = range.lowerBound + Double(frame) / fps
            while index + 1 < segments.count, position >= segments[index].end { index += 1 }
            var picture = black
            if let clip = segments.indices.contains(index) ? segments[index].clip : nil, let path = clip.audioFile?.path {
                let image: CIImage?
                if clip.isImage { image = try still(path) }
                else { image = try reader(path).frame(at: sourceTime(clip, at: position)).map(fitted) }
                if var image {
                    let fade = clip.fadeGain(at: position)
                    if fade < 0.999 {
                        let level = CGFloat(max(0, fade))
                        image = image.applyingFilter("CIColorMatrix", parameters: [
                            "inputRVector": CIVector(x: level, y: 0, z: 0, w: 0),
                            "inputGVector": CIVector(x: 0, y: level, z: 0, w: 0),
                            "inputBVector": CIVector(x: 0, y: 0, z: level, w: 0),
                        ])
                    }
                    picture = image.composited(over: black).cropped(to: bounds)
                }
            }
            while !input.isReadyForMoreMediaData {
                try check(cancellation)
                guard writer.status == .writing else { throw writer.error ?? failure("Video export failed.") }
                Thread.sleep(forTimeInterval: 0.002)
            }
            var buffer: CVPixelBuffer?
            guard let pool = adapter.pixelBufferPool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess,
                  let buffer else { throw failure("Could not allocate a video frame.") }
            context.render(picture, to: buffer, bounds: bounds, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            guard adapter.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(fps))) else {
                throw writer.error ?? failure("Video export failed.")
            }
            if frame % 15 == 0 { progress(Double(frame) / Double(frames)) }
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: time(duration))
        let finished = DispatchSemaphore(value: 0)
        writer.finishWriting { finished.signal() }
        finished.wait()
        try check(cancellation)
        guard writer.status == .completed else { throw writer.error ?? failure("Video export failed.") }
        progress(1)
    }

    /// The sound of whichever video is on screen, cut and timed like the picture.
    /// Images and gaps are silent. Returns nil when no visible video has sound.
    static func originalAudio(_ segments: [Segment], range: Range<Double>, directory: URL) throws -> AVMutableComposition? {
        let mix = AVMutableComposition()
        var destination: AVMutableCompositionTrack?
        var assets: [String: AVURLAsset] = [:]
        for segment in segments {
            guard let clip = segment.clip, !clip.isImage, let path = clip.audioFile?.path else { continue }
            let asset = assets[path] ?? AVURLAsset(url: directory.projectMedia(path), options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            assets[path] = asset
            guard let source = asset.tracks(withMediaType: .audio).first else { continue }
            let rate = clip.audioRate
            guard rate.isFinite, rate > 0 else { continue }
            let sourceStart = source.timeRange.start.seconds, sourceEnd = CMTimeRangeGetEnd(source.timeRange).seconds
            var cursor = segment.start
            while cursor < segment.end - 0.000001 {
                let from = sourceTime(clip, at: cursor)
                var finish = segment.end
                if let loop = clip.loopLength, loop > 0 {
                    let origin = clip.loopStart ?? clip.sourceOffset
                    finish = min(finish, cursor + max(0.000001, origin + loop - from) / rate)
                }
                if from < sourceStart - 0.000001 { cursor = min(finish, cursor + (sourceStart - from) / rate); continue }
                if from >= sourceEnd - 0.000001 { cursor = finish; continue }
                let to = min(sourceEnd, from + (finish - cursor) * rate)
                let end = cursor + (to - from) / rate
                let track: AVMutableCompositionTrack
                if let destination { track = destination } else {
                    guard let created = mix.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                        throw failure("The rendered audio stream could not be read.")
                    }
                    destination = created; track = created
                }
                let at = time(cursor - range.lowerBound)
                let filled = CMTimeRangeGetEnd(track.timeRange)
                if filled < at { track.insertEmptyTimeRange(CMTimeRange(start: filled, end: at)) }
                let slice = CMTimeRange(start: time(from), end: time(to))
                try track.insertTimeRange(slice, of: source, at: at)
                if abs(rate - 1) > 0.000001 {
                    track.scaleTimeRange(CMTimeRange(start: at, duration: slice.duration), toDuration: time(end - cursor))
                }
                // Past the end of the sound the rest of this piece stays silent.
                cursor = finish
            }
        }
        return destination == nil ? nil : mix
    }

    private static func waitFor(_ session: AVAssetExportSession, cancellation: AudioExportCancellation, progress: (Double) -> Void) throws {
        let finished = DispatchSemaphore(value: 0)
        session.exportAsynchronously { finished.signal() }
        while finished.wait(timeout: .now() + 0.1) == .timedOut {
            if cancellation.cancelled { session.cancelExport() }
            progress(Double(session.progress))
        }
        try check(cancellation)
        guard session.status == .completed else { throw session.error ?? failure("Video export failed.") }
    }

    /// Encodes any audio asset to AAC, cut to the region length.
    static func encodeAudio(_ asset: AVAsset, duration: Double, output: URL, cancellation: AudioExportCancellation,
                            progress: (Double) -> Void) throws {
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw failure("Video export failed.")
        }
        session.outputURL = output
        session.outputFileType = .m4a
        session.timeRange = CMTimeRange(start: .zero, duration: CMTimeMinimum(time(duration), asset.duration))
        try waitFor(session, cancellation: cancellation, progress: progress)
    }

    /// Joins the rendered picture and the encoded sound without encoding again.
    static func mux(video: URL, audio: URL, duration: Double, output: URL, cancellation: AudioExportCancellation) throws {
        let movie = AVMutableComposition()
        let picture = AVURLAsset(url: video), sound = AVURLAsset(url: audio)
        guard let source = picture.tracks(withMediaType: .video).first,
              let track = movie.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw failure("Video export failed.")
        }
        try track.insertTimeRange(source.timeRange, of: source, at: .zero)
        if let audioSource = sound.tracks(withMediaType: .audio).first,
           let audioTrack = movie.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            let length = CMTimeMinimum(audioSource.timeRange.duration, time(duration))
            try audioTrack.insertTimeRange(CMTimeRange(start: audioSource.timeRange.start, duration: length), of: audioSource, at: .zero)
        }
        guard let session = AVAssetExportSession(asset: movie, presetName: AVAssetExportPresetPassthrough),
              session.supportedFileTypes.contains(.mp4) else { throw failure("Video export failed.") }
        session.outputURL = output
        session.outputFileType = .mp4
        try waitFor(session, cancellation: cancellation) { _ in }
    }
}

struct RegionVideoExportRequest: Identifiable, Sendable {
    let id = UUID()
    let project: Project
    let song: Song
    let region: Part
    let mediaDirectory: URL
    let hasImages: Bool

    init(project: Project, song: Song, region: Part, mediaDirectory: URL) {
        self.project = project; self.song = song; self.region = region; self.mediaDirectory = mediaDirectory
        hasImages = RegionVideoExport.hasImages(song, region: region)
    }

    func run(to destination: URL, audio: RegionVideoAudio, includeImages: Bool, size: CGSize,
             cancellation: AudioExportCancellation, progress: @escaping (Double) -> Void) throws -> URL {
        let grants = Set([mediaDirectory, destination]).filter { $0.startAccessingSecurityScopedResource() }
        defer { grants.forEach { $0.stopAccessingSecurityScopedResource() } }
        let range = region.startTime..<region.endTime
        let duration = range.upperBound - range.lowerBound
        try ItemVideoExport.checkDuration(duration)
        let visual = RegionVideoExport.visualSong(song, region: region, includeImages: includeImages)
        let segments = RegionVideoExport.segments(visual, range: range)
        guard segments.contains(where: { $0.clip != nil }) else {
            throw ProjectError.invalid(JarasLocalization.string(includeImages ? "This region has no videos or images." : "This region has no videos."))
        }
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("catlive-region-video-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)

        // Sound first (up to 25%), then the picture, then the join.
        var sound: URL?
        let soundShare = audio == .none ? 0.0 : 0.25
        switch audio {
        case .none: break
        case .region:
            let job = AudioExportPlan(project: project, song: song, source: .master, bounds: .regions, template: "%region",
                                      tracks: [], clips: [], regions: [region.id]).jobs.first
            if var job {
                job.fileName = "mix.wav"
                try OfflineAudioExport.run(project: project, song: song, plan: AudioExportPlan(jobs: [job]), mediaDirectory: mediaDirectory,
                                           outputDirectory: scratch, sampleRate: 48000, cancellation: cancellation) {
                    progress($0.fraction * soundShare * 0.8)
                }
                let encoded = scratch.appendingPathComponent("sound.m4a")
                try RegionVideoExport.encodeAudio(AVURLAsset(url: scratch.appendingPathComponent(job.fileName)), duration: duration,
                                                  output: encoded, cancellation: cancellation) { progress(soundShare * (0.8 + $0 * 0.2)) }
                sound = encoded
            }
        case .original:
            if let mix = try RegionVideoExport.originalAudio(segments, range: range, directory: mediaDirectory) {
                let encoded = scratch.appendingPathComponent("sound.m4a")
                try RegionVideoExport.encodeAudio(mix, duration: duration, output: encoded, cancellation: cancellation) { progress(soundShare * $0) }
                sound = encoded
            }
        }
        let picture = scratch.appendingPathComponent("picture.mp4")
        try RegionVideoExport.renderVideo(segments, range: range, directory: mediaDirectory, size: size, output: picture,
                                          cancellation: cancellation) { progress(soundShare + $0 * (0.97 - soundShare)) }
        let output = RegionVideoExport.uniqueURL(region.displayName, in: destination)
        if let sound {
            try RegionVideoExport.mux(video: picture, audio: sound, duration: duration, output: output, cancellation: cancellation)
        } else {
            try fm.moveItem(at: picture, to: output)
        }
        progress(1)
        return output
    }
}

@MainActor struct RegionVideoExportView: View {
    let request: RegionVideoExportRequest
    let close: () -> Void
    @AppStorage("jaras.regionVideo.audio") private var audio = RegionVideoAudio.region.rawValue
    @AppStorage("jaras.regionVideo.images") private var includeImages = true
    @State private var choosing = false
    @State private var cancellation: AudioExportCancellation?
    @State private var progress = 0.0
    @State private var error = ""
    @State private var finished: URL?

    private var audioMode: RegionVideoAudio { RegionVideoAudio(rawValue: audio) ?? .region }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Export Videos").font(.jarasHeadline)
            Text(verbatim: request.region.displayName).font(.jarasCaption).foregroundStyle(JarasTheme.secondary)
            Text("The video keeps the region length. The first track has priority and empty spaces stay black.")
                .font(.jarasCaption).fixedSize(horizontal: false, vertical: true)
            Picker("Audio", selection: $audio) {
                ForEach(RegionVideoAudio.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0.rawValue) }
            }
            #if os(macOS)
            .pickerStyle(.radioGroup)
            #endif
            .disabled(cancellation != nil)
            if request.hasImages {
                Toggle("Include images", isOn: $includeImages).disabled(cancellation != nil)
            }
            if cancellation != nil {
                ProgressView(value: progress).progressViewStyle(JarasProgressBarStyle())
            }
            if let finished {
                Text("Export complete.").foregroundStyle(JarasTheme.green)
                Text(verbatim: finished.lastPathComponent).font(.jarasCaption)
            }
            if !error.isEmpty { Text(verbatim: error).foregroundStyle(.red) }
            HStack {
                Button(LocalizedStringKey(cancellation == nil ? "Close" : "Cancel")) {
                    if let cancellation { cancellation.cancel() } else { close() }
                }
                Spacer()
                if finished == nil {
                    Button("Choose folder…") { choosing = true }
                        .buttonStyle(.borderedProminent).tint(JarasTheme.green)
                        .disabled(cancellation != nil)
                }
            }
        }
        .padding(20).frame(idealWidth: 440)
        .background(JarasTheme.panel).foregroundStyle(JarasTheme.text)
        .interactiveDismissDisabled(cancellation != nil)
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let folder): start(folder)
            case .failure(let failure): error = failure.localizedDescription
            }
        }
        .onDisappear { cancellation?.cancel() }
    }

    private func start(_ folder: URL) {
        guard cancellation == nil else { return }
        let token = AudioExportCancellation()
        cancellation = token
        progress = 0
        error = ""
        let request = request, mode = audioMode, images = includeImages || !request.hasImages
        let size = VideoMediaSettings.shared.size
        Task {
            defer { cancellation = nil }
            do {
                let file = try await Task.detached(priority: .utility) {
                    try request.run(to: folder, audio: mode, includeImages: images, size: size, cancellation: token) { fraction in
                        Task { @MainActor in if cancellation === token { progress = max(progress, fraction) } }
                    }
                }.value
                finished = file
            } catch is CancellationError { error = JarasLocalization.string("Export canceled.") }
            catch let failure { error = JarasLocalization.string(failure.localizedDescription) }
        }
    }
}

private struct ExportRegionVideosKey: EnvironmentKey {
    static let defaultValue: ((UUID) -> Void)? = nil
}

extension EnvironmentValues {
    /// Opens "Export Videos" for a region (setlist menus on Mac and iPad).
    var exportRegionVideos: ((UUID) -> Void)? {
        get { self[ExportRegionVideosKey.self] }
        set { self[ExportRegionVideosKey.self] = newValue }
    }
}

@MainActor struct RegionVideoExportHost: ViewModifier {
    let show: ShowController
    let documents: ProjectDocuments
    @State private var request: RegionVideoExportRequest?
    @State private var error: String?

    func body(content: Content) -> some View {
        content.environment(\.exportRegionVideos, { regionID in
            guard let song = show.current, let region = song.parts.first(where: { $0.id == regionID }) else {
                error = JarasLocalization.string("The destination project is no longer active."); return
            }
            guard let directory = documents.currentURL?.deletingLastPathComponent() ?? documents.projectAudio.mediaDirectory else {
                error = JarasLocalization.string("Save the project before exporting videos."); return
            }
            request = RegionVideoExportRequest(project: show.snapshot.project, song: song, region: region, mediaDirectory: directory)
        })
        .sheet(item: $request) { request in
            RegionVideoExportView(request: request, close: { self.request = nil })
        }
        .alert("Export Videos", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: { Text(verbatim: error ?? "") }
    }
}
