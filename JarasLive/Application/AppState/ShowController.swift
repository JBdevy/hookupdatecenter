import Foundation
import Combine
public struct ItemGainPreview: Equatable {
    public let anchor: UUID
    public let items: Set<UUID>
    public let gain: Double
    public let fromInspector: Bool
    public var committedRevision: UInt64? = nil
}

/// Coalesce model mutations, publishing only changes used by static controls.
/// Progress views continue to observe the playback samples directly.
@MainActor public final class ShowPresentationObserver: ObservableObject {
    public let objectWillChange = ObservableObjectPublisher()
    private let show: ShowController
    private var state: ShowPresentationState
    private var subscription: AnyCancellable?
    private var pending = false
    public init(show: ShowController) {
        self.show = show; state = show.presentationState
        subscription = show.objectWillChange.sink { [weak self] _ in self?.schedule() }
    }
    private func schedule() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pending = false
            let next = self.show.presentationState
            guard self.state != next else { return }
            self.state = next; self.objectWillChange.send()
        }
    }
}
public struct ShowPresentationState: Equatable {
    let project: UUID
    let projectRevision: UInt64
    let setlistRevision: UInt64
    let transport: TransportState
    let nextSong: UUID?
    let focused: UUID?
    let focusRequest: UUID
    let setlistFocusRequest: UUID
    let navigation: ShowController.SetlistNavigationRequest?
    let pitchRegion: UUID?
    let subRegion: UUID?
    let bpm: Double
    let dirty: Bool
    let saving: Bool
    let preparingAudio: Bool
    let message: String
    let capacityWarning: String
    let notice: String?
    let savedAt: String?
}
/// Geometry and editing commands have a different update rate from playback.
/// Native needles sample the transport independently; advancing them must not
/// construct another grid, its caches, and its state objects on every sample.
@MainActor public final class ShowTimelinePresentationObserver: ObservableObject {
    public let objectWillChange = ObservableObjectPublisher()
    public private(set) var state: ShowTimelinePresentationState
    private let show: ShowController
    private var subscription: AnyCancellable?
    private var selectionSubscription: AnyCancellable?
    private let nativeTransportOverlay: Bool
    private let nativeTrackSelection: Bool
    private var pending = false
    public init(show: ShowController, nativeTransportOverlay: Bool = false, nativeTrackSelection: Bool = false) {
        self.show = show; self.nativeTransportOverlay = nativeTransportOverlay
        self.nativeTrackSelection = nativeTrackSelection
        state = show.timelinePresentationState
        subscription = show.objectWillChange.sink { [weak self] _ in self?.schedule() }
        // Both mixers must invalidate in the click's display pass. This signal
        // is sent after selection commits; objectWillChange above is sent
        // before the mutation and deliberately coalesces playback updates.
        if !nativeTrackSelection {
            selectionSubscription = show.trackSelectionPresentation.objectWillChange.sink { [weak self] _ in
                self?.publishCurrentState()
            }
        }
    }
    private func publishCurrentState() {
        let next = show.timelinePresentationState
        let changed = nativeTransportOverlay
            ? !state.hasSameGridLayout(as: next, includesTrackSelection: !nativeTrackSelection)
            : state != next
        state = next
        if changed { objectWillChange.send() }
    }
    private func schedule() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pending = false
            self.publishCurrentState()
        }
    }
}
public struct ShowTimelinePresentationState: Equatable {
    let project: UUID
    let projectSession: UUID
    let revision: UInt64
    let song: UUID?
    let focusRequest: UUID
    let selectedRegion: UUID?
    var selectedRegions: Set<UUID> = []
    let editPosition: Double?
    let playing: Bool
    let subPlaying: Bool
    let subCursorVisible: Bool
    let trackSelectionRequest: ShowController.TrackSelectionRequest?
    let trackSelection: Set<UUID>
    let splitRequest: UInt64
    let addTrackRequest: UInt64
    let mixerRevision: UInt64
    let programChangeSelection: UUID?

    // The AppKit needles and zoom input read the transport separately.
    func hasSameGridLayout(as other: Self, includesTrackSelection: Bool = true) -> Bool {
        project == other.project && projectSession == other.projectSession && revision == other.revision &&
        song == other.song && selectedRegion == other.selectedRegion &&
        selectedRegions == other.selectedRegions &&
        (!includesTrackSelection || (trackSelectionRequest == other.trackSelectionRequest && trackSelection == other.trackSelection)) &&
        programChangeSelection == other.programChangeSelection &&
        splitRequest == other.splitRequest && addTrackRequest == other.addTrackRequest && mixerRevision == other.mixerRevision
    }
}
/// Mixer controls observe project edits, never the 30 Hz playback position.
@MainActor public final class ShowProjectPresentation: ObservableObject {
    public let objectWillChange = ObservableObjectPublisher()
}
/// Selection and reveal events leave the project and transport observers alone.
public final class ShowTrackSelectionPresentation: ObservableObject {
    public let objectWillChange = ObservableObjectPublisher()
}
@MainActor public final class LibraryTimelineSelection: ObservableObject {
    public struct State: Equatable {
        fileprivate var song: UUID?
        fileprivate var region: UUID?
        fileprivate var marker: UUID?

        public func selected(in song: UUID?, region: Bool) -> UUID? {
            guard self.song == song else { return nil }
            return region ? self.region : marker
        }
    }

    public enum Pane { case library, dock }
    public let openedPane = PassthroughSubject<Pane, Never>()
    @Published public private(set) var state = State()
    fileprivate var pendingSeek: Task<Void, Never>?

    fileprivate func select(_ id: UUID, in song: UUID, region: Bool) {
        var update = state.song == song ? state : State(song: song)
        if region { update.region = id } else { update.marker = id }
        if state != update { state = update }
    }
}

@MainActor public final class ShowController: ObservableObject {
    public let libraryTimelineSelection = LibraryTimelineSelection()
    public let projectPresentation = ShowProjectPresentation()
    public let trackSelectionPresentation = ShowTrackSelectionPresentation()
    public let transportFadeout = TransportFadeout()
    public let multiLoopFaders = MultiLoopFaderPresentation()
    public func mixerPlaybackGain(track: UUID?, manual: Double) -> Double {
        mixerPlaybackGain(track, manual: manual, automation: automation(track))
    }
    func mixerPlaybackGain(for track: Track) -> Double {
        mixerPlaybackGain(track.id, manual: track.volume, automation: automationRecording[track.id] ?? track.automation)
    }
    private func mixerPlaybackGain(_ track: UUID?, manual: Double, automation: TrackAutomation?) -> Double {
        let base = automation.flatMap { automationPlaybackValue(track, kind: .volume, settings: $0) }.map(TrackEnvelope.gain) ?? manual
        return (multiLoopFaders.frame?.gain(base, project: snapshot.project.id, track: track) ?? base) * transportFadeout.multiplier(for: track)
    }
    public var audioTransportFade: ([UUID: Double]) -> Void = { _ in }
    public var audioStartTransportFade: (Set<UUID>, Double) -> Void = { _, _ in }
    var timelinePlaybackNow: Double { playbackClock() }
    var transportFadeoutCanStart: Bool { canControl() && !finishing }
    private weak var cachedPresentationObserver: ShowPresentationObserver?
    /// Static controls share one derivation of playback boundary state. Views
    /// retain the observer; the controller's weak cache avoids a retain cycle.
    public var presentationObserver: ShowPresentationObserver {
        if let observer = cachedPresentationObserver { return observer }
        let observer = ShowPresentationObserver(show: self)
        cachedPresentationObserver = observer
        return observer
    }
    public var timelinePresentationState: ShowTimelinePresentationState {
        let transport = snapshot.transport
        return ShowTimelinePresentationState(project: snapshot.project.id, projectSession: projectSessionID, revision: projectRevision,
            song: transport.songId, focusRequest: regionFocusRequest, selectedRegion: selectedTimelineRegion, selectedRegions: selectedTimelineRegions,
            editPosition: transport.editPosition ?? (isPlaying ? nil : transport.position),
            playing: transport.playing, subPlaying: transport.subPlay.playing, subCursorVisible: subCursorVisible,
            trackSelectionRequest: trackSelectionRequest, trackSelection: mixerTrackSelection,
            splitRequest: splitItemsRequest, addTrackRequest: addTrackRequest,
            mixerRevision: mixerPlaybackRevision, programChangeSelection: selectedProgramChangeID)
    }
    public var presentationState: ShowPresentationState {
        var transport = snapshot.transport
        transport.position = 0; transport.editPosition = nil
        transport.subPlay.position = 0; transport.multiLoop?.amount = 0
        return ShowPresentationState(project: snapshot.project.id, projectRevision: projectRevision,
            setlistRevision: setlistRevision, transport: transport, nextSong: snapshot.nextSongId,
            focused: focusedRegion, focusRequest: regionFocusRequest, setlistFocusRequest: setlistFocusRequest,
            navigation: setlistNavigationRequest, pitchRegion: pitchRegion?.id,
            subRegion: current?.sectionRegion(at: snapshot.transport.subPlay.position)?.id,
            bpm: tempoControlBPM, dirty: needsSave, saving: saving, preparingAudio: preparingAudio, message: message,
            capacityWarning: capacityWarning, notice: modalNotice, savedAt: lastSavedAt)
    }
    private var updatingPlaybackSnapshot = false
    private var publishingTimelinePlaybackTick = false
    private var publishingScalarMixerEdit = false
    @Published public private(set) var snapshot: ShowSnapshot {
        didSet {
            if oldValue.project.id != snapshot.project.id || oldValue.transport.songId != snapshot.transport.songId ||
                (!snapshot.transport.playing && !snapshot.transport.subPlay.playing && snapshot.transport.paused != true) {
                zoomFollowsPlayback = false
            }
            if !snapshot.transport.playing && !snapshot.transport.subPlay.playing { liveTempoEdits.reset() }
            else if !oldValue.transport.playing && !oldValue.transport.subPlay.playing { resetTapTempo() }
            let newlyLockedItemMix = snapshot.project.effectiveTimelineLocks & ~oldValue.project.effectiveTimelineLocks &
                (TimelineLocks.itemVolume | TimelineLocks.itemPan)
            if newlyLockedItemMix != 0, let song = current {
                // A lock can arrive during a live knob preview, including Undo
                // and remote edits. Restore the committed mix before blocking it.
                for clip in song.tracks.lazy.flatMap(\.clips) {
                    if newlyLockedItemMix & TimelineLocks.itemVolume != 0 { audioItemGain(clip.id, clip.gain ?? 1) }
                    if newlyLockedItemMix & TimelineLocks.itemPan != 0 { audioItemPan(clip.id, clip.pan ?? 0) }
                }
            }
            if !updatingPlaybackSnapshot && !publishingScalarMixerEdit &&
                (oldValue.project.id != snapshot.project.id ||
                 oldValue.project.regionSetlist?.playedLiveRegionIDs != snapshot.project.regionSetlist?.playedLiveRegionIDs ||
                 !oldValue.project.songs.elementsEqual(snapshot.project.songs, by: { $0.id == $1.id && $0.parts == $1.parts })) {
                playedLiveRegionIDs = SetlistLivePlaybackTracker.normalizedMarks(project: snapshot.project,
                    marked: Set(snapshot.project.regionSetlist?.playedLiveRegionIDs ?? []))
            }
            if timelineFollowPaused && !publishingScalarMixerEdit {
                let before = oldValue.transport, after = snapshot.transport
                let changedSource = before.playing != after.playing || before.subPlay.playing != after.subPlay.playing ||
                    before.songId != after.songId
                let changedRegion = timelineFollowResume == nil && (
                    (after.playing && before.regionId != after.regionId) ||
                    (after.subPlay.playing && oldValue.project.songs.first(where: { $0.id == before.songId })?.sectionRegion(at: before.subPlay.position)?.id !=
                        snapshot.project.songs.first(where: { $0.id == after.songId })?.sectionRegion(at: after.subPlay.position)?.id))
                if changedSource || changedRegion { resumeTimelineFollow() }
            }
            if (!updatingPlaybackSnapshot && (publishingScalarMixerEdit || oldValue.project != snapshot.project)) ||
                oldValue.transport.songId != snapshot.transport.songId {
                projectPresentation.objectWillChange.send()
            }
        }
    }
    @Published public private(set) var focusedRegion: UUID?
    /// A region-band click pauses navigation, independently of setlist selection.
    /// The highlight survives Stop and song transitions; only the pause expires.
    @Published public private(set) var selectedTimelineRegion: UUID?
    @Published public private(set) var selectedTimelineRegions: Set<UUID> = []
    private var timelineRegionSelectionAnchor: UUID?
    @Published public private(set) var timelineFollowPaused = false
    public var timelineLockOptions: Int { snapshot.project.configuredTimelineLocks }
    public var timelineActiveLockOptions: Int { snapshot.project.effectiveTimelineLocks }
    public var timelineMovementLocked: Bool { snapshot.project.timelineMovementLocked == true }
    public var timelineRegionsLocked: Bool { timelineActiveLockOptions & TimelineLocks.regions != 0 }
    public var timelineItemsLocked: Bool { timelineActiveLockOptions & TimelineLocks.itemPosition != 0 }
    public var timelineItemVolumeLocked: Bool { timelineActiveLockOptions & TimelineLocks.itemVolume != 0 }
    public var timelineItemPanLocked: Bool { timelineActiveLockOptions & TimelineLocks.itemPan != 0 }
    public var timelineItemMuteLocked: Bool { timelineActiveLockOptions & TimelineLocks.itemMute != 0 }
    public func setTimelineMovementLocked(_ locked: Bool) {
        updateTimelineLocks(locked: locked, options: timelineLockOptions)
    }
    public func setTimelineLockOptions(_ options: Int) {
        updateTimelineLocks(locked: timelineMovementLocked, options: options)
    }
    private func updateTimelineLocks(locked: Bool, options: Int) {
        let options = TimelineLocks.normalize(options)
        guard canControl(), !finishing, options != timelineLockOptions || locked != timelineMovementLocked else { return }
        do {
            try executor.setTimelineLocks(locked: locked, options: options)
            var next = snapshot
            next.project.timelineLockOptions = options
            next.project.timelineMovementLocked = locked
            snapshot = next
            markChanged(refreshAudio: false, preservingMediaStorage: true, updateAudio: false, knownChanged: true)
            onProjectEdited()
        } catch { message = error.localizedDescription }
    }
    private var zoomFollowsPlayback = false
    public var timelineZoomPosition: Double {
        if !zoomFollowsPlayback || snapshot.transport.beatSeek != nil {
            let value = snapshot.transport.editPosition ?? snapshot.transport.position
            return value.isFinite ? max(0, value) : 0
        }
        return snapshot.transport.timelineZoomPosition
    }
    public func selectTimelineRegion(_ id: UUID, extending: Bool = false, toggling: Bool = false) {
        guard let song = current else { return }
        let ordered = song.parts.filter { $0.parentRegionID == nil }.sorted {
            if $0.startTime != $1.startTime { return $0.startTime < $1.startTime }
            if $0.endTime != $1.endTime { return $0.endTime < $1.endTime }
            return $0.id.uuidString < $1.id.uuidString
        }.map(\.id)
        guard let end = ordered.firstIndex(of: id) else { return }
        var selection = selectedTimelineRegions.intersection(ordered)
        if extending, let anchor = timelineRegionSelectionAnchor, let start = ordered.firstIndex(of: anchor) {
            let range = Set(ordered[min(start, end)...max(start, end)])
            selection = toggling ? selection.union(range) : range
        } else if toggling {
            if !selection.insert(id).inserted { selection.remove(id) }
            timelineRegionSelectionAnchor = selection.contains(id) ? id : ordered.first(where: selection.contains)
        } else {
            selection = [id]; timelineRegionSelectionAnchor = id
        }
        selectedTimelineRegions = selection
        selectedTimelineRegion = selection.contains(id) ? id : ordered.first(where: selection.contains)
        pauseTimelineFollow()
    }
    public func clearTimelineRegionSelection() {
        guard !selectedTimelineRegions.isEmpty || selectedTimelineRegion != nil else { return }
        selectedTimelineRegions.removeAll()
        selectedTimelineRegion = nil
        timelineRegionSelectionAnchor = nil
    }
    private var timelineFollowResume: DispatchWorkItem?
    public func pauseTimelineFollow(resumingAfter delay: TimeInterval? = nil) {
        guard current != nil else { return }
        zoomFollowsPlayback = false
        timelineFollowResume?.cancel(); timelineFollowResume = nil
        if !timelineFollowPaused { timelineFollowPaused = true }
        if let delay {
            let resume = DispatchWorkItem { [weak self] in self?.resumeTimelineFollow() }
            timelineFollowResume = resume
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: resume)
        }
    }
    private func resumeTimelineFollow() {
        timelineFollowResume?.cancel()
        timelineFollowResume = nil
        if timelineFollowPaused { timelineFollowPaused = false }
    }
    private var selectedSetlistBlock: UUID?
    /// Blocks prepare the next Play without starting or queueing a song on click.
    public func selectSetlistBlock(_ id: UUID?) {
        selectedSetlistBlock = id.flatMap { candidate in listedBlocks.contains { $0.id == candidate } ? candidate : nil }
        if selectedSetlistBlock != nil { regionNavigationTask?.cancel(); regionNavigationTask = nil }
    }
    /// MIDI block IDs follow the visible block order in the active playlist,
    /// independently of persisted UUIDs, names or order in the block storage.
    public func setlistBlockNumber(_ id: UUID) -> Int? {
        var number = 0
        for entry in setlistEntries {
            guard case .block(let block) = entry else { continue }
            number += 1
            if block.id == id { return number }
        }
        return nil
    }
    /// Use ordinary song selection for the first song below the numbered block.
    /// This prepares a stopped transport and follows the normal queue rule
    /// while playing; it never sends an additional Play command.
    @discardableResult public func focusSetlistBlock(number: Int) -> Bool {
        guard number > 0, canControl(), !finishing else { return false }
        var ordinal = 0
        for entry in setlistEntries {
            switch entry {
            case .block:
                ordinal += 1
            case .region(let region, _) where ordinal >= number:
                focusRegion(region.id)
                return true
            default: break
            }
        }
        return false
    }
    public private(set) var restoredCursorPosition: Double?
    public private(set) var navigationFocusPosition: Double?
    private var timelineNavigationCache: (revision: UInt64, song: UUID, points: TimelineNavigationPoints)?
    @Published public private(set) var regionFocusRequest = UUID()
    @Published public private(set) var setlistFocusRequest = UUID()
    private var regionNavigationTask: Task<Void, Never>?
    private var lastSetlistNavigationID: UUID?
    public func stepRegion(_ direction: Int, entries: [SetlistEntry]? = nil, commitAfterDelay: Bool = true) {
        smkNavigation.selectSongs()
        selectedSetlistBlock = nil
        regionNavigationTask?.cancel(); regionNavigationTask = nil
        let regions = entries?.compactMap { entry -> Part? in
            if case .region(let region, _) = entry { return region }
            return nil
        } ?? listedRegions
        guard !regions.isEmpty else { return }
        let anchor = regions.contains(where: { $0.id == focusedRegion }) ? focusedRegion :
            current?.parts.first(where: { $0.id == focusedRegion })?.parentRegionID
        let index: Int
        if let selected = regions.firstIndex(where: { $0.id == anchor }) {
            index = min(regions.count - 1, max(0, selected + direction))
            guard index != selected else { smkListFeedback(1, SMK37Protocol.window(regions.map(\.displayName), selected: index)); if commitAfterDelay { finishRegionNavigation() }; return }
        } else { index = direction < 0 ? regions.count - 1 : 0 }
        smkListFeedback(1, SMK37Protocol.window(regions.map(\.displayName), selected: index))
        let id = regions[index].id
        focusedRegion = id
        lastSetlistNavigationID = id
        if commitAfterDelay { finishRegionNavigation() }
    }
    public func finishRegionNavigation() {
        regionNavigationTask?.cancel()
        guard let id = focusedRegion else { return }
        regionNavigationTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 200_000_000) } catch { return }
            guard let self, self.focusedRegion == id else { return }
            if self.snapshot.transport.playing {
                // Browsing highlights another song without replacing the armed queue.
                self.setlistFocusRequest = UUID()
                return
            }
            self.focusRegion(id)
        }
    }
    @discardableResult public func activateSetlistSelection() -> Bool {
        guard let id = focusedRegion ?? lastSetlistNavigationID, playlistRegion(id) != nil else { return false }
        let wasQueueing = snapshot.transport.playing && snapshot.transport.queuedRegionId != nil
        focusRegion(id)
        // Enter keeps the browsed row ready after cancelling its queue. Touch
        // and mouse activation continue to clear the highlight in focusRegion.
        if wasQueueing && snapshot.transport.queuedRegionId == nil && focusedRegion == nil {
            focusedRegion = id
            setlistFocusRequest = UUID()
        }
        lastSetlistNavigationID = id
        return true
    }
    public func browseRegion(_ id: UUID) {
        guard playlistRegion(id) != nil else { return }
        smkNavigation.selectSongs(); focusedRegion = id; lastSetlistNavigationID = id
        setlistFocusRequest = UUID(); finishRegionNavigation()
    }
    public func focusRegion(_ id: UUID) {
        smkNavigation.selectSongs()
        lastSetlistNavigationID = nil
        selectedSetlistBlock = nil
        restoredCursorPosition = nil
        navigationFocusPosition = nil
        regionNavigationTask?.cancel(); regionNavigationTask = nil
        guard let region = playlistRegion(id), canQueuePlaylistEntry(id) else { return }
        let sourceID = playlistRegionSourceID(id)
        if snapshot.transport.playing, let song = current {
            let ignored = song.parts.first { $0.id == snapshot.transport.ignoreNextRegionId }
            let playingID = ignored?.id ?? snapshot.transport.regionId
            let position = ignored?.startTime ?? snapshot.transport.position
            let root = song.playingSetlistRegion(playingID, position: position, expanded: [])
            let displayed = root.flatMap { song.playingSetlistRegion(playingID, position: position, expanded: [$0.id]) }
            if !isPlaylistDuplicate(id), sourceID == root?.id || sourceID == displayed?.id {
                // Selecting the song already playing changes only the highlight.
                focusedRegion = id; setlistFocusRequest = UUID()
                return
            }
        }
        if snapshot.transport.playing, let parent = region.parentRegionID,
           let active = current?.parts.first(where: { $0.id == snapshot.transport.regionId }),
           active.id == parent || active.parentRegionID == parent {
            message = "Cannot queue a song from the active unified region"
            return
        }
        let queueing = snapshot.transport.playing
        let wasQueued = snapshot.transport.queuedRegionId != nil
        send(queueing ? .queueRegion : .selectRegion, target: id)
        focusedRegion = queueing && wasQueued && snapshot.transport.queuedRegionId == nil ? nil : id
        // Queue selection reveals only the setlist row. The grid keeps following
        // the current transport (or Sub Play) until the queued song takes over.
        if queueing { setlistFocusRequest = UUID() }
        else { regionFocusRequest = UUID() }
    }
    public func searchRegions(_ query: String, byRegionID: Bool = false) -> [Part] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let number = byRegionID && !term.isEmpty && term.allSatisfy(\.isNumber) ? Int(term) : nil
        return (current?.parts ?? []).enumerated().filter { index, region in
            term.isEmpty || region.name.localizedStandardContains(term) || number == index + 1
        }.map(\.element).sorted { $0.startTime < $1.startTime }
    }
    @discardableResult public func selectRegionSearchResult(_ id: UUID) -> Bool {
        guard canControl(), !finishing, current?.parts.contains(where: { $0.id == id }) == true else { return false }
        let listID = current?.parts.first(where: { $0.id == id })?.parentRegionID ?? id
        if let playlist = selectedRegionPlaylist, !playlist.regionIds.contains(where: { playlist.regionSourceID(forEntry: $0) == listID }) {
            var state = regionSetlist
            state.selectedId = nil
            guard configureRegionSetlist(state) else { return false }
        }
        focusRegion(id)
        return true
    }
    @discardableResult public func selectLibraryTimelineEntry(_ id: UUID, region: Bool, includesUnified: Bool = false) -> Bool {
        guard canControl(), !finishing, !isPlaying, snapshot.transport.paused != true, let song = current else { return false }
        libraryTimelineSelection.pendingSeek?.cancel()
        libraryTimelineSelection.pendingSeek = nil
        if region {
            guard selectRegionSearchResult(id) else { return false }
        } else {
            guard let marker = song.markers?.first(where: { $0.id == id && $0.isNavigationMarker &&
                (includesUnified || ($0.unifiedRegionID == nil && $0.sourceRegionID == nil)) }) else { return false }
            send(.editSeek, value: marker.position)
            guard snapshot.transport.editPosition == marker.position else { return false }
            navigationFocusPosition = marker.position
            regionFocusRequest = UUID()
        }
        libraryTimelineSelection.select(id, in: song.id, region: region)
        return true
    }
    public func clickLibraryTimelineEntry(_ id: UUID, region: Bool) {
        guard canControl(), !finishing, let song = current else { return }
        let selection = libraryTimelineSelection
        selection.pendingSeek?.cancel()
        selection.select(id, in: song.id, region: region)
        guard !isPlaying, snapshot.transport.paused != true else { return }
        let session = projectSessionID, songID = song.id
        selection.pendingSeek = Task { [weak self] in
            await Task.yield()
            guard !Task.isCancelled, let self, self.projectSessionID == session,
                  self.current?.id == songID else { return }
            self.selectLibraryTimelineEntry(id, region: region, includesUnified: true)
        }
    }
    public func browseLibraryTimelineEntry(_ id: UUID, region: Bool, commitAfterDelay: Bool = true) {
        guard canControl(), !finishing, !isPlaying, snapshot.transport.paused != true, let song = current else { return }
        let selection = libraryTimelineSelection
        selection.pendingSeek?.cancel()
        selection.pendingSeek = nil
        selection.select(id, in: song.id, region: region)
        if commitAfterDelay { finishLibraryTimelineNavigation(region: region) }
    }

    public func finishLibraryTimelineNavigation(region: Bool) {
        let selection = libraryTimelineSelection
        selection.pendingSeek?.cancel()
        guard let songID = current?.id, let id = selection.state.selected(in: songID, region: region) else {
            selection.pendingSeek = nil
            return
        }
        let projectSession = projectSessionID
        selection.pendingSeek = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 200_000_000) } catch { return }
            guard let self, self.current?.id == songID, self.projectSessionID == projectSession else { return }
            self.selectLibraryTimelineEntry(id, region: region, includesUnified: true)
        }
    }
    public var regionSetlist: RegionSetlist { snapshot.project.regionSetlist ?? RegionSetlist() }
    public var allRegions: [Part] { (current?.parts ?? []).filter { $0.parentRegionID == nil }.sorted { $0.startTime == $1.startTime ? $0.id.uuidString < $1.id.uuidString : $0.startTime < $1.startTime } }
    public var selectedRegionPlaylist: RegionPlaylist? { regionSetlist.playlists.first { $0.id == regionSetlist.selectedId && $0.songId == current?.id } }
    /// Setlist selection is occurrence-based; timeline/audio mutations use the source.
    public func playlistRegionSourceID(_ entry: UUID) -> UUID {
        regionSetlist.playlists.first(where: { $0.songId == current?.id && $0.isDuplicate(entry) })?.regionSourceID(forEntry: entry) ?? entry
    }
    public func isPlaylistDuplicate(_ entry: UUID) -> Bool { playlistRegionSourceID(entry) != entry }
    public func playlistRegion(_ entry: UUID) -> Part? {
        guard var region = current?.parts.first(where: { $0.id == playlistRegionSourceID(entry) }) else { return nil }
        region.id = entry
        return region
    }
    public static let duplicateRegionQueueNotice = "Cannot queue a duplicate of the song that is playing."
    /// Applies to buttons, actions and Remote commands, not only row gestures.
    private func canQueuePlaylistEntry(_ entry: UUID) -> Bool {
        guard isPlaylistDuplicate(entry) else { return true }
        let source = playlistRegionSourceID(entry)
        let transport = snapshot.transport
        let active = current?.parts.first { $0.id == transport.regionId }
        let activeRoot = active?.parentRegionID ?? active?.id
        let subActive = transport.subPlay.playing ? current?.parts.first { $0.id == transport.queuedRegionId } : nil
        let subRoot = subActive?.parentRegionID ?? subActive?.id
        if (transport.playing && source == activeRoot) || source == subRoot {
            message = Self.duplicateRegionQueueNotice; modalNotice = message
            return false
        }
        return true
    }
    public var listedRegions: [Part] {
        guard let list = selectedRegionPlaylist, let song = current else { return allRegions }
        return list.regionIds.compactMap { list.region(forEntry: $0, in: song) }.filter { $0.parentRegionID == nil }
    }
    public func transportTitle(_ mode: TransportTitleMode, regionName: String, setlistOrder: Int) -> String {
        let transport = snapshot.transport
        let missing = "—"
        switch mode {
        case .none:
            return ""
        case .region:
            return regionName
        case .markers, .nextMarker, .nextTimelineRegion:
            return mode.cursorTitle(in: current, transport: transport) ?? missing
        case .queue:
            let region = transport.subPlay.playing ? current?.sectionRegion(at: transport.subPlay.position)
                : current?.parts.first { $0.id == transport.queuedRegionId }
            return region?.displayName ?? missing
        case .nextSetlistRegion:
            let list = selectedRegionPlaylist == nil
                ? SetlistDisplayOrder.sorted(allRegions, mode: setlistOrder, name: \.name, start: \.startTime)
                : listedRegions
            let running = transport.playing || transport.paused == true
            let entry = running ? transport.playlistEntryId : focusedRegion ?? transport.playlistEntryId
            let source = current?.parts.first { $0.id == (running ? transport.regionId : entry.map(playlistRegionSourceID) ?? transport.regionId) }
            let root = source?.parentRegionID ?? source?.id
            let index = list.firstIndex { $0.id == entry } ?? list.firstIndex { playlistRegionSourceID($0.id) == root }
            return list.dropFirst(index.map { $0 + 1 } ?? 0).first?.displayName ?? missing
        }
    }
    @discardableResult public func duplicatePlaylistRegion(_ entry: UUID) -> UUID? {
        guard let playlist = selectedRegionPlaylist, let song = current,
              playlist.region(forEntry: entry, in: song)?.parentRegionID == nil,
              playlist.regionIds.contains(entry) else { return nil }
        var state = regionSetlist
        guard let index = state.playlists.firstIndex(where: { $0.id == playlist.id }),
              let duplicate = state.playlists[index].duplicateRegion(entry), configureRegionSetlist(state) else { return nil }
        return duplicate
    }
    public var listedBlocks: [SetlistBlock] {
        (regionSetlist.blocks ?? []).filter { $0.songId == current?.id && $0.playlistId == selectedRegionPlaylist?.id }
    }
    public var setlistEntries: [SetlistEntry] {
        let blocks = Dictionary(grouping: listedBlocks, by: \.beforeRegionId)
        var entries: [SetlistEntry] = []
        for (index,region) in listedRegions.enumerated() {
            entries += (blocks[region.id] ?? []).map(SetlistEntry.block)
            entries.append(.region(region, number: index + 1))
        }
        entries += (blocks[nil] ?? []).map(SetlistEntry.block)
        return entries
    }
    @discardableResult public func addSetlistBlock(symbol: Bool = true, namePrefix: String = "Bloco") -> UUID? {
        guard let song = current, let playlist = selectedRegionPlaylist else { return nil }
        let color = UInt32.random(in: 80...230) << 16 | UInt32.random(in: 80...230) << 8 | UInt32.random(in: 80...230)
        let selected = listedRegions.first { $0.id == focusedRegion }
        let block = SetlistBlock(id: UUID(), songId: song.id, playlistId: playlist.id,
                                 name: namePrefix + String(format: " %02d", listedBlocks.count + 1), color: color,
                                 beforeRegionId: selected?.id ?? listedRegions.first?.id, symbol: symbol)
        var state = regionSetlist
        // An explicit selection inserts immediately above that song; otherwise start the list.
        state.blocks = selected == nil ? [block] + (state.blocks ?? []) : (state.blocks ?? []) + [block]
        return configureRegionSetlist(state) ? block.id : nil
    }
    public func editSetlistBlock(_ id: UUID, name: String, color: UInt32, symbol: Bool? = nil) {
        var state = regionSetlist
        guard let index = state.blocks?.firstIndex(where: { $0.id == id }) else { return }
        state.blocks?[index].name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        state.blocks?[index].color = color
        if let symbol { state.blocks?[index].symbol = symbol }
        _ = configureRegionSetlist(state)
    }
    public func setBlockSymbols(_ ids: Set<UUID>, enabled: Bool) {
        var state = regionSetlist
        let allowed = Set(listedBlocks.map(\.id)).intersection(ids)
        guard !allowed.isEmpty, var blocks = state.blocks else { return }
        var changed = false
        for index in blocks.indices where allowed.contains(blocks[index].id) {
            if blocks[index].showsSymbol != enabled { blocks[index].symbol = enabled; changed = true }
        }
        guard changed else { return }
        state.blocks = blocks
        _ = configureRegionSetlist(state)
    }
    public func moveSetlistBlock(_ id: UUID, relativeTo target: UUID, after: Bool) {
        let entries = setlistEntries
        guard id != target, listedBlocks.contains(where: { $0.id == id }), let targetIndex = entries.firstIndex(where: { $0.id == target }) else { return }
        let insertion = targetIndex + (after ? 1 : 0)
        let following = entries.dropFirst(insertion).filter { $0.id != id }
        let anchor = following.compactMap { entry -> UUID? in if case .region(let region, _) = entry { return region.id }; return nil }.first
        var state = regionSetlist
        guard var blocks = state.blocks, let source = blocks.firstIndex(where: { $0.id == id }) else { return }
        var block = blocks.remove(at: source); block.beforeRegionId = anchor
        if let nextBlock = following.first, case .block(let next) = nextBlock, let index = blocks.firstIndex(where: { $0.id == next.id }) {
            blocks.insert(block, at: index)
        } else { blocks.append(block) }
        state.blocks = blocks
        _ = configureRegionSetlist(state)
    }
    public func moveSetlistEntries(_ ids: Set<UUID>, relativeTo target: UUID, after: Bool) {
        let entries = setlistEntries
        guard !ids.contains(target), entries.contains(where: { $0.id == target }) else { return }
        let moving = entries.filter { ids.contains($0.id) }
        guard !moving.isEmpty else { return }
        if selectedRegionPlaylist == nil, moving.contains(where: { if case .region = $0 { return true }; return false }) { return }
        var ordered = entries.filter { !ids.contains($0.id) }
        guard let index = ordered.firstIndex(where: { $0.id == target }) else { return }
        ordered.insert(contentsOf: moving, at: index + (after ? 1 : 0))
        guard ordered.map(\.id) != entries.map(\.id) else { return }
        var state = regionSetlist
        if let playlist = selectedRegionPlaylist, let list = state.playlists.firstIndex(where: { $0.id == playlist.id }) {
            state.playlists[list].regionIds = ordered.compactMap { if case .region(let region, _) = $0 { return region.id }; return nil }
        }
        var anchor: UUID?
        var blocks: [SetlistBlock] = []
        for entry in ordered.reversed() {
            switch entry {
            case .region(let region, _): anchor = region.id
            case .block(var block): block.beforeRegionId = anchor; blocks.append(block)
            }
        }
        let visible = Set(listedBlocks.map(\.id))
        state.blocks = (state.blocks ?? []).filter { !visible.contains($0.id) } + blocks.reversed()
        _ = configureRegionSetlist(state)
    }
    public func createRegionPlaylist(name: String, selected: [UUID]) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !selected.isEmpty, let song = current else { return false }
        let available = Set(allRegions.map(\.id))
        var seen = Set<UUID>()
        let ids = selected.filter { available.contains($0) && seen.insert($0).inserted }
        guard !ids.isEmpty else { return false }
        var state = regionSetlist
        let list = RegionPlaylist(id: UUID(), name: name, songId: song.id, regionIds: ids)
        state.playlists.append(list); state.selectedId = list.id
        return configureRegionSetlist(state)
    }
    @discardableResult public func addRegionsToPlaylist(_ id: UUID, selected: [UUID]) -> Bool {
        var state = regionSetlist
        guard let song = current, let index = state.playlists.firstIndex(where: { $0.id == id && $0.songId == song.id }) else { return false }
        let available = Set(allRegions.map(\.id))
        var existing = Set(state.playlists[index].regionIds)
        let additions = selected.filter { available.contains($0) && existing.insert($0).inserted }
        guard !additions.isEmpty else { return false }
        state.playlists[index].regionIds.append(contentsOf: additions)
        return configureRegionSetlist(state)
    }
    @discardableResult public func renameRegionPlaylist(_ id: UUID, name: String) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return false }
        var state = regionSetlist
        guard let index = state.playlists.firstIndex(where: { $0.id == id && $0.songId == current?.id }) else { return false }
        guard state.playlists[index].name != name else { return true }
        state.playlists[index].name = name
        return configureRegionSetlist(state)
    }
    public func cloneRegionPlaylist(_ id: UUID) {
        guard regionSetlist.playlists.contains(where: { $0.id == id && $0.songId == current?.id }) else { return }
        var state = regionSetlist
        guard state.clonePlaylist(id) != nil else { return }
        _ = configureRegionSetlist(state)
    }
    public func deleteRegionPlaylist(_ id: UUID) {
        guard regionSetlist.playlists.contains(where: { $0.id == id && $0.songId == current?.id }) else { return }
        var state = regionSetlist
        guard state.deletePlaylist(id) else { return }
        _ = configureRegionSetlist(state)
    }
    public func selectRegionPlaylist(_ id: UUID?) {
        selectedSetlistBlock = nil
        var state = regionSetlist; state.selectedId = id; _ = configureRegionSetlist(state)
    }
    public func reorderPlaylistRegion(_ region: UUID, relativeTo target: UUID, after: Bool, playlist: UUID) {
        guard selectedRegionPlaylist?.id == playlist, region != target else { return }
        var state = regionSetlist
        guard let index = state.playlists.firstIndex(where: { $0.id == playlist }),
              let sourceIndex = state.playlists[index].regionIds.firstIndex(of: region),
              state.playlists[index].regionIds.contains(target) else { return }
        state.playlists[index].regionIds.remove(at: sourceIndex)
        guard let targetIndex = state.playlists[index].regionIds.firstIndex(of: target) else { return }
        state.playlists[index].regionIds.insert(region, at: targetIndex + (after ? 1 : 0))
        if state != regionSetlist { _ = configureRegionSetlist(state) }
    }
    public func setPrepareWithoutPlayback(_ enabled: Bool) {
        var state = regionSetlist; state.prepareWithoutPlayback = enabled; _ = configureRegionSetlist(state)
    }
    public func setAutoUntilBlockEnd(_ enabled: Bool) {
        guard (regionSetlist.autoUntilBlockEnd == true) != enabled else { return }
        var state = regionSetlist; state.autoUntilBlockEnd = enabled; _ = configureRegionSetlist(state)
    }
    private func clearFinishedSetlistSelection(before: TransportState, after: TransportState) {
        guard let song = snapshot.project.songs.first(where: { $0.id == before.songId }),
              FinishedSetlistSelection.shouldClear(focusedRegion, song: song, playlist: selectedRegionPlaylist,
                                                  before: before, after: after) else { return }
        regionNavigationTask?.cancel(); regionNavigationTask = nil
        focusedRegion = nil
    }
    private func focusPreparedRegion(previous: TransportState) {
        guard previous.playing || previous.paused == true,
              !snapshot.transport.playing, snapshot.transport.paused != true,
              !snapshot.transport.subPlay.playing, let queued = snapshot.transport.regionId,
              previous.queuedRegionId == queued || (regionSetlist.autoAdvance && regionSetlist.autoUntilBlockEnd == true &&
                (previous.regionId != queued || previous.playlistEntryId != snapshot.transport.playlistEntryId)) else { return }
        regionNavigationTask?.cancel(); regionNavigationTask = nil
        // A restored cursor belongs to project opening, not this new selection.
        // Publish an explicit position so Mac and Native reveal the same song.
        restoredCursorPosition = nil
        navigationFocusPosition = snapshot.transport.editPosition ?? snapshot.transport.position
        lastSetlistNavigationID = nil; selectedSetlistBlock = nil
        focusedRegion = snapshot.transport.playlistEntryId ?? previous.queuedPlaylistEntryId ?? queued
        setlistFocusRequest = UUID(); regionFocusRequest = UUID()
    }
    private func focusTimelineRegion(at position: Double, preferredRegion: UUID? = nil, forceReveal: Bool = false) {
        guard let song = current else { return }
        let preferred = preferredRegion.flatMap { id in song.parts.first(where: { $0.id == id && position >= $0.startTime && position < $0.endTime }) }
        guard let active = preferred ?? song.parts.filter({
            $0.parentRegionID == nil && position >= $0.startTime && position < $0.endTime
        }).min(by: { $0.endTime - $0.startTime < $1.endTime - $1.startTime }) else {
            regionNavigationTask?.cancel(); regionNavigationTask = nil
            if focusedRegion != nil { focusedRegion = nil }
            return
        }
        let root = active.parentRegionID ?? active.id
        let region = song.playingSetlistRegion(active.id, position: position, expanded: [root]) ?? active
        var changedPlaylist = false
        if let playlist = selectedRegionPlaylist, !playlist.regionIds.contains(where: { playlist.regionSourceID(forEntry: $0) == root }) {
            var state = regionSetlist; state.selectedId = nil
            guard configureRegionSetlist(state) else { return }
            changedPlaylist = true
        }
        // Cursor gestures only reveal a row; they never seek playback or queue it.
        regionNavigationTask?.cancel(); regionNavigationTask = nil
        let activeEntry = snapshot.transport.playlistEntryId
        let occurrence = activeEntry.flatMap { entry in
            selectedRegionPlaylist?.regionIds.contains(entry) == true && playlistRegionSourceID(entry) == root ? entry : nil
        }
        let selection = occurrence ?? region.id
        guard forceReveal || changedPlaylist || focusedRegion != selection else { return }
        focusedRegion = selection; setlistFocusRequest = UUID()
    }
    public func setSubplayExclusiveTracks(_ ids: Set<UUID>) {
        var state = regionSetlist
        state.subplayExclusiveTrackIDs = current?.tracks.filter { ids.contains($0.id) }.map(\.id) ?? []
        _ = configureRegionSetlist(state)
    }
    public func setAutomaticSubplay(_ enabled: Bool, seconds: Double? = nil, bars: Int? = nil, next: Bool? = nil) {
        var state = regionSetlist; state.automaticSubplay = enabled
        if let seconds, seconds.isFinite {
            state.automaticSubplaySeconds = min(5, max(1, seconds)); state.automaticSubplayBars = nil
        }
        if let bars { state.automaticSubplayBars = min(5, max(1, bars)) }
        if seconds != nil || bars != nil { state.automaticSubplayNext = false }
        if let next { state.automaticSubplayNext = next }
        _ = configureRegionSetlist(state)
    }
    public func toggleRegionAuto() {
        var state = regionSetlist; state.autoAdvance.toggle(); _ = configureRegionSetlist(state)
    }
    public func toggleRegionStop() {
        var state = regionSetlist; state.stopAtRegionEnd = !state.stopsAtRegionEnd; _ = configureRegionSetlist(state)
    }
    public var setlistLiveEnabled: Bool { regionSetlist.liveEnabled == true }
    public private(set) var playedLiveRegionIDs: Set<UUID> = []
    private var setlistLiveTracker = SetlistLivePlaybackTracker()
    public func toggleSetlistLive() {
        // Account for the last active interval before changing the gate.
        if isPlaying { tick() }
        var state = regionSetlist; state.liveEnabled = !setlistLiveEnabled
        if state.liveEnabled != true { state.playedLiveRegionIDs = [] }
        if configureRegionSetlist(state), state.liveEnabled != true {
            // Re-enabling Live starts a new performance, including songs that
            // had only partially reached the ten-second threshold.
            setlistLiveTracker = SetlistLivePlaybackTracker()
        }
    }
    private func recordSetlistLivePlayback(before: TransportState, after: TransportState, elapsed: Double) {
        guard setlistLiveEnabled else { return }
        let marked = playedLiveRegionIDs
        let added = setlistLiveTracker.record(project: snapshot.project, revision: projectRevision,
                                              before: before, after: after, elapsed: elapsed, marked: marked)
        guard !added.isEmpty else { return }
        var state = regionSetlist
        state.playedLiveRegionIDs = marked.union(added).sorted { $0.uuidString < $1.uuidString }
        _ = configureRegionSetlist(state)
    }
    @discardableResult private func configureRegionSetlist(_ state: RegionSetlist) -> Bool {
        guard canControl(), !finishing else { return false }
        do {
            try executor.configureRegionSetlist(state)
            let playback = try executor.playbackSnapshot()
            snapshot.project.regionSetlist = state
            snapshot.transport = playback.transport; snapshot.nextSongId = playback.nextSongId
            recordEdit()
            setlistRevision &+= 1; hasUnsavedChanges = true
            onSetlistEdited()
            return true
        }
        catch { message = error.localizedDescription; return false }
    }
    @Published public private(set) var capacityWarning = ""
    private var capacityWarningTask: Task<Void, Never>?
    private func rejectOverCapacity(at position: Double? = nil, assumingPlayback: Bool = false) -> Bool {
        var candidate = snapshot
        if assumingPlayback && !candidate.transport.playing {
            candidate.transport.playing = true
            candidate.transport.position = candidate.transport.editPosition ?? candidate.transport.position
        }
        if let position {
            candidate.transport.position = position
            if let song = candidate.project.songs.first(where: { $0.id == candidate.transport.songId }) {
                candidate.transport.playbackStartRegionId = song.playbackEntryRegion(at: position)
            }
            candidate.transport.regionId = nil
            candidate.transport.exclusivePlaybackRegionId = nil
        }
        guard PlaybackCapacity.exceeded(candidate) else { return false }
        showCapacityWarning()
        return true
    }
    private func showCapacityWarning() {
        capacityWarning = PlaybackCapacity.notice
        capacityWarningTask?.cancel()
        capacityWarningTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            self?.capacityWarning = ""
        }
    }
    private func reportControlError(_ error: Error) {
        if error.localizedDescription == PlaybackCapacity.notice { showCapacityWarning() }
        else { message = error.localizedDescription }
    }
    @Published public var message = ""
    public var validateAudioOutput: () throws -> Void = {}
    /// A local engine can finish its pending media work before the transport
    /// starts. Remote controllers and already prepared projects return nil.
    public var pendingSubplayPreparation: (ShowSnapshot, UInt64) throws -> Task<Void, Never>? = { _, _ in nil }
    public var pendingSeekPreparation: (ShowSnapshot, UInt64, Double) -> Task<Void, Never>? = { _, _, _ in nil }
    public var cancelDestinationPreparations: () -> Void = {}
    public var advanceMediaPreparationGeneration: () -> Void = {}
    public var pendingAudioPreparation: (ShowSnapshot, UInt64) throws -> Task<Void, Never>? = { _, _ in nil }
    func prepareRecordingPlayback() async throws {
        try validateAudioOutput()
        var pending = snapshot
        let stopped = try executor.playbackSnapshot()
        pending.transport = stopped.transport
        pending.nextSongId = stopped.nextSongId
        if let preparation = try pendingAudioPreparation(pending, audioProjectRevision) {
            await preparation.value
        }
    }
    @Published public private(set) var preparingAudio = false
    private var playbackPreparation: Task<Void, Never>?
    private var playbackPreparationGeneration = UUID()
    private func cancelPendingPlayback() {
        playbackPreparationGeneration = UUID()
        playbackPreparation?.cancel(); playbackPreparation = nil
        cancelDestinationPreparations()
        preparingAudio = false
    }
    @Published public var modalNotice: String?
    @Published public private(set) var lastSavedAt: String?
    public var current: Song? { snapshot.project.songs.first { $0.id == snapshot.transport.songId } }
    public var next: Song? { snapshot.project.songs.first { $0.id == snapshot.nextSongId } }
    public var subCursorVisible: Bool { snapshot.transport.queuedRegionId != nil }
    public struct TrackSelectionRequest: Equatable {
        public let id: UUID
        public let track: UUID
    }
    private let trackReveal = CurrentValueSubject<TrackSelectionRequest?, Never>(nil)
    private let mixerSelection = CurrentValueSubject<Set<UUID>, Never>([])
    public var trackSelectionRequest: TrackSelectionRequest? { trackReveal.value }
    public var mixerTrackSelection: Set<UUID> { mixerSelection.value }
    public var trackRevealChanges: AnyPublisher<TrackSelectionRequest?, Never> { trackReveal.eraseToAnyPublisher() }
    public var mixerTrackSelectionChanges: AnyPublisher<Set<UUID>, Never> { mixerSelection.eraseToAnyPublisher() }

    public func setMixerTrackSelection(_ ids: Set<UUID>, anchor: UUID?) {
        let valid = ids.intersection((current?.tracks ?? []).map(\.id))
        let nextAnchor = anchor.flatMap { valid.contains($0) ? $0 : nil } ?? valid.first
        if mixerTrackSelection == valid {
            reportTrackSelection(nextAnchor)
        } else {
            selectedTrackForActions = nextAnchor
            mixerSelection.send(valid)
            trackSelectionPresentation.objectWillChange.send()
        }
    }

    public func revealSelectedMixerTrack(_ track: UUID) {
        guard mixerTrackSelection.contains(track) else { return }
        setTrackRevealRequest(track)
    }

    private func setTrackRevealRequest(_ track: UUID?) {
        let request = track.map { TrackSelectionRequest(id: UUID(), track: $0) }
        guard trackSelectionRequest != request else { return }
        trackReveal.send(request)
        trackSelectionPresentation.objectWillChange.send()
    }

    @discardableResult public func selectAllMixerTracks() -> Bool {
        let ids = Set((current?.tracks ?? []).map(\.id))
        guard !ids.isEmpty else { return false }
        setMixerTrackSelection(ids, anchor: selectedTrackForActions)
        return true
    }

    public struct SetlistNavigationRequest: Equatable {
        public let id: UUID
        public let direction: Int
    }
    @Published public private(set) var setlistNavigationRequest: SetlistNavigationRequest?
    /// Events are delivered for each MIDI press, without SwiftUI coalescing or replay.
    public let setlistNavigationEvents = PassthroughSubject<SetlistNavigationRequest, Never>()
    @Published public private(set) var splitItemsRequest: UInt64 = 0
    /// Emitted only after a split commits; views select the newly created right halves.
    public let splitItemSelection = PassthroughSubject<Set<UUID>, Never>()
    @Published public private(set) var normalizeItemsRequest: UInt64 = 0
    public struct ItemProcessingRequest: Equatable {
        public let id: UUID
        public let action: DAWAction
    }
    @Published public private(set) var itemProcessingRequest: ItemProcessingRequest?
    @Published public var adjustBPMRegion: UUID?
    @Published public var detectBPMRegion: UUID?
    @Published public var detectBPMRegions: [UUID] = []
    @Published public private(set) var tempoMarkerRequest: UInt64 = 0
    @Published public private(set) var addTrackRequest: UInt64 = 0
    public private(set) var selectedTrackForActions: UUID?
    private var tempoTaps = TapTempo()
    public func reportTrackSelection(_ track: UUID?) {
        guard selectedTrackForActions != track else { return }
        selectedTrackForActions = track
        trackSelectionPresentation.objectWillChange.send()
    }
    @discardableResult public func stepMixerTrack(_ direction: Int, visible tracks: [UUID]) -> UUID? {
        guard !tracks.isEmpty else { return nil }
        let current = selectedTrackForActions.flatMap { tracks.firstIndex(of: $0) }
        let next = current.map { $0 + direction } ?? (direction > 0 ? 0 : tracks.count - 1)
        guard tracks.indices.contains(next) else { return nil }
        let track = tracks[next]
        setMixerTrackSelection([track], anchor: track)
        setTrackRevealRequest(track)
        return track
    }
    public let gridItemSelectionChanges = CurrentValueSubject<Set<UUID>, Never>([])
    public private(set) var gridItemSelection: Set<UUID> = [] {
        didSet {
            if oldValue != gridItemSelection { gridItemSelectionChanges.send(gridItemSelection) }
        }
    }
    public func reportItemSelection(_ ids: Set<UUID>) { gridItemSelection = ids }
    public func clipFXTargets(_ anchor: UUID) -> [UUID] {
        let ids = gridItemSelection.contains(anchor) ? gridItemSelection : [anchor]
        return (current?.tracks ?? []).flatMap { track in
            track.clips.filter { ids.contains($0.id) && (track.kind == .standard || $0.isProjectionMedia) }.map(\.id)
        }
    }

    public func resetTapTempo() { tempoTaps = TapTempo() }
    public var recordingBlocksTapTempo: () -> Bool = { false }
    public func tapTempo(at time: Double = ProcessInfo.processInfo.systemUptime, source: UUID? = nil) {
        guard tempoInputAllowed, !recordingBlocksTapTempo(), canControl(), !finishing else { return }
        if let bpm = tempoTaps.tap(at: time, source: source) { setTempo(bpm) }
    }
    public func actionTrack(number: Int?) -> Track? {
        guard let tracks = current?.tracks else { return nil }
        if let number {
            guard tracks.indices.contains(number - 1), tracks[number - 1].kind == .standard else { return nil }
            return tracks[number - 1]
        }
        return tracks.first { $0.id == selectedTrackForActions && $0.kind == .standard }
    }
    public func performAction(_ action: DAWAction, trackNumber: Int? = nil, midiValue: UInt8? = nil) {
        guard canControl(), !finishing else { return }
        let track = action.needsTrack ? actionTrack(number: trackNumber) : nil
        if action.needsTrack && track == nil { message = "Track unavailable"; return }
        switch action {
        case .saveProject: Task { await save() }
        case .toggleFullscreen: toggleWorkspaceFullscreen()
        case .selectTrack:
            if let track {
                setMixerTrackSelection([track.id], anchor: track.id)
                setTrackRevealRequest(track.id)
            }
        case .muteTrack: send(.mute, target: track?.id)
        case .soloTrack: send(.solo, target: track?.id)
        case .muteMaster: send(.mute)
        case .soloMaster: send(.solo)
        case .volumeMaster:
            if let midiValue { send(.volume, value: MIDIFaderValue.gain(midiValue)) }
        case .volumeTrack:
            if let midiValue { send(.volume, target: track?.id, value: MIDIFaderValue.gain(midiValue)) }
        case .panTrack:
            if let midiValue { send(.pan, target: track?.id, value: DAWActionValue.pan(midiValue)) }
        case .trackVolumeDown, .trackVolumeUp:
            if let track {
                let decibels = 20 * log10(max(0.000001, track.volume))
                let gain = pow(10, min(12, decibels + (action == .trackVolumeUp ? 1 : -1)) / 20)
                send(.volume, target: track.id, value: gain)
            }
        case .trackPanLeft, .trackPanRight:
            if let track {
                send(.pan, target: track.id, value: min(1, max(-1, track.pan + (action == .trackPanRight ? 0.05 : -0.05))))
            }
        case .tempoDown: adjustTempo(-1)
        case .tempoUp: adjustTempo(1)
        case .tapTempo: tapTempo()
        case .play: send(.play)
        case .transportFadeout: triggerTransportFadeout()
        case .stop: send(.stop)
        case .subPlay, .subPlayStop: break
        case .tunerDown, .tunerUp:
            guard tunerInputAllowed, let song = current, let region = pitchRegion else { return }
            let targets = song.pitchTargets(region)
            setRegionPitch(region.id, semitones: min(12, max(-12, region.semitones + (action == .tunerUp ? 1 : -1))), tracks: targets.tracks, groups: targets.groups)
        case .partsUp, .partsDown:
            guard let song = current, let region = song.sectionPlaybackRegion(for: snapshot.transport) else { return }
            let markers = song.sectionMarkers(in: region)
            guard !markers.isEmpty else { return }
            let position = snapshot.transport.playing ? snapshot.transport.position : snapshot.transport.editPosition ?? snapshot.transport.position
            let anchor = snapshot.transport.queuedSectionMarkerId.flatMap { id in markers.firstIndex { $0.id == id } }
                ?? markers.lastIndex { $0.position <= position }
            let index = (anchor ?? (action == .partsDown ? -1 : 0)) + (action == .partsDown ? 1 : -1)
            guard markers.indices.contains(index) else { return }
            send(.queueSection, target: markers[index].id)
        case .parts1, .parts2:
            partsTabSelection.send(.init(secondary: action == .parts2))
            showPartsPanel()
        case .toggleParts: togglePartsPanel()
        case .playStop: send(snapshot.transport.playing ? .stop : .play)
        case .pause: send(snapshot.transport.playing || preparingAudio ? .pause : .play)
        case .repeatPlayback: send(.toggleLoop)
        case .toggleMultiLoopBypass: send(.toggleMultiLoopBypass)
        case .addTrack: addTrackRequest &+= 1
        case .setlistUp, .setlistDown:
            smkNavigation.selectSongs()
            let request = SetlistNavigationRequest(id: UUID(), direction: action == .setlistUp ? -1 : 1)
            setlistNavigationRequest = request
            setlistNavigationEvents.send(request)
        case .toggleAuto: toggleRegionAuto()
        case .ignoreNext: send(.ignoreNext)
        case .cancelSection: send(.cancelSection)
        case .splitItems: splitItemsRequest &+= 1
        case .normalizeItems: normalizeItemsRequest &+= 1
        case .reRenderItems, .unifyAudioItems, .createRegionsFromItems: itemProcessingRequest = .init(id: UUID(), action: action)
        case .createTempoMarker: tempoMarkerRequest &+= 1
        case .insertElasticPoint: insertElasticPoints()
        case .togglePreview: togglePreview()
        case .toggleVideo: toggleVideoWindow()
        case .toggleTeleprompter: toggleTeleprompterWindow()
        case .previousProjectTab: navigateProjectTab(-1)
        case .nextProjectTab: navigateProjectTab(1)
        case .toggleFocus: toggleFocusPanel()
        case .toggleLibrary: toggleLibraryPanel()
        case .toggleSelectedInputMonitor, .toggleSelectedStripFXBypass:
            guard let selected = actionTrack(number: nil) else { message = "Track unavailable"; return }
            if action == .toggleSelectedInputMonitor { setInputMonitoring(selected.id, enabled: selected.inputMonitoring != true) }
            else { toggleStripFXBypass(selected.id) }
        case .toggleSessionFXBypass: toggleStripFXBypass(nil, sessionWide: true)
        case .toggleTracks: toggleTracksPanel()
        case .toggleBarMixer: toggleBarMixerPanel()
        case .toggleSetlist: toggleSetlistPanel()
        case .projectStart, .projectEnd, .nextRegion, .previousRegion, .nextTimelinePoint, .previousTimelinePoint:
            guard let song = current else { return }
            if timelineNavigationCache?.revision != projectRevision || timelineNavigationCache?.song != song.id {
                timelineNavigationCache = (projectRevision, song.id, TimelineNavigationPoints(song: song))
            }
            let position = snapshot.transport.editPosition ?? snapshot.transport.position
            guard let target = timelineNavigationCache?.points.target(for: action, position: position) else { return }
            send(.editSeek, value: target)
            guard abs((snapshot.transport.editPosition ?? snapshot.transport.position) - target) < 0.0000001 else { return }
            navigationFocusPosition = target
            regionFocusRequest = UUID()
        }
    }
    public var isPlaying: Bool { snapshot.transport.playing || snapshot.transport.subPlay.playing }
    public var canExecute: () -> Bool = { true }
    public var onStop: () -> Void = {}
    @Published public var smkNavigation = SMK37Navigation()
    public var smkPartsVisibility: () -> (left: Bool, setlist: Bool) = { (false, false) }
    public var smkRecord: () -> Void = {}
    public var smkPreviewPage: (Int) -> Void = { _ in }
    public let smkTrackScroll = PassthroughSubject<Int, Never>()
    public var smkListFeedback: (Int, [String]) -> Void = { _, _ in }
    public var smkFeedback: (String, UInt32) -> Void = { _, _ in }
    public func performSMKAction(_ action: SMK37Action) {
        guard canExecute() else { return }
        switch action {
        case .padBusVolume(let value):
            guard let track = current?.tracks.first(where: { $0.role.rawValue == "vinhetas" }) else { return }
            send(.volume, target: track.id, value: SMK37Protocol.padBusGain(value))
        case .record: smkRecord()
        case .preview: togglePreview()
        case .previewPage(let step): smkPreviewPage(step)
        case .playlist(let step):
            let lists = regionSetlist.playlists.filter { $0.songId == current?.id }
            guard !lists.isEmpty, step != 0 else { return }
            let anchor = lists.firstIndex { $0.id == selectedRegionPlaylist?.id }
            let index = anchor.map { (($0 + step) % lists.count + lists.count) % lists.count } ?? (step > 0 ? 0 : lists.count - 1)
            selectRegionPlaylist(lists[index].id)
            if selectedRegionPlaylist?.id == lists[index].id { smkFeedback(lists[index].name, 0x409cff) }
        case .fadeout(let active):
            guard snapshot.transport.playing else { return }
            if active { if !transportFadeout.active { triggerTransportFadeout(explicit: true) } }
            else if transportFadeout.active {
                cancelTransportFadeout(); smkFeedback("FADE OUT CANCELADO", 0xffb347)
            }
        case .scrollTracks(let direction): smkTrackScroll.send(direction)
        case .playStop: performAction(.playStop)
        case .pause: send(.pause)
        case .repeatLoop: performAction(.repeatPlayback)
        case .auto: toggleRegionAuto()
        case .songs(let direction):
            smkNavigation.selectSongs()
            performAction(direction < 0 ? .setlistUp : .setlistDown)
        case .currentParts(let direction): navigateSMKParts(queued: false, direction: direction)
        case .queuedParts(let direction): navigateSMKParts(queued: true, direction: direction)
        case .confirm:
            switch smkNavigation.focus {
            case .songs: _ = activateSetlistSelection()
            case .parts(_, _, let marker):
                guard current?.parts.contains(where: { $0.id == marker }) == true ||
                    current?.markers?.contains(where: { $0.id == marker }) == true else { return }
                send(.queueSection, target: marker)
            }
        }
    }
    public func navigateSMKParts(queued: Bool, direction: Int) {
        guard let song = current else { return }
        let transport = snapshot.transport
        let region: Part?
        if queued {
            region = transport.subPlay.playing ? song.sectionRegion(at: transport.subPlay.position) :
                song.parts.first { $0.id == transport.queuedRegionId }
        } else {
            region = transport.playing ? song.sectionPlaybackRegion(for: transport) :
                song.parts.first { $0.id == focusedRegion.map(playlistRegionSourceID) } ?? song.sectionRegion(at: transport.editPosition ?? transport.position)
        }
        guard let region else { return }
        let markers = [TimelineMarker(id: region.id, name: "INÍCIO", position: region.startTime, color: 0x409cff, section: true)] + song.sectionMarkers(in: region)
        let visible = smkPartsVisibility()
        guard let selected = smkNavigation.move(queued: queued, direction: direction,
            leftOpen: visible.left, setlistOpen: visible.setlist, markers: markers.map(\.id)),
            case let .parts(panel, _, _) = smkNavigation.focus else { return }
        partsTabSelection.send(.init(secondary: queued, panel: panel))
        if let index = markers.firstIndex(where: { $0.id == selected }) { smkListFeedback(queued ? 3 : 2, SMK37Protocol.window(markers.map(\.name), selected: index)) }
    }
    public var togglePreview: () -> Void = {}
    public var toggleVideoWindow: () -> Void = {}
    public var toggleWorkspaceFullscreen: () -> Void = {}
    public var toggleTeleprompterWindow: () -> Void = {}
    public var navigateProjectTab: (Int) -> Void = { _ in }
    public var toggleFocusPanel: () -> Void = {}
    public var toggleLibraryPanel: () -> Void = {}
    public var toggleTracksPanel: () -> Void = {}
    public var showTrackFocus: (UUID?) -> Void = { _ in }
    public var toggleBarMixerPanel: () -> Void = {}
    public var toggleSetlistPanel: () -> Void = {}
    public var togglePartsPanel: () -> Void = {}
    public var showPartsPanel: () -> Void = {}
    // Retain the last request so a panel opened by the action receives it too.
    // Repeated requests still publish, even after the user changes tabs by hand.
    public let partsTabSelection = CurrentValueSubject<PartsTabSelectionRequest?, Never>(nil)
    public var onSetlistEdited: () -> Void = {}
    public var audioUpdate: (ShowSnapshot, UInt64) -> Void = { _, _ in }
    public var audioAutomationOverride: (UUID?, UUID, Double?) -> Void = { _, _, _ in }
    private var automationRecording: [UUID: TrackAutomation] = [:]
    private var automationRecordingSequence: UInt64 = 0
    private var automationTouched: [UUID: [UUID: Double]] = [:]
    private var automationLastWritten: [UUID: Double] = [:]
    private var automationRecordingPlan: [(UUID, TrackAutomation)] = []
    private var automationRecordingRevision: UInt64?
    public var audioFX: (UUID?, NativeFXSettings) -> Void = { _, _ in }
    public var audioClipFX: (UUID, NativeFXSettings) -> Void = { _, _ in }
    public var audioClipFXBypass: (UUID, Bool) -> Void = { _, _ in }
    private var clipFXDefaults: [UUID: NativeFXSettings] = [:]
    public private(set) var mixerPlaybackRevision: UInt64 = 0
    private var applyingLoopMixer = false
    private var loopMixerChanged = false
    private var loopMixerProject: Project?
    private struct LoopMixerBase { var volume: Double; var mute: Bool; var solo: Bool }
    private var loopMixerBase: [UUID: LoopMixerBase] = [:]
    private var loopMixerID: UUID?
    private var loopGainPlan = MultiLoopGainPlan()
    private var loopGainPlanKey: (project: UUID, song: UUID?, revision: UInt64, rules: [MultiLoopTrack])?
    private var loopMixerTrackLocations: [UUID: (song: Int, track: Int)] = [:]
    private var loopMixerTrackLocationsKey: (project: UUID, revision: UInt64)?
    #if DEBUG
    // Deterministic scalability checks without timing noise or release overhead.
    private(set) var loopMixerLookupWork = (indexedTracks: 0, lookups: 0)
    #endif
    private func resetLoopMixer() {
        multiLoopFaders.reset()
        loopMixerBase.removeAll(); loopMixerID = nil
        loopGainPlan = MultiLoopGainPlan(); loopGainPlanKey = nil
        loopMixerTrackLocations.removeAll(); loopMixerTrackLocationsKey = nil
    }
    private func applyLoopMixer() {
        guard !applyingLoopMixer else { return }
        let loop = snapshot.transport.multiLoop
        guard loop != nil || loopMixerID != nil || !loopMixerBase.isEmpty else { return }
        if loopMixerTrackLocationsKey?.project != snapshot.project.id || loopMixerTrackLocationsKey?.revision != projectRevision {
            loopMixerTrackLocations.removeAll(keepingCapacity: true)
            for (song, row) in snapshot.project.songs.enumerated() {
                for (track, value) in row.tracks.enumerated() {
                    loopMixerTrackLocations[value.id] = (song, track)
                    #if DEBUG
                    loopMixerLookupWork.indexedTracks += 1
                    #endif
                }
            }
            loopMixerTrackLocationsKey = (snapshot.project.id, projectRevision)
        }
        let previousLegacyTargets = loopGainPlan.legacyVolumeTargets
        let loopRules = loop?.tracks ?? []
        if loopGainPlanKey?.project != snapshot.project.id || loopGainPlanKey?.song != snapshot.transport.songId ||
            loopGainPlanKey?.revision != projectRevision || loopGainPlanKey?.rules != loopRules {
            loopGainPlan = MultiLoopGainPlan(loop: loop, tracks: current?.tracks ?? [])
            loopGainPlanKey = (snapshot.project.id, snapshot.transport.songId, projectRevision, loopRules)
        }
        multiLoopFaders.update(project: snapshot.project.id, amount: loop?.amount ?? 0,
            targets: Dictionary(uniqueKeysWithValues: loopGainPlan.internalRules.map {
                ($0.key == MultiLoopTrack.masterID ? nil : $0.key, $0.value.gain)
            }))
        applyingLoopMixer = true
        loopMixerChanged = false
        loopMixerProject = snapshot.project
        // M/S remains visible and uses ordinary mixer commands. Gain envelopes
        // run in the audio engine; only conflicting linked rules move faders.
        defer {
            let project = loopMixerProject
            loopMixerProject = nil; applyingLoopMixer = false
            if loopMixerChanged, let project { snapshot.project = project }
        }
        let rules = Dictionary(uniqueKeysWithValues: (loop?.tracks ?? []).map { ($0.id, $0) })
        func values(_ id: UUID) -> LoopMixerBase? {
            let project = loopMixerProject ?? snapshot.project
            if id == MultiLoopTrack.masterID {
                return LoopMixerBase(volume: project.masterVolume ?? 1, mute: project.masterMute ?? false, solo: project.masterSolo ?? false)
            }
            #if DEBUG
            loopMixerLookupWork.lookups += 1
            #endif
            guard let location = loopMixerTrackLocations[id] else { return nil }
            // Cache positions, never scalar values: earlier M/S or linked edits
            // in this same frame must be visible to the following rule.
            let track = project.songs[location.song].tracks[location.track]
            return LoopMixerBase(volume: track.volume, mute: track.mute, solo: track.solo)
        }
        func apply(_ id: UUID, _ value: LoopMixerBase, volume: Bool) {
            guard let now = values(id) else { return }
            let target: UUID? = id == MultiLoopTrack.masterID ? nil : id
            if volume && abs(now.volume - value.volume) > 0.000001 { sendMixer(.volume, target: target, value: value.volume) }
            if now.mute != value.mute { sendMixer(.mute, target: target, value: 0) }
            if now.solo != value.solo { sendMixer(.solo, target: target, value: 0) }
        }
        if loop?.id != loopMixerID {
            for (id, base) in loopMixerBase { apply(id, base, volume: previousLegacyTargets.contains(id)) }
            loopMixerBase.removeAll(); loopMixerID = loop?.id
        } else {
            for id in previousLegacyTargets.subtracting(loopGainPlan.legacyVolumeTargets) {
                if let base = loopMixerBase[id], let now = values(id), abs(now.volume - base.volume) > 0.000001 {
                    sendMixer(.volume, target: id == MultiLoopTrack.masterID ? nil : id, value: base.volume)
                }
            }
        }
        for id in Set(loopMixerBase.keys).union(rules.keys) {
            guard var base = loopMixerBase[id] ?? values(id) else { continue }
            // Internal envelopes leave the manual fader untouched, so edits
            // made through any gesture remain the base if this rule later
            // switches to the legacy linked-fader path.
            if !previousLegacyTargets.contains(id), let now = values(id) { base.volume = now.volume }
            if rules[id] != nil { loopMixerBase[id] = base }
            let rule = rules[id]
            let desired = LoopMixerBase(volume: loop?.gain(base.volume, rule: rule) ?? base.volume,
                mute: base.mute || (loop?.gates == true && rule?.mute == true),
                solo: base.solo || (loop?.gates == true && rule?.solo == true))
            apply(id, desired, volume: loopGainPlan.legacyVolumeTargets.contains(id))
            if rule == nil { loopMixerBase[id] = nil }
        }
    }
    private var effectRevision: UInt64 = 0
    private var pendingFXEdit = false
    public private(set) var setlistRevision: UInt64 = 0
    public var audioItemChannelMode: (UUID, Int) -> Void = { _, _ in }
    public var audioItemNormalization: (UUID, Double) -> Void = { _, _ in }
    public var audioItemWaveLFO: (UUID, WaveLFOEnvelope) -> Void = { _, _ in }
    public func editWaveLFO(_ id: UUID, envelope: WaveLFOEnvelope, finished: Bool) {
        guard canControl(), !finishing else { return }
        if finished {
            var settings = clipFXSettings(id)
            guard settings.activeWaveLFO != nil else { return }
            settings.waveLFO = envelope
            updateClipFX(id, effect: NativeFXSettings.waveLFOName, settings: settings)
            commitFX()
        } else {
            audioItemWaveLFO(id, envelope)
        }
    }
    public var audioItemFade: (UUID, Bool, Double) -> Void = { _, _, _ in }
    public var audioItemFadeShape: (UUID, Bool, Double, Double) -> Void = { _, _, _, _ in }
    public var audioItemPhase: (UUID, Bool) -> Void = { _, _ in }
    public var audioItemPan: (UUID, Double) -> Void = { _, _ in }
    public var audioItemGain: (UUID, Double) -> Void = { _, _ in }
    public var itemSourceInfo: (AudioFile) -> (url: URL, duration: Double?)? = { _ in nil }
    private var pendingItemResizes: [UUID: UUID] = [:]
    public var audioVolume: (UUID?, Double) -> Void = { _, _ in }
    public var audioMasterPan: (Double) -> Void = { _ in }
    public var audioPan: (UUID, Double) -> Void = { _, _ in }
    public var audioMute: (UUID?, Bool) -> Void = { _, _ in }
    public var audioSolo: (UUID, Bool) -> Void = { _, _ in }
    public var audioPhase: (UUID?, Bool) -> Void = { _,_ in }
    public var audioMasterMono: (Bool) -> Void = { _ in }
    public var audioMasterSolo: (Bool) -> Void = { _ in }
    public var audioClipMute: (UUID, Bool) -> Void = { _, _ in }
    public var prepareForSave: () throws -> Void = {}
    /// Snapshot live plugin state before an undoable chain mutation.
    public var prepareForFXChange: (UUID?, UUID?, [String]) throws -> Void = { _, _, _ in }
    public var audioRouting: ([UUID: TrackRouting]) -> Void = { _ in }
    public var audioSendGain: (TrackConnection, Double) -> Void = { _, _ in }
    public var audioMatrixPatch: (([UUID: TrackRouting], [UUID: [OutputPatch]], [OutputPatch]?) -> Void)?
    public var audioPatches: (UUID?, [OutputPatch]) -> Void = { _, _ in }
    public var audioPatch: (UUID?, OutputPatch, Int) -> Void = { _, _, _ in }
    public var audioMIDIChannel: (UUID, Int) -> Void = { _, _ in }
    public var preferredInstrumentMIDIInput: () -> Int? = { nil }
    public var audioMIDIInput: (UUID, Int) -> Void = { _, _ in }
    private let executor: any CommandExecutor, persistence: any ProjectPersistence
    private let cursorMemory: ProjectCursorMemory?
    private let globalDefaults: UserDefaults?
    public static let multiLoopBypassDefaultsKey = "catlive.multiLoopsBypassed"
    private func restoreGlobalBypass() throws {
        guard let globalDefaults else { return }
        let requested = globalDefaults.bool(forKey: Self.multiLoopBypassDefaultsKey)
        if (snapshot.transport.multiLoopsBypassed == true) != requested {
            try executor.executeAutomation(.toggleMultiLoopBypass, target: nil, value: 0)
            snapshot.transport = try executor.playbackSnapshot().transport
        }
    }
    private var timer: Timer?, lastTime: Double
    private let playbackClock: () -> Double
    @Published public private(set) var hasUnsavedChanges = false
    private var lastSavedCursor: SavedProjectCursor?
    private var editingCursor: SavedProjectCursor? {
        guard let songID = snapshot.transport.songId else { return nil }
        return SavedProjectCursor(songID: songID, position: snapshot.transport.editPosition ?? snapshot.transport.position)
    }
    /// Navigation enables an explicit Save without making closing require a content-save prompt.
    public var needsSave: Bool { hasUnsavedChanges || editingCursor != lastSavedCursor }
    @Published public private(set) var saving = false
    public private(set) var projectRevision: UInt64 = 0 {
        didSet {
            if itemGainPreview.value?.committedRevision != nil { itemGainPreview.send(nil) }
        }
    }
    // Row height and mixer gain/pan are saved edits. The timeline keeps its
    // media, labels and lane membership while the relevant controls update.
    private var preservedTimelineEdit: (revision: UInt64, content: UInt64)?
    public var timelineContentRevision: UInt64 {
        if let preservedTimelineEdit, preservedTimelineEdit.revision == projectRevision { return preservedTimelineEdit.content }
        return projectRevision
    }
    /// Opening another saved copy may retain every model UUID. Async work is
    /// scoped to this loaded session, not just to the document's persistent ID.
    public private(set) var projectSessionID = UUID()
    private var audioProjectRevision: UInt64 = 0
    private var finishing = false
    private var history: ProjectEditHistory?
    @Published public private(set) var canUndo = false
    @Published public private(set) var canRedo = false
    public private(set) var knownMediaPaths = Set<String>()
    public var onProjectEdited: () -> Void = {}
    public func discardClosedHistory() { resetHistory() }
    public func undo() { restoreEdit(redo: false) }
    public func redo() { restoreEdit(redo: true) }
    private func recordEdit(preservingMediaStorage: Bool = false, knownChanged: Bool = false, editsTuner: Bool = false) {
        history?.record(snapshot.project, preservingMediaStorage: preservingMediaStorage, knownChanged: knownChanged, editsTuner: editsTuner)
        canUndo = history?.canUndo == true; canRedo = history?.canRedo == true
        if !preservingMediaStorage { knownMediaPaths.formUnion(snapshot.project.mediaPaths) }
    }
    private func resetHistory() {
        discardAutomationRecording()
        pendingFXEdit = false
        clipFXDefaults.removeAll(keepingCapacity: true)
        history = ProjectEditHistory(snapshot.project); canUndo = false; canRedo = false
        knownMediaPaths = snapshot.project.mediaPaths
    }
    private func restoreEdit(redo: Bool) {
        if pendingFXEdit { commitFX() }
        guard canControl(), !finishing, var next = history else { return }
        guard let project = redo ? next.redo(allowsTuner: tunerInputAllowed) : next.undo(allowsTuner: tunerInputAllowed) else { return }
        do {
            tick(); try executor.applyProjectEdit(project)
            snapshot = try executor.snapshot(); history = next
            canUndo = next.canUndo; canRedo = next.canRedo
            projectRevision &+= 1; hasUnsavedChanges = true
            audioProjectRevision &+= 1
            if let focusedRegion, playlistRegion(focusedRegion) == nil { self.focusedRegion = nil }
            onProjectEdited(); audioUpdate(snapshot, audioProjectRevision)
        } catch { message = error.localizedDescription }
    }
    public func setResolume(_ settings: ResolumeSettings) {
        do { try settings.validate(); editProject { $0.resolume = settings } }
        catch { message = error.localizedDescription }
    }
    public func setGrandMA2(_ map: GrandMA2Map, connection: ResolumeSettings) {
        do {
            try connection.validate(); try map.plan.settings.validate()
            editProject { $0.windowsLighting = map.persisted; $0.resolume = connection }
        } catch { message = error.localizedDescription }
    }
    public func setReductionDraft(_ draft: PortableProjectJSON) {
        guard canControl(), !finishing, snapshot.project.reductionDraft != draft else { return }
        var project = snapshot.project; project.reductionDraft = draft
        do {
            try executor.applyProjectEdit(project)
            snapshot = try executor.snapshot()
            projectRevision &+= 1; hasUnsavedChanges = true
            onProjectEdited()
        } catch { message = error.localizedDescription }
    }
    @discardableResult private func editProject(trackStructure: Bool = false, refreshAudio: Bool = true, _ edit: (inout Project) -> Void) -> Bool {
        guard canControl(), !finishing else { return false }
        var project = snapshot.project; edit(&project)
        guard project != snapshot.project else { return true }
        do {
            tick()
            if trackStructure { try executor.applyTrackStructureEdit(project, previous: snapshot.project) }
            else { try executor.applyProjectEdit(project) }
            snapshot = try executor.snapshot(); markChanged(refreshAudio: refreshAudio); onProjectEdited()
            return true
        } catch { message = error.localizedDescription; return false }
    }
    func commitItemFreeze(_ updated: Song, original: Song) -> Bool {
        guard canControl(), current == original,
              let i = snapshot.project.songs.firstIndex(where: { $0.id == original.id }) else { return false }
        return editProject(trackStructure: true) { $0.songs[i] = updated }
    }

    func commitTrackFreeze(projectID: UUID, original: Song, track: Track, rendered: AudioClip?) -> Bool {
        guard snapshot.project.id == projectID, let song = current, song.id == original.id,
              let songIndex = snapshot.project.songs.firstIndex(where: { $0.id == song.id }),
              let index = song.tracks.firstIndex(where: { $0.id == track.id }),
              !song.tracks.contains(where: { $0.parentTrackID == track.id }) else { return false }
        let currentTrack = song.tracks[index]
        guard currentTrack.supportsMixerComponents, currentTrack.freezeSource == track.freezeSource else { return false }
        if rendered != nil {
            guard track.freezeSource == nil, currentTrack.clips == track.clips, currentTrack.fx == track.fx,
                  currentTrack.audioFile == track.audioFile, currentTrack.automation == track.automation,
                  song.parts == original.parts, song.markers == original.markers, song.bpm == original.bpm else { return false }
        } else if track.freezeSource == nil { return false }
        return editProject { project in
            if let rendered { project.songs[songIndex].tracks[index].installFreeze(rendered) }
            else { project.songs[songIndex].tracks[index].unfreeze() }
        }
    }

    func commitRegionBPM(_ song: Song, original: Song, projectID: UUID, mapTime: (Double) -> Double) -> Bool {
        guard snapshot.project.id == projectID, current == original, tunerInputAllowed,
              let index = snapshot.project.songs.firstIndex(where: { $0.id == song.id }) else { return false }
        let cursor = snapshot.transport.editPosition ?? snapshot.transport.position
        let applied = editProject { project in
            project.songs[index] = song
            project.masterAutomation?.mapTimelineTimes(mapTime)
            if let saved = project.savedCursor, saved.songID == song.id {
                project.savedCursor = SavedProjectCursor(songID: song.id, position: mapTime(saved.position))
            }
        }
        if applied { send(.editSeek, value: mapTime(cursor)) }
        return applied
    }
    func replaceTimelineAudio(_ replacements: [String: AudioFile]) -> Bool {
        editProject { project in
            for si in project.songs.indices {
                for ti in project.songs[si].tracks.indices {
                    var track = project.songs[si].tracks[ti]
                    let replacement = track.audioFile.flatMap { replacements[$0.path] }
                    if let replacement { track.audioFile = replacement }
                    for ci in track.clips.indices {
                        if let file = track.clips[ci].audioFile {
                            guard let converted = replacements[file.path] else { continue }
                            track.clips[ci].audioFile = converted
                        } else if replacement == nil { continue }
                        track.clips[ci].waveform = []
                        track.clips[ci].waveformChannels = nil
                    }
                    project.songs[si].tracks[ti] = track
                }
            }
        }
    }
    @discardableResult public func replaceRenderedItem(_ rendered: AudioClip, original: AudioClip, track: UUID, project: UUID) -> Bool {
        guard canControl(), !finishing, snapshot.project.id == project else { return false }
        for song in snapshot.project.songs.indices {
            guard let channel = snapshot.project.songs[song].tracks.firstIndex(where: { $0.id == track }),
                  let item = snapshot.project.songs[song].tracks[channel].clips.firstIndex(where: { $0.id == original.id }),
                  snapshot.project.songs[song].tracks[channel].clips[item] == original else { continue }
            do {
                var rendered = rendered
                rendered.regionOwnerID = rendered.startTime == original.startTime ? original.regionOwnerID : snapshot.project.songs[song].regionOwner(at: rendered.startTime)
                if original.isProjectionMedia && snapshot.project.songs[song].tracks[channel].kind != .standard {
                    var next = snapshot.project
                    next.songs[song].tracks[channel].clips.remove(at: item)
                    var audioTrack = Track(id: UUID(), name: rendered.name, role: .other, color: next.songs[song].tracks[channel].color)
                    audioTrack.clips = [rendered]
                    next.songs[song].tracks.insert(audioTrack, at: channel + 1)
                    next.orderSpecialTracks()
                    try executor.applyProjectEdit(next)
                    snapshot = try executor.snapshot()
                    markChanged(); onProjectEdited(); return true
                }
                try executor.replaceAudioClip(rendered, track: track)
                snapshot.project.songs[song].tracks[channel].clips[item] = rendered
                markChanged(); onProjectEdited(); return true
            } catch { message = error.localizedDescription; return false }
        }
        message = "The audio item changed during Re-render."; return false
    }
    func insertConvertedImageVideo(_ rendered: AudioClip, from items: [VideoItemSelection], region: Part? = nil,
                                   project projectID: UUID, song songID: UUID) throws {
        guard canControl(), !finishing, snapshot.project.id == projectID, current?.id == songID,
              let songIndex = snapshot.project.songs.firstIndex(where: { $0.id == songID }) else {
            throw ProjectError.invalid("The destination project is no longer active.")
        }
        tick()
        let song = snapshot.project.songs[songIndex]
        let changed = ProjectError.invalid("The selected images changed during conversion.")
        guard let sourceID = items.first?.track.id,
              let index = song.tracks.firstIndex(where: { $0.id == sourceID }) else { throw changed }
        let source = song.tracks[index]
        if let region {
            guard let current = song.parts.first(where: { $0.id == region.id }),
                  current.startTime == region.startTime, current.endTime == region.endTime,
                  song.regionImageItems(current).elementsEqual(items, by: { $0.track.id == $1.track.id && $0.clip == $1.clip }) else { throw changed }
        } else {
            let selected = Set(items.map(\.clip.id))
            guard items.count >= 2, selected.count == items.count,
                  items.allSatisfy({ $0.track.id == sourceID && $0.clip.isImage }),
                  source.clips.filter({ selected.contains($0.id) }) == items.map(\.clip) else { throw changed }
        }
        var track = Track(id: UUID(), name: "imagens to video", role: .other, color: source.color)
        // Inserting immediately below a folder makes this its first child.
        let nextIndex = index + 1
        let hasChildren = nextIndex < song.tracks.count && song.tracks[nextIndex].parentTrackID == sourceID
        track.parentTrackID = hasChildren ? sourceID : source.parentTrackID
        var names = GridItemNames(song.tracks)
        var video = rendered
        video.name = names.allocate(video.name)
        track.clips = [video]

        var project = snapshot.project
        project.songs[songIndex].tracks.insert(track, at: nextIndex)
        try executor.applyTrackStructureEdit(project, previous: snapshot.project)
        snapshot.project = project
        markChanged()
        onProjectEdited()
    }

    @discardableResult public func replaceGluedItems(_ replacements: [GluedItemReplacement], project: UUID, song: UUID) -> Bool {
        guard canControl(), !finishing, snapshot.project.id == project, current?.id == song, !replacements.isEmpty,
              Set(replacements.map(\.track)).count == replacements.count,
              let index = snapshot.project.songs.firstIndex(where: { $0.id == song }) else { return false }
        var next = snapshot.project
        for replacement in replacements {
            guard let channel = next.songs[index].tracks.firstIndex(where: { $0.id == replacement.track }),
                  !replacement.originals.isEmpty,
                  next.songs[index].tracks[channel].kind == .standard || (replacement.rendered.isProjectionMedia && replacement.originals.allSatisfy(\.isImage)),
                  Set(replacement.originals.map(\.id)).count == replacement.originals.count,
                  replacement.originals.allSatisfy({ original in next.songs[index].tracks[channel].clips.contains(original) }) else {
                message = "The selected items changed while unifying."; return false
            }
            let ids = Set(replacement.originals.map(\.id))
            next.songs[index].tracks[channel].clips.removeAll { ids.contains($0.id) }
            next.songs[index].tracks[channel].clips.append(replacement.rendered)
            next.songs[index].tracks[channel].clips.sort { $0.startTime < $1.startTime }
        }
        do {
            try next.validate()
            tick(); try executor.applyProjectEdit(next)
            snapshot = try executor.snapshot(); markChanged(); onProjectEdited(); message = ""
            return true
        } catch { message = error.localizedDescription; return false }
    }
    public func setItemFadeControls(_ ids: Set<UUID>, enabled: Bool) {
        guard !ids.isEmpty, let songID = current?.id else { return }
        var changes: [AudioClip] = []
        if editProject(refreshAudio: false, { project in
            guard let song = project.songs.firstIndex(where: { $0.id == songID }) else { return }
            for trackIndex in project.songs[song].tracks.indices {
                var track = project.songs[song].tracks[trackIndex]
                for index in track.clips.indices where ids.contains(track.clips[index].id) {
                    let original = track.clips[index]
                    guard original.supportsFades(on: track) else { continue }
                    track.clips[index].setFadeControlsEnabled(enabled)
                    if track.clips[index] != original { changes.append(track.clips[index]) }
                }
                project.songs[song].tracks[trackIndex] = track
            }
        }) {
            for clip in changes {
                audioItemFade(clip.id, true, clip.fadeIn ?? 0)
                audioItemFade(clip.id, false, clip.fadeOut ?? 0)
            }
        }
    }

    public func previewItemFade(_ id: UUID, fadeIn: Bool, seconds: Double) {
        guard seconds.isFinite, seconds >= 0 else { return }
        audioItemFade(id, fadeIn, seconds)
    }
    public func setItemFade(_ id: UUID, fadeIn: Bool, seconds: Double) {
        guard canControl(), !finishing, seconds.isFinite, seconds >= 0 else { return }
        for song in snapshot.project.songs.indices {
            for track in snapshot.project.songs[song].tracks.indices {
                guard let index = snapshot.project.songs[song].tracks[track].clips.firstIndex(where: { $0.id == id }) else { continue }
                let clip = snapshot.project.songs[song].tracks[track].clips[index]
                guard snapshot.project.songs[song].tracks[track].kind == .standard || clip.isProjectionMedia else { return }
                let value = min(clip.duration, seconds)
                let previous = (fadeIn ? clip.fadeIn : clip.fadeOut) ?? 0
                guard previous != value else { return }
                do {
                    try executor.execute(fadeIn ? .clipFadeIn : .clipFadeOut, target: id, value: value)
                    var updated = clip
                    if updated.showsFadeHandles || value > 0 { updated.fadeControlsEnabled = true }
                    if fadeIn { updated.fadeIn = value == 0 ? nil : value }
                    else { updated.fadeOut = value == 0 ? nil : value }
                    snapshot.project.songs[song].tracks[track].clips[index] = updated
                    audioItemFade(id, fadeIn, value)
                    markChanged(refreshAudio: false)
                } catch { audioItemFade(id, fadeIn, previous); message = error.localizedDescription }
                return
            }
        }
    }
    public func changeItemFadeShape(_ id: UUID, fadeIn: Bool, sCurve: Bool, value: Double, ended: Bool) {
        guard canControl(), !finishing, value.isFinite else { return }
        for song in snapshot.project.songs.indices {
            for track in snapshot.project.songs[song].tracks.indices {
                guard let index = snapshot.project.songs[song].tracks[track].clips.firstIndex(where: { $0.id == id }) else { continue }
                let clip = snapshot.project.songs[song].tracks[track].clips[index]
                guard snapshot.project.songs[song].tracks[track].kind == .standard || clip.isProjectionMedia else { return }
                let original = clip.fadeCurve(fadeIn)
                var next = original
                if sCurve { next.sCurve = min(1, max(-1, value)) } else { next.curvature = min(1, max(-1, value)) }
                if ended {
                    guard original != next else { audioItemFadeShape(id, fadeIn, original.curvature, original.sCurve); return }
                    do {
                        let command: ShowCommand = fadeIn ? (sCurve ? .clipFadeInSCurve : .clipFadeInCurve) : (sCurve ? .clipFadeOutSCurve : .clipFadeOutCurve)
                        try executor.execute(command, target: id, value: sCurve ? next.sCurve : next.curvature)
                        if fadeIn {
                            snapshot.project.songs[song].tracks[track].clips[index].fadeInCurve = next.curvature
                            snapshot.project.songs[song].tracks[track].clips[index].fadeInSCurve = next.sCurve
                        } else {
                            snapshot.project.songs[song].tracks[track].clips[index].fadeOutCurve = next.curvature
                            snapshot.project.songs[song].tracks[track].clips[index].fadeOutSCurve = next.sCurve
                        }
                        markChanged(refreshAudio: false)
                    } catch { audioItemFadeShape(id, fadeIn, original.curvature, original.sCurve); message = error.localizedDescription; return }
                }
                audioItemFadeShape(id, fadeIn, next.curvature, next.sCurve)
                return
            }
        }
    }
    public func setItemPitch(_ id: UUID, semitones: Double) {
        guard tunerInputAllowed, canControl(), !finishing, (-12...12).contains(semitones) else { return }
        for song in snapshot.project.songs.indices {
            for track in snapshot.project.songs[song].tracks.indices {
                let owner = snapshot.project.songs[song].tracks[track]
                guard let item = owner.clips.firstIndex(where: { $0.id == id && $0.midi == nil && $0.hasEditableAudio(on: owner) }) else { continue }
                guard (snapshot.project.songs[song].tracks[track].clips[item].pitchSemitones ?? 0) != semitones else { return }
                do {
                    try executor.execute(.clipPitch, target: id, value: Double(semitones))
                    snapshot.project.songs[song].tracks[track].clips[item].pitchSemitones = semitones == 0 ? nil : semitones
                    markChanged(editsTuner: true)
                } catch { message = error.localizedDescription }
                return
            }
        }
    }
    /// Apply one common semitone delta; stop at the first item's range limit
    /// so existing intervals between the selected items remain unchanged.
    public func adjustItemPitch(_ ids: Set<UUID>, by requested: Double) {
        guard tunerInputAllowed, canControl(), !finishing, requested.isFinite else { return }
        let pitches = snapshot.project.songs.flatMap(\.tracks).flatMap { track in
            track.clips.filter { ids.contains($0.id) && $0.midi == nil && $0.hasEditableAudio(on: track) }
        }.map { $0.pitchSemitones ?? 0 }
        guard let low = pitches.min(), let high = pitches.max() else { return }
        let delta = min(12 - high, max(-12 - low, requested))
        guard delta != 0 else { return }
        var changed = false
        defer { if changed { markChanged(editsTuner: true) } }
        for song in snapshot.project.songs.indices {
            for track in snapshot.project.songs[song].tracks.indices {
                let owner = snapshot.project.songs[song].tracks[track]
                for item in owner.clips.indices {
                    let clip = owner.clips[item]
                    guard ids.contains(clip.id), clip.midi == nil, clip.hasEditableAudio(on: owner) else { continue }
                    let pitch = (clip.pitchSemitones ?? 0) + delta
                    do {
                        try executor.execute(.clipPitch, target: clip.id, value: pitch)
                        snapshot.project.songs[song].tracks[track].clips[item].pitchSemitones = pitch == 0 ? nil : pitch
                        changed = true
                    } catch { message = error.localizedDescription; return }
                }
            }
        }
    }
    public func toggleItemPhase(_ id: UUID) {
        guard let clip = current?.tracks.lazy.flatMap(\.clips).first(where: { $0.id == id }) else { return }
        setItemMix(id, command: .clipPhase, value: clip.phaseInverted == true ? 0 : 1)
    }
    public func previewItemPan(_ id: UUID, pan: Double) {
        guard !timelineItemPanLocked, pan.isFinite else { return }
        audioItemPan(id, min(1, max(-1, pan)))
    }
    public func setItemPan(_ id: UUID, pan: Double) {
        guard pan.isFinite else { return }
        setItemMix(id, command: .clipPan, value: min(1, max(-1, pan)))
    }
    private func setItemMix(_ id: UUID, command: ShowCommand, value: Double) {
        guard canControl(), !finishing, command != .clipPan || !timelineItemPanLocked else { return }
        for song in snapshot.project.songs.indices {
            for track in snapshot.project.songs[song].tracks.indices {
                guard let index = snapshot.project.songs[song].tracks[track].clips.firstIndex(where: { $0.id == id }) else { continue }
                let clip = snapshot.project.songs[song].tracks[track].clips[index]
                let previous = command == .clipPan ? clip.pan ?? 0 : clip.phaseInverted == true ? 1.0 : 0.0
                guard previous != value else { return }
                do {
                    tick()
                    try executor.execute(command, target: id, value: value)
                    if command == .clipPan {
                        snapshot.project.songs[song].tracks[track].clips[index].pan = value == 0 ? nil : value
                        audioItemPan(id, value)
                    } else {
                        snapshot.project.songs[song].tracks[track].clips[index].phaseInverted = value != 0
                        audioItemPhase(id, value != 0)
                    }
                    markChanged(refreshAudio: false)
                } catch { message = error.localizedDescription }
                return
            }
        }
    }
    public func resetItemsRate(_ ids: Set<UUID>) {
        _ = configureItemsRate(ids, rate: 1, resetTempo: true)
    }
    @discardableResult public func configureItemsRate(_ ids: Set<UUID>, rate: Double, resetTempo: Bool = false) -> Bool {
        guard canControl(), !finishing, !timelineItemsLocked, rate.isFinite, (1.0 / 32...32).contains(rate), let song = current else { return false }
        var project = snapshot.project
        guard let index = project.songs.firstIndex(where: { $0.id == song.id }) else { return false }
        for row in song.tracks.indices {
            let track = song.tracks[row]
            for item in track.clips.indices {
                let clip = track.clips[item]
                guard ids.contains(clip.id), clip.supportsRate(on: track) else { continue }
                var adjusted = song.item(resetTempo ? song.resettingItemRate(clip) : clip, withRate: rate, on: track)
                if adjusted != clip, track.kind == .timecode, clip.audioFile == nil, track.importedTimecodeItems != true,
                   let region = song.parts.first(where: { Project.timecodeItemID($0.id) == clip.id }) {
                    adjusted.timecodeStartOffset = adjusted.startTime - region.startTime
                    adjusted.timecodeEndOffset = adjusted.startTime + adjusted.duration - region.endTime
                }
                project.songs[index].tracks[row].clips[item] = adjusted
                project.songs[index].duration = max(project.songs[index].duration, adjusted.startTime + adjusted.duration)
            }
        }
        if project == snapshot.project { return true }
        do {
            try project.validate(); tick(); try executor.applyProjectEdit(project)
            snapshot = try executor.snapshot(); markChanged(); onProjectEdited(); message = ""; return true
        } catch { message = error.localizedDescription; return false }
    }
    public func resetItemsDuration(_ ids: Set<UUID>, mediaDirectory: URL?) async {
        guard canControl(), !finishing, !timelineItemsLocked, let song = current else { return }
        let projectID = snapshot.project.id, songID = song.id
        let entries = song.tracks.flatMap { track in track.clips.compactMap { clip -> (AudioClip, AudioFile)? in
            guard ids.contains(clip.id), clip.midi == nil, !clip.isImage,
                  let file = clip.audioFile ?? track.audioFile else { return nil }
            return (clip, file)
        } }
        guard !entries.isEmpty else { return }
        do {
            let durations = try await AudioFileRead.prepare { cancelled in
                var values: [UUID: Double] = [:]
                for (clip, file) in entries {
                    if cancelled() { throw CancellationError() }
                    let url = file.path.hasPrefix("/") ? URL(fileURLWithPath: file.path) :
                        (mediaDirectory ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)).projectMedia(file.path)
                    values[clip.id] = try AudioFileRead.sourceDuration(url.standardizedFileURL)
                }
                return values
            }
            guard !timelineItemsLocked, snapshot.project.id == projectID, let current, current.id == songID,
                  entries.allSatisfy({ original, _ in current.tracks.flatMap(\.clips).contains(original) }) else { return }
            editProject { project in
                guard let index = project.songs.firstIndex(where: { $0.id == songID }) else { return }
                for track in project.songs[index].tracks.indices {
                    for item in project.songs[index].tracks[track].clips.indices {
                        let clip = project.songs[index].tracks[track].clips[item]
                        guard let duration = durations[clip.id] else { continue }
                        let restored = current.restoringItemDuration(clip, sourceDuration: duration)
                        project.songs[index].tracks[track].clips[item] = restored
                        project.songs[index].duration = max(project.songs[index].duration, restored.startTime + restored.duration)
                    }
                }
            }
        } catch is CancellationError { }
        catch { if snapshot.project.id == projectID, current?.id == songID { message = error.localizedDescription } }
    }
    public func setItemsMix(_ ids: Set<UUID>, gain: Double? = nil, pan: Double? = nil, muted: Bool? = nil) {
        guard (gain == nil || !timelineItemVolumeLocked), (pan == nil || !timelineItemPanLocked),
              (muted == nil || !timelineItemMuteLocked) else { return }
        guard gain.map({ $0.isFinite && $0 >= 0 }) ?? true,
              pan.map({ $0.isFinite && (-1...1).contains($0) }) ?? true else { return }
        if let gain, pan == nil, muted == nil {
            guard canControl(), !finishing, !ids.isEmpty else { return }
            let gain = min(AudioClip.maximumGain, gain)
            var project = snapshot.project
            let changed = project.setItemGains(ids, gain: gain)
            guard !changed.isEmpty else { return }
            do {
                try executor.setItemsGain(changed, gain: gain)
                snapshot.project = project
                for id in changed { audioItemGain(id, gain) }
                markChanged(refreshAudio: false, preservingMediaStorage: true, updateAudio: false, knownChanged: true)
                onProjectEdited()
            } catch { message = error.localizedDescription }
            return
        }
        if gain == nil, pan == nil, let muted {
            guard canControl(), !finishing, !ids.isEmpty else { return }
            var project = snapshot.project
            let changed = project.setItemMutes(ids, muted: muted)
            guard !changed.isEmpty else { return }
            do {
                try executor.setItemsMuted(changed, muted: muted)
                for id in changed { audioClipMute(id, muted) }
                publishingScalarMixerEdit = true
                snapshot.project = project
                publishingScalarMixerEdit = false
                markChanged(refreshAudio: false, preservingMediaStorage: true, updateAudio: false, knownChanged: true)
                onProjectEdited()
            } catch { message = error.localizedDescription }
            return
        }
        editProject { project in
            for song in project.songs.indices {
                for track in project.songs[song].tracks.indices {
                    let standard = project.songs[song].tracks[track].kind == .standard
                    for item in project.songs[song].tracks[track].clips.indices where ids.contains(project.songs[song].tracks[track].clips[item].id)
                        && (standard || project.songs[song].tracks[track].clips[item].isProjectionMedia) {
                        if let gain { project.songs[song].tracks[track].clips[item].gain = min(AudioClip.maximumGain, gain) }
                        if let pan { project.songs[song].tracks[track].clips[item].pan = pan == 0 ? nil : pan }
                        if let muted { project.songs[song].tracks[track].clips[item].muted = muted }
                    }
                }
            }
        }
    }
    public let itemGainPreview = CurrentValueSubject<ItemGainPreview?, Never>(nil)
    public func publishItemGainPreview(_ anchor: UUID, items: Set<UUID>, gain: Double, fromInspector: Bool = false) {
        let next = ItemGainPreview(anchor: anchor, items: items, gain: gain, fromInspector: fromInspector)
        if itemGainPreview.value != next { itemGainPreview.send(next) }
    }
    /// Keep the release value available to views still displaying the preceding model revision.
    public func finishItemGainPreview(_ anchor: UUID, items: Set<UUID>, gain: Double, fromInspector: Bool = false) {
        guard let song = current, !items.isEmpty else { clearItemGainPreview(fromInspector: fromInspector); return }
        var matched = 0
        for track in song.tracks {
            for clip in track.clips where items.contains(clip.id) {
                guard (clip.gain ?? 1) == gain else { clearItemGainPreview(fromInspector: fromInspector); return }
                matched += 1
            }
        }
        guard matched == items.count else { clearItemGainPreview(fromInspector: fromInspector); return }
        itemGainPreview.send(ItemGainPreview(anchor: anchor, items: items, gain: gain,
                                             fromInspector: fromInspector, committedRevision: projectRevision))
    }
    public func clearItemGainPreview(fromInspector: Bool = false) {
        if itemGainPreview.value?.fromInspector == fromInspector { itemGainPreview.send(nil) }
    }
    public func previewItemGain(_ id: UUID, gain: Double) { if !timelineItemVolumeLocked { audioItemGain(id, gain) } }
    public func setItemGain(_ id: UUID, gain: Double) {
        guard canControl(), !finishing, !timelineItemVolumeLocked, gain.isFinite, gain >= 0 else { return }
        let value = min(AudioClip.maximumGain, gain)
        for song in snapshot.project.songs.indices {
            for track in snapshot.project.songs[song].tracks.indices {
                guard let index = snapshot.project.songs[song].tracks[track].clips.firstIndex(where: { $0.id == id }) else { continue }
                guard snapshot.project.songs[song].tracks[track].kind == .standard || snapshot.project.songs[song].tracks[track].clips[index].isProjectionMedia else { return }
                let previous = snapshot.project.songs[song].tracks[track].clips[index].gain ?? 1
                guard previous != value else { return }
                do {
                    tick()
                    // Commit one scalar to the engine, retaining the existing Swift
                    // waveform arrays instead of serializing the whole project.
                    try executor.execute(.clipGain, target: id, value: value)
                    snapshot.project.songs[song].tracks[track].clips[index].gain = value
                    audioItemGain(id, value)
                    markChanged(refreshAudio: false, preservingMediaStorage: true, updateAudio: false, knownChanged: true)
                } catch {
                    audioItemGain(id, previous); message = error.localizedDescription
                }
                return
            }
        }
    }
    public func resizeItem(_ id: UUID, start: Double, end: Double) {
        guard !timelineItemsLocked else { return }
        pendingItemResizes[id] = nil
        guard let song = current, let track = song.tracks.first(where: { $0.clips.contains(where: { $0.id == id }) }),
              let clip = track.clips.first(where: { $0.id == id }) else { return }
        let info = (clip.audioFile ?? track.audioFile).flatMap(itemSourceInfo)
        if clip.midi == nil, !clip.isImage, clip.loopLength == nil, let info, info.duration == nil {
            let token = UUID(), projectID = snapshot.project.id
            pendingItemResizes[id] = token
            Task { [weak self] in
                let duration = try? await AudioFileRead.prepare { _ in try AudioFileRead.sourceDuration(info.url) }
                guard let self, self.pendingItemResizes[id] == token else { return }
                self.pendingItemResizes[id] = nil
                guard !self.timelineItemsLocked, self.snapshot.project.id == projectID, self.current?.id == song.id,
                      self.current?.tracks.flatMap(\.clips).contains(clip) == true else { return }
                self.editProject { $0.resizeItem(id, start: start, end: end, sourceDuration: duration) }
            }
        } else {
            editProject { $0.resizeItem(id, start: start, end: end, sourceDuration: clip.isImage || clip.midi != nil ? nil : info?.duration) }
        }
    }
    public func resizeItems(_ frames: [UUID: (start: Double, end: Double)]) {
        guard !timelineItemsLocked, !frames.isEmpty, let song = current else { return }
        let projectID = snapshot.project.id, songID = song.id
        var knownDurations: [UUID: Double] = [:]
        var missingSources: [UUID: URL] = [:]
        for track in song.tracks {
            for clip in track.clips where frames[clip.id] != nil && clip.midi == nil && !clip.isImage && clip.loopLength == nil {
                guard let info = (clip.audioFile ?? track.audioFile).flatMap(itemSourceInfo) else { continue }
                if let duration = info.duration { knownDurations[clip.id] = duration }
                else { missingSources[clip.id] = info.url }
            }
        }
        let commit: ([UUID: Double]) -> Void = { [weak self] durations in
            guard let self, !self.timelineItemsLocked, self.snapshot.project.id == projectID,
                  self.current?.id == songID else { return }
            self.editProject { project in
                for (id, frame) in frames.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
                    project.resizeItem(id, start: frame.start, end: frame.end, sourceDuration: durations[id])
                }
            }
        }
        guard !missingSources.isEmpty else { commit(knownDurations); return }
        let requestedSources = missingSources
        let availableDurations = knownDurations
        Task {
            let resolved: [UUID: Double] = (try? await AudioFileRead.prepare { cancelled in
                var durations: [UUID: Double] = [:]
                for (id, url) in requestedSources {
                    if cancelled() { throw CancellationError() }
                    durations[id] = try? AudioFileRead.sourceDuration(url)
                }
                return durations
            }) ?? [:]
            commit(availableDurations.merging(resolved) { _, fresh in fresh })
        }
    }
    public func sourceDuration(for clip: AudioClip, on track: Track) -> Double? {
        guard clip.midi == nil, !clip.isImage, let file = clip.audioFile ?? track.audioFile else { return nil }
        return itemSourceInfo(file)?.duration
    }
    public func insertElasticPoints(_ selection: Set<UUID>? = nil) {
        let selected = selection ?? gridItemSelection
        guard !timelineItemsLocked, !recordingBlocksTapTempo(), let song = current, !selected.isEmpty else { return }
        let cursor = snapshot.transport.editPosition ?? snapshot.transport.position
        editProject { project in
            guard let index = project.songs.firstIndex(where: { $0.id == song.id }) else { return }
            for track in project.songs[index].tracks.indices where project.songs[index].tracks[track].kind == .standard {
                let source = project.songs[index].tracks[track].audioFile
                for item in project.songs[index].tracks[track].clips.indices {
                    let clip = project.songs[index].tracks[track].clips[item]
                    guard selected.contains(clip.id), clip.midi == nil, clip.text == nil, !clip.isProjectionMedia,
                          (clip.audioFile ?? source) != nil, cursor > clip.startTime, cursor < clip.startTime + clip.duration,
                          let progress = song.elasticSourceProgress(clip, at: cursor) else { continue }
                    let marker = ElasticPoint(position: (cursor - clip.startTime) / clip.duration, source: progress)
                    var points = clip.elasticPoints ?? []
                    points.insertElasticAnchor(marker)
                    if ElasticPoint.valid(points) { project.songs[index].tracks[track].clips[item].elasticPoints = points }
                }
            }
        }
    }
    public func removeElasticPoint(_ item: UUID, index: Int, original: [ElasticPoint]) {
        guard !timelineItemsLocked, !recordingBlocksTapTempo(), let song = current, original.indices.contains(index) else { return }
        var points = original
        points.remove(at: index)
        commitElasticPoints(points, item: item, song: song.id, original: original)
    }
    public func moveElasticPoint(_ item: UUID, index: Int, position: Double, original: [ElasticPoint]) {
        guard !timelineItemsLocked, !recordingBlocksTapTempo(), position.isFinite,
              original.indices.contains(index), let song = current else { return }
        var points = original
        points[index].position = points.constrainedElasticPosition(index: index, proposed: position)
        commitElasticPoints(points, item: item, song: song.id, original: original)
    }
    public func adjustElasticRate(_ item: UUID, index: Int, right: Bool, down: Double,
                                  preservePositions: Bool, reset: Bool, original: [ElasticPoint]) {
        guard !timelineItemsLocked, !recordingBlocksTapTempo(), let song = current,
              let track = song.tracks.firstIndex(where: { $0.clips.contains { $0.id == item } }),
              let i = song.tracks[track].clips.firstIndex(where: { $0.id == item }) else { return }
        let clip = song.tracks[track].clips[i]
        guard clip.elasticPoints == original else { return }
        var points = original
        let referenceRate = song.elasticReferenceRate(clip)
        let ratio = points.adjustElasticRate(index: index, right: right, down: down,
            preservePositions: preservePositions, reset: reset, referenceRate: referenceRate)
        guard points != original || ratio != 1,
              let edited = song.applyingElasticEdit(to: clip, points: points, durationRatio: ratio,
                                                   referenceRate: referenceRate) else { return }
        editProject { project in
            guard let s = project.songs.firstIndex(where: { $0.id == song.id }),
                project.songs[s].tracks.indices.contains(track), project.songs[s].tracks[track].clips.indices.contains(i),
                project.songs[s].tracks[track].clips[i] == clip else { return }
            project.songs[s].tracks[track].clips[i] = edited
        }
    }
    private func commitElasticPoints(_ points: [ElasticPoint], item: UUID, song: UUID, original: [ElasticPoint]) {
        guard points != original, ElasticPoint.valid(points) else { return }
        editProject { project in
            guard let songIndex = project.songs.firstIndex(where: { $0.id == song }) else { return }
            for track in project.songs[songIndex].tracks.indices {
                guard let authored = project.songs[songIndex].tracks[track].clips.firstIndex(where: { $0.id == item && $0.elasticPoints == original }) else { continue }
                project.songs[songIndex].tracks[track].clips[authored].elasticPoints = points.isEmpty ? nil : points
                if points.isEmpty { project.songs[songIndex].tracks[track].clips[authored].elasticSourceScale = nil }
                return
            }
        }
    }
    @discardableResult public func splitItems(_ ids: Set<UUID>, at position: Double) -> Set<UUID> {
        guard canControl(), !finishing, position.isFinite, let song = current else { return [] }
        let activeItems = Set(song.tracks.flatMap(\.clips).map(\.id))
        // An empty selection cuts everything under the cursor in the active song.
        let targets = ids.isEmpty ? activeItems : ids.intersection(activeItems)
        var project = snapshot.project
        let rightItems = project.splitItems(targets, at: position)
        guard !rightItems.isEmpty else { return [] }
        do {
            tick(); try executor.applyTrackStructureEdit(project, previous: snapshot.project)
            snapshot = try executor.snapshot(); markChanged(preservingMediaStorage: true); onProjectEdited()
            splitItemSelection.send(rightItems)
            return rightItems
        } catch { message = error.localizedDescription; return [] }
    }
    /// Moves the selected audio items, and their hits through elastic
    /// points, to the grid in one undoable edit. The items stay selected.
    @discardableResult public func quantizeAudioItems(_ ids: Set<UUID>, transients: [Double], settings: AudioQuantizeSettings) -> Set<UUID> {
        applyAudioQuantizeEdit { $0.quantizeAudioItems(ids, song: $1, transients: transients, settings: settings) }
    }
    /// Cuts the selected audio items before each transient in one undoable
    /// edit. Every piece becomes part of the item selection.
    @discardableResult public func cutAudioItemsAtTransients(_ ids: Set<UUID>, transients: [Double], settings: AudioQuantizeSettings) -> Set<UUID> {
        applyAudioQuantizeEdit { $0.cutAudioItemsAtTransients(ids, song: $1, transients: transients, settings: settings) }
    }
    private func applyAudioQuantizeEdit(_ edit: (inout Project, UUID) -> Set<UUID>) -> Set<UUID> {
        guard canControl(), !finishing, let song = current else { return [] }
        var project = snapshot.project
        let pieces = edit(&project, song.id)
        guard !pieces.isEmpty, project != snapshot.project else { return [] }
        do {
            tick(); try executor.applyTrackStructureEdit(project, previous: snapshot.project)
            snapshot = try executor.snapshot(); markChanged(preservingMediaStorage: true); onProjectEdited()
            splitItemSelection.send(pieces)
            return pieces
        } catch { message = error.localizedDescription; return [] }
    }
    @discardableResult public func normalizeItems(_ gains: [UUID: Double], project: UUID) -> Bool {
        guard canControl(), !finishing, snapshot.project.id == project, !gains.isEmpty else { return false }
        var edits: [(song: Int, track: Int, item: Int, id: UUID, old: Double, gain: Double)] = []
        for song in snapshot.project.songs.indices {
            for track in snapshot.project.songs[song].tracks.indices {
                let standard = snapshot.project.songs[song].tracks[track].kind == .standard
                for item in snapshot.project.songs[song].tracks[track].clips.indices {
                    let clip = snapshot.project.songs[song].tracks[track].clips[item]
                    if standard || clip.isProjectionMedia, let gain = gains[clip.id], gain.isFinite, gain >= 0 {
                        edits.append((song, track, item, clip.id, clip.normalizationGain ?? 1, gain))
                    }
                }
            }
        }
        guard edits.count == gains.count else { return false }
        var applied = 0
        do {
            for edit in edits { try executor.execute(.clipNormalization, target: edit.id, value: edit.gain); applied += 1 }
            for edit in edits {
                snapshot.project.songs[edit.song].tracks[edit.track].clips[edit.item].normalizationGain = edit.gain == 1 ? nil : edit.gain
                audioItemNormalization(edit.id, edit.gain)
            }
            if edits.contains(where: { $0.gain != $0.old }) { markChanged(refreshAudio: false) }
            return true
        } catch {
            for edit in edits.prefix(applied) { try? executor.execute(.clipNormalization, target: edit.id, value: edit.old) }
            message = error.localizedDescription
            return false
        }
    }
    @discardableResult public func convertItems(_ ids: Set<UUID>, mode: Int) -> Bool {
        guard canControl(), !finishing, (0...4).contains(mode), !ids.isEmpty else { return false }
        var edits: [(song: Int, track: Int, item: Int, id: UUID, old: Int, gain: Int)] = []
        for song in snapshot.project.songs.indices {
            for track in snapshot.project.songs[song].tracks.indices {
                let standard = snapshot.project.songs[song].tracks[track].kind == .standard
                for item in snapshot.project.songs[song].tracks[track].clips.indices {
                    let clip = snapshot.project.songs[song].tracks[track].clips[item]
                    if ids.contains(clip.id), standard || clip.isProjectionMedia {
                        edits.append((song, track, item, clip.id, clip.channelMode ?? 0, mode))
                    }
                }
            }
        }
        guard edits.count == ids.count else { return false }
        var applied = 0
        do {
            for edit in edits { try executor.execute(.clipChannelMode, target: edit.id, value: Double(edit.gain)); applied += 1 }
            for edit in edits {
                snapshot.project.songs[edit.song].tracks[edit.track].clips[edit.item].channelMode = edit.gain == 0 ? nil : edit.gain
                audioItemChannelMode(edit.id, edit.gain)
            }
            if edits.contains(where: { $0.gain != $0.old }) { markChanged(refreshAudio: false) }
            return true
        } catch {
            for edit in edits.prefix(applied) { try? executor.execute(.clipChannelMode, target: edit.id, value: Double(edit.old)) }
            message = error.localizedDescription
            return false
        }
    }
    @Published public private(set) var cutGridItems: Set<UUID> = []
    private var itemClipboard: GridItemClipboard? {
        didSet {
            cutGridItems = itemClipboard.flatMap { $0.moving ? Set($0.entries.map { $0.clip.id }) : nil } ?? []
        }
    }
    public func cancelGridCut() {
        if itemClipboard?.moving == true { itemClipboard = nil }
    }
    public var copiedGridItems: GridItemClipboard? { itemClipboard }
    private struct CopiedTracks {
        let song: Song
        let ids: Set<UUID>
        var previousCopies: [UUID: UUID] = [:]
        var lastSelected: UUID?
    }
    private var trackClipboard: CopiedTracks?
    private var mixerFXClipboard: (project: UUID, settings: NativeFXSettings)?
    public var hasTrackClipboard: Bool { trackClipboard?.song.id == current?.id && trackClipboard != nil }
    @discardableResult public func copyTracks(_ ids: Set<UUID>) -> Bool {
        guard canControl(), !finishing, let song = current else { return false }
        let targets = song.trackDuplicationTargets(ids)
        guard !targets.isEmpty else { return false }
        do {
            try captureTracksForCopy(targets, in: song)
            guard let captured = current, captured.id == song.id else { return false }
            trackClipboard = CopiedTracks(song: captured, ids: targets)
            itemClipboard = nil; programChangeClipboard = nil; programChangePasteReady = false
            message = ""; return true
        } catch { message = error.localizedDescription; modalNotice = message; return false }
    }
    @discardableResult public func pasteTracks() -> Set<UUID> {
        guard canControl(), !finishing, let clipboard = trackClipboard, clipboard.song.id == current?.id else { return [] }
        let followsPrevious = clipboard.lastSelected == selectedTrackForActions &&
            clipboard.lastSelected.map { mixerTrackSelection == [$0] } == true
        do { return try insertTrackCopies(clipboard.ids, song: clipboard.song.id, copiedSong: clipboard.song,
                                         insertingAfter: followsPrevious ? clipboard.previousCopies : [:]) }
        catch { message = error.localizedDescription; modalNotice = message; return [] }
    }
    @discardableResult public func pasteTransferredItems(_ entries: [GridItemClipboard.Entry], song: UUID, addingTracks: [Track] = []) throws -> Set<UUID> {
        guard canControl(), !finishing, current?.id == song else { throw ProjectError.invalid("The destination project is no longer active.") }
        var project = snapshot.project
        let committed = try project.pasteItems(entries, song: song, moving: false, addingTracks: addingTracks)
        tick()
        if addingTracks.isEmpty { try executor.pasteItems(committed, song: song, moving: false) }
        else { try executor.applyProjectEdit(project) }
        snapshot.project = project; markChanged(); onProjectEdited(); message = ""
        return Set(entries.map { $0.clip.id })
    }
    @discardableResult public func copyItems(_ ids: Set<UUID>, moving: Bool = false) -> Bool {
        if ids.isEmpty, selectedProgramChange != nil { return !moving && copyProgramChange() }
        guard canControl(), !finishing, !moving || !timelineItemsLocked, let song = current?.id,
              let copied = GridItemClipboard(project: snapshot.project, song: song, selected: ids, moving: moving) else { return false }
        if pendingFXEdit { commitFX() }
        itemClipboard = copied; trackClipboard = nil; programChangeClipboard = nil; programChangePasteReady = false
        return true
    }
    @discardableResult public func pasteItems(selectedTracks: Set<UUID>? = nil) -> Set<UUID> {
        if programChangeClipboard != nil { pasteProgramChange(); return [] }
        guard canControl(), !finishing, let clipboard = itemClipboard, clipboard.song == current?.id else { return [] }
        return pasteItems(clipboard, at: snapshot.transport.editPosition ?? snapshot.transport.position,
                          selectedTracks: selectedTracks ?? mixerTrackSelection)
    }
    @discardableResult public func duplicateItems(_ ids: Set<UUID>) -> Set<UUID> {
        guard canControl(), !finishing, let song = current?.id,
              let clipboard = GridItemClipboard(project: snapshot.project, song: song, selected: ids),
              let end = clipboard.entries.map({ $0.clip.startTime + $0.clip.duration }).max() else { return [] }
        if pendingFXEdit { commitFX() }
        return pasteItems(clipboard, at: end)
    }
    private func pasteItems(_ clipboard: GridItemClipboard, at position: Double, selectedTracks: Set<UUID> = []) -> Set<UUID> {
        guard !clipboard.moving || !timelineItemsLocked else { return [] }
        do {
            let entries = try clipboard.items(in: snapshot.project, at: position, selectedTracks: selectedTracks)
            var project = snapshot.project
            let committed = try project.pasteItems(entries, song: clipboard.song, moving: clipboard.moving)
            if project != snapshot.project {
                tick(); try executor.pasteItems(committed, song: clipboard.song, moving: clipboard.moving)
                snapshot.project = project; markChanged(); onProjectEdited()
            }
            let ids = Set(entries.map { $0.clip.id })
            if clipboard.moving { itemClipboard = GridItemClipboard(project: project, song: clipboard.song, selected: ids) }
            message = ""
            return ids
        } catch { message = error.localizedDescription; return [] }
    }
    public func deleteItems(_ ids: Set<UUID>) { editProject { $0.deleteItems(ids) } }
    /// Read live plugin presets before taking the immutable offline-render snapshot.
    /// A failed capture leaves the original items intact and aborts the operation.
    public func prepareItemsForRendering(_ ids: Set<UUID>, includeMIDITrackFX: Bool = false) throws {
        commitFX()
        guard let song = current else { return }
        for track in song.tracks {
            let clips = track.clips.filter { ids.contains($0.id) }
            if includeMIDITrackFX, clips.contains(where: { $0.midi != nil }),
               let effects = track.fx?.inserted, !effects.isEmpty {
                try prepareForFXChange(track.id, nil, effects)
            }
            for clip in clips {
                if let effects = clip.fx?.inserted, !effects.isEmpty {
                    try prepareForFXChange(nil, clip.id, effects)
                }
            }
        }
    }
    @discardableResult public func duplicateTracks(_ ids: Set<UUID>) -> Set<UUID> {
        guard canControl(), !finishing, let song = current else { return [] }
        let targets = song.trackDuplicationTargets(ids)
        guard !targets.isEmpty else { return [] }
        do {
            try captureTracksForCopy(targets, in: song)
            return try insertTrackCopies(targets, song: song.id)
        } catch { message = error.localizedDescription; return [] }
    }
    private func captureTracksForCopy(_ targets: Set<UUID>, in song: Song) throws {
        finishAutomationRecording(); commitFX()
        // Capture live plugin presets before taking the immutable Copy snapshot.
        for track in song.tracks where targets.contains(track.id) {
            if let effects = track.fx?.inserted, !effects.isEmpty { try prepareForFXChange(track.id, nil, effects) }
            for clip in track.clips {
                if let effects = clip.fx?.inserted, !effects.isEmpty { try prepareForFXChange(nil, clip.id, effects) }
            }
        }
    }
    private func insertTrackCopies(_ targets: Set<UUID>, song: UUID, copiedSong: Song? = nil,
                                   insertingAfter: [UUID: UUID] = [:]) throws -> Set<UUID> {
        let (project, copied, mapping) = try snapshot.project.trackDuplicationDraft(targets, song: song, copiedSong: copiedSong,
                                                                                insertingAfter: insertingAfter)
        guard !copied.isEmpty else { return [] }
        tick(); try executor.applyTrackStructureEdit(project, previous: snapshot.project)
        snapshot = try executor.snapshot(); markChanged(); onProjectEdited()
        if let last = current?.tracks.last(where: { copied.contains($0.id) })?.id {
            setMixerTrackSelection([last], anchor: last)
            setTrackRevealRequest(last)
            if copiedSong != nil {
                trackClipboard?.previousCopies = mapping
                trackClipboard?.lastSelected = last
            }
        }
        message = ""; return copied
    }
    public func deleteTracks(_ ids: Set<UUID>) { editProject(trackStructure: true) { $0.deleteTracks(ids) } }
    public func removeTrackFromGroup(_ id: UUID) { editProject { $0.removeTrackFromGroup(id) } }
    public func ungroupTrack(_ id: UUID) { editProject { $0.ungroupTrack(id) } }
    public func ungroupTracks(_ ids: Set<UUID>) {
        guard let song = current else { return }
        let groups = song.groupsForTrackSelection(ids)
        guard !groups.isEmpty else { return }
        // One edit/undo for the whole selection, including nested folders.
        editProject { project in for id in groups { project.ungroupTrack(id) } }
    }
    @discardableResult public func convertMarkersToRegions(markerID: UUID? = nil) -> String {
        guard let song = current else { return "Abra um projeto antes de converter marcadores." }
        let result = MarkerRegionConversion(song: song, markerID: markerID)
        if !result.plans.isEmpty {
            let before = snapshot.project
            editProject { $0.convertMarkersToRegions(song: song.id, markerID: markerID) }
            if snapshot.project == before { return message.isEmpty ? "Não foi possível converter agora. Pare o transporte e tente novamente." : message }
        }
        return result.message
    }
    public func deleteTimelineElements(_ kind: TimelineBulkDeletion, project: UUID, song: UUID) {
        guard snapshot.project.id == project, current?.id == song else { return }
        editProject { $0.deleteTimelineElements(kind, song: song) }
        if kind == .regions { focusedRegion = nil }
    }
    public func deleteRegion(_ id: UUID, playlist: UUID?) {
        if let playlist { editProject { $0.removeRegion(id, from: playlist) } }
        else { editProject { $0.deleteRegion(id) }; if focusedRegion == id { focusedRegion = nil } }
    }
    public func deletableSetlistEntries(_ ids: Set<UUID>) -> Set<UUID> {
        Set(setlistEntries.lazy.filter { ids.contains($0.id) }.map(\.id))
    }
    @discardableResult public func deleteSetlistEntries(_ ids: Set<UUID>) -> Bool {
        guard let song = current else { return false }
        let ids = deletableSetlistEntries(ids)
        guard !ids.isEmpty else { return false }
        let before = snapshot.project
        var edited = before
        edited.deleteSetlistEntries(ids, song: song.id, playlist: selectedRegionPlaylist?.id)
        // Removing playlist rows or blocks does not rebuild the audio project.
        if edited.songs == before.songs {
            guard let state = edited.regionSetlist, state != regionSetlist,
                  configureRegionSetlist(state) else { return false }
        } else {
            editProject { $0 = edited }
        }
        if snapshot.project != before {
            if let selectedSetlistBlock, ids.contains(selectedSetlistBlock) { self.selectedSetlistBlock = nil }
            if let focusedRegion, playlistRegion(focusedRegion) == nil { self.focusedRegion = nil }
        }
        return snapshot.project != before
    }

    public init(executor: any CommandExecutor, persistence: any ProjectPersistence, initialProject: Project = .demo(), cursorMemory: ProjectCursorMemory? = nil, globalDefaults: UserDefaults? = nil, playbackClock: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime }) throws {
        self.executor = executor; self.persistence = persistence; self.cursorMemory = cursorMemory; self.globalDefaults = globalDefaults
        self.playbackClock = playbackClock; self.lastTime = playbackClock()
        var initialProject = initialProject; initialProject.promoteLoopSectionMarkers()
        try executor.load(initialProject); snapshot = try executor.snapshot()
        playedLiveRegionIDs = SetlistLivePlaybackTracker.normalizedMarks(project: snapshot.project,
            marked: Set(snapshot.project.regionSetlist?.playedLiveRegionIDs ?? []))
        lastSavedCursor = initialProject.savedCursor
        transportFadeout.load(project: snapshot.project.id, defaults: globalDefaults, defaultTracks: Set(fadeoutTracks.map(\.id)))
        try restoreGlobalBypass(); try restoreCursor(); resetHistory()
    }
    public func restore() async {
        let session = projectSessionID
        do {
            let project = try await persistence.load()
            guard projectSessionID == session else { return }
            if let project { try replaceProject(project) } else { try await persistence.save(snapshot.project) }
        } catch { if projectSessionID == session { message = error.localizedDescription } }
    }
    private var recordingStartDeadline: Double?
    func startRecordingPlayback(at uptime: Double) {
        recordingStartDeadline = uptime
        defer { recordingStartDeadline = nil }
        send(.play)
    }
    public func startClock() {
        guard timer == nil, isPlaying else { return }
        lastTime = max(lastTime, playbackClock())
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer!, forMode: .common)
    }
    /// Presentation can draw between the engine's 30 Hz samples without advancing
    /// transport, decoding another snapshot, or scheduling another audio update.
    public var timelinePlaybackSampleTime: Double { lastTime }
    // Counts time handed to the transport engine, excluding UI pauses and
    // clock resets between samples. Capture uses it to distinguish a late
    // callback from a real jump in the position generated by the engine.
    public private(set) var timelinePlaybackAdvance = 0.0
    private func advanceTransport(_ elapsed: Double) {
        guard elapsed.isFinite, elapsed > 0 else { return }
        executor.advance(elapsed)
        timelinePlaybackAdvance += elapsed
    }
    public var audioPresentationPosition: (Int, Double) -> Double? = { _, _ in nil }
    public var timelinePlaybackTransport: TransportState {
        var value = snapshot.transport
        if value.playing, let position = audioPresentationPosition(0, lastTime) { value.position = position }
        if value.subPlay.playing, let position = audioPresentationPosition(1, lastTime) { value.subPlay.position = position }
        return value
    }

    /// Read synchronously from snapshot publication to distinguish a complete
    /// engine tick, including automated mixer updates, from explicit commands.
    var timelinePlaybackIsPublishingTick: Bool { publishingTimelinePlaybackTick }
    public func canControl() -> Bool { canExecute() && !ProjectSyncControl.following }
    func projectSyncArrangement() throws -> Data { try executor.projectSyncArrangement() }
    func translateProjectSync(_ data: Data, arrangement: Data, focus: UUID?) throws -> (Data, UUID?, [String]) {
        try executor.translateProjectSync(data, arrangement: arrangement, focus: focus)
    }
    var redundancyZoom: Double?
    var redundancyTrackHeight: Double?
    var redundancyCursorGesture = false
    let redundancyViewChanges = PassthroughSubject<(Double?, Double?), Never>()
    public func projectSyncFrame() throws -> Data { try executor.projectSyncFrame() }
    public func applyProjectSync(_ data: Data, elapsed: Double, first: Bool, focused: UUID? = nil) throws {
        guard canExecute() else { throw ProjectError.invalid("Project Sync: playback access is unavailable.") }
        let now = playbackClock()
        if isPlaying { advanceTransport(now - lastTime) }
        let update = try executor.applyProjectSync(data, elapsed: elapsed, first: first)
        var next = snapshot
        if let m = update.syncMixer {
            if next.project.masterVolume != m.masterVolume { next.project.masterVolume = m.masterVolume; audioVolume(nil, m.masterVolume) }
            if next.project.masterPan != m.masterPan { next.project.masterPan = m.masterPan; audioMasterPan(m.masterPan) }
            if next.project.masterMute != m.masterMute { next.project.masterMute = m.masterMute; audioMute(nil, m.masterMute) }
            if next.project.masterSolo != m.masterSolo { next.project.masterSolo = m.masterSolo; audioMasterSolo(m.masterSolo) }
            let tracks = Dictionary(m.tracks.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
            for s in next.project.songs.indices {
                for t in next.project.songs[s].tracks.indices {
                    var track = next.project.songs[s].tracks[t]
                    guard let remote = tracks[track.id] else { continue }
                    if track.volume != remote.volume { track.volume = remote.volume; audioVolume(track.id, remote.volume) }
                    if track.pan != remote.pan { track.pan = remote.pan; audioPan(track.id, remote.pan) }
                    if track.mute != remote.mute { track.mute = remote.mute; audioMute(track.id, remote.mute) }
                    if track.solo != remote.solo { track.solo = remote.solo; audioSolo(track.id, remote.solo) }
                    next.project.songs[s].tracks[t] = track
                }
            }
            if next.project != snapshot.project { hasUnsavedChanges = true; projectRevision &+= 1 }
        }
        if let s = next.project.songs.firstIndex(where: { $0.id == update.transport.songId }),
           update.syncHeights != nil || update.syncTunings != nil {
            let heights = Dictionary(uniqueKeysWithValues: (update.syncHeights ?? []).map { ($0.id, $0) })
            let pitches = Dictionary(uniqueKeysWithValues: (update.syncTunings ?? []).map { ($0.id, $0) })
            for i in next.project.songs[s].tracks.indices {
                if let h = heights[next.project.songs[s].tracks[i].id] { next.project.songs[s].tracks[i].heightScale = h.scale }
            }
            for i in next.project.songs[s].parts.indices {
                guard let t = pitches[next.project.songs[s].parts[i].id] else { continue }
                next.project.songs[s].parts[i].pitchSemitones = t.steps
                next.project.songs[s].parts[i].pitchTrackIDs = t.tracks
                next.project.songs[s].parts[i].pitchGroupIDs = t.groups
            }
            projectRevision &+= 1
            hasUnsavedChanges = true
            if !pitches.isEmpty { audioProjectRevision &+= 1 }
        }
        next.transport = update.transport; next.nextSongId = update.nextSongId
        if var setlist = update.syncSetlist {
            setlist.playlists = snapshot.project.regionSetlist?.playlists ?? []
            setlist.blocks = snapshot.project.regionSetlist?.blocks
            next.project.regionSetlist = setlist
        }
        updatingPlaybackSnapshot = true
        snapshot = next
        updatingPlaybackSnapshot = false
        let selection = focused.flatMap { id in playlistRegion(id) != nil ? id : nil }
        if focusedRegion != selection { focusedRegion = selection; selectedSetlistBlock = nil; setlistFocusRequest = UUID() }
        lastTime = playbackClock()
        audioUpdate(snapshot, audioProjectRevision)
        if isPlaying { startClock() } else { timer?.invalidate(); timer = nil }
    }
    public func tick() {
        let now = playbackClock()
        guard now >= lastTime else { return }
        let delta = now - lastTime; lastTime = now
        guard isPlaying else { return }
        let wasPublishing = publishingTimelinePlaybackTick
        publishingTimelinePlaybackTick = true
        defer { publishingTimelinePlaybackTick = wasPublishing }
        let previous = snapshot.transport
        advanceTransport(delta)
        do {
            var update = try executor.playbackSnapshot()
            if previous.playing, !update.transport.playing, update.transport.paused != true,
               !update.transport.subPlay.playing, previous.queuedRegionId == nil, update.transport.queuedRegionId == nil,
               previous.songId == update.transport.songId,
               !(regionSetlist.autoAdvance && regionSetlist.autoUntilBlockEnd == true && (previous.regionId != update.transport.regionId || previous.playlistEntryId != update.transport.playlistEntryId)),
               let id = focusedRegion, let song = current,
               playlistRegion(id) != nil,
               !FinishedSetlistSelection.shouldClear(id, song: song, playlist: selectedRegionPlaylist,
                                                    before: previous, after: update.transport) {
                try executor.execute(.selectRegion, target: id, value: 0)
                update = try executor.playbackSnapshot()
                regionFocusRequest = UUID()
            }
            var next = snapshot
            next.transport = update.transport; next.nextSongId = update.nextSongId
            updatingPlaybackSnapshot = true
            snapshot = next
            updatingPlaybackSnapshot = false
            clearFinishedSetlistSelection(before: previous, after: update.transport)
            recordAutomationFrame()
            recordSetlistLivePlayback(before: previous, after: update.transport, elapsed: delta)
            applyLoopMixer(); focusPreparedRegion(previous: previous); rememberCursor()
            if !isPlaying { timer?.invalidate(); timer = nil; finishAutomationRecording(); onStop() }
            audioUpdate(snapshot, audioProjectRevision)
            updateTransportFadeout(at: now)
        } catch { message = error.localizedDescription; cancelTransportFadeout() }
    }
    private var tempoControlRegion: Part? {
        guard let song = current else { return nil }
        if snapshot.transport.playing { return song.sectionRegion(at: snapshot.transport.position) }
        guard let selected = song.parts.first(where: { $0.id == (focusedRegion.map(playlistRegionSourceID) ?? snapshot.transport.regionId) }) else { return nil }
        let children = song.parts.filter { $0.parentRegionID == selected.id }.sorted { $0.startTime < $1.startTime }
        guard !children.isEmpty else { return selected }
        let position = snapshot.transport.editPosition ?? snapshot.transport.position
        return children.last { $0.startTime <= position && position < $0.endTime } ?? children.first
    }
    private var tempoControlPosition: Double {
        let position = snapshot.transport.playing ? snapshot.transport.position : snapshot.transport.editPosition ?? snapshot.transport.position
        if let song = current {
            if tempoCurvePresence?.song != song.id || tempoCurvePresence?.revision != projectRevision {
                tempoCurvePresence = (song.id, projectRevision, (song.markers ?? []).contains { $0.tempoCurve == .linear })
            }
            if tempoCurvePresence?.linear == true { return position }
        }
        if let region = tempoControlRegion { return region.startTime }
        return position
    }
    private var tempoCurvePresence: (song: UUID, revision: UInt64, linear: Bool)?
    private var displayTempoCache: (revision: UInt64, song: UUID, section: TimelineTempoSection)?
    private func displayTempo(at position: Double) -> TimelineTempoSection? {
        guard let song = current else { return nil }
        if let cached = displayTempoCache, cached.revision == projectRevision, cached.song == song.id,
           position >= cached.section.start && position < cached.section.end {
            return cached.section
        }
        let section = song.tempoSection(at: position)
        displayTempoCache = (projectRevision, song.id, section)
        return section
    }
    public var tempoControlBPM: Double {
        let position = tempoControlPosition
        return displayTempo(at: position)?.bpm(at: position) ?? 120
    }
    private var tempoRenderIndicatorCache: (revision: UInt64, song: UUID, region: UUID?, pending: Bool)?
    public var tempoControlNeedsRender: Bool {
        guard let song = current else { return false }
        let region = tempoControlRegion
        if let cached = tempoRenderIndicatorCache, cached.revision == projectRevision,
           cached.song == song.id, cached.region == region?.id { return cached.pending }
        let pending = song.hasUnrenderedTempo(in: region)
        tempoRenderIndicatorCache = (projectRevision, song.id, region?.id, pending)
        return pending
    }
    public func adjustTempo(_ delta: Double) {
        guard delta.isFinite else { return }
        resetTapTempo()
        setTempo(tempoControlBPM + delta)
    }
    /// Apply the same BPM increment to every tempo marker in the selected song.
    /// Leave the following song's tempo intact and retime the selected song once.
    private func adjustRegionTempo(_ requestedDelta: Double, region: Part) {
        guard canControl(), !finishing, let index = snapshot.project.songs.firstIndex(where: { $0.id == current?.id }) else { return }
        let before = snapshot.project.songs[index]
        var targets = before.regionTempoChange(requestedDelta, region: region)
        guard !targets.isEmpty else { return }
        var updated = before
        if updated.markers == nil { updated.markers = [] }
        for marker in targets {
            if let i = updated.markers!.firstIndex(where: { $0.id == marker.id }) { updated.markers![i] = marker }
            else { updated.markers!.append(marker) }
        }
        do {
            // Retime the position at this edit's instant, not at the last UI
            // timer tick. Do not render an obsolete snapshot before the edit.
            if isPlaying {
                let now = playbackClock(), elapsed = now - lastTime
                advanceTransport(elapsed); lastTime = now
                if setlistLiveEnabled, let advanced = try? executor.playbackSnapshot() {
                    recordSetlistLivePlayback(before: snapshot.transport, after: advanced.transport, elapsed: elapsed)
                }
            }
            try executor.retimeTempoMarkers(targets)
            let map = TempoEditMap(before: before, after: updated)
            map.apply(to: &updated)
            snapshot.project.masterAutomation?.mapTimelineTimes { map.position($0) }
            snapshot.project.songs[index] = updated
            let playback = try executor.playbackSnapshot()
            snapshot.transport = playback.transport; snapshot.nextSongId = playback.nextSongId
            if let restoredCursorPosition { self.restoredCursorPosition = map.position(restoredCursorPosition) }
            rememberCursor()
            markChanged(refreshAudio: before.tempoMarkersAffectAudio || updated.tempoMarkersAffectAudio,
                        preservingMediaStorage: true, knownChanged: true)
            message = ""
        } catch { reportControlError(error) }
    }
    @discardableResult public func configureProjectTime(bpm: Double, beats: Int, unit: Int, settings: ProjectTimeSettings) -> Bool {
        guard canControl(), !finishing, let index = snapshot.project.songs.firstIndex(where: { $0.id == current?.id }) else { return false }
        if bpm != current?.bpm, !tempoInputAllowed,
           (settings.timebase != .free || current?.tempoChangesClockOnly != true), rejectOverCapacity() { return false }
        guard bpm.isFinite, TimelineTempo.bpmRange.contains(bpm), (1...32).contains(beats), TimelineTempo.beatUnits.contains(unit) else { return false }
        do {
            try settings.validate()
            let old = snapshot.project.songs[index]
            guard old.bpm != bpm || old.meterBeats != beats || old.meterUnit != unit || old.projectTime != settings else { return true }
            tick()
            try executor.setProjectTiming(bpm: bpm, beats: beats, unit: unit, settings: settings)
            snapshot.project.songs[index].configureTiming(bpm: bpm, beats: beats, unit: unit, settings: settings)
            if settings.timebase == .relative, old.bpm != bpm {
                snapshot.project.masterAutomation?.mapTimelineTimes { $0 * old.bpm / bpm }
            }
            let update = try executor.playbackSnapshot()
            snapshot.transport = update.transport; snapshot.nextSongId = update.nextSongId
            let scaledTimeline = settings.timebase == .relative && old.bpm != bpm
            let changedAudio = scaledTimeline || (old.bpm != bpm && snapshot.project.songs[index].tempoMarkersAffectAudio) || (old.projectTime.timebase != settings.timebase && (old.tempoMarkersAffectAudio || snapshot.project.songs[index].tempoMarkersAffectAudio))
            if scaledTimeline, let restoredCursorPosition { self.restoredCursorPosition = restoredCursorPosition * old.bpm / bpm }
            rememberCursor()
            resetTapTempo()
            markChanged(refreshAudio: changedAudio, preservingMediaStorage: true, knownChanged: true)
            message = ""
            return true
        } catch { reportControlError(error); return false }
    }
    private var liveTempoEdits = LiveTempoEditGate()
    var tempoEditClock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    public var tunerInputAllowed: Bool { !isPlaying && !preparingAudio && !recordingBlocksTapTempo() }
    public var tempoInputAllowed: Bool { !snapshot.transport.playing && !snapshot.transport.subPlay.playing }
    public func setTypedTempo(_ bpm: Double) {
        guard tempoInputAllowed else { return }
        setTempo(bpm)
    }
    public func setTempo(_ bpm: Double) {
        guard !ProjectSyncControl.paired || !isPlaying else { return }
        guard bpm.isFinite, canControl(), !finishing else { return }
        if !tempoInputAllowed, current?.tempoChangesClockOnly != true, rejectOverCapacity() { return }
        let value = min(TimelineTempo.bpmRange.upperBound, max(TimelineTempo.bpmRange.lowerBound, bpm))
        guard abs(value - tempoControlBPM) > 1e-9,
              liveTempoEdits.accept(running: !tempoInputAllowed, at: tempoEditClock()) else { return }
        if let region = tempoControlRegion {
            adjustRegionTempo(value - tempoControlBPM, region: region)
        } else if var marker = current?.activeTempoMarker(at: tempoControlPosition), let previous = marker.tempoBPM {
            guard previous != value else { return }
            marker.tempoBPM = value; setMarker(marker)
        } else { updateTiming(.tempo, value: value) }
    }
    public func setMeterBeats(_ beats: Int) {
        guard (1...32).contains(beats) else { return }
        updateTiming(.beatsPerBar, value: Double(beats))
    }
    public func setMeterUnit(_ unit: Int) {
        guard TimelineTempo.beatUnits.contains(unit) else { return }
        updateTiming(.beatUnit, value: Double(unit))
    }
    private var transportMeterPosition: Double {
        let transport = snapshot.transport
        return transport.playing ? transport.position : transport.editPosition ?? transport.position
    }
    public var transportMeter: TimelineTempoSection? {
        displayTempo(at: transportMeterPosition)
    }
    public var transportMeterEditingAllowed: Bool {
        guard let song = current else { return false }
        let position = transportMeterPosition
        return !(song.markers ?? []).contains { $0.isTempo && position - $0.position < 0.000001 }
    }
    @discardableResult public func setTransportMeter(beats: Int, unit: Int) -> Bool {
        guard canControl(), !finishing, (1...32).contains(beats), TimelineTempo.beatUnits.contains(unit) else { return false }
        tick()
        guard let song = current, transportMeterEditingAllowed, let meter = transportMeter else { return false }
        if meter.beats == beats && meter.unit == unit { return true }
        guard song.markers?.contains(where: \.isTempo) == true else {
            return configureProjectTime(bpm: song.bpm, beats: beats, unit: unit, settings: song.projectTime)
        }
        let position = transportMeterPosition
        let active = song.activeTempoMarker(at: position)
        let marker = TimelineMarker(id: UUID(), name: "TEMPO", position: position, color: 0x999999,
            tempoBPM: meter.bpm, tempoBeats: beats, tempoUnit: unit,
            tempoTimebase: active?.tempoTimebase ?? .global, tempoReferenceBPM: active?.tempoReferenceBPM,
            tempoPlaybackRate: active.map { song.tempoPlaybackRate(for: $0) } ?? 1)
        setMarker(marker)
        return current?.markers?.contains(where: { $0.id == marker.id }) == true
    }
    private func updateTiming(_ command: ShowCommand, value: Double) {
        guard canControl(), !finishing, let index = snapshot.project.songs.firstIndex(where: { $0.id == current?.id }) else { return }
        let song = snapshot.project.songs[index]
        let old = command == .tempo ? song.bpm : Double(command == .beatsPerBar ? song.meterBeats : song.meterUnit)
        guard old != value else { return }
        do {
            tick()
            try executor.execute(command, target: nil, value: value)
            switch command {
            case .tempo:
                snapshot.project.songs[index].followTempo(value)
                if song.projectTime.timebase == .relative { snapshot.project.masterAutomation?.mapTimelineTimes { $0 * old / value } }
                let update = try executor.playbackSnapshot()
                snapshot.transport = update.transport; snapshot.nextSongId = update.nextSongId
                if song.projectTime.timebase == .relative, let restoredCursorPosition { self.restoredCursorPosition = restoredCursorPosition * old / value }
                rememberCursor()
            case .beatsPerBar: snapshot.project.songs[index].beatsPerBar = Int(value)
            case .beatUnit: snapshot.project.songs[index].beatUnit = Int(value)
            default: return
            }
            markChanged(refreshAudio: command == .tempo && (song.projectTime.timebase == .relative || song.tempoMarkersAffectAudio),
                        preservingMediaStorage: true, knownChanged: true)
        } catch { reportControlError(error) }
    }
    public func updateActiveLoopArea() {
        guard snapshot.transport.loop.enabled, snapshot.transport.multiLoop == nil,
              let range = selectedLoopArea() else { return }
        do {
            try executor.execute(.loopStart, target: nil, value: range.lowerBound)
            try executor.execute(.loopEnd, target: nil, value: range.upperBound)
            snapshot.transport.loop.start = range.lowerBound
            snapshot.transport.loop.end = range.upperBound
        } catch { message = error.localizedDescription }
    }
    public var selectedLoopArea: () -> ClosedRange<Double>? = { nil }
    public func audioOutputDisconnected(_ notice: String) {
        cancelPendingPlayback()
        do {
            try executor.execute(.stopAll, target: nil, value: 0)
            snapshot = try executor.snapshot()
            audioUpdate(snapshot, audioProjectRevision)
            onStop()
        } catch { message = error.localizedDescription }
        message = notice; modalNotice = notice
    }
    public func send(_ command: ShowCommand, target: UUID? = nil, value: Double = 0) {
        send(command, target: target, value: value, prepareSeek: true)
    }

    // The recording coordinator owns the loop capture epoch and places
    // its cursor before arming. It cannot defer that operation past capture.
    public func seekForRecording(_ position: Double) {
        advanceMediaPreparationGeneration()
        send(.seek, target: nil, value: position, prepareSeek: false)
    }

    #if os(macOS)
    private static let profileTransport = ProcessInfo.processInfo.environment["CATLIVE_PROFILE_LAYOUT"] == "1"
    #endif
    private func send(_ command: ShowCommand, target: UUID?, value: Double, prepareSeek: Bool) {
        guard !ProjectSyncControl.following, command != .clipPitch || tunerInputAllowed else { return }
        if prepareSeek {
            switch command {
            case .seek, .editSeek, .queueBeatSeek, .queueBarSeek, .queueMarkerSeek, .queuePartSeek,
                 .select, .selectRegion, .queueRegion, .queueSection, .next, .previous:
                advanceMediaPreparationGeneration()
            default: break
            }
        }
        #if os(macOS)
        let profile = Self.profileTransport && [.stop, .stopAll, .pause, .play, .seek, .selectRegion].contains(command)
        let began = profile ? ProcessInfo.processInfo.systemUptime : 0
        #endif
        if command == .play && preparingAudio { return }
        if [.pause, .stop, .stopAll, .subPlay, .subStop, .editSeek, .seek, .queueBeatSeek, .queueBarSeek, .queueMarkerSeek, .queuePartSeek, .select, .selectRegion,
            .queueRegion, .queueSection, .next, .previous, .escape].contains(command), preparingAudio {
            cancelPendingPlayback()
        }
        guard (command != .clipGain || !timelineItemVolumeLocked),
              (command != .clipPan || !timelineItemPanLocked), (command != .clipMute || !timelineItemMuteLocked) else { return }
        if command == .tempo { setTempo(value); return }
        let enablingRepeat = command == .toggleLoop && !snapshot.transport.loop.enabled
        let armingPart = command == .queueSection && snapshot.transport.playing && snapshot.transport.queuedSectionMarkerId != target
        if enablingRepeat, rejectOverCapacity(assumingPlayback: true) { return }
        if command.queuesTimelineSeek && snapshot.transport.playing && rejectOverCapacity(at: value) { return }
        if armingPart {
            if rejectOverCapacity() { return }
            let destination = current?.markers?.first(where: { $0.id == target && $0.isSection })?.position
            if let destination, rejectOverCapacity(at: destination) { return }
        }
        var command = command
        if [.selectRegion, .queueRegion].contains(command), let target {
            guard canQueuePlaylistEntry(target) else { return }
            if isPlaylistDuplicate(target) { command = .queueRegion }
        }
        if command == .subPlay, transportFadeout.active {
            transportFadeout.warn("Cancel Fadeout before starting Sub Play."); return
        }
        if [.phase, .masterMono, .volume, .pan, .mute, .solo, .clipMute].contains(command) {
            sendMixer(command, target: target, value: value)
            return
        }
        // Advance the clock without scheduling one obsolete audio update before
        // applying Stop/Pause/Seek. Publish and render only the final command state.
        if isPlaying {
            let now = playbackClock(), elapsed = max(0, now - lastTime)
            advanceTransport(elapsed); lastTime = max(now, lastTime)
            if setlistLiveEnabled, let advanced = try? executor.playbackSnapshot() {
                recordSetlistLivePlayback(before: snapshot.transport, after: advanced.transport, elapsed: elapsed)
            }
        }
        guard [.pause, .stop, .stopAll, .subStop].contains(command) || (canControl() && !finishing) else { return }
        do {
            if command == .play || command == .subPlay {
                do { try validateAudioOutput() }
                catch { message = error.localizedDescription; modalNotice = message; return }
            }
            let previous = (command == .queueRegion || command == .escape) ? try executor.playbackSnapshot().transport : snapshot.transport
            if command == .play, let block = selectedSetlistBlock {
                // Resolve at Play time so edits/reordering keep the audible target
                // consistent with the visible playlist, not chronological grid order.
                let entries = setlistEntries
                guard let index = entries.firstIndex(where: { $0.id == block }),
                      let region = entries.dropFirst(index + 1).compactMap({ entry -> Part? in
                          if case .region(let part, _) = entry { return part }; return nil
                      }).first else { return }
                guard canQueuePlaylistEntry(region.id) else { return }
                try executor.execute(isPlaylistDuplicate(region.id) ? .queueRegion : .selectRegion, target: region.id, value: 0)
                selectedSetlistBlock = nil
            } else if [.editSeek, .seek, .queueBeatSeek, .queueBarSeek, .queueMarkerSeek, .queuePartSeek, .select, .selectRegion, .queueRegion, .queueSection, .next, .previous].contains(command) {
                selectedSetlistBlock = nil
            }
            if command == .toggleLoop, !previous.loop.enabled, let range = selectedLoopArea() {
                try executor.execute(.loopStart, target: nil, value: range.lowerBound)
                try executor.execute(.loopEnd, target: nil, value: range.upperBound)
            }
            if command == .play, !previous.playing, !previous.subPlay.playing, recordingStartDeadline == nil {
                var pending = snapshot
                let stopped = try executor.playbackSnapshot()
                pending.transport = stopped.transport; pending.nextSongId = stopped.nextSongId
                if let preparation = try pendingAudioPreparation(pending, audioProjectRevision) {
                    if snapshot.transport != pending.transport || snapshot.nextSongId != pending.nextSongId {
                        updatingPlaybackSnapshot = true
                        snapshot = pending
                        updatingPlaybackSnapshot = false
                    }
                    preparingAudio = true
                    let generation = UUID(), project = snapshot.project.id
                    playbackPreparationGeneration = generation
                    playbackPreparation = Task { @MainActor [weak self] in
                        await preparation.value
                        guard !Task.isCancelled, let self, self.playbackPreparationGeneration == generation else { return }
                        self.playbackPreparation = nil; self.preparingAudio = false
                        #if os(macOS)
                        if profile {
                            NSLog("CATLIVE_TRANSPORT_WAIT %@ %.1fms", String(describing: command),
                                  (ProcessInfo.processInfo.systemUptime - began) * 1000)
                        }
                        #endif
                        guard self.snapshot.project.id == project, !self.isPlaying else { return }
                        // Recheck the current cursor/revision: an edit while
                        // waiting may have replaced the engine's preparation.
                        self.send(.play, target: target, value: value)
                    }
                    return
                }
            }
            if prepareSeek, previous.playing, let song = current,
               command == .seek || command == .selectRegion {
                let position = command == .seek ? min(song.duration, max(0, value)) : target.flatMap { playlistRegion($0)?.startTime }
                if let position, let preparation = pendingSeekPreparation(snapshot, audioProjectRevision, position) {
                    preparingAudio = true
                    let generation = UUID(), project = snapshot.project.id, songID = song.id, revision = audioProjectRevision
                    playbackPreparationGeneration = generation
                    playbackPreparation = Task { @MainActor [weak self] in
                        await preparation.value
                        guard !Task.isCancelled, let self, self.playbackPreparationGeneration == generation else { return }
                        self.playbackPreparation = nil; self.preparingAudio = false
                        #if os(macOS)
                        if profile {
                            NSLog("CATLIVE_TRANSPORT_WAIT %@ %.1fms", String(describing: command),
                                  (ProcessInfo.processInfo.systemUptime - began) * 1000)
                        }
                        #endif
                        let revisionChanged = self.audioProjectRevision != revision
                        guard self.snapshot.project.id == project, self.snapshot.transport.songId == songID,
                              self.snapshot.transport.playing, !preparation.isCancelled || revisionChanged else { return }
                        self.send(command, target: target, value: value, prepareSeek: revisionChanged)
                    }
                    return
                }
            }
            if command == .subPlay, previous.playing, !previous.subPlay.playing {
                var pending = snapshot
                pending.transport.subPlay.position = executor.subplayPreparationPosition ?? previous.subPlay.position
                if let preparation = try pendingSubplayPreparation(pending, audioProjectRevision) {
                    preparingAudio = true
                    let generation = UUID(), project = snapshot.project.id
                    playbackPreparationGeneration = generation
                    playbackPreparation = Task { @MainActor [weak self] in
                        await preparation.value
                        guard !Task.isCancelled, let self, self.playbackPreparationGeneration == generation else { return }
                        self.playbackPreparation = nil; self.preparingAudio = false
                        guard self.snapshot.project.id == project, self.snapshot.transport.playing,
                              !self.snapshot.transport.subPlay.playing else { return }
                        self.send(.subPlay, target: target, value: value)
                    }
                    return
                }
            }
            try executor.execute(command, target: target, value: value)
            let update = try executor.playbackSnapshot()
            // Only a user transport move hands zoom to the running head. A grid
            // edit can reclaim it without seeking or suspending continuous scroll.
            switch command {
            case .editSeek, .cancelBeatSeek, .stop, .stopAll:
                zoomFollowsPlayback = false
            case .seek, .queueBeatSeek, .subSeek, .selectRegion:
                zoomFollowsPlayback = update.transport.playing || update.transport.subPlay.playing
            default: break
            }
            let cancelledRegionQueue = command == .queueRegion && previous.playing &&
                previous.queuedRegionId != nil && update.transport.queuedRegionId == nil
            let escapedSongQueue = command == .escape && !previous.loop.enabled && previous.queuedSectionMarkerId == nil
            let disabledAuto = (escapedSongQueue || cancelledRegionQueue) && snapshot.project.regionSetlist?.autoAdvance == true
            if cancelledRegionQueue { focusedRegion = nil }
            if disabledAuto { snapshot.project.regionSetlist?.autoAdvance = false; setlistRevision &+= 1 }
            let scheduled = recordingStartDeadline ?? (previous.playing && update.transport.playing ? lastTime : 0)
            lastTime = max(playbackClock(), scheduled)
            var next = snapshot
            next.transport = update.transport; next.nextSongId = update.nextSongId
            updatingPlaybackSnapshot = true
            snapshot = next
            updatingPlaybackSnapshot = false
            if command == .toggleMultiLoopBypass {
                globalDefaults?.set(snapshot.transport.multiLoopsBypassed == true, forKey: Self.multiLoopBypassDefaultsKey)
            }
            applyLoopMixer()
            // At a scheduled REC handoff the available audio lead is measured
            // in buffers. Enqueue sound before revealing and redrawing the grid.
            let scheduledRecording = command == .play && recordingStartDeadline != nil
            if scheduledRecording { audioUpdate(snapshot, audioProjectRevision) }
            if disabledAuto { markChanged(refreshAudio: false, preservingMediaStorage: true) }
            focusPreparedRegion(previous: previous)
            if command == .editSeek || command.queuesTimelineSeek || (command == .queueSection && !snapshot.transport.playing) {
                navigationFocusPosition = nil
                focusTimelineRegion(at: snapshot.transport.editPosition ?? snapshot.transport.position)
            } else if command == .seek || (command == .play && !previous.playing) {
                focusTimelineRegion(at: snapshot.transport.position, preferredRegion: snapshot.transport.regionId, forceReveal: true)
            }
            rememberCursor()
            if isPlaying { startClock() } else { timer?.invalidate(); timer = nil; finishAutomationRecording(); onStop() }
            #if os(macOS)
            let beforeAudio = profile ? ProcessInfo.processInfo.systemUptime : 0
            #endif
            if !scheduledRecording { audioUpdate(snapshot, audioProjectRevision) }
            #if os(macOS)
            let afterAudio = profile ? ProcessInfo.processInfo.systemUptime : 0
            #endif
            if !snapshot.transport.playing || snapshot.transport.songId != transportFadeout.run?.song && transportFadeout.active { cancelTransportFadeout() }
            #if os(macOS)
            if profile {
                let finished = ProcessInfo.processInfo.systemUptime
                let name = command.rawValue
                DispatchQueue.main.async {
                    let queued = ProcessInfo.processInfo.systemUptime - finished
                    NSLog("CATLIVE_TRANSPORT_UI %@ state=%.1fms audio=%.1fms command=%.1fms mainQueue=%.1fms",
                          name, (beforeAudio - began) * 1000, (afterAudio - beforeAudio) * 1000,
                          (finished - began) * 1000, queued * 1000)
                }
            }
            #endif
        } catch { reportControlError(error) }
    }
    /// UI controls act on the selection only when their own track is selected.
    /// MIDI/action commands keep their explicit target semantics through send().
    public func mixerControlTargets(_ target: UUID) -> [Track] {
        let tracks = current?.tracks ?? []
        if let track = tracks.first(where: { $0.id == target }), track.kind.isTeleprompter { return [track] }
        let ids: Set<UUID> = mixerTrackSelection.contains(target) ? mixerTrackSelection : [target]
        return tracks.filter { ids.contains($0.id) && !$0.kind.isTeleprompter }
    }
    /// Adds the other side of every linked stereo pair in `tracks`.
    private func withLinkedPartners(_ tracks: [Track]) -> [Track] {
        let all = current?.tracks ?? []
        var ids = Set(tracks.map(\.id))
        for track in tracks {
            if let partner = linkedPartner(of: track.id, in: all) { ids.insert(partner) }
        }
        return all.filter { ids.contains($0.id) }
    }
    private func linkedPartner(of id: UUID, in tracks: [Track]) -> UUID? {
        guard let partner = tracks.first(where: { $0.id == id })?.stereoLink?.partner,
              tracks.contains(where: { $0.id == partner && $0.stereoLink?.partner == id }) else { return nil }
        return partner
    }
    private struct MixerGesture {
        let project: UUID
        let target: UUID
        let command: ShowCommand
        let tracks: [Track]
        let original: Double
        var equalized = false
    }
    private var mixerGesture: MixerGesture?
    public private(set) var mixerPreviewValues: [UUID: Double] = [:]
    public private(set) var mixerPreviewIsPan = false
    public func sendMixerControl(_ command: ShowCommand, target: UUID?, value: Double = 0, preview: Bool = false, clearAll: Bool = false) {
        if !clearAll, command == .mute {
            let current = automationPlaybackValue(target, kind: .mute)
            if let current, recordAutomationControl(target, target: AutomationTarget(.mute), value: current >= 0.5 ? 0 : 1) {
                endAutomationTouch(target); return
            }
        }
        if !clearAll, command == .volume || command == .pan {
            let parameter = AutomationTarget(command == .volume ? .volume : .pan)
            let normalized = command == .volume ? TrackEnvelope.normalizedGain(value) : (value+1)/2
            if recordAutomationControl(target, target: parameter, value: normalized) {
                if !preview { endAutomationTouch(target) }; return
            }
        }
        guard let target else {
            mixerPreviewValues = [:]; mixerGesture = nil
            if preview {
                if command == .pan { previewMasterPan(value) }
                else if command == .volume { previewTrackVolume(nil, gain: value) }
            } else { send(command, value: value) }
            return
        }
        guard canControl(), !finishing, let source = current?.tracks.first(where: { $0.id == target }) else { return }
        if command == .volume || command == .pan {
            if mixerGesture?.project != snapshot.project.id || mixerGesture?.target != target || mixerGesture?.command != command {
                mixerPreviewValues = [:]
                mixerGesture = MixerGesture(project: snapshot.project.id, target: target, command: command,
                    tracks: mixerControlTargets(target), original: command == .volume ? source.volume : source.pan)
            }
            guard var gesture = mixerGesture else { return }
            if command == .volume && value <= 0 { gesture.equalized = true }
            mixerGesture = gesture
            let all = current?.tracks ?? []
            var values: [UUID: Double] = [:]
            // The touched side leads a linked pair, even when both are selected.
            let ordered = gesture.tracks.sorted { $0.id == target && $1.id != target }
            for track in ordered where values[track.id] == nil {
                let next: Double
                if command == .volume {
                    next = min(pow(10, 12.0 / 20), max(0, gesture.equalized || gesture.original <= 0 ? value : track.volume * value / gesture.original))
                } else { next = min(1, max(-1, track.pan + value - gesture.original)) }
                values[track.id] = next
                if let partner = track.stereoLink?.partner,
                   all.contains(where: { $0.id == partner && $0.stereoLink?.partner == track.id }) {
                    values[partner] = command == .pan ? -next : next
                }
            }
            let previous = Dictionary(uniqueKeysWithValues: all.map { track in
                (track.id, mixerPreviewValues[track.id] ?? (command == .volume ? track.volume : track.pan))
            })
            var applied: [UUID] = []
            do {
                for (id, next) in values where previous[id] != next {
                    try executor.execute(command, target: id, value: next)
                    applied.append(id)
                }
                for id in applied {
                    guard let next = values[id] else { continue }
                    if command == .volume { audioVolume(id, next) } else { audioPan(id, next) }
                }
                mixerPreviewValues = values; mixerPreviewIsPan = command == .pan
                if !preview {
                    var project = snapshot.project
                    for song in project.songs.indices {
                        for index in project.songs[song].tracks.indices {
                            guard let next = values[project.songs[song].tracks[index].id] else { continue }
                            if command == .volume { project.songs[song].tracks[index].volume = next }
                            else { project.songs[song].tracks[index].pan = next }
                        }
                    }
                    mixerGesture = nil
                    guard project != snapshot.project else { return }
                    preservedTimelineEdit = (projectRevision &+ 1, timelineContentRevision)
                    publishingScalarMixerEdit = true
                    snapshot.project = project
                    publishingScalarMixerEdit = false
                    markChanged(refreshAudio: false, preservingMediaStorage: true,
                                updateAudio: false, knownChanged: true)
                }
            } catch {
                for id in applied.reversed() { if let old = previous[id] { try? executor.execute(command, target: id, value: old) } }
                message = error.localizedDescription; mixerGesture = nil
            }
            return
        }
        guard command == .mute || command == .solo || command == .phase else { send(command, target: target, value: value); return }
        mixerGesture = nil
        func state(_ track: Track) -> Bool {
            command == .mute ? track.mute : (command == .solo ? track.solo : track.phaseInverted == true)
        }
        let clear = clearAll && (command == .mute || command == .solo)
        let desired = clear ? false : !state(source)
        let chosen = clear ? (current?.tracks ?? []) : mixerControlTargets(target)
        // A linked stereo pair mutes and solos together.
        let targets = (command == .phase ? chosen : withLinkedPartners(chosen)).filter { state($0) != desired }
        guard !targets.isEmpty else { return }
        var applied: [Track] = []
        do {
            for track in targets { try executor.execute(command, target: track.id, value: 0); applied.append(track) }
            var project = snapshot.project
            let ids = Set(targets.map(\.id))
            for song in project.songs.indices {
                for index in project.songs[song].tracks.indices where ids.contains(project.songs[song].tracks[index].id) {
                    let id = project.songs[song].tracks[index].id
                    if command == .mute { project.songs[song].tracks[index].mute = desired; audioMute(id, desired) }
                    else if command == .solo { project.songs[song].tracks[index].solo = desired; audioSolo(id, desired) }
                    else { project.songs[song].tracks[index].phaseInverted = desired; audioPhase(id, desired) }
                    if var base = loopMixerBase[id] {
                        if command == .mute { base.mute.toggle() }
                        if command == .solo { base.solo.toggle() }
                        loopMixerBase[id] = base
                    }
                }
            }
            publishingScalarMixerEdit = true
            snapshot.project = project
            publishingScalarMixerEdit = false
            markChanged(refreshAudio: false, preservingMediaStorage: true,
                        updateAudio: false, knownChanged: true)
        } catch {
            for track in applied.reversed() { try? executor.execute(command, target: track.id, value: 0) }
            message = error.localizedDescription
        }
    }
    public func soloTrackExclusively(_ target: UUID) {
        setTrackSwitchExclusively(.solo, target: target)
    }
    public func setTrackSwitchExclusively(_ command: ShowCommand, target: UUID) {
        let mute = command == .mute
        guard canControl(), !finishing,
              mute || command == .solo,
              let index = snapshot.project.songs.firstIndex(where: { $0.id == snapshot.transport.songId }),
              let selected = snapshot.project.songs[index].tracks.first(where: { $0.id == target }),
              mute ? selected.kind.supportsTrackMute : selected.kind.supportsTrackSolo else { return }
        let flag: WritableKeyPath<Track, Bool> = mute ? \.mute : \.solo
        let tracks = snapshot.project.songs[index].tracks
        // A linked stereo pair stays on together.
        let partner = linkedPartner(of: target, in: tracks)
        let kept: Set<UUID> = partner.map { [target, $0] } ?? [target]
        let others = tracks.filter { $0[keyPath: flag] && !kept.contains($0.id) }
        let partnerOff = partner.flatMap { id in tracks.first { $0.id == id } }.map { !$0[keyPath: flag] } ?? false
        guard !selected[keyPath: flag] || !others.isEmpty || partnerOff else { return }
        do {
            if mute { try executor.muteTrackExclusively(target) }
            else { try executor.soloTrackExclusively(target) }
            if let partner { try executor.execute(command, target: partner, value: 0) }
            var project = snapshot.project
            for row in project.songs[index].tracks.indices {
                let id = project.songs[index].tracks[row].id
                project.songs[index].tracks[row][keyPath: flag] = kept.contains(id)
                if mute { loopMixerBase[id]?.mute = kept.contains(id) }
                else { loopMixerBase[id]?.solo = kept.contains(id) }
            }
            let apply = mute ? audioMute : audioSolo
            if !selected[keyPath: flag] { apply(target, true) }
            if let partner, partnerOff { apply(partner, true) }
            for track in others { apply(track.id, false) }
            publishingScalarMixerEdit = true
            snapshot.project = project
            publishingScalarMixerEdit = false
            markChanged(refreshAudio: false, preservingMediaStorage: true, updateAudio: false, knownChanged: true)
        } catch { message = error.localizedDescription }
    }
    // Scalar mixer edits update the existing native buses and voices in place.
    private func sendMixer(_ command: ShowCommand, target: UUID?, value: Double) {
        guard (canControl() || (applyingLoopMixer && canExecute())), !finishing else { return }
        guard command != .phase || target != nil else { return }
        do {
            if applyingLoopMixer { try executor.executeAutomation(command, target: target, value: value) }
            else { try executor.execute(command, target: target, value: value) }
            var project = loopMixerProject ?? snapshot.project
            // Transfer ownership of the pending mixer frame before mutation.
            // Otherwise each automatic fader copies the songs/tracks arrays
            // again while the previous pending frame still retains their storage.
            if applyingLoopMixer { loopMixerProject = nil }
            if target == nil {
                if command == .pan {
                    let pan = min(1, max(-1, value))
                    project.masterPan = pan; audioMasterPan(pan)
                }
                if command == .volume {
                    let gain = min(pow(10, 12.0 / 20), max(0, value))
                    project.masterVolume = gain; audioVolume(nil, gain)
                }
                if command == .masterMono {
                    let mono = !(project.masterMono ?? false)
                    project.masterMono = mono; audioMasterMono(mono)
                }
                if command == .solo {
                    let solo = !(project.masterSolo ?? false)
                    project.masterSolo = solo; audioMasterSolo(solo)
                }
                if command == .mute {
                    let muted = !(project.masterMute ?? false)
                    project.masterMute = muted; audioMute(nil, muted)
                }
            } else if let target {
                for song in project.songs.indices {
                    for track in project.songs[song].tracks.indices {
                        if command == .clipMute {
                            if let clip = project.songs[song].tracks[track].clips.firstIndex(where: { $0.id == target }) {
                                let muted = !(project.songs[song].tracks[track].clips[clip].muted ?? false)
                                project.songs[song].tracks[track].clips[clip].muted = muted
                                audioClipMute(target, muted)
                            }
                        } else if project.songs[song].tracks[track].id == target {
                            switch command {
                            case .volume:
                                let gain = min(pow(10, 12.0 / 20), max(0, value))
                                project.songs[song].tracks[track].volume = gain; audioVolume(target, gain)
                            case .phase:
                                let inverted = project.songs[song].tracks[track].phaseInverted != true
                                project.songs[song].tracks[track].phaseInverted = inverted; audioPhase(target, inverted)
                            case .pan:
                                let pan = min(1, max(-1, value))
                                project.songs[song].tracks[track].pan = pan; audioPan(target, pan)
                            case .mute:
                                project.songs[song].tracks[track].mute.toggle()
                                audioMute(target, project.songs[song].tracks[track].mute)
                            case .solo:
                                project.songs[song].tracks[track].solo.toggle()
                                audioSolo(target, project.songs[song].tracks[track].solo)
                            default: break
                            }
                        }
                    }
                }
            }
            synchronizeLinkedControl(command, target: target, value: value, project: &project)
            if applyingLoopMixer { loopMixerProject = project }
            else {
                publishingScalarMixerEdit = true
                snapshot.project = project
                publishingScalarMixerEdit = false
            }
            let id = target ?? MultiLoopTrack.masterID
            if !applyingLoopMixer, var base = loopMixerBase[id] {
                if command == .volume { base.volume = value }
                if command == .mute { base.mute.toggle() }
                if command == .solo { base.solo.toggle() }
                loopMixerBase[id] = base
            }
            if !applyingLoopMixer {
                let trackValue = target.flatMap { id in project.songs.lazy.flatMap(\.tracks).first { $0.id == id } }
                if command == .volume { recordAutomationControl(target, target: AutomationTarget(.volume), value: TrackEnvelope.normalizedGain(value)) }
                if command == .pan { recordAutomationControl(target, target: AutomationTarget(.pan), value: (value+1)/2) }
                if command == .mute { recordAutomationControl(target, target: AutomationTarget(.mute), value: (trackValue?.mute ?? (project.masterMute == true)) ? 1 : 0) }
                endAutomationTouch(target)
            }
            if applyingLoopMixer {
                loopMixerChanged = true
                mixerPlaybackRevision &+= 1
                // M/S changes the grid's muted appearance. Gain-only movement
                // refreshes mixer controls without invalidating waveform tiles.
                if command == .mute || command == .solo { projectRevision &+= 1 }
            } else {
                if command == .volume || command == .pan {
                    preservedTimelineEdit = (projectRevision &+ 1, timelineContentRevision)
                }
                markChanged(refreshAudio: false, preservingMediaStorage: true,
                            updateAudio: false, knownChanged: true)
            }
        } catch { message = error.localizedDescription }
    }
    /// Update the engine while dragging without decoding all waveforms every pixel.
    public func previewTrackVolume(_ track: UUID?, gain: Double) {
        guard canControl(), !finishing else { return }
        if recordAutomationControl(track, target: AutomationTarget(.volume), value: TrackEnvelope.normalizedGain(gain)) { return }
        do { try executor.execute(.volume, target: track, value: gain); audioVolume(track, gain); synchronizeLinkedControl(.volume, target: track, value: gain) }
        catch { message = error.localizedDescription }
    }
    public func previewMasterPan(_ pan: Double) {
        guard canControl(), !finishing, pan.isFinite else { return }
        let value = min(1, max(-1, pan))
        if recordAutomationControl(nil, target: AutomationTarget(.pan), value: (value + 1)/2) { return }
        do { try executor.execute(.pan, target: nil, value: value); audioMasterPan(value) }
        catch { message = error.localizedDescription }
    }
    public func previewTrackPan(_ track: UUID, pan: Double) {
        guard canControl(), !finishing else { return }
        let value = min(1, max(-1, pan))
        if recordAutomationControl(track, target: AutomationTarget(.pan), value: (value + 1)/2) { return }
        do { try executor.execute(.pan, target: track, value: value); audioPan(track, value); synchronizeLinkedControl(.pan, target: track, value: value) }
        catch { message = error.localizedDescription }
    }
    public func previewFX(_ track: UUID?, settings incoming: NativeFXSettings) {
        guard canControl(), !finishing else { return }
        var settings = incoming
        settings.maintainStripBypass()
        do {
            try settings.validate()
            let previous = fxSettings(track)
            guard !settings.addsSecondARAEffect(comparedTo: previous) else {
                message = "This FX chain already has an ARA2 plug-in"
                return
            }
            settings.pinARAEffects()
            for envelope in automation(track).envelopes where envelope.armed {
                if let parameter = envelope.target.native {
                    let value = parameter.currentValue(in: settings)
                    if value != parameter.currentValue(in: previous) {
                        recordAutomationControl(track, target: envelope.target, value: parameter.normalized(value))
                    }
                }
            }
            if let track, let location = trackLocation(track) {
                let row = snapshot.project.songs[location.song].tracks[location.track]
                if row.kind == .standard, row.role.rawValue != "vinhetas", settings.addsInstrument(comparedTo: previous) {
                    let slot = preferredInstrumentMIDIInput()
                    var project = snapshot.project
                    project.songs[location.song].selectMIDIInput(slot, forTrack: location.track, clearLineInput: true)
                    project.songs[location.song].tracks[location.track].fx = settings
                    try executor.applyProjectEdit(project)
                    snapshot.project = project
                    audioMIDIInput(track, slot ?? 0)
                } else {
                    try executor.setFX(track, settings: settings)
                    snapshot.project.songs[location.song].tracks[location.track].fx = settings
                }
            } else {
                try executor.setFX(track, settings: settings)
                if track == nil { snapshot.project.masterFX = settings }
            }
            knownMediaPaths.formUnion(settings.samplePaths)
            effectRevision &+= 1; hasUnsavedChanges = true; pendingFXEdit = true
            if !settings.inserted.isEmpty || !previous.inserted.isEmpty { audioFX(track, settings) }
        } catch { message = error.localizedDescription }
    }
    public func commitFX() {
        endAutomationTouch(nil, all: true)
        guard pendingFXEdit else { return }
        pendingFXEdit = false
        markChanged(refreshAudio: false, preservingMediaStorage: true)
    }
    public func clipFXSettings(_ clip: UUID) -> NativeFXSettings {
        if let settings = snapshot.project.songs.lazy.flatMap(\.tracks).flatMap(\.clips).first(where: { $0.id == clip })?.fx { return settings }
        if let defaults = clipFXDefaults[clip] { return defaults }
        let defaults = NativeFXSettings(); clipFXDefaults[clip] = defaults
        return defaults
    }
    public func previewClipFX(_ clip: UUID, settings incoming: NativeFXSettings) {
        guard canControl(), !finishing else { return }
        var settings = incoming
        settings.pinARAEffects()
        for song in snapshot.project.songs.indices {
            for track in snapshot.project.songs[song].tracks.indices {
                guard let index = snapshot.project.songs[song].tracks[track].clips.firstIndex(where: { $0.id == clip }) else { continue }
                guard snapshot.project.songs[song].tracks[track].kind == .standard || snapshot.project.songs[song].tracks[track].clips[index].isProjectionMedia else { return }
                let previous = snapshot.project.songs[song].tracks[track].clips[index].fx ?? NativeFXSettings()
                guard previous != settings else { return }
                guard !settings.addsSecondARAEffect(comparedTo: previous) else {
                    message = "This FX chain already has an ARA2 plug-in"
                    return
                }
                do {
                    try settings.validateForClip(); try executor.setClipFX(clip, settings: settings)
                    snapshot.project.songs[song].tracks[track].clips[index].fx = settings
                    knownMediaPaths.formUnion(settings.samplePaths)
                    effectRevision &+= 1; hasUnsavedChanges = true; pendingFXEdit = true
                    audioClipFX(clip, settings)
                } catch { message = error.localizedDescription }
                return
            }
        }
    }
    @discardableResult public func insertClipFX(_ clip: UUID, effect: String) -> String? {
        guard canControl(), !finishing, effect == NativeFXSettings.waveLFOName || NativeFXSettings.order.dropFirst().contains(effect) else { return nil }
        var changes: [(UUID, NativeFXSettings, String)] = []
        do {
            for target in clipFXTargets(clip) {
                if effect == NativeFXSettings.waveLFOName {
                    guard let track = current?.tracks.first(where: { $0.clips.contains { $0.id == target } }),
                          let item = track.clips.first(where: { $0.id == target }),
                          item.audioMedia(on: track) != nil else { continue }
                }
                var value = clipFXSettings(target)
                // Independent inserts append after the existing item chain, which
                // can still contain shared stages from older projects.
                let key = value.appendNative(effect, asInstance: !value.effectKeys.isEmpty)
                value = try FXPresetStore.shared.applyingDefault(to: value, effect: key)
                try value.validateForClip()
                changes.append((target, value, key))
            }
        } catch { message = error.localizedDescription; return nil }
        for (target, settings, _) in changes { previewClipFX(target, settings: settings) }
        commitFX()
        guard let key = changes.first(where: { $0.0 == clip })?.2 else { return nil }
        return clipFXSettings(clip).inserted.contains(key) ? key : nil
    }
    public func toggleClipFXBypass(_ clip: UUID, effect: String) {
        var value = clipFXSettings(clip)
        guard value.inserted.contains(effect) else { return }
        value.setEnabled(effect, enabled: !value.isEnabled(effect))
        previewClipFX(clip, settings: value); commitFX(); onProjectEdited()
    }
    public func removeClipFX(_ clip: UUID, effect: String) {
        let current = clipFXSettings(clip)
        guard current.inserted.contains(effect) else { return }
        commitFX()
        if current.externalPlugins?.contains(where: { $0.effectKey == effect && $0.usesARA }) != true {
            do { try prepareForFXChange(nil, clip, [effect]) }
            catch { message = error.localizedDescription; return }
        }
        var value = clipFXSettings(clip)
        guard value.inserted.contains(effect) else { return }
        value.removeEffect(effect)
        previewClipFX(clip, settings: value); commitFX(); onProjectEdited()
    }
    @discardableResult public func reorderClipFX(_ clip: UUID, effect: String, before target: String?) -> String? {
        guard canControl(), !finishing else { return nil }
        commitFX()
        var value = clipFXSettings(clip)
        let previousInstances = Set((value.instances ?? []).map(\.effectKey))
        guard let moved = value.reorderClipEffect(effect, before: target) else { return nil }
        let promoted = Dictionary(uniqueKeysWithValues: (value.instances ?? []).filter {
            !previousInstances.contains($0.effectKey)
        }.map { ($0.kind, $0.effectKey) })
        // Native envelopes address the original stage by name. Move those
        // references with the promoted processor in the same undoable edit.
        if !promoted.isEmpty, let item = current?.tracks.lazy.flatMap(\.clips).first(where: { $0.id == clip }),
           var automation = item.automation {
            for index in automation.envelopes.indices {
                if let original = automation.envelopes[index].target.native?.effect, let key = promoted[original] {
                    automation.envelopes[index].target.native?.effect = key
                }
            }
            if automation != item.automation {
                editProject { project in
                    for song in project.songs.indices { for track in project.songs[song].tracks.indices {
                        if let index = project.songs[song].tracks[track].clips.firstIndex(where: { $0.id == clip }) {
                            project.songs[song].tracks[track].clips[index].fx = value
                            project.songs[song].tracks[track].clips[index].automation = automation
                        }
                    } }
                }
                return clipFXSettings(clip) == value ? moved : nil
            }
        }
        previewClipFX(clip, settings: value); commitFX(); onProjectEdited()
        return clipFXSettings(clip) == value ? moved : nil
    }
    public func updateClipFX(_ clip: UUID, effect: String, settings: NativeFXSettings) {
        let current = clipFXSettings(clip)
        guard current.inserted.contains(effect) else { return }
        previewClipFX(clip, settings: current.merging(effect: effect, from: settings))
    }
    public func removeAllClipFX(_ id: UUID) {
        guard canControl(), !finishing else { return }
        let changes = clipFXTargets(id).compactMap { target -> (UUID, NativeFXSettings)? in
            var value = clipFXSettings(target)
            guard !value.inserted.isEmpty else { return nil }
            for effect in value.inserted { value.removeEffect(effect) }
            return (target, value)
        }
        guard !changes.isEmpty else { return }
        commitFX()
        do { for (target, _) in changes { try prepareForFXChange(nil, target, clipFXSettings(target).inserted) } }
        catch { message = error.localizedDescription; return }
        for (target, settings) in changes { previewClipFX(target, settings: settings) }
        commitFX(); onProjectEdited()
    }
    public func toggleClipFXAllBypass(_ clip: UUID) {
        guard canControl(), !finishing,
              let anchor = current?.tracks.lazy.flatMap(\.clips).first(where: { $0.id == clip }) else { return }
        let bypassed = anchor.fxBypassed != true
        let targets = Set(clipFXTargets(clip))
        var changed = false
        for song in snapshot.project.songs.indices {
            for track in snapshot.project.songs[song].tracks.indices {
                for index in snapshot.project.songs[song].tracks[track].clips.indices {
                    let item = snapshot.project.songs[song].tracks[track].clips[index]
                    guard targets.contains(item.id), item.fxBypassed != bypassed else { continue }
                    do {
                        try executor.setClipFXBypass(item.id, bypassed: bypassed)
                        snapshot.project.songs[song].tracks[track].clips[index].fxBypassed = bypassed
                        effectRevision &+= 1; changed = true
                        audioClipFXBypass(item.id, bypassed)
                    } catch { message = error.localizedDescription }
                }
            }
        }
        if changed { markChanged(refreshAudio: false) }
    }
    public func setMIDIInput(_ track: UUID, slot: Int) {
        guard canControl(), !finishing, (0...6).contains(slot), let location = trackLocation(track) else { return }
        let selected = slot == 0 ? nil : slot
        let previous = snapshot.project.songs[location.song].tracks[location.track]
        guard previous.role.rawValue != "vinhetas" else { return }
        guard previous.midiInput != selected || (selected != nil && previous.kind == .standard && previous.inputPatch != OutputPatch.none) else { return }
        do {
            try executor.setMIDIInput(track, slot: slot)
            if previous.kind == .standard { snapshot.project.songs[location.song].selectMIDIInput(selected, forTrack: location.track) }
            else { snapshot.project.songs[location.song].tracks[location.track].midiInput = selected }
            audioMIDIInput(track, slot)
            markChanged(refreshAudio: false, preservingMediaStorage: true)
        } catch { message = error.localizedDescription }
    }
    public func setTrackMIDIOutput(_ ids: Set<UUID>, device: TrackMIDIDevice?, channel: Int = 0) {
        guard (0...16).contains(channel), !ids.isEmpty, let songID = current?.id else { return }
        editProject { project in
            guard let song = project.songs.firstIndex(where: { $0.id == songID }) else { return }
            for index in project.songs[song].tracks.indices {
                let track = project.songs[song].tracks[index]
                if ids.contains(track.id), track.kind == .standard, track.role.rawValue != "vinhetas" {
                    project.songs[song].tracks[index].midiOutputDevice = device
                    project.songs[song].tracks[index].midiOutputChannel = channel == 0 ? nil : channel
                }
            }
        }
    }
    public func setMIDIChannel(_ track: UUID, channel: Int) {
        guard canControl(), !finishing else { return }
        guard let location = trackLocation(track), snapshot.project.songs[location.song].tracks[location.track].midiChannel != (channel == 0 ? nil : channel) else { return }
        do {
            try executor.setMIDIChannel(track, channel: channel)
            snapshot.project.songs[location.song].tracks[location.track].midiChannel = channel == 0 ? nil : channel
            audioMIDIChannel(track, channel)
            markChanged(refreshAudio: false)
        }
        catch { message = error.localizedDescription }
    }
    /// I button. The Rec options keep their own Monitor On/Off.
    public func setInputMonitoring(_ track: UUID, enabled: Bool) {
        editMonitoring(track) { try self.executor.setInputMonitoring($0, enabled: enabled) } change: {
            $0.recordingMonitoring = $0.monitorsRecording
            $0.inputMonitoring = enabled
        }
    }
    /// Monitor On/Off in the Rec options. It never turns the I button on or off.
    public func setRecordingMonitoring(_ track: UUID, enabled: Bool) {
        editMonitoring(track) { try self.executor.setRecordingMonitoring($0, enabled: enabled) } change: { $0.recordingMonitoring = enabled }
    }
    private func editMonitoring(_ track: UUID, apply: (UUID) throws -> Void, change: (inout Track) -> Void) {
        guard canControl(), !finishing, let location = trackLocation(track) else { return }
        guard !snapshot.project.songs[location.song].tracks[location.track].receivesMain else { return }
        // A linked stereo pair monitors its input together.
        let tracks = snapshot.project.songs[location.song].tracks
        let ids = [track] + (linkedPartner(of: track, in: tracks).map { [$0] } ?? [])
        do {
            for id in ids {
                guard let row = snapshot.project.songs[location.song].tracks.firstIndex(where: { $0.id == id }),
                      !snapshot.project.songs[location.song].tracks[row].receivesMain else { continue }
                try apply(id)
                change(&snapshot.project.songs[location.song].tracks[row])
            }
            markChanged()
        } catch { message = error.localizedDescription }
    }
    public func setRecordingChannels(_ track: UUID, channel: Int) {
        guard canControl(), !finishing, TrackRecordingMode(rawValue: channel) != nil else { return }
        guard let location = trackLocation(track),
              channel != 0 || !snapshot.project.songs[location.song].tracks[location.track].receivesMain,
              snapshot.project.songs[location.song].tracks[location.track].recordingChannels != channel else { return }
        do {
            try executor.setRecordingChannels(track, channel: channel)
            let row = snapshot.project.songs[location.song].tracks[location.track]
            if channel == TrackRecordingMode.midi.rawValue, row.kind == .standard, row.role.rawValue != "vinhetas" {
                let slot = row.midiInput ?? preferredInstrumentMIDIInput()
                if let slot, row.midiInput != slot {
                    try executor.setMIDIInput(track, slot: slot)
                    audioMIDIInput(track, slot)
                }
                snapshot.project.songs[location.song].selectMIDIInput(slot, forTrack: location.track, clearLineInput: true)
            }
            snapshot.project.songs[location.song].tracks[location.track].recordingChannels = channel
            markChanged(refreshAudio: false)
        }
        catch { message = error.localizedDescription }
    }
    public func automationPlaybackValue(_ track: UUID?, kind: AutomationTarget.Kind) -> Double? {
        automationPlaybackValue(track, kind: kind, settings: automation(track))
    }
    private func automationPlaybackValue(_ track: UUID?, kind: AutomationTarget.Kind, settings: TrackAutomation) -> Double? {
        guard settings.enabled, settings.mode != .trimRead,
              let envelope = settings.active.first(where: { $0.target.kind == kind }) else { return nil }
        let transport = timelinePlaybackTransport
        let position = transport.subPlay.playing ? transport.subPlay.position : transport.playing ? transport.position : transport.editPosition ?? transport.position
        return automationTouched[track ?? MultiLoopTrack.masterID]?[envelope.id] ?? envelope.value(at: position)
    }
    private func automationControlValue(_ track: UUID?, envelope: TrackEnvelope) -> Double {
        let row = track.flatMap { id in current?.tracks.first { $0.id == id } }
        switch envelope.target.kind {
        case .volume: return TrackEnvelope.normalizedGain(row?.volume ?? snapshot.project.masterVolume ?? 1)
        case .pan: return ((row?.pan ?? snapshot.project.masterPan ?? 0)+1)/2
        case .mute: return (row?.mute ?? (snapshot.project.masterMute == true)) ? 1 : 0
        case .nativeFX:
            if let parameter = envelope.target.native { return parameter.normalized(parameter.currentValue(in: fxSettings(track))) }
            return envelope.defaultValue
        case .externalFX: return envelope.defaultValue
        }
    }
    public func automation(_ track: UUID?) -> TrackAutomation {
        let id = track ?? MultiLoopTrack.masterID
        if let pending = automationRecording[id] { return pending }
        return track.flatMap { id in snapshot.project.songs.lazy.flatMap(\.tracks).first { $0.id == id }?.automation }
            ?? (track == nil ? snapshot.project.masterAutomation : nil) ?? TrackAutomation()
    }
    public func toggleAutomationLanes(_ track: UUID) {
        guard let row = current?.tracks.first(where: { $0.id == track }) else { return }
        var settings = automation(track)
        settings.toggleLanes(volume: row.volume, volumeName: "Volume")
        setAutomation(track, settings: settings)
    }
    public var canToggleAllTrackAutomationLanes: Bool {
        current?.tracks.contains { $0.kind == .standard } == true
    }
    public var allTrackAutomationLanesVisible: Bool {
        guard let tracks = current?.tracks else { return false }
        var found = false
        for track in tracks where track.kind == .standard {
            guard track.automation?.visibleEnvelopes.isEmpty == false else { return false }
            found = true
        }
        return found
    }
    public func toggleAllTrackAutomationLanes() {
        let tracks = current?.tracks ?? []
        toggleAutomationLanes(Set(tracks.lazy.filter { $0.kind == .standard }.map(\.id)))
    }
    public func toggleAutomationLanes(_ targets: Set<UUID>) {
        guard canControl(), !finishing, !targets.isEmpty, let songID = current?.id else { return }
        finishAutomationRecording()
        var project = snapshot.project
        guard let song = project.songs.firstIndex(where: { $0.id == songID }) else { return }
        let tracks = project.songs[song].tracks
        let eligible = tracks.indices.filter { tracks[$0].kind == .standard && targets.contains(tracks[$0].id) }
        guard !eligible.isEmpty else { return }
        let showLanes = eligible.contains { tracks[$0].automation?.visibleEnvelopes.isEmpty != false }
        do {
            for index in eligible {
                let track = tracks[index]
                var settings = track.automation ?? TrackAutomation()
                let visible = !settings.visibleEnvelopes.isEmpty
                guard visible != showLanes else { continue }
                settings.toggleLanes(volume: track.volume, volumeName: "Volume")
                try settings.validate()
                project.songs[song].tracks[index].automation = settings
            }
            try executor.applyProjectEdit(project)
            snapshot.project = project; markChanged(); onProjectEdited()
        } catch { message = error.localizedDescription }
    }
    public func setAutomation(_ track: UUID?, settings: TrackAutomation) {
        guard canControl(), !finishing else { return }
        do {
            try settings.validate()
            finishAutomationRecording()
            var project = snapshot.project
            if let track {
                guard let location = trackLocation(track) else { return }
                project.songs[location.song].tracks[location.track].automation = settings
            } else { project.masterAutomation = settings }
            guard project != snapshot.project else { return }
            try executor.applyProjectEdit(project)
            snapshot.project = project; markChanged(); onProjectEdited()
        } catch { message = error.localizedDescription }
    }
    @discardableResult public func recordAutomationControl(_ track: UUID?, target: AutomationTarget, value: Double) -> Bool {
        guard isPlaying, value.isFinite, canControl() else { return false }
        let settings = automation(track)
        guard settings.enabled, settings.mode.writes,
              let envelope = settings.active.first(where: { $0.target.key == target.key && $0.armed }) else { return false }
        let id = track ?? MultiLoopTrack.masterID
        automationTouched[id, default: [:]][envelope.id] = min(1, max(0, value))
        audioAutomationOverride(track, envelope.id, value)
        recordAutomationFrame()
        return true
    }
    public func endAutomationTouch(_ track: UUID?, all: Bool = false) {
        recordAutomationFrame()
        let ids = all ? Array(automationTouched.keys) : [track ?? MultiLoopTrack.masterID]
        for id in ids {
            let track: UUID? = id == MultiLoopTrack.masterID ? nil : id
            if automation(track).mode == .touch {
                for envelope in automationTouched[id]?.keys ?? Dictionary<UUID, Double>().keys {
                    audioAutomationOverride(track, envelope, nil); automationLastWritten[envelope] = nil
                }
                automationTouched[id] = nil
            }
        }
    }
    private func recordAutomationFrame() {
        guard isPlaying else { return }
        if automationRecordingRevision != projectRevision {
            automationRecordingPlan = (current?.tracks ?? []).compactMap { row in row.automation.flatMap { $0.enabled && $0.mode.writes ? (row.id, $0) : nil } }
            if let master = snapshot.project.masterAutomation, master.enabled, master.mode.writes { automationRecordingPlan.append((MultiLoopTrack.masterID, master)) }
            automationRecordingRevision = projectRevision
        }
        guard !automationRecordingPlan.isEmpty else { return }
        let time = max(0, snapshot.transport.subPlay.playing ? snapshot.transport.subPlay.position : snapshot.transport.position)
        for (id, configured) in automationRecordingPlan {
            var settings = automationRecording[id] ?? configured
            var changed = false
            for index in settings.envelopes.indices where settings.lanesVisible != false && settings.envelopes[index].visible && settings.envelopes[index].armed && settings.envelopes[index].enabled {
                let envelope = settings.envelopes[index], touched = automationTouched[id]?[envelope.id]
                guard settings.mode == .write || touched != nil else { continue }
                let value = touched ?? automationControlValue(id == MultiLoopTrack.masterID ? nil : id, envelope: envelope)
                let previous = automationLastWritten[envelope.id]
                settings.envelopes[index].write(from: previous, to: time, value: value)
                automationLastWritten[envelope.id] = time
                audioAutomationOverride(id == MultiLoopTrack.masterID ? nil : id, envelope.id, value)
                changed = true
            }
            if changed {
                automationRecording[id] = settings
                automationRecordingSequence &+= 1
                hasUnsavedChanges = true
            }
        }
    }
    public func finishAutomationRecording() {
        guard !automationRecording.isEmpty else { return }
        var project = snapshot.project
        for (id, recorded) in automationRecording {
            var settings = recorded
            if settings.mode == .write { settings.mode = .trimRead }
            if id == MultiLoopTrack.masterID { project.masterAutomation = settings }
            else if let location = trackLocation(id) { project.songs[location.song].tracks[location.track].automation = settings }
            for envelope in settings.envelopes { audioAutomationOverride(id == MultiLoopTrack.masterID ? nil : id, envelope.id, nil) }
        }
        do {
            try project.validate(); try executor.applyProjectEdit(project)
            automationRecording.removeAll(); automationTouched.removeAll(); automationLastWritten.removeAll()
            snapshot.project = project; markChanged(); onProjectEdited()
        } catch { message = error.localizedDescription }
    }
    private func discardAutomationRecording() {
        for id in Set(automationRecording.keys).union(automationTouched.keys) {
            let envelopes = Set(automationRecording[id]?.envelopes.map(\.id) ?? [])
                .union(automationTouched[id]?.keys ?? Dictionary<UUID, Double>().keys)
            for envelope in envelopes {
                audioAutomationOverride(id == MultiLoopTrack.masterID ? nil : id, envelope, nil)
            }
        }
        automationRecording.removeAll(); automationTouched.removeAll(); automationLastWritten.removeAll()
        automationRecordingPlan.removeAll(); automationRecordingRevision = nil
    }
    public func fxSettings(_ track: UUID?) -> NativeFXSettings {
        track.flatMap { id in snapshot.project.songs.flatMap(\.tracks).first(where: { $0.id == id })?.fx } ?? (track == nil ? snapshot.project.masterFX : nil) ?? NativeFXSettings()
    }
    /// Persist a preset read from an already running processor. This is not an
    /// FX edit: replaying the captured preset or publishing an old transport
    /// sample to audio here can interrupt playback during Save.
    @discardableResult public func storeCapturedPluginState(_ track: UUID?, clip: UUID? = nil, identifier: String,
                                                           componentState: String?, controllerState: String?, araState: String? = nil) throws -> Bool {
        let location: (song: Int, track: Int, clip: Int)?
        if let clip {
            location = snapshot.project.songs.indices.lazy.compactMap { song in
                self.snapshot.project.songs[song].tracks.indices.lazy.compactMap { track in
                    self.snapshot.project.songs[song].tracks[track].clips.firstIndex(where: { $0.id == clip })
                        .map { (song, track, $0) }
                }.first
            }.first
            guard location != nil else { return false }
        } else {
            location = nil
            if let track, trackLocation(track) == nil { return false }
        }
        var settings = clip.map(clipFXSettings) ?? fxSettings(track)
        guard let index = settings.externalPlugins?.firstIndex(where: { $0.id == identifier }) else { return false }
        guard settings.externalPlugins?[index].componentState != componentState ||
                settings.externalPlugins?[index].controllerState != controllerState ||
                (araState != nil && settings.externalPlugins?[index].araState != araState) else { return false }
        settings.externalPlugins?[index].componentState = componentState
        settings.externalPlugins?[index].controllerState = controllerState
        if let araState { settings.externalPlugins?[index].araState = araState }
        do {
            if let clip, let location {
                try settings.validateForClip(); try executor.setClipFX(clip, settings: settings)
                snapshot.project.songs[location.song].tracks[location.track].clips[location.clip].fx = settings
            } else {
                try settings.validate(); try executor.setFX(track, settings: settings)
                if let track, let location = trackLocation(track) {
                    snapshot.project.songs[location.song].tracks[location.track].fx = settings
                } else { snapshot.project.masterFX = settings }
            }
            effectRevision &+= 1; projectRevision &+= 1; hasUnsavedChanges = true
            recordEdit(preservingMediaStorage: true)
            return true
        } catch { hasUnsavedChanges = true; throw error }
    }
    @discardableResult public func insertFX(_ track: UUID?, effect: String) -> String? {
        guard NativeFXSettings.order.contains(effect) || (effect == NativeFXSettings.waveLFOName && current?.tracks.contains(where: { $0.id == track && $0.kind == .standard }) == true),
              track != nil || effect != "Instruments" else { return nil }
        var value = fxSettings(track)
        let key = value.appendNative(effect)
        do { value = try FXPresetStore.shared.applyingDefault(to: value, effect: key) }
        catch { message = error.localizedDescription; return nil }
        previewFX(track, settings: value); commitFX()
        return key
    }
    /// One insertion gesture creates one history entry, regardless of track count.
    @discardableResult public func insertFX(_ targets: [UUID?], effect: String) -> [UUID?: String] {
        guard canControl(), !finishing,
              NativeFXSettings.order.contains(effect) || effect == NativeFXSettings.waveLFOName,
              effect != "Instruments" else { return [:] }
        var inserted: [UUID?: String] = [:]
        for target in targets where inserted[target] == nil {
            if effect == NativeFXSettings.waveLFOName, current?.tracks.contains(where: { $0.id == target && $0.kind == .standard }) != true { continue }
            guard target == nil || snapshot.project.songs.contains(where: { song in song.tracks.contains { $0.id == target } }) else { continue }
            var settings = fxSettings(target)
            let key = settings.appendNative(effect)
            do { settings = try FXPresetStore.shared.applyingDefault(to: settings, effect: key) }
            catch { message = error.localizedDescription; continue }
            previewFX(target, settings: settings)
            if fxSettings(target).inserted.contains(key) { inserted[target] = key }
        }
        commitFX()
        return inserted
    }
    public func toggleFXBypass(_ track: UUID?, effect: String) {
        var value = fxSettings(track)
        guard value.inserted.contains(effect) else { return }
        value.setEnabled(effect, enabled: !value.isEnabled(effect))
        previewFX(track, settings: value); commitFX(); onProjectEdited()
    }
    public func removeFX(_ track: UUID?, effect: String) {
        let current = fxSettings(track)
        guard current.inserted.contains(effect) else { return }
        commitFX()
        if current.externalPlugins?.contains(where: { $0.effectKey == effect && $0.usesARA }) != true {
            do { try prepareForFXChange(track, nil, [effect]) }
            catch { message = error.localizedDescription; return }
        }
        var value = fxSettings(track)
        guard value.inserted.contains(effect) else { return }
        value.removeEffect(effect)
        previewFX(track, settings: value); commitFX(); onProjectEdited()
    }
    public func toggleStripFXBypass(_ track: UUID?, sessionWide: Bool = false) {
        guard canControl(), !finishing else { return }
        let tracks: [UUID?] = sessionWide
            ? [nil] + snapshot.project.songs.flatMap { $0.tracks.filter { $0.kind == .standard }.map { Optional($0.id) } }
            : [track]
        let on = sessionWide ? fxSettings(nil).sessionFXBypassed != true : fxSettings(track).mixerBypassRestore == nil
        commitFX()
        do {
            for id in tracks {
                let value = fxSettings(id)
                if !value.inserted.isEmpty { try prepareForFXChange(id, nil, value.inserted) }
            }
        } catch { message = error.localizedDescription; return }
        for id in tracks {
            let previous = fxSettings(id)
            var value = previous
            if !sessionWide || on || value.bypassAppliedBySession == true {
                value.setStripBypass(on, fromSession: sessionWide)
            }
            if sessionWide && id == nil { value.sessionFXBypassed = on ? true : nil }
            if value != previous { previewFX(id, settings: value) }
        }
        commitFX(); onProjectEdited()
    }

    /// A selected track targets the selection; Master and unselected tracks stay independent.
    public func changeMixerFX(_ target: UUID?, remove: Bool = false) {
        guard canControl(), !finishing else { return }
        let targets: [UUID?] = target.map { mixerControlTargets($0).filter { $0.kind == .standard }.map { Optional($0.id) } } ?? [nil]
        let populated = targets.filter { !fxSettings($0).inserted.isEmpty }
        guard !populated.isEmpty else { return }
        let bypass = !populated.allSatisfy { fxSettings($0).allBypassed }
        commitFX()
        do {
            for track in populated { try prepareForFXChange(track, nil, fxSettings(track).inserted) }
        } catch { message = error.localizedDescription; return }
        for track in populated {
            var value = fxSettings(track)
            if remove { value = NativeFXSettings() }
            else { value.setAllBypassed(bypass) }
            previewFX(track, settings: value)
        }
        commitFX(); onProjectEdited()
    }
    public func reorderFX(_ track: UUID?, effect: String, before target: String?) {
        var value = fxSettings(track)
        guard value.reorderTrackEffect(effect, before: target) else { return }
        previewFX(track, settings: value); commitFX(); onProjectEdited()
    }

    public func copyMixerFX(_ track: UUID) {
        guard canControl(), !finishing,
              let row = current?.tracks.first(where: { $0.id == track && $0.supportsMixerComponents }),
              let effects = row.fx?.effectKeys, !effects.isEmpty else { return }
        commitFX()
        do {
            try prepareForFXChange(track, nil, effects)
            mixerFXClipboard = (snapshot.project.id, fxSettings(track))
        } catch { message = error.localizedDescription }
    }

    public func pasteMixerFX(_ track: UUID) {
        guard canControl(), !finishing, let copied = mixerFXClipboard, copied.project == snapshot.project.id,
              current?.tracks.contains(where: { $0.id == track && $0.supportsMixerComponents }) == true else { return }
        commitFX()
        do {
            let existing = fxSettings(track).inserted
            if !existing.isEmpty { try prepareForFXChange(track, nil, existing) }
            var result = fxSettings(track)
            for effect in copied.settings.effectKeys {
                if copied.settings.araEffectKeys.contains(effect), !result.araEffectKeys.isEmpty { continue }
                _ = try result.insertEffectCopy(effect, from: copied.settings, before: nil, master: false, preserveStripBypass: true)
            }
            try result.validate()
            previewFX(track, settings: result)
            if fxSettings(track).inserted == result.inserted { commitFX(); onProjectEdited() }
        } catch { message = error.localizedDescription }
    }

    /// A mixer slot drag copies a processor, including its live editor state.
    /// Capture before the history boundary so undo never restores a stale preset.
    @discardableResult public func copyFX(from source: UUID?, effect: String, to destination: UUID?, before target: String?) -> String? {
        guard canControl(), !finishing,
              source == nil || current?.tracks.contains(where: { $0.id == source && $0.kind == .standard }) == true,
              destination == nil || current?.tracks.contains(where: { $0.id == destination && $0.kind == .standard }) == true,
              fxSettings(source).inserted.contains(effect),
              target == nil || fxSettings(destination).inserted.contains(target!) else { return nil }
        commitFX()
        do {
            try prepareForFXChange(source, nil, [effect])
            try prepareForFXChange(destination, nil, fxSettings(destination).inserted)
            let original = fxSettings(source)
            var result = fxSettings(destination)
            guard let key = try result.insertEffectCopy(effect, from: original, before: target, master: destination == nil) else { return nil }
            try result.validate()
            previewFX(destination, settings: result); commitFX(); onProjectEdited()
            return fxSettings(destination).inserted.contains(key) ? key : nil
        } catch { message = error.localizedDescription; return nil }
    }
    public func updateFX(_ track: UUID?, effect: String, settings: NativeFXSettings) {
        let current = fxSettings(track)
        guard current.inserted.contains(effect) else { return }
        previewFX(track, settings: current.merging(effect: effect, from: settings))
    }
    /// EQ gesture values reach the running processor before the editor commits
    /// the final value to the project. Armed automation still records live.
    public func previewEQEditorGesture(_ track: UUID?, clip: UUID?, effect: String, settings: NativeFXSettings) {
        guard canControl(), !finishing else { return }
        let current: NativeFXSettings
        if let clip { current = clipFXSettings(clip) }
        else if let track {
            guard let location = trackLocation(track) else { return }
            current = snapshot.project.songs[location.song].tracks[location.track].fx ?? NativeFXSettings()
        } else { current = snapshot.project.masterFX ?? NativeFXSettings() }
        guard current.kind(of: effect) == "EQ", current.inserted.contains(effect) else { return }
        var next = current.merging(effect: effect, from: settings)
        if let clip { audioClipFX(clip, next) }
        else if automation(track).envelopes.contains(where: { $0.armed && $0.target.native?.effect == effect }) {
            if next != current { previewFX(track, settings: next) }
        } else {
            next.maintainStripBypass()
            audioFX(track, next)
        }
    }
    public func setRecording(_ track: UUID, input: OutputPatch, format: String) {
        guard canControl(), !finishing else { return }
        guard let location = trackLocation(track) else { return }
        let previous = snapshot.project.songs[location.song].tracks[location.track]
        guard previous.inputPatch != input || previous.recordingFormat != format else { return }
        do {
            try executor.setRecording(track, input: input, format: format)
            snapshot.project.songs[location.song].selectLineInput(input, forTrack: location.track)
            snapshot.project.songs[location.song].tracks[location.track].recordingFormat = format
            if input.firstChannel > 0 {
                if previous.midiInput != nil { audioMIDIInput(track, 0) }
                if let partner = previous.stereoLink?.partner { audioMIDIInput(partner, 0) }
            }
            markChanged(refreshAudio: false)
        }
        catch { message = error.localizedDescription }
    }
    public func setRecordingStage(_ track: UUID, postFader: Bool? = nil, postFX: Bool? = nil, output: Bool? = nil) {
        guard canControl(), !finishing else { return }
        let ids = Set(mixerControlTargets(track).filter { $0.kind == .standard }.map(\.id))
        var project = snapshot.project
        for song in project.songs.indices {
            for index in project.songs[song].tracks.indices where ids.contains(project.songs[song].tracks[index].id) {
                if let output { project.songs[song].tracks[index].recordingOutput = output }
                if let postFader { project.songs[song].tracks[index].recordingPostFader = postFader }
                if let postFX { project.songs[song].tracks[index].recordingPostFX = postFX }
            }
        }
        guard project != snapshot.project else { return }
        do {
            try executor.applyProjectEdit(project); snapshot = try executor.snapshot()
            markChanged(refreshAudio: false, preservingMediaStorage: true); onProjectEdited()
        } catch { message = error.localizedDescription }
    }
    public func setRecordingFormat(_ track: UUID, format: String?) {
        guard canControl(), !finishing, format == nil || ["wav", "wav32", "mp3"].contains(format!) else { return }
        let ids = Set(mixerControlTargets(track).filter { $0.kind == .standard }.map(\.id))
        var project = snapshot.project
        for song in project.songs.indices {
            for index in project.songs[song].tracks.indices where ids.contains(project.songs[song].tracks[index].id) {
                project.songs[song].tracks[index].recordingFormat = format
            }
        }
        guard project != snapshot.project else { return }
        do {
            try executor.applyProjectEdit(project); snapshot = try executor.snapshot()
            markChanged(refreshAudio: false, preservingMediaStorage: true); onProjectEdited()
        } catch { message = error.localizedDescription }
    }
    /// Changing the input must not silently replace an Advanced format choice.
    public func setRecordingInput(_ track: UUID, input: OutputPatch) {
        guard canControl(), !finishing, let location = trackLocation(track) else { return }
        let previous = snapshot.project.songs[location.song].tracks[location.track]
        guard previous.kind == .standard, previous.role.rawValue != "vinhetas",
              previous.inputPatch != input || (input.firstChannel > 0 && previous.midiInput != nil) else { return }
        do {
            try input.validate(allowMaster: false, allowNone: true)
            var project = snapshot.project
            project.songs[location.song].selectLineInput(input, forTrack: location.track)
            try executor.applyProjectEdit(project); snapshot.project = project
            if input.firstChannel > 0 {
                if previous.midiInput != nil { audioMIDIInput(track, 0) }
                if let partner = previous.stereoLink?.partner { audioMIDIInput(partner, 0) }
            }
            markChanged(refreshAudio: false, preservingMediaStorage: true); onProjectEdited()
        } catch { message = error.localizedDescription }
    }
    public func setTimecode(_ track: UUID, settings: TimecodeSettings) {
        guard canControl(), !finishing else { return }
        guard let location = trackLocation(track), snapshot.project.songs[location.song].tracks[location.track].kind == .timecode,
              snapshot.project.songs[location.song].tracks[location.track].timecode != settings else { return }
        do {
            try settings.validate(); try executor.setTimecode(track, settings: settings)
            snapshot.project.songs[location.song].tracks[location.track].timecode = settings
            for item in snapshot.project.songs[location.song].tracks[location.track].clips.indices where !snapshot.project.songs[location.song].tracks[location.track].clips[item].isProjectionMedia {
                snapshot.project.songs[location.song].tracks[location.track].clips[item].name = "TIMECODE"
            }
            markChanged(refreshAudio: false)
        }
        catch { message = error.localizedDescription }
    }
    public func insertSeparatedStems(_ tracks: [Track], song: UUID, sourceTrack: UUID, original: AudioClip, project: UUID) throws {
        guard canControl(), !finishing, snapshot.project.id == project else {
            throw ProjectError.invalid("The destination project is no longer available.")
        }
        var updated = snapshot.project
        try updated.insertSeparatedStems(tracks, song: song, sourceTrack: sourceTrack, original: original)
        try executor.applyProjectEdit(updated)
        snapshot = try executor.snapshot()
        markChanged(); onProjectEdited()
    }
    public func insertLyrics(_ documents: [JLLyricsDocument], at start: Double, song: UUID, project: UUID) throws {
        guard canControl(), !finishing, snapshot.project.id == project,
              let index = snapshot.project.songs.firstIndex(where: { $0.id == song }) else {
            throw ProjectError.invalid("The destination project is no longer available.")
        }
        var updated = snapshot.project
        let owner = updated.songs[index].regionOwner(at: start)
        for document in documents { try updated.songs[index].insertLyrics(document, at: start, region: owner) }
        try updated.validate()
        try executor.applyProjectEdit(updated)
        snapshot = try executor.snapshot()
        markChanged(); onProjectEdited()
    }
    public func insertAudioTracks(_ tracks: [Track], song: UUID, project: UUID) throws {
        guard canControl(), !finishing, snapshot.project.id == project,
              let index = snapshot.project.songs.firstIndex(where: { $0.id == song }) else {
            throw ProjectError.invalid("The destination project is no longer available.")
        }
        var tracks = tracks
        let arrangement = snapshot.project.songs[index]
        var names = GridItemNames(arrangement.tracks)
        let importEnd = tracks.flatMap(\.clips).map { $0.startTime + $0.duration }.max()
        var tempo = AudioTempoPrograms(song: arrangement, until: importEnd)
        for row in tracks.indices { for item in tracks[row].clips.indices {
            var clip = tracks[row].clips[item]
            clip.name = names.allocate(clip.name)
            clip.regionOwnerID = arrangement.regionOwner(at: clip.startTime)
            tempo.preserveImportedRate(of: &clip)
            tracks[row].clips[item] = clip
        } }
        try executor.insertAudioTracks(tracks, song: song)
        for track in tracks {
            if let destination = snapshot.project.songs[index].tracks.firstIndex(where: { $0.id == track.id }) {
                snapshot.project.songs[index].tracks[destination].clips += track.clips
            } else { snapshot.project.songs[index].tracks.append(track) }
            for clip in track.clips { snapshot.project.songs[index].duration = max(snapshot.project.songs[index].duration, clip.startTime + clip.duration) }
        }
        markChanged()
    }
    public func addRecordedClip(_ clip: AudioClip, track: UUID) {
        do {
            guard let songIndex = snapshot.project.songs.firstIndex(where: { $0.tracks.contains { $0.id == track } }),
                  let trackIndex = snapshot.project.songs[songIndex].tracks.firstIndex(where: { $0.id == track }) else {
                throw ProjectError.invalid("Unknown recording track")
            }
            var clip = clip
            // MIDI takes already froze their attachment, including nil, at capture start.
            if clip.midi == nil { clip.regionOwnerID = snapshot.project.songs[songIndex].regionOwner(at: clip.startTime) }
            try executor.addRecordedClip(clip, track: track)
            snapshot.project.songs[songIndex].tracks[trackIndex].clips.append(clip)
            snapshot.project.songs[songIndex].duration = max(snapshot.project.songs[songIndex].duration, clip.startTime + clip.duration)
            // The new take shares the existing project media and introduces only its own paths.
            if let path = clip.audioFile?.path { knownMediaPaths.insert(path) }
            if let fx = clip.fx { knownMediaPaths.formUnion(fx.samplePaths) }
            markChanged(preservingMediaStorage: true, knownChanged: true)
        }
        catch { message = "Recording saved, but could not insert item: " + error.localizedDescription }
    }
    @discardableResult public func addMIDIItem(track: UUID, start: Double? = nil, duration: Double? = nil) -> UUID? {
        guard canControl(), !finishing, let current, let row = current.tracks.first(where: { $0.id == track }), row.kind == .standard else { return nil }
        let position = max(0, start ?? snapshot.transport.editPosition ?? snapshot.transport.position)
        let section = current.tempoSection(at: position)
        let bpm = section.bpm(at: position)
        let length = duration ?? (60 / bpm * section.quartersPerBar)
        guard position.isFinite, length.isFinite, length > 0 else { return nil }
        var clip = AudioClip(id: UUID(), name: "MIDI", startTime: position, duration: length, regionOwnerID: current.regionOwner(at: position))
        let rate = current.tempoAudioSegments(clip).first?.audioRate ?? 1
        clip.midi = MIDIItem(sourceBPM: bpm / rate)
        editProject { project in
            guard let song = project.songs.firstIndex(where: { $0.id == current.id }),
                  let index = project.songs[song].tracks.firstIndex(where: { $0.id == track }) else { return }
            project.songs[song].tracks[index].clips.append(clip)
            project.songs[song].duration = max(project.songs[song].duration, position + length)
        }
        guard self.current?.tracks.contains(where: { $0.clips.contains(where: { $0.id == clip.id }) }) == true else { return nil }
        send(.editSeek, value: position + length)
        return clip.id
    }
    public func insertMIDIItem(selectedTrack: UUID?, selectedItems: Set<UUID>) {
        guard let song = current else { return }
        let tracks = song.tracks.filter { $0.kind == .standard && $0.role.rawValue != "vinhetas" }
        let target = (selectedTrack ?? selectedTrackForActions).flatMap { id in tracks.first { $0.id == id } }
            ?? tracks.first { $0.clips.contains { selectedItems.contains($0.id) } }
        guard let target else {
            modalNotice = "Select a track to insert a MIDI item."
            return
        }
        _ = addMIDIItem(track: target.id)
    }
    public func setMIDIItem(_ id: UUID, midi: MIDIItem) {
        do { try midi.validate() } catch { message = error.localizedDescription; return }
        editProject { project in
            for song in project.songs.indices { for track in project.songs[song].tracks.indices {
                if let clip = project.songs[song].tracks[track].clips.firstIndex(where: { $0.id == id && $0.midi != nil }) {
                    let original = project.songs[song].tracks[track].clips[clip]
                    let previous = Dictionary(uniqueKeysWithValues: (original.midi?.notes ?? []).map { ($0.id, $0) })
                    let changedEnd = midi.notes.filter { previous[$0.id] != $0 }.map(\.end).max()
                    project.songs[song].tracks[track].clips[clip].midi = midi
                    if let changedEnd {
                        let duration = max(original.duration, (changedEnd * 60 / midi.sourceBPM - original.sourceOffset) / original.audioRate)
                        project.songs[song].tracks[track].clips[clip].duration = duration
                        project.songs[song].duration = max(project.songs[song].duration, original.startTime + duration)
                    }
                    return
                }
            } }
        }
    }
    @discardableResult public func addTextItem(track: UUID) -> UUID? {
        guard canControl(), !finishing,
              let song = snapshot.project.songs.firstIndex(where: { $0.id == snapshot.transport.songId }),
              let row = snapshot.project.songs[song].tracks.firstIndex(where: { $0.id == track }),
              snapshot.project.songs[song].tracks[row].kind.isText else { return nil }
        let position = snapshot.transport.editPosition ?? snapshot.transport.position
        guard position.isFinite, position >= 0 else { return nil }
        let kind = snapshot.project.songs[song].tracks[row].kind
        let clip = AudioClip(id: UUID(), name: kind.title, startTime: position, duration: 10, text: "")
        guard snapshot.project.songs[song].tracks[row].canPlaceItem(start: position, duration: clip.duration) else {
            message = "There is already an item at this position on this track."
            return nil
        }
        do {
            try executor.addRecordedClip(clip, track: track)
            snapshot.project.songs[song].tracks[row].clips.append(clip)
            snapshot.project.songs[song].duration = max(snapshot.project.songs[song].duration, position + clip.duration)
            markChanged()
            send(.editSeek, value: position + clip.duration)
            return clip.id
        } catch { message = error.localizedDescription; return nil }
    }
    @discardableResult public func addFullLyrics(track: UUID, text: String, range: FullLyricsRange, project: UUID, song: UUID) -> Bool {
        guard canControl(), !finishing, snapshot.project.id == project, current?.id == song,
              let s = snapshot.project.songs.firstIndex(where: { $0.id == song }),
              let t = snapshot.project.songs[s].tracks.firstIndex(where: { $0.id == track && $0.kind.isTeleprompter }) else { return false }
        do {
            guard try FullLyricsRange(song: snapshot.project.songs[s], position: (range.start + range.end) / 2) == range else {
                message = "The song changed. Open Add Lyrics again."; return false
            }
            let items = try range.items(text: text)
            var next = snapshot.project
            next.songs[s].tracks[t].clips.append(contentsOf: items)
            next.songs[s].tracks[t].clips.sort { $0.startTime < $1.startTime }
            try executor.applyProjectEdit(next)
            snapshot = try executor.snapshot(); markChanged(); onProjectEdited()
            return true
        } catch { message = error.localizedDescription; return false }
    }
    public func resizeSharedItemBoundary(left: UUID, right: UUID, position: Double) {
        guard canControl(), !finishing, !timelineItemsLocked, let song = current,
              let track = song.tracks.first(where: { row in row.clips.contains { $0.id == left } && row.clips.contains { $0.id == right } }) else { return }
        let originals = track.clips.filter { $0.id == left || $0.id == right }
        let project = snapshot.project.id
        var durations: [UUID: Double] = [:], pending: [(UUID, URL)] = []
        for clip in originals where clip.midi == nil && !clip.isImage {
            if let info = (clip.audioFile ?? track.audioFile).flatMap(itemSourceInfo) {
                if let duration = info.duration { durations[clip.id] = duration }
                else if clip.loopLength == nil { pending.append((clip.id, info.url)) }
            }
        }
        func commit(_ durations: [UUID: Double]) {
            guard !self.timelineItemsLocked, self.snapshot.project.id == project, self.current?.id == song.id,
                  let now = self.current?.tracks.first(where: { $0.id == track.id }),
                  originals.allSatisfy({ now.clips.contains($0) }) else { return }
            self.editProject { $0.resizeSharedItemBoundary(left: left, right: right, position: position, sourceDurations: durations) }
        }
        if pending.isEmpty { commit(durations) }
        else {
            Task {
                for (id, url) in pending {
                    if let duration = try? await AudioFileRead.prepare({ _ in try AudioFileRead.sourceDuration(url) }) { durations[id] = duration }
                }
                commit(durations)
            }
        }
    }
    public func resizeTeleprompterBoundary(selected: Set<UUID>, left: UUID, right: UUID, position: Double) {
        guard !timelineItemsLocked else { return }
        editProject { $0.resizeTeleprompterBoundary(selected: selected, left: left, right: right, position: position) }
    }
    @discardableResult public func renameItem(_ id: UUID, name: String) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canControl(), !finishing, !name.isEmpty else { return false }
        for song in snapshot.project.songs.indices {
            for track in snapshot.project.songs[song].tracks.indices {
                guard let item = snapshot.project.songs[song].tracks[track].clips.firstIndex(where: { $0.id == id }) else { continue }
                guard snapshot.project.songs[song].tracks[track].clips[item].name != name else { return true }
                do {
                    try executor.setClipName(id, name: name)
                    snapshot.project.songs[song].tracks[track].clips[item].name = name
                    markChanged(refreshAudio: false); onProjectEdited()
                    return true
                } catch { message = error.localizedDescription; return false }
            }
        }
        return false
    }
    @discardableResult public func updateTextItem(_ id: UUID, text: String) -> Bool {
        guard canControl(), !finishing else { return false }
        for song in snapshot.project.songs.indices {
            for track in snapshot.project.songs[song].tracks.indices where snapshot.project.songs[song].tracks[track].kind.isText {
                guard let item = snapshot.project.songs[song].tracks[track].clips.firstIndex(where: { $0.id == id }) else { continue }
                guard snapshot.project.songs[song].tracks[track].clips[item].text != text else { return true }
                do {
                    try executor.setClipText(id, text: text)
                    // Editing this small field keeps waveform arrays and both clocks
                    // untouched, without encoding the rest of the project.
                    snapshot.project.songs[song].tracks[track].clips[item].text = text
                    markChanged(refreshAudio: false)
                    return true
                } catch { message = error.localizedDescription; return false }
            }
        }
        return false
    }
    public func editMasterColor(_ color: UInt32) {
        guard canControl(), !finishing, color <= 0xffffff, snapshot.project.masterColor != color else { return }
        do {
            try executor.editMasterColor(color)
            snapshot.project.masterColor = color
            markChanged(refreshAudio: false); onProjectEdited()
        } catch { message = error.localizedDescription }
    }
    public func editTrack(_ id: UUID, name: String, color: UInt32) {
        guard canControl(), !finishing else { return }
        guard let location = trackLocation(id) else { return }
        let previous = snapshot.project.songs[location.song].tracks[location.track]
        let finalName = previous.role.rawValue == "vinhetas" ? "VINHETAS-FX" : previous.fixedName ?? name
        guard previous.name != finalName || previous.color != color else { return }
        do {
            try executor.editTrack(id, name: finalName, color: color)
            snapshot.project.songs[location.song].tracks[location.track].name = finalName
            snapshot.project.songs[location.song].tracks[location.track].color = color
            markChanged(refreshAudio: false); onProjectEdited()
        }
        catch { message = error.localizedDescription }
    }
    public func renameMixerTrack(_ id: UUID, name: String, project: UUID) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canControl(), !finishing, snapshot.project.id == project, !name.isEmpty,
              let location = trackLocation(id), snapshot.project.songs[location.song].id == current?.id else { return }
        let previous = snapshot.project.songs[location.song].tracks[location.track]
        guard previous.fixedName == nil, previous.role.rawValue != "vinhetas", previous.name != name else { return }
        do {
            try executor.renameTrack(id, name: name)
            snapshot.project.songs[location.song].tracks[location.track].name = name
            markChanged(refreshAudio: false, preservingMediaStorage: true, updateAudio: false, knownChanged: true)
            onProjectEdited()
        } catch { message = error.localizedDescription }
    }
    public func randomizeTrackColors(_ ids: Set<UUID>, project: UUID) {
        guard canControl(), !finishing, snapshot.project.id == project, !ids.isEmpty,
              let currentSong = current?.id,
              let song = snapshot.project.songs.firstIndex(where: { $0.id == currentSong }) else { return }
        do {
            let colors = try executor.randomizeTrackColors(currentSong, tracks: ids)
            guard !colors.isEmpty else { return }
            var next = snapshot.project
            for row in next.songs[song].tracks.indices {
                if let color = colors[next.songs[song].tracks[row].id] { next.songs[song].tracks[row].color = color }
            }
            snapshot.project = next
            markChanged(refreshAudio: false, preservingMediaStorage: true, updateAudio: false, knownChanged: true)
            onProjectEdited()
        } catch { message = error.localizedDescription }
    }
    /// Save track artwork outside Undo; name/color retain their existing history.
    public func editTrackDetails(_ ids: Set<UUID>, name: String?, color: UInt32?,
                                 instrumentIcon: String?, project: UUID) {
        guard canControl(), !finishing, snapshot.project.id == project,
              !ids.isEmpty, color == nil || color! <= 0xffffff else { return }
        var next = snapshot.project
        var updatedIcons: Set<UUID> = []
        for song in next.songs.indices {
            let groupMains = Set(next.songs[song].tracks.compactMap(\.parentTrackID))
            for index in next.songs[song].tracks.indices where ids.contains(next.songs[song].tracks[index].id) {
                var track = next.songs[song].tracks[index]
                if ids.count == 1, let name, track.fixedName == nil, track.role.rawValue != "vinhetas" {
                    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    track.name = trimmed
                }
                if let color { track.color = color }
                if !groupMains.contains(track.id), instrumentIcon != Track.groupInstrumentIconID,
                   track.instrumentIcon != instrumentIcon {
                    track.instrumentIcon = instrumentIcon
                    updatedIcons.insert(track.id)
                }
                next.songs[song].tracks[index] = track
            }
        }
        guard next != snapshot.project else { return }
        do {
            tick(); try executor.applyProjectEdit(next)
            snapshot = try executor.snapshot()
            history?.setTrackInstrumentIcon(updatedIcons, icon: instrumentIcon)
            markChanged(refreshAudio: false, preservingMediaStorage: true); onProjectEdited()
        } catch { message = error.localizedDescription }
    }
    public func setStemLayout(_ stacked: Bool?, tracks ids: Set<UUID>) {
        guard let song = current?.id else { return }
        editProject { draft in
            guard let i = draft.songs.firstIndex(where: { $0.id == song }) else { return }
            for j in draft.songs[i].tracks.indices where ids.contains(draft.songs[i].tracks[j].id) {
                draft.songs[i].tracks[j].stackedStems = stacked
            }
        }
    }
    public func stemPreferencesChanged() {
        projectRevision &+= 1
        audioProjectRevision &+= 1
        preparePlayback()
    }
    public func cycleStackedStem(on id: UUID, at time: Double) -> UUID? {
        guard let location = trackLocation(id), let song = current, song.id == snapshot.project.songs[location.song].id else { return nil }
        var front: UUID?
        let success = editProject(refreshAudio: false) { draft in
            front = draft.songs[location.song].tracks[location.track].cycleOverlappingStems(at: time)
        }
        return success ? front : nil
    }
    public func hiddenTrackMixerComponents(_ ids: Set<UUID>) -> Int {
        (current?.tracks ?? []).reduce(0) { mask, track in
            ids.contains(track.id) ? mask | track.mixerComponentMask : mask
        }
    }

    public func toggleTrackMixerComponents(_ ids: Set<UUID>, mask: Int, showWhenMixed: Bool = false) {
        guard canControl(), !finishing, let songID = current?.id, !ids.isEmpty, mask > 0,
              let song = snapshot.project.songs.firstIndex(where: { $0.id == songID }) else { return }
        var next = snapshot.project
        let rows = next.songs[song].tracks.indices.compactMap { row -> (row: Int, mask: Int, hidden: Int)? in
            let track = next.songs[song].tracks[row]
            let applicable = track.applicableMixerComponentMask(mask)
            guard ids.contains(track.id), applicable != 0 else { return nil }
            return (row, applicable, track.mixerComponentMask)
        }
        let restore = showWhenMixed
            ? rows.contains { $0.hidden & $0.mask != 0 }
            : rows.allSatisfy { $0.hidden & $0.mask == $0.mask }
        var masks: [UUID: Int] = [:]
        for (row, mask, _) in rows {
            let track = next.songs[song].tracks[row]
            let current = track.hiddenMixerComponents ?? 0
            let hidden = restore ? current & ~mask : current | mask
            guard hidden != current else { continue }
            masks[track.id] = hidden
            next.songs[song].tracks[row].hiddenMixerComponents = hidden == 0 ? nil : hidden
        }
        guard !masks.isEmpty else { return }
        do {
            try executor.setTrackMixerComponents(songID, masks: masks)
            snapshot.project = next
            markChanged(refreshAudio: false, preservingMediaStorage: true, updateAudio: false, knownChanged: true)
        } catch { message = error.localizedDescription }
    }

    /// Called once when a native row-height drag finishes. Preview lives in the grid.
    public func setTrackHeightScale(_ id: UUID, scale: Double, project: UUID, song: UUID) {
        guard canControl(), !finishing, snapshot.project.id == project, current?.id == song,
              TrackHeightGeometry.isValidScale(scale), let location = trackLocation(id),
              snapshot.project.songs[location.song].id == song else { return }
        let value: Double? = abs(scale - 1) < 0.000001 ? nil : scale
        guard snapshot.project.songs[location.song].tracks[location.track].heightScale != value else { return }
        do {
            try executor.setTrackHeight(song, track: id, scale: value ?? 1)
            var next = snapshot.project
            next.songs[location.song].tracks[location.track].heightScale = value
            publishTrackHeights(next)
        } catch { message = error.localizedDescription }
    }
    private var lastHeightWheel: (session: UUID, song: UUID, tracks: Set<UUID>, revision: UInt64, time: TimeInterval)?
    public func setTrackHeightScales(_ scales: [UUID: Double], project: UUID, song: UUID) {
        guard !scales.isEmpty, !finishing, canControl(), snapshot.project.id == project, current?.id == song,
              let index = snapshot.project.songs.firstIndex(where: { $0.id == song }),
              scales.values.allSatisfy(TrackHeightGeometry.isValidScale) else { return }
        var next = snapshot.project
        var changed: [UUID: Double] = [:]
        for row in next.songs[index].tracks.indices {
            let track = next.songs[index].tracks[row]
            if let scale = scales[track.id], abs(scale - (track.heightScale ?? 1)) > 0.000001 {
                next.songs[index].tracks[row].heightScale = scale == 1 ? nil : scale
                changed[track.id] = scale
            }
        }
        guard !changed.isEmpty else { return }
        do {
            try executor.setTrackHeights(song, scales: changed)
            let now = ProcessInfo.processInfo.systemUptime, ids = Set(scales.keys)
            let continuing = lastHeightWheel.map {
                $0.session == projectSessionID && $0.song == song && $0.tracks == ids &&
                $0.revision == projectRevision && now - $0.time < 0.22
            } ?? false
            publishTrackHeights(next, continuing: continuing)
            lastHeightWheel = (projectSessionID, song, ids, projectRevision, now)
        } catch { message = error.localizedDescription }
    }
    public func resetTrackHeightScales(project: UUID, song: UUID) {
        guard snapshot.project.id == project, current?.id == song, !finishing,
              let index = snapshot.project.songs.firstIndex(where: { $0.id == song }),
              snapshot.project.songs[index].tracks.contains(where: { $0.heightScale != nil }), canControl() else { return }
        do {
            try executor.setTrackHeight(song, track: nil, scale: 1)
            var next = snapshot.project
            for row in next.songs[index].tracks.indices where next.songs[index].tracks[row].heightScale != nil {
                next.songs[index].tracks[row].heightScale = nil
            }
            publishTrackHeights(next)
        } catch { message = error.localizedDescription }
    }
    private func publishTrackHeights(_ project: Project, continuing: Bool = false) {
        preservedTimelineEdit = (projectRevision &+ 1, timelineContentRevision)
        snapshot.project = project
        if continuing {
            history?.continueMetadataGesture(project)
            projectRevision &+= 1
            hasUnsavedChanges = true
        } else {
            markChanged(refreshAudio: false, preservingMediaStorage: true, updateAudio: false, knownChanged: true)
        }
        onProjectEdited()
    }
    /// Color-only batch: keep names and audio untouched and create one undo step.
    public func editTrackColors(_ ids: Set<UUID>, color: UInt32, project: UUID) {
        guard canControl(), !finishing, snapshot.project.id == project,
              color <= 0xffffff, !ids.isEmpty else { return }
        var updated = snapshot.project
        var changed = false
        defer {
            if changed {
                snapshot.project = updated
                markChanged(refreshAudio: false); onProjectEdited()
            }
        }
        do {
            for song in updated.songs.indices {
                for track in updated.songs[song].tracks.indices {
                    let previous = updated.songs[song].tracks[track]
                    guard ids.contains(previous.id), previous.color != color else { continue }
                    try executor.editTrack(previous.id, name: previous.name, color: color)
                    updated.songs[song].tracks[track].color = color
                    changed = true
                }
            }
        } catch {
            // Reflect every successful backend command even if a later command fails;
            // that partial batch is still reversible with a single Undo.
            message = error.localizedDescription
        }
    }
    public func setTrackRouting(_ ids: Set<UUID>, receive: Bool, slot: Int, other: UUID?) {
        guard slot >= 0 else { return }
        editTrackRouting(ids) { routing in
            if receive {
                while routing.receives.count <= slot { routing.receives.append(nil) }
                if other == MultiLoopTrack.masterID {
                    routing.mainReceiveSlot = slot
                    routing.receives[slot] = nil
                } else {
                    if routing.mainReceiveSlot == slot { routing.mainReceiveSlot = nil }
                    routing.receives[slot] = other
                }
            } else {
                while routing.transmitters.count <= slot { routing.transmitters.append(nil) }
                routing.transmitters[slot] = other
            }
        }
    }
    public func removeMixerRoutes(owner: UUID?, receive: Bool, peer: UUID? = nil) {
        guard let song = current else { return }
        let connected = song.mixerRoutePeers(owner: owner, receive: receive)
        let peers = peer.map { connected.intersection([$0]) } ?? connected
        guard !peers.isEmpty else { return }
        guard let owner else {
            editTrackRouting(peers) { $0.mainReceiveSlot = nil }
            return
        }
        // Older projects can describe a connection at just one end.
        let affected = peers.subtracting([MultiLoopTrack.masterID]).union([owner])
        editRouting(for: affected) { id, routing in
            let incoming = id == owner ? receive : !receive
            let removed: Set<UUID> = id == owner ? peers : [owner]
            if incoming {
                routing.receives = routing.receives.map { $0.flatMap { removed.contains($0) ? nil : $0 } }
                if id == owner, removed.contains(MultiLoopTrack.masterID) { routing.mainReceiveSlot = nil }
            } else {
                routing.transmitters = routing.transmitters.map { $0.flatMap { removed.contains($0) ? nil : $0 } }
            }
        }
    }

    public func setMainSend(from previous: UUID?, to destination: UUID?) {
        guard previous != destination, let song = current else { return }
        let receivers = song.tracks.filter(\.receivesMain)
        if let previous, !receivers.contains(where: { $0.id == previous }) { return }
        if let destination, !song.tracks.contains(where: { $0.id == destination && $0.kind == .standard && !$0.receivesMain }) { return }
        let nextOrder = (receivers.compactMap { $0.routing?.mainSendOrder }.max() ?? -1) + 1
        let order = receivers.first(where: { $0.id == previous })?.routing?.mainSendOrder ?? nextOrder
        editRouting(for: Set([previous, destination].compactMap { $0 })) { id, routing in
            if id == previous {
                routing.mainReceiveSlot = nil
                routing.mainSendOrder = nil
            } else {
                let index = routing.receives.firstIndex(where: { $0 == nil }) ?? routing.receives.count
                if index == routing.receives.count { routing.receives.append(nil) }
                routing.mainReceiveSlot = index
                routing.mainSendOrder = order
            }
        }
    }
    public func setTrackSendTap(_ source: UUID, destination: UUID, tap: TrackSendTap) {
        let edge = TrackConnection(source: source, destination: destination)
        guard current?.trackConnections.contains(edge) == true else { return }
        editTrackRouting([source]) { routing in
            if !routing.transmitters.contains(destination) { routing.transmitters.append(destination) }
            routing.setSendTap(tap, to: destination)
        }
    }
    /// Which input pair of the destination the send feeds: 3+4 reaches the
    /// sidechain of the destination's plugins.
    public func setTrackSendChannel(_ source: UUID, destination: UUID, channel: TrackSendChannel) {
        let edge = TrackConnection(source: source, destination: destination)
        guard current?.trackConnections.contains(edge) == true else { return }
        editTrackRouting([source]) { routing in
            if !routing.transmitters.contains(destination) { routing.transmitters.append(destination) }
            routing.setSendChannel(channel, to: destination)
        }
    }
    public func setTrackSendGain(_ edge: TrackConnection, gain: Double, preview: Bool = false) {
        guard gain.isFinite, let song = current,
              let source = song.tracks.first(where: { $0.id == edge.source }),
              source.routing?.sendTap(to: edge.destination).isPreFader == true,
              source.routing?.transmitters.contains(edge.destination) == true else { return }
        let level = min(1, max(0, gain))
        guard canControl(), !finishing else { return }
        if preview {
            audioSendGain(edge, level)
            return
        }
        let previous = source.routing?.sendGain(to: edge.destination) ?? 1
        if level != previous {
            editTrackRouting([edge.source]) { routing in
                routing.setSendGain(level, to: edge.destination)
            }
        }
        restoreTrackSendGain(edge)
    }
    public func restoreTrackSendGain(_ edge: TrackConnection) {
        guard let source = current?.tracks.first(where: { $0.id == edge.source }),
              source.routing?.transmitters.contains(edge.destination) == true else { return }
        audioSendGain(edge, source.routing?.sendGain(to: edge.destination) ?? 1)
    }
    public func addTrackRoute(_ ids: Set<UUID>, receive: Bool) {
        editTrackRouting(ids) { routing in
            if receive { routing.receives.append(nil) } else { routing.transmitters.append(nil) }
        }
    }
    public func removeTrackRoute(_ ids: Set<UUID>, receive: Bool, slot: Int) {
        editTrackRouting(ids) { routing in
            if receive, routing.receives.indices.contains(slot) {
                routing.receives.remove(at: slot)
                if let main = routing.mainReceiveSlot, main >= slot { routing.mainReceiveSlot = main == slot ? nil : main - 1 }
            } else if !receive, routing.transmitters.indices.contains(slot) {
                routing.transmitters.remove(at: slot)
            }
        }
    }
    private func editTrackRouting(_ ids: Set<UUID>, change: (inout TrackRouting) -> Void) {
        editRouting(for: ids) { _, routing in change(&routing) }
    }
    private func editRouting(for ids: Set<UUID>, change: (UUID, inout TrackRouting) -> Void) {
        guard canControl(), !finishing, var song = current else { return }
        var edits: [UUID: TrackRouting] = [:]
        for index in song.tracks.indices where ids.contains(song.tracks[index].id) && song.tracks[index].kind == .standard {
            var routing = song.tracks[index].routing ?? TrackRouting(receives: [], transmitters: [])
            change(song.tracks[index].id, &routing)
            if routing.mainReceiveSlot == nil { routing.mainSendOrder = nil }
            if routing != song.tracks[index].routing { edits[song.tracks[index].id] = routing }
        }
        guard !edits.isEmpty else { return }
        edits = song.applyReciprocalRouting(edits)
        for index in song.tracks.indices where edits[song.tracks[index].id] != nil && song.tracks[index].receivesMain {
            song.tracks[index].inputMonitoring = false
            if song.tracks[index].recordingChannels == 0 { song.tracks[index].recordingChannels = 2 }
        }
        do {
            try song.validateTrackRouting(); try executor.setTrackRouting(edits)
            for index in snapshot.project.songs.indices where snapshot.project.songs[index].id == song.id { snapshot.project.songs[index] = song }
            audioRouting(edits); recordEdit(); projectRevision &+= 1; hasUnsavedChanges = true
        } catch { message = error.localizedDescription }
    }
    public func toggleMatrixPatch(source: UUID?, destination: MatrixPatchDestination) {
        guard canControl(), !finishing else { return }
        switch destination {
        case .output(let patch):
            guard patch.firstChannel >= 0, source != nil || patch.firstChannel > 0 else { return }
            if let source, current?.tracks.contains(where: { $0.id == source && ($0.kind == .standard || $0.kind == .click) }) != true { return }
            let previous = source.flatMap { id in current?.tracks.first { $0.id == id }?.outputPatches } ?? snapshot.project.masterOutputPatches
            let next = previous.containsDestination(patch) ? previous.filter { $0.destination != patch.destination } : previous.filter { $0.destination != .none } + [patch]
            setOutputPatches(track: source, patches: next)
        case .track(let destination):
            guard let source, var song = current else { return }
            let before = song
            do {
                try song.toggleMatrixConnection(source: source, destination: destination)
                var next = snapshot.project
                guard let index = next.songs.firstIndex(where: { $0.id == song.id }) else { return }
                next.songs[index] = song
                try executor.applyProjectEdit(next)
                snapshot.project = next
                var routes: [UUID: TrackRouting] = [:]
                for (old, track) in zip(before.tracks, song.tracks) where old.routing != track.routing {
                    routes[track.id] = track.routing ?? TrackRouting()
                }
                if !routes.isEmpty { audioRouting(routes) }
                for (old, track) in zip(before.tracks, song.tracks) where old.outputPatches != track.outputPatches {
                    audioPatches(track.id, track.outputPatches)
                }
                recordEdit(); projectRevision &+= 1; hasUnsavedChanges = true
            } catch { message = error.localizedDescription }
        }
    }
    public func applyMatrixPatch(_ changes: [(source: UUID?, destination: MatrixPatchDestination)], enabled: Bool) {
        guard canControl(), !finishing, !changes.isEmpty,
              var song = current, let index = snapshot.project.songs.firstIndex(where: { $0.id == song.id }) else { return }
        let before = song
        var next = snapshot.project
        func edited(_ patches: [OutputPatch], patch: OutputPatch) -> [OutputPatch] {
            if enabled { return patches.containsDestination(patch) ? patches : patches.filter { $0.destination != .none } + [patch] }
            return patches.filter { $0.destination != patch.destination }
        }
        do {
            for change in changes {
                switch change.destination {
                case .output(let patch):
                    guard patch.firstChannel >= 0 else { continue }
                    if let source = change.source,
                       let row = song.tracks.firstIndex(where: { $0.id == source && ($0.kind == .standard || $0.kind == .click) }) {
                        song.tracks[row].outputs = edited(song.tracks[row].outputPatches, patch: patch)
                        song.tracks[row].patch = nil; song.tracks[row].secondaryPatch = nil
                    } else if change.source == nil, patch.firstChannel > 0 {
                        next.masterOutputs = edited(next.masterOutputPatches, patch: patch)
                        next.masterPatch = nil; next.masterSecondaryPatch = nil
                    }
                case .track(let destination):
                    guard let source = change.source else { continue }
                    try song.setMatrixConnection(source: source, destination: destination, enabled: enabled)
                }
            }
            next.songs[index] = song
            guard next != snapshot.project else { return }
            try song.validateTrackRouting()
            let master = next.masterOutputPatches == snapshot.project.masterOutputPatches ? nil : next.masterOutputPatches
            try executor.applyProjectEdit(next)
            snapshot.project = next
            var routes: [UUID: TrackRouting] = [:]
            var outputs: [UUID: [OutputPatch]] = [:]
            for (old, track) in zip(before.tracks, song.tracks) {
                if old.routing != track.routing { routes[track.id] = track.routing ?? TrackRouting() }
                if old.outputPatches != track.outputPatches { outputs[track.id] = track.outputPatches }
            }
            if let audioMatrixPatch {
                audioMatrixPatch(routes, outputs, master)
            } else {
                if !routes.isEmpty { audioRouting(routes) }
                for (id, patches) in outputs { audioPatches(id, patches) }
                if let master { audioPatches(nil, master) }
            }
            recordEdit(); projectRevision &+= 1; hasUnsavedChanges = true
        } catch { message = error.localizedDescription }
    }
    public func setOutputPatches(track: UUID?, patches: [OutputPatch]) {
        guard canControl(), !finishing else { return }
        let location = track.flatMap(trackLocation)
        guard track == nil || location != nil else { return }
        let previous = location.map { snapshot.project.songs[$0.song].tracks[$0.track].outputPatches } ?? snapshot.project.masterOutputPatches
        guard previous != patches else { return }
        do {
            for patch in patches { try patch.validate(allowMaster: track != nil, allowGroup: location.map { snapshot.project.songs[$0.song].tracks[$0.track].parentTrackID != nil } ?? false, allowNone: true) }
            if let location {
                var song = snapshot.project.songs[location.song]
                song.tracks[location.track].outputs = patches
                try song.validateTrackRouting()
            }
            try executor.setOutputPatches(track: track, patches: patches)
            if let location {
                snapshot.project.songs[location.song].tracks[location.track].outputs = patches
                snapshot.project.songs[location.song].tracks[location.track].patch = nil
                snapshot.project.songs[location.song].tracks[location.track].secondaryPatch = nil
            } else {
                snapshot.project.masterOutputs = patches
                snapshot.project.masterPatch = nil; snapshot.project.masterSecondaryPatch = nil
            }
            audioPatches(track, patches); recordEdit(); projectRevision &+= 1; hasUnsavedChanges = true
        } catch { message = error.localizedDescription }
    }
    public func setOutputPatch(track: UUID?, patch: OutputPatch, slot: Int = 0) {
        guard canControl(), !finishing else { return }
        guard slot >= 0 else { return }
        if let row = track.flatMap({ id in current?.tracks.first { $0.id == id } }), row.outputs != nil || slot > 1 || patch.sourceChannel != .stereo {
            var values = row.outputPatches; while values.count <= slot { values.append(.none) }; values[slot] = patch
            setOutputPatches(track: track, patches: values); return
        } else if track == nil && (snapshot.project.masterOutputs != nil || slot > 1 || patch.sourceChannel != .stereo) {
            var values = snapshot.project.masterOutputPatches; while values.count <= slot { values.append(.none) }; values[slot] = patch
            setOutputPatches(track: nil, patches: values); return
        }
        let location = track.flatMap(trackLocation)
        guard track == nil || location != nil else { return }
        let previous: OutputPatch
        if let location {
            let row = snapshot.project.songs[location.song].tracks[location.track]
            previous = slot == 0 ? row.primaryOutput : row.secondaryOutput
        } else {
            previous = slot == 0 ? snapshot.project.masterPatch ?? .stereo : snapshot.project.masterSecondaryPatch ?? .none
        }
        guard previous != patch else { return }
        do {
            if let location {
                var song = snapshot.project.songs[location.song]
                if slot == 0 { song.tracks[location.track].patch = patch } else { song.tracks[location.track].secondaryPatch = patch }
                try song.validateTrackRouting()
            }
            try executor.setOutputPatch(track: track, patch: patch, slot: slot)
            if let location {
                if slot == 0 { snapshot.project.songs[location.song].tracks[location.track].patch = patch }
                else { snapshot.project.songs[location.song].tracks[location.track].secondaryPatch = patch }
            } else if slot == 0 { snapshot.project.masterPatch = patch }
            else { snapshot.project.masterSecondaryPatch = patch }
            audioPatch(track, patch, slot)
            markChanged(refreshAudio: false)
        }
        catch { message = error.localizedDescription }
    }
    private func synchronizeLinkedControl(_ command: ShowCommand, target: UUID?, value: Double) {
        var project = snapshot.project
        synchronizeLinkedControl(command, target: target, value: value, project: &project)
        if project != snapshot.project { snapshot.project = project }
    }
    private func synchronizeLinkedControl(_ command: ShowCommand, target: UUID?, value: Double, project: inout Project) {
        guard [.volume, .pan, .mute, .solo].contains(command), let target,
              let song = project.songs.firstIndex(where: { $0.tracks.contains(where: { $0.id == target }) }),
              let track = project.songs[song].tracks.firstIndex(where: { $0.id == target }),
              let link = project.songs[song].tracks[track].stereoLink,
              let other = project.songs[song].tracks.firstIndex(where: { $0.id == link.partner && $0.stereoLink?.partner == target }) else { return }
        if command == .mute || command == .solo {
            // The partner takes the same state, so a later edit of it is idempotent.
            let flag: WritableKeyPath<Track, Bool> = command == .mute ? \.mute : \.solo
            let on = project.songs[song].tracks[track][keyPath: flag]
            guard project.songs[song].tracks[other][keyPath: flag] != on else { return }
            if applyingLoopMixer { try? executor.executeAutomation(command, target: link.partner, value: 0) }
            else { try? executor.execute(command, target: link.partner, value: 0) }
            project.songs[song].tracks[other][keyPath: flag] = on
            if command == .mute { audioMute(link.partner, on) } else { audioSolo(link.partner, on) }
            if var base = loopMixerBase[link.partner], !applyingLoopMixer {
                if command == .mute { base.mute = on } else { base.solo = on }
                loopMixerBase[link.partner] = base
            }
        } else if command == .volume {
            let gain = min(pow(10, 12.0 / 20), max(0, value))
            project.songs[song].tracks[other].volume = gain
            audioVolume(link.partner, gain)
        } else {
            let pan = -min(1, max(-1, value))
            project.songs[song].tracks[other].pan = pan
            audioPan(link.partner, pan)
        }
    }
    public func linkTracks(_ ids: Set<UUID>, defaultInput: Int, color: UInt32) {
        guard let song = current, song.linkableTracks(ids) != nil else { return }
        editProject { project in
            guard let index = project.songs.firstIndex(where: { $0.id == song.id }) else { return }
            let top = project.songs[index].tracks.first { ids.contains($0.id) }!
            project.songs[index].linkTracks(ids, firstInput: max(1, top.inputPatch?.firstChannel ?? defaultInput), color: color)
        }
    }
    public func unlinkTracks(_ id: UUID) {
        editProject { project in for song in project.songs.indices { project.songs[song].unlinkTracks(id) } }
    }
    public func canCreateTrackGroup(_ id: UUID, selection: Set<UUID>? = nil) -> Bool {
        let selected = selection ?? mixerTrackSelection
        guard selected.count > 1, selected.contains(id), let song = current,
              let parent = song.tracks.first(where: { $0.id == id }), parent.kind == .standard,
              parent.role.rawValue != "vinhetas", parent.stereoLink == nil else { return false }
        let ancestors = TrackHierarchy(song.tracks).ancestors(of: id)
        return song.tracks.contains { $0.id != id && selected.contains($0.id) &&
            $0.kind == .standard && $0.role.rawValue != "vinhetas" &&
            ($0.stereoLink == nil || $0.stereoLink.map { selected.contains($0.partner) } == true) && !ancestors.contains($0.id) }
    }
    public func createTrackGroup(_ id: UUID) {
        guard canControl(), !finishing, let song = current else { return }
        do {
            var project = snapshot.project
            let targets = mixerTrackSelection.contains(id) && mixerTrackSelection.count > 1 ? mixerTrackSelection : [id]
            try project.createTrackGroup(id, song: song.id, selection: targets)
            editProject { $0 = project }
        } catch { message = error.localizedDescription }
    }
    public func groupTracks(_ ids: Set<UUID>) {
        guard canControl(), !finishing, ids.count > 1, current?.tracks.contains(where: { ids.contains($0.id) && $0.stereoLink != nil }) != true else { return }
        do { try executor.groupTracks(Array(ids)); snapshot = try executor.snapshot(); markChanged() }
        catch { message = error.localizedDescription }
    }
    public func canDropTrack(_ track: UUID, on target: UUID, after: Bool = false) -> Bool {
        guard track != target, let song = current,
              song.tracks.contains(where: { $0.id == track && $0.kind == .standard }),
              song.tracks.contains(where: { $0.id == target && $0.kind == .standard }),
              !TrackHierarchy(song.tracks).ancestors(of: target).contains(track) else { return false }
        #if os(macOS)
        if mixerTrackSelection.contains(track), mixerTrackSelection.count > 1 {
            let hierarchy = TrackHierarchy(song.tracks)
            return !mixerTrackSelection.contains(target) && mixerTrackSelection.isDisjoint(with: hierarchy.ancestors(of: target))
        }
        #endif
        return after || !song.isGroupMemberDrop(track, on: target) || song.groupAdoption(track, above: target) != nil
    }
    public func trackDropJoinsGroup(_ track: UUID, on target: UUID, after: Bool, outsideGroup: Bool = false) -> Bool {
        guard canDropTrack(track, on: target, after: after), let song = current else { return false }
        if let destination = song.normalTrackDropDestination(track, on: target, after: after, outsideGroup: outsideGroup) {
            return !outsideGroup && destination.parent != nil
        }
        return after && song.isGroupMemberDrop(track, on: target)
    }
    public func dropTrack(_ track: UUID, on target: UUID, before: UUID?, outsideGroup: Bool = false) {
        let after = before != target
        guard canDropTrack(track, on: target, after: after), let song = current else { return }
        #if os(macOS)
        if mixerTrackSelection.contains(track), mixerTrackSelection.count > 1 {
            let selection = mixerTrackSelection
            editProject { $0.moveSelectedTracks(selection, on: target, after: after, outsideGroup: outsideGroup, song: song.id) }
            return
        }
        #endif
        if song.normalTrackDropDestination(track, on: target, after: after, outsideGroup: outsideGroup) != nil {
            editProject { $0.moveNormalTrack(track, on: target, after: after, outsideGroup: outsideGroup, song: song.id) }
        } else if song.isGroupMemberDrop(track, on: target) {
            if after {
                // Preserve the hit row even at the end of the destination group.
                reorderTrack(track, before: target)
            } else {
                editProject { $0.adoptTracksBelow(target, into: track, song: song.id) }
            }
        } else { reorderTrack(track, before: before) }
    }
    public func reorderTrack(_ track: UUID, before: UUID?) {
        guard canControl(), !finishing, track != before,
              current?.tracks.contains(where: { $0.id == track && $0.kind == .standard }) == true else { return }
        do { try executor.reorderTrack(track, before: before); snapshot = try executor.snapshot(); markChanged() }
        catch { message = error.localizedDescription }
    }
    public static func sequentialInputPatches(count: Int, channels: Int) -> [OutputPatch] {
        guard count > 0, channels > 0 else { return [] }
        return (0..<count).map { OutputPatch(firstChannel: $0 % channels + 1, channelCount: 1) }
    }
    @discardableResult public func createVinhetasTrack() -> UUID? {
        guard canControl(), !finishing, let songID = current?.id,
              let index = snapshot.project.songs.firstIndex(where: { $0.id == songID }) else { return nil }
        if let existing = current?.tracks.first(where: { $0.role.rawValue == "vinhetas" }) { return existing.id }
        var project = snapshot.project
        let track = Track(id: UUID(), name: "VINHETAS-FX", role: TrackRole(rawValue: "vinhetas"), instrumentIcon: "png:Drums/sample-pad", color: Track.defaultStandardColor)
        project.songs[index].tracks.append(track); project.orderSpecialTracks()
        do {
            try project.validate(); try executor.applyProjectEdit(project)
            snapshot = try executor.snapshot(); markChanged(); onProjectEdited(); return track.id
        } catch { message = error.localizedDescription; return nil }
    }
    @discardableResult public func addTracks(name: String, role: TrackRole, count: Int, inputPatches: [OutputPatch] = [], after selected: UUID? = nil) -> [UUID] {
        guard canControl(), !finishing, let songIndex = snapshot.project.songs.firstIndex(where: { $0.id == current?.id }) else { return [] }
        guard count > 0 else { return [] }
        let kind = TrackKind(rawValue: role.rawValue) ?? .standard
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard kind != .standard || !trimmed.isEmpty else { message = "Nome da pista"; return [] }
        guard kind == .standard || count == 1 else { message = "Special tracks must be created one at a time."; return [] }
        guard inputPatches.isEmpty || inputPatches.count == count else { message = "Invalid input routing."; return [] }
        if kind != .standard && snapshot.project.songs.contains(where: { $0.tracks.contains { $0.kind == kind } }) {
            message = "A \(kind.title) track already exists."; return []
        }
        var project = snapshot.project
        let existing = project.songs[songIndex].tracks
        let anchor = existing.last(where: { mixerTrackSelection.contains($0.id) })?.id ?? selected ?? selectedTrackForActions
        let selectedIndex = anchor.flatMap { id in existing.firstIndex { $0.id == id } }
        let insertion = kind == .standard ? selectedIndex.map { $0 + 1 } ?? existing.count : existing.count
        let parent: UUID?
        if kind == .standard, let selectedIndex {
            let selected = existing[selectedIndex]
            parent = existing.contains { $0.parentTrackID == selected.id } ? selected.id : selected.parentTrackID
        } else { parent = nil }
        var newTracks: [Track] = []
        for index in 0..<count {
            let trackName = kind == .standard ? trimmed + (count == 1 ? "" : String(format: " %02d", index + 1)) : kind.title
            var track = Track(id: UUID(), name: trackName, role: role, instrumentIcon: kind.defaultInstrumentIcon, color: kind == .standard ? Track.defaultStandardColor : nil)
            track.parentTrackID = parent
            if kind == .standard && !inputPatches.isEmpty { track.inputPatch = inputPatches[index] }
            if kind == .programChange { track.midiInput = 1; track.midiOutput = 1; track.patch = .none }
            if kind == .timecode { track.timecode = TimecodeSettings(); track.patch = OutputPatch.none }
            newTracks.append(track)
        }
        project.songs[songIndex].tracks.insert(contentsOf: newTracks, at: insertion)
        project.orderSpecialTracks()
        do {
            tick(); try executor.applyTrackStructureEdit(project, previous: snapshot.project)
            snapshot = try executor.snapshot(); markChanged(); onProjectEdited()
            if kind == .standard, let last = newTracks.last?.id {
                setMixerTrackSelection([last], anchor: last)
                setTrackRevealRequest(last)
            }
            message = ""
            return newTracks.map(\.id)
        } catch { message = error.localizedDescription; return [] }
    }
    @discardableResult public func addTrack(name: String, role: TrackRole, after selected: UUID? = nil) -> UUID? {
        guard canControl(), !finishing else { return nil }
        let kind = TrackKind(rawValue: role.rawValue) ?? .standard
        if kind != .standard && snapshot.project.songs.contains(where: { $0.tracks.contains { $0.kind == kind } }) {
            message = "A \(kind.title) track already exists."; return nil
        }
        let tracks = current?.tracks ?? []
        let before = selected.flatMap { id in tracks.firstIndex(where: { $0.id == id }) }.flatMap { index in
            index + 1 < tracks.count ? tracks[index + 1].id : nil
        }
        let id = UUID()
        do {
            try executor.addTrack(id: id, name: name.trimmingCharacters(in: .whitespacesAndNewlines), role: role)
            if let before { try executor.reorderTrack(id, before: before) }
            snapshot = try executor.snapshot(); markChanged()
            return id
        } catch { message = error.localizedDescription; return nil }
    }
    public func insertChord(track id: UUID, region regionID: UUID, position: Double, name: String) -> Bool {
        let label = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(ChordMarker.maximumNameLength))
        guard !label.isEmpty, position.isFinite, let song = current,
              let region = song.chordRegion(at: position), region.id == regionID,
              let track = song.tracks.firstIndex(where: { $0.id == id && $0.kind == .chords }) else { return false }
        let offset = position - region.startTime
        return editProject { project in
            guard let si = project.songs.firstIndex(where: { $0.id == song.id }) else { return }
            var markers = project.songs[si].tracks[track].chordMarkers ?? []
            if let existing = markers.firstIndex(where: { $0.regionID == regionID && abs($0.offset - offset) < 1e-6 }) {
                markers[existing].name = label
            } else {
                markers.append(ChordMarker(id: UUID(), regionID: regionID, offset: offset, name: label))
            }
            project.songs[si].tracks[track].chordMarkers = markers
        }
    }
    public func removeChord(track id: UUID, marker: UUID) {
        editProject { project in
            for si in project.songs.indices {
                guard let ti = project.songs[si].tracks.firstIndex(where: { $0.id == id && $0.kind == .chords }) else { continue }
                project.songs[si].tracks[ti].chordMarkers?.removeAll { $0.id == marker }
            }
        }
    }
    @Published public var selectedProgramChangeID: UUID?
    @Published public private(set) var programChangePasteReady = false
    private var programChangeClipboard: ProgramChangeMarker?
    public var hasProgramChangeClipboard: Bool { programChangeClipboard != nil }
    public var selectedProgramChange: ProgramChangeMarker? {
        current?.tracks.flatMap { $0.programChanges ?? [] }.first { $0.id == selectedProgramChangeID }
    }
    public func selectProgramChange(_ id: UUID?) {
        if selectedProgramChangeID != id { selectedProgramChangeID = id }
        if id != nil { programChangePasteReady = false }
    }
    @discardableResult public func copyProgramChange() -> Bool {
        guard let marker = selectedProgramChange else { return false }
        programChangeClipboard = marker; itemClipboard = nil; trackClipboard = nil; programChangePasteReady = true
        return true
    }
    @discardableResult public func pasteProgramChange() -> Bool {
        guard let marker = programChangeClipboard, let track = current?.tracks.first(where: { $0.kind == .programChange }) else { return false }
        let pasted = applyProgramChange(track.id, program: marker.program, channel: marker.channel, name: marker.title, output: marker.output)
        if pasted { programChangePasteReady = true }; return pasted
    }
    public func setProgramChangeRouting(_ id: UUID, input: Int? = nil, output: Int? = nil) {
        guard input.map({ (-1...6).contains($0) }) ?? true, output.map({ (0...6).contains($0) }) ?? true else { return }
        editProject { project in
            for song in project.songs.indices {
                guard let track = project.songs[song].tracks.firstIndex(where: { $0.id == id && $0.kind == .programChange }) else { continue }
                if let input { project.songs[song].tracks[track].midiInput = input == 0 ? nil : input }
                if let output { project.songs[song].tracks[track].midiOutput = output == 0 ? nil : output }
            }
        }
    }
    @discardableResult public func applyProgramChange(_ id: UUID, program: Int, channel: Int, name: String, position: Double? = nil, output: Int? = nil) -> Bool {
        guard canControl(), !finishing, (0...127).contains(program), (1...16).contains(channel),
              let track = current?.tracks.first(where: { $0.id == id && $0.kind == .programChange }) else { return false }
        let at = position ?? snapshot.transport.editPosition ?? 0
        let label = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(12))
        guard !label.isEmpty, at.isFinite, at >= 0 else { return false }
        guard (track.programChanges ?? []).filter({ abs($0.position - at) < 0.000001 }).count < 6 else {
            message = "Only six Program Change markers are allowed at the same position."; return false
        }
        guard let destination = output ?? track.midiOutput, (1...6).contains(destination) else {
            message = "Choose a MIDI output in Patch."; return false
        }
        let marker = ProgramChangeMarker(id: UUID(), position: at, program: program, channel: channel, name: label, output: destination)
        editProject { project in
            for song in project.songs.indices {
                guard let track = project.songs[song].tracks.firstIndex(where: { $0.id == id }) else { continue }
                project.songs[song].tracks[track].programChanges = (project.songs[song].tracks[track].programChanges ?? []) + [marker]
                project.songs[song].duration = max(project.songs[song].duration, at + 1)
            }
        }
        let inserted = current?.tracks.first(where: { $0.id == id })?.programChanges?.contains(where: { $0.id == marker.id }) == true
        if inserted { selectedProgramChangeID = marker.id; programChangePasteReady = false }
        return inserted
    }
    public func removeProgramChange(track id: UUID, marker: UUID) {
        if selectedProgramChangeID == marker { selectedProgramChangeID = nil }
        editProject { project in
            for song in project.songs.indices {
                guard let track = project.songs[song].tracks.firstIndex(where: { $0.id == id && $0.kind == .programChange }) else { continue }
                project.songs[song].tracks[track].programChanges?.removeAll { $0.id == marker }
            }
        }
    }
    public func setClickSound(track id: UUID, file: AudioFile?) {
        guard current?.tracks.contains(where: { $0.id == id && $0.kind == .click }) == true else { return }
        editProject { project in
            for song in project.songs.indices {
                if let track = project.songs[song].tracks.firstIndex(where: { $0.id == id }) {
                    project.songs[song].tracks[track].clickSound = file
                }
            }
        }
    }
    public func toggleClickDouble(_ id: UUID) {
        guard canControl(), !finishing else { return }
        editProject { project in
            for song in project.songs.indices {
                for track in project.songs[song].tracks.indices where project.songs[song].tracks[track].kind == .click {
                    if let item = project.songs[song].tracks[track].clips.firstIndex(where: { $0.id == id && $0.audioFile == nil }) {
                        project.songs[song].tracks[track].clips[item].clickDouble = project.songs[song].tracks[track].clips[item].clickDouble != true
                    }
                }
            }
        }
    }
    public func insertClickItems(track id: UUID) {
        guard canControl(), !finishing else { return }
        var project = snapshot.project
        guard project.insertClickItems(track: id) > 0 else { return }
        do {
            try project.validate()
            tick(); try executor.applyProjectEdit(project)
            snapshot = try executor.snapshot(); markChanged(); onProjectEdited(); message = ""
        } catch { message = error.localizedDescription }
    }
    public func resizeRegion(_ id: UUID, start: Double, end: Double) {
        guard canControl(), !finishing, !timelineRegionsLocked, let region = current?.parts.first(where: { $0.id == id }),
              region.parentRegionID == nil, current?.parts.contains(where: { $0.parentRegionID == id }) != true else { return }
        do { try executor.resizeRegion(id, start: start, end: end); snapshot = try executor.snapshot(); markChanged() }
        catch { message = error.localizedDescription }
    }
    public func fitRegionEndsToItems(_ ids: Set<UUID>) {
        guard !timelineRegionsLocked, regionSetlist.selectedId == nil, let song = current else { return }
        let ends = Dictionary(uniqueKeysWithValues: ids.compactMap { id in song.endAtLongestItem(in: id).map { (id, $0) } })
        editProject { project in
            guard let index = project.songs.firstIndex(where: { $0.id == song.id }) else { return }
            for part in project.songs[index].parts.indices {
                if let end = ends[project.songs[index].parts[part].id] {
                    project.songs[index].parts[part].endTime = end
                    project.songs[index].duration = max(project.songs[index].duration, end)
                }
            }
        }
    }
    public func spaceRegionsAfter(_ ids: Set<UUID>) {
        guard !timelineRegionsLocked, regionSetlist.selectedId == nil, let song = current else { return }
        // This is one seconds-only edit. The saved timebase stays intact and
        // no tempo map is applied while inserting the spaces.
        let plan = RegionSpacingPlan(song: song, selected: ids)
        editProject { project in
            guard let index = project.songs.firstIndex(where: { $0.id == song.id }) else { return }
            project.masterAutomation?.mapTimelineTimes { plan.position($0, in: song) }
            plan.apply(to: &project.songs[index])
        }
    }
    public func moveRegion(_ id: UUID, start: Double) {
        guard canControl(), !finishing, !timelineRegionsLocked else { return }
        do { try executor.moveRegion(id, start: start); snapshot = try executor.snapshot(); markChanged() }
        catch { message = error.localizedDescription }
    }
    public var pitchRegion: Part? {
        guard let song = current else { return nil }
        if snapshot.transport.playing {
            if let id = snapshot.transport.ignoreNextRegionId, let current = song.parts.first(where: { $0.id == id }) { return current }
            return song.pitchRegion(at: snapshot.transport.position, fallback: snapshot.transport.regionId)
        }
        guard let selected = song.parts.first(where: { $0.id == focusedRegion.map(playlistRegionSourceID) }) ?? song.parts.first(where: { $0.id == snapshot.transport.regionId }) else { return nil }
        return song.parts.filter { $0.parentRegionID == selected.id }.min { $0.startTime < $1.startTime } ?? selected
    }
    public func setRegionInit(_ id: UUID, selection: Int) {
        guard canControl(), !finishing, (0...(2 * Part.maxSubplayInitSeconds - 1)).contains(selection),
              let song = snapshot.project.songs.firstIndex(where: { $0.id == snapshot.transport.songId }),
              let region = snapshot.project.songs[song].parts.firstIndex(where: { $0.id == id }) else { return }
        let count = (selection + 1) / 2, bars = selection > 0 && selection % 2 == 0
        guard !bars || count <= Part.maxSubplayInitBars else { return }
        do {
            try executor.setRegionInit(id, count: count, bars: bars)
            if bars { snapshot.project.songs[song].parts[region].subplayInitBars = count }
            else {
                snapshot.project.songs[song].parts[region].subplayInitBars = nil
                snapshot.project.songs[song].parts[region].subplayInitSeconds = Double(count)
            }
            markChanged(refreshAudio: false)
        } catch { message = error.localizedDescription }
    }
    public func setRegionPitch(_ id: UUID, semitones: Int, tracks: Set<UUID>, groups: Set<UUID>) {
        guard tunerInputAllowed, canControl(), !finishing, (-12...12).contains(semitones),
              let song = snapshot.project.songs.firstIndex(where: { $0.id == snapshot.transport.songId }),
              let region = snapshot.project.songs[song].parts.firstIndex(where: { $0.id == id }) else { return }
        let available = Set(snapshot.project.songs[song].tracks.lazy.filter { $0.kind == .standard }.map(\.id))
        let t = tracks.intersection(available).sorted { $0.uuidString < $1.uuidString }
        let g = groups.intersection(available).sorted { $0.uuidString < $1.uuidString }
        let previous = snapshot.project.songs[song].parts[region]
        guard previous.semitones != semitones || previous.pitchTrackIDs != t || previous.pitchGroupIDs != g else { return }
        do {
            try executor.setRegionPitch(id, semitones: semitones, tracks: t, groups: g)
            snapshot.project.songs[song].parts[region].pitchSemitones = semitones
            snapshot.project.songs[song].parts[region].pitchTrackIDs = t
            snapshot.project.songs[song].parts[region].pitchGroupIDs = g
            markChanged(refreshAudio: false, preservingMediaStorage: true, knownChanged: true, editsTuner: true)
        } catch { message = error.localizedDescription }
    }
    public func editRegionColors(_ ids: Set<UUID>, color: UInt32) {
        guard canControl(), !finishing, color <= 0xffffff,
              let song = snapshot.project.songs.firstIndex(where: { $0.id == snapshot.transport.songId }) else { return }
        var changed = false
        defer { if changed { markChanged(refreshAudio: false); onProjectEdited() } }
        do {
            for index in snapshot.project.songs[song].parts.indices {
                let region = snapshot.project.songs[song].parts[index]
                guard ids.contains(region.id), region.color != color else { continue }
                try executor.editRegion(region.id, name: region.name, color: color, uppercaseName: region.usesUppercase)
                snapshot.project.songs[song].parts[index].color = color
                snapshot.project.songs[song].parts[index].uppercaseName = region.usesUppercase
                for markerIndex in snapshot.project.songs[song].markers?.indices ?? 0..<0 {
                    if snapshot.project.songs[song].markers![markerIndex].sourceRegionID == region.id {
                        snapshot.project.songs[song].markers![markerIndex].name = region.name
                        snapshot.project.songs[song].markers![markerIndex].color = color
                    }
                }
                changed = true
            }
        } catch { message = error.localizedDescription }
    }
    public func renameTimelineLabel(_ id: UUID, name: String, region: Bool, includesUnified: Bool = false, includesParts: Bool = false) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, canControl(), !finishing,
              let index = snapshot.project.songs.firstIndex(where: { $0.id == snapshot.transport.songId }) else { return }
        let song = snapshot.project.songs[index]
        let marker = region ? nil : song.markers?.first {
            $0.id == id && ($0.isNavigationMarker || (includesParts && $0.isSection)) &&
                (includesUnified || ($0.unifiedRegionID == nil && $0.sourceRegionID == nil))
        }
        var regions: [UUID: String] = [:], markers: [UUID: String] = [:]
        if let source = region ? id : marker?.sourceRegionID, let part = song.parts.first(where: { $0.id == source }) {
            if part.name != name { regions[source] = name }
            for linked in song.markers ?? [] where linked.sourceRegionID == source && linked.name != name {
                markers[linked.id] = name
            }
        } else if let marker {
            let limited = String(name.prefix(TimelineMarker.maximumNameLength))
            if marker.name != limited { markers[marker.id] = limited }
        }
        guard !regions.isEmpty || !markers.isEmpty else { return }
        do {
            try executor.setTimelineNames(song.id, regions: regions, markers: markers)
            snapshot.project.songs[index].setTimelineNames(regions: regions, markers: markers)
            markChanged(refreshAudio: false, preservingMediaStorage: true, updateAudio: false, knownChanged: true)
            onProjectEdited()
        } catch { message = error.localizedDescription }
    }
    public func editRegion(_ id: UUID, name: String, color: UInt32, uppercaseName: Bool? = nil) {
        guard canControl(), !finishing,
              let song = snapshot.project.songs.firstIndex(where: { $0.id == snapshot.transport.songId }),
              let region = snapshot.project.songs[song].parts.firstIndex(where: { $0.id == id }) else { return }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let previous = snapshot.project.songs[song].parts[region]
        let uppercase = uppercaseName ?? previous.usesUppercase
        guard previous.name != name || previous.color != color || previous.usesUppercase != uppercase else { return }
        do {
            try executor.editRegion(id, name: name, color: color, uppercaseName: uppercase)
            snapshot.project.songs[song].parts[region].uppercaseName = uppercase
            snapshot.project.songs[song].parts[region].name = name
            snapshot.project.songs[song].parts[region].color = color
            for index in snapshot.project.songs[song].markers?.indices ?? 0..<0 {
                if snapshot.project.songs[song].markers![index].sourceRegionID == id {
                    snapshot.project.songs[song].markers![index].name = name
                    snapshot.project.songs[song].markers![index].color = color
                }
            }
            markChanged(refreshAudio: false)
        }
        catch { message = error.localizedDescription }
    }
    public func moveItems(_ ids: Set<UUID>, anchor: UUID, start: Double, track: UUID?) {
        guard canControl(), !finishing, !timelineItemsLocked,
              let index = snapshot.project.songs.firstIndex(where: { $0.id == current?.id }),
              let moved = snapshot.project.songs[index].movingItems(ids, anchor: anchor, start: start, track: track) else { return }
        var project = snapshot.project; project.songs[index] = moved
        do { try project.validate(); try executor.applyProjectEdit(project); snapshot = try executor.snapshot(); markChanged() }
        catch { message = error.localizedDescription }
    }
    public func moveClip(_ id: UUID, start: Double, track: UUID?) {
        guard canControl(), !finishing, !timelineItemsLocked else { return }
        if let source = current?.tracks.first(where: { $0.clips.contains { $0.id == id } }),
           let clip = source.clips.first(where: { $0.id == id }) {
            guard source.kind != .click || clip.isProjectionMedia else { return }
            guard let destination = track.flatMap({ id in current?.tracks.first { $0.id == id } }) ?? (track == nil ? source : nil) else { return }
            let mediaTransfer = clip.isProjectionMedia
            guard source.id == destination.id || (source.kind == .standard && destination.kind == .standard) || mediaTransfer else { return }
            guard destination.canPlaceItem(start: start, duration: clip.duration, excluding: source.id == destination.id ? id : nil, media: clip.isProjectionMedia) else { return }
        }
        do { try executor.moveClip(id, start: start, track: track); snapshot = try executor.snapshot(); markChanged() }
        catch { message = error.localizedDescription }
    }
    /// Commit a drop into the first empty mixer row as one undoable project edit.
    public func moveClipToNewStandardTrack(_ id: UUID, start: Double, newTrack: Track) {
        guard canControl(), !finishing, !timelineItemsLocked, newTrack.kind == .standard,
              start.isFinite, start >= 0,
              let songIndex = snapshot.project.songs.firstIndex(where: { $0.id == current?.id }),
              let sourceIndex = snapshot.project.songs[songIndex].tracks.firstIndex(where: { $0.clips.contains { $0.id == id } }),
              snapshot.project.songs[songIndex].tracks[sourceIndex].kind == .standard,
              let clipIndex = snapshot.project.songs[songIndex].tracks[sourceIndex].clips.firstIndex(where: { $0.id == id }) else { return }
        var project = snapshot.project
        var clip = project.songs[songIndex].tracks[sourceIndex].clips.remove(at: clipIndex)
        clip.startTime = start
        var destination = newTrack
        if destination.color == nil { destination.color = Track.defaultStandardColor }
        destination.clips = [clip]
        project.songs[songIndex].tracks.append(destination)
        project.songs[songIndex].duration = max(project.songs[songIndex].duration, start + clip.duration)
        do {
            try project.validate()
            tick(); try executor.applyProjectEdit(project)
            snapshot = try executor.snapshot(); markChanged(); onProjectEdited()
            message = ""
        } catch { message = error.localizedDescription }
    }
    public func deleteManualMarker(_ id: UUID) {
        guard canControl(), !finishing, let song = snapshot.project.songs.firstIndex(where: { $0.id == snapshot.transport.songId }),
              let marker = snapshot.project.songs[song].markers?.first(where: { $0.id == id }),
              marker.unifiedRegionID == nil, marker.sourceRegionID == nil else { return }
        do {
            let affectedAudio = marker.isTempo && snapshot.project.songs[song].tempoMarkersAffectAudio
            try executor.deleteManualMarker(id)
            snapshot.project.songs[song].markers?.removeAll { $0.id == id }
            for part in snapshot.project.songs[song].parts.indices {
                snapshot.project.songs[song].parts[part].multiLoops?.removeAll { $0.marker1 == id || $0.marker2 == id }
            }
            snapshot.transport = try executor.playbackSnapshot().transport
            markChanged(refreshAudio: affectedAudio)
        } catch { message = error.localizedDescription }
    }
    @discardableResult public func applyDetectedTempo(_ markers: [TimelineMarker], project: UUID, song: UUID, region: UUID? = nil) -> Bool {
        guard canControl(), !finishing, project == snapshot.project.id,
              let index = snapshot.project.songs.firstIndex(where: { $0.id == song }), snapshot.transport.songId == song,
              !markers.isEmpty, markers.allSatisfy({ $0.isTempo }) else { return false }
        do {
            var updated = snapshot.project.songs[index]
            let before = updated.markers ?? []
            updated.insertDetectedTempo(markers, replacing: region.flatMap { id in updated.parts.first { $0.id == id } })
            let retained = Set(updated.markers?.map(\.id) ?? [])
            let removed = before.filter { !retained.contains($0.id) }.map(\.id)
            let additions = (updated.markers ?? []).filter { !before.contains($0) }
            try executor.setTempoMarkers(additions, removing: removed)
            snapshot.project.songs[index] = updated
            markChanged(refreshAudio: snapshot.project.songs[index].tempoMarkersAffectAudio)
            return true
        } catch { message = error.localizedDescription; return false }
    }
    @discardableResult public func setTotalLoop(_ enabled: Bool, region: UUID) -> Bool {
        guard current?.parts.contains(where: { $0.id == region }) == true else { return false }
        if enabled, rejectOverCapacity(assumingPlayback: true) { return false }
        editProject { project in
            for s in project.songs.indices {
                if let p = project.songs[s].parts.firstIndex(where: { $0.id == region }) {
                    project.songs[s].parts[p].totalLoop = enabled
                }
            }
        }
        return current?.parts.first(where: { $0.id == region })?.totalLoop == enabled
    }
    @discardableResult public func setMultiLoops(_ loops: [MultiLoop], region: UUID) -> Bool {
        guard let song = current, let part = song.parts.first(where: { $0.id == region }),
              !song.parts.contains(where: { $0.parentRegionID == region }) else { return false }
        let newlyEnabled = loops.contains { loop in
            loop.isEnabled && part.multiLoops?.first(where: { $0.id == loop.id })?.isEnabled != true
        }
        if newlyEnabled, rejectOverCapacity(assumingPlayback: true) { return false }
        do {
            let markers = song.multiLoopMarkers(in: part)
            for loop in loops {
                try loop.validate()
                guard let a = markers.first(where: { $0.id == loop.marker1 }),
                      let b = markers.first(where: { $0.id == loop.marker2 }), a.position < b.position else {
                    throw ProjectError.invalid("Choose two different markers in chronological order")
                }
            }
            if loops.contains(where: { song.multiLoopConflicts($0, replacingRegion: region, replacement: loops) }) {
                modalNotice = "A multiloop cannot exist inside another multiloop."; return false
            }
            return editProject { project in
                for s in project.songs.indices {
                    if let p = project.songs[s].parts.firstIndex(where: { $0.id == region }) { project.songs[s].parts[p].multiLoops = loops }
                }
            }
        } catch { message = error.localizedDescription; return false }
    }
    @discardableResult public func canCreateMarker(at position: Double, tempo _: Bool = false) -> Bool {
        // All marker kinds share the same timeline position, including tempo cues.
        guard current?.markers?.contains(where: { abs($0.position - position) < 0.000001 }) != true else {
            modalNotice = "A marker already exists at this position."; return false
        }
        return true
    }
    public func setAutomaticSectionTarget(source: UUID, target: UUID?, repeatCount: Int? = nil) {
        guard let song = current, song.markers?.contains(where: { $0.id == source && $0.isSection }) == true else { return }
        guard repeatCount.map({ (1...20).contains($0) }) ?? true else { return }
        if let target, target == source || song.markers?.contains(where: { $0.id == target && $0.isSection }) != true { return }
        editProject { project in
            guard let s = project.songs.firstIndex(where: { $0.id == song.id }),
                  let m = project.songs[s].markers?.firstIndex(where: { $0.id == source }) else { return }
            project.songs[s].markers?[m].automaticSectionTargetID = target
            project.songs[s].markers?[m].automaticSectionRepeatCount = repeatCount
        }
    }
    public func setMarker(_ marker: TimelineMarker) {
        guard canControl(), !finishing, let song = snapshot.project.songs.firstIndex(where: { $0.id == snapshot.transport.songId }) else { return }
        var value = marker
        let previous = snapshot.project.songs[song].markers?.first { $0.id == marker.id }
        if timelineRegionsLocked, let previous {
            value.position = previous.position
            // A rejected marker drag must leave ownership and history untouched.
            if value == previous { return }
        }
        value.applySectionPrefix()
        if value.isLoopSection { value.color = TimelineMarker.loopSectionColor }
        if !value.isTempo || value.tempoCurve == .square { value.tempoCurve = nil }
        if previous?.isLoopSection == true, !value.isLoopSection,
           snapshot.project.songs[song].parts.contains(where: { ($0.multiLoops ?? []).contains { $0.marker1 == marker.id || $0.marker2 == marker.id } }) {
            modalNotice = "Remova este marcador dos Multiloops antes de mudar seu tipo."
            return
        }
        if value.isSection && !canCreateSectionMarker(at: value.position, includingEnd: previous != nil) { return }
        if previous == nil, !canCreateMarker(at: value.position, tempo: value.isTempo) { return }
        if let previous { value.unifiedRegionID = previous.unifiedRegionID; value.sourceRegionID = previous.sourceRegionID; value.tempoReferenceBPM = value.isTempo ? previous.tempoReferenceBPM : nil }
        value = snapshot.project.songs[song].retainingTempoRate(value, previous: previous)
        let name = value.name.trimmingCharacters(in: .whitespacesAndNewlines)
        value.name = value.isSection ? String(name.uppercased().prefix(TimelineMarker.maximumSectionNameLength)) : value.unifiedRegionID == nil ? String(name.prefix(TimelineMarker.maximumNameLength)) : name
        guard !value.name.isEmpty else { return }
        value = snapshot.project.songs[song].markerWithRegionOwnership(value)
        if timelineRegionsLocked, let previous, value == previous { return }
        do {
            let beforeTempoEdit = snapshot.project.songs[song]
            let affectedAudio = snapshot.project.songs[song].tempoMarkersAffectAudio
            try executor.setMarker(value)
            if let index = snapshot.project.songs[song].markers?.firstIndex(where: { $0.id == value.id }) {
                snapshot.project.songs[song].markers![index] = value
            } else {
                if snapshot.project.songs[song].markers == nil { snapshot.project.songs[song].markers = [] }
                snapshot.project.songs[song].markers!.append(value)
            }
            if let source = value.sourceRegionID, let index = snapshot.project.songs[song].parts.firstIndex(where: { $0.id == source }) {
                snapshot.project.songs[song].parts[index].name = value.name
                snapshot.project.songs[song].parts[index].color = value.color
            }
            snapshot.project.songs[song].duration = max(snapshot.project.songs[song].duration, value.position)
            if value.isTempo && (previous?.tempoBPM != value.tempoBPM || previous?.tempoTimebase != value.tempoTimebase) {
                let map = TempoEditMap(before: beforeTempoEdit, after: snapshot.project.songs[song])
                map.apply(to: &snapshot.project.songs[song]); map.apply(to: &snapshot.transport)
                snapshot.project.masterAutomation?.mapTimelineTimes { map.position($0) }
            }
            if value.isTempo, let initial = snapshot.project.songs[song].initialTempoMarkerIfNeeded,
               snapshot.project.songs[song].markers?.contains(where: { abs($0.position - initial.position) < 0.000001 }) != true {
                try executor.setTempoMarkers([initial])
                snapshot.project.songs[song].markers!.insert(initial, at: 0)
            }
            let playbackBoundaryChanged = value.sourceRegionID != nil && previous?.position != value.position
            let retimeAudio = (value.isTempo || previous?.isTempo == true) &&
                (affectedAudio || snapshot.project.songs[song].tempoMarkersAffectAudio)
            markChanged(refreshAudio: playbackBoundaryChanged || retimeAudio,
                        preservingMediaStorage: true, knownChanged: previous != value)
        } catch { reportControlError(error) }
    }
    public func insertTempoEnvelopePoint(at position: Double) {
        guard let song = current, position.isFinite, position >= 0,
              canCreateMarker(at: position, tempo: true) else { return }
        let meter = song.tempoSection(at: position)
        let range = TimelineTempo.bpmRange
        let bpm = min(range.upperBound, max(range.lowerBound, tempoControlBPM))
        setMarker(TimelineMarker(id: UUID(), name: "TEMPO", position: position, color: 0x999999,
            tempoBPM: bpm, tempoBeats: meter.beats, tempoUnit: meter.unit, tempoTimebase: .global))
    }
    @discardableResult public func unifyRegions(containing id: UUID, name: String) -> Bool {
        guard canControl(), !finishing else { return false }
        do {
            var project = snapshot.project
            let unified = try project.unifyRegions(containing: id, name: name)
            tick(); try executor.applyProjectEdit(project)
            snapshot = try executor.snapshot(); markChanged(); onProjectEdited()
            focusedRegion = unified; regionFocusRequest = UUID(); message = ""
            return true
        } catch { message = error.localizedDescription; return false }
    }
    @discardableResult public func disunifyRegion(_ id: UUID) -> Bool {
        guard canControl(), !finishing else { return false }
        do {
            var project = snapshot.project
            let members = try project.disunifyRegion(id)
            tick(); try executor.applyProjectEdit(project)
            snapshot = try executor.snapshot(); markChanged(); onProjectEdited()
            focusedRegion = members.first; regionFocusRequest = UUID(); message = ""
            return true
        } catch { message = error.localizedDescription; return false }
    }
    public func regionFromTimeSelection(song: UUID, start: Double, end: Double) {
        guard canControl(), !finishing, song == current?.id,
              start.isFinite, end.isFinite, start >= 0, end > start,
              let index = snapshot.project.songs.firstIndex(where: { $0.id == song }) else { return }
        guard current?.parts.contains(where: { abs($0.startTime - start) < 0.000001 }) != true else {
            modalNotice = "A region already starts at this position."; return
        }
        let region = Part(id: UUID(), name: NSLocalizedString("New region", comment: "Region created from a time selection"),
                          startTime: start, endTime: end, color: 0x55cc88)
        editProject { project in
            project.songs[index].parts.append(region)
            project.songs[index].parts.sort { $0.startTime < $1.startTime }
        }
        if current?.parts.contains(where: { $0.id == region.id }) == true {
            focusedRegion = region.id
            // A new region is already in the user's viewport. Reveal its
            // setlist row without replaying the previous timeline navigation.
            setlistFocusRequest = UUID()
            message = ""
        }
    }
    public func regionsFromSelection(_ ids: Set<UUID>) {
        guard canControl(), !finishing, let track = current?.tracks.first(where: { $0.kind != .timecode && $0.clips.contains { ids.contains($0.id) } }) else { return }
        // Region creation uses the first separate lane in both display modes.
        var separated = track
        separated.stackedStems = false
        let lanes = TrackLanes(track: separated).lanes
        let topLane = track.clips.filter { ids.contains($0.id) }.compactMap { lanes[$0.id] }.min() ?? 0
        let clips = track.clips.filter { ids.contains($0.id) && lanes[$0.id] == topLane }.sorted { $0.startTime < $1.startTime }
        var starts = current?.parts.map(\.startTime) ?? []
        let available = clips.filter { clip in
            guard !starts.contains(where: { abs($0 - clip.startTime) < 0.000001 }) else { return false }
            starts.append(clip.startTime); return true
        }
        guard !available.isEmpty else { modalNotice = "A region already starts at this position."; return }
        do {
            try executor.regionsFromClips(available.map(\.id)); snapshot = try executor.snapshot(); markChanged()
            if available.count != clips.count { modalNotice = "A region already starts at this position." }
        } catch { message = error.localizedDescription }
    }
    public func regionFromClip(_ id: UUID) {
        guard canControl(), !finishing,
              current?.tracks.contains(where: { $0.kind != .timecode && $0.clips.contains { $0.id == id } }) == true else { return }
        if let clip = current?.tracks.flatMap(\.clips).first(where: { $0.id == id }),
           current?.parts.contains(where: { abs($0.startTime - clip.startTime) < 0.000001 }) == true {
            modalNotice = "A region already starts at this position."; return
        }
        do { try executor.regionFromClip(id); snapshot = try executor.snapshot(); markChanged() }
        catch { message = error.localizedDescription }
    }
    private func rememberCursor() {
        cursorMemory?.remember(project: snapshot.project.id, songID: snapshot.transport.songId,
                               position: snapshot.transport.editPosition ?? snapshot.transport.position)
    }
    private func restoreCursor() throws {
        // The document's saved position wins over a later local navigation or
        // preferences from another installation. Local memory serves unsaved documents.
        guard let saved = snapshot.project.savedCursor ?? cursorMemory?.cursor(for: snapshot.project.id),
              let song = snapshot.project.songs.first(where: { $0.id == saved.songID }) else { return }
        if snapshot.transport.songId != song.id { try executor.executeAutomation(.select, target: song.id, value: 0) }
        let position = max(0, saved.position)
        try executor.executeAutomation(.editSeek, target: nil, value: position)
        let update = try executor.playbackSnapshot()
        snapshot.transport = update.transport; snapshot.nextSongId = update.nextSongId
        restoredCursorPosition = position; focusedRegion = update.transport.regionId
        regionFocusRequest = UUID()
    }
    public func choose(_ song: Song) { send(isPlaying ? .queue : .select, target: song.id) }
    public func finishCurrentSong(_ value: Bool) { finishing = value; executor.finishCurrentSong(value) }
    public func flushProject() async throws {
        guard !saving else { throw ProjectError.invalid("Salvamento em andamento.") }
        saving = true
        defer { saving = false }
        let project = try projectForSaving()
        let revision = projectRevision, effects = effectRevision, setlist = setlistRevision, session = projectSessionID
        let automationSequence = automationRecordingSequence
        try await persistence.save(project)
        if projectSessionID == session && snapshot.project.id == project.id, let syncID = project.projectSyncID {
            executor.setProjectSyncID(syncID)
            snapshot.project.projectSyncID = syncID
        }
        if projectSessionID == session && snapshot.project.id == project.id { lastSavedCursor = project.savedCursor; lastSavedAt = project.updatedAt }
        if projectSessionID == session && snapshot.project.id == project.id && projectRevision == revision && effectRevision == effects &&
            setlistRevision == setlist && automationRecordingSequence == automationSequence { hasUnsavedChanges = false }
    }
    public func projectForSaving() throws -> Project {
        try prepareForSave()
        var project = snapshot.project; project.updatedAt = ISO8601DateFormatter().string(from: Date())
        project.savedCursor = editingCursor
        if project.projectSyncID == nil { project.projectSyncID = UUID() }
        // Saving takes a copy of the current pass. Finishing that pass here
        // would release Touch/Latch overrides, change Write mode and rebuild
        // playback while the user is still performing.
        for (id, settings) in automationRecording {
            if id == MultiLoopTrack.masterID { project.masterAutomation = settings }
            else if let location = trackLocation(id) {
                project.songs[location.song].tracks[location.track].automation = settings
            }
        }
        return project
    }
    struct SaveRevision: Equatable {
        let session: UUID
        let project, effects, setlist, automation: UInt64
    }
    var saveRevision: SaveRevision {
        SaveRevision(session: projectSessionID, project: projectRevision, effects: effectRevision,
                     setlist: setlistRevision, automation: automationRecordingSequence)
    }
    public func saveForClosing() async throws {
        if hasUnsavedChanges { try await flushProject() }
        guard !hasUnsavedChanges else {
            throw ProjectError.invalid("The project changed while saving. Save again before closing.")
        }
    }
    public func renameProject(_ name: String) throws {
        guard canControl(), !finishing, !saving else { throw ProjectError.invalid("No project is open for saving.") }
        let name = try ProjectName.validated(name)
        guard snapshot.project.name != name else { return }
        var project = snapshot.project; project.name = name
        try executor.applyProjectEdit(project)
        snapshot = try executor.snapshot()
        markChanged(refreshAudio: false); onProjectEdited()
    }
    var toggleItemFreeze: (UUID, Set<UUID>) -> Void = { _, _ in }
    var toggleTrackFreeze: (UUID) -> Void = { _ in }
    public var explicitSaveHandler: (() async -> Bool)?
    public func save() async {
        if await explicitSaveHandler?() == true { return }
        let session = projectSessionID
        do { try await flushProject(); if projectSessionID == session { message = "Projeto salvo." } }
        catch {
            if projectSessionID == session {
                message = error.localizedDescription
                modalNotice = error.localizedDescription
            }
        }
    }
    private func trackLocation(_ id: UUID) -> (song: Int, track: Int)? {
        for song in snapshot.project.songs.indices {
            if let track = snapshot.project.songs[song].tracks.firstIndex(where: { $0.id == id }) { return (song, track) }
        }
        return nil
    }
    private func markChanged(refreshAudio: Bool = true, preservingMediaStorage: Bool = false,
                             updateAudio: Bool = true, knownChanged: Bool = false, editsTuner: Bool = false) {
        recordEdit(preservingMediaStorage: preservingMediaStorage, knownChanged: knownChanged, editsTuner: editsTuner)
        projectRevision &+= 1
        if refreshAudio { audioProjectRevision &+= 1 }
        hasUnsavedChanges = true
        if updateAudio { audioUpdate(snapshot, audioProjectRevision) }
    }
    /// Prepare playback after the document has selected its media directory.
    public func preparePlayback() { audioUpdate(snapshot, audioProjectRevision) }
    private func beginProjectSession(_ loaded: ShowSnapshot) {
        if itemGainPreview.value != nil { itemGainPreview.send(nil) }
        cancelPendingPlayback()
        cancelTransportFadeout()
        transportFadeout.load(project: loaded.project.id, defaults: globalDefaults, defaultTracks: Set((loaded.project.songs.first { $0.id == loaded.transport.songId }?.tracks ?? []).filter { $0.kind == .standard || $0.kind == .click }.map(\.id)))
        // Clear only document-local interaction state. Audio-device preferences,
        // license restrictions and the global bypass remain owned by the app.
        regionNavigationTask?.cancel(); regionNavigationTask = nil
        timer?.invalidate(); timer = nil
        lastTime = playbackClock()
        discardAutomationRecording()
        resetLoopMixer(); loopMixerProject = nil; loopMixerChanged = false; applyingLoopMixer = false
        mixerGesture = nil; mixerPreviewValues = [:]; mixerPreviewIsPan = false
        setMixerTrackSelection([], anchor: nil)
        gridItemSelection = []
        setTrackRevealRequest(nil)
        lastSetlistNavigationID = nil
        setlistNavigationRequest = nil; setlistFocusRequest = UUID(); timelineNavigationCache = nil
        splitItemsRequest = 0; normalizeItemsRequest = 0; itemProcessingRequest = nil; tempoMarkerRequest = 0; addTrackRequest = 0
        detectBPMRegion = nil; detectBPMRegions = []; adjustBPMRegion = nil; modalNotice = nil
        resetTapTempo()
        pendingFXEdit = false; clipFXDefaults.removeAll()
        itemClipboard = nil; trackClipboard = nil
        selectedSetlistBlock = nil
        selectedTimelineRegion = nil; selectedTimelineRegions = []; timelineRegionSelectionAnchor = nil; resumeTimelineFollow()
        focusedRegion = nil; restoredCursorPosition = nil; navigationFocusPosition = nil; regionFocusRequest = UUID(); message = ""
        lastSavedAt = nil
        setlistLiveTracker = SetlistLivePlaybackTracker()
        projectSessionID = UUID()
        snapshot = loaded
        playedLiveRegionIDs = SetlistLivePlaybackTracker.normalizedMarks(project: loaded.project,
            marked: Set(loaded.project.regionSetlist?.playedLiveRegionIDs ?? []))
    }
    /// Add imported material without resetting the current transport or project session.
    public func applyImportedProject(_ project: Project) throws {
        guard project.id == snapshot.project.id else { throw ProjectError.invalid("The open project changed. Start Add Project again.") }
        try project.validate()
        tick()
        try executor.applyProjectEdit(project)
        snapshot = try executor.snapshot()
        markChanged()
        onProjectEdited()
    }
    public func replaceProject(_ project: Project) throws {
        capacityWarningTask?.cancel(); capacityWarning = ""
        try project.validate()
        try executor.load(project)
        let loaded = try executor.snapshot()
        beginProjectSession(loaded)
        try restoreGlobalBypass()
        lastSavedCursor = project.savedCursor
        projectRevision &+= 1; hasUnsavedChanges = false
        audioProjectRevision &+= 1
        try restoreCursor(); resetHistory()
    }
    public func importProject(_ data: Data) throws {
        let project = try ProjectDocumentCodec.decode(data)
        try executor.load(project)
        let loaded = try executor.snapshot()
        beginProjectSession(loaded)
        try restoreGlobalBypass(); try restoreCursor(); markChanged()
        lastSavedCursor = project.savedCursor
    }
}

/// Only visible region bands and ordinary markers participate in navigation.
/// Children of a unified region are represented by their ordinary markers.
public struct TimelineNavigationPoints {
    public let regionStarts: [Double]
    public let points: [Double]
    private let end: Double
    public init(song: Song) {
        let regions = song.parts.filter { $0.parentRegionID == nil }
        regionStarts = Array(Set(regions.map(\.startTime).filter { $0.isFinite && $0 >= 0 })).sorted()
        points = Array(Set((regions.flatMap { [$0.startTime, $0.endTime] } + (song.markers ?? []).filter { !$0.isTempo }.map(\.position))
            .filter { $0.isFinite && $0 >= 0 })).sorted()
        end = song.timelineContentEnd
    }
    public func target(for action: DAWAction, position: Double) -> Double? {
        switch action {
        case .projectStart: return 0
        case .projectEnd: return end
        case .nextRegion, .previousRegion, .nextTimelinePoint, .previousTimelinePoint:
            let candidates = action == .nextRegion || action == .previousRegion ? regionStarts : points
            let forward = action == .nextRegion || action == .nextTimelinePoint
            let threshold = position + (forward ? 0.0000001 : -0.0000001)
            var low = 0, high = candidates.count
            while low < high {
                let middle = (low + high) / 2
                if forward ? candidates[middle] <= threshold : candidates[middle] < threshold { low = middle + 1 }
                else { high = middle }
            }
            let index = forward ? low : low - 1
            return candidates.indices.contains(index) ? candidates[index] : nil
        default: return nil
        }
    }
}
