import Foundation
public enum ShowCommand: String, Sendable { case toggleMultiLoopBypass, queueSection, cancelSection, clipFadeIn, clipFadeOut, loopStart, loopEnd, escape, phase, masterMono, ignoreNext, tempo, beatsPerBar, beatUnit, clipChannelMode, clipNormalization, clipPitch, clipGain, clipPhase, clipPan, clipMute, selectRegion, queueRegion, play, pause, stop, next, previous, queue, select, toggleLoop, seek, editSeek, queueBeatSeek, queueBarSeek, queueMarkerSeek, queuePartSeek, cancelBeatSeek, subPlay, subStop, subSeek, stopAll, volume, pan, mute, solo, clipFadeInCurve, clipFadeInSCurve, clipFadeOutCurve, clipFadeOutSCurve }
@MainActor public enum ProjectSyncControl { public static var following = false; public static var paired = false }
@MainActor extension ShowCommand {
    var queuesTimelineSeek: Bool {
        self == .queueBeatSeek || self == .queueBarSeek || self == .queueMarkerSeek || self == .queuePartSeek
    }
}

public protocol CommandExecutor {
    var subplayPreparationPosition: Double? { get }
    func setProjectSyncID(_ id: UUID)
    func executeAutomation(_ command: ShowCommand, target: UUID?, value: Double) throws
    func projectSyncFrame() throws -> Data
    func projectSyncArrangement() throws -> Data
    func translateProjectSync(_ data: Data, arrangement: Data, focus: UUID?) throws -> (Data, UUID?, [String])
    func applyProjectSync(_ data: Data, elapsed: Double, first: Bool) throws -> PlaybackSnapshot
    func execute(_ command: ShowCommand, target: UUID?, value: Double) throws
    func configureRegionSetlist(_ state: RegionSetlist) throws
    func setTrackRouting(_ routes: [UUID: TrackRouting]) throws
    func setOutputPatches(track: UUID?, patches: [OutputPatch]) throws
    func setOutputPatch(track: UUID?, patch: OutputPatch, slot: Int) throws
    func groupTracks(_ ids: [UUID]) throws
    func reorderTrack(_ track: UUID, before: UUID?) throws
    func addTrack(id: UUID, name: String, role: TrackRole) throws
    func resizeRegion(_ id: UUID, start: Double, end: Double) throws
    func moveRegion(_ id: UUID, start: Double) throws
    func setFX(_ track: UUID?, settings: NativeFXSettings) throws
    func setClipFX(_ clip: UUID, settings: NativeFXSettings) throws
    func setClipFXBypass(_ clip: UUID, bypassed: Bool) throws
    func setClipName(_ clip: UUID, name: String) throws
    func setItemsMuted(_ ids: Set<UUID>, muted: Bool) throws
    func setItemsGain(_ ids: Set<UUID>, gain: Double) throws
    func setClipText(_ clip: UUID, text: String) throws
    func setMIDIInput(_ track: UUID, slot: Int) throws
    func setMIDIChannel(_ track: UUID, channel: Int) throws
    func setInputMonitoring(_ track: UUID, enabled: Bool) throws
    func setRecordingChannels(_ track: UUID, channel: Int) throws
    func setRecording(_ track: UUID, input: OutputPatch, format: String) throws
    func setTimecode(_ track: UUID, settings: TimecodeSettings) throws
    func pasteItems(_ entries: [GridItemClipboard.Entry], song: UUID, moving: Bool) throws
    func insertAudioTracks(_ tracks: [Track], song: UUID) throws
    func replaceAudioClip(_ clip: AudioClip, track: UUID) throws
    func addRecordedClip(_ clip: AudioClip, track: UUID) throws
    func setTrackHeights(_ song: UUID, scales: [UUID: Double]) throws
    func setTrackHeight(_ song: UUID, track: UUID?, scale: Double) throws
    func setTimelineLocks(locked: Bool, options: Int) throws
    func editMasterColor(_ color: UInt32) throws
    func randomizeTrackColors(_ song: UUID, tracks: Set<UUID>) throws -> [UUID: UInt32]
    func setTrackMixerComponents(_ song: UUID, masks: [UUID: Int]) throws
    func editTrack(_ id: UUID, name: String, color: UInt32) throws
    func renameTrack(_ id: UUID, name: String) throws
    func soloTrackExclusively(_ id: UUID) throws
    func muteTrackExclusively(_ id: UUID) throws
    func setRegionInit(_ id: UUID, count: Int, bars: Bool) throws
    func setRegionPitch(_ id: UUID, semitones: Int, tracks: [UUID], groups: [UUID]) throws
    func editRegion(_ id: UUID, name: String, color: UInt32, uppercaseName: Bool) throws
    func setTimelineNames(_ song: UUID, regions: [UUID: String], markers: [UUID: String]) throws
    func moveClip(_ id: UUID, start: Double, track: UUID?) throws
    func regionFromClip(_ id: UUID) throws
    func regionsFromClips(_ ids: [UUID]) throws
    func setTempoMarkers(_ markers: [TimelineMarker]) throws
    func retimeTempoMarkers(_ markers: [TimelineMarker]) throws
    func setTempoMarkers(_ markers: [TimelineMarker], removing: [UUID]) throws
    func setMarker(_ marker: TimelineMarker) throws
    func setProjectTiming(bpm: Double, beats: Int, unit: Int, settings: ProjectTimeSettings) throws
    func deleteManualMarker(_ id: UUID) throws
    func applyProjectEdit(_ project: Project) throws
    func applyTrackStructureEdit(_ project: Project, previous: Project) throws
    func load(_ project: Project) throws
    func snapshot() throws -> ShowSnapshot
    func playbackSnapshot() throws -> PlaybackSnapshot
    func advance(_ elapsed: Double)
    func finishCurrentSong(_ enabled: Bool)
}
@MainActor public final class RemoteCommandExecutor: CommandExecutor {
    public init() {}
    public func execute(_ command: ShowCommand, target: UUID?, value: Double) throws { throw BackendFailure.notConfigured }
    public func addTrack(id: UUID, name: String, role: TrackRole) throws { throw BackendFailure.notConfigured }
    public func load(_ project: Project) throws { throw BackendFailure.notConfigured }
    public func snapshot() throws -> ShowSnapshot { throw BackendFailure.notConfigured }
    public func playbackSnapshot() throws -> PlaybackSnapshot { throw BackendFailure.notConfigured }
    public func advance(_ elapsed: Double) {}
    public func finishCurrentSong(_ enabled: Bool) {}
}

public extension CommandExecutor {
    var subplayPreparationPosition: Double? { nil }
    func setProjectSyncID(_ id: UUID) {}
    func executeAutomation(_ command: ShowCommand, target: UUID?, value: Double) throws { try execute(command, target: target, value: value) }
    func projectSyncFrame() throws -> Data { throw BackendFailure.notConfigured }
    func projectSyncArrangement() throws -> Data { throw BackendFailure.notConfigured }
    func translateProjectSync(_ data: Data, arrangement: Data, focus: UUID?) throws -> (Data, UUID?, [String]) { throw BackendFailure.notConfigured }
    func applyProjectSync(_ data: Data, elapsed: Double, first: Bool) throws -> PlaybackSnapshot { throw BackendFailure.notConfigured }
    func replaceAudioClip(_ clip: AudioClip, track: UUID) throws { throw BackendFailure.notConfigured }
    func retimeTempoMarkers(_ markers: [TimelineMarker]) throws { for marker in markers { try setMarker(marker) } }
    func setTempoMarkers(_ markers: [TimelineMarker]) throws { for marker in markers { try setMarker(marker) } }
    func setTempoMarkers(_ markers: [TimelineMarker], removing: [UUID]) throws {
        guard removing.isEmpty else { throw BackendFailure.notConfigured }
        try setTempoMarkers(markers)
    }
    func pasteItems(_ entries: [GridItemClipboard.Entry], song: UUID, moving: Bool) throws { throw BackendFailure.notConfigured }
    func setTrackHeights(_ song: UUID, scales: [UUID: Double]) throws {
        var project = try snapshot().project
        guard let index = project.songs.firstIndex(where: { $0.id == song }),
              scales.values.allSatisfy(TrackHeightGeometry.isValidScale),
              Set(scales.keys).isSubset(of: Set(project.songs[index].tracks.map(\.id))) else {
            throw ProjectError.invalid("Invalid track height")
        }
        for row in project.songs[index].tracks.indices {
            if let value = scales[project.songs[index].tracks[row].id] {
                project.songs[index].tracks[row].heightScale = value == 1 ? nil : value
            }
        }
        try applyProjectEdit(project)
    }
    /// A nil track restores every row in the song to the shared height.
    func setTrackHeight(_ song: UUID, track: UUID?, scale: Double) throws {
        var project = try snapshot().project
        guard TrackHeightGeometry.isValidScale(scale), track != nil || scale == 1,
              let index = project.songs.firstIndex(where: { $0.id == song }) else {
            throw ProjectError.invalid("Invalid track height")
        }
        if let track {
            guard let row = project.songs[index].tracks.firstIndex(where: { $0.id == track }) else {
                throw ProjectError.invalid("Unknown track")
            }
            project.songs[index].tracks[row].heightScale = scale == 1 ? nil : scale
        } else {
            for row in project.songs[index].tracks.indices { project.songs[index].tracks[row].heightScale = nil }
        }
        try applyProjectEdit(project)
    }
    func setTimelineLocks(locked: Bool, options: Int) throws {
        var project = try snapshot().project
        project.timelineMovementLocked = locked
        project.timelineLockOptions = TimelineLocks.normalize(options)
        try applyProjectEdit(project)
    }
    func applyProjectEdit(_ project: Project) throws { throw BackendFailure.notConfigured }
    func applyTrackStructureEdit(_ project: Project, previous: Project) throws { try applyProjectEdit(project) }
    func setTimecode(_ track: UUID, settings: TimecodeSettings) throws { throw BackendFailure.notConfigured }
    func groupTracks(_ ids: [UUID]) throws { throw BackendFailure.notConfigured }
    func setMarker(_ marker: TimelineMarker) throws { throw BackendFailure.notConfigured }
    func setProjectTiming(bpm: Double, beats: Int, unit: Int, settings: ProjectTimeSettings) throws { throw BackendFailure.notConfigured }
    func deleteManualMarker(_ id: UUID) throws { throw BackendFailure.notConfigured }
    func setFX(_ track: UUID?, settings: NativeFXSettings) throws { throw BackendFailure.notConfigured }
    func setClipFX(_ clip: UUID, settings: NativeFXSettings) throws { throw BackendFailure.notConfigured }
    func setClipFXBypass(_ clip: UUID, bypassed: Bool) throws { throw BackendFailure.notConfigured }
    func setClipName(_ clip: UUID, name: String) throws { throw BackendFailure.notConfigured }
    func setItemsGain(_ ids: Set<UUID>, gain: Double) throws {
        var project = try snapshot().project
        _ = project.setItemGains(ids, gain: gain)
        try applyProjectEdit(project)
    }
    func setItemsMuted(_ ids: Set<UUID>, muted: Bool) throws {
        var project = try snapshot().project
        _ = project.setItemMutes(ids, muted: muted)
        try applyProjectEdit(project)
    }
    func setClipText(_ clip: UUID, text: String) throws { throw BackendFailure.notConfigured }
    func setMIDIInput(_ track: UUID, slot: Int) throws { throw BackendFailure.notConfigured }
    func setMIDIChannel(_ track: UUID, channel: Int) throws { throw BackendFailure.notConfigured }
    func setInputMonitoring(_ track: UUID, enabled: Bool) throws { throw BackendFailure.notConfigured }
    func setRecordingMonitoring(_ track: UUID, enabled: Bool) throws { throw BackendFailure.notConfigured }
    func setRecordingChannels(_ track: UUID, channel: Int) throws { throw BackendFailure.notConfigured }
    func setRecording(_ track: UUID, input: OutputPatch, format: String) throws { throw BackendFailure.notConfigured }
    func insertAudioTracks(_ tracks: [Track], song: UUID) throws { throw BackendFailure.notConfigured }
    func addRecordedClip(_ clip: AudioClip, track: UUID) throws { throw BackendFailure.notConfigured }
    func editMasterColor(_ color: UInt32) throws { throw BackendFailure.notConfigured }
    func randomizeTrackColors(_ song: UUID, tracks: Set<UUID>) throws -> [UUID: UInt32] { throw BackendFailure.notConfigured }
    func setTrackMixerComponents(_ song: UUID, masks: [UUID: Int]) throws { throw BackendFailure.notConfigured }
    func editTrack(_ id: UUID, name: String, color: UInt32) throws { throw BackendFailure.notConfigured }
    func renameTrack(_ id: UUID, name: String) throws { throw BackendFailure.notConfigured }
    func soloTrackExclusively(_ id: UUID) throws { throw BackendFailure.notConfigured }
    func muteTrackExclusively(_ id: UUID) throws { throw BackendFailure.notConfigured }
    func setTrackRouting(_ routes: [UUID: TrackRouting]) throws { throw BackendFailure.notConfigured }
    func setOutputPatches(track: UUID?, patches: [OutputPatch]) throws { throw BackendFailure.notConfigured }
    func setOutputPatch(track: UUID?, patch: OutputPatch, slot: Int) throws { throw BackendFailure.notConfigured }
    func reorderTrack(_ track: UUID, before: UUID?) throws { throw BackendFailure.notConfigured }
    func configureRegionSetlist(_ state: RegionSetlist) throws { throw BackendFailure.notConfigured }
    func resizeRegion(_ id: UUID, start: Double, end: Double) throws { throw BackendFailure.notConfigured }
    func moveRegion(_ id: UUID, start: Double) throws { throw BackendFailure.notConfigured }
    func setRegionInit(_ id: UUID, count: Int, bars: Bool) throws { throw BackendFailure.notConfigured }
    func setRegionPitch(_ id: UUID, semitones: Int, tracks: [UUID], groups: [UUID]) throws { throw BackendFailure.notConfigured }
    func editRegion(_ id: UUID, name: String, color: UInt32, uppercaseName: Bool) throws { throw BackendFailure.notConfigured }
    func setTimelineNames(_ song: UUID, regions: [UUID: String], markers: [UUID: String]) throws {
        var project = try snapshot().project
        guard let index = project.songs.firstIndex(where: { $0.id == song }) else { throw ProjectError.invalid("Unknown song") }
        project.songs[index].setTimelineNames(regions: regions, markers: markers)
        try applyProjectEdit(project)
    }
    func moveClip(_ id: UUID, start: Double, track: UUID?) throws { throw BackendFailure.notConfigured }
    func regionFromClip(_ id: UUID) throws { throw BackendFailure.notConfigured }
    func regionsFromClips(_ ids: [UUID]) throws { throw BackendFailure.notConfigured }
}
