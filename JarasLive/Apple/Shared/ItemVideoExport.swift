import AVFoundation
import CoreImage
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

enum VideoExportMode: String, CaseIterable, Sendable {
    case copy = "Only copy", render = "Render videos", ignore = "Ignore videos"
}

enum ItemVideoExport {
    static let maximumDuration = 20.0 * 60
    enum Action: Sendable {
        case export, convert
        var title: String { self == .export ? "Export Video" : "Convert Images to Video" }
    }

    static func selection(_ ids: Set<UUID>, song: Song) -> [VideoItemSelection] {
        song.tracks.flatMap { track in track.clips.compactMap { ids.contains($0.id) ? VideoItemSelection(track: track, clip: $0) : nil } }
    }
    static func action(for items: [VideoItemSelection]) -> Action? {
        guard let first = items.first else { return nil }
        if items.allSatisfy({ $0.clip.isProjectionMedia && !$0.clip.isImage }) { return .export }
        if items.count >= 2, items.allSatisfy({ $0.track.id == first.track.id && $0.clip.isImage }) { return .convert }
        return nil
    }
    static func checkDuration(_ duration: Double) throws {
        guard duration.isFinite, duration > 0 else { throw ProjectError.invalid(JarasLocalization.string("Invalid video duration.")) }
        guard duration <= maximumDuration else { throw ProjectError.invalid(JarasLocalization.string("The maximum video duration is 20 minutes, including gaps.")) }
    }
    static func span(_ items: [AudioClip]) -> Range<Double>? {
        guard let start = items.map(\.startTime).min(), let end = items.map({ $0.startTime + $0.duration }).max(), end > start else { return nil }
        return start..<end
    }
    static func uniqueURL(_ name: String, in directory: URL) -> URL {
        var names = MediaFileNames(directory: directory)
        return directory.appendingPathComponent(names.allocate(MultitrackRenderer.safeName(name) + ".mov"))
    }
    private static func time(_ value: Double) -> CMTime { CMTime(seconds: value, preferredTimescale: 600000) }
    private static func check(_ cancellation: AudioExportCancellation) throws {
        if cancellation.cancelled { throw CancellationError() }
    }
    private static func failure(_ key: String) -> Error { ProjectError.invalid(JarasLocalization.string(key)) }

    // Called on the export worker. Keep video samples in the source codec and mix the item's audio
    // through the offline track graph, including the item's processing and the track's inserts.
    static func movie(_ clip: AudioClip, track: Track, project: Project, song: Song, directory: URL,
                      output: URL, cancellation: AudioExportCancellation, applyTrackMix: Bool = true,
                      progress: (Double) -> Void = { _ in }) throws {
        try checkDuration(clip.duration)
        try check(cancellation)
        guard let path = clip.adjustedVideo?.path ?? clip.audioFile?.path else { throw failure("Missing video file.") }
        let asset = AVURLAsset(url: directory.projectMedia(path), options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let mix = AVMutableComposition()
        guard let source = asset.tracks(withMediaType: .video).first,
              let video = mix.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw failure("The video stream could not be read.")
        }
        video.preferredTransform = source.preferredTransform
        let sourceStart = source.timeRange.start.seconds, sourceEnd = CMTimeRangeGetEnd(source.timeRange).seconds
        guard sourceEnd.isFinite, sourceEnd > sourceStart else { throw failure("Invalid video duration.") }
        let cuts = Set([0, clip.duration] + (clip.adjustedVideo?.points.map(\.time) ?? []).filter { $0 > 0 && $0 < clip.duration }).sorted()
        for (start, end) in zip(cuts, cuts.dropFirst()) {
            var cursor = start
            let visual = clip.visualClip(at: clip.startTime + start)
            let rate = visual.audioRate
            guard rate.isFinite, rate > 0 else { throw failure("Invalid video playback rate.") }
            while cursor < end - 0.000001 {
                try check(cancellation)
                var sourceTime = visual.sourceOffset + cursor * rate
                var finish = end
                if let loop = visual.loopLength, loop > 0.000001 {
                    let origin = visual.loopStart ?? visual.sourceOffset
                    var phase = (sourceTime - origin).truncatingRemainder(dividingBy: loop)
                    if phase < 0 { phase += loop }
                    if loop - phase < 0.000001 { phase = 0 }
                    sourceTime = origin + phase
                    finish = min(finish, cursor + (loop - phase) / rate)
                }
                let destination = time(cursor)
                if sourceTime < sourceStart - 0.000001 {
                    finish = min(finish, cursor + (sourceStart - sourceTime) / rate)
                    video.insertEmptyTimeRange(CMTimeRange(start: destination, end: time(finish)))
                } else {
                    let frozen = sourceTime >= sourceEnd - 0.000001
                    let from = frozen ? max(sourceStart, sourceEnd - max(0.001, source.minFrameDuration.seconds.isFinite ? source.minFrameDuration.seconds : 1/30.0)) : max(sourceStart, sourceTime)
                    if !frozen { finish = min(finish, cursor + (sourceEnd - from) / rate) }
                    let to = frozen ? sourceEnd : min(sourceEnd, from + (finish - cursor) * rate)
                    let slice = CMTimeRange(start: time(from), end: time(to))
                    guard slice.duration > .zero, time(finish) > destination else { throw failure("Invalid video duration.") }
                    try video.insertTimeRange(slice, of: source, at: destination)
                    video.scaleTimeRange(CMTimeRange(start: destination, duration: slice.duration), toDuration: time(finish) - destination)
                }
                guard finish > cursor else { throw failure("Invalid video duration.") }
                cursor = finish
            }
        }
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: scratch) }
        if let audioPath = clip.audioFile?.path,
           (audioPath != path || !asset.tracks(withMediaType: .audio).isEmpty) {
            let job = AudioExportJob(id: clip.id.uuidString, fileName: "track.wav", start: clip.startTime,
                                     end: clip.startTime + clip.duration, track: track.id, clip: clip.id)
            var mixSong = song
            if !applyTrackMix, let index = mixSong.tracks.firstIndex(where: { $0.id == track.id }) {
                mixSong.tracks[index].volume = 1
                mixSong.tracks[index].pan = 0
                mixSong.tracks[index].fx = nil
                mixSong.tracks[index].automation = nil
                mixSong.tracks[index].phaseInverted = nil
            }
            try OfflineAudioExport.run(project: project, song: mixSong, plan: AudioExportPlan(jobs: [job]), mediaDirectory: directory,
                                       outputDirectory: scratch, sampleRate: 48000, cancellation: cancellation, printTrackPolarity: applyTrackMix) {
                progress($0.fraction * 0.75)
            }
            let audio = AVURLAsset(url: scratch.appendingPathComponent(job.fileName))
            guard let pcm = audio.tracks(withMediaType: .audio).first,
                  let destination = mix.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw failure("The rendered audio stream could not be read.")
            }
            try destination.insertTimeRange(CMTimeRange(start: .zero, duration: CMTimeMinimum(time(clip.duration), pcm.timeRange.duration)), of: pcm, at: .zero)
        }
        guard let session = AVAssetExportSession(asset: mix, presetName: AVAssetExportPresetPassthrough),
              session.supportedFileTypes.contains(.mov) else { throw failure("Could not export the original video format.") }
        let staging = output.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).mov")
        defer { try? fm.removeItem(at: staging) }
        session.outputURL = staging; session.outputFileType = .mov
        session.timeRange = CMTimeRange(start: .zero, duration: time(clip.duration))
        let finished = DispatchSemaphore(value: 0)
        session.exportAsynchronously { finished.signal() }
        while finished.wait(timeout: .now() + 0.1) == .timedOut {
            if cancellation.cancelled { session.cancelExport() }
            progress(0.75 + Double(session.progress) * 0.25)
        }
        try check(cancellation)
        guard session.status == .completed else { throw session.error ?? failure("Video export failed.") }
        try fm.moveItem(at: staging, to: output)
        progress(1)
    }

    // Each change in the displayed still becomes a timestamped frame. Black fills timeline gaps.
    static func images(_ items: [VideoItemSelection], song: Song, range: Range<Double>, directory: URL, output: URL,
                       cancellation: AudioExportCancellation, progress: (Double) -> Void = { _ in }) throws {
        let duration = range.upperBound - range.lowerBound
        try checkDuration(duration)
        let trackOrder = Dictionary(uniqueKeysWithValues: song.tracks.enumerated().map { ($0.element.id, $0.offset) })
        let sorted = items.enumerated().sorted { lhs, rhs in
            let a = lhs.element, b = rhs.element
            if a.track.id != b.track.id { return trackOrder[a.track.id, default: Int.max] < trackOrder[b.track.id, default: Int.max] }
            return a.clip.startTime == b.clip.startTime ? lhs.offset < rhs.offset : a.clip.startTime < b.clip.startTime
        }.map(\.element.clip)
        guard let firstClip = sorted.first else { throw failure("This region has no images.") }
        func image(_ clip: AudioClip) throws -> CIImage {
            guard let path = clip.adjustedVideo?.path ?? clip.audioFile?.path,
                  let image = CIImage(contentsOf: directory.projectMedia(path), options: [.applyOrientationProperty: true]) else {
                throw failure("An image could not be read.")
            }
            return image.transformed(by: .init(translationX: -image.extent.minX, y: -image.extent.minY))
        }
        let first = try image(firstClip)
        let width = max(2, Int(ceil(first.extent.width / 2)) * 2), height = max(2, Int(ceil(first.extent.height / 2)) * 2)
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let staging = output.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: staging) }
        let writer = try AVAssetWriter(outputURL: staging, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height
        ])
        let adapter = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ])
        guard writer.canAdd(input) else { throw failure("Cannot encode the selected images at this size.") }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? failure("Video export failed.") }
        defer { if writer.status == .writing { writer.cancelWriting() } }
        writer.startSession(atSourceTime: .zero)
        let context = CIContext(), black = CIImage(color: .black).cropped(to: bounds)
        let cuts = Set([range.lowerBound] + sorted.flatMap { [$0.startTime, $0.startTime + $0.duration] }.filter(range.contains)).sorted()
        var shown: UUID?, hasFrame = false
        for position in cuts where position < range.upperBound {
            try check(cancellation)
            let clip = sorted.first { $0.muted != true && position >= $0.startTime && position < $0.startTime + $0.duration }
            if hasFrame, shown == clip?.id { continue }
            var frame = black
            if let clip {
                let still = clip.id == firstClip.id ? first : try image(clip)
                let scale = min(bounds.width / still.extent.width, bounds.height / still.extent.height)
                let fitted = still.transformed(by: .init(scaleX: scale, y: scale))
                frame = fitted.transformed(by: .init(translationX: (bounds.width-fitted.extent.width)/2,
                                                      y: (bounds.height-fitted.extent.height)/2)).composited(over: black)
            }
            while !input.isReadyForMoreMediaData {
                try check(cancellation)
                guard writer.status == .writing else { throw writer.error ?? failure("Video export failed.") }
                Thread.sleep(forTimeInterval: 0.005)
            }
            var buffer: CVPixelBuffer?
            guard let pool = adapter.pixelBufferPool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess,
                  let buffer else { throw failure("Could not allocate a video frame.") }
            context.render(frame, to: buffer, bounds: bounds, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            guard adapter.append(buffer, withPresentationTime: time(position-range.lowerBound)) else {
                throw writer.error ?? failure("Video export failed.")
            }
            hasFrame = true; shown = clip?.id
            progress((position - range.lowerBound) / duration)
        }
        writer.endSession(atSourceTime: time(duration))
        input.markAsFinished()
        let finished = DispatchSemaphore(value: 0)
        writer.finishWriting { finished.signal() }
        finished.wait()
        try check(cancellation)
        guard writer.status == .completed else { throw writer.error ?? failure("Video export failed.") }
        try FileManager.default.moveItem(at: staging, to: output)
        progress(1)
    }
}

struct ItemVideoExportRequest: Identifiable, Sendable {
    let id = UUID()
    let action: ItemVideoExport.Action
    let sessionID: UUID
    let project: Project
    let song: Song
    let mediaDirectory: URL
    let items: [VideoItemSelection]
    let region: Part?
    var conversionRange: Range<Double>? {
        guard let span = ItemVideoExport.span(items.map(\.clip)) else { return nil }
        guard let region else { return span }
        let start = max(span.lowerBound, region.startTime), end = min(span.upperBound, region.endTime)
        return start < end ? start..<end : nil
    }

    @MainActor init?(show: ShowController, documents: ProjectDocuments, ids: Set<UUID>) {
        guard let song = show.current, let directory = documents.currentURL?.deletingLastPathComponent() else { return nil }
        let items = ItemVideoExport.selection(ids, song: song)
        guard let action = ItemVideoExport.action(for: items), items.count == ids.count else { return nil }
        region = nil
        self.action = action
        sessionID = show.projectSessionID
        self.song = song
        self.items = items
        mediaDirectory = directory
        project = show.snapshot.project
    }

    @MainActor init(show: ShowController, documents: ProjectDocuments, regionID: UUID) throws {
        guard let song = show.current, let region = song.parts.first(where: { $0.id == regionID }) else {
            throw ProjectError.invalid("The destination project is no longer active.")
        }
        let items = song.regionImageItems(region)
        guard !items.isEmpty else { throw ProjectError.invalid("This region has no images.") }
        guard let directory = documents.currentURL?.deletingLastPathComponent() else {
            throw ProjectError.invalid("Save the project before converting images.")
        }
        action = .convert
        sessionID = show.projectSessionID
        project = show.snapshot.project
        self.song = song
        self.region = region
        self.items = items
        mediaDirectory = directory
    }

    func run(to destination: URL, cancellation: AudioExportCancellation, progress: (Double) -> Void) throws -> [URL] {
        let grants = Set([mediaDirectory, destination]).filter { $0.startAccessingSecurityScopedResource() }
        defer { grants.forEach { $0.stopAccessingSecurityScopedResource() } }
        var outputs: [URL] = []
        var complete = false
        defer {
            if !complete { for url in outputs { try? FileManager.default.removeItem(at: url) } }
        }
        if action == .convert {
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            guard let range = conversionRange else { throw ProjectError.invalid("Invalid video duration.") }
            let output = ItemVideoExport.uniqueURL(region?.name ?? items[0].clip.name, in: destination)
            try ItemVideoExport.images(items, song: song, range: range, directory: mediaDirectory, output: output, cancellation: cancellation, progress: progress)
            outputs.append(output)
        } else {
            for (index, item) in items.enumerated() {
                let output = ItemVideoExport.uniqueURL(item.clip.name, in: destination)
                try ItemVideoExport.movie(item.clip, track: item.track, project: project, song: song, directory: mediaDirectory,
                                         output: output, cancellation: cancellation) {
                    progress((Double(index) + $0) / Double(items.count))
                }
                outputs.append(output)
            }
        }
        if cancellation.cancelled { throw CancellationError() }
        complete = true
        return outputs
    }
}

@MainActor struct ItemVideoExportView: View {
    let request: ItemVideoExportRequest
    let show: ShowController
    let close: () -> Void
    @State private var choosing = false
    @State private var cancellation: AudioExportCancellation?
    @State private var progress = 0.0
    @State private var error = ""
    @State private var finished = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(LocalizedStringKey(request.action.title)).font(.jarasHeadline)
            if request.action == .convert {
                Text("The video will be placed on a new track named “imagens to video” below the original images.")
                    .font(.jarasCaption)
            }
            if cancellation != nil {
                ProgressView(value: progress).progressViewStyle(JarasProgressBarStyle())
            }
            if finished { Text("Export complete.").foregroundStyle(JarasTheme.green) }
            if !error.isEmpty { Text(verbatim: error).foregroundStyle(.red) }
            HStack {
                Button(LocalizedStringKey(cancellation == nil ? "Close" : "Cancel")) {
                    if let cancellation { cancellation.cancel() } else { close() }
                }
                Spacer()
                if !finished {
                    Button(LocalizedStringKey(request.action == .convert ? "Convert" : "Choose folder…")) {
                        if request.action == .convert {
                            start(request.mediaDirectory.appendingPathComponent("Videos", isDirectory: true))
                        } else { choosing = true }
                    }.buttonStyle(.borderedProminent).tint(JarasTheme.green)
                        .disabled(cancellation != nil)
                }
            }
        }
        .padding(20).frame(idealWidth: 430)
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
        Task {
            defer { cancellation = nil }
            do {
                let files = try await Task.detached(priority: .utility) {
                    try request.run(to: folder, cancellation: token) { fraction in
                        Task { @MainActor in if cancellation === token { progress = max(progress, fraction) } }
                    }
                }.value
                if request.action == .convert, let file = files.first {
                    let originals = request.items.map(\.clip)
                    var inserted = false
                    defer { if !inserted { try? FileManager.default.removeItem(at: file) } }
                    guard !token.cancelled else { throw CancellationError() }
                    guard request.sessionID == show.projectSessionID else {
                        throw ProjectError.invalid("The destination project is no longer active.")
                    }
                    guard let span = request.conversionRange else {
                        throw ProjectError.invalid("Select images on the same track.")
                    }
                    var video = AudioClip(id: UUID(), name: file.deletingPathExtension().lastPathComponent,
                        startTime: span.lowerBound, duration: span.upperBound - span.lowerBound,
                        audioFile: AudioFile(path: "Videos/" + file.lastPathComponent))
                    video.regionOwnerID = request.region?.id ?? originals.first(where: { $0.startTime == span.lowerBound })?.regionOwnerID
                    try show.insertConvertedImageVideo(video, from: request.items, region: request.region,
                                                       project: request.project.id, song: request.song.id)
                    inserted = true
                    close()
                } else { finished = true }
            } catch is CancellationError { error = JarasLocalization.string("Export canceled.") }
            catch let failure { error = JarasLocalization.string(failure.localizedDescription) }
        }
    }
}

private struct ConvertRegionImagesKey: EnvironmentKey {
    static let defaultValue: ((UUID) -> Void)? = nil
}

extension EnvironmentValues {
    var convertRegionImages: ((UUID) -> Void)? {
        get { self[ConvertRegionImagesKey.self] }
        set { self[ConvertRegionImagesKey.self] = newValue }
    }
}

@MainActor struct RegionImageConversionHost: ViewModifier {
    let show: ShowController
    let documents: ProjectDocuments
    @State private var request: ItemVideoExportRequest?
    @State private var error: String?

    func body(content: Content) -> some View {
        content.environment(\.convertRegionImages, { regionID in
            do { request = try ItemVideoExportRequest(show: show, documents: documents, regionID: regionID) }
            catch { self.error = JarasLocalization.string(error.localizedDescription) }
        })
        .sheet(item: $request) { request in
            ItemVideoExportView(request: request, show: show, close: { self.request = nil })
        }
        .alert("Convert Images to Video", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: { Text(verbatim: error ?? "") }
    }
}
