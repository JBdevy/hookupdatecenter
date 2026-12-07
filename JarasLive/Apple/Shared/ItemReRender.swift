import Foundation
import AVFoundation
import SwiftUI

/// Freeze only item processing. Track/folder/Master gain, FX and song tuning
/// remain live, so the newly rendered file cannot receive them twice.
enum ItemReRender {
    static func render(project: Project, song: Song, track: Track, clip: AudioClip, directory: URL,
                       settings: MediaProcessingFormat, cancellation: AudioExportCancellation,
                       progress: (AudioExportProgress) -> Void = { _ in }) throws -> AudioClip {
        var source = song
        if let index = source.tracks.firstIndex(where: { $0.id == track.id }), clip.isProjectionMedia {
            source.tracks[index].role = .other
            source.tracks[index].clips = [clip]
        }
        // Print the same owned tempo sections heard in playback. The result
        // below records that timing is baked, so these markers cannot stretch
        // the newly written source a second time.
        for index in source.parts.indices { source.parts[index].pitchSemitones = 0 }
        for index in source.tracks.indices {
            source.tracks[index].fx = nil; source.tracks[index].volume = 1; source.tracks[index].pan = 0
            source.tracks[index].automation = nil
            source.tracks[index].mute = false; source.tracks[index].solo = false
            for item in source.tracks[index].clips.indices { source.tracks[index].clips[item].muted = false }
        }
        let folder = directory.appendingPathComponent("Stems")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var names = MediaFileNames(directory: folder)
        var stem = (clip.name as NSString).deletingPathExtension
        if let expression = try? NSRegularExpression(pattern: "-[0-9]{2,}$") {
            stem = expression.stringByReplacingMatches(in: stem, range: NSRange(stem.startIndex..., in: stem), withTemplate: "")
        }
        let name = names.allocate(stem + "." + settings.format.fileExtension, forceSuffix: true)
        let job = AudioExportJob(id: clip.id.uuidString, fileName: name, start: clip.startTime, end: clip.startTime + clip.duration, track: track.id, clip: clip.id)
        let url = folder.appendingPathComponent(name)
        do {
            try OfflineAudioExport.run(project: project, song: source, plan: AudioExportPlan(jobs: [job]), mediaDirectory: directory,
                                       outputDirectory: folder, sampleRate: 48000, encoding: settings.encoding, cancellation: cancellation, progress: progress)
            let file = try AVAudioFile(forReading: url)
            let overview = try StemProjectImporter.audioOverview(url, duration: Double(file.length) / file.processingFormat.sampleRate)
            var result = clip
            result.name = url.deletingPathExtension().lastPathComponent
            result.audioFile = AudioFile(path: "Stems/" + name)
            result.fadeInCurve = nil; result.fadeInSCurve = nil; result.fadeOutCurve = nil; result.fadeOutSCurve = nil
            result.fadeIn = nil; result.fadeOut = nil; result.fadeTimelineStart = nil; result.fadeTimelineDuration = nil
            result.pitchSemitones = nil
            result.fx = nil; result.fxBypassed = nil
            result.automation = nil; result.automationSourceOffset = nil
            result.fadeIn = nil; result.fadeOut = nil
            result.sourceOffset = 0; result.playbackRate = 1; result.gain = 1; result.normalizationGain = nil; result.channelMode = nil; result.phaseInverted = nil; result.pan = nil
            result.tempoBasePlaybackRate = nil
            result.renderedTempo = true
            result.elasticPoints = nil
            result.elasticSourceScale = nil
            result.loopStart = nil; result.loopLength = nil; result.fx = nil; result.fxBypassed = nil
            result.automation = nil; result.automationSourceOffset = nil
            result.waveform = overview.waveform; result.waveformChannels = overview.channels
            return result
        } catch { try? FileManager.default.removeItem(at: url); throw error }
    }

    static func glueSelection(project: Project, song: Song, ids: Set<UUID>, directory: URL,
                              cancellation: AudioExportCancellation, instruments: [UUID: [String: OfflineMIDIInstrument]] = [:],
                              progress: (Int, Int, AudioExportProgress) -> Void = { _, _, _ in }) throws -> [GluedItemReplacement] {
        let groups = song.tracks.filter { $0.kind == .standard }.compactMap { track -> (Track, [AudioClip])? in
            let clips = track.clips.filter { ids.contains($0.id) }
            return clips.isEmpty ? nil : (track, clips)
        }
        guard !groups.isEmpty else { throw ProjectError.invalid("Select audio or MIDI items to unify.") }
        for (track, clips) in groups { try ItemGlue.validate(track: track, clips: clips) }
        var replacements: [GluedItemReplacement] = []
        do {
            for (index, group) in groups.enumerated() {
                if cancellation.cancelled { throw CancellationError() }
                progress(index, groups.count, AudioExportProgress(completed: 0, total: 1, fileName: group.0.name,
                    fraction: 0, waveform: [], clipped: [], peak: 0))
                let rendered = try glue(project: project, song: song, track: group.0, clips: group.1, directory: directory,
                    cancellation: cancellation, instruments: instruments[group.0.id] ?? [:]) { progress(index, groups.count, $0) }
                replacements.append(GluedItemReplacement(track: group.0.id, originals: group.1, rendered: rendered))
            }
            if cancellation.cancelled { throw CancellationError() }
            return replacements
        } catch { discardGluedAudio(replacements, directory: directory); throw error }
    }

    static func discardGluedAudio(_ replacements: [GluedItemReplacement], directory: URL) {
        let originals = Set(replacements.flatMap { $0.originals.compactMap { $0.audioFile?.path } })
        for replacement in replacements {
            if let path = replacement.rendered.audioFile?.path, path.hasPrefix("Stems/"), !originals.contains(path) {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(path))
            }
        }
    }

    static func glue(project: Project, song: Song, track: Track, clips: [AudioClip], directory: URL,
                     cancellation: AudioExportCancellation, instruments: [String: OfflineMIDIInstrument] = [:], progress: (AudioExportProgress) -> Void = { _ in }) throws -> AudioClip {
        if cancellation.cancelled { throw CancellationError() }
        try ItemGlue.validate(track: track, clips: clips)
        if clips.allSatisfy({ $0.midi != nil }) {
            let result = try ItemGlue.midi(song: song, track: track, clips: clips)
            if cancellation.cancelled { throw CancellationError() }
            return result
        }
        let ordered = clips.sorted { $0.startTime < $1.startTime }
        let start = ordered[0].startTime, end = ordered.map { $0.startTime + $0.duration }.max()!
        let allMuted = ordered.allSatisfy { $0.muted == true }
        var source = song, renderedTrack = track
        let containsMIDI = ordered.contains { $0.midi != nil }
        let frozenCount = ordered.filter { $0.frozenMIDI == true }.count
        let printTrackFX = containsMIDI || (frozenCount > 0 && frozenCount < ordered.count)
        renderedTrack.clips = ordered
        if allMuted { for index in renderedTrack.clips.indices { renderedTrack.clips[index].muted = false } }
        // Offline MIDI sequencing already combines the track's ordinary notes.
        // Keep the original clips so take instruments retain separate states,
        // envelopes and source clocks until their audio is printed.
        if !printTrackFX { renderedTrack.fx = nil }
        renderedTrack.automation = nil
        renderedTrack.volume = 1; renderedTrack.pan = 0
        renderedTrack.mute = false; renderedTrack.solo = false; renderedTrack.parentTrackID = nil
        source.tracks = [renderedTrack]
        let folder = directory.appendingPathComponent("Stems")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var names = MediaFileNames(directory: folder)
        let name = names.allocateUnification((ordered[0].name as NSString).deletingPathExtension + ".wav")
        let url = folder.appendingPathComponent(name)
        let id = UUID()
        let job = AudioExportJob(id: id.uuidString, fileName: name, start: start, end: end, track: track.id, clip: nil)
        do {
            try OfflineAudioExport.run(project: project, song: source, plan: AudioExportPlan(jobs: [job]), mediaDirectory: directory,
                outputDirectory: folder, sampleRate: 48000, encoding: AudioExportEncoding(channels: 2),
                cancellation: cancellation, midiInstruments: instruments, progress: progress)
            if cancellation.cancelled { throw CancellationError() }
            let overview = try StemProjectImporter.audioOverview(url, duration: end - start)
            return AudioClip(id: id, name: url.deletingPathExtension().lastPathComponent, startTime: start, duration: end - start,
                waveform: overview.waveform, audioFile: AudioFile(path: "Stems/" + name), gain: 1,
                waveformChannels: overview.channels, muted: allMuted ? true : nil, playbackRate: 1,
                recordingLane: ordered[0].recordingLane, frozenMIDI: printTrackFX || frozenCount == ordered.count ? true : nil, renderedTiming: true)
        } catch { try? FileManager.default.removeItem(at: url); throw error }
    }

    static func freezeItem(project: Project, song: Song, track: Track, clip: AudioClip, directory: URL,
                           instruments: [String: OfflineMIDIInstrument], cancellation: AudioExportCancellation) throws -> AudioClip {
        var source = track, item = clip
        item.muted = false
        source.clips = [item]
        return try freezeTrack(project: project, song: song, track: source, directory: directory, instruments: instruments, cancellation: cancellation)
    }

    static func freezeTrack(project: Project, song: Song, track: Track, directory: URL,
                            instruments: [String: OfflineMIDIInstrument], cancellation: AudioExportCancellation) throws -> AudioClip {
        guard let start = track.clips.map(\.startTime).min(),
              let end = track.clips.map({ $0.startTime + $0.duration }).max(), end > start else {
            throw ProjectError.invalid("The track has no items to freeze.")
        }
        var stem = track
        stem.volume = 1; stem.pan = 0; stem.mute = false; stem.solo = false
        stem.phaseInverted = nil; stem.parentTrackID = nil; stem.routing = nil; stem.stereoLink = nil
        stem.patch = .master; stem.secondaryPatch = nil; stem.outputs = nil
        stem.automation?.envelopes.removeAll { $0.target.kind != .nativeFX && $0.target.kind != .externalFX }
        var source = song
        source.tracks = [stem]
        let id = UUID()
        let name = "Freeze-" + id.uuidString + ".wav"
        let folder = directory.appendingPathComponent("Stems", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name)
        let job = AudioExportJob(id: id.uuidString, fileName: name, start: start, end: end, track: track.id, clip: nil)
        do {
            try OfflineAudioExport.run(project: project, song: source, plan: AudioExportPlan(jobs: [job]),
                mediaDirectory: directory, outputDirectory: folder, sampleRate: 48000,
                encoding: AudioExportEncoding(bitDepth: 32, channels: 2, floatingPoint: true),
                cancellation: cancellation, midiInstruments: instruments, progress: { _ in })
            if cancellation.cancelled { throw CancellationError() }
            let overview = try StemProjectImporter.audioOverview(url, duration: end - start)
            return AudioClip(id: id, name: track.name, startTime: start, duration: end - start,
                waveform: overview.waveform, audioFile: AudioFile(path: "Stems/" + name),
                waveformChannels: overview.channels, renderedTiming: true, renderedTempo: true)
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    @MainActor static func midiInstruments(for track: Track, projectDirectory: URL? = nil) -> [String: OfflineMIDIInstrument] {
        guard let fx = track.fx else { return [:] }
        var sources: [String: OfflineMIDIInstrument] = [:]
        for key in fx.instrumentKeys where fx.isEnabled(key) {
            let voice = fx.settings(for: key)
            guard let id = voice.instrumentID else { continue }
            let category = InstrumentLibrary.category(id)
            var parameters = voice.instrumentParameters ?? InstrumentLibrary.parameters(id)
            if parameters.controllers == nil { parameters.controllers = InstrumentLibrary.controllers(category) }
            sources[key] = OfflineMIDIInstrument(url: InstrumentLibrary.shared.file(id, projectDirectory: projectDirectory), parameters: parameters,
                                                drums: category == .drum, monophonic: category == .lead)
        }
        return sources
    }

    /// Print the MIDI source through its complete ordered instrument/FX chain.
    /// The fader and pan stay live, and the source MIDI remains in undo history.
    static func renderMIDI(project: Project, song: Song, track: Track, clip: AudioClip, directory: URL,
                           channels: Int, instruments: [String: OfflineMIDIInstrument], cancellation: AudioExportCancellation,
                           progress: (AudioExportProgress) -> Void = { _ in }) throws -> AudioClip {
        guard clip.midi != nil, [1, 2].contains(channels), clip.duration > 0 else { throw AudioExportFailure.invalidFormat }
        var source = song, renderedTrack = track, sourceClip = clip
        sourceClip.muted = false
        renderedTrack.clips = [sourceClip]
        renderedTrack.automation = nil
        renderedTrack.volume = 1; renderedTrack.pan = 0; renderedTrack.mute = false; renderedTrack.solo = false
        renderedTrack.parentTrackID = nil
        source.tracks = [renderedTrack]
        let folder = directory.appendingPathComponent("Stems")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var names = MediaFileNames(directory: folder)
        let name = names.allocate((clip.name as NSString).deletingPathExtension + ".wav", forceSuffix: true)
        let url = folder.appendingPathComponent(name)
        let job = AudioExportJob(id: clip.id.uuidString, fileName: name, start: clip.startTime, end: clip.startTime + clip.duration, track: track.id, clip: clip.id)
        do {
            try OfflineAudioExport.run(project: project, song: source, plan: AudioExportPlan(jobs: [job]), mediaDirectory: directory,
                                       outputDirectory: folder, sampleRate: 48000, encoding: AudioExportEncoding(channels: channels),
                                       cancellation: cancellation, midiInstruments: instruments, progress: progress)
            let overview = try StemProjectImporter.audioOverview(url, duration: clip.duration)
            var result = clip
            result.name = url.deletingPathExtension().lastPathComponent
            result.audioFile = AudioFile(path: "Stems/" + name); result.midi = nil; result.frozenMIDI = true
            result.pitchSemitones = nil
            result.fx = nil; result.fxBypassed = nil
            result.automation = nil; result.automationSourceOffset = nil
            result.fadeIn = nil; result.fadeOut = nil
            result.sourceOffset = 0; result.playbackRate = 1; result.gain = 1; result.normalizationGain = nil; result.channelMode = nil; result.phaseInverted = nil; result.pan = nil
            result.tempoBasePlaybackRate = nil
            result.loopStart = nil; result.loopLength = nil
            result.waveform = overview.waveform; result.waveformChannels = overview.channels
            return result
        } catch { try? FileManager.default.removeItem(at: url); throw error }
    }
}

@MainActor final class ItemReRenderProgress: ObservableObject {
    @Published var fileName = ""
    @Published var fraction = 0.0
    @Published var index = 0
    @Published var total = 0
    @Published var error: String?
}

struct ItemReRenderProgressView: View {
    @ObservedObject var progress: ItemReRenderProgress
    var title = "Re-render"
    var cancel: (() -> Void)? = nil
    let close: () -> Void
    var body: some View {
        VStack(spacing: 16) {
            Text(JarasLocalization.string(title)).font(.jarasHeadline)
            Text(progress.fileName).lineLimit(2).textSelection(.disabled)
            Text("\(progress.index + 1) / \(progress.total)").monospacedDigit()
            if let error = progress.error {
                Text(error).foregroundStyle(.red)
                Button("Close", action: close).keyboardShortcut(.defaultAction)
            } else {
                ProgressView(value: progress.fraction).progressViewStyle(JarasProgressBarStyle())
                if let cancel { Button("Cancel", action: cancel).keyboardShortcut(.cancelAction) }
            }
        }.padding(24).frame(width: 420).interactiveDismissDisabled()
    }
}
