import SwiftUI
import UniformTypeIdentifiers
import Combine
import CoreText
#if os(iOS)
import GameController

enum NativeFaderTouchPreference {
    static let key = "jaras.ipad.fader.secondaryTouch"
}
#endif
struct TimelineLockOptionsView: View {
    @ObservedObject var show: ShowController
    #if os(iOS)
    @AppStorage(NativeFaderTouchPreference.key) private var secondaryFaderTouch = true
    #endif
    private func option(_ title: LocalizedStringKey, mask: Int) -> some View {
        Toggle(title, isOn: Binding(get: { show.timelineLockOptions & mask == mask }, set: { enabled in
            show.setTimelineLockOptions(enabled ? show.timelineLockOptions | mask : show.timelineLockOptions & ~mask)
        }))
        #if os(macOS)
        .toggleStyle(.checkbox)
        #endif
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Bloqueios da grade").font(.headline)
            Toggle("Lock", isOn: Binding(get: { show.timelineMovementLocked }, set: show.setTimelineMovementLocked))
            #if os(macOS)
            .toggleStyle(.checkbox)
            #endif
            Divider()
            option("Bloquear tudo", mask: TimelineLocks.all)
            Divider()
            option("Regiões e marcadores", mask: TimelineLocks.regions)
            option("Posição dos itens", mask: TimelineLocks.itemPosition)
            option("Volume dos itens", mask: TimelineLocks.itemVolume)
            option("Pan dos itens", mask: TimelineLocks.itemPan)
            option("Mute dos itens", mask: TimelineLocks.itemMute)
            #if os(iOS)
            Divider()
            Button {
                secondaryFaderTouch.toggle()
            } label: {
                Label("Fader with secondary touch",
                      systemImage: secondaryFaderTouch ? "checkmark.square.fill" : "square")
                    .foregroundStyle(JarasTheme.text)
            }.buttonStyle(.plain)
                .accessibilityAddTraits(secondaryFaderTouch ? .isSelected : [])
            #endif
        }.padding(16).frame(width: 300)
    }
}
enum TimelineZoomLimits {
    static let maximumVisibleDuration = 45.0 * 60 * 60
    // One zoom unit draws ten points per second. Apply the chosen grid scale
    // when restoring navigation, before either the ruler or items are drawn.
    static let minimum = 0.03651216238088901
    static func minimumZoom(viewportWidth: CGFloat) -> Double {
        max(minimum, Double(viewportWidth) / (10 * maximumVisibleDuration))
    }
    static let maximum = 8192.0
    static let preciseSensitivity = 0.0084
    static let maximumPreciseSensitivity = 0.035
    static let wheelSensitivity = 0.10
}
enum TimelineTrackHeightLimits {
    #if os(macOS)
    static let desktop = true
    #else
    static let desktop = false
    #endif
    static let minimum: CGFloat = CGFloat(desktop ? TrackHeightGeometry.desktopMinimumLaneHeight : TrackHeightGeometry.minimumLaneHeight)
    static let defaultHeight = CGFloat(TrackHeightGeometry.minimumLaneHeight)
    static let maximum: CGFloat = 240
    static let preciseSensitivity = 0.016
    static let wheelSensitivity = 0.12
    static let maximumWheelStep = 0.40
}

/// Persist navigation separately from settings observed by @AppStorage. A
/// standard-defaults write invalidates those controls even when their own keys
/// did not change, producing a second layout after a zoom gesture has stopped.
enum TimelineViewportPreferences {
    static let zoomKey = "jaras.timelineZoom"
    static let storage = UserDefaults(suiteName: "com.hookdeveloper.catlive.viewport")!
    static var zoom: Double { restoredZoom(from: storage, legacy: .standard) }
    static func restoredZoom(from storage: UserDefaults, legacy: UserDefaults) -> Double {
        let saved = (storage.object(forKey: zoomKey) as? NSNumber)?.doubleValue
            ?? (legacy.object(forKey: zoomKey) as? NSNumber)?.doubleValue
            ?? 1.0
        return saved.isFinite ? min(TimelineZoomLimits.maximum, max(TimelineZoomLimits.minimum, saved)) : 1.0
    }
    static func saveZoom(_ value: Double) {
        guard value.isFinite else { return }
        let value = min(TimelineZoomLimits.maximum, max(TimelineZoomLimits.minimum, value))
        guard (storage.object(forKey: zoomKey) as? NSNumber)?.doubleValue != value else { return }
        storage.set(value, forKey: zoomKey)
    }
}
enum TimelineSnapPreference {
    static let key = "jaras.timeline.snapEnabled"
    static var enabled: Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
}
struct TimelineMagnetIcon: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: 4, y: 3)); p.addLine(to: CGPoint(x: 4, y: 13))
        p.addCurve(to: CGPoint(x: 20, y: 13), control1: CGPoint(x: 4, y: 25), control2: CGPoint(x: 20, y: 25))
        p.addLine(to: CGPoint(x: 20, y: 3)); p.addLine(to: CGPoint(x: 15, y: 3)); p.addLine(to: CGPoint(x: 15, y: 13))
        p.addCurve(to: CGPoint(x: 9, y: 13), control1: CGPoint(x: 15, y: 18), control2: CGPoint(x: 9, y: 18))
        p.addLine(to: CGPoint(x: 9, y: 3)); p.closeSubpath()
        p.move(to: CGPoint(x: 4, y: 8)); p.addLine(to: CGPoint(x: 9, y: 8))
        p.move(to: CGPoint(x: 15, y: 8)); p.addLine(to: CGPoint(x: 20, y: 8))
        return p.applying(CGAffineTransform(scaleX: rect.width / 24, y: rect.height / 24))
    }
}
#if os(macOS)
/// Only the blank tail below the mixer rows owns this surface. Clear on mouse
/// down so Delete cannot act on the old selection while a double-click waits.
private struct TimelineEmptyMixerInput: NSViewRepresentable {
    let clearSelection: () -> Void
    let addTrack: () -> Void
    func makeNSView(context: Context) -> TimelineEmptyMixerView { TimelineEmptyMixerView() }
    func updateNSView(_ view: TimelineEmptyMixerView, context: Context) {
        view.clearSelection = clearSelection; view.addTrack = addTrack
    }
}
private final class TimelineEmptyMixerView: NSView {
    var clearSelection: (() -> Void)?
    var addTrack: (() -> Void)?
    override var acceptsFirstResponder: Bool { true }
    override func mouseDown(with event: NSEvent) {
        guard !event.modifierFlags.contains(.control), let window,
              window.attachedSheet == nil, !NativeTimelineInputGate.shared.isBlocked(window),
              ControlMappings.shared.editing == nil else { return }
        window.makeFirstResponder(self)
        EditorSelectionRouter.shared.activate(.tracks, in: window)
        clearSelection?()
        if event.clickCount == 2 { addTrack?() }
    }
}
#endif
private let markerLaneHeight: CGFloat = 16
private let rulerNumberLaneHeight = markerLaneHeight
private let rulerTickLaneHeight = rulerNumberLaneHeight
private let barLaneHeight = rulerNumberLaneHeight + rulerTickLaneHeight

enum TimelineNeedleHead {
    static func path(centerX: CGFloat, top: CGFloat, tip: CGFloat) -> CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: centerX - 5, y: top))
        path.addLine(to: CGPoint(x: centerX + 5, y: top))
        path.addQuadCurve(to: CGPoint(x: centerX + 6.25, y: top + 2.25),
                          control: CGPoint(x: centerX + 7.5, y: top))
        path.addLine(to: CGPoint(x: centerX + 0.9, y: tip - 1.1))
        path.addQuadCurve(to: CGPoint(x: centerX, y: tip), control: CGPoint(x: centerX + 0.5, y: tip))
        path.addQuadCurve(to: CGPoint(x: centerX - 0.9, y: tip - 1.1), control: CGPoint(x: centerX - 0.5, y: tip))
        path.addLine(to: CGPoint(x: centerX - 6.25, y: top + 2.25))
        path.addQuadCurve(to: CGPoint(x: centerX - 5, y: top), control: CGPoint(x: centerX - 7.5, y: top))
        path.closeSubpath()
        return path
    }
}

struct TimelineHeaderBands: Equatable {
    static let regionRowHeight = markerLaneHeight * 1.5
    static let nameFontSize: CGFloat = 12
    static let regionCornerRadius: CGFloat = 2.5
    static let thinMarkerHeight = markerLaneHeight

    let regionRows: Int
    var showRegions = true
    var showTempo = true
    var tempoEnvelopeHeight: CGFloat = 0

    private var visibleRegionRows: Int { showRegions ? regionRows : 0 }
    var regionLaneHeight: CGFloat { CGFloat(visibleRegionRows) * Self.regionRowHeight }
    var partsTop: CGFloat { regionLaneHeight }
    var normalMarkerTop: CGFloat { partsTop + (showRegions ? Self.regionRowHeight : 0) }
    var regionHeight: CGFloat { normalMarkerTop + (showRegions ? Self.thinMarkerHeight : 0) }
    var tempoTop: CGFloat { regionHeight }
    var numberTop: CGFloat { tempoTop }
    var numberHeight: CGFloat { rulerNumberLaneHeight }
    var tickHeight: CGFloat { rulerTickLaneHeight }
    var rulerHeight: CGFloat { numberHeight + tickHeight }
    var rulerBottom: CGFloat { numberTop + rulerHeight }
    var height: CGFloat { rulerBottom + tempoEnvelopeHeight }

    func showsMarker(tempo: Bool) -> Bool { tempo ? showTempo : showRegions }
    func markerTop(tempo: Bool, parts: Bool = false) -> CGFloat { tempo ? tempoTop : parts ? partsTop : normalMarkerTop }
    static func markerHeight(tempo: Bool, parts: Bool = false) -> CGFloat { tempo ? rulerNumberLaneHeight : parts ? regionRowHeight : thinMarkerHeight }
    static func markerFontSize(tempo: Bool, parts: Bool = false) -> CGFloat { tempo || !parts ? 9 : nameFontSize }

    var separators: [CGFloat] {
        let lanes = showRegions ? visibleRegionRows + 1 : 0
        var lines: [CGFloat] = [0.5]
        for lane in 0..<lanes { lines.append(CGFloat(lane + 1) * Self.regionRowHeight - 0.5) }
        if showRegions { lines.append(tempoTop - 0.5) }
        lines.append(numberTop + numberHeight - 0.5)
        lines.append(rulerBottom - 0.5)
        if tempoEnvelopeHeight > 0 { lines.append(height - 0.5) }
        return lines
    }
}

struct TimelineBandsGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        let center = rect.midX
        var path = Path(roundedRect: rect.insetBy(dx: 1, dy: 1), cornerRadius: 2)
        path.move(to: CGPoint(x: center - 2.2, y: rect.midY + 0.5))
        path.addLine(to: CGPoint(x: center, y: rect.midY - 1.7))
        path.addLine(to: CGPoint(x: center + 2.2, y: rect.midY + 0.5))
        path.move(to: CGPoint(x: center, y: rect.midY - 1.7))
        path.addLine(to: CGPoint(x: center, y: rect.midY + 3))
        return path
    }
}

private struct MinimumTimelineBodyWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat = 260
}
extension EnvironmentValues {
    var minimumTimelineBodyWidth: CGFloat {
        get { self[MinimumTimelineBodyWidthKey.self] }
        set { self[MinimumTimelineBodyWidthKey.self] = newValue }
    }
}

// Editor callbacks can be rebound as the transport changes. Keep the latest
// handlers available to clicks without rebuilding the grid and mixer rows.
private final class TimelineItemEditors {
    var openFX = EnvironmentAction<UUID>.none
    var editText = EnvironmentAction<UUID>.none
    func update(openFX: EnvironmentAction<UUID>, editText: EnvironmentAction<UUID>) {
        self.openFX = openFX
        self.editText = editText
    }
}

struct TimelineGridView: View, Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.show === rhs.show && lhs.documents === rhs.documents &&
        lhs.remotePresentation == rhs.remotePresentation
    }
    let show: ShowController
    @StateObject private var updates: ShowTimelinePresentationObserver
    @Environment(\.openClipFXChain) private var openItemFX
    @Environment(\.editTextItem) private var editItemText
    @State private var itemEditors = TimelineItemEditors()
    @ObservedObject private var trackVisibility = TrackVisibilityPreferences.shared
    @ObservedObject var documents: ProjectDocuments
    var remotePresentation = false
    let isSetlistVisible: () -> Bool
    var toggleMixer: () -> Void = {}
    init(show: ShowController, documents: ProjectDocuments, remotePresentation: Bool = false, isSetlistVisible: @escaping () -> Bool = { false }, toggleMixer: @escaping () -> Void = {}) {
        self.show = show; self.documents = documents
        self.remotePresentation = remotePresentation; self.isSetlistVisible = isSetlistVisible; self.toggleMixer = toggleMixer
        #if os(macOS)
        _updates = StateObject(wrappedValue: ShowTimelinePresentationObserver(show: show,
            nativeTransportOverlay: !remotePresentation, nativeTrackSelection: !remotePresentation))
        #else
        _updates = StateObject(wrappedValue: ShowTimelinePresentationObserver(show: show))
        #endif
    }
    var body: some View {
        let _ = itemEditors.update(openFX: openItemFX, editText: editItemText)
        TimelineGridContent(show: show, documents: documents, itemEditors: itemEditors, presentation: updates.state, revision: show.timelineContentRevision, mixerRevision: show.mixerPlaybackRevision, songID: show.current?.id, focusRequest: show.regionFocusRequest, selectedRegion: show.selectedTimelineRegion, remotePresentation: remotePresentation, toggleMixer: toggleMixer, isSetlistVisible: isSetlistVisible, visibility: remotePresentation ? TrackVisibilityState() : trackVisibility.state(for: show.snapshot.project.id)).equatable()
    }
}
/// A project notification reaches every warm row, but only changed control
/// metadata publishes into that row's SwiftUI graph. Media arrays stay outside.
@MainActor private final class TimelineMixerRowUpdates<Value: Equatable>: ObservableObject {
    let objectWillChange = ObservableObjectPublisher()
    private(set) var value: Value
    private var scope: AnyHashable?
    private var subscription: AnyCancellable?
    init(value: Value, publisher: ObservableObjectPublisher, scope: AnyHashable? = nil, read: @escaping () -> Value?) {
        self.value = value; self.scope = scope
        observe(publisher, read: read)
    }
    private func observe(_ publisher: ObservableObjectPublisher, read: @escaping () -> Value?) {
        subscription = publisher.sink { [weak self] _ in
            guard let self, let next = read(), self.value != next else { return }
            #if os(macOS)
            NativeSidebarResizeActivity.shared.contentDidChange()
            #endif
            self.objectWillChange.send(); self.value = next
        }
    }
    func resolve(scope: AnyHashable, initial: Value, publisher: ObservableObjectPublisher, read: @escaping () -> Value?) -> Value {
        if self.scope != scope {
            // No publication is needed: the host is already rendering its new
            // track. Rebind only the observer, retaining the actual controls.
            subscription?.cancel(); self.scope = scope; value = initial
            observe(publisher, read: read)
        }
        return value
    }
}
private final class TimelineMixerRowContent<Content: View> {
    let build: (Track) -> Content
    init(_ build: @escaping (Track) -> Content) { self.build = build }
}
private final class TimelineMixerRowSource {
    let publisher: ObservableObjectPublisher
    let read: () -> Track?
    init(publisher: ObservableObjectPublisher, read: @escaping () -> Track?) { self.publisher = publisher; self.read = read }
}
#if os(macOS)
private struct TimelineMixerSelection<Content: View>: View {
    let show: ShowController
    @ViewBuilder let content: (Set<UUID>) -> Content
    @State private var selection: Set<UUID>?

    var body: some View {
        content(selection ?? show.mixerTrackSelection)
            .onReceive(show.mixerTrackSelectionChanges.removeDuplicates()) { next in
                // The row versions already identify which hosts changed.
                if selection != next { selection = next }
            }
    }
}
#endif
private struct TimelineMixerRowScope: Hashable {
    let controller: ObjectIdentifier
    let project: UUID
    let song: UUID?
    let track: UUID
}
private struct TimelineLiveMixerRow<Content: View>: View {
    @StateObject private var updates: TimelineMixerRowUpdates<Track>
    private let content: TimelineMixerRowContent<Content>
    private let source: TimelineMixerRowSource
    private let scope: TimelineMixerRowScope
    private let initial: Track
    init(show: ShowController, track: Track, index: Int, @ViewBuilder content: @escaping (Track) -> Content) {
        self.content = TimelineMixerRowContent(content)
        let project = show.snapshot.project.id, song = show.current?.id, id = track.id
        let metadata = mixerMetadata(track)
        let scope = TimelineMixerRowScope(controller: ObjectIdentifier(show), project: project, song: song, track: id)
        let source = TimelineMixerRowSource(publisher: show.projectPresentation.objectWillChange) { [weak show] in
            guard let show, show.snapshot.project.id == project, show.current?.id == song else { return nil }
            let tracks = show.current?.tracks ?? []
            let current = tracks.indices.contains(index) && tracks[index].id == id ? tracks[index] : tracks.first { $0.id == id }
            return current.map(mixerMetadata)
        }
        self.scope = scope; self.source = source; self.initial = metadata
        _updates = StateObject(wrappedValue: TimelineMixerRowUpdates(value: metadata, publisher: source.publisher, scope: scope, read: source.read))
    }
    var body: some View {
        content.build(updates.resolve(scope: scope, initial: initial, publisher: source.publisher, read: source.read))
    }
}

private final class TimelineRowHeight: ObservableObject {
    @Published private(set) var value = TimelineTrackHeightLimits.defaultHeight
    @Published private(set) var preview: [UUID: Double] = [:]
    func preview(_ track: UUID, scale: Double) {
        if preview[track] != scale { preview = [track: scale] }
    }
    func clearPreview() {
        if !preview.isEmpty { preview.removeAll() }
    }
    func set(_ height: CGFloat) {
        if height != value { value = height }
    }
}
private struct TimelineRowHeightLayer<Content: View>: View {
    @ObservedObject var height: TimelineRowHeight
    @ViewBuilder var content: (CGFloat, [UUID: Double]) -> Content
    var body: some View { content(height.value, height.preview) }
}
private struct TimelineGridContent: View, Equatable {
    @Environment(\.minimumTimelineBodyWidth) private var minimumTimelineBodyWidth
    let show: ShowController
    let documents: ProjectDocuments
    let mediaDirectory: URL?
    let missingAudioPaths: Set<String>
    let presentation: ShowTimelinePresentationState
    let revision: UInt64
    let mixerRevision: UInt64
    let songID: UUID?
    let focusRequest: UUID
    let selectedRegion: UUID?
    private var selectedRegionIDs: Set<UUID> { presentation.selectedRegions }
    let toggleMixer: () -> Void
    let remotePresentation: Bool
    let isSetlistVisible: () -> Bool
    let visibility: TrackVisibilityState
    static func == (lhs: Self, rhs: Self) -> Bool {
        #if os(macOS)
        let sameGrid = lhs.remotePresentation ? lhs.presentation == rhs.presentation
            : lhs.presentation.hasSameGridLayout(as: rhs.presentation, includesTrackSelection: false)
        #else
        let sameGrid = lhs.presentation == rhs.presentation
        #endif
        return lhs.remotePresentation == rhs.remotePresentation && lhs.show === rhs.show && sameGrid &&
            lhs.mediaDirectory == rhs.mediaDirectory && lhs.missingAudioPaths == rhs.missingAudioPaths &&
            lhs.visibility == rhs.visibility
    }
    @WorkspacePreference(JarasInterfaceTheme.preferenceKey) private var interfaceTheme = JarasInterfaceTheme.defaultTheme
    #if !os(macOS)
    @WorkspacePreference(TimelineSnapPreference.key) private var snapEnabled = true
    #endif
    @WorkspacePreference(TimelineAppearanceDefaults.invertWaveformColorsKey) private var invertWaveformColors = TimelineAppearanceDefaults.invertWaveformColors
    @ObservedObject private var recordingLayout = RecordingLaneLayout.shared
    @Environment(\.locale) private var locale
    private let itemEditors: TimelineItemEditors
    @Environment(\.convertRegionImages) private var convertRegionImages
    @Environment(\.gridInteractionBlocked) private var gridInteractionBlocked
    @State private var cutGridItems: Set<UUID> = []
    @State private var zoomState = TimelineZoomState()
    @State private var hostedItemsGate = TimelineHostedItemsGate()
    @State private var rowLayoutCache = TrackLayoutCache()
    @State private var mixerContentRevision = TimelineMixerContentRevision()
    @State private var renderMetadataCache = TimelineRenderMetadataCache()
    @State private var selectionLayoutCache = TimelineSelectionLayoutCache()
    @State private var itemSourceCache = TimelineItemSourceCache()
    #if os(macOS)
    @Environment(\.desktopTimelineToolbar) private var desktopTimelineToolbar
    // StateObject evaluates the native controller factory only for the mounted
    // timeline. A State initializer creates throwaway Metal/AppKit view trees
    // whenever its parent is reevaluated, including a Setlist width change.
    @StateObject private var nativeBase = NativeTimelineBaseController()
    @State private var nativeBodyCache = NativeTimelineAudioBodyCache()
    @State private var trackHeightMotion = TimelineTrackHeightMotion()
    @State private var selectedHeightMotion = TimelineSelectedHeightMotion()
    #endif
    @ObservedObject private var metalRenderer = MetalWaveformRenderer.shared
    @State private var overlapCache = RegionOverlapCache()
    @State private var horizontalScroll = TimelineScrollPosition()
    @State private var verticalScroll = TimelineVerticalScroll()
    #if os(macOS)
    @State private var mixerScrollController = SidebarScrollController(limitsScrollVelocity: true)
    @State private var mixerRowPool = TimelineMixerRowPool<UUID>()
    #endif
    @State private var scrollEndCache = TimelineScrollEndCache()
    @State private var resizingRegion: UUID?
    @State private var resizedStart = 0.0
    @State private var resizedEnd = 0.0
    @State private var regionSnapPoints: [Double] = []
    @State private var movingRegion: UUID?
    @GestureState private var regionTouchDragging = false
    @State private var regionMarkerRepulsion: RegionMarkerRepulsion?
    @State private var regionDelta = 0.0
    @State private var editingRegion: UUID?
    #if os(macOS)
    #endif
    @State private var unifyingRegion: UUID?
    @State private var editingMarker: TimelineMarker?
    #if os(macOS)
    @State private var markerToDelete: (project: UUID, song: UUID, id: UUID)?
    #endif
    @State private var editingTempoMarker: TimelineMarker?
    @State private var regionToDelete: (project: UUID, song: UUID, region: UUID)?
    @State private var confirmingRegionDelete = false
    @State private var confirmingBPMDetection = false
    @State private var selectionTempoRequest: SelectionTempoRequest?
    #if !os(macOS)
    @State private var confirmingTimebase = false
    @State private var pendingTimebase: (project: UUID, song: UUID, relative: Bool)?
    #endif
    @State private var bpmRegions: [UUID] = []
    @State private var bpmWorker: Task<Void, Never>?
    @State private var bpmProgress: Double?
    @State private var reRenderWorker: Task<Void, Never>?
    @State private var glueCancellation: AudioExportCancellation?
    @State private var tuningItems: Set<UUID> = []
    @State private var showingItemTuner = false
    @State private var reRenderTitle = "Re-render"
    @StateObject private var reRenderProgress = ItemReRenderProgress()
    @State private var showingReRender = false
    @StateObject private var separation = CatStemSession()
    @State private var showingSeparation = false
    @State private var resizingItem: UUID?
    @State private var resizedItemFrames: [UUID: (start: Double, end: Double)] = [:]
    @State private var resizedItemStart = 0.0
    @State private var resizedItemEnd = 0.0
    @State private var sharedBoundaryPreview: SharedItemBoundaryEdit?
    @State private var itemWaveformPreview = ItemWaveformPreview()
    @AppStorage(GridSelectionItem.ViewOptions.key) private var itemViewOptions = GridSelectionItem.ViewOptions.defaults.rawValue
    @State private var insertionPreview = GridInsertionPreview()
    @State private var itemExport: ItemAudioExportRequest?
    @State private var videoExport: ItemVideoExportRequest?
    @State private var renamingItem: AudioClip?
    @State private var midiDocument: MIDIItemDocument?
    @State private var midiExportName = "Item"
    @State private var exportingMIDI = false
    @State private var sheetMusicDocument: SheetMusicDocument?
    @State private var exportingSheetMusic = false
    @State private var regionExport: RegionAudioExportRequest?
    @State private var normalization: ItemNormalizationRequest?
    @State private var rateResetItems: Set<UUID> = []
    @State private var showingRateReset = false
    @State private var configuringRate = false
    @State private var configuringRateItems: Set<UUID> = []
    @State private var durationResetRequest: (project: UUID, song: UUID, items: Set<UUID>)?
    @State private var showingDurationReset = false
    @State private var itemsToSplit = Set<UUID>()
    @State private var splitPosition = 0.0
    @State private var confirmingSplit = false
    @State private var trackDeletion: (project: UUID, song: UUID, tracks: Set<UUID>)?
    @State private var selectedClip: UUID?
    @State private var selectedClips = Set<UUID>()
    @State private var movingClip: UUID?
    @State private var movingStart = 0.0
    @State private var movingTrack: UUID?
    @State private var provisionalTrack: Track?
    // Both mixers and keyboard commands use the same selection immediately.
    // A local State mirrored through onChange can write the previous selection
    // back after repeated Paste has already selected a newer track.
    private var selectedTrack: UUID? {
        get { show.selectedTrackForActions }
        nonmutating set { show.reportTrackSelection(newValue) }
    }
    private var selectedTracks: Set<UUID> {
        get { show.mixerTrackSelection }
        nonmutating set { show.setMixerTrackSelection(newValue, anchor: selectedTrack) }
    }
    @State private var addingTrack = false
    @State private var showingTrackVisibility = false
    @State private var draggingMain = false
    @State private var draggingSub = false
    @WorkspacePreference("jaras.trackColumnWidth", store: WorkspaceLayoutPreferences.storage) private var savedLabelWidth = Double(SidebarWidthLimits.trackMixerDefault)
    @WorkspacePreference("jaras.trackColumnRestoreWidth", store: WorkspaceLayoutPreferences.storage) private var restoreLabelWidth = 248.0
    #if os(macOS)
    @WorkspacePreference("jaras.tempoEnvelope.visible", store: WorkspaceLayoutPreferences.storage) private var tempoEnvelopeVisible = false
    @WorkspacePreference("jaras.tempoEnvelope.heightScale", store: WorkspaceLayoutPreferences.storage) private var tempoEnvelopeHeightScale = 1.0
    @State private var tempoEnvelopeResizeOrigin: CGFloat?
    @State private var tempoEnvelopeResizePreview: CGFloat?
    #endif
    @State private var resizeStart: CGFloat?
    @State private var mixerResizeState = SidebarResizeState()
    @State private var rowHeightState = TimelineRowHeight()
    #if os(macOS)
    #endif
    init(show: ShowController, documents: ProjectDocuments, itemEditors: TimelineItemEditors, presentation: ShowTimelinePresentationState, revision: UInt64, mixerRevision: UInt64, songID: UUID?, focusRequest: UUID, selectedRegion: UUID?, remotePresentation: Bool, toggleMixer: @escaping () -> Void, isSetlistVisible: @escaping () -> Bool, visibility: TrackVisibilityState) {
        self.visibility = visibility
        self.presentation = presentation
        self.itemEditors = itemEditors
        mediaDirectory = documents.currentURL?.deletingLastPathComponent()
        missingAudioPaths = documents.missingAudioPaths
        self.show = show; self.documents = documents; self.revision = revision; self.mixerRevision = mixerRevision; self.songID = songID
        self.focusRequest = focusRequest; self.selectedRegion = selectedRegion
        self.remotePresentation = remotePresentation; self.toggleMixer = toggleMixer
        self.isSetlistVisible = isSetlistVisible
        let prefix = remotePresentation ? "jaras.remote." : "jaras."
        _savedLabelWidth = WorkspacePreference(wrappedValue: remotePresentation ? 280 : Double(SidebarWidthLimits.trackMixerDefault), prefix + "trackColumnWidth", store: WorkspaceLayoutPreferences.storage)
        _restoreLabelWidth = WorkspacePreference(wrappedValue: remotePresentation ? 280 : 248, prefix + "trackColumnRestoreWidth", store: WorkspaceLayoutPreferences.storage)
    }
    private var visibleSong: Song? {
        guard var song = show.current else { return nil }
        song.tracks = visibility.visibleTracks(in: song.tracks, area: .trackMixer)
        return song
    }
    private var dividerWidth: CGFloat {
        #if os(macOS)
        6
        #else
        4
        #endif
    }
    private func previewSong(_ original: Song, key: TimelineRenderKey) -> Song {
        let regions = previewRegionResize(previewRegionMove(original))
        guard movingClip != nil || resizingItem != nil else { return regions }
        let locations = itemSourceCache.locations(song: original, key: key)
        return previewItemEdit(previewClipMove(regions, locations: locations), locations: locations)
    }

    private func itemDragLayoutTracks(originalSong: Song, previewSong: Song) -> [Track] {
        guard movingClip != nil || resizingItem != nil else { return previewSong.tracks }
        var tracks = originalSong.tracks
        if let provisionalTrack, !tracks.contains(where: { $0.id == provisionalTrack.id }) {
            tracks.append(provisionalTrack)
        }
        return tracks
    }
    var body: some View {
        VStack(spacing: 0) {
            // Above this width even the widest mixer fits beside the grid. Docks
            // can crop existing drawing coverage without rebuilding its hosting root.
            TimelineGeometryReader(minimumRetainedWidth: 486.5 + minimumTimelineBodyWidth + TimelineVerticalBar.width + dividerWidth,
                                   documentHeight: { rowLayoutCache.trackContentHeight }) { geometry in
                if let originalSong = visibleSong {
                    #if os(macOS)
                    let gridViewportWidth = max(0, geometry.size.width - TimelineVerticalBar.width)
                    #else
                    let gridViewportWidth = geometry.size.width
                    #endif
                    let projectID = show.snapshot.project.id
                    let extent = scrollEndCache.end(for: show.current ?? originalSong, project: projectID, revision: revision)
                    let renderKey = TimelineRenderKey(revision: revision, songID: songID, movingClip: movingClip, movingStart: movingStart, movingTrack: movingTrack, movingRegion: movingRegion, regionDelta: regionDelta, resizingRegion: resizingRegion, resizedStart: resizedStart, resizedEnd: resizedEnd, recordingRevision: recordingLayout.revision, resizingItem: resizingItem, itemStart: resizedItemStart, itemEnd: resizedItemEnd, projectID: projectID, hiddenTracks: visibility.trackMixer, sharedResizeRight: sharedBoundaryPreview?.right.id)
                    let song = previewSong(originalSong, key: renderKey)
                    let layoutTracks = itemDragLayoutTracks(originalSong: originalSong, previewSong: song)
                    let controlsRevision = mixerContentRevision.update(tracks: layoutTracks, project: projectID,
                        song: song.id, directory: mediaDirectory)
                    let renderMetadata = renderMetadataCache.metadata(song: song, key: renderKey,
                        audibilityTracks: show.current?.tracks)
                    let regionLanes = rowLayoutCache.regionLanes(song.parts, key: renderKey)
                    let maximumLabelWidth = max(161, min(486.5, gridViewportWidth - minimumTimelineBodyWidth))
                    let groupColumns = mixerContentRevision.groupColumns
                    // Item positions change on every drag sample, but row/lane
                    // geometry should stay anchored until the item is dropped.
                    // Re-laning the whole project here made long sessions hitch.
                    TimelineRowHeightLayer(height: rowHeightState) { trackHeight, preview in
                    #if os(macOS)
                    let envelopeHeight = tempoEnvelopeVisible
                        ? tempoEnvelopeResizePreview ?? DesktopTempoEnvelope.height(DesktopTempoEnvelope.baseHeight * CGFloat(tempoEnvelopeHeightScale)) : 0
                    #else
                    let envelopeHeight: CGFloat = 0
                    #endif
                    let headerBands = TimelineHeaderBands(regionRows: regionLanes.count, tempoEnvelopeHeight: envelopeHeight)
                    let rulerHeight = headerBands.height
                    let rows = rowLayoutCache.layout(layoutTracks, height: trackHeight, key: renderKey, preview: preview)
                    let row = rows.baseHeight
                    let contentHeight = max(geometry.size.height, rulerHeight + rows.totalHeight + row * 2)
                    #if os(macOS)
                    let mixerViewportHeight = mixerRowPool.reserveViewport(geometry.size.height)
                    #else
                    let mixerViewportHeight = ceil(geometry.size.height / 512) * 512
                    #endif
                    SidebarResizeLayer(state: mixerResizeState) { liveLabelWidth in
                    let requestedLabelWidth = liveLabelWidth ?? CGFloat(savedLabelWidth)
                    // The saved/divider width describes the controls. Icons extend
                    // the sidebar to the right without taking space from those controls.
                    let mixerColumns = TrackMixerColumnGeometry(requestedWidth: requestedLabelWidth, maximum: maximumLabelWidth, showsIcons: false)
                    let labelWidth = mixerColumns.totalWidth
                    let documentViewportWidth = max(0, gridViewportWidth - labelWidth - dividerWidth)
                    let mountedLabelWidth = labelWidth > 0 ? labelWidth : TrackMixerColumnGeometry(requestedWidth: CGFloat(restoreLabelWidth), maximum: maximumLabelWidth, showsIcons: false).totalWidth
                    let resizeViewport = mixerResizeState.limitsWidthToVisibleRows
                        ? CGRect(x: 0, y: verticalScroll.offset, width: 0, height: geometry.size.height) : nil
                    let usesMetalWaveforms = metalRenderer.isAvailable
                    #if os(macOS)
                    let nativeAudioBody = nativeBodyCache.configuration(song: song, renderKey: renderKey, rows: rows,
                        metadata: renderMetadata, rulerHeight: rulerHeight, selectedClips: selectedClips,
                        mediaDirectory: mediaDirectory, isSupported: usesMetalWaveforms,
                        missingAudioPaths: missingAudioPaths, language: locale.identifier, preview: itemWaveformPreview, invertWaveformColors: invertWaveformColors)
                    let hostedItems = renderMetadata.hasItems && (nativeAudioBody?.hasFallbackItems ?? true)
                    let hostedItemCoverage = nativeAudioBody.map { TimelineHostedItemCoverage(items: $0.fallbackItems, identity: $0.fallbackIdentity) }
                    let nativeAudioItems = nativeAudioBody?.itemIDs ?? []
                    let hostedMetalRequired = nativeAudioBody == nil
                    let hostedTrackSelection: Set<UUID> = []
                    let rowReveal: GridRowReveal? = nil
                    #else
                    let hostedItems = renderMetadata.hasItems
                    let nativeAudioItems: Set<UUID> = []
                    let hostedMetalRequired = true
                    let hostedItemCoverage: TimelineHostedItemCoverage? = nil
                    let hostedTrackSelection = selectedTracks
                    let rowReveal = show.trackSelectionRequest.flatMap { request in
                        song.tracks.firstIndex { $0.id == request.track }.map { index in
                            GridRowReveal(id: request.id, offset: rows.offsets[index],
                                          height: rows.heights[index], headerHeight: rulerHeight)
                        }
                    }
                    #endif
                        GridScrollView(axis: .vertical, contentWidth: geometry.size.width, contentHeight: contentHeight,
                            trackHeight: rows.baseHeight, timelineVerticalBarTop: rulerHeight, rowHeights: rows.heights,
                            selectedRow: song.tracks.firstIndex { $0.id == selectedTrack && selectedTracks.contains($0.id) },
                            rowReveal: rowReveal) {
                            TimelineColumnsContainer(mixerWidth: labelWidth, viewportWidth: gridViewportWidth, height: contentHeight, dividerWidth: dividerWidth,
                                project: show.snapshot.project.id,
                                mixerIdentity: TimelineMixerIdentity(revision: controlsRevision, mixerRevision: mixerRevision, song: songID, width: mountedLabelWidth,
                                    viewportHeight: mixerViewportHeight, heights: rows.heights, selection: hostedTrackSelection,
                                    documentHeight: contentHeight, rulerHeight: rulerHeight, widthViewport: resizeViewport, hiddenTracks: visibility.trackMixer), resizeState: mixerResizeState) {
                                #if os(macOS)
                                let trackIDs = song.tracks.map(\.id)
                                // The native clip already moves and reveals retained rows.
                                // A mixer with every row mounted has no pool to advance.
                                let keepsAllRows = mixerRowPool.retainsAllRows(contentHeight: rows.totalHeight,
                                    viewportHeight: mixerViewportHeight)
                                let mixerPosition = keepsAllRows ? verticalScroll.stationaryMixerTiles : verticalScroll.tiles
                                #else
                                let mixerPosition = verticalScroll.tiles
                                #endif
                                TimelineMixerLayer(position: mixerPosition, identity: TimelineMixerIdentity(revision: controlsRevision, mixerRevision: mixerRevision, song: songID, width: mountedLabelWidth, viewportHeight: mixerViewportHeight, heights: rows.heights, selection: hostedTrackSelection, documentHeight: contentHeight, rulerHeight: rulerHeight, widthViewport: resizeViewport, hiddenTracks: visibility.trackMixer)) { visibleY in
                                Group {
                                #if os(macOS)
                                TimelineMixerSelection(show: show) { selectedTracks in
                                let slots = mixerRowPool.slots(ids: trackIDs, offsets: rows.offsets, heights: rows.heights,
                                                               top: rulerHeight, visibleY: visibleY,
                                                               viewportHeight: mixerViewportHeight,
                                                               width: mountedLabelWidth, widthViewport: resizeViewport,
                                                               pinned: TrackSelectionRouter.shared.pinnedTracks, keepsAllRows: keepsAllRows)
                                NativeTimelineMixerRows(size: CGSize(width: mountedLabelWidth, height: contentHeight), rows: slots.map { slot in
                                    let track = song.tracks[slot.index]
                                    return NativeTimelineMixerRowSpec(id: slot.id,
                                        frame: CGRect(x: 0, y: rulerHeight + rows.offsets[slot.index],
                                                      width: slot.width ?? mountedLabelWidth, height: slot.height),
                                        version: TimelineMixerRowVersion(project: projectID, song: song.id, track: track.id,
                                            metadata: mixerMetadata(track), index: slot.index,
                                            showsFader: (slot.width ?? mountedLabelWidth) >= 180, height: slot.height,
                                            audioHeight: rows.audioHeights[slot.index] * slot.height / max(1, rows.heights[slot.index]),
                                            envelopeHeight: rows.visibleEnvelopeHeight(at: slot.index) * slot.height / max(1, rows.heights[slot.index]),
                                            selection: selectedTracks.contains(track.id) ? selectedTracks : [],
                                            silenced: renderMetadata.isSilenced(track), showsIcons: false,
                                            nextTrack: slot.index + 1 < song.tracks.count ? song.tracks[slot.index + 1].id : nil,
                                            groupColumn: groupColumns[track.id] ?? MixerGroupColumn(),
                                            directory: mediaDirectory),
                                        retained: TrackSelectionRouter.shared.pinnedTracks.contains(track.id),
                                        libraryDrop: track.kind == .standard ? NativeLibraryTrackDrop(show: show, track: track.id) : nil)
                                }, followsContainerWidth: true, limitsWidthToViewport: resizeViewport != nil,
                                   limitsVisibilityToViewport: true) { slotIndex in
                                    let slot = slots[slotIndex]
                                        let index = slot.index
                                        let track = song.tracks[index]
                                        // envelopeHeights is the height of ONE envelope,
                                        // not the total below the audio row. Preserve the
                                        // complete row proportions in a retained slot.
                                        let heightRatio = slot.height / max(1, rows.heights[index])
                                        let audioHeight = rows.audioHeights[index] * heightRatio
                                        let envelopeHeight = rows.visibleEnvelopeHeight(at: index) * heightRatio
                                            let silenced = renderMetadata.isSilenced(track)
                                            let controls = TimelineLiveMixerRow(show: show, track: track, index: index) { liveTrack in
                                            TrackMixerRow(show: show, projectID: show.snapshot.project.id, track: mixerMetadata(liveTrack), trackSelection: selectedTracks, nextTrack: index + 1 < song.tracks.count ? song.tracks[index + 1].id : nil, number: index + 1, selected: selectedTracks.contains(track.id), silenced: silenced, showsMeterScale: true, showsFader: (slot.width ?? mountedLabelWidth) >= 180, compactHeight: audioHeight < 64, minimalHeight: audioHeight < 56, isFolder: index + 1 < song.tracks.count && song.tracks[index + 1].parentTrackID == track.id, groupColumn: groupColumns[track.id] ?? MixerGroupColumn(), groupSelection: selectedTracks.contains(track.id) && selectedTracks.count > 1 ? { show.groupTracks(selectedTracks) } : nil, select: { selectTrack(track.id, in: song) }, importVideo: { documents.chooseVideo(track: track.id) }, projectDirectory: mediaDirectory, deleteTracks: { requestTrackDeletion($0) }).equatable()
                                            }
                                            if envelopeHeight > 0 {
                                                VStack(spacing: 0) {
                                                    controls.frame(height: audioHeight).clipped()
                                                    TrackAutomationLaneHeaders(show: show, track: track, height: envelopeHeight)
                                                }.frame(maxWidth: .infinity).frame(height: slot.height).clipped()
                                            } else {
                                                // The native row already receives its exact new frame.
                                                // Let the same controls fill that proposal instead of
                                                // replacing their hosting root for every height pixel.
                                                controls.frame(maxWidth: .infinity, maxHeight: .infinity).clipped()
                                            }
                                }
                                }
                                #else
                                TimelineTrackRowsContainer(width: mountedLabelWidth, height: contentHeight,
                                                        top: rulerHeight, offsets: rows.offsets, rowHeights: rows.heights) {
                                    ForEach(Array(song.tracks.enumerated()), id: \.element.id) { index, track in
                                        if mixerRowIsMounted(start: rulerHeight + rows.offsets[index], height: rows.heights[index], visibleY: visibleY, viewportHeight: ceil(geometry.size.height / 512) * 512) {
                                            let silenced = renderMetadata.isSilenced(track)
                                            VStack(spacing: 0) {
                                            TimelineLiveMixerRow(show: show, track: track, index: index) { liveTrack in
                                            TrackMixerRow(show: show, projectID: show.snapshot.project.id, track: mixerMetadata(liveTrack), trackSelection: selectedTracks, nextTrack: index + 1 < song.tracks.count ? song.tracks[index + 1].id : nil, number: index + 1, selected: selectedTracks.contains(track.id), silenced: silenced, showsMeterScale: true, showsFader: mountedLabelWidth >= 180, compactHeight: rows.audioHeights[index] < 64, minimalHeight: rows.audioHeights[index] < 56, isFolder: index + 1 < song.tracks.count && song.tracks[index + 1].parentTrackID == track.id, groupColumn: groupColumns[track.id] ?? MixerGroupColumn(), groupSelection: selectedTracks.contains(track.id) && selectedTracks.count > 1 ? { show.groupTracks(selectedTracks) } : nil, select: { selectTrack(track.id, in: song) }, importVideo: { documents.chooseVideo(track: track.id) }, projectDirectory: mediaDirectory, deleteTracks: { requestTrackDeletion($0) }).equatable()
                                            }.frame(height: rows.audioHeights[index]).clipped()
                                            TrackAutomationLaneHeaders(show: show, track: track, height: rows.envelopeHeights[index])
                                            }.frame(height: rows.heights[index]).clipped()
                                        } else { Color.clear.frame(height: rows.heights[index]) }
                                    }
                                }
                                #endif
                                }
                                #if os(macOS)
                                .frame(maxWidth: .infinity).frame(height: contentHeight)
                                #else
                                .frame(width: mountedLabelWidth, height: contentHeight)
                                #endif
                                .clipped()
                                #if !os(macOS)
                                .background(interfaceTheme.panel)
                                #endif
                                    .overlay(alignment: .topLeading) {
                                        MixerTrackNumberDivider(gutterWidth: groupColumns.values.first?.width ?? 0, numberExtra: groupColumns.values.first?.numberExtra ?? 0)
                                            .frame(height: rows.totalHeight).offset(y: rulerHeight)
                                    }
                                    .overlay(alignment: .bottomLeading) {
                                        #if os(macOS)
                                        TimelineEmptyMixerInput(clearSelection: clearTrackSelection, addTrack: addStandardTrackAtEnd)
                                            .frame(maxWidth: .infinity).frame(height: max(0, contentHeight - rulerHeight - rows.totalHeight))
                                        #else
                                        Color.clear
                                            .frame(width: mountedLabelWidth, height: max(0, contentHeight - rulerHeight - rows.totalHeight))
                                            .contentShape(Rectangle())
                                            .onTapGesture(count: 2) { addStandardTrackAtEnd() }
                                            .onTapGesture { clearTrackSelection() }
                                        #endif
                                    }
                                }.equatable()
                                #if os(macOS)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .clipped()
                                #else
                                .frame(width: labelWidth, alignment: .leading)
                                .clipped().allowsHitTesting(labelWidth > 0)
                                #endif
                                    #if os(macOS)
                                    .background(EditorSelectionArea(scope: .tracks) {
                                        let tracks = song.tracks.filter { $0.kind == .standard }
                                        show.setMixerTrackSelection(Set(tracks.map(\.id)), anchor: tracks.first?.id)
                                        return !tracks.isEmpty
                                    })
                                    .background(TimelineMixerHeightWheelInput(change: { factor, smoothWheel in
                                        changeTrackHeight(factor, smoothWheel: smoothWheel, rows: rows)
                                    }, changeSelected: { factor in
                                        changeSelectedHeight(factor, song: song, rows: rows)
                                    }))
                                    #endif
                            } divider: {
                                Color.clear.frame(width: dividerWidth)
                            } timeline: {
                    let selectionLayout = makeSelectionLayout(song: song, rows: rows, renderKey: renderKey,
                        renderMetadata: renderMetadata, rulerHeight: rulerHeight)
                    #if os(macOS)
                    let selectionInput = makeSelectionInput(originalSong: originalSong, song: song, rows: rows,
                        rulerHeight: rulerHeight, selectionLayout: selectionLayout, renderKey: renderKey)
                    #endif
                    // The scroll host is structural. Only its inner rendering
                    // scope observes scale; native document extent is committed
                    // by GridDocumentSizeInput after that scope updates.
                    let initialDocumentWidth = extent * 10 * zoomState.value
                    #if os(macOS)
                    let hostedHeaderRequired = unifyingRegion != nil
                    #else
                    let hostedHeaderRequired = !song.parts.isEmpty || !(song.markers ?? []).isEmpty
                    #endif
                    // Lightweight native headers follow actual scroll bounds;
                    // retain metadata so scrolling can reveal items without a
                    // SwiftUI rebuild of the waveform document.
                    let importDrop: ([NSItemProvider], CGPoint) -> Bool = { providers, location in
                        if let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(FooterEffectTransfer.libraryType.identifier) }) {
                            let session = show.projectSessionID
                            _ = provider.loadDataRepresentation(forTypeIdentifier: FooterEffectTransfer.libraryType.identifier) { data, _ in
                                guard let data, let effect = try? JSONDecoder().decode(FooterEffectTransfer.self, from: data) else { return }
                                Task { @MainActor in
                                    guard session == show.projectSessionID else { return }
                                    _ = gridLibraryEffect(effect, at: location, perform: true, song: originalSong, rows: rows, rulerHeight: rulerHeight)
                                }
                            }
                            return true
                        }
                        guard location.y >= verticalScroll.offset + rulerHeight else { return false }
                        let pixelsPerSecond = 10 * zoomState.value
                        let y = location.y - rulerHeight
                        let index = rows.offsets.indices.first { y >= rows.offsets[$0] && y < rows.offsets[$0] + rows.heights[$0] }
                        if let index, originalSong.tracks[index].kind == .programChange { return false }
                        let track = index.map { originalSong.tracks[$0].id }
                        let start = itemPosition(location.x / pixelsPerSecond, song: song, pixelsPerSecond: pixelsPerSecond)
                        return documents.dropAtGrid(providers, start: start, track: track, song: originalSong.id)
                    }
                                GridScrollView(axis: .horizontal, contentWidth: initialDocumentWidth, contentHeight: contentHeight, fileDrop: { urls, point in
                                    importDrop(urls.map { NSItemProvider(item: $0 as NSURL, typeIdentifier: UTType.fileURL.identifier) }, point)
                                }, fileDropPreview: { urls, point in
                                    let pixelsPerSecond = 10 * zoomState.value
                                    insertionPreview.externalSources(urls)
                                    guard let point, point.y >= verticalScroll.offset + rulerHeight else { insertionPreview.update(nil); return }
                                    insertionPreview.update(itemPosition(point.x / pixelsPerSecond, song: song, pixelsPerSecond: pixelsPerSecond))
                                    let y = point.y - rulerHeight
                                    let index = rows.offsets.indices.first { y >= rows.offsets[$0] && y < rows.offsets[$0] + rows.heights[$0] }
                                    let endY = rulerHeight + rows.totalHeight
                                    let positions = index.map {
                                        StemProjectImporter.gridDropRows(in: originalSong.tracks, startingAt: $0, limit: urls.count)
                                    } ?? []
                                    let tracks = positions.map { index in
                                        GridInsertionPreview.ExternalRow(y: rulerHeight + rows.offsets[index],
                                            height: rows.laneHeights[index],
                                            color: originalSong.tracks[index].color ?? Track.defaultStandardColor)
                                    }
                                    insertionPreview.targetExternal(.init(rows: tracks, newTracksY: endY, newTrackHeight: row))
                                }, libraryEffectDrop: { data, point, perform in
                                    guard let effect = try? JSONDecoder().decode(FooterEffectTransfer.self, from: data) else { return false }
                                    return gridLibraryEffect(effect, at: point, perform: perform, song: originalSong, rows: rows, rulerHeight: rulerHeight)
                                }) {
                                TimelineCoordinatePlaneLayer(state: zoomState, extent: extent) { layoutWidth in
                                    ZStack(alignment: .topLeading) {
                                        TimelineItemsScaleLayer(state: zoomState, extent: extent, hasItems: hostedItems,
                                            gate: hostedItemsGate, coverage: hostedItemCoverage) { _, width, pixelsPerSecond in
                                        TimelineViewportLayer(horizontal: horizontalScroll, vertical: verticalScroll.tiles) { horizontalOffset, visibleY in
                                            let viewportWidth: CGFloat = max(0, gridViewportWidth - labelWidth - dividerWidth)
                                            let viewport = CGRect(x: horizontalOffset, y: visibleY, width: viewportWidth, height: geometry.size.height)
                                            makeTimelineDrawing(viewport: viewport, song: song, rows: rows, renderKey: renderKey,
                                                rulerHeight: rulerHeight, extent: extent, documentWidth: width, metadata: renderMetadata,
                                                nativeAudioItems: nativeAudioItems, hostedMetalRequired: hostedMetalRequired,
                                                usesMetalWaveforms: usesMetalWaveforms).equatable()
                                        }
                                        }.frame(width: layoutWidth, height: contentHeight)
                                        TimelineWaveformPreviewScaleLayer(state: zoomState, extent: extent, preview: itemWaveformPreview) { _, width, pixelsPerSecond in
                                        TimelineViewportLayer(horizontal: horizontalScroll, vertical: verticalScroll.tiles) { horizontalOffset, visibleY in
                                            ItemWaveformPreviewOverlay(preview: itemWaveformPreview, visibleRect: CGRect(x: horizontalOffset, y: visibleY, width: gridViewportWidth, height: geometry.size.height), song: song, rows: rows, selectionLayout: selectionLayout, renderKey: renderKey, rulerHeight: rulerHeight, extent: extent, selectedClips: selectedClips, mediaDirectory: mediaDirectory, documentWidth: width, renderMetadata: renderMetadata, nativeGainItems: nativeAudioItems)
                                        }
                                        }.frame(width: layoutWidth, height: contentHeight).allowsHitTesting(false)
                                        TimelineScaleLayer(state: zoomState, extent: extent) { _, width, pixelsPerSecond in
                                            ForEach(Array(song.tracks.enumerated()).filter { $0.element.kind == .programChange }, id: \.element.id) { index, track in
                                                ProgramChangeMarkerLane(show: show, track: track, pixelsPerSecond: pixelsPerSecond, height: rows.audioHeights[index])
                                                    .frame(width: width, height: rows.audioHeights[index])
                                                    .offset(y: rulerHeight + rows.offsets[index])
                                            }
                                            #if os(macOS)
                                            ForEach(Array(song.tracks.enumerated()).filter { $0.element.kind == .chords && $0.element.chordMarkers?.isEmpty == false }, id: \.element.id) { index, track in
                                                ChordMarkerLane(show: show, track: track, song: song, pixelsPerSecond: pixelsPerSecond, height: rows.audioHeights[index])
                                                    .frame(width: width, height: rows.audioHeights[index])
                                                    .offset(y: rulerHeight + rows.offsets[index])
                                            }
                                            #endif
                                        }.frame(width: layoutWidth, height: contentHeight, alignment: .topLeading)
                                        TimelineRecordingScaleLayer(state: zoomState, extent: extent) { _, width, pixelsPerSecond in
                                        TimelineViewportLayer(horizontal: horizontalScroll, vertical: verticalScroll.tiles) { horizontalOffset, visibleY in
                                            RecordingGridOverlay(visibleRect: CGRect(x: horizontalOffset,y: visibleY,width: gridViewportWidth,height: geometry.size.height),tracks: song.tracks, offsets: rows.offsets, heights: rows.audioHeights, rulerHeight: rulerHeight, scale: pixelsPerSecond, laneLayouts: rows.lanes)
                                        }
                                        }.frame(width: layoutWidth,height: contentHeight,alignment: .topLeading)
                                        #if !os(macOS)
                                        TimelineScaleLayer(state: zoomState, extent: extent) { _, width, pixelsPerSecond in
                                        TimelineViewportLayer(horizontal: horizontalScroll, vertical: verticalScroll.tiles) { horizontalOffset, visibleY in
                                            let visibleStart = max(0, horizontalOffset - 1024) / pixelsPerSecond
                                            let visibleEnd = (horizontalOffset + gridViewportWidth + 1536) / pixelsPerSecond
                                            ZStack(alignment: .topLeading) {
                                        ForEach(Array(originalSong.tracks.enumerated()).filter { index, track in track.clips.contains { $0.id == movingClip } || (rulerHeight + rows.offsets[index] + rows.heights[index] >= visibleY - 512 && rulerHeight + rows.offsets[index] <= visibleY + geometry.size.height + 1024) }, id: \.element.id) { index, track in
                                            ForEach(track.clips.filter { $0.id == movingClip || ($0.startTime <= visibleEnd && $0.startTime + $0.duration >= visibleStart) }) { clip in
                                                let itemY: CGFloat = rulerHeight + rows.offsets[index] + rows.itemLaneOffset(clip.id, track: index) + GridSelectionItem.verticalInset
                                                tabletItemInput(clip, track: track, index: index, rows: rows, song: song, originalSong: originalSong,
                                                    pixelsPerSecond: pixelsPerSecond, itemY: itemY, rulerHeight: rulerHeight)
                                            }
                                        }
                                            }.frame(width: layoutWidth, height: contentHeight, alignment: .topLeading)
                                        }.frame(width: layoutWidth, height: contentHeight)
                                        }
                                        #endif
                                        TimelinePinnedLayer(position: verticalScroll.pinned, width: layoutWidth, height: contentHeight) { verticalOffset in
                                        ZStack(alignment: .topLeading) {
                                        #if os(macOS)
                                        NativeTimelineBaseSlot(controller: nativeBase, kind: .ruler)
                                            .frame(width: layoutWidth, height: contentHeight, alignment: .topLeading)
                                        #endif
                                        TimelineHeaderScaleLayer(state: zoomState, extent: extent, song: song.id,
                                            hasContent: hostedHeaderRequired, preview: insertionPreview) { _, width, pixelsPerSecond in
                                        TimelineScrollLayer(position: horizontalScroll) { horizontalOffset in
                                            ZStack(alignment: .topLeading) {
                                        let headerViewport = TimelineHeaderViewport.covering(offset: horizontalOffset, width: gridViewportWidth, height: geometry.size.height)
                                        TimelineStaticHeaderLayer(identity: TimelineStaticHeaderIdentity(controller: ObjectIdentifier(show), project: show.snapshot.project.id, renderKey: renderKey,
                                            documentSize: CGSize(width: width, height: contentHeight), viewport: headerViewport, rulerHeight: rulerHeight, extent: extent,
                                            verticalOffset: verticalOffset, editingRegion: editingRegion, unifyingRegion: unifyingRegion, selectedRegion: selectedRegion, selectedRegions: selectedRegionIDs, locale: locale)) {
                                            let visibleStart = max(0, headerViewport.minX - 1024) / pixelsPerSecond
                                            let visibleEnd = (headerViewport.maxX + 1536) / pixelsPerSecond
                                            ZStack(alignment: .topLeading) {
                                        #if !os(macOS)
                                        TimelineHeader(visibleRect: CGRect(x: headerViewport.minX, y: 0, width: headerViewport.width, height: rulerHeight), song: song, renderKey: renderKey, extent: extent, documentWidth: width, cachedLanes: regionLanes, cachedParentIDs: renderMetadata.regionParentIDs, cachedTempoSections: renderMetadata.sections(until: extent)).equatable()
                                            .frame(width: layoutWidth, height: rulerHeight).offset(y: verticalOffset)
                                        TimelineMarkerLane(visibleRect: CGRect(x: headerViewport.minX, y: 0, width: headerViewport.width, height: TimelineHeaderBands.regionRowHeight), song: song, renderKey: renderKey, extent: extent, documentWidth: width)
                                            .frame(width: layoutWidth, height: TimelineHeaderBands.regionRowHeight).clipped()
                                            .offset(y: verticalOffset + headerBands.regionLaneHeight)
                                        #endif
                                        #if os(macOS)
                                        ForEach(Array(song.parts.enumerated()).filter { headerBands.showRegions && $0.element.parentRegionID == nil && $0.element.id == unifyingRegion }, id: \.element.id) { index, part in
                                            regionPopupAnchor(part, index: index, pixelsPerSecond: pixelsPerSecond,
                                                verticalOffset: verticalOffset, lane: regionLanes.lanes[part.id] ?? 0,
                                                isParent: renderMetadata.regionParentIDs.contains(part.id))
                                        }
                                        #else
                                        ForEach(Array(song.parts.enumerated()).filter { $0.element.parentRegionID == nil && ($0.element.id == editingRegion || $0.element.id == unifyingRegion || $0.element.id == movingRegion || $0.element.id == resizingRegion || ($0.element.startTime <= visibleEnd && $0.element.endTime >= visibleStart)) }, id: \.element.id) { index, part in
                                            let edgePadding: CGFloat = renderMetadata.regionParentIDs.contains(part.id) ? 0 : 10
                                            let regionWidth: CGFloat = max(1, CGFloat(part.endTime - part.startTime) * pixelsPerSecond) + edgePadding * 2
                                            regionHitArea(part, song: originalSong, pixelsPerSecond: pixelsPerSecond, canUnify: overlapCache.regions(song: originalSong, revision: revision).contains(part.id))
                                                .frame(width: regionWidth, height: TimelineHeaderBands.regionRowHeight + (edgePadding > 0 ? 8 : 0))
                                                .overlay(alignment: .center) {
                                                    if selectedRegionIDs.contains(part.id) {
                                                        Rectangle().strokeBorder(Color.white, lineWidth: 1.5)
                                                            .padding(.horizontal, edgePadding)
                                                            .padding(.vertical, edgePadding > 0 ? 4 : 0)
                                                            .allowsHitTesting(false)
                                                    }
                                                }
                                                .background { regionEditorAnchors(part, index: index) }
                                                .alignmentGuide(.leading) { _ in 0 }
                                                .alignmentGuide(.top) { _ in 0 }
                                                .offset(x: part.startTime * pixelsPerSecond - edgePadding, y: verticalOffset + CGFloat(regionLanes.lanes[part.id] ?? 0) * TimelineHeaderBands.regionRowHeight - (edgePadding > 0 ? 4 : 0))
                                        }
                                        #endif
                                        #if !os(macOS)
                                        Color.clear.frame(width: layoutWidth, height: barLaneHeight).contentShape(Rectangle()).offset(y: rulerHeight - barLaneHeight + verticalOffset)
                                            .gesture(SpatialTapGesture().onEnded { value in
                                                show.send(.editSeek, value: gridPosition(min(1, max(0, value.location.x / width)) * extent, song: song, pixelsPerSecond: pixelsPerSecond))
                                            })
                                        #endif
                                            }.frame(width: layoutWidth, height: contentHeight, alignment: .topLeading)
                                        }.equatable()
                                        // This fixed coordinate plane has its own origin; parent alignment
                                        // does not depend on the independently positioned header descendants.
                                        .alignmentGuide(.leading) { _ in 0 }
                                        .alignmentGuide(.top) { _ in 0 }
                                        // Ruler-anchored heads sit on the tick lane like the needles,
                                        // and their lines cross the tempo envelope below it.
                                        TimelineAreaOverlay(song: song.id, scale: pixelsPerSecond, height: geometry.size.height, rulerHeight: headerBands.rulerBottom)
                                            .offset(y: verticalOffset)
                                        GridExternalFilePreviewOverlay(preview: insertionPreview, scale: pixelsPerSecond,
                                            viewport: CGRect(x: horizontalOffset, y: verticalOffset,
                                                width: max(1, gridViewportWidth - labelWidth - dividerWidth), height: geometry.size.height), rulerHeight: rulerHeight)
                                        GridInsertionPreviewOverlay(preview: insertionPreview, scale: pixelsPerSecond, rulerHeight: headerBands.rulerBottom, viewportHeight: geometry.size.height)
                                            .offset(y: verticalOffset).allowsHitTesting(false)
                                        #if !os(macOS)
                                        RegionBoundaryOverlay(parts: song.parts, scale: pixelsPerSecond, originX: max(0, horizontalOffset - 512), lanes: regionLanes)
                                            .frame(width: gridViewportWidth + 1024, height: geometry.size.height)
                                            .offset(x: max(0, horizontalOffset - 512), y: verticalOffset)
                                            .allowsHitTesting(false)
                                        // Draw needles last so coincident region/marker lines cannot cover them.
                                        TimelinePlaybackLayer(show: show) { playback in
                                            ZStack(alignment: .topLeading) {
                                                cursor(position: show.snapshot.transport.editPosition ?? show.snapshot.transport.position, duration: extent, width: width, height: contentHeight, secondary: false, rulerHeight: rulerHeight, verticalOffset: verticalOffset, subPosition: playback.subPosition)
                                                if show.snapshot.transport.playing || show.snapshot.transport.paused == true {
                                                    cursor(position: playback.mainPosition, duration: extent, width: width, height: contentHeight, secondary: false, rulerHeight: rulerHeight, verticalOffset: verticalOffset, playback: true)
                                                }
                                                if show.subCursorVisible {
                                                cursor(position: playback.subPosition, duration: extent, width: width, height: contentHeight, secondary: true, rulerHeight: rulerHeight, verticalOffset: verticalOffset, subPosition: playback.subPosition)
                                                    .modifier(SubCursorBlink())
                                                }
                                            }.frame(width: layoutWidth, height: contentHeight, alignment: .topLeading)
                                        }
                                        #endif
                                            }.frame(width: layoutWidth, height: contentHeight, alignment: .topLeading)
                                        }
                                        }.frame(width: layoutWidth, height: contentHeight)
                                        }
                                        }

                                    }
                                    #if os(macOS)
                                    .overlay(alignment: .topLeading) {
                                        NativeTimelineBaseSlot(controller: nativeBase, kind: .foreground)
                                            .frame(width: layoutWidth, height: contentHeight, alignment: .topLeading)
                                    }
                                    .background {
                                        NativeTimelineBaseBackground(controller: nativeBase, state: zoomState,
                                            configuration: makeNativeBaseConfiguration(song: song, originalSong: originalSong,
                                                rows: rows, metadata: renderMetadata, selectionInput: selectionInput, selectionLayout: selectionLayout,
                                                extent: extent, headerBands: headerBands, regionLanes: regionLanes,
                                                contentHeight: contentHeight, layoutWidth: layoutWidth,
                                                viewportSize: CGSize(width: documentViewportWidth, height: geometry.size.height),
                                                audioBody: nativeAudioBody))
                                            .frame(width: layoutWidth, height: contentHeight, alignment: .topLeading)
                                    }
                                    #endif
                                    .overlay(alignment: .topLeading) {
                                        if !cutGridItems.isEmpty {
                                            TimelineScaleLayer(state: zoomState, extent: extent) { _, width, pixelsPerSecond in
                                                TimelineViewportLayer(horizontal: horizontalScroll, vertical: verticalScroll.tiles) { horizontalOffset, visibleY in
                                                    GridCutItemsOverlay(song: song, rows: rows, items: cutGridItems,
                                                        rulerHeight: rulerHeight, scale: pixelsPerSecond,
                                                        viewport: CGRect(x: horizontalOffset, y: visibleY,
                                                            width: documentViewportWidth, height: geometry.size.height))
                                                        .frame(width: width, height: contentHeight, alignment: .topLeading)
                                                }
                                            }.allowsHitTesting(false)
                                        }
                                    }
                                    #if !os(macOS)
                                    .coordinateSpace(name: "timeline")
                                    #endif
                                    .frame(width: layoutWidth, height: contentHeight, alignment: .topLeading)
                                    .contentShape(Rectangle())
                                    #if !os(macOS)
                                    .onDrop(of: [UTType.fileURL, .catLiveLyrics, LibrarySamplerTransfer.type, FooterEffectTransfer.libraryType], isTargeted: nil, perform: importDrop)
                                    #endif
                                }
                                }
                                #if os(macOS)
                                .frame(maxWidth: .infinity).frame(height: contentHeight)
                                .background(alignment: .topLeading) {
                                    TimelineGridSurfaceBackground(rulerHeight: rulerHeight)
                                }
                                #else
                                .frame(width: documentViewportWidth, height: contentHeight)
                                #endif
                            }
                            #if os(macOS)
                            .frame(maxWidth: .infinity, alignment: .topLeading).frame(height: contentHeight)
                            #else
                            .frame(width: gridViewportWidth, height: contentHeight, alignment: .topLeading)
                            #endif
                            #if os(macOS)
                            .background(SidebarScrollProbe(controller: mixerScrollController, prepareScroll: { offset in
                                let previous = verticalScroll.tiles.offset
                                verticalScroll.update(offset)
                                let restoreWidths = mixerResizeState.includeWidthReserve()
                                if restoreWidths {
                                    // The resize scope lives outside the native document host.
                                    // Commit it once before a simultaneous scroll exposes rows.
                                    mixerScrollController.scrollView?.window?.contentView?.layoutSubtreeIfNeeded()
                                }
                                // Match the smaller GPU preparation reserve. A jump outside
                                // it must lay out the destination before revealing its pixels.
                                let leading = MetalWaveformRenderer.isSupported ? TimelineWaveformCoverage.guardBand : 256
                                let trailing = MetalWaveformRenderer.isSupported ? TimelineWaveformCoverage.trailingReserve : 768
                                return offset < previous - leading || offset > previous + trailing || restoreWidths
                            }))
                            #endif
                        }
                        #if os(macOS)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        #else
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        #endif
                        .overlay(alignment: .topLeading) {
                            mixerHeader(columns: mixerColumns, maximum: maximumLabelWidth, rulerHeight: rulerHeight) {
                                VStack(spacing: 0) {
                                    #if os(macOS)
                                    let controlHeight = barLaneHeight
                                    let titleInset: CGFloat = 5
                                    if headerBands.showRegions {
                                        mixerBandTitle("Regions", height: TimelineHeaderBands.regionRowHeight)
                                        Color.clear.frame(height: max(0, headerBands.regionLaneHeight - TimelineHeaderBands.regionRowHeight))
                                        mixerBandTitle("Parts", height: TimelineHeaderBands.regionRowHeight)
                                            .overlay(alignment: .trailing) {
                                                Button("Arrangement") { beginMarker(section: true) }
                                                    .controlSize(.small).padding(.trailing, 5)
                                            }
                                        Color.clear.frame(height: TimelineHeaderBands.thinMarkerHeight)
                                    }
                                    #else
                                    let controlHeight = rulerHeight
                                    let titleInset: CGFloat = 0
                                    #endif
                                    HStack(spacing: 4) {
                                        #if os(macOS)
                                        Text(verbatim: "Track Mixer").font(.jarasSystem(size: 12, weight: .semibold)).lineLimit(1)
                                        #else
                                        Text("Track-Mixer").lineLimit(1)
                                        #endif
                                        Spacer(minLength: 0)
                                        if !remotePresentation {
                                            #if !os(macOS)
                                            Button { snapEnabled.toggle() } label: {
                                                TransportControlIcon(name: "magnet")
                                                    .foregroundStyle(snapEnabled ? JarasTheme.green : JarasTheme.yellow)
                                                    .frame(width: 24, height: 24).contentShape(Rectangle())
                                            }.buttonStyle(.plain).accessibilityLabel("Timeline snapping")
                                                .accessibilityIdentifier("timeline-snap")
                                                .accessibilityValue(snapEnabled ? "On" : "Off")
                                                .jarasHelp(snapEnabled ? "Snap on — Shift temporarily disables snapping" : "Snap off — free positioning")
                                            #endif

                                            TrackMixerComponentsPresetButton()
                                            Button { showingTrackVisibility = true } label: {
                                                ControlIcon(name: "eye", active: showingTrackVisibility)
                                                    .frame(width: 24, height: 24).contentShape(Rectangle())
                                            }.buttonStyle(.plain).accessibilityLabel("Visibilidade das pistas")
                                                .help(Text(verbatim: "Hide/View-Tracks"))
                                        }
                                        #if !os(macOS)
                                        if !remotePresentation {
                                            Button {
                                                pendingTimebase = (show.snapshot.project.id, originalSong.id, originalSong.projectTime.timebase != .relative)
                                                confirmingTimebase = true
                                            } label: {
                                                TransportControlIcon(name: "itemTimebase")
                                                    .font(.jarasSystem(size: 13, weight: .semibold))
                                                    .foregroundStyle(originalSong.projectTime.timebase == .relative && movingRegion == nil ? JarasTheme.green : JarasTheme.yellow)
                                                    .frame(width: 24, height: 24).contentShape(Rectangle())
                                            }.buttonStyle(.plain)
                                                .accessibilityLabel("Relative timebase")
                                                .accessibilityIdentifier("timeline-timebase")
                                                .accessibilityValue(originalSong.projectTime.timebase == .relative && movingRegion == nil ? "Enabled" : "Disabled")
                                                .disabled(movingRegion != nil)
                                        }
                                        #endif
                                        Button { addingTrack = true } label: {
                                            Text(verbatim: "Add").font(.jarasSystem(size: 10, weight: .semibold))
                                                .foregroundStyle(JarasTheme.accent).frame(width: 32, height: 24)
                                                .background(JarasTheme.accent.opacity(0.09)).clipShape(RoundedRectangle(cornerRadius: 4))
                                                .contentShape(Rectangle()).fixedSize(horizontal: true, vertical: false)
                                        }.buttonStyle(.plain).accessibilityLabel("Add Track").jarasHelp("Criar pista")
                                        #if os(macOS)
                                        Button { tempoEnvelopeVisible.toggle() } label: {
                                            Image(systemName: tempoEnvelopeVisible ? "chevron.up" : "chevron.down")
                                                .font(.system(size: 10, weight: .semibold))
                                                .foregroundStyle(tempoEnvelopeVisible ? Color.cyan : JarasTheme.secondary)
                                                .frame(width: 22, height: 24).contentShape(Rectangle())
                                        }.buttonStyle(.plain).accessibilityLabel("Tempo envelope")
                                            .accessibilityValue(tempoEnvelopeVisible ? "On" : "Off")
                                            .accessibilityIdentifier("tempo-envelope-toggle").jarasHelp("Tempo envelope")
                                        #endif
                                    }
                                    .font(.jarasSystem(size: 9, weight: .bold, design: .monospaced))
                                    .foregroundStyle(JarasTheme.secondary)
                                    .padding(.leading, titleInset)
                                    .padding(.trailing, mixerColumns.iconExtension + 5)
                                    .frame(height: controlHeight)
                                    #if os(macOS)
                                    if envelopeHeight > 0 {
                                        tempoEnvelopeMixerHeader(height: envelopeHeight, baseHeight: DesktopTempoEnvelope.baseHeight)
                                    }
                                    #endif
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .clipped().background(TimelineMixerBackground())
                                .overlay(alignment: .bottom) {
                                    Rectangle().fill(JarasTheme.timelineHeaderLine).frame(height: 1).allowsHitTesting(false)
                                }
                            }
                        }
                        .overlay(alignment: .topLeading) {
                            #if os(macOS)
                            TimelineTrackHeightResizeInput(project: projectID, song: song.id,
                                tracks: song.tracks.map(\.id), offsets: rows.offsets, heights: rows.audioHeights,
                                laneCounts: rows.lanes.map(\.count), compactRows: song.tracks.map(\.allowsCompactMixerHeight), scales: rows.scales, baseHeight: row,
                                top: rulerHeight, verticalOffset: verticalScroll.offset,
                                scrollView: { mixerScrollController.scrollView },
                                mixerWidth: labelWidth, interactionBlocked: gridInteractionBlocked,
                                controlExclusions: { TrackSelectionRouter.shared.heightResizeExclusions(in: $0) },
                                change: { id, scale, ended in
                                    if ended {
                                        show.setTrackHeightScale(id, scale: scale, project: projectID, song: song.id)
                                        rowHeightState.clearPreview()
                                    } else {
                                        if rowHeightState.preview.isEmpty { trackHeightMotion.cancel(); rowHeightState.set(row) }
                                        rowHeightState.preview(id, scale: scale)
                                    }
                                }, cancel: { rowHeightState.clearPreview() })
                            #endif
                        }
                        #if !os(macOS)
                        .overlay(alignment: .topLeading) {
                            mixerDivider(columns: mixerColumns, maximum: maximumLabelWidth)
                                .frame(width: 20, height: geometry.size.height)
                                .offset(x: labelWidth + dividerWidth / 2 - 10)
                        }
                        #endif
                        #if os(macOS)
                        .background {
                            GeometryReader { viewport in
                                let width = max(0, viewport.size.width - TimelineVerticalBar.width - labelWidth - dividerWidth)
                                let limits = DesktopTimelineToolbar.Limits(
                                    zoom: TimelineZoomLimits.minimumZoom(viewportWidth: width)...TimelineZoomLimits.maximum,
                                    tracks: Double(rows.uniformLimits.lowerBound)...Double(rows.uniformLimits.upperBound))
                                Color.clear.onAppear { updateToolbarLimits(limits) }
                                    .onChange(of: limits) { updateToolbarLimits($0) }
                            }.allowsHitTesting(false).accessibilityHidden(true)
                        }
                        .onAppear { desktopTimelineToolbar?.trackHeight = Double(row); show.redundancyTrackHeight = Double(row) }
                        .onChange(of: row) { desktopTimelineToolbar?.trackHeight = Double($0); show.redundancyTrackHeight = Double($0) }
                        #endif
                    }
                    }
                }
            }
        }
        #if os(macOS)
        .onAppear {
            guard let toolbar = desktopTimelineToolbar else { return }
            toolbar.changeZoom = { [weak nativeBase] in nativeBase?.setToolbarZoom($0) }
            let heightState = rowHeightState
            let motion = trackHeightMotion
            toolbar.changeTrackHeight = { [weak toolbar] height in
                guard height.isFinite, let limits = toolbar?.limits.tracks, let song = show.current else { return }
                selectedHeightMotion.flush()
                show.resetTrackHeightScales(project: show.snapshot.project.id, song: song.id)
                motion.cancel()
                heightState.set(CGFloat(min(limits.upperBound, max(limits.lowerBound, height))))
            }
        }
         .onReceive(zoomState.$value.removeDuplicates()) { desktopTimelineToolbar?.zoom = $0; show.redundancyZoom = $0 }
        .onReceive(show.redundancyViewChanges) { zoom, height in
            if let zoom { nativeBase.setToolbarZoom(zoom) }
            if let height, let limits = desktopTimelineToolbar?.limits.tracks { rowHeightState.set(CGFloat(min(limits.upperBound,max(limits.lowerBound,height)))) }
        }
        .onChange(of: movingRegion != nil) { desktopTimelineToolbar?.movingRegion = $0 }
        .onReceive(show.smkTrackScroll) { direction in
            guard !remotePresentation else { return }
            mixerScrollController.refresh()
            mixerScrollController.scroll(to: mixerScrollController.metrics.offset + CGFloat(direction) * 72)
        }
        .background(EditorSelectionArea(scope: .grid, moveCursor: moveEditingCursor) { selectAllItems() })
        .background(RegionShortcut(show: show, hasDeletionSelection: { show.selectedProgramChange != nil || deleteTarget != .none }, scrollTimeline: { mixerScrollController.scrollTimelineByArrow($0) }, moveTrack: { direction in
            guard savedLabelWidth > 0, !isSetlistVisible(), let song = show.current else { return false }
            let tracks = visibility.visibleTracks(in: song.tracks, area: .trackMixer)
            guard !tracks.isEmpty else { return false }
            _ = show.stepMixerTrack(direction, visible: tracks.map(\.id))
            return true
        }, delete: { deleteSelection() }, undo: { show.undo() }, redo: { show.redo() }, create: createSelectedRegions,
        selectAll: { selectAllItems() }, copy: { copyGridItems() }, move: { copyGridItems(moving: true) }, duplicate: {
            if EditorSelectionRouter.shared.activeScope(in: NSApp.keyWindow) == .tracks {
                show.duplicateTracks(selectedTracks); return
            }
            let duplicated = show.duplicateItems(selectedClips)
            if !duplicated.isEmpty { selectedClips = duplicated; selectedClip = duplicated.first }
        }, paste: {
            if show.hasProgramChangeClipboard && GridMediaClipboard.shared.source() != .tracks && !(GridMediaClipboard.shared.source() == .items && GridMediaClipboard.shared.items != nil) {
                show.pasteProgramChange(); return
            }
            switch GridMediaClipboard.shared.source() {
            case .tracks:
                if GridMediaClipboard.shared.session == show.projectSessionID { show.pasteTracks() }
            case .files(let urls):
                show.cancelGridCut()
                documents.pasteMedia(urls, track: show.current?.tracks.first { selectedTracks.contains($0.id) }?.id)
            case .items:
                documents.pasteGridItems(selectedTracks: selectedTracks) { pasted in
                    if !pasted.isEmpty { selectedClips = pasted; selectedClip = pasted.first }
                }
            case .none: show.cancelGridCut()
            }
        }, createMarker: {
            beginMarker()
        }, createSectionMarker: { beginMarker(section: true) }, escape: {
            if !show.cutGridItems.isEmpty { show.cancelGridCut(); return }
            if NativeTimelineInputGate.shared.cancelActiveResize(for: NSApp.currentEvent?.window) { return }
            let transport = show.snapshot.transport
            let cancellingTransport = transport.queuedSectionMarkerId != nil || transport.loop.enabled ||
                transport.queuedRegionId != nil || transport.queue.songId != nil
            show.send(.escape, value: TimelineAreaSelection.shared.range == nil ? 0 : 1)
            if !cancellingTransport {
                TimelineAreaSelection.shared.clear()
                show.selectProgramChange(nil)
                selectedClip = nil; selectedClips.removeAll()
                selectedTrack = nil; selectedTracks.removeAll()
            }
        }))
        .onDisappear { selectedHeightMotion.flush(); trackHeightMotion.cancel(); rowHeightState.clearPreview(); itemWaveformPreview.clear(); resizedItemFrames.removeAll(); cancelRegionDrag() }
        .onChange(of: presentation.projectSession) { session in
            selectionTempoRequest = nil
            trackHeightMotion.useProjectSession(session)
            rowHeightState.clearPreview()
        }
        .onChange(of: gridInteractionBlocked) { blocked in
            if blocked { trackHeightMotion.cancel(); rowHeightState.clearPreview(); resizedItemFrames.removeAll(); cancelRegionDrag() }
        }
        #endif
        .sheet(isPresented: $showingTrackVisibility) {
            TrackVisibilityEditor(show: show, close: { showingTrackVisibility = false })
                .environment(\.locale, locale)
        }
        .sheet(item: $selectionTempoRequest) { request in
            SelectionTempoResultView(request: request, close: { selectionTempoRequest = nil })
                .environment(\.locale, locale)
        }
        .onChange(of: visibility.trackMixer) { _ in
            clearClipDrag(); resizingItem = nil; rowHeightState.clearPreview()
            let tracks = visibleSong?.tracks ?? []
            selectedTracks.formIntersection(tracks.map(\.id))
            if let id = selectedTrack, selectedTracks.contains(id) {} else { selectedTrack = selectedTracks.first }
            selectedClips.formIntersection(tracks.flatMap(\.clips).map(\.id))
            if let id = selectedClip, selectedClips.contains(id) {} else { selectedClip = selectedClips.first }
        }
        .sheet(isPresented: $showingSeparation, onDismiss: {
            #if os(macOS)
            DispatchQueue.main.async {
                guard let window = NSApp.keyWindow, window.attachedSheet == nil else { return }
                window.makeFirstResponder(nil)
            }
            #endif
        }) {
            CatStemProgressView(session: separation) { showingSeparation = false }
        }
        .sheet(isPresented: $showingReRender) {
            ItemReRenderProgressView(progress: reRenderProgress, title: reRenderTitle,
                                     cancel: glueCancellation.map { cancellation in { cancellation.cancel() } }) { showingReRender = false }
        }
        .sheet(item: $regionExport) { request in
            AudioExportView(project: request.project, song: request.song, mediaDirectory: request.mediaDirectory,
                            regionSelection: request.regions)
        }
        #if os(macOS)
        .sheet(isPresented: Binding(get: { editingRegion != nil }, set: { if !$0 { editingRegion = nil } })) {
            if let id = editingRegion, let part = show.current?.parts.first(where: { $0.id == id }) {
                RegionEditor(region: part, initialColor: part.color ?? 0x705264) { name, color, uppercase in
                    show.editRegion(part.id, name: name, color: color, uppercaseName: uppercase)
                }.environment(\.locale, locale)
            }
        }
        #endif
        .sheet(item: $itemExport) { ItemAudioExportView(request: $0) }
        .sheet(item: $videoExport) { request in
            ItemVideoExportView(request: request, show: show, close: { videoExport = nil })
                .environment(\.locale, locale)
        }
        .sheet(item: $renamingItem) { clip in
            ItemNameEditor(name: clip.name, apply: { show.renameItem(clip.id, name: $0) }, close: { renamingItem = nil })
        }
        .fileExporter(isPresented: $exportingMIDI, document: midiDocument, contentType: MIDIItemDocument.readableContentTypes[0], defaultFilename: midiExportName) { result in
            if case .failure(let error) = result { show.message = error.localizedDescription }
            midiDocument = nil
        }
        // A separate host view: two file exporters on one view conflict on older macOS.
        .background(Color.clear.fileExporter(isPresented: $exportingSheetMusic, document: sheetMusicDocument, contentType: .pdf, defaultFilename: midiExportName) { result in
            if case .failure(let error) = result { show.message = error.localizedDescription }
            sheetMusicDocument = nil
        })
        .sheet(isPresented: $showingItemTuner) { ItemTunerEditor(show: show, items: tuningItems) }
        .sheet(isPresented: $configuringRate) { ItemRateEditor(show: show, items: configuringRateItems) }
        .alert("Reset rate", isPresented: $showingRateReset) {
            Button("Cancel", role: .cancel) {}
            Button("Reset rate") { show.resetItemsRate(rateResetItems) }
        } message: { Text("Reset selected items to 1x without changing tempo markers?") }
        .alert("Reset duration", isPresented: $showingDurationReset) {
            Button("Cancel", role: .cancel) { durationResetRequest = nil }
            Button("Reset duration") {
                guard let request = durationResetRequest,
                      show.snapshot.project.id == request.project, show.current?.id == request.song else { return }
                durationResetRequest = nil
                Task { await show.resetItemsDuration(request.items, mediaDirectory: documents.currentURL?.deletingLastPathComponent()) }
            }
        } message: { Text("Restore the full original file duration for the selected items?") }
        .sheet(isPresented: Binding(get: { unifyingRegion != nil }, set: { if !$0 { unifyingRegion = nil } })) {
            if let id = unifyingRegion {
                UnifyRegionEditor {
                    let completed = show.unifyRegions(containing: id, name: $0)
                    if completed { unifyingRegion = nil }
                    return completed
                }
                    .environment(\.locale, locale)
            }
        }
        .sheet(item: $normalization) { ItemNormalizationEditor(show: show, documents: documents, items: $0.items) }
        #if !os(macOS)
        .alert(Text(verbatim: JarasLocalization.string(pendingTimebase?.relative == true ? "Enable relative timebase?" : "Disable relative timebase?")), isPresented: $confirmingTimebase) {
            Button("Cancel", role: .cancel) { pendingTimebase = nil }
            Button(pendingTimebase?.relative == true ? "Enable" : "Disable") {
                guard let pending = pendingTimebase, pending.project == show.snapshot.project.id,
                      let song = show.current, song.id == pending.song else { pendingTimebase = nil; return }
                var settings = song.projectTime
                settings.timebase = pending.relative ? .relative : .free
                if show.configureProjectTime(bpm: song.bpm, beats: song.meterBeats, unit: song.meterUnit, settings: settings) {
                    GlobalProjectTiming(bpm: song.bpm, beats: song.meterBeats, unit: song.meterUnit, settings: settings).save()
                }
                pendingTimebase = nil
            }
        } message: {
            Text(LocalizedStringKey(pendingTimebase?.relative == true ? "Relative timebase: changing the project BPM adjusts item duration and playback speed to follow the tempo. With Free timebase, changing the project BPM preserves item duration and playback speed. Tempo markers with their own timebase keep their individual settings." : "Free timebase: changing the project BPM changes the grid without stretching or shortening items. Item duration and playback speed are preserved. Tempo markers with their own timebase keep their individual settings."))
        }
        #endif
        .alert(Text(verbatim: confirmingSplit ? JarasLocalization.string("Split selected items at the edit cursor?") : ""), isPresented: $confirmingSplit) {
            Button("Cancel", role: .cancel) { itemsToSplit = [] }
            Button("Split") { show.splitItems(itemsToSplit, at: splitPosition); itemsToSplit = [] }
        }
        .alert("Delete selected tracks and their items?", isPresented: Binding(
            get: { trackDeletion != nil }, set: { if !$0 { trackDeletion = nil } }), presenting: trackDeletion) { request in
            Button("Cancel", role: .cancel) { }
            Button("Delete", role: .destructive) {
                // Keep the captured targets available even when dismissing the
                // alert has already cleared its presentation binding.
                guard request.project == show.snapshot.project.id, request.song == show.current?.id else { return }
                deleteTracks(request.tracks)
            }
        }
        .alert(Text(verbatim: confirmingRegionDelete ? JarasLocalization.string("Delete this region?") : ""), isPresented: $confirmingRegionDelete) {
            Button("Cancel", role: .cancel) { regionToDelete = nil }
            Button("Delete", role: .destructive) {
                if let target = regionToDelete, target.project == show.snapshot.project.id, target.song == show.current?.id {
                    show.deleteRegion(target.region, playlist: nil)
                }
                regionToDelete = nil
            }
        }
        #if os(macOS)
        .alert("Delete marker?", isPresented: Binding(get: { markerToDelete != nil },
            set: { if !$0 { markerToDelete = nil } }), presenting: markerToDelete) { target in
            Button("Cancel", role: .cancel) { markerToDelete = nil }
            Button("Delete", role: .destructive) {
                guard target.project == show.snapshot.project.id, target.song == show.current?.id else { return }
                show.deleteManualMarker(target.id)
            }
        }
        #endif
        .sheet(item: $editingMarker) { marker in
            if let source = marker.sourceRegionID, let part = show.current?.parts.first(where: { $0.id == source }) {
                RegionEditor(region: part, initialColor: part.color ?? marker.color) { name, color, uppercase in
                    show.editRegion(part.id, name: name, color: color, uppercaseName: uppercase)
                }.environment(\.locale, locale)
            } else {
                if marker.isSection {
                    ArrangementMarkerEditor(marker: marker, save: { show.setMarker($0) }).environment(\.locale, locale)
                } else {
                    NameColorEditor(title: "Editar marcador", initialName: marker.name, initialColor: marker.color, save: { name, color in
                        var edited = marker; edited.name = name; edited.color = color; show.setMarker(edited)
                    }, maximumNameLength: marker.unifiedRegionID == nil ? TimelineMarker.maximumNameLength : nil)
                        .environment(\.locale, locale)
                }
            }
        }
        .onReceive(show.$cutGridItems.removeDuplicates()) { cutGridItems = $0 }
        .onReceive(show.$detectBPMRegion) { id in
            guard let id, bpmWorker == nil else { return }; bpmRegions = [id]; confirmingBPMDetection = true; show.detectBPMRegion = nil
        }
        .onReceive(show.$detectBPMRegions) { ids in
            guard !ids.isEmpty, bpmWorker == nil else { return }
            bpmRegions = ids; confirmingBPMDetection = true; show.detectBPMRegions = []
        }
        .overlay {
            if bpmWorker != nil {
                ZStack {
                    Color.black.opacity(0.48).contentShape(Rectangle())
                    BPMDetectionProgress(fraction: bpmProgress)
                        .padding(22).frame(width: 300)
                        .background(JarasTheme.panel, in: RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(JarasTheme.line))
                }
            }
        }
        .alert(Text(verbatim: confirmingBPMDetection ? JarasLocalization.string("Detect BPM from the Click track?") : ""), isPresented: $confirmingBPMDetection) {
            Button("Cancel", role: .cancel) { bpmRegions = [] }
            Button("Detect BPM") { detectBPM() }
        }
        .onReceive(show.$tempoMarkerRequest.dropFirst()) { request in if request > 0 { beginTempoMarker() } }
        .onReceive(NotificationCenter.default.publisher(for: .timelineInsertAction, object: show)) { notification in
            guard !gridInteractionBlocked, let action = notification.userInfo?["action"] as? TimelineInsertAction else { return }
            switch action {
            case .marker: beginMarker()
            case .tempo: beginTempoMarker()
            case .parts: beginMarker(section: true)
            case .region: createSelectedRegions()
            case .midi: show.insertMIDIItem(selectedTrack: selectedTrack, selectedItems: selectedClips)
            }
        }
        .sheet(item: $editingTempoMarker) { marker in TempoMarkerEditor(marker: marker, save: { show.setMarker($0) }).environment(\.locale, locale) }
        .onReceive(show.$normalizeItemsRequest.dropFirst()) { request in if request > 0 { beginNormalize(selectedClips) } }
        .onReceive(show.$itemProcessingRequest.dropFirst()) { request in
            guard let request else { return }
            if request.action == .createRegionsFromItems {
                createSelectedRegions()
                return
            }
            guard !selectedClips.isEmpty else { return }
            if request.action == .reRenderItems { reRenderItems(selectedClips) }
            else if request.action == .unifyAudioItems { glueItems(selectedClips) }
        }
        .onChange(of: show.splitItemsRequest) { request in if request > 0 { splitSelectedItems(selectedClips) } }
        .onReceive(show.splitItemSelection) { ids in
            selectedClips = ids; selectedClip = ids.first
        }
        .onChange(of: show.addTrackRequest) { request in if request > 0 { addingTrack = true } }
        .onChange(of: show.timelineActiveLockOptions) { options in
            switch itemWaveformPreview.state?.adjustment {
            case .gain where options & TimelineLocks.itemVolume != 0,
                 .pan where options & TimelineLocks.itemPan != 0:
                itemWaveformPreview.clear()
            default: break
            }
            if options & TimelineLocks.itemPosition != 0 { clearClipDrag(); resizingItem = nil }
            if options & TimelineLocks.regions != 0 {
                movingRegion = nil; regionDelta = 0; regionMarkerRepulsion = nil
                resizingRegion = nil; regionSnapPoints = []
            }
        }
        .onReceive(show.mixerTrackSelectionChanges.removeDuplicates()) {
            AudioExportSelection.shared.setTracks($0, song: show.current?.id)
        }
        .onChange(of: show.selectedProgramChangeID) { id in
            guard id != nil else { return }
            selectedClips.removeAll(); selectedClip = nil; selectedTracks.removeAll(); selectedTrack = nil
            TimelineAreaSelection.shared.clear()
            #if os(macOS)
            if let window = NSApp.keyWindow { EditorSelectionRouter.shared.activate(.grid, in: window) }
            #endif
        }
        .onReceive(show.itemGainPreview) { preview in
            if let preview, preview.committedRevision != nil {
                itemWaveformPreview.finish(committed: show.current?.tracks.lazy.flatMap(\.clips).first { $0.id == preview.anchor })
            } else if let preview, preview.fromInspector {
                itemWaveformPreview.update(id: preview.anchor, gain: preview.gain, targets: preview.items)
            } else if preview == nil, let original = itemWaveformPreview.state, original.gain != nil {
                let clip = show.current?.tracks.lazy.flatMap(\.clips).first { $0.id == original.id }
                itemWaveformPreview.finish(committed: clip)
            }
        }
        .onChange(of: selectedClips) {
            show.reportItemSelection($0)
            if !$0.isEmpty { show.selectProgramChange(nil) }
            AudioExportSelection.shared.setClips($0, song: show.current?.id)
        }
        .onChange(of: show.current?.id) { _ in rowHeightState.clearPreview(); itemWaveformPreview.clear(); insertionPreview.update(nil); selectedClip = nil; selectedClips.removeAll(); selectedTrack = nil; selectedTracks.removeAll(); cancelRegionDrag() }
        .onChange(of: regionTouchDragging) { if !$0 { cancelRegionDrag() } }
        .background(interfaceTheme.background).sheet(isPresented: $addingTrack) {
            CreateTrackEditor(show: show, afterTrack: selectedTrack, close: { addingTrack = false }, created: { ids in
                let selectable = show.current?.tracks.filter { $0.kind == .standard && ids.contains($0.id) }.map(\.id) ?? []
                selectedTrack = selectable.last; selectedTracks = Set(selectable.suffix(1))
            }).environment(\.locale, locale)
        }
    }
    private func itemMixTargets(_ id: UUID) -> Set<UUID> {
        selectedClips.contains(id) ? selectedClips : [id]
    }
    private func muteSelectedItems(_ id: UUID) {
        guard let song = show.current,
              let clip = song.tracks.lazy.filter({ $0.kind == .standard }).flatMap(\.clips).first(where: { $0.id == id }) else { return }
        show.setItemsMix(itemMixTargets(id), muted: clip.muted != true)
    }

    private func makeSelectionLayout(song: Song, rows: TrackRowLayout, renderKey: TimelineRenderKey,
                                     renderMetadata: TimelineRenderMetadata, rulerHeight: CGFloat) -> GridSelectionLayout {
        let row = rows.baseHeight
        let invertedWaveforms = invertWaveformColors
        let itemsLocked = show.timelineItemsLocked
        return selectionLayoutCache.layout(key: renderKey, content: renderMetadata, rowHeight: row, rulerHeight: rulerHeight,
            rowOffsets: rows.offsets, laneHeights: rows.laneHeights, inverted: invertedWaveforms, itemsLocked: itemsLocked) {
            song.tracks.enumerated().flatMap { index, track -> [GridSelectionItem] in
                let y = rulerHeight + rows.offsets[index]
                let kind = track.kind
                let stacked = track.usesStackedStems
                let trackColor = track.color ?? JarasTheme.roleHex(track.role)
                let trackSilenced = renderMetadata.isSilenced(track)
                let blackTitle = TimelineItemWaveformColors.usesBlackTitle(trackColor: trackColor, silenced: false, inverted: false)
                let selectedBlackTitle = TimelineItemWaveformColors.usesBlackTitle(trackColor: trackColor, selected: true, silenced: false, inverted: false)
                return track.clips.enumerated().map { clipIndex, clip in
                    let projection = clip.isProjectionMedia
                    var item = GridSelectionItem(id: clip.id, rect: CGRect(x: clip.startTime, y: y + rows.itemLaneOffset(clip.id, track: index) + GridSelectionItem.verticalInset, width: clip.duration, height: rows.itemLaneHeight(clip.id, track: index) - 2 * GridSelectionItem.verticalInset), gain: clip.gain ?? 1, phaseInverted: clip.phaseInverted == true, pan: clip.pan ?? 0, editable: kind == .standard || projection, resizable: !itemsLocked, movable: !itemsLocked && ((kind != .timecode && kind != .click) || projection), contextActions: kind == .standard || kind == .click || projection, audioExportable: clip.audioMedia(on: track) != nil, rateEditable: clip.supportsRate(on: track), midiEditable: clip.midi != nil, textEditable: kind.isText && !projection, teleprompterText: kind.isTeleprompter && clip.text != nil && !projection, clickDouble: kind == .click && clip.audioFile == nil ? clip.clickDouble == true : nil, name: renderMetadata.itemTitle(for: clip, track: track), muted: clip.muted == true, hasFX: !(clip.fx?.inserted.isEmpty ?? true), fxBypassed: clip.fxBypassed == true, duration: clip.duration, fadeIn: clip.fadeIn ?? 0, fadeOut: clip.fadeOut ?? 0, fadeEligible: clip.supportsFades(on: track), fadeInCurve: clip.fadeInCurve ?? 0, fadeInSCurve: clip.fadeInSCurve ?? 1, fadeOutCurve: clip.fadeOutCurve ?? 0, fadeOutSCurve: clip.fadeOutSCurve ?? 1, trackIndex: index, clipIndex: clipIndex, laneIndex: rows.lanes[index].localLane(for: clip.id), laneHeightRatio: rows.itemLaneRatio(clip.id, track: index))
                    let silenced = trackSilenced || clip.muted == true
                    let inverted = invertedWaveforms && TimelineItemWaveformColors.hasWaveform(clip, track: track)
                    item.headerMode = .titleOnly
                    item.hasSelectableMediaHeader = clip.hasSelectableMediaHeader(on: track)
                    item.stacked = stacked
                    item.stackedOverlap = rows.lanes[index].hasStackedOverlap(clip.id)
                    item.elasticPoints = clip.elasticPoints ?? []
                    if !item.elasticPoints.isEmpty { item.elasticReferenceRate = song.elasticReferenceRate(clip) }
                    item.blackTitle = silenced || (!inverted && blackTitle)
                    item.selectedBlackTitle = silenced || (!inverted && selectedBlackTitle)
                    return item
                }
            }
            }
    }
    #if os(macOS)
    private func mixerBandTitle(_ title: String, height: CGFloat) -> some View {
        Text(verbatim: title)
            .font(.jarasSystem(size: 12, weight: .semibold))
            .foregroundStyle(JarasTheme.secondary)
            .padding(.leading, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: height)
            .overlay(alignment: .bottom) {
                Rectangle().fill(JarasTheme.timelineHeaderLine).frame(height: 1).allowsHitTesting(false)
            }
    }

    private func tempoEnvelopeMixerHeader(height: CGFloat, baseHeight: CGFloat) -> some View {
        HStack(spacing: 6) {
            Text(verbatim: "Tempo").font(.jarasSystem(size: 11, weight: .semibold))
            Spacer()
            if height >= 32 {
                VStack(alignment: .trailing, spacing: 0) {
                    Text(verbatim: "300")
                    Spacer(minLength: 0)
                    Text(verbatim: "60")
                }.font(.jarasSystem(size: 9)).monospacedDigit().padding(.vertical, 5)
            }
        }.padding(.horizontal, 5).frame(height: height)
            .foregroundStyle(JarasTheme.secondary)
            .overlay(alignment: .bottom) {
                Color.clear.frame(height: 6).contentShape(Rectangle())
                    .highPriorityGesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { value in
                            if tempoEnvelopeResizeOrigin == nil { tempoEnvelopeResizeOrigin = height }
                            tempoEnvelopeResizePreview = DesktopTempoEnvelope.height((tempoEnvelopeResizeOrigin ?? height) + value.translation.height)
                        }.onEnded { _ in
                            if let next = tempoEnvelopeResizePreview { tempoEnvelopeHeightScale = Double(next / max(1, baseHeight)) }
                            tempoEnvelopeResizeOrigin = nil
                            tempoEnvelopeResizePreview = nil
                        })
            }
    }

    private func updateToolbarLimits(_ limits: DesktopTimelineToolbar.Limits) {
        guard let toolbar = desktopTimelineToolbar, toolbar.limits != limits else { return }
        toolbar.limits = limits
    }

    private func makeNativeBaseConfiguration(song: Song, originalSong: Song, rows: TrackRowLayout,
                                             metadata: TimelineRenderMetadata, selectionInput: GridSelectionInput, selectionLayout: GridSelectionLayout,
                                             extent: Double, headerBands: TimelineHeaderBands, regionLanes: RegionLanes,
                                             contentHeight: CGFloat, layoutWidth: CGFloat,
                                             viewportSize: CGSize, audioBody: NativeTimelineAudioBodyConfiguration?) -> NativeTimelineBaseConfiguration {
        let controller = nativeBase
        let rulerHeight = headerBands.height
        let originalParts = Dictionary(uniqueKeysWithValues: originalSong.parts.map { ($0.id, $0) })
        let unifiable = overlapCache.regions(song: originalSong, revision: revision)
        let regionTargets = song.parts.compactMap { part -> NativeTimelineRegionTarget? in
            guard headerBands.showRegions, part.parentRegionID == nil, let original = originalParts[part.id] else { return nil }
            let hasChildren = metadata.regionParentIDs.contains(part.id)
            return NativeTimelineRegionTarget(id: part.id, start: part.startTime, end: part.endTime,
                lane: regionLanes.lanes[part.id] ?? 0, edgePadding: hasChildren ? 0 : 10,
                selected: selectedRegionIDs.contains(part.id),
                pinned: part.id == editingRegion || part.id == unifyingRegion || part.id == movingRegion || part.id == resizingRegion,
                input: nativeRegionInput(original, song: originalSong, canUnify: unifiable.contains(part.id), hasChildren: hasChildren))
        }
        return NativeTimelineBaseConfiguration(show: show, extent: extent, contentHeight: contentHeight,
            layoutWidth: layoutWidth, viewportSize: viewportSize, rulerHeight: rulerHeight,
            headerBands: headerBands, tempoEnvelopeSong: headerBands.tempoEnvelopeHeight > 0 ? originalSong : nil,
            header: NativeTimelineHeaderConfiguration(song: song, lanes: regionLanes,
                rulerSections: snapRulerSections(for: originalSong),
                parentIDs: metadata.regionParentIDs, regionTargets: regionTargets,
                edit: { marker in if marker.isTempo { editingTempoMarker = marker } else { editingMarker = marker } },
                rename: { id, name, region in
                    guard show.current?.id == originalSong.id else { return }
                    show.renameTimelineLabel(id, name: name, region: region, includesParts: true)
                },
                delete: { show.deleteManualMarker($0) }, confirmDelete: {
                    markerToDelete = (show.snapshot.project.id, originalSong.id, $0)
                }, convert: { show.modalNotice = show.convertMarkersToRegions(markerID: $0) }, seek: {
                    show.send(.editSeek, value: $0.position)
                }, move: {
                    guard !show.timelineRegionsLocked else { return }
                    show.setMarker($0)
                }, movementLocked: show.timelineRegionsLocked,
                editCursor: { show.snapshot.transport.editPosition ?? show.snapshot.transport.position },
                showRegions: headerBands.showRegions, showTempo: headerBands.showTempo),
            rows: rows, sections: metadata.sections(until: extent),
            divisions: song.projectTime.divisions,
            audioBody: audioBody, input: selectionInput,
            hostedItemsGate: hostedItemsGate,
            hostedItemCoverage: audioBody.map { TimelineHostedItemCoverage(items: $0.fallbackItems, identity: $0.fallbackIdentity) },
            hasHostedItems: metadata.hasItems && (audioBody?.hasFallbackItems ?? true),
            hasHostedProjection: {
                editingRegion != nil || unifyingRegion != nil ||
                itemWaveformPreview.state != nil || !LiveRecordingPreview.shared.takes.isEmpty ||
                insertionPreview.time != nil || !cutGridItems.isEmpty ||
                TimelineAreaSelection.shared.range?.song == song.id
            },
            itemGuide: { scale in
                if resizingItem != nil {
                    return CGRect(x: resizedItemStart * scale + 1, y: 0, width: max(0, (resizedItemEnd - resizedItemStart) * scale - 2), height: 0)
                }
                if let movingClip, let item = selectionLayout.item(id: movingClip, pixelsPerSecond: 1) {
                    return CGRect(x: movingStart * scale + 1, y: 0, width: max(0, item.duration * scale - 2), height: 0)
                }
                return nil
            },
            interactionBlocked: gridInteractionBlocked,
            horizontalOffsetChanged: { if horizontalScroll.offset != $0 { horizontalScroll.offset = $0 } },
            verticalOffsetChanged: { offset in
                let moved = abs(verticalScroll.offset - offset) > 0.001
                verticalScroll.update(offset)
                if moved, mixerResizeState.includeWidthReserve() {
                    mixerScrollController.scrollView?.window?.contentView?.layoutSubtreeIfNeeded()
                }
            }, changeTrackHeight: { factor, smoothWheel in
                changeTrackHeight(factor, smoothWheel: smoothWheel, rows: rows)
            }, changeSelectedHeight: { factor in
                changeSelectedHeight(factor, song: song, rows: rows)
            }, livePosition: { show.timelineZoomPosition / extent },
            selectTime: { first, last in
                let scale = controller.pixelsPerSecond
                TimelineAreaSelection.shared.update(song: song.id,
                    from: itemPosition(first * extent, song: song, pixelsPerSecond: scale, snappingRegionEnds: true),
                    to: itemPosition(last * extent, song: song, pixelsPerSecond: scale, snappingRegionEnds: true))
                show.updateActiveLoopArea()
            }, selectedTime: {
                guard let range = TimelineAreaSelection.shared.range, range.song == song.id else { return nil }
                return (range.start / extent, range.end / extent)
            }, resizeTime: { fraction, left in
                guard let range = TimelineAreaSelection.shared.range, range.song == song.id else { return }
                let position = itemPosition(fraction * extent, song: song, pixelsPerSecond: controller.pixelsPerSecond, snappingRegionEnds: true)
                TimelineAreaSelection.shared.update(song: song.id,
                    from: left ? min(position, range.end - 0.001) : range.start,
                    to: left ? range.end : max(position, range.start + 0.001))
                show.updateActiveLoopArea()
            }, detectSelectionBPM: {
                guard !gridInteractionBlocked, let selected = TimelineAreaSelection.shared.range,
                      let current = show.current, selected.song == song.id else { return }
                selectionTempoRequest = SelectionTempoRequest(selection: selected, song: current, documents: documents)
            }, rulerSeek: { fraction, free in
                show.redundancyCursorGesture = NSEvent.pressedMouseButtons != 0
                show.send(TimelineEditPreferences.seekCommand(TimelineEditPreferences.desktop),
                    value: gridPosition(fraction * extent, song: song, pixelsPerSecond: controller.pixelsPerSecond, freePositioning: free))
            }, needleSeek: { position, secondary in
                show.redundancyCursorGesture = NSEvent.pressedMouseButtons != 0
                guard let current = show.current else { return }
                show.send(secondary ? .subSeek : .editSeek,
                    value: gridPosition(position, song: current, pixelsPerSecond: controller.pixelsPerSecond))
            }, marker: { tempo in if tempo { beginTempoMarker() } else { beginMarker() } })
    }

    /// Editing actions change with project/selection state, not each zoom frame.
    /// Read the scale committed to the native input, so an in-flight zoom
    /// cannot make editing jump ahead of the displayed geometry.
    private func makeSelectionInput(originalSong: Song, song: Song, rows: TrackRowLayout,
                                    rulerHeight: CGFloat, selectionLayout: GridSelectionLayout, renderKey: TimelineRenderKey, acceptsItemEdits: Bool = true) -> GridSelectionInput {
        let projection = GridSelectionProjection()
        let sourceLocations = itemSourceCache.locations(song: originalSong, key: renderKey)
        func sourceItem(_ id: UUID) -> (trackIndex: Int, track: Track, clip: AudioClip)? {
            guard let location = sourceLocations[id],
                  originalSong.tracks.indices.contains(location.track),
                  originalSong.tracks[location.track].clips.indices.contains(location.clip) else { return nil }
            let track = originalSong.tracks[location.track], clip = track.clips[location.clip]
            guard clip.id == id else { return nil }
            return (location.track, track, clip)
        }
        var input = GridSelectionInput(origin: .zero, headerHeight: rulerHeight, items: [], selected: selectedClips, selectionChanged: { next in
            show.selectProgramChange(nil)
            guard selectedClips != next else { return }
            selectedClips = next
            selectedClip = next.isEmpty ? nil : selectionLayout.items.first { next.contains($0.id) }?.id
        }, mute: { id in muteSelectedItems(id) }, move: { id, translation, pointerY, ended in
            guard !show.timelineItemsLocked else { clearClipDrag(); return }
            let pixelsPerSecond = projection.pixelsPerSecond

            guard movingClip == nil || movingClip == id else { return }
            guard let source = sourceItem(id), source.track.kind != .timecode, source.track.kind != .click || source.clip.isProjectionMedia else { clearClipDrag(); return }
            guard pointerY.isFinite, pixelsPerSecond > 0 else { clearClipDrag(); return }
            let start = abs(translation.width) < 3 ? source.clip.startTime : itemPosition(source.clip.startTime + translation.width / pixelsPerSecond,
                song: originalSong, pixelsPerSecond: pixelsPerSecond, excludingItems: selectedClips.union([id]))
            updateClipDrag(source.clip, source: source.track, start: start, y: pointerY - rulerHeight,
                           song: originalSong, rows: rows, pixelsPerSecond: pixelsPerSecond)
            if ended {
                commitClipDrag(id)
                clearClipDrag()
            }
        }, seek: { x, freePositioning in
            guard acceptsItemEdits else { return }
            let pixelsPerSecond = projection.pixelsPerSecond
            show.send(.editSeek, value: gridPosition(x / pixelsPerSecond, song: song, pixelsPerSecond: pixelsPerSecond, freePositioning: freePositioning)) }, createRegion: { show.regionsFromSelection(selectedClips.contains($0) ? selectedClips : [$0]) }, indexedLayout: selectionLayout, pixelsPerSecond: 1, projection: projection, interactionBlocked: gridInteractionBlocked, itemMixLocks: TimelineItemControlLocks(volume: show.timelineItemVolumeLocked, pan: show.timelineItemPanLocked, mute: show.timelineItemMuteLocked), resize: { id, left, delta, ended in
            sharedBoundaryPreview = nil
            resizeSelectedItems(id, left: left, delta: delta, ended: ended,
                                song: originalSong, pixelsPerSecond: projection.pixelsPerSecond,
                                locations: sourceLocations)
        }, resizeShared: { left, right, delta, ended in
            guard !show.timelineItemsLocked, projection.pixelsPerSecond > 0,
                  let source = sourceItem(left), let other = sourceItem(right), source.track.id == other.track.id else {
                resizingItem = nil; sharedBoundaryPreview = nil; return
            }
            let scale = projection.pixelsPerSecond
            let position = itemPosition(other.clip.startTime + delta / scale, song: originalSong, pixelsPerSecond: scale,
                                        snappingRegionEnds: true, excludingItems: [left, right])
            if let chain = TeleprompterBoundaryEdit(track: source.track, selected: selectedClips, left: left, right: right, position: position) {
                sharedBoundaryPreview = nil
                resizedItemFrames = Dictionary(uniqueKeysWithValues: chain.clips.map { ($0.id, ($0.startTime, $0.startTime + $0.duration)) })
                if let item = resizedItemFrames[left] {
                    resizingItem = left; resizedItemStart = item.start; resizedItemEnd = item.end
                }
                if ended {
                    show.resizeTeleprompterBoundary(selected: selectedClips, left: left, right: right, position: position)
                    resizingItem = nil; resizedItemFrames.removeAll()
                }
                return
            }
            let durations = [source.clip, other.clip].reduce(into: [UUID: Double]()) {
                $0[$1.id] = show.sourceDuration(for: $1, on: source.track)
            }
            let edit = SharedItemBoundaryEdit(song: originalSong, track: source.track, left: source.clip, right: other.clip,
                                              position: position, sourceDurations: durations)
            resizedItemFrames.removeAll()
            sharedBoundaryPreview = ended ? nil : edit
            resizingItem = !ended && edit != nil ? left : nil
            if let edit { resizedItemStart = edit.left.startTime; resizedItemEnd = edit.position }
            if ended && abs(position - other.clip.startTime) > 1e-7 {
                show.resizeSharedItemBoundary(left: left, right: right, position: position)
            }
        }, fadeShape: { id, left, sCurve, value, ended in
            show.changeItemFadeShape(id, fadeIn: left, sCurve: sCurve, value: value, ended: ended)
            if ended { itemWaveformPreview.clear() }
            else if let source = sourceItem(id) {
                itemWaveformPreview.updateShape(source.clip, fadeIn: left, sCurve: sCurve, value: value)
            }
        }, fade: { id, left, seconds, ended in
            if ended { show.setItemFade(id, fadeIn: left, seconds: seconds); itemWaveformPreview.clear() }
            else {
                show.previewItemFade(id, fadeIn: left, seconds: seconds)
                if let source = sourceItem(id) {
                    itemWaveformPreview.updateFade(source.clip, fadeIn: left, seconds: seconds)
                }
            }
        }, gain: { id, value, ended in
            guard !show.timelineItemVolumeLocked else {
                show.clearItemGainPreview()
                itemWaveformPreview.clear()
                return
            }
            let targets = itemMixTargets(id)
            for target in targets { show.previewItemGain(target, gain: value) }
            let original = sourceItem(id)?.clip
            itemWaveformPreview.update(id: id, gain: value, targets: targets)
            if !ended { show.publishItemGainPreview(id, items: targets, gain: value) }
            if ended {
                defer { show.finishItemGainPreview(id, items: targets, gain: value) }
                if targets.count > 1 { show.setItemsMix(targets, gain: value) }
                else { show.setItemGain(id, gain: value) }
                if targets.count == 1 && original?.gain == value { itemWaveformPreview.clear() }
                else { itemWaveformPreview.finish(committed: show.current?.tracks.lazy.flatMap(\.clips).first { $0.id == id }) }
            }
        }, phase: { show.toggleItemPhase($0) }, pan: { id, value, ended in
            guard !show.timelineItemPanLocked else { itemWaveformPreview.clear(); return }
            let targets = itemMixTargets(id)
            let original = sourceItem(id)?.clip
            itemWaveformPreview.updatePan(id: id, pan: value, targets: targets)
            if ended {
                if targets.count > 1 { show.setItemsMix(targets, pan: value) }
                else { show.setItemPan(id, pan: value) }
                if targets.count == 1 && original?.pan == value { itemWaveformPreview.clear() }
                else { itemWaveformPreview.finish(committed: show.current?.tracks.lazy.flatMap(\.clips).first { $0.id == id }) }
            } else { for target in targets { show.previewItemPan(target, pan: value) } }
        }, fx: { id, remove in
            show.reportItemSelection(selectedClips)
            if remove { show.removeAllClipFX(id) }
            else if (NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags).contains(.shift) { show.toggleClipFXAllBypass(id) }
            else { itemEditors.openFX(id) }
        }, editMIDI: { MIDIEditorWindows.shared.open(show: show, item: $0) }, createMIDI: { point, length in
            let pixelsPerSecond = projection.pixelsPerSecond

            let y = point.y - rulerHeight
            guard let index = rows.offsets.indices.first(where: { y >= rows.offsets[$0] && y < rows.offsets[$0] + rows.heights[$0] }), song.tracks[index].kind == .standard else { return }
            let range = TimelineAreaSelection.shared.range
            let start = length == nil && range?.song == song.id ? range!.start : itemPosition(point.x / pixelsPerSecond, song: song, pixelsPerSecond: pixelsPerSecond)
            let duration: Double? = length.map { max(0.01, itemPosition((point.x + $0) / pixelsPerSecond, song: song, pixelsPerSecond: pixelsPerSecond) - start) } ?? (range?.song == song.id ? range!.end - range!.start : nil)
            show.addMIDIItem(track: song.tracks[index].id, start: start, duration: duration)
        }, editText: { itemEditors.editText($0) }, reRender: { reRenderItems($0) }, convert: { ids, mode in show.convertItems(ids, mode: mode) }, freezeMIDI: { ids, channels in reRenderItems(ids, midiChannels: channels) }, freezeItemTitle: { show.current?.freezeItemTitle($0) }, freezeItem: { show.toggleItemFreeze($0, $1) }, glue: { glueItems($0) }, tuner: { if show.tunerInputAllowed { tuningItems = $0; showingItemTuner = true } }, canTune: { show.tunerInputAllowed }, normalize: { ids in
            beginNormalize(ids)
        }, export: { ids in
            if let current = show.current {
                itemExport = ItemAudioExportRequest(project: show.snapshot.project, song: current, items: ids, mediaDirectory: documents.currentURL?.deletingLastPathComponent())
            }
        }, selectRow: { position in
            let y = position - rulerHeight
            guard let index = rows.offsets.indices.first(where: {
                y >= rows.offsets[$0] && y < rows.offsets[$0] + rows.heights[$0]
            }), song.tracks.indices.contains(index) else { return }
            let id = song.tracks[index].id
            show.setMixerTrackSelection([id], anchor: id)
        }, pointerDown: { event in
            // Native body input already owns this click. Older hosting layouts
            // can give the passive selection-area probe an empty visible rect.
            if let window = event.window { EditorSelectionRouter.shared.activate(.grid, in: window) }
        })
        input.previewElastic = { id, points, ratio, rate in
            guard !show.timelineItemsLocked, let source = sourceItem(id)?.clip,
                  let edited = originalSong.applyingElasticEdit(to: source, points: points,
                                                               durationRatio: ratio, referenceRate: rate) else { return }
            itemWaveformPreview.updateElastic(edited)
        }
        input.clearElasticPreview = { itemWaveformPreview.clearElastic() }
        input.removeElasticPoint = { id, index, original in show.removeElasticPoint(id, index: index, original: original) }
        input.cycleStack = { track, time in show.cycleStackedStem(on: song.tracks[track].id, at: time) }
        input.moveElasticPoint = { id, index, progress, points in
            show.moveElasticPoint(id, index: index, position: progress, original: points)
        }
        input.snapElastic = { id, progress in
            guard let original = sourceItem(id)?.clip, original.duration > 0 else { return progress }
            let time = itemPosition(original.startTime + original.duration * progress, song: originalSong,
                pixelsPerSecond: projection.pixelsPerSecond, excludingItems: [id])
            return (time - original.startTime) / original.duration
        }
        input.adjustElasticRate = { id, index, right, down, shift, reset, points in
            show.adjustElasticRate(id, index: index, right: right, down: down, preservePositions: shift, reset: reset, original: points)
        }
        input.resetRate = { ids in rateResetItems = ids; showingRateReset = true }
        input.configureRate = { ids in configuringRateItems = ids; configuringRate = true }
        input.resetDuration = { ids in
            guard let song = show.current else { return }
            durationResetRequest = (show.snapshot.project.id, song.id, ids); showingDurationReset = true
        }
        input.renameItem = { id in renamingItem = show.current?.tracks.flatMap(\.clips).first { $0.id == id } }
        input.videoAction = { ids in
            guard let song = show.current, documents.currentURL != nil else { return nil }
            return ItemVideoExport.action(for: ItemVideoExport.selection(ids, song: song))
        }
        input.exportVideo = { ids in
            videoExport = ItemVideoExportRequest(show: show, documents: documents, ids: ids)
        }
        input.exportMIDI = { id in
            guard let clip = show.current?.tracks.flatMap(\.clips).first(where: { $0.id == id }) else { return }
            do { midiDocument = try MIDIItemDocument(clip: clip); midiExportName = clip.name; exportingMIDI = true }
            catch { show.message = error.localizedDescription }
        }
        input.exportSheetMusic = { id in
            guard let song = show.current, let clip = song.tracks.flatMap(\.clips).first(where: { $0.id == id }) else { return }
            do { sheetMusicDocument = try SheetMusicDocument(clip: clip, song: song); midiExportName = clip.name; exportingSheetMusic = true }
            catch { show.message = error.localizedDescription }
        }
        input.itemPressed = { show.pauseTimelineFollow(resumingAfter: 3) }
        input.seekOnPress = { !show.isPlaying }
        input.proTools = acceptsItemEdits && !remotePresentation
        input.applyProTool = { tool, id, x in
            guard let source = sourceItem(id) else { return }
            switch tool {
            case .select: break
            case .cut:
                guard !show.timelineItemsLocked else { return }
                let scale = projection.pixelsPerSecond
                let position = itemPosition(x / scale, song: originalSong, pixelsPerSecond: scale, excludingItems: [id])
                show.splitItems([id], at: position)
            case .mute:
                guard source.track.kind == .standard else { return }
                show.send(.clipMute, target: id)
            case .solo, .exclusiveSolo: tool.apply(to: source.track.id, show: show)
            }
        }
        input.applyTrackTool = { tool, position in
            let y = position - rulerHeight
            guard let index = rows.offsets.indices.first(where: {
                y >= rows.offsets[$0] && y < rows.offsets[$0] + rows.heights[$0]
            }), song.tracks.indices.contains(index) else { return }
            tool.apply(to: song.tracks[index].id, show: show)
        }
        input.setLoopArea = { start, end in
            guard !TrackRecording.shared.recording, !TrackRecording.shared.countingIn else { return }
            let scale = projection.pixelsPerSecond
            let from = itemPosition(start / scale, song: originalSong, pixelsPerSecond: scale)
            let to = itemPosition(end / scale, song: originalSong, pixelsPerSecond: scale)
            TimelineAreaSelection.shared.update(song: originalSong.id, from: from, to: to)
            show.updateActiveLoopArea()
        }
        input.separateAudio = { id in
            showingSeparation = true; separation.start(item: id, show: show, documents: documents)
        }
        input.canSeparateAudio = { id in
            guard let track = originalSong.tracks.first(where: { $0.clips.contains { $0.id == id } }),
                  track.kind == .standard, let clip = track.clips.first(where: { $0.id == id }) else { return false }
            return AudioSeparation.accepts(clip, on: track)
        }
        input.toggleClickDouble = { show.toggleClickDouble($0) }
        input.fileLocation = { id in
            guard let directory = documents.currentURL?.deletingLastPathComponent(),
                  let source = sourceItem(id), source.clip.midi == nil,
                  let file = source.clip.audioFile ?? source.track.audioFile else { return nil }
            return file.path.hasPrefix("/") ? URL(fileURLWithPath: file.path) : directory.projectMedia(file.path)
        }
        input.addWave = { id in
            if !show.clipFXSettings(id).inserted.contains(NativeFXSettings.waveLFOName) {
                guard show.insertClipFX(id, effect: NativeFXSettings.waveLFOName) != nil else { return }
            }
            itemEditors.openFX(id)
        }
        input.araChoices = { id in
            guard let source = sourceItem(id), source.track.kind == .standard,
                  source.clip.midi == nil, !source.clip.isProjectionMedia, !source.clip.isImage,
                  (source.clip.audioFile ?? source.track.audioFile) != nil else { return [] }
            return PluginCatalog.shared.plugins.filter(\.isARA).map { plugin in
                let format = plugin.classID.hasPrefix("AU-") ? "AU" : "VST3"
                return (plugin.id, plugin.name + " (" + format + ")")
            }
        }
        input.insertARA = { id, identity in
            let project = show.snapshot.project.id
            DispatchQueue.main.async {
                guard show.snapshot.project.id == project,
                      let plugin = PluginCatalog.shared.plugins.first(where: { $0.id == identity }),
                      LibraryEffectInsertion.insertARA(plugin, on: id, show: show) else { return }
                itemEditors.openFX(id)
            }
        }
        input.editWave = { id, envelope, ended in
            show.editWaveLFO(id, envelope: envelope, finished: ended)
        }
        input.itemViewOptions = .init(rawValue: itemViewOptions)
        input.itemGainPreview = show.itemGainPreview
        return input
    }
    #endif
    private func makeTimelineDrawing(viewport: CGRect, song: Song, rows: TrackRowLayout,
                                     renderKey: TimelineRenderKey, rulerHeight: CGFloat,
                                     extent: Double, documentWidth: CGFloat,
                                     metadata: TimelineRenderMetadata, nativeAudioItems: Set<UUID> = [],
                                     hostedMetalRequired: Bool, usesMetalWaveforms: Bool) -> TimelineDrawing {
        var drawing = TimelineDrawing(visibleRect: viewport, song: song, renderKey: renderKey,
            rowHeight: rows.baseHeight, rulerHeight: rulerHeight, extent: extent,
            selectedClips: selectedClips, movingClip: movingClip, movingStart: movingStart)
        drawing.mediaDirectory = mediaDirectory
        drawing.missingAudioPaths = missingAudioPaths
        drawing.usesMetalWaveforms = usesMetalWaveforms
        drawing.documentWidth = documentWidth
        #if !os(macOS)
        drawing.selectedTracks = selectedTracks
        #endif
        drawing.trackHeightScales = rows.scales
        drawing.cachedRows = rows
        drawing.itemPreview = itemWaveformPreview
        drawing.renderMetadata = metadata
        drawing.nativeAudioItems = nativeAudioItems
        drawing.hostedMetalRequired = hostedMetalRequired
        return drawing
    }
    #if os(macOS)
    private func changeSelectedHeight(_ factor: Double, song: Song, rows: TrackRowLayout) -> Bool {
        let ids = show.mixerTrackSelection
        guard !ids.isEmpty, factor.isFinite, factor > 0, rowHeightState.preview.isEmpty,
              show.current?.id == song.id, rows.lanes.count == song.tracks.count else { return false }
        trackHeightMotion.cancel()
        let session = show.projectSessionID, project = show.snapshot.project.id
        let points = log(factor) * Double(TimelineTrackHeightLimits.defaultHeight)
        selectedHeightMotion.change(points: points, selection: ids, session: session) { distance in
            guard show.projectSessionID == session, let live = show.current, live.id == song.id else { return }
            let liveScales = Dictionary(uniqueKeysWithValues: live.tracks.compactMap { track in
                ids.contains(track.id) ? (track.id, track.heightScale ?? 1) : nil
            })
            var scales: [UUID: Double] = [:]
            for (index, track) in song.tracks.enumerated() where ids.contains(track.id) {
                guard let currentScale = liveScales[track.id] else { continue }
                let lanes = rows.lanes[index].count
                let base = Double(rows.baseHeight) * (lanes > 1 ? 0.7 : 1)
                let range = TrackHeightGeometry.laneLimits(count: lanes, allowsCompactHeight: track.allowsCompactMixerHeight, desktop: true)
                let effective = min(range.upperBound, max(range.lowerBound, base * currentScale))
                scales[track.id] = min(10, max(0.1, min(range.upperBound, max(range.lowerBound, effective + distance)) / base))
            }
            show.setTrackHeightScales(scales, project: project, song: song.id)
        }
        return true
    }
    private func changeTrackHeight(_ factor: Double, smoothWheel: Bool, rows: TrackRowLayout) {
        selectedHeightMotion.flush()
        let session = show.projectSessionID
        trackHeightMotion.useProjectSession(session)
        let currentRows: TrackRowLayout
        if session == presentation.projectSession {
            guard rowHeightState.preview.isEmpty else { return }
            currentRows = rows
        } else {
            // A native input monitor can run before the hosted view's next
            // update. Resolve the new document's limits on that first event.
            guard var song = show.current else { return }
            let visibility = TrackVisibilityPreferences.shared.state(for: show.snapshot.project.id)
            if !remotePresentation { song.tracks = visibility.visibleTracks(in: song.tracks, area: .trackMixer) }
            currentRows = TrackRowLayout(tracks: song.tracks, baseHeight: rowHeightState.value)
        }
        guard factor.isFinite, factor > 0, factor != 1, let song = show.current else { return }
        show.resetTrackHeightScales(project: show.snapshot.project.id, song: song.id)
        trackHeightMotion.change(factor: factor, current: currentRows.baseHeight, smoothWheel: smoothWheel,
                                limits: currentRows.uniformLimits) {
            if show.projectSessionID == session { rowHeightState.set($0) }
        }
    }
    #endif
    private func regionPopupAnchor(_ part: Part, index: Int, pixelsPerSecond: CGFloat,
                                   verticalOffset: CGFloat, lane: Int, isParent: Bool) -> some View {
        let padding: CGFloat = isParent ? 0 : 10
        let width = max(1, CGFloat(part.endTime - part.startTime) * pixelsPerSecond) + padding * 2
        let x = CGFloat(part.startTime) * pixelsPerSecond - padding
        let y = verticalOffset + CGFloat(lane) * TimelineHeaderBands.regionRowHeight - (padding > 0 ? 4 : 0)
        return Color.clear.frame(width: width, height: TimelineHeaderBands.regionRowHeight + (padding > 0 ? 8 : 0))
            .background { regionEditorAnchors(part, index: index) }
            .alignmentGuide(.leading) { _ in 0 }.alignmentGuide(.top) { _ in 0 }
            .offset(x: x, y: y)
    }
    @ViewBuilder private func regionEditorAnchors(_ part: Part, index: Int) -> some View {
        // Closed editors must not publish anchors for every region on resize.
        #if !os(macOS)
        if editingRegion == part.id {
            Color.clear.popover(isPresented: Binding(get: { editingRegion == part.id }, set: { if !$0 { editingRegion = nil } })) {
                RegionEditor(region: part, initialColor: part.color ?? 0x705264) { name, color, uppercase in
                    show.editRegion(part.id, name: name, color: color, uppercaseName: uppercase)
                }.environment(\.locale, locale)
            }
        }
        #endif

    }
    #if !os(macOS)
    @ViewBuilder private func tabletItemInput(_ clip: AudioClip, track: Track, index: Int, rows: TrackRowLayout,
                                              song: Song, originalSong: Song, pixelsPerSecond: Double,
                                              itemY: CGFloat, rulerHeight: CGFloat) -> some View {
        ClipDragInput(item: GridSelectionItem(id: clip.id,
            rect: CGRect(x: clip.startTime * pixelsPerSecond + 1, y: itemY,
                width: max(2, clip.duration * pixelsPerSecond - 2), height: rows.itemLaneHeight(clip.id, track: index) - 2 * GridSelectionItem.verticalInset),
            editable: track.kind == .standard || clip.isProjectionMedia, resizable: !show.timelineItemsLocked, movable: !show.timelineItemsLocked && ((track.kind != .timecode && track.kind != .click) || clip.isProjectionMedia),
            muted: clip.muted == true, duration: clip.duration,
            fadeIn: clip.fadeIn ?? 0, fadeOut: clip.fadeOut ?? 0, fadeEligible: clip.supportsFades(on: track), fadeControlsEnabled: GridSelectionItem.ViewOptions(rawValue: itemViewOptions).contains(.fadeout), fadeInCurve: clip.fadeInCurve ?? 0, fadeInSCurve: clip.fadeInSCurve ?? 1, fadeOutCurve: clip.fadeOutCurve ?? 0, fadeOutSCurve: clip.fadeOutSCurve ?? 1), originY: itemY, click: { point in
            show.send(.editSeek, value: gridPosition(point.x / pixelsPerSecond, song: song, pixelsPerSecond: pixelsPerSecond))
        }, select: { additive in
            if additive {
                if selectedClips.contains(clip.id) { selectedClips.remove(clip.id) }
                else { selectedClips.insert(clip.id) }
                selectedClip = selectedClips.contains(clip.id) ? clip.id : selectedClips.first
            } else {
                selectedClip = clip.id
                if !selectedClips.contains(clip.id) { selectedClips = [clip.id] }
            }
        }, resize: { left, delta, ended in
            sharedBoundaryPreview = nil
            resizeSelectedItems(clip.id, left: left, delta: delta, ended: ended,
                                song: originalSong, pixelsPerSecond: pixelsPerSecond)
        }, fade: { left, seconds, ended in
            if ended { show.setItemFade(clip.id, fadeIn: left, seconds: seconds); itemWaveformPreview.clear() }
            else { show.previewItemFade(clip.id, fadeIn: left, seconds: seconds); itemWaveformPreview.updateFade(clip, fadeIn: left, seconds: seconds) }
        }, fadeShape: { left, sCurve, value, ended in
            show.changeItemFadeShape(clip.id, fadeIn: left, sCurve: sCurve, value: value, ended: ended)
            if ended { itemWaveformPreview.clear() }
            else { itemWaveformPreview.updateShape(clip, fadeIn: left, sCurve: sCurve, value: value) }
        }, mute: track.kind == .standard ? { muteSelectedItems(clip.id) } : nil,
           cancel: { clearClipDrag(); resizingItem = nil; resizedItemFrames.removeAll() }) { translation, pointerY, ended in
            // A gesture belongs to the item pressed until mouse-up.
            guard !show.timelineItemsLocked, track.kind != .timecode, track.kind != .click || clip.isProjectionMedia, movingClip == nil || movingClip == clip.id else { clearClipDrag(); return }
            let originalStart = clip.startTime
            let start = abs(translation.width) < 3 ? originalStart : itemPosition(originalStart + translation.width / pixelsPerSecond,
                song: originalSong, pixelsPerSecond: pixelsPerSecond, excludingItems: selectedClips.union([clip.id]))
            updateClipDrag(clip, source: track, start: start, y: pointerY - rulerHeight,
                           song: originalSong, rows: rows, pixelsPerSecond: pixelsPerSecond)
            if ended {
                if abs(translation.width) >= 3 || abs(translation.height) >= 3 {
                    commitClipDrag(clip.id)
                }
                clearClipDrag()
            }
        }
        .frame(width: max(2, clip.duration * pixelsPerSecond), height: rows.itemLaneHeight(clip.id, track: index) - 2 * GridSelectionItem.verticalInset)
        .offset(x: clip.startTime * pixelsPerSecond, y: itemY)
            .contextMenu {
                if track.kind == .standard, clip.midi == nil, (clip.audioFile ?? track.audioFile) != nil {
                    Button(NativeFXSettings.waveLFOName) {
                        if clip.fx?.inserted.contains(NativeFXSettings.waveLFOName) != true { _ = show.insertClipFX(clip.id, effect: NativeFXSettings.waveLFOName) }
                        itemEditors.openFX(clip.id)
                    }
                }
                if track.kind.isText && !clip.isProjectionMedia { Button("Edit") { itemEditors.editText(clip.id) } }
                else if track.kind != .timecode { Button("Criar região do item") { show.regionsFromSelection(selectedClips.contains(clip.id) ? selectedClips : [clip.id]) } }
            }
        if track.kind.isText && !clip.isProjectionMedia && clip.duration * pixelsPerSecond >= 34 {
            Button("Edit") { itemEditors.editText(clip.id) }
                .font(.jarasSystem(size: 8 * GridSelectionItem.headerScale, weight: .bold)).foregroundStyle(.white)
                .frame(width: 30 * GridSelectionItem.headerScale, height: GridSelectionItem.headerHeight).background(Color.black.opacity(0.28))
                .buttonStyle(.plain).offset(x: clip.startTime * pixelsPerSecond + 1, y: itemY)
        }
    }
    #endif
    private func addStandardTrackAtEnd() {
        guard let id = show.addDefaultMixerTrack() else { return }
        selectedTrack = id
        selectedTracks = [id]
    }
    private func gridLibraryEffect(_ transfer: FooterEffectTransfer, at point: CGPoint, perform: Bool,
                                   song: Song, rows: TrackRowLayout, rulerHeight: CGFloat) -> Bool {
        guard transfer.library, transfer.effect == "native:" + NativeFXSettings.waveLFOName,
              transfer.project == show.snapshot.project.id, show.current?.id == song.id,
              point.y >= verticalScroll.offset + rulerHeight, !ProjectSyncControl.following else { return false }
        let y = point.y - rulerHeight
        guard let index = rows.offsets.indices.first(where: { y >= rows.offsets[$0] && y < rows.offsets[$0] + rows.audioHeights[$0] }),
              song.tracks.indices.contains(index), song.tracks[index].kind == .standard else { return false }
        let track = song.tracks[index]
        let scale = 10 * zoomState.value
        let hit = track.clips.reversed().first { clip in
            let top = rows.offsets[index] + rows.itemLaneOffset(clip.id, track: index) + GridSelectionItem.verticalInset
            let rect = CGRect(x: clip.startTime * scale, y: top, width: max(2, clip.duration * scale - 2),
                              height: rows.itemLaneHeight(clip.id, track: index) - 2 * GridSelectionItem.verticalInset)
            return rect.contains(CGPoint(x: point.x, y: y))
        }
        if let hit, hit.isImage || hit.midi != nil || (hit.audioFile ?? track.audioFile) == nil { return false }
        guard perform else { return true }
        return LibraryEffectInsertion.apply(identity: transfer.effect, presetID: transfer.presetID, to: track.id,
                                            clip: hit?.id, show: show) != nil
    }

    private func updateClipDrag(_ clip: AudioClip, source: Track, start: Double, y: CGFloat,
                                song: Song, rows: TrackRowLayout, pixelsPerSecond: CGFloat) {
        let destination = dragDestination(y: y, source: source, moving: clip, start: start, song: song, rows: rows)
        let position = destination == source.id ? source.constrainedItemStart(start, item: clip) : start
        #if os(macOS)
        let previousStart = movingClip == clip.id ? movingStart : clip.startTime
        let previousTrack = movingTrack ?? source.id
        if previousTrack != destination || (previousStart * pixelsPerSecond).rounded() != (position * pixelsPerSecond).rounded() {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
        #endif
        if movingClip != clip.id { movingClip = clip.id }
        if movingTrack != destination { movingTrack = destination }
        if movingStart != position { movingStart = position }
        insertionPreview.update(position)
    }
    private func dragDestination(y: CGFloat, source: Track, moving: AudioClip, start: Double, song: Song, rows: TrackRowLayout) -> UUID {
        let media = moving.isProjectionMedia
        guard source.kind == .standard || media else { provisionalTrack = nil; return source.id }
        if let index = song.tracks.indices.first(where: { y >= rows.offsets[$0] && y < rows.offsets[$0] + rows.heights[$0] }) {
            provisionalTrack = nil
            let target = song.tracks[index]
            if media, target.id == source.id || target.canPlaceItem(start: start, duration: moving.duration, media: true) { return target.id }
            if source.kind == .standard { return target.kind == .standard ? target.id : source.id }
            return source.id
        }
        let last = song.tracks.count - 1
        let bottom = last >= 0 ? rows.offsets[last] + rows.heights[last] : 0
        guard source.kind == .standard, y >= bottom else {
            provisionalTrack = nil
            return source.id
        }
        if provisionalTrack == nil {
            let names = Set(song.tracks.map(\.name))
            var number = song.tracks.count + 1
            var name = String(format: JarasLocalization.string("Track %lld"), Int64(number))
            while names.contains(name) {
                number += 1
                name = String(format: JarasLocalization.string("Track %lld"), Int64(number))
            }
            var track = Track(id: UUID(), name: name, role: .other, color: Track.defaultStandardColor)
            let channels = TrackRecording.shared.inputChannels
            if channels > 0 { track.inputPatch = OutputPatch(firstChannel: 1, channelCount: min(2, channels)) }
            provisionalTrack = track
        }
        return provisionalTrack!.id
    }
    private func commitClipDrag(_ id: UUID) {
        if selectedClips.contains(id), selectedClips.count > 1 {
            show.moveItems(selectedClips, anchor: id, start: movingStart, track: movingTrack)
            return
        }
        if let provisionalTrack, movingTrack == provisionalTrack.id {
            show.moveClipToNewStandardTrack(id, start: movingStart, newTrack: provisionalTrack)
        } else { show.moveClip(id, start: movingStart, track: movingTrack) }
    }
    private func clearClipDrag() {
        movingClip = nil; movingTrack = nil; provisionalTrack = nil
        insertionPreview.update(nil)
    }
    private func moveEditingCursor(_ direction: Int) -> Bool {
        guard !gridInteractionBlocked else { return false }
        let transport = show.snapshot.transport
        let current = transport.editPosition ?? transport.position
        let step = Double(direction) / max(0.01, Double(zoomState.value))
        show.send(.editSeek, value: max(0, current + step))
        return true
    }
    private func selectAllItems() -> Bool {
        guard let song = visibleSong else { return false }
        let all = Set(song.tracks.flatMap(\.clips).map(\.id))
        guard !all.isEmpty else { return false }
        selectedClips = all
        if selectedClip.map(all.contains) != true { selectedClip = song.tracks.lazy.flatMap(\.clips).first?.id }
        return true
    }

    private func glueItems(_ ids: Set<UUID>) {
        guard show.canControl(), reRenderWorker == nil, !documents.busy,
              let directory = documents.currentURL?.deletingLastPathComponent() else { return }
        do { try show.prepareItemsForRendering(ids, includeMIDITrackFX: true) }
        catch { show.message = error.localizedDescription; return }
        guard let song = show.current else { return }
        let groups = song.tracks.filter { $0.kind == .standard }.compactMap { track -> (Track, [AudioClip])? in
            let clips = track.clips.filter { ids.contains($0.id) }
            return clips.isEmpty ? nil : (track, clips)
        }
        guard !groups.isEmpty else { return }
        do { for (track, clips) in groups { try ItemGlue.validate(track: track, clips: clips) } }
        catch { show.message = JarasLocalization.string(error.localizedDescription); return }
        if groups.contains(where: { $0.1.contains { $0.midi == nil } }), !AudioDestinationSpace.confirm(at: directory.appendingPathComponent("Stems", isDirectory: true)) { return }
        let project = show.snapshot.project, cancellation = AudioExportCancellation(), progressModel = reRenderProgress
        let instruments = Dictionary(uniqueKeysWithValues: groups.map { ($0.0.id, ItemReRender.midiInstruments(for: $0.0, projectDirectory: directory)) })
        glueCancellation = cancellation; reRenderTitle = "Unify items"
        reRenderProgress.total = groups.count; reRenderProgress.index = 0
        reRenderProgress.fileName = groups[0].0.name; reRenderProgress.fraction = 0; reRenderProgress.error = nil
        documents.busy = true; showingReRender = true
        reRenderWorker = Task {
            defer { reRenderWorker = nil; glueCancellation = nil; documents.busy = false }
            do {
                let replacements = try await Task.detached(priority: .utility) {
                    try ItemReRender.glueSelection(project: project, song: song, ids: ids, directory: directory, cancellation: cancellation, instruments: instruments) { index, total, update in
                        Task { @MainActor in
                            guard glueCancellation === cancellation else { return }
                            progressModel.index = index; progressModel.total = total
                            progressModel.fileName = update.fileName; progressModel.fraction = update.fraction
                        }
                    }
                }.value
                if cancellation.cancelled {
                    ItemReRender.discardGluedAudio(replacements, directory: directory)
                    showingReRender = false; return
                }
                guard show.replaceGluedItems(replacements, project: project.id, song: song.id) else {
                    ItemReRender.discardGluedAudio(replacements, directory: directory)
                    reRenderProgress.error = JarasLocalization.string(show.message.isEmpty ? "The selected items changed while unifying." : show.message)
                    return
                }
                selectedClips = Set(replacements.map { $0.rendered.id }); selectedClip = replacements.first?.rendered.id
                showingReRender = false
            } catch is CancellationError { showingReRender = false }
            catch { reRenderProgress.error = JarasLocalization.string(error.localizedDescription) }
        }
    }

    private func reRenderItems(_ ids: Set<UUID>, midiChannels: Int? = nil) {
        guard show.canControl(), reRenderWorker == nil, !documents.busy,
              let directory = documents.currentURL?.deletingLastPathComponent() else { return }
        do { try show.prepareItemsForRendering(ids, includeMIDITrackFX: midiChannels != nil) }
        catch { show.message = error.localizedDescription; return }
        guard let song = show.current else { return }
        let entries = song.tracks.flatMap { track in
            track.clips.filter { clip in
                ids.contains(clip.id) && !clip.isImage && (track.kind == .standard || clip.isProjectionMedia) && (midiChannels != nil ? clip.midi != nil : clip.midi == nil && (clip.audioFile ?? track.audioFile) != nil)
            }.map { (track, $0) }
        }
        guard !entries.isEmpty else { return }
        guard AudioDestinationSpace.confirm(at: directory.appendingPathComponent("Stems", isDirectory: true)) else { return }
        let project = show.snapshot.project, settings = MediaProcessingFormat.load("rerender")
        reRenderTitle = "Re-render"
        documents.busy = true
        reRenderProgress.total = entries.count; reRenderProgress.index = 0
        reRenderProgress.fileName = entries[0].1.name; reRenderProgress.fraction = 0
        reRenderProgress.error = nil; showingReRender = true
        reRenderWorker = Task {
            defer { reRenderWorker = nil; documents.busy = false }
            do {
                for (index, entry) in entries.enumerated() {
                    let (track, clip) = entry
                    reRenderProgress.index = index; reRenderProgress.fileName = clip.name
                    reRenderProgress.fraction = 0
                    let progressModel = reRenderProgress
                    let instruments = midiChannels.map { _ in ItemReRender.midiInstruments(for: track, projectDirectory: directory) }
                    let result = try await Task.detached(priority: .utility) {
                        if let midiChannels, let instruments {
                            return try ItemReRender.renderMIDI(project: project, song: song, track: track, clip: clip, directory: directory,
                                channels: midiChannels, instruments: instruments, cancellation: AudioExportCancellation()) { update in
                                    Task { @MainActor in
                                        guard progressModel.index == index else { return }
                                        progressModel.fileName = update.fileName
                                        progressModel.fraction = update.fraction
                                    }
                                }
                        }
                        return try ItemReRender.render(project: project, song: song, track: track, clip: clip, directory: directory,
                                                settings: settings, cancellation: AudioExportCancellation()) { update in
                            Task { @MainActor in
                                guard progressModel.index == index else { return }
                                progressModel.fileName = update.fileName
                                progressModel.fraction = update.fraction
                            }
                        }
                    }.value
                    if !show.replaceRenderedItem(result, original: clip, track: track.id, project: project.id) {
                        if let path = result.audioFile?.path { try? FileManager.default.removeItem(at: directory.appendingPathComponent(path)) }
                        reRenderProgress.error = JarasLocalization.string(show.message.isEmpty
                            ? "The selected items changed during re-render. Render again to apply the new timing."
                            : show.message)
                        return
                    }
                }
                showingReRender = false
            } catch { reRenderProgress.error = error.localizedDescription }
        }
    }
    private func detectBPM() {
        guard bpmWorker == nil, !bpmRegions.isEmpty, let song = show.current,
              let directory = documents.currentURL?.deletingLastPathComponent() else { return }
        let project = show.snapshot.project.id
        let regions = bpmRegions.compactMap { id in song.parts.first { $0.id == id } }
        guard !regions.isEmpty else { return }
        bpmProgress = regions.count > 1 ? 0 : nil
        show.message = "Detecting BPM…"
        bpmWorker = Task {
            defer { bpmWorker = nil; bpmRegions = []; bpmProgress = nil }
            var failures: [String] = []
            for (index, region) in regions.enumerated() {
                defer { if regions.count > 1 { bpmProgress = Double(index + 1) / Double(regions.count) } }
                guard show.snapshot.project.id == project, show.current?.id == song.id else { return }
                do {
                    let detection = try await Task.detached(priority: .utility) {
                        try ClickTempoDetector.markersWithMeter(song: song, region: region) { file in
                            try TimelineAudioWaveform.clickTransients(directory.projectMedia(file.path)).map {
                                ClickTempoDetector.Transient(position: $0.position, peak: $0.peak, shape: $0.shape)
                            }
                        }
                    }.value
                    guard show.snapshot.project.id == project, show.current?.id == song.id else { return }
                    if detection.markers.isEmpty {
                        failures.append(region.name + ": " + JarasLocalization.string("No stable click tempo was found."))
                        continue
                    }
                    guard show.applyDetectedTempo(detection.markers, project: project, song: song.id, region: region.id) else { return }
                } catch { failures.append(region.name + ": " + error.localizedDescription) }
            }
            show.message = failures.joined(separator: " · ")
        }
    }
    private func createSelectedRegions() {
        if let range = TimelineAreaSelection.shared.range, range.song == show.current?.id {
            show.regionFromTimeSelection(song: range.song, start: range.start, end: range.end)
        } else { show.regionsFromSelection(selectedClips) }
    }
    private func beginTempoMarker() {
        guard !gridInteractionBlocked, let song = show.current else { return }
        let position = show.snapshot.transport.editPosition ?? show.snapshot.transport.position
        guard show.canCreateMarker(at: position, tempo: true) else { return }
        let settings = song.tempoSection(at: position)
        editingTempoMarker = TimelineMarker(id: UUID(), name: "TEMPO", position: position, color: 0x999999,
            tempoBPM: settings.bpm(at: position), tempoBeats: settings.beats, tempoUnit: settings.unit, tempoTimebase: .global)
    }
    private func beginMarker(section: Bool = false) {
        guard !gridInteractionBlocked, show.current != nil else { return }
        let position = show.snapshot.transport.editPosition ?? show.snapshot.transport.position
        guard !section || show.canCreateSectionMarker(at: position) else { return }
        guard show.canCreateMarker(at: position) else { return }
        editingMarker = TimelineMarker(id: UUID(), name: "", position: position,
            color: [UInt32(0x51ef93), 0xffc857, 0xb478ff, 0x53cfff, 0xff7998].randomElement()!, section: section ? true : nil)
    }

    private func beginNormalize(_ ids: Set<UUID>) {
        guard !gridInteractionBlocked, normalization == nil, let song = show.current else { return }
        let eligible = Set(song.tracks.lazy.filter { $0.kind == .standard }.flatMap { track in
            track.clips.lazy.filter { ids.contains($0.id) && $0.audioMedia(on: track) != nil }.map(\.id)
        })
        guard !eligible.isEmpty else { return }
        normalization = ItemNormalizationRequest(items: eligible)
    }

    private func resizeSelectedItems(_ id: UUID, left: Bool, delta: CGFloat, ended: Bool,
                                     song: Song, pixelsPerSecond: CGFloat,
                                     locations: [UUID: TimelineItemSourceCache.Location]? = nil) {
        let sources = locations ?? itemSourceCache.locations(song: song, key: TimelineContentKey(revision: revision,
            songID: song.id, projectID: show.snapshot.project.id, hiddenTracks: visibility.trackMixer))
        guard !show.timelineItemsLocked, pixelsPerSecond > 0, let location = sources[id] else {
            resizingItem = nil; resizedItemFrames.removeAll(); return
        }
        let track = song.tracks[location.track], anchor = track.clips[location.clip]
        let targets = selectedClips.contains(id) ? selectedClips : [id]
        let originalEdge = left ? anchor.startTime : anchor.startTime + anchor.duration
        let position = itemPosition(originalEdge + delta / pixelsPerSecond, song: song,
                                    pixelsPerSecond: pixelsPerSecond, excludingItems: targets)
        let adjustment = position - originalEdge
        if track.kind.isTeleprompter {
            let ordered = track.clips.sorted { $0.startTime < $1.startTime }
            if let index = ordered.firstIndex(where: { $0.id == id }) {
                let a = left ? index - 1 : index, b = left ? index : index + 1
                if a >= 0, b < ordered.count,
                   let edit = TeleprompterBoundaryEdit(track: track, selected: targets, left: ordered[a].id,
                       right: ordered[b].id, position: position) {
                    resizedItemFrames = Dictionary(uniqueKeysWithValues: edit.clips.map { ($0.id, (start: $0.startTime, end: $0.startTime + $0.duration)) })
                    resizingItem = id
                    resizedItemStart = resizedItemFrames[id]!.start; resizedItemEnd = resizedItemFrames[id]!.end
                    if ended {
                        show.resizeTeleprompterBoundary(selected: targets, left: ordered[a].id, right: ordered[b].id, position: position)
                        resizingItem = nil; resizedItemFrames.removeAll()
                    }
                    return
                }
            }
        }
        var frames: [UUID: (start: Double, end: Double)] = [:]
        for id in targets {
            guard let location = sources[id] else { continue }
            let track = song.tracks[location.track], clip = track.clips[location.clip]
            let minimum = min(clip.duration, max(0.01, 16 / Double(pixelsPerSecond)))
            let originalEnd = clip.startTime + clip.duration
            let start = left ? min(max(0, clip.startTime + adjustment), originalEnd - minimum) : clip.startTime
            let end = left ? originalEnd : max(clip.startTime + minimum, originalEnd + adjustment)
            var edges = track.constrainedItemEdges(start: start, end: end, item: clip)
            if track.kind == .click, !clip.isProjectionMedia {
                guard let resized = song.resizedClick(clip, start: edges.0, end: edges.1) else { continue }
                edges = (resized.startTime, resized.startTime + resized.duration)
            }
            frames[clip.id] = (edges.0, edges.1)
        }
        guard let anchorFrame = frames[id] else { resizingItem = nil; resizedItemFrames.removeAll(); return }
        if ended {
            show.resizeItems(frames)
            resizingItem = nil; resizedItemFrames.removeAll()
        } else if resizingItem != id || frames.count != resizedItemFrames.count ||
                    frames.contains(where: { key, value in
                        resizedItemFrames[key]?.start != value.start || resizedItemFrames[key]?.end != value.end
                    }) {
            resizingItem = id; resizedItemFrames = frames
            resizedItemStart = anchorFrame.start; resizedItemEnd = anchorFrame.end
        }
    }

    private func previewItemEdit(_ song: Song, locations: [UUID: TimelineItemSourceCache.Location]) -> Song {
        guard resizingItem != nil else { return song }
        var result = song
        if let shared = sharedBoundaryPreview {
            for item in [shared.left, shared.right] {
                if let location = locations[item.id], result.tracks[location.track].clips.indices.contains(location.clip),
                   result.tracks[location.track].clips[location.clip].id == item.id {
                    result.tracks[location.track].clips[location.clip] = item
                }
            }
            return result
        }
        for (id, frame) in resizedItemFrames {
            guard let location = locations[id] else { continue }
            let track = result.tracks[location.track]
            guard track.clips.indices.contains(location.clip), track.clips[location.clip].id == id else { continue }
            var item = track.clips[location.clip]
            if track.kind == .standard || track.kind.isText || item.isProjectionMedia {
                item = item.resized(start: frame.start, end: frame.end, sourceDuration: show.sourceDuration(for: item, on: track))
            } else {
                item.startTime = frame.start
                item.duration = frame.end - frame.start
            }
            result.tracks[location.track].clips[location.clip] = item
        }
        return result
    }

    private func splitSelectedItems(_ ids: Set<UUID>) {
        let position = show.snapshot.transport.editPosition ?? show.snapshot.transport.position
        let eligible = show.current?.tracks.filter { $0.kind != .timecode }.flatMap(\.clips).filter { (ids.isEmpty || ids.contains($0.id)) && position > $0.startTime && position < $0.startTime + $0.duration } ?? []
        guard !eligible.isEmpty else { return }
        #if os(macOS)
        show.splitItems(Set(eligible.map(\.id)), at: position)
        #else
        itemsToSplit = Set(eligible.map(\.id)); splitPosition = position; confirmingSplit = true
        #endif
    }
    private var deleteTarget: GridDeleteTarget {
        guard let song = show.current else { return .none }
        #if os(macOS)
        switch EditorSelectionRouter.shared.activeScope(in: NSApp.keyWindow) {
        case .tracks: return GridDeleteTarget(items: [], tracks: selectedTracks, song: song, visibility: visibility)
        case .grid: return GridDeleteTarget(items: selectedClips, tracks: [], song: song, visibility: visibility)
        case .setlist: return .none
        case nil: return .none
        }
        #else
        return GridDeleteTarget(items: selectedClips, tracks: selectedTracks, song: song, visibility: visibility)
        #endif
    }
    private func deleteSelection() {
        if let id = show.selectedProgramChangeID, let track = show.current?.tracks.first(where: { ($0.programChanges ?? []).contains { $0.id == id } }) {
            show.removeProgramChange(track: track.id, marker: id); return
        }
        guard !gridInteractionBlocked, let song = show.current else { return }
        switch deleteTarget {
        case .items(let ids): show.deleteItems(ids); selectedClips = []; selectedClip = nil
        case .tracks(let ids): requestTrackDeletion(ids)
        case .none:
            guard let region = show.focusedRegion, song.parts.contains(where: { $0.id == region && $0.parentRegionID == nil }) else { return }
            regionToDelete = (show.snapshot.project.id, song.id, region)
            confirmingRegionDelete = true
        }
    }
    private func requestTrackDeletion(_ ids: Set<UUID>) {
        guard !gridInteractionBlocked, let song = show.current else { return }
        let valid = ids.intersection(song.tracks.map(\.id))
        guard !valid.isEmpty else { return }
        if show.snapshot.project.tracksContainItems(valid) {
            trackDeletion = (show.snapshot.project.id, song.id, valid)
        } else { deleteTracks(valid) }
    }
    private func deleteTracks(_ ids: Set<UUID>) {
        show.deleteTracks(ids)
        let tracks = show.current?.tracks ?? []
        selectedTracks.formIntersection(tracks.map(\.id))
        selectedTrack = selectedTrack.flatMap { selectedTracks.contains($0) ? $0 : nil } ?? selectedTracks.first
        selectedClips.formIntersection(tracks.flatMap(\.clips).map(\.id))
        selectedClip = selectedClip.flatMap { selectedClips.contains($0) ? $0 : nil } ?? selectedClips.first
    }
    #if os(macOS)
    private func copyGridItems(moving: Bool = false) -> Bool {
        if EditorSelectionRouter.shared.activeScope(in: NSApp.keyWindow) == .tracks {
            guard !moving, show.copyTracks(selectedTracks) else { return false }
            GridMediaClipboard.shared.didCopyTracks(session: show.projectSessionID)
            return true
        }
        guard show.copyItems(selectedClips, moving: moving) else { return false }
        GridMediaClipboard.shared.items = show.copiedGridItems
        GridMediaClipboard.shared.directory = documents.currentURL?.deletingLastPathComponent() ?? documents.projectAudio.mediaDirectory
        GridMediaClipboard.shared.session = show.projectSessionID
        GridMediaClipboard.shared.didCopyItems()
        return true
    }
    #endif

    private func clearTrackSelection() {
        selectedTrack = nil; selectedTracks.removeAll()
        show.setMixerTrackSelection([], anchor: nil)
    }
    private func selectTrack(_ id: UUID, in song: Song) {
        guard song.tracks.contains(where: { $0.id == id }) else { return }
        defer { show.revealSelectedMixerTrack(id) }
        #if os(macOS)
        let flags = TrackSelectionRouter.shared.selectionModifiers ?? NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags
        if flags.contains(.shift), let anchor = selectedTrack,
           let start = song.tracks.firstIndex(where: { $0.id == anchor }), let end = song.tracks.firstIndex(where: { $0.id == id }) {
            selectedTracks = Set(song.tracks[min(start, end)...max(start, end)].map(\.id))
            return
        }
        if flags.contains(.command) || flags.contains(.control) {
            if selectedTracks.contains(id) { selectedTracks.remove(id) } else { selectedTracks.insert(id) }
            selectedTrack = id
            return
        }
        #endif
        show.setMixerTrackSelection([id], anchor: id)
    }
    #if os(macOS)
    /// Commands are retained across scale changes; geometry still updates every
    /// display frame and drag math reads the current native projection.
    private func nativeRegionInput(_ part: Part, song: Song, canUnify: Bool, hasChildren: Bool? = nil) -> RegionRightClick {
        let unified = hasChildren ?? song.parts.contains(where: { $0.parentRegionID == part.id })
        let convertImages: (() -> Void)? = convertRegionImages.map { convert in { convert(part.id) } }
        return RegionRightClick(edit: { DispatchQueue.main.async { editingRegion = part.id } }, unify: canUnify ? { requestUnification(part.id) } : nil, detectBPM: { show.detectBPMRegion = part.id }, adjustBPM: { show.adjustBPMRegion = part.id }, disunify: unified ? { show.disunifyRegion(part.id) } : nil, delete: {
            regionToDelete = (show.snapshot.project.id, song.id, part.id)
            confirmingRegionDelete = true
        }, exportMultitrack: part.parentRegionID == nil ? {
            DispatchQueue.main.async {
                documents.openMultitrackExport(clicked: part.id, selection: show.selectedTimelineRegions)
            }
        } : nil, exportAudio: {
            guard let current = show.current, current.id == song.id,
                  current.parts.contains(where: { $0.id == part.id }) else { return }
            regionExport = RegionAudioExportRequest(project: show.snapshot.project, song: current,
                regions: [part.id], mediaDirectory: documents.currentURL?.deletingLastPathComponent())
        }, convertImages: convertImages, resizable: !unified && !show.timelineRegionsLocked, duration: {
            resizingRegion == part.id ? resizedEnd - resizedStart : part.endTime - part.startTime
        }, select: { flags in
            show.selectTimelineRegion(part.id, extending: flags.contains(.shift), toggling: flags.contains(.command))
        }, cancelDrag: {
            cancelRegionDrag(); resizingRegion = nil; regionSnapPoints = []
        }, drag: { translation, ended, edge in
            guard !show.timelineRegionsLocked else {
                movingRegion = nil; regionDelta = 0; regionMarkerRepulsion = nil
                resizingRegion = nil; regionSnapPoints = []
                return
            }
            let pixelsPerSecond = nativeBase.pixelsPerSecond
            let original = part
            if edge != 0 {
                guard original.parentRegionID == nil, !unified else {
                    resizingRegion = nil; regionSnapPoints = []; return
                }
                if abs(translation) >= 0.5 || resizingRegion == part.id {
                    if resizingRegion != part.id {
                        // Build once per gesture; lookups below are logarithmic.
                        regionSnapPoints = song.tracks.flatMap { $0.clips.flatMap { [$0.startTime, $0.startTime + $0.duration] } }
                            .filter { edge < 0 ? $0 <= original.endTime - 0.01 : $0 >= original.startTime + 0.01 }
                            .sorted()
                    }
                    let boundary = (edge < 0 ? original.startTime : original.endTime) + translation / pixelsPerSecond
                    let snapped: Double
                    if !TimelineSnapPreference.enabled || NSEvent.modifierFlags.contains(.shift) {
                        snapped = max(0, boundary)
                    } else {
                        let target = itemPosition(boundary, song: song, pixelsPerSecond: pixelsPerSecond, excludingRegion: part.id)
                        snapped = nearestRegionItemEdge(boundary, points: regionSnapPoints, tolerance: abs(target - boundary)) ?? target
                    }
                    resizedStart = edge < 0 ? min(snapped, original.endTime - 0.01) : original.startTime
                    resizedEnd = edge > 0 ? max(snapped, original.startTime + 0.01) : original.endTime
                    resizingRegion = part.id
                    if ended { show.resizeRegion(part.id, start: resizedStart, end: resizedEnd) }
                }
                if ended { resizingRegion = nil; regionSnapPoints = [] }
                return
            }
            updateRegionDrag(part, song: song, translation: translation, pixelsPerSecond: pixelsPerSecond, ended: ended)
        })
    }
    #endif
    @ViewBuilder
    private func regionHitArea(_ part: Part, song: Song, pixelsPerSecond: Double, canUnify: Bool) -> some View {
        #if os(macOS)
        nativeRegionInput(part, song: song, canUnify: canUnify)
        #else
        Color.clear.contentShape(Rectangle()).onLongPressGesture { editingRegion = part.id }
            .highPriorityGesture(DragGesture(minimumDistance: 3, coordinateSpace: .global)
                .updating($regionTouchDragging) { _, active, _ in active = true }
                .onChanged { value in
                    updateRegionDrag(part, song: song, translation: value.translation.width, pixelsPerSecond: pixelsPerSecond, ended: false)
                }.onEnded { value in
                    updateRegionDrag(part, song: song, translation: value.translation.width, pixelsPerSecond: pixelsPerSecond, ended: true)
                })
            .onDisappear { if movingRegion == part.id { cancelRegionDrag() } }
        #endif
    }
    private func cancelRegionDrag() {
        movingRegion = nil; regionDelta = 0; regionMarkerRepulsion = nil
    }
    private func updateRegionDrag(_ part: Part, song: Song, translation: CGFloat, pixelsPerSecond: Double, ended: Bool) {
        guard !show.timelineRegionsLocked, let source = song.parts.first(where: { $0.id == part.id }),
              source.parentRegionID == nil, pixelsPerSecond > 0 else { cancelRegionDrag(); return }
        // Movement is a seconds-only translation. It never applies a tempo
        // edit map; the saved timebase is retained and resumes on release.
        if abs(translation) >= 3 {
            let proposed = itemPosition(source.startTime + translation / pixelsPerSecond, song: song, pixelsPerSecond: pixelsPerSecond, excludingRegion: source.id)
            if movingRegion != source.id {
                regionMarkerRepulsion = RegionMarkerRepulsion(song: song, region: source, minimumGap: 10 / max(0.001, pixelsPerSecond))
            }
            let start = regionMarkerRepulsion?.resolve(proposed) ?? proposed
            movingRegion = source.id; regionDelta = start - source.startTime
            if ended { show.moveRegion(source.id, start: start) }
        }
        if ended { cancelRegionDrag() }
    }
    private func requestUnification(_ id: UUID) {
        let roots = show.snapshot.project.overlappingRegions(containing: id)
        if let group = roots.first(where: { root in show.current?.parts.contains(where: { $0.parentRegionID == root.id }) == true }) {
            show.unifyRegions(containing: id, name: group.name)
        } else { DispatchQueue.main.async { unifyingRegion = id } }
    }
    private func previewRegionResize(_ song: Song) -> Song {
        guard let resizingRegion, let index = song.parts.firstIndex(where: { $0.id == resizingRegion }),
              song.parts[index].parentRegionID == nil, !song.parts.contains(where: { $0.parentRegionID == resizingRegion }) else { return song }
        var result = song
        result.parts[index].startTime = resizedStart
        result.parts[index].endTime = resizedEnd
        result.duration = max(result.duration, resizedEnd)
        return RegionLanes(parts: result.parts).count <= 2 ? result : song
    }
    private func previewClipMove(_ song: Song, locations: [UUID: TimelineItemSourceCache.Location]) -> Song {
        guard let movingClip else { return song }
        if selectedClips.contains(movingClip), selectedClips.count > 1 {
            return song.movingItems(selectedClips, anchor: movingClip, start: movingStart, track: movingTrack) ?? song
        }
        var result = song
        if let provisionalTrack, movingTrack == provisionalTrack.id { result.tracks.append(provisionalTrack) }
        guard let location = locations[movingClip] else { return song }
        var clip = result.tracks[location.track].clips.remove(at: location.clip)
        clip.startTime = movingStart
        let destination = result.tracks.firstIndex(where: { $0.id == movingTrack }) ?? location.track
        result.tracks[destination].clips.append(clip)
        result.duration = max(result.duration, movingStart + clip.duration)
        return result
    }
    private func previewRegionMove(_ song: Song) -> Song {
        guard let movingRegion, let region = song.parts.first(where: { $0.id == movingRegion }) else { return song }
        return song.previewMovingRegion(movingRegion, to: region.startTime + regionDelta)
    }

    private func itemPosition(_ time: Double, song: Song, pixelsPerSecond: Double, snappingRegionEnds: Bool = true,
                              excludingRegion: UUID? = nil, excludingItems: Set<UUID>? = nil) -> Double {
        #if os(macOS)
        if !TimelineSnapPreference.enabled || NSEvent.modifierFlags.contains(.shift) { return max(0, time) }
        #endif
        guard TimelineSnapPreference.enabled else { return max(0, time) }
        let transport = show.snapshot.transport
        let excluded = excludingItems ?? movingClip.map { selectedClips.union([$0]) } ?? resizingItem.map { Set([$0]) } ?? []
        let key = TimelineContentKey(revision: revision, songID: song.id, projectID: show.snapshot.project.id, hiddenTracks: visibility.trackMixer)
        let edges = itemSourceCache.nearestEdges(to: max(0, time), excluding: excluded, song: song, key: key)
        return TimelineTempo.snap(time, song: song, pixelsPerSecond: pixelsPerSecond, regionEnds: snappingRegionEnds,
                                  cursor: transport.editPosition ?? transport.position,
                                  otherCursors: [transport.position] + (transport.subPlay.playing ? [transport.subPlay.position] : []),
                                  excludingRegion: excludingRegion, includeItemEdges: true,
                                  maximumDistancePixels: 8, rulerSections: snapRulerSections(for: song),
                                  nearbyItemEdges: edges)
    }
    private func gridPosition(_ time: Double, song: Song, pixelsPerSecond: Double, freePositioning: Bool? = nil) -> Double {
        #if os(macOS)
        let free = !TimelineSnapPreference.enabled || (freePositioning ?? NSEvent.modifierFlags.contains(.shift))
        #else
        let free = !TimelineSnapPreference.enabled || (freePositioning ?? false)
        #endif
        guard !free else { return max(0, time) }
        return TimelineTempo.snap(time, song: song, pixelsPerSecond: pixelsPerSecond, includeItemEdges: true,
                                  rulerSections: snapRulerSections(for: song))
    }
    private func snapRulerSections(for song: Song) -> [TimelineTempoSection] {
        scrollEndCache.sections(for: show.current ?? song, project: show.snapshot.project.id, revision: revision)
    }

    @ViewBuilder
    private func mixerHeader<Header: View>(columns: TrackMixerColumnGeometry, maximum: CGFloat,
                                          rulerHeight: CGFloat, @ViewBuilder content: @escaping () -> Header) -> some View {
        #if os(macOS)
        NativeTimelineMixerOverlay(width: columns.totalWidth, maximum: maximum + columns.iconExtension,
            minimum: SidebarWidthLimits.trackMixer + columns.iconExtension, dividerWidth: dividerWidth,
            headerHeight: rulerHeight, liveWidth: mixerResizeState.nativeWidth,
            onStart: { mixerResizeState.update(columns.bodyWidth) },
            onWidthModeChanged: { mixerResizeState.update(columns.storedWidth(for: $0)) },
            onToggle: toggleMixer, onCancel: { mixerResizeState.update(nil) }, onEnd: { totalWidth in
                let finalWidth = columns.storedWidth(for: totalWidth)
                if finalWidth > 0 { restoreLabelWidth = Double(finalWidth) }
                savedLabelWidth = Double(finalWidth)
                mixerResizeState.update(nil)
            }, header: content)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        #else
        if columns.totalWidth > 0 { content().frame(width: columns.totalWidth) }
        #endif
    }
    @ViewBuilder
    private func mixerDivider(columns: TrackMixerColumnGeometry, maximum: CGFloat) -> some View {
        #if os(macOS)
        MixerResizeHandle(width: columns.totalWidth, maximum: maximum + columns.iconExtension, minimum: SidebarWidthLimits.trackMixer + columns.iconExtension, scrollController: mixerScrollController, showsScrollRail: false, showsRail: false, maximumResizeFrequency: 60, onToggle: toggleMixer, onEnd: { totalWidth in
            let finalWidth = columns.storedWidth(for: totalWidth)
            if finalWidth > 0 { restoreLabelWidth = Double(finalWidth) }
            savedLabelWidth = Double(finalWidth)
            mixerResizeState.update(nil)
        }) { mixerResizeState.update(columns.storedWidth(for: $0)) }
        #else
        Color.clear.contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .onChanged { value in
                    if resizeStart == nil { resizeStart = columns.bodyWidth }
                    savedLabelWidth = Double(min(maximum, max(SidebarWidthLimits.trackMixer, (resizeStart ?? columns.bodyWidth) + value.translation.width)))
                }.onEnded { _ in resizeStart = nil })
        #endif
    }
    private func cursor(position: Double, duration: Double, width: CGFloat, height: CGFloat, secondary: Bool, rulerHeight: CGFloat, verticalOffset: CGFloat, playback: Bool = false, subPosition: Double? = nil) -> some View {
        let transport = show.snapshot.transport
        let merged = !playback && show.subCursorVisible && abs((transport.editPosition ?? transport.position) - (subPosition ?? transport.subPlay.position)) * width / max(1, duration) < 0.5
        let dragging = !playback && (merged ? (draggingSub || draggingMain) : (secondary ? draggingSub : draggingMain))
        let playing = (playback && transport.playing) || (secondary && transport.subPlay.playing)
        let glowing = dragging || playing
        let x = min(width - 1, max(0, width * position / max(1, duration)))
        let tipY = rulerHeight + verticalOffset
        let headY = tipY - rulerTickLaneHeight
        let head = Path(TimelineNeedleHead.path(centerX: 14, top: headY, tip: tipY))
        return TimelineCursorAppearance(playback: playback, secondary: secondary, merged: merged) { displayColor in
        ZStack(alignment: .topLeading) {
            // Render the shared needle once; both cursor hit targets remain available.
            if !merged || !secondary {
                if glowing {
                    let trailWidth = min(x, playing ? 38.0 : 22.0)
                    Rectangle().fill(LinearGradient(colors: [.clear, displayColor.opacity(0.08), displayColor.opacity(0.42)], startPoint: .leading, endPoint: .trailing))
                        .frame(width: trailWidth, height: max(0, height - tipY))
                        .offset(x: 14 - trailWidth, y: tipY).allowsHitTesting(false)
                }
                Path { path in
                    path.move(to: CGPoint(x: 14, y: tipY))
                    path.addLine(to: CGPoint(x: 14, y: max(tipY, height)))
                }
                .stroke(displayColor, style: StrokeStyle(lineWidth: 1.5, lineCap: merged ? .round : .butt, dash: merged ? [1, 3] : []))
                .shadow(color: displayColor.opacity(glowing ? 1 : 0.55), radius: glowing ? 8 : 3)
                .frame(width: 28, height: height).allowsHitTesting(false)
                if merged {
                    head.fill(displayColor.opacity(0.18)).frame(width: 28, height: height)
                    head.stroke(displayColor, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [1, 2])).frame(width: 28, height: height)
                } else {
                    head.fill(displayColor).frame(width: 28, height: height)
                        .shadow(color: displayColor.opacity(playback && glowing ? 0.9 : 0), radius: 4)
                        .allowsHitTesting(false)
                }
            }
            if !playback {
            Color.clear.frame(width: 28, height: rulerTickLaneHeight).contentShape(Rectangle()).offset(y: headY)
                .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("timeline"))
                    .onChanged { value in
                        if secondary { draggingSub = true } else { draggingMain = true }
                        if let song = show.current { show.send(secondary ? .subSeek : .editSeek, value: gridPosition(Double(value.location.x / width) * duration, song: song, pixelsPerSecond: width / duration)) }
                    }.onEnded { _ in draggingSub = false; draggingMain = false })
                .accessibilityLabel(LocalizedStringKey(secondary ? "Agulha Sub Play" : "Agulha de edição"))
            }
        }.frame(width: 28, height: height, alignment: .topLeading).offset(x: x - 14)
        }

    }
}
#if os(macOS)
/// Audio decorations and source geometry can share the native scale projection.
/// Text and simple media decorations use the same retained native projection.
/// MIDI and generated click bodies keep their existing specialized drawing.
@MainActor private struct NativeTimelineAudioBodyConfiguration {
    // Actual immutable inputs, not a published revision or viewport width.
    // Array equality retains Swift's shared-storage fast path during resizing.
    struct ContentKey: Equatable {
        let document: TimelineContentKey
        let metadataIdentity: ObjectIdentifier
        let rulerHeight: CGFloat
        let selectedClips: Set<UUID>
        let mediaDirectory: URL?
        let missingAudioPaths: Set<String>
        let language: String
        var invertWaveformColors = false
    }
    var presentationKey: TimelineRenderKey
    let contentKey: ContentKey
    var preview: ItemWaveformPreview? = nil
    struct Palette {
        let normal: SIMD4<Float>
        let selected: SIMD4<Float>
    }
    var song: Song
    var rows: TrackRowLayout
    var metadata: TimelineRenderMetadata
    let rulerHeight: CGFloat
    var selectedClips: Set<UUID>
    let mediaDirectory: URL
    let itemIDs: Set<UUID>
    let palettes: [Palette]
    let decorations: [UUID: NativeTimelineItemBodyInkView.Content]
    let hasFallbackItems: Bool
    private struct FallbackItem {
        let id: UUID
        let row: Int
        let start: Double
        let duration: Double
        @MainActor func rect(rows: TrackRowLayout, rulerHeight: CGFloat) -> CGRect {
            CGRect(x: start,
                y: rulerHeight + rows.offsets[row] + rows.itemLaneOffset(id, track: row) + GridSelectionItem.verticalInset,
                width: duration, height: rows.itemLaneHeight(id, track: row) - 2 * GridSelectionItem.verticalInset)
        }
    }
    private let fallbackEntries: [FallbackItem]
    private(set) var fallbackItems: [CGRect]
    private(set) var fallbackIdentity: Int
    mutating func updateRowGeometry(_ rows: TrackRowLayout, identity: Int) {
        self.rows = rows
        guard !fallbackEntries.isEmpty else { return }
        fallbackItems = fallbackEntries.map { $0.rect(rows: rows, rulerHeight: rulerHeight) }
        fallbackIdentity = identity
    }
    var movementRows: Set<Int>

    static func make(song: Song, key: TimelineRenderKey, rows: TrackRowLayout, metadata: TimelineRenderMetadata,
                     rulerHeight: CGFloat, selectedClips: Set<UUID>, mediaDirectory: URL?,
                     isSupported: Bool = MetalWaveformRenderer.isSupported,
                     missingAudioPaths: Set<String>, identity: Int = 0, language: String = "", invertWaveformColors: Bool = false) -> Self? {
        guard isSupported, let mediaDirectory else { return nil }
        var ids = Set<UUID>(), hasFallbackItems = false
        var fallback: [FallbackItem] = []
        var decorations: [UUID: NativeTimelineItemBodyInkView.Content] = [:]
        for (index, track) in song.tracks.enumerated() {
            for clip in track.clips {
                let file = clip.audioFile ?? track.audioFile
                let missing = file.map { missingAudioPaths.contains($0.path) } ?? false
                let waveform = !missing && clip.audioMedia(on: track) != nil
                if waveform {
                    ids.insert(clip.id)
                    if track.kind != .standard {
                        decorations[clip.id] = NativeTimelineItemBodyInkView.movieLabel
                    }
                } else if let decoration = NativeTimelineItemBodyInkView.content(clip: clip, track: track, missing: missing, song: song) {
                    ids.insert(clip.id); decorations[clip.id] = decoration
                } else {
                    hasFallbackItems = true
                    fallback.append(FallbackItem(id: clip.id, row: index, start: clip.startTime, duration: clip.duration))
                }
            }
        }
        guard !ids.isEmpty else { return nil }
        let palettes = song.tracks.map { track in
            func color(_ selected: Bool) -> SIMD4<Float> {
                let rgb = TrackNameContrast.components(track.color ?? JarasTheme.roleHex(track.role), emphasized: selected)
                return SIMD4(Float(rgb.red), Float(rgb.green), Float(rgb.blue), 1)
            }
            return Palette(normal: color(false), selected: color(true))
        }
        let contentKey = ContentKey(document: TimelineContentKey(key), metadataIdentity: ObjectIdentifier(metadata), rulerHeight: rulerHeight,
            selectedClips: selectedClips, mediaDirectory: mediaDirectory, missingAudioPaths: missingAudioPaths, language: language, invertWaveformColors: invertWaveformColors)
        let movingItems: Set<UUID> = key.movingClip.map { selectedClips.contains($0) ? selectedClips : [$0] } ?? []
        let movementRows = metadata.movementRows(items: movingItems, destination: key.movingTrack, tracks: song.tracks)
        return Self(presentationKey: key, contentKey: contentKey, song: song, rows: rows, metadata: metadata, rulerHeight: rulerHeight,
            selectedClips: selectedClips, mediaDirectory: mediaDirectory, itemIDs: ids, palettes: palettes, decorations: decorations,
            hasFallbackItems: hasFallbackItems, fallbackEntries: fallback,
            fallbackItems: fallback.map { $0.rect(rows: rows, rulerHeight: rulerHeight) },
            fallbackIdentity: identity, movementRows: movementRows)
    }
}

/// A viewport resize changes projection only. Keep clip classification, text
/// and source palettes until their actual content/layout inputs change.
@MainActor private final class NativeTimelineAudioBodyCache {
    private var key: NativeTimelineAudioBodyConfiguration.ContentKey?
    private var supported = false
    private var rows: TrackRowLayout?
    private var value: NativeTimelineAudioBodyConfiguration?
    private var identity = 0
    func configuration(song: Song, renderKey: TimelineRenderKey, rows: TrackRowLayout, metadata: TimelineRenderMetadata,
                       rulerHeight: CGFloat, selectedClips: Set<UUID>, mediaDirectory: URL?,
                       isSupported: Bool = MetalWaveformRenderer.isSupported, missingAudioPaths: Set<String>,
                       language: String = "", preview: ItemWaveformPreview? = nil, invertWaveformColors: Bool = false) -> NativeTimelineAudioBodyConfiguration? {
        let next = NativeTimelineAudioBodyConfiguration.ContentKey(document: TimelineContentKey(renderKey), metadataIdentity: ObjectIdentifier(metadata), rulerHeight: rulerHeight,
            selectedClips: selectedClips, mediaDirectory: mediaDirectory, missingAudioPaths: missingAudioPaths, language: language, invertWaveformColors: invertWaveformColors)
        if self.key == next, supported == isSupported, value?.metadata.soloAudibleTracks == metadata.soloAudibleTracks {
            if self.rows != rows {
                // Height gestures only reproject the existing item content.
                // Keep labels, clip classification and colors across samples.
                self.rows = rows; identity &+= 1
                value?.updateRowGeometry(rows, identity: identity)
            }
            value?.presentationKey = renderKey
            value?.song = song; value?.metadata = metadata
            value?.selectedClips = selectedClips; value?.preview = preview
            let movingItems: Set<UUID> = renderKey.movingClip.map { selectedClips.contains($0) ? selectedClips : [$0] } ?? []
            value?.movementRows = metadata.movementRows(items: movingItems, destination: renderKey.movingTrack, tracks: song.tracks)
            return value
        }
        self.key = next; self.rows = rows; supported = isSupported; identity &+= 1
        value = NativeTimelineAudioBodyConfiguration.make(song: song, key: renderKey, rows: rows, metadata: metadata,
            rulerHeight: rulerHeight, selectedClips: selectedClips, mediaDirectory: mediaDirectory, isSupported: isSupported,
            missingAudioPaths: missingAudioPaths, identity: identity, language: language, invertWaveformColors: invertWaveformColors)
        value?.preview = preview
        return value
    }
}

/// Text/media item bodies do not need to invalidate the hosted SwiftUI tree
/// for every zoom sample. Immutable text is prepared with the project revision;
/// only visible rectangles change. The existing native item view owns all input.
@MainActor private final class NativeTimelineItemBodyInkView: NSView {
    enum Content {
        case text(NSAttributedString, topInset: CGFloat)
        case label(NSAttributedString)
        case movie(NSAttributedString)
        case emptyWaveform(channels: Int)

        func isVisible(in rect: CGRect) -> Bool {
            guard rect.height > 26 else { return false }
            switch self {
            case .text(let text, _): return rect.width > 16 && text.length > 0
            case .label, .movie: return rect.width >= 18 && rect.height - GridSelectionItem.headerHeight >= 12
            case .emptyWaveform: return true
            }
        }
    }
    struct Item {
        let content: Content
        let rect: CGRect
        let silenced: Bool
        let rgb: SIMD4<Float>
        var inverted = false
        var seams: [CGFloat] = []
        var soundtrack: URL?

        func clippingPath(visible: CGRect) -> CGPath {
            let path = CGMutablePath()
            if rect.width < 20 { path.addRect(rect) }
            else { path.addRoundedRect(in: rect, cornerWidth: 3, cornerHeight: 3) }
            if !seams.isEmpty {
                let radius: CGFloat = rect.width < 20 ? 0 : 3
                for x in seams where x > rect.minX + radius && x < rect.maxX - radius && x >= visible.minX - 4 && x <= visible.maxX + 4 {
                    path.move(to: CGPoint(x: x - 4, y: rect.maxY))
                    path.addLine(to: CGPoint(x: x, y: rect.maxY - min(5, rect.height / 3)))
                    path.addLine(to: CGPoint(x: x + 4, y: rect.maxY))
                    path.closeSubpath()
                }
            }
            return path
        }
    }
    private var items: [Item] = []
    private var hasMovieLabels = false
    func waveformSourcesDidChange() {
        if hasMovieLabels { needsDisplay = true }
    }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    private static func labelText(_ name: String) -> NSAttributedString {
        let style = NSMutableParagraphStyle(); style.alignment = .center
        style.lineBreakMode = .byTruncatingTail
        return NSAttributedString(string: name, attributes: [
            .font: NSFont.jarasSystemFont(ofSize: 9, weight: .medium),
            .foregroundColor: NSColor.white, .paragraphStyle: style])
    }
    static let movieLabel = Content.movie(labelText("VIDEO"))
    static func content(clip: AudioClip, track: Track, missing: Bool, song: Song? = nil) -> Content? {
        guard clip.midi == nil else { return nil }
        func label(_ name: String) -> Content { .label(labelText(name)) }
        if missing { return label(JarasLocalization.string("Not found")) }
        if track.kind == .timecode && !clip.isProjectionMedia { return label("TIMECODE") }
        if track.kind.isText && !clip.isProjectionMedia {
            let preview = TeleprompterChordNotation.gridPreview(clip.text ?? "", at: clip.startTime, in: song)
            return .text(ItemTextColors.attributed(preview, font: NSFont.jarasSystemFont(ofSize: 12, weight: .semibold), fallback: NSColor.black),
                         topInset: clip.isTeleprompterLyric(on: track) ? 2 : GridSelectionItem.headerHeight)
        }
        if track.kind == .video {
            let ext = URL(fileURLWithPath: clip.audioFile?.path ?? "").pathExtension
            let image = UTType(filenameExtension: ext)?.conforms(to: .image) == true
            return label(image ? JarasLocalization.string("Image") : "VIDEO")
        }
        if track.kind.isText && clip.isProjectionMedia {
            let ext = URL(fileURLWithPath: clip.audioFile?.path ?? "").pathExtension.lowercased()
            if ["mov", "mp4", "m4v", "avi", "mkv", "webm"].contains(ext) { return label("VIDEO") }
            if clip.isImage && clip.waveform.isEmpty && (clip.waveformChannels ?? []).allSatisfy(\.isEmpty) {
                return .emptyWaveform(channels: max(1, clip.waveformChannels?.count ?? 1))
            }
        }
        return nil
    }
    func update(_ items: [Item]) {
        let hadItems = !self.items.isEmpty
        self.items = items
        hasMovieLabels = items.contains { $0.soundtrack != nil }
        if hadItems || !items.isEmpty { needsDisplay = true }
    }
    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        for item in items where item.rect.height > 26 && item.rect.intersects(dirtyRect) {
            let rect = item.rect
            context.saveGState()
            context.addPath(item.clippingPath(visible: bounds)); context.clip(using: .evenOdd)
            switch item.content {
            case .text(let text, let topInset):
                if rect.width > 16, text.length > 0 {
                    let area = CGRect(x: rect.minX + 5, y: rect.minY + topInset, width: rect.width - 10, height: rect.height - topInset - 3)
                    context.clip(to: area)
                    text.draw(with: area, options: [.usesLineFragmentOrigin, .usesFontLeading])
                }
            case .label(let text), .movie(let text):
                if let url = item.soundtrack, TimelineAudioWaveform.shared.header(url) != nil { break }
                let area = CGRect(x: rect.minX + 4, y: rect.minY + GridSelectionItem.headerHeight,
                    width: rect.width - 8, height: rect.height - GridSelectionItem.headerHeight)
                if area.width >= 10, area.height >= 12 {
                    let height = text.size().height
                    text.draw(in: CGRect(x: area.minX, y: area.midY - height / 2, width: area.width, height: height))
                }
            case .emptyWaveform(let channels):
                let waveTop = rect.minY + min(GridSelectionItem.bodyInset, rect.height)
                let channelHeight = max(1, rect.maxY - waveTop - 2) / CGFloat(channels)
                let ink = item.inverted ? TimelineItemWaveformColors.ink(rgb: item.rgb, silenced: item.silenced) : SIMD4<Float>(0, 0, 0, 1)
                context.setStrokeColor(NSColor(red: CGFloat(ink.x), green: CGFloat(ink.y), blue: CGFloat(ink.z), alpha: CGFloat(ink.w)).cgColor)
                context.setLineWidth(1)
                for channel in 0..<channels {
                    context.saveGState()
                    context.clip(to: CGRect(x: rect.minX, y: waveTop + channelHeight * CGFloat(channel) + 0.5,
                        width: rect.width, height: max(0, channelHeight - 1)))
                    let middle = waveTop + channelHeight * (CGFloat(channel) + 0.5)
                    context.move(to: CGPoint(x: max(bounds.minX, rect.minX), y: middle))
                    context.addLine(to: CGPoint(x: min(bounds.maxX, rect.maxX), y: middle))
                    context.strokePath()
                    context.restoreGState()
                }
            }
            context.restoreGState()
        }
    }
}

/// One retained fill surface sits below the retained waveform surface. Waveform
/// maximum blending remains isolated from the alpha-blended item decoration.
@MainActor private final class NativeTimelineAudioBodyView: NSView {
    private let fills = MetalWaveformSurface()
    private let waveforms = MetalWaveformSurface()
    private let bodyInk = NativeTimelineItemBodyInkView()
    private var configuration: NativeTimelineAudioBodyConfiguration?
    private var sourceOwner = TimelineWaveformVertexOwner()
    private let mediaURLs = TimelineMediaURLCache()
    private var readiness: AnyCancellable?
    private var readinessPending = false
    private var contentRevision = 0
    private struct Projection: Equatable {
        let viewport: CGRect
        let scale: Double
        let revision: Int
    }
    private var projection: Projection?
    private var waveformProjection: Projection?
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        waveformProjection = nil
        submitWaveforms()
    }
    private var waveformReadinessRevision: UInt64?
    private var verticalViewportHeight: CGFloat?
    private var reprojectingRowHeights = false
    private var visibleWaveforms: [TimelineWaveformItem] = []
    private weak var observedPreview: ItemWaveformPreview?
    private var gainObservation: AnyCancellable?
    private var gainPreview: ItemWaveformPreview.State?
    private struct PreparedItem {
        let fragments: [AudioClip]
        var waveform: TimelineWaveformItem?
    }
    private var preparedItems: [UUID: PreparedItem] = [:]
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        fills.deferOpeningUntilVisible()
        waveforms.deferOpeningUntilVisible()
        addSubview(fills); addSubview(waveforms); addSubview(bodyInk)
        waveforms.didPresent = { [weak self] frame in
            guard let self, let configuration = self.configuration,
                  frame.coordinateSpace?.contentRevision == self.projection?.revision else { return }
            configuration.preview?.didPresent(configuration.song)
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @discardableResult func configure(_ value: NativeTimelineAudioBodyConfiguration?) -> Bool {
        if let previous = configuration, let value, previous.contentKey == value.contentKey, previous.metadata.soloAudibleTracks == value.metadata.soloAudibleTracks {
            let changedItems = previous.presentationKey != value.presentationKey
            let changedRows = previous.rows != value.rows
            configuration = value
            observeGainPreview(value.preview)
            guard changedItems || changedRows else { return false }
            if changedItems { preparedItems.removeAll(keepingCapacity: true) }
            reprojectingRowHeights = changedRows && !changedItems
            contentRevision &+= 1
            projection = nil
            waveformProjection = nil
            verticalViewportHeight = nil
            return true
        }
        if configuration == nil, value == nil, isHidden { return false }
        let replacingSong = configuration?.contentKey.document.projectID != value?.contentKey.document.projectID ||
            configuration?.song.id != value?.song.id || configuration?.contentKey.mediaDirectory != value?.contentKey.mediaDirectory
        configuration = value
        preparedItems.removeAll(keepingCapacity: value != nil)
        // Retire pixels from another document at once. An edit in the same song
        // leaves the current frame visible until its replacement is presented.
        if replacingSong || value == nil {
            visibleWaveforms.removeAll(keepingCapacity: true)
            fills.submit(MetalWaveformFrame(size: bounds.size, strokes: []))
            waveforms.submit(MetalWaveformFrame(size: bounds.size, strokes: []))
            bodyInk.update([])
        }
        mediaURLs.prepareClipRevision(directory: value?.mediaDirectory)
        contentRevision &+= 1
        projection = nil
        waveformProjection = nil
        waveformReadinessRevision = nil
        verticalViewportHeight = nil
        reprojectingRowHeights = false
        observeGainPreview(value?.preview)
        if value == nil {
            readiness = nil
            visibleWaveforms.removeAll()
            sourceOwner = TimelineWaveformVertexOwner()
            fills.submit(MetalWaveformFrame(size: bounds.size, strokes: []))
            waveforms.submit(MetalWaveformFrame(size: bounds.size, strokes: []))
            isHidden = true
        } else {
            isHidden = false
            if readiness == nil {
                readiness = TimelineAudioWaveform.shared.$revision.dropFirst().sink { [weak self] _ in
                    self?.scheduleWaveforms()
                }
            }
        }
        return true
    }

    func project(viewport: CGRect, documentSize: CGSize, scale: Double) {
        #if CATLIVE_RENDER_DIAGNOSTICS
        if TimelineRenderDiagnosticBypass.contains("body") { return }
        #endif
        guard let value = configuration, scale.isFinite, scale > 0 else { return }
        // Horizontal coverage still follows the hosted publication buckets.
        // Native vertical scrolling supplies every destination before exposure,
        // so retain a smaller independent band across zoom and small pans.
        let bucket = TimelineWaveformCoverage.scrollBucket
        let coveredViewport = CGRect(x: floor(max(0, viewport.minX) / bucket) * bucket,
            y: floor(max(0, viewport.minY) / bucket) * bucket,
            width: viewport.width, height: viewport.height)
        var tile = TimelineWaveformCoverage.preparedRect(visibleRect: coveredViewport, documentSize: documentSize)
        let top = max(0, min(documentSize.height, viewport.minY))
        let bottom = max(top, min(documentSize.height, viewport.maxY))
        let requiredTop = max(0, top - 64)
        let requiredBottom = min(documentSize.height, bottom + 64)
        if let retained = projection?.viewport, verticalViewportHeight == viewport.height,
           retained.minY <= requiredTop, retained.maxY >= requiredBottom,
           retained.maxY <= documentSize.height {
            tile.origin.y = retained.minY
            tile.size.height = retained.height
        } else {
            // A height change replaces all vertical pixels anyway. Limit
            // offscreen Metal work while successive height frames arrive.
            // The usual scroll reserve is rebuilt when its edge is approached.
            let reserve = reprojectingRowHeights ? TimelineWaveformCoverage.guardBand : 256
            let first = max(0, floor((top - reserve) / 64) * 64)
            let last = min(documentSize.height, ceil((bottom + reserve) / 64) * 64)
            tile.origin.y = first
            tile.size.height = max(0, last - first)
        }
        verticalViewportHeight = viewport.height
        reprojectingRowHeights = false
        let next = Projection(viewport: tile, scale: scale, revision: contentRevision)
        guard projection != next else { return }
        // Build the replacement in the same coordinate space as the fills.
        // The renderer invalidates obsolete drawable content on submission,
        // retaining immutable source buffers across zoom and pan.
        projection = next
        var ink: [NativeTimelineItemBodyInkView.Item] = []
        var items: [MetalTimelineItem] = []
        visibleWaveforms.removeAll(keepingCapacity: true)
        let visibleRows = timelineRowsIntersecting(tile.minY...tile.maxY, offsets: value.rows.offsets,
                                                   heights: value.rows.heights, top: value.rulerHeight)
        for index in visibleRows {
            let track = value.song.tracks[index]
            let y = value.rulerHeight + value.rows.offsets[index]
            let trackSilenced = value.metadata.isSilenced(track)
            let first = Double(tile.minX - 9) / scale, last = Double(tile.maxX + 9) / scale
            let clipIndices = value.movementRows.contains(index)
                ? value.metadata.visibleClipIndices(in: track, from: first, through: last)
                : value.metadata.clipIndices(inTrack: index, from: first, through: last)
            for clipIndex in clipIndices {
                let clip = track.clips[clipIndex]
                guard value.itemIDs.contains(clip.id) else { continue }
                var prepared: PreparedItem
                if let cached = preparedItems[clip.id] { prepared = cached }
                else {
                    prepared = PreparedItem(fragments: value.metadata.fragments(for: clip))
                    preparedItems[clip.id] = prepared
                }
                let rect = CGRect(x: clip.startTime * scale + 1,
                    y: y + value.rows.itemLaneOffset(clip.id, track: index) + GridSelectionItem.verticalInset,
                    width: max(2, clip.duration * scale - 2), height: value.rows.itemLaneHeight(clip.id, track: index) - 2 * GridSelectionItem.verticalInset)
                guard rect.width > 0, rect.height > 0, rect.intersects(tile.insetBy(dx: -6, dy: -6)) else { continue }
                let selected = value.selectedClips.contains(clip.id), silenced = trackSilenced || clip.muted == true
                let compact = rect.width < 20
                let palette = value.palettes[index]
                let rgb = selected ? palette.selected : palette.normal
                let color = silenced ? SIMD4<Float>(repeating: selected ? 0.7 : 0.55) : rgb
                func alpha(_ color: SIMD4<Float>, _ value: Float) -> SIMD4<Float> { SIMD4(color.x, color.y, color.z, value) }
                let inverted = value.contentKey.invertWaveformColors && !silenced && TimelineItemWaveformColors.hasWaveform(clip, track: track)
                let top = inverted ? TimelineItemWaveformColors.invertedBackgroundRGB : alpha(color, 1)
                let bottom = top
                let border = selected ? SIMD4<Float>(128.0 / 255, 1, 156.0 / 255, 1) : alpha(color, 0.75)
                let item = MetalTimelineItem(rect: rect.offsetBy(dx: -tile.minX, dy: -tile.minY),
                    topColor: top, bottomColor: bottom, borderColor: border,
                    cornerRadius: compact ? 0 : 3, borderWidth: selected ? 1.25 : compact ? 0 : 0.6,
                    borderBackdropWidth: selected ? 2 : 0)
                let fragments = prepared.fragments
                let visible = max(clip.startTime, (tile.minX - 4) / scale)...max(clip.startTime, (tile.maxX + 4) / scale)
                let seamPositions = ClipRepetitionBoundaries.positions(clip: clip, fragments: fragments, visible: visible, minimumSpacing: 10 / scale)
                if !seamPositions.isEmpty {
                    for fragment in fragments where fragment.startTime <= visible.upperBound && fragment.startTime + fragment.duration >= visible.lowerBound {
                        var segment = item
                        let lower = CGFloat(fragment.startTime * scale - tile.minX)
                        let upper = CGFloat((fragment.startTime + fragment.duration) * scale - tile.minX)
                        segment.visibleX = (fragment.startTime <= clip.startTime ? item.rect.minX - 2 : lower)...(fragment.startTime + fragment.duration >= clip.startTime + clip.duration ? item.rect.maxX + 2 : upper)
                        var seams = ClipRepetitionBoundaries(clip: fragment, visible: visible, minimumSpacing: 10 / scale, itemRange: clip.startTime...(clip.startTime + clip.duration)).makeIterator()
                        segment.firstSeamX = seams.next().map { CGFloat($0 * scale - tile.minX) }
                        if let length = fragment.loopLength, segment.firstSeamX != nil {
                            let spacing = length / fragment.audioRate * scale
                            segment.repeatSpacing = CGFloat(max(1, ceil(10 / spacing)) * spacing)
                        }
                        items.append(segment)
                    }
                } else { items.append(item) }
                if let decoration = value.decorations[clip.id] {
                    let soundtrack: URL?
                    if case .movie = decoration, let file = clip.audioFile ?? track.audioFile {
                        soundtrack = mediaURLs.resolveClipSource(clip.id, path: file.path)?.url
                    } else { soundtrack = nil }
                    if decoration.isVisible(in: item.rect) {
                        ink.append(.init(content: decoration, rect: item.rect, silenced: silenced, rgb: rgb, inverted: inverted,
                            seams: seamPositions.map { CGFloat($0 * scale - tile.minX) }, soundtrack: soundtrack))
                    }
                    if soundtrack == nil { continue }
                }
                if rect.height > 26, let file = clip.audioFile ?? track.audioFile {
                    let gray = TimelineItemWaveformColors.normalGray
                    if prepared.waveform == nil {
                        guard let mediaSource = mediaURLs.resolveClipSource(clip.id, path: file.path) else { continue }
                        prepared.waveform = TimelineWaveformItem(clip: clip, fragments: fragments,
                            url: mediaSource.url, rect: rect, gray: gray, sourcePath: mediaSource.path, mediaSource: mediaSource)
                        preparedItems[clip.id] = prepared
                    }
                    if var waveform = prepared.waveform {
                        waveform.rect = rect
                        waveform.tint = TimelineItemWaveformColors.stackedInk(rgb: rgb,
                            inverted: value.contentKey.invertWaveformColors, silenced: silenced,
                            depth: value.rows.lanes[index].stackDepth(for: clip.id))
                        visibleWaveforms.append(waveform)
                    }
                }
            }
        }
        let coordinates = MetalWaveformCoordinateSpace(documentOrigin: tile.origin, pixelsPerSecond: scale, contentRevision: contentRevision)
        let waveformFrame = prepareWaveformFrame()
        // Place the fills, waveform and ink in the same display transaction.
        // A root commit from wheel preflight can flush the window before the
        // clip moves, laying out both the old and the new viewport.
        let disabled = CATransaction.disableActions()
        CATransaction.setDisableActions(true)
        defer { CATransaction.setDisableActions(disabled) }
        fills.placeForProjection {
            waveforms.placeForProjection {
                if frame != tile { frame = tile }
                let local = CGRect(origin: .zero, size: tile.size)
                if fills.frame != local { fills.frame = local }
                if waveforms.frame != local { waveforms.frame = local }
                if bodyInk.frame != local { bodyInk.frame = local }
            }
        }
        fills.submit(MetalWaveformFrame(size: tile.size, strokes: [], coordinateSpace: coordinates, items: items))
        if let waveformFrame { waveforms.submit(waveformFrame) }
        bodyInk.update(ink)
    }
    private func scheduleWaveforms() {
        guard !readinessPending else { return }
        readinessPending = true
        // @Published emits before the revision changes. Owner coverage must
        // see its new value before deciding whether to probe ready blocks.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.readinessPending = false
            self.submitWaveforms()
            self.bodyInk.waveformSourcesDidChange()
        }
    }
    private func submitWaveforms() {
        if let frame = prepareWaveformFrame() { waveforms.submit(frame) }
    }
    private func observeGainPreview(_ preview: ItemWaveformPreview?) {
        guard observedPreview !== preview else { return }
        observedPreview = preview
        gainObservation = preview?.$state.sink { [weak self] state in
            self?.updateGainPreview(state)
        }
        if preview == nil { updateGainPreview(nil) }
    }
    private func updateGainPreview(_ state: ItemWaveformPreview.State?) {
        let next = state.flatMap { $0.gain == nil ? nil : $0 }
        guard gainPreview != next else { return }
        gainPreview = next
        waveformProjection = nil
        submitWaveforms()
    }
    private func prepareWaveformFrame() -> MetalWaveformFrame? {
        #if CATLIVE_RENDER_DIAGNOSTICS
        if TimelineRenderDiagnosticBypass.contains("waveforms") { return nil }
        #endif
        guard configuration != nil, let projection else { return nil }
        let revision = TimelineAudioWaveform.shared.revision
        // A zoom frame may already have consumed the ready blocks before the
        // deferred readiness callback runs. Do not rebuild and submit that
        // identical scene a second time; new geometry or source data still does.
        guard waveformProjection != projection || waveformReadinessRevision != revision else { return nil }
        waveformProjection = projection
        waveformReadinessRevision = revision
        // Keep overlapping items in the same surface throughout the drag.
        // The gain affects only their waveform transforms, never track fills.
        var items = visibleWaveforms
        if let gainPreview, let gain = gainPreview.gain {
            let ids = gainPreview.ids
            for index in items.indices where ids.contains(items[index].clip.id) {
                items[index].gainPreview = gain
            }
        }
        return TimelineMetalWaveformFrameBuilder.make(items: items,
            viewport: projection.viewport, scale: projection.scale, cache: .shared,
            owner: sourceOwner, contentRevision: projection.revision, pixelDensity: Double(window?.backingScaleFactor ?? 1))
    }
}

/// Structural data changes with the project, settings or selection. Scale is
/// delivered directly to the retained native views without a SwiftUI layout.
@MainActor private struct NativeTimelineBaseConfiguration {
    let show: ShowController
    let extent: Double
    let contentHeight: CGFloat
    let layoutWidth: CGFloat
    let viewportSize: CGSize
    let rulerHeight: CGFloat
    let headerBands: TimelineHeaderBands
    let tempoEnvelopeSong: Song?
    let header: NativeTimelineHeaderConfiguration
    let rows: TrackRowLayout
    let sections: [TimelineTempoSection]
    let divisions: Int
    let audioBody: NativeTimelineAudioBodyConfiguration?
    let input: GridSelectionInput
    let hostedItemsGate: TimelineHostedItemsGate
    let hostedItemCoverage: TimelineHostedItemCoverage?
    let hasHostedItems: Bool
    let hasHostedProjection: () -> Bool
    let itemGuide: (CGFloat) -> CGRect?
    let interactionBlocked: Bool
    let horizontalOffsetChanged: (CGFloat) -> Void
    let verticalOffsetChanged: (CGFloat) -> Void
    let changeTrackHeight: (Double, Bool) -> Void
    let changeSelectedHeight: (Double) -> Bool
    let livePosition: () -> Double
    let selectTime: (Double, Double) -> Void
    let selectedTime: () -> (Double, Double)?
    let resizeTime: (Double, Bool) -> Void
    let detectSelectionBPM: () -> Void
    let rulerSeek: (Double, Bool) -> Void
    let needleSeek: (Double, Bool) -> Void
    let marker: (Bool) -> Void
}

/// The closed header owns no SwiftUI zoom graph. Text is rasterized only when
/// its displayed string/backing scale changes; projection never stretches it.
@MainActor private final class TimelineHeaderNameField: NSTextField, NSTextFieldDelegate {
    private var save: ((String) -> Void)?
    private var clicks: Any?

    init(name: String, save: @escaping (String) -> Void) {
        self.save = save
        super.init(frame: .zero)
        stringValue = name
        isEditable = true
        isSelectable = true
        isBezeled = true
        drawsBackground = true
        backgroundColor = NSColor(JarasTheme.display)
        textColor = NSColor(JarasTheme.text)
        font = NSFont.jarasSystemFont(ofSize: 11, weight: .semibold)
        delegate = self
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func begin(in window: NSWindow) {
        window.makeFirstResponder(self)
        selectText(nil)
        clicks = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            if let self, event.window !== self.window || !self.bounds.contains(self.convert(event.locationInWindow, from: nil)) {
                self.finish(commit: true)
            }
            return event
        }
    }

    func finish(commit: Bool) {
        guard let save else { return }
        self.save = nil
        let value = (currentEditor() as? NSTextView)?.string ?? stringValue
        if let clicks { NSEvent.removeMonitor(clicks); self.clicks = nil }
        window?.endEditing(for: self)
        removeFromSuperview()
        if commit { save(value) }
    }

    func controlTextDidEndEditing(_ notification: Notification) { finish(commit: true) }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.cancelOperation(_:)) { finish(commit: false); return true }
        if selector == #selector(NSResponder.insertNewline(_:)) { finish(commit: true); return true }
        return false
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil, let clicks { NSEvent.removeMonitor(clicks); self.clicks = nil }
        super.viewWillMove(toWindow: newWindow)
    }
}

@MainActor private struct NativeTimelineHeaderConfiguration {
    let song: Song
    let lanes: RegionLanes
    let rulerSections: [TimelineTempoSection]
    let parentIDs: Set<UUID>
    let regionTargets: [NativeTimelineRegionTarget]
    let edit: (TimelineMarker) -> Void
    let rename: (UUID, String, Bool) -> Void
    let delete: (UUID) -> Void
    let confirmDelete: (UUID) -> Void
    var convert: ((UUID) -> Void)? = nil
    let seek: (TimelineMarker) -> Void
    let move: (TimelineMarker) -> Void
    var movementLocked = false
    var editCursor: (() -> Double)? = nil
    var showRegions = true
    var showTempo = true
    var bands: TimelineHeaderBands { TimelineHeaderBands(regionRows: lanes.count, showRegions: showRegions, showTempo: showTempo) }

    func hasSameContent(as other: Self) -> Bool {
        song == other.song && lanes == other.lanes && parentIDs == other.parentIDs && movementLocked == other.movementLocked &&
            showRegions == other.showRegions && showTempo == other.showTempo &&
            regionTargets.count == other.regionTargets.count && zip(regionTargets, other.regionTargets).allSatisfy {
                $0.id == $1.id && $0.start == $1.start && $0.end == $1.end && $0.lane == $1.lane &&
                $0.edgePadding == $1.edgePadding && $0.selected == $1.selected && $0.pinned == $1.pinned
            }
    }
}

/// Preserve the original NSColor conversion (including its color space), but
/// keep ColorSync/string comparisons out of each projected drawing primitive.
@MainActor private enum NativeTimelineHeaderColors {
    private struct Key: Hashable {
        let hex: UInt32
        let alpha: CGFloat?
    }
    private static var cache: [Key: CGColor] = [:]
    static func color(_ hex: UInt32, alpha: CGFloat? = nil) -> CGColor {
        let key = Key(hex: hex, alpha: alpha)
        if let color = cache[key] { return color }
        let base = NSColor(Color(hex: hex))
        let color = (alpha.map { base.withAlphaComponent($0) } ?? base).cgColor
        if cache.count >= 512 { cache.removeAll(keepingCapacity: true) }
        cache[key] = color
        return color
    }
}

private final class NativeTimelineHeaderText: NSObject {
    private static let cache: NSCache<NSString, NativeTimelineHeaderText> = {
        let cache = NSCache<NSString, NativeTimelineHeaderText>()
        cache.countLimit = 4096; cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()
    let image: CGImage
    let size: CGSize
    let width: CGFloat
    let rasterScale: CGFloat
    private init?(text: String, color: UInt32, scale: CGFloat, fontSize: CGFloat) {
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
            .font: NSFont.jarasSystemFont(ofSize: fontSize, weight: .medium),
            .foregroundColor: NSColor(Color(hex: color))
        ]))
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        size = CGSize(width: max(1, ceil(width) + 2), height: max(1, ceil(ascent + descent + leading)))
        let pixelWidth = Int(ceil(size.width * scale)), pixelHeight = Int(ceil(size.height * scale))
        guard let bitmap = CGContext(data: nil, width: pixelWidth, height: pixelHeight, bitsPerComponent: 8,
            bytesPerRow: pixelWidth * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        bitmap.scaleBy(x: scale, y: scale)
        bitmap.setAllowsAntialiasing(true)
        bitmap.setShouldAntialias(true); bitmap.setShouldSmoothFonts(false)
        bitmap.textPosition = CGPoint(x: 1, y: size.height - ascent)
        CTLineDraw(line, bitmap)
        guard let image = bitmap.makeImage() else { return nil }
        self.image = image; rasterScale = scale
    }
    static func label(_ text: String, color: UInt32, scale: CGFloat, fontSize: CGFloat = 9) -> NativeTimelineHeaderText? {
        let scale = scale.isFinite ? min(4, max(1, scale)) : 1
        let key = "\(color)|\(scale)|\(fontSize)|\(text)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard let value = NativeTimelineHeaderText(text: text, color: color, scale: scale, fontSize: fontSize) else { return nil }
        cache.setObject(value, forKey: key, cost: value.image.bytesPerRow * value.image.height)
        return value
    }
    static func draw(_ image: CGImage, size: CGSize, at point: CGPoint, in context: CGContext) {
        context.saveGState()
        context.translateBy(x: point.x, y: point.y + size.height)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(origin: .zero, size: size))
        context.restoreGState()
    }
}

@MainActor private final class NativeTimelineHeaderView: NSView, NativeTimelineInputObserver {
    private struct Region {
        let part: Part
        let lane: Int
        let color: UInt32
        let fill: CGColor
        let name: String
        let identifier: String
    }
    private struct MarkerColors {
        let fill: CGColor
        let stem: CGColor
    }
    private struct MarkerLane {
        let labels: [UUID: String]
        let geometry: NativeTimelineMarkerLayout
        let colors: [UUID: MarkerColors]
        let top: CGFloat
        let tempo: Bool
        let parts: Bool
    }
    private struct ProjectedMarker {
        let marker: TimelineMarker
        let label: String
        let colors: MarkerColors
        let rect: CGRect
        let top: CGFloat
        let tempo: Bool
        let parts: Bool
    }
    /// Only text owns pixels, at its original point size. Masks are at most the
    /// label's size; no backing surface follows the full document or viewport.
    private final class LabelLayer {
        let layer = CALayer()
        private let clipping = CAShapeLayer()
        private var image: CGImage?
        private var oldClip: CGRect?
        private var oldRadius: CGFloat = -1
        init() { layer.minificationFilter = .trilinear }
        func update(image: CGImage, size: CGSize, point: CGPoint, clip: CGRect, radius: CGFloat, scale: CGFloat) {
            let frame = CGRect(origin: point, size: size)
            if layer.frame != frame { layer.frame = frame }
            if self.image !== image { self.image = image; layer.contents = image }
            if layer.contentsScale != scale { layer.contentsScale = scale }
            if layer.isHidden { layer.isHidden = false }
            // Most labels fit wholly between the rounded corners. Avoid a
            // mask in that case; partially clipped text keeps the exact path.
            let inside = clip.contains(frame) && (radius == 0 ||
                (frame.minX >= clip.minX + radius && frame.maxX <= clip.maxX - radius) ||
                (frame.minY >= clip.minY + radius && frame.maxY <= clip.maxY - radius))
            if inside {
                if layer.mask != nil { layer.mask = nil }
                return
            }
            let localClip = clip.offsetBy(dx: -point.x, dy: -point.y)
            let maskBounds = CGRect(origin: .zero, size: size)
            if oldClip != localClip || oldRadius != radius || clipping.frame != maskBounds {
                clipping.frame = maskBounds
                clipping.path = radius == 0 ? CGPath(rect: localClip, transform: nil)
                    : CGPath(roundedRect: localClip, cornerWidth: radius, cornerHeight: radius, transform: nil)
                oldClip = localClip; oldRadius = radius
            }
            if clipping.contentsScale != scale { clipping.contentsScale = scale }
            if layer.mask !== clipping { layer.mask = clipping }
        }
        func hide() { if !layer.isHidden { layer.isHidden = true } }
    }
    private final class RegionLayers {
        let root = CALayer()
        let fill = CAShapeLayer()
        var fillGeometry = CGRect.null
        var fillRadius: CGFloat = -1
        var color: UInt32?
        let identifier = LabelLayer()
        let name = LabelLayer()
        private var identifierText = ""
        private var identifierScale: CGFloat = 0
        private var identifierLabel: TimelineStaticText?
        func label(_ text: String, scale: CGFloat) -> TimelineStaticText? {
            if identifierText != text || identifierScale != scale {
                identifierText = text; identifierScale = scale
                identifierLabel = TimelineStaticText.label(text, style: .regionIdentifier, displayScale: scale)
            }
            return identifierLabel
        }
        init() {
            fill.strokeColor = nil
            root.addSublayer(fill); root.addSublayer(identifier.layer); root.addSublayer(name.layer)
        }
    }
    private final class MarkerLayers {
        let root = CALayer()
        let stem = CAShapeLayer()
        let flag = CAShapeLayer()
        let outline = CAShapeLayer()
        let name = LabelLayer()
        private var stemSize = CGSize.zero
        private var flagRect = CGRect.null
        private var flagKind = -1
        private var stemTempo: Bool?
        init() {
            stem.fillColor = nil; stem.lineWidth = 1
            flag.strokeColor = nil; outline.fillColor = nil
            root.addSublayer(stem); root.addSublayer(flag); root.addSublayer(outline); root.addSublayer(name.layer)
        }
        func updateStem(frame: CGRect, tempo: Bool, color: CGColor, scale: CGFloat) {
            let hidden = frame.height <= 0
            if stem.isHidden != hidden { stem.isHidden = hidden }
            if stem.frame != frame { stem.frame = frame }
            if stemSize != frame.size {
                let path = CGMutablePath()
                path.move(to: CGPoint(x: 0.5, y: 0)); path.addLine(to: CGPoint(x: 0.5, y: frame.height))
                stem.path = path; stemSize = frame.size
            }
            if stem.strokeColor !== color { stem.strokeColor = color }
            if stem.contentsScale != scale { stem.contentsScale = scale }
            let width = TimelineVerticalInk.width(at: scale)
            if stem.lineWidth != width { stem.lineWidth = width }
            if stemTempo != tempo { stem.lineDashPattern = tempo ? [2, 3] : nil; stemTempo = tempo }
        }
        func updateFlag(rect: CGRect, visible: CGRect, kind: Int, fill: CGColor, stroke: CGColor?, scale: CGFloat) {
            let frame = rect.intersection(visible)
            let hidden = frame.isNull || frame.isEmpty
            if flag.isHidden != hidden { flag.isHidden = hidden }
            let outlineHidden = hidden || stroke == nil
            if outline.isHidden != outlineHidden { outline.isHidden = outlineHidden }
            guard !hidden else { return }
            if flag.frame != frame { flag.frame = frame }
            if outline.frame != frame { outline.frame = frame }
            let local = rect.offsetBy(dx: -frame.minX, dy: -frame.minY)
            if flagRect != local || flagKind != kind {
                let path: CGPath
                switch kind {
                case 2: path = CGPath(roundedRect: local.insetBy(dx: 0.6, dy: 0.6), cornerWidth: 3, cornerHeight: 3, transform: nil)
                case 3: path = CGPath(roundedRect: local.insetBy(dx: 0.5, dy: 0.5), cornerWidth: 4, cornerHeight: 4, transform: nil)
                default: path = CGPath(rect: local, transform: nil)
                }
                flag.path = path; outline.path = path; flagRect = local; flagKind = kind
            }
            // Match the original separate fill/stroke compositing, including
            // partially covered corner pixels. The tile clips both only once.
            if flag.fillColor !== fill { flag.fillColor = fill }
            if outline.strokeColor !== stroke { outline.strokeColor = stroke }
            let lineWidth: CGFloat = kind == 2 ? 1.2 : 1
            if outline.lineWidth != lineWidth { outline.lineWidth = lineWidth }
            if flag.contentsScale != scale { flag.contentsScale = scale }
            if outline.contentsScale != scale { outline.contentsScale = scale }
        }
        func hideStem() { if !stem.isHidden { stem.isHidden = true } }
        func hideFlag() {
            if !flag.isHidden { flag.isHidden = true }
            if !outline.isHidden { outline.isHidden = true }
        }
    }
    private final class BoundaryLayers {
        let root = CAShapeLayer()
        private var edges: [CGFloat] = []
        private var height: CGFloat = -1
        init() { root.fillColor = nil }
        func update(frame: CGRect, edges: [CGFloat], color: CGColor, scale: CGFloat) {
            if root.frame != frame { root.frame = frame }
            if self.edges != edges || height != frame.height {
                let path = CGMutablePath()
                for x in edges {
                    path.move(to: CGPoint(x: x, y: 0)); path.addLine(to: CGPoint(x: x, y: frame.height))
                }
                root.path = path; self.edges = edges; height = frame.height
            }
            if root.contentsScale != scale { root.contentsScale = scale }
            let width = TimelineVerticalInk.width(at: scale)
            if root.lineWidth != width { root.lineWidth = width }
            if root.strokeColor !== color { root.strokeColor = color }
        }
    }
    private let drawingLayer = CALayer()
    private let regionLayer = CALayer()
    private let markerLayer = CALayer()
    private let sectionSpanLayer = CALayer()
    private let sectionEndLayer = CALayer()
    private var sectionSpans: [(start: Double, end: Double, color: UInt32)] = []
    private var sectionEndPositions: [UUID: Double] = [:]
    private var sectionSpanIndex = TimelineVisibleClipIndex(intervals: [])
    private let collapsedTempoLayer = CAShapeLayer()
    private var collapsedTempoPoints: [CGPoint] = []
    private var collapsedTempoHeight: CGFloat = 0
    private let boundaryLayer = CALayer()
    private var regionLayers: [UUID: RegionLayers] = [:]
    private var markerLayers: [UUID: MarkerLayers] = [:]
    private var boundaryLayers: [UUID: BoundaryLayers] = [:]
    private var regionLayerOrder: [UUID] = []
    private var markerLayerOrder: [UUID] = []
    private var boundaryLayerOrder: [UUID] = []
    private let regionsInput = NativeTimelineRegionTargetsView()
    private weak var nameField: TimelineHeaderNameField?
    func regionTargetContains(windowPoint: NSPoint) -> Bool {
        regionsInput.containsRegionTarget(windowPoint: windowPoint)
    }
    private var displayColor = NSColor(JarasTheme.display).cgColor
    private var lineColor = NSColor(JarasTheme.line).cgColor
    private let linkedOutlineColor = NSColor(JarasTheme.yellow).cgColor
    private var configuration: NativeTimelineHeaderConfiguration?
    private var configuredLanguage = ""
    private var regions: [Region] = []
    private var regionIndex = TimelineVisibleClipIndex(intervals: [])
    private var lanes: [MarkerLane] = []
    private var projectedMarkers: [ProjectedMarker] = []
    var tempoHeadsChanged: (([CGRect]) -> Void)?
    private var markerInputs: [UUID: MarkerEditClickView] = [:]
    private var markerCommandRevisions: [UUID: UInt64] = [:]
    private var inputOrder: [UUID] = []
    private var markerInputRanks: [UUID: Int] = [:]
    private var markerOrderIsDirty = false
    private var markerLastUsed: [UUID: UInt64] = [:]
    private var inputGeneration: UInt64 = 0
    private var hoveredMarkerID: UUID?
    private var markerTracking: NSTrackingArea?
    private var preview: TimelineMarker?
    private var scale: CGFloat = 0
    private var displayScale: CGFloat = 1
    private var viewport = CGRect.zero
    private var tile = CGRect.zero
    private var layoutWidth: CGFloat = 0
    private struct Projection: Equatable {
        let tile: CGRect
        let scale: CGFloat
        let layoutWidth: CGFloat
        let displayScale: CGFloat
        let contentRevision: UInt64
    }
    private var contentRevision: UInt64 = 0
    private var lastProjection: Projection?
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {}
    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }
    override var fittingSize: NSSize { frame.size }
    override init(frame: NSRect) {
        super.init(frame: frame)
        autoresizesSubviews = false
        wantsLayer = true; layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.masksToBounds = true
        // Input subviews stay above the retained drawing, including selection.
        drawingLayer.zPosition = -1; drawingLayer.masksToBounds = true
        layer?.addSublayer(drawingLayer)
        collapsedTempoLayer.fillColor = nil
        collapsedTempoLayer.strokeColor = NativeTimelineHeaderColors.color(0x999999, alpha: 0.45)
        collapsedTempoLayer.lineWidth = 1; collapsedTempoLayer.lineDashPattern = [2, 3]
        for group in [regionLayer, sectionSpanLayer, markerLayer, collapsedTempoLayer, boundaryLayer, sectionEndLayer] { drawingLayer.addSublayer(group) }
        addSubview(regionsInput)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }
    private var nameClickMonitor: Any?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let nameClickMonitor { NSEvent.removeMonitor(nameClickMonitor); self.nameClickMonitor = nil }
        guard window != nil else { return }
        NativeTimelineInputGate.shared.add(self)
        nameClickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            guard let self, event.clickCount == 2, event.window === self.window,
                  event.modifierFlags.intersection([.option, .control, .shift, .command]).isEmpty,
                  !NativeTimelineInputGate.shared.isBlocked(self.window), self.window?.attachedSheet == nil,
                  !self.isHiddenOrHasHiddenAncestor else { return event }
            let point = self.convert(event.locationInWindow, from: nil)
            guard self.visibleRect.contains(point), self.nameField?.frame.contains(point) != true else { return event }
            if let id = self.inputOrder.reversed().first(where: { self.markerInputs[$0]?.clickBounds.contains(point) == true }),
               let rename = self.markerInputs[id]?.rename {
                DispatchQueue.main.async(execute: rename)
                return nil
            }
            return event
        }
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        let rect = markerCursorBand.intersection(bounds)
        guard markerTracking?.rect != rect else { return }
        if let markerTracking { removeTrackingArea(markerTracking) }
        guard !rect.isNull, !rect.isEmpty else { markerTracking = nil; return }
        let area = NSTrackingArea(rect: rect,
            options: [.cursorUpdate, .mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        addTrackingArea(area); markerTracking = area
    }
    private var markerCursorBand: CGRect {
        guard let bands = configuration?.bands else { return .zero }
        let top = bands.showRegions ? bands.partsTop : bands.tempoTop
        return CGRect(x: 0, y: top, width: bounds.width, height: bands.numberTop + (bands.showTempo ? bands.numberHeight : 0) - top)
    }
    override func resetCursorRects() {
        guard !NativeTimelineInputGate.shared.isBlocked(window), window?.attachedSheet == nil,
              let bands = configuration?.bands, bands.showRegions else { return }
        let normalMarkers = CGRect(x: 0, y: bands.partsTop, width: bounds.width, height: bands.tempoTop - bands.partsTop)
        let visible = normalMarkers.intersection(bounds).intersection(visibleRect)
        if !visible.isEmpty { addCursorRect(visible, cursor: .arrow) }
    }
    private func clearMarkerPointer() {
        guard let id = hoveredMarkerID else { return }
        if window?.isKeyWindow == true { markerInputs[id]?.updateProjectedPointer(at: nil) }
        hoveredMarkerID = nil
        // A region may already have projected its resize cursor this frame.
        // Restore that owner after clearing the previous marker's cursor.
        regionsInput.refreshProjectedPointer()
    }
    private func refreshMarkerPointer(_ event: NSEvent? = nil) {
        guard let window, window.isKeyWindow, window.attachedSheet == nil,
              !NativeTimelineInputGate.shared.isBlocked(window), !isHiddenOrHasHiddenAncestor else { return }
        let point = convert(event?.locationInWindow ?? window.mouseLocationOutsideOfEventStream, from: nil)
        guard markerCursorBand.intersection(bounds).intersection(visibleRect).contains(point) else {
            if !(hoveredMarkerID.flatMap { markerInputs[$0] }?.hasActiveProjectedGesture ?? false) { clearMarkerPointer() }
            return
        }
        guard !markerInputs.values.contains(where: { $0.hasActiveProjectedGesture }) else { return }
        let id = inputOrder.reversed().first { markerInputs[$0]?.clickBounds.contains(point) == true }
        if id != hoveredMarkerID { clearMarkerPointer(); hoveredMarkerID = id }
        if let id { markerInputs[id]?.updateProjectedPointer(at: point) }
    }
    override func mouseMoved(with event: NSEvent) { refreshMarkerPointer(event) }
    override func mouseEntered(with event: NSEvent) { refreshMarkerPointer(event) }
    override func cursorUpdate(with event: NSEvent) { refreshMarkerPointer(event) }
    override func mouseExited(with event: NSEvent) {
        guard !markerInputs.values.contains(where: { $0.hasActiveProjectedGesture }) else { return }
        clearMarkerPointer()
    }
    func timelineInputGateChanged(blocked: Bool) {
        if blocked { clearMarkerPointer() }
        guard blocked, preview != nil else { return }
        preview = nil; prepareMarkers(); reproject()
    }
    @discardableResult func configure(_ value: NativeTimelineHeaderConfiguration?) -> Bool {
        let language = UserDefaults.standard.string(forKey: "jaras.language") ?? "en"
        let nextDisplay = NSColor(JarasTheme.display).cgColor
        let nextLine = NSColor(JarasTheme.line).cgColor
        let paletteChanged = displayColor != nextDisplay || lineColor != nextLine
        if paletteChanged { displayColor = nextDisplay; lineColor = nextLine }
        if let previous = configuration, let value, previous.hasSameContent(as: value), configuredLanguage == language, !paletteChanged {
            configuration = value
            // Closures capture the latest edit/session state even when pixels
            // and marker measurements can be retained across a resize.
            regionsInput.configure(value.regionTargets)
            for marker in projectedMarkers {
                if let view = markerInputs[marker.marker.id] { configure(view, marker: marker.marker, scale: scale) }
            }
            return false
        }
        configuredLanguage = language
        if configuration?.song.id != value?.song.id { nameField?.finish(commit: false) }
        if value?.movementLocked == true || configuration?.song.id != value?.song.id || !(value?.song.markers ?? []).contains(where: { $0.id == preview?.id }) {
            preview = nil
        }
        if let preview, (value?.song.markers ?? []).contains(where: { $0.id == preview.id && abs($0.position - preview.position) < 0.0000001 }) { self.preview = nil }
        let nextIDs = Set((value?.song.markers ?? []).filter { value?.bands.showsMarker(tempo: $0.isTempo) == true }.map(\.id))
        for id in Array(markerInputs.keys) where !nextIDs.contains(id) {
            if hoveredMarkerID == id { clearMarkerPointer() }
            markerInputs.removeValue(forKey: id)?.removeFromSuperview()
            markerLastUsed.removeValue(forKey: id); markerCommandRevisions.removeValue(forKey: id)
        }
        let previousBand = markerCursorBand
        configuration = value
        if previousBand != markerCursorBand { window?.invalidateCursorRects(for: self) }
        updateTrackingAreas()
        regionsInput.configure(value?.regionTargets ?? [])
        regions = value.map { value in
            value.song.parts.enumerated().compactMap { index, part in
                guard value.showRegions, part.parentRegionID == nil else { return nil }
                let color = part.color ?? (index % 2 == 0 ? 0x705264 : 0x885965)
                return Region(part: part, lane: value.lanes.lanes[part.id] ?? 0,
                    color: color, fill: NativeTimelineHeaderColors.color(color),
                    name: part.displayName,
                    identifier: value.parentIDs.contains(part.id) ? JarasLocalization.string("Special") : String(format: "%dst  %02d", part.semitones, index + 1))
            }
        } ?? []
        regionIndex = TimelineVisibleClipIndex(intervals: regions.map { ($0.part.startTime, $0.part.endTime) })
        prepareMarkers()
        if value == nil {
            for view in markerInputs.values { view.removeFromSuperview() }
            clearMarkerPointer()
            markerInputs.removeAll(); markerLastUsed.removeAll(); markerCommandRevisions.removeAll(); inputOrder.removeAll(); projectedMarkers.removeAll()
            tempoHeadsChanged?([])
            updateTrackingAreas()
            updateDrawingLayers()
        }
        return true
    }
    private func prepareMarkers() {
        // Structural configuration, local drag previews and cancellation all
        // invalidate the retained drawing, even if its geometry stays fixed.
        contentRevision &+= 1
        guard let value = configuration else { lanes.removeAll(); sectionSpans.removeAll(); return }
        let ordered = (value.song.markers ?? []).map { marker in preview?.id == marker.id ? preview! : marker }
        var displayedSong = value.song
        displayedSong.markers = ordered
        let ends = value.showRegions ? displayedSong.sectionMarkerEnds : [:]
        sectionEndPositions = ends
        sectionSpans = ordered.compactMap { marker in ends[marker.id].map { (marker.position, $0, marker.color) } }
        sectionSpanIndex = TimelineVisibleClipIndex(intervals: sectionSpans.map { ($0.start, $0.end) })
        markerInputRanks = Dictionary(uniqueKeysWithValues: ordered.enumerated().map { ($0.element.id, $0.offset) })
        markerOrderIsDirty = true
        let regionEnds = displayedSong.markerRegionEnds
        lanes = [(false, true), (false, false), (true, false)].compactMap { tempo, parts in
            guard value.bands.showsMarker(tempo: tempo) else { return nil }
            let markers = ordered.filter { marker in
                marker.isTempo == tempo && marker.isArrangementMarker == parts
            }
            let labels = Dictionary(uniqueKeysWithValues: markers.map { ($0.id, value.song.markerLabel($0)) })
            let widths = Dictionary(uniqueKeysWithValues: markers.map { marker in
                (marker.id, Double(ceil(NativeTimelineHeaderText.label(labels[marker.id] ?? "",
                    color: tempo ? 0xffffff : 0, scale: displayScale,
                    fontSize: TimelineHeaderBands.markerFontSize(tempo: tempo, parts: parts))?.width ?? 0)))
            })
            let colors = Dictionary(uniqueKeysWithValues: markers.map { marker in
                (marker.id, MarkerColors(fill: NativeTimelineHeaderColors.color(marker.color),
                    stem: NativeTimelineHeaderColors.color(tempo ? 0x999999 : marker.color,
                        alpha: marker.unifiedRegionID != nil || marker.sourceRegionID != nil ? 1 : 0.45)))
            })
            let ends = tempo ? [:] : parts ? regionEnds.merging(ends, uniquingKeysWith: { _, end in end }) : regionEnds
            let inputLabels = tempo ? MarkerTargetLabelWidths.tempo : .shared
            let inputWidths = Dictionary(uniqueKeysWithValues: markers.map {
                ($0.id, inputLabels.width(labels[$0.id] ?? ""))
            })
            return MarkerLane(labels: labels, geometry: NativeTimelineMarkerLayout(markers, drawingWidths: widths,
                    inputWidths: inputWidths, regionEnds: ends),
                colors: colors, top: value.bands.markerTop(tempo: tempo, parts: parts), tempo: tempo, parts: parts)
        }
    }
    private func reproject() {
        project(scale: scale, viewport: viewport, layoutWidth: layoutWidth, displayScale: displayScale)
    }
    func project(scale: CGFloat, viewport: CGRect, layoutWidth: CGFloat, displayScale: CGFloat) {
        #if CATLIVE_RENDER_DIAGNOSTICS
        if TimelineRenderDiagnosticBypass.contains("markers") { return }
        #endif
        guard scale.isFinite, scale > 0 else { return }
        let viewportMoved = self.viewport.minX != viewport.minX
        self.scale = scale; self.viewport = viewport; self.layoutWidth = layoutWidth
        if self.displayScale != displayScale { self.displayScale = displayScale; prepareMarkers() }
        // The trailing reserve covers every unpublished position in this
        // bucket; changing zoom/anchor inside it must not resize the backing.
        let nextTile = TimelineHeaderViewport.covering(offset: floor(viewport.minX / 512) * 512,
            width: viewport.width, height: viewport.height)
        let projection = Projection(tile: nextTile, scale: scale, layoutWidth: layoutWidth,
            displayScale: displayScale, contentRevision: contentRevision)
        // Keep the live viewport above for a later preview/cancel rerender, but
        // reuse pixels and input commands during continuous in-bucket scrolling.
        guard lastProjection != projection else {
            if viewportMoved { updatePinnedRegionNames() }
            return
        }
        lastProjection = projection
        tile = nextTile
        // Keep the AppKit container in document coordinates. Moving an ancestor
        // NSView for each prepared tile invalidates tracking throughout the
        // window; only the bounded drawing layer needs the tile translation.
        let inputFrame = CGRect(x: 0, y: 0, width: layoutWidth, height: viewport.height)
        if frame != inputFrame { frame = inputFrame }
        if regionsInput.frame != inputFrame { regionsInput.frame = inputFrame }
        regionsInput.project(scale: scale, viewport: tile)
        projectedMarkers.removeAll(keepingCapacity: true)
        var visibleInputs: [(MarkerTargetGeometry, CGFloat)] = []
        for lane in lanes {
            // Collapsed heads already share overlapping eight-point hit areas.
            // Keep the topmost target per column instead of thousands of NSViews;
            // every stem is still drawn at its exact position. Heads and active
            // gestures are never collapsed. Zooming in exposes each target again.
            var collapsedInputs: [Int: (MarkerTargetGeometry, CGFloat)] = [:]
            var laneInputs: [(MarkerTargetGeometry, CGFloat)] = []
            let visit: (TimelineMarker, Double, Double, MarkerTargetGeometry?) -> Void = { [self] marker, x, width, target in
                let rect = CGRect(x: x, y: lane.top + 1, width: width, height: TimelineHeaderBands.markerHeight(tempo: lane.tempo, parts: lane.parts) - 2)
                if rect.intersects(tile) || (x >= tile.minX - 1 && x <= tile.maxX + 1) {
                    if let colors = lane.colors[marker.id] {
                        projectedMarkers.append(ProjectedMarker(marker: marker, label: lane.labels[marker.id] ?? "",
                            colors: colors, rect: rect, top: lane.top, tempo: lane.tempo, parts: lane.parts))
                    }
                }
                #if CATLIVE_RENDER_DIAGNOSTICS
                if TimelineRenderDiagnosticBypass.contains("marker-inputs") { return }
                #endif
                if let target {
                    if !lane.tempo, lane.geometry.count > max(512, Int(tile.width / 4)), width <= 0, target.width <= 8,
                       marker.id != preview?.id, markerInputs[marker.id]?.hasActiveProjectedGesture != true {
                        let column = Int(floor(target.left / 8))
                        if let earlier = collapsedInputs[column]?.0 {
                            // Cover the complete union of the overlapping grips,
                            // including the column's first stem (no dead clicks).
                            let left = min(earlier.left, target.left)
                            let right = max(earlier.left + earlier.width, target.left + target.width)
                            collapsedInputs[column] = (MarkerTargetGeometry(marker: target.marker, left: left, width: right - left), lane.top)
                        } else { collapsedInputs[column] = (target, lane.top) }
                    } else { laneInputs.append((target, lane.top)) }
                }
            }
            if lane.tempo {
                lane.geometry.forEachTempoProjection(scale: scale, viewport: tile, draggingID: preview?.id, visit)
            } else {
                lane.geometry.forEachProjection(scale: scale, viewport: tile, draggingID: preview?.id, visit)
            }
            laneInputs.append(contentsOf: collapsedInputs.values)
            visibleInputs.append(contentsOf: laneInputs)
        }
        tempoHeadsChanged?(projectedMarkers.compactMap { $0.tempo && $0.rect.width > 0 ? $0.rect : nil })
        let visibleIDs = visibleInputs.map { $0.0.id }, keep = Set(visibleIDs)
        inputGeneration &+= 1
        var inactive: [UUID] = []
        for (id, view) in markerInputs where !keep.contains(id) {
            if hoveredMarkerID == id, !view.hasActiveProjectedGesture { clearMarkerPointer() }
            view.projectInput(.null, stableSize: inputFrame.size)
            if !view.hasActiveProjectedGesture { inactive.append(id) }
        }
        // Dense tempo representatives change identity as zoom separates their
        // columns. Rebind an idle target instead of detaching and attaching an
        // NSView: that otherwise invalidates layout and cursor tracking through
        // the entire AppKit window on every animation frame.
        inactive.sort { (markerLastUsed[$0] ?? 0) > (markerLastUsed[$1] ?? 0) }
        for (target, top) in visibleInputs {
            let view: MarkerEditClickView
            if let existing = markerInputs[target.id] { view = existing }
            else if let previousID = inactive.popLast(), let reusable = markerInputs.removeValue(forKey: previousID) {
                view = reusable
                markerLastUsed.removeValue(forKey: previousID); markerCommandRevisions.removeValue(forKey: previousID)
                markerInputs[target.id] = view
                markerOrderIsDirty = true
            }
            else {
                view = MarkerEditClickView()
                view.projectInput(.null, stableSize: inputFrame.size)
                markerInputs[target.id] = view; addSubview(view)
                markerOrderIsDirty = true
            }
            let rect = CGRect(x: target.left, y: top, width: target.width, height: TimelineHeaderBands.markerHeight(tempo: target.marker.isTempo, parts: target.marker.isArrangementMarker))
            view.projectInput(rect, stableSize: inputFrame.size)
            view.projectedPixelsPerSecond = scale
            markerLastUsed[target.id] = inputGeneration
            if markerCommandRevisions[target.id] != contentRevision {
                configure(view, marker: target.marker, scale: scale)
            }
        }
        // Keep enough idle views for a full viewport of eight-point tempo
        // columns, even when zooming through an empty or very distant area.
        // The reserve depends on viewport size, never the project marker count.
        let inactiveLimit = max(128, Int(ceil(tile.width / 8)) + 2)
        if inactive.count > inactiveLimit {
            for id in inactive.suffix(inactive.count - inactiveLimit) {
                markerInputs.removeValue(forKey: id)?.removeFromSuperview()
                markerLastUsed.removeValue(forKey: id); markerCommandRevisions.removeValue(forKey: id)
                markerOrderIsDirty = true
            }
        }
        let ids = markerOrderIsDirty
            ? markerInputs.keys.map { ($0, markerInputRanks[$0] ?? -1) }.sorted { $0.1 < $1.1 }.map { $0.0 } : inputOrder
        markerOrderIsDirty = false
        if inputOrder != ids {
            var order = Dictionary(uniqueKeysWithValues: ids.enumerated().compactMap { index, id in
                markerInputs[id].map { (ObjectIdentifier($0), index + 1) }
            })
            order[ObjectIdentifier(regionsInput)] = 0
            if let nameField { order[ObjectIdentifier(nameField)] = ids.count + 1 }
            withUnsafeMutablePointer(to: &order) { pointer in
                sortSubviews({ left, right, context in
                    let order = context!.assumingMemoryBound(to: [ObjectIdentifier: Int].self).pointee
                    let a = order[ObjectIdentifier(left)] ?? 0, b = order[ObjectIdentifier(right)] ?? 0
                    return a < b ? .orderedAscending : (a > b ? .orderedDescending : .orderedSame)
                }, context: pointer)
            }
            inputOrder = ids
        }
        refreshMarkerPointer()
        updateDrawingLayers()
    }
    private func configure(_ view: MarkerEditClickView, marker: TimelineMarker, scale: CGFloat) {
        guard let value = configuration else { return }
        markerCommandRevisions[marker.id] = contentRevision
        // Region membership only matters when opening the menu. Checking every
        // region for every visible marker during zoom makes large shows quadratic.
        view.action = { [weak view] in
            let convert: (() -> Void)? = MarkerRegionConversion.outsideRegions(marker, in: value.song)
                ? value.convert.map { action in { action(marker.id) } } : nil
            let delete: (() -> Void)? = marker.unifiedRegionID == nil && marker.sourceRegionID == nil
                ? { value.confirmDelete(marker.id) } : nil
            view?.showMarkerMenu(edit: { value.edit(marker) }, delete: delete, convert: convert)
        }
        view.optionClick = {
            if marker.unifiedRegionID == nil, marker.sourceRegionID == nil { value.delete(marker.id) }
        }
        view.normalCursor = !marker.isTempo && marker.sourceRegionID == nil && marker.unifiedRegionID == nil
        if view.normalCursor {
            view.rename = { [weak self, weak view] in
                guard let self, let view else { return }
                self.beginRename(marker.id, name: marker.name, region: false, at: view.convert(view.clickBounds, to: self))
            }
        } else { view.rename = nil }
        view.seek = { value.seek(marker) }
        view.drag = !value.movementLocked && value.song.canDragMarker(marker) ? { [weak self, weak view] delta, ended in
            guard let self, self.configuration?.movementLocked != true else { return }
            let scale = view?.gesturePixelsPerSecond ?? self.scale
            var moved = marker
            moved.position = value.song.markerDragPosition(marker, to: max(0, marker.position + Double(delta) / scale),
                pixelsPerSecond: scale, free: !TimelineSnapPreference.enabled || NSEvent.modifierFlags.contains(.shift),
                cursor: self.configuration?.editCursor?(),
                rulerSections: value.rulerSections)
            if ended { self.preview = moved; value.move(moved) }
            else { self.preview = moved }
            self.prepareMarkers(); self.reproject()
        } : nil
    }
    private func beginRename(_ id: UUID, name: String, region: Bool, at frame: CGRect) {
        guard let configuration, let window else { return }
        nameField?.finish(commit: true)
        let visible = visibleRect.intersection(bounds)
        guard !visible.isEmpty else { return }
        let width = min(visible.width, max(128, min(360, frame.width)))
        let left = min(max(visible.minX, frame.minX), visible.maxX - width)
        let field = TimelineHeaderNameField(name: name) { value in configuration.rename(id, value, region) }
        field.frame = CGRect(x: left, y: frame.midY - 10, width: width, height: 20)
        addSubview(field, positioned: .above, relativeTo: nil)
        nameField = field
        field.begin(in: window)
    }
    private func updateDrawingLayers() {
        // Join the existing frame transaction, just like the native ruler.
        // No synchronous commit, display-list recording or viewport bitmap.
        let disabled = CATransaction.disableActions()
        CATransaction.setDisableActions(true)
        defer { CATransaction.setDisableActions(disabled) }
        let visible = CGRect(origin: .zero, size: tile.size)
        if drawingLayer.frame != tile { drawingLayer.frame = tile }
        for group in [regionLayer, sectionSpanLayer, markerLayer, collapsedTempoLayer, boundaryLayer, sectionEndLayer] {
            if group.frame != visible { group.frame = visible }
        }
        var regionOrder: [UUID] = [], markerOrder: [UUID] = [], boundaryOrder: [UUID] = []
        var collapsedTempoPoints: [CGPoint] = []
        let visibleRegions = regionIndex.indices(from: (tile.minX - 6) / scale,
            through: (tile.maxX + 6) / scale).map { regions[$0] }
        for region in visibleRegions {
            let part = region.part
            let rect = CGRect(x: part.startTime * scale, y: CGFloat(region.lane) * TimelineHeaderBands.regionRowHeight,
                width: max(1, (part.endTime - part.startTime) * scale), height: TimelineHeaderBands.regionRowHeight).offsetBy(dx: -tile.minX, dy: 0)
            guard rect.intersects(visible) else { continue }
            let node = regionLayers[part.id] ?? RegionLayers()
            regionLayers[part.id] = node; regionOrder.append(part.id)
            var fillRect = rect
            fillRect.size.height -= 1
            let radius = fillRect.width >= 5 ? TimelineHeaderBands.regionCornerRadius : 0
            // Keep the real corners when a tile cuts through them, and bound the
            // retained shape even when a zoomed region spans millions of points.
            let geometry = fillRect.intersection(visible.insetBy(dx: -radius, dy: 0))
            if node.fill.frame != visible { node.fill.frame = visible }
            if node.fillGeometry != geometry || node.fillRadius != radius {
                node.fill.path = radius == 0 ? CGPath(rect: geometry, transform: nil)
                    : CGPath(roundedRect: geometry, cornerWidth: radius, cornerHeight: radius, transform: nil)
                node.fillGeometry = geometry
                node.fillRadius = radius
            }
            if node.fill.contentsScale != displayScale { node.fill.contentsScale = displayScale }
            if node.color != region.color {
                node.fill.fillColor = region.fill
                node.color = region.color
            }
            projectPinnedRegionLabels(region.name, identifier: region.identifier, rect: rect, node: node)
        }
        for item in projectedMarkers {
            let x = TimelineVerticalInk.center(item.marker.position * scale, at: displayScale) - tile.minX
            if item.tempo, item.rect.width <= 0,
               item.marker.unifiedRegionID == nil, item.marker.sourceRegionID == nil {
                if x >= -1, x <= visible.maxX + 1 {
                    collapsedTempoPoints.append(CGPoint(x: x, y: item.top + rulerNumberLaneHeight))
                }
                continue
            }
            let node = markerLayers[item.marker.id] ?? MarkerLayers()
            markerLayers[item.marker.id] = node; markerOrder.append(item.marker.id)
            if x >= -1, x <= visible.maxX + 1 {
                let top = item.top + TimelineHeaderBands.markerHeight(tempo: item.tempo, parts: item.parts)
                node.updateStem(frame: CGRect(x: x - 0.5, y: top, width: 1, height: max(0, tile.height - top)),
                    tempo: item.tempo, color: item.colors.stem, scale: displayScale)
            } else { node.hideStem() }
            let rect = item.rect.offsetBy(dx: -tile.minX, dy: 0)
            guard rect.intersects(visible) else { node.hideFlag(); node.name.hide(); continue }
            let linked = item.marker.sourceRegionID != nil || item.marker.unifiedRegionID != nil
            let kind = item.tempo ? 3 : (linked ? 2 : 0)
            if item.parts && sectionEndPositions[item.marker.id] != nil {
                node.hideFlag()
            } else {
                node.updateFlag(rect: rect, visible: visible, kind: kind,
                    fill: item.tempo ? displayColor : item.colors.fill,
                    stroke: item.tempo ? lineColor : (kind == 2 ? linkedOutlineColor : nil), scale: displayScale)
            }
            projectName(item.label, rect: rect, color: item.tempo ? 0xffffff : 0, centered: item.tempo,
                fontSize: TimelineHeaderBands.markerFontSize(tempo: item.tempo, parts: item.parts), into: node.name)
        }
        var spans: [UInt32: CGMutablePath] = [:]
        var ends: [UInt32: CGMutablePath] = [:]
        if let bands = configuration?.bands, tile.height > bands.partsTop, !sectionSpans.isEmpty {
            let top = bands.partsTop + 1
            for index in sectionSpanIndex.indices(from: tile.minX / scale, through: tile.maxX / scale) {
                let span = sectionSpans[index]
                let left = max(tile.minX, span.start * scale) - tile.minX
                let right = min(tile.maxX, span.end * scale) - tile.minX
                guard right > left else { continue }
                let fill = spans[span.color] ?? CGMutablePath()
                let radius = TimelineHeaderBands.regionCornerRadius
                let fillLeft = span.start * scale < tile.minX ? left - radius : left
                let fillRight = span.end * scale > tile.maxX ? right + radius : right
                let rect = CGRect(x: fillLeft, y: top, width: fillRight - fillLeft, height: bands.normalMarkerTop - top - 1)
                if rect.width >= 2 * radius { fill.addRoundedRect(in: rect, cornerWidth: radius, cornerHeight: radius) }
                else { fill.addRect(rect) }
                spans[span.color] = fill
                if span.end * scale <= tile.maxX {
                    // Keep the end line visible beside a coincident start or region edge.
                    let x = max(left, TimelineVerticalInk.center(span.end * scale, at: displayScale) - tile.minX - 1 / displayScale)
                    let stroke = ends[span.color] ?? CGMutablePath()
                    stroke.move(to: CGPoint(x: x, y: top + radius)); stroke.addLine(to: CGPoint(x: x, y: tile.height))
                    ends[span.color] = stroke
                }
            }
        }
        sectionSpanLayer.sublayers = spans.map { color, path in
            let layer = CAShapeLayer()
            layer.frame = visible; layer.path = path
            layer.fillColor = NativeTimelineHeaderColors.color(color)
            return layer
        }
        sectionEndLayer.sublayers = ends.map { color, path in
            let layer = CAShapeLayer()
            layer.frame = visible; layer.path = path
            layer.fillColor = nil; layer.strokeColor = NativeTimelineHeaderColors.color(color, alpha: 0.85)
            layer.lineWidth = TimelineVerticalInk.width(at: displayScale)
            layer.contentsScale = displayScale
            return layer
        }
        if self.collapsedTempoPoints != collapsedTempoPoints || collapsedTempoHeight != tile.height {
            let path = CGMutablePath()
            for point in collapsedTempoPoints {
                path.move(to: point); path.addLine(to: CGPoint(x: point.x, y: tile.height))
            }
            collapsedTempoLayer.path = path
            self.collapsedTempoPoints = collapsedTempoPoints; collapsedTempoHeight = tile.height
        }
        let lineWidth = TimelineVerticalInk.width(at: displayScale)
        if collapsedTempoLayer.lineWidth != lineWidth { collapsedTempoLayer.lineWidth = lineWidth }
        if collapsedTempoLayer.contentsScale != displayScale { collapsedTempoLayer.contentsScale = displayScale }
        for region in visibleRegions {
            let edges = [region.part.startTime, region.part.endTime].map {
                TimelineVerticalInk.center(CGFloat($0) * scale, at: displayScale) - tile.minX
            }.filter { $0 >= 0 && $0 <= visible.maxX }
            guard !edges.isEmpty else { continue }
            let top = CGFloat(region.lane + 1) * TimelineHeaderBands.regionRowHeight
            let frame = CGRect(x: 0, y: top, width: visible.width, height: max(0, tile.height - top))
            let node = boundaryLayers[region.part.id] ?? BoundaryLayers()
            boundaryLayers[region.part.id] = node; boundaryOrder.append(region.part.id)
            node.update(frame: frame, edges: edges, color: region.fill, scale: displayScale)
        }
        let regionSet = Set(regionOrder), markerSet = Set(markerOrder), boundarySet = Set(boundaryOrder)
        for id in Array(regionLayers.keys) where !regionSet.contains(id) { regionLayers.removeValue(forKey: id)?.root.removeFromSuperlayer() }
        for id in Array(markerLayers.keys) where !markerSet.contains(id) { markerLayers.removeValue(forKey: id)?.root.removeFromSuperlayer() }
        for id in Array(boundaryLayers.keys) where !boundarySet.contains(id) { boundaryLayers.removeValue(forKey: id)?.root.removeFromSuperlayer() }
        if regionLayerOrder != regionOrder {
            regionLayer.sublayers = regionOrder.compactMap { regionLayers[$0]?.root }; regionLayerOrder = regionOrder
        }
        if markerLayerOrder != markerOrder {
            markerLayer.sublayers = markerOrder.compactMap { markerLayers[$0]?.root }; markerLayerOrder = markerOrder
        }
        if boundaryLayerOrder != boundaryOrder {
            boundaryLayer.sublayers = boundaryOrder.compactMap { boundaryLayers[$0]?.root }; boundaryLayerOrder = boundaryOrder
        }
    }
    private func updatePinnedRegionNames() {
        let actionsDisabled = CATransaction.disableActions()
        CATransaction.setDisableActions(true)
        defer { CATransaction.setDisableActions(actionsDisabled) }
        for index in regionIndex.indices(from: viewport.minX / scale, through: viewport.maxX / scale) {
            let region = regions[index]
            guard let node = regionLayers[region.part.id] else { continue }
            let rect = CGRect(x: region.part.startTime * scale - tile.minX,
                y: CGFloat(region.lane) * TimelineHeaderBands.regionRowHeight,
                width: max(1, (region.part.endTime - region.part.startTime) * scale),
                height: TimelineHeaderBands.regionRowHeight)
            projectPinnedRegionLabels(region.name, identifier: region.identifier, rect: rect, node: node)
        }
    }

    private func projectPinnedRegionLabels(_ name: String, identifier text: String, rect: CGRect, node: RegionLayers) {
        let left = max(rect.minX, viewport.minX - tile.minX)
        let end = min(rect.maxX, viewport.maxX - tile.minX)
        var right = end
        if rect.maxX <= viewport.maxX - tile.minX, end - left >= 26,
           let identifier = node.label(text, scale: displayScale), end - left >= identifier.width + 26 {
            let y = ((rect.midY - identifier.size.height / 2) * identifier.rasterScale).rounded() / identifier.rasterScale
            node.identifier.update(image: identifier.image, size: identifier.size,
                point: CGPoint(x: rect.maxX - 5 - identifier.width, y: y),
                clip: rect, radius: 0, scale: identifier.rasterScale)
            right -= identifier.width + 8
        } else { node.identifier.hide() }
        projectName(name, rect: CGRect(x: left, y: rect.minY, width: max(0, right - left), height: rect.height),
            color: 0, centered: false, fontSize: TimelineHeaderBands.nameFontSize, into: node.name)
    }

    private func projectName(_ name: String, rect: CGRect, color: UInt32, centered: Bool, fontSize: CGFloat, into node: LabelLayer) {
        let available = rect.width - 8
        guard available >= 10, rect.intersects(CGRect(origin: .zero, size: tile.size)) else { node.hide(); return }
        let measure: (String) -> CGFloat = { NativeTimelineHeaderText.label($0, color: color, scale: self.displayScale, fontSize: fontSize)?.width ?? 0 }
        let metrics = TimelineNameMetrics.metrics(name, fontSize: fontSize, measure: measure)
        guard centered || rect.minX + 4 + min(available, metrics.fullWidth) >= 0,
              let displayed = metrics.fitting(name, width: available, measure: measure),
              let label = NativeTimelineHeaderText.label(displayed, color: color, scale: displayScale, fontSize: fontSize) else { node.hide(); return }
        let y = rect.midY - label.size.height / 2
        let point = CGPoint(x: centered ? rect.midX - label.width / 2 - 1 : rect.minX + 3,
                            y: centered ? y : (y * label.rasterScale).rounded() / label.rasterScale)
        node.update(image: label.image, size: label.size, point: point, clip: rect, radius: 3, scale: label.rasterScale)
    }
}

/// Region commands are structural; their geometry follows the native projection.
/// Keep the existing input view (and its captured drag callback) across zoom frames.
@MainActor private struct NativeTimelineRegionTarget {
    let id: UUID
    let start: Double
    let end: Double
    let lane: Int
    let edgePadding: CGFloat
    let selected: Bool
    let pinned: Bool
    let input: RegionRightClick

    func frame(scale: CGFloat) -> CGRect {
        CGRect(x: start * scale - edgePadding,
            y: CGFloat(lane) * TimelineHeaderBands.regionRowHeight - (edgePadding > 0 ? 4 : 0),
            width: max(1, (end - start) * scale) + edgePadding * 2,
            height: TimelineHeaderBands.regionRowHeight + (edgePadding > 0 ? 8 : 0))
    }
}

@MainActor private final class NativeTimelineRegionTargetsView: NSView, NativeTimelineInputObserver {
    private struct Mounted {
        let view: RegionRightClickView
        let selection: CAShapeLayer
    }
    private var targets: [NativeTimelineRegionTarget] = []
    private var targetIndex = TimelineVisibleClipIndex(intervals: [])
    private var targetPadding: CGFloat = 1
    private var targetIndicesByID: [UUID: Int] = [:]
    private var pinnedIndices: Set<Int> = []
    private var mounted: [UUID: Mounted] = [:]
    private var mountedOrder: [UUID] = []
    private var inactive: [Mounted] = []
    private static let inactiveLimit = 64
    private var activeDrags: Set<UUID> = []
    private var hoveredID: UUID?
    private var tracking: NSTrackingArea?
    private var cursorBandHeight: CGFloat = 0
    private var scale: CGFloat = 0
    private var viewport = CGRect.zero
    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }
    override var fittingSize: NSSize { frame.size }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        autoresizesSubviews = false
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        activeDrags.removeAll()
        if window != nil { NativeTimelineInputGate.shared.add(self) }
    }
    func timelineInputGateChanged(blocked: Bool) {
        if blocked { activeDrags.removeAll(); clearProjectedPointer() }
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        let rect = cursorBand.intersection(bounds)
        guard tracking?.rect != rect else { return }
        if let tracking { removeTrackingArea(tracking) }
        guard !rect.isNull, !rect.isEmpty else { tracking = nil; return }
        let area = NSTrackingArea(rect: rect,
            options: [.cursorUpdate, .mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        addTrackingArea(area); tracking = area
    }
    private var cursorBand: CGRect {
        CGRect(x: 0, y: 0, width: bounds.width, height: cursorBandHeight)
    }
    override func resetCursorRects() {
        guard !NativeTimelineInputGate.shared.isBlocked(window), window?.attachedSheet == nil else { return }
        let visible = visibleRect.intersection(bounds).intersection(cursorBand)
        if !visible.isEmpty { addCursorRect(visible, cursor: .arrow) }
    }
    private func clearProjectedPointer() {
        if let hoveredID { mounted[hoveredID]?.view.updateProjectedPointer(at: nil) }
        hoveredID = nil
    }
    fileprivate func refreshProjectedPointer(_ event: NSEvent? = nil) {
        guard let window, window.isKeyWindow, window.attachedSheet == nil,
              !NativeTimelineInputGate.shared.isBlocked(window), !isHiddenOrHasHiddenAncestor else { return }
        let point = convert(event?.locationInWindow ?? window.mouseLocationOutsideOfEventStream, from: nil)
        guard cursorBand.intersection(bounds).intersection(visibleRect).contains(point) else {
            // Zooming from the body must not scan every region just to discover
            // that the pointer is outside their lane. Keep an active drag's
            // cursor while its captured mouse is outside that lane.
            let hoveredGesture = hoveredID.flatMap { mounted[$0] }?.view.hasActiveProjectedGesture ?? false
            if activeDrags.isEmpty, !hoveredGesture { clearProjectedPointer() }
            return
        }
        guard !mounted.values.contains(where: { $0.view.hasActiveProjectedGesture }) else { return }
        let id = mountedOrder.reversed().first { mounted[$0]?.view.regionBandBounds.contains(point) == true }
            ?? mountedOrder.reversed().first { mounted[$0]?.view.projectedInputBounds.contains(point) == true }
        if id != hoveredID { clearProjectedPointer(); hoveredID = id }
        if let id { mounted[id]?.view.updateProjectedPointer(at: point) }
    }
    func containsRegionTarget(windowPoint: NSPoint) -> Bool {
        let point = convert(windowPoint, from: nil)
        guard cursorBand.intersection(bounds).intersection(visibleRect).contains(point) else { return false }
        return mountedOrder.contains { mounted[$0]?.view.projectedInputBounds.contains(point) == true }
    }
    override func mouseMoved(with event: NSEvent) { refreshProjectedPointer(event) }
    override func mouseEntered(with event: NSEvent) { refreshProjectedPointer(event) }
    override func cursorUpdate(with event: NSEvent) { refreshProjectedPointer(event) }
    override func mouseExited(with event: NSEvent) {
        guard !mounted.values.contains(where: { $0.view.hasActiveProjectedGesture }) else { return }
        clearProjectedPointer()
    }
    func configure(_ targets: [NativeTimelineRegionTarget]) {
        let oldBand = cursorBand
        self.targets = targets
        targetIndex = TimelineVisibleClipIndex(intervals: targets.map { ($0.start, $0.end) })
        targetPadding = max(1, targets.map(\.edgePadding).max() ?? 0) + 1
        targetIndicesByID = Dictionary(uniqueKeysWithValues: targets.enumerated().map { ($0.element.id, $0.offset) })
        pinnedIndices = Set(targets.indices.filter { targets[$0].pinned })
        cursorBandHeight = targets.reduce(CGFloat.zero) { max($0, $1.frame(scale: 1).maxY) }
        if cursorBand != oldBand { updateTrackingAreas(); window?.invalidateCursorRects(for: self) }
        let keep = Set(targets.map(\.id))
        activeDrags.formIntersection(keep)
        for id in Array(mounted.keys) where !keep.contains(id) {
            // Structural removal cancels a captured drag. An open menu keeps
            // its old action target reserved until its modal loop finishes.
            mounted[id]?.view.timelineInputGateChanged(blocked: true)
            retire(id)
        }
        // Replace live commands only on a structural update. RegionRightClickView
        // deliberately keeps the callback captured at mouseDown during previews.
        for target in targets {
            if let entry = mounted[target.id] { configure(entry.view, for: target) }
        }
        if targets.isEmpty { clearProjectedPointer(); mountedOrder.removeAll() }
        trimInactive()
    }
    private func retire(_ id: UUID) {
        guard let entry = mounted[id], !entry.view.hasActiveProjectedGesture else { return }
        if hoveredID == id { clearProjectedPointer() }
        let disabled = CATransaction.disableActions()
        CATransaction.setDisableActions(true)
        defer { CATransaction.setDisableActions(disabled) }
        let reusable = entry.view.deactivateProjectedInput()
        entry.selection.isHidden = true
        entry.selection.path = nil
        guard reusable else { return }
        mounted.removeValue(forKey: id)
        inactive.append(entry)
    }
    private func trimInactive() {
        let excess = inactive.count - Self.inactiveLimit
        guard excess > 0 else { return }
        for entry in inactive.prefix(excess) { entry.view.removeFromSuperview() }
        inactive.removeFirst(excess)
    }
    private func configure(_ view: RegionRightClickView, for target: NativeTimelineRegionTarget) {
        let input = target.input
        view.duration = input.duration
        view.bandPadding = target.edgePadding
        view.edit = input.edit; view.detectBPM = input.detectBPM; view.adjustBPM = input.adjustBPM
        view.unify = input.unify; view.disunify = input.disunify
        view.delete = input.delete; view.exportAudio = input.exportAudio; view.exportMultitrack = input.exportMultitrack; view.convertImages = input.convertImages; view.seek = input.seek; view.select = input.select; view.cancelDrag = input.cancelDrag; view.resizable = input.resizable
        view.projectedInteractionEnded = { [weak self] in
            guard let self else { return }
            self.project(scale: self.scale, viewport: self.viewport)
        }
        view.drag = { [weak self] delta, ended, edge in
            self?.activeDrags.insert(target.id)
            input.drag(delta, ended, edge)
            if ended, let self {
                self.activeDrags.remove(target.id)
                self.project(scale: self.scale, viewport: self.viewport)
            }
        }
    }
    func project(scale: CGFloat, viewport: CGRect) {
        #if CATLIVE_RENDER_DIAGNOSTICS
        if TimelineRenderDiagnosticBypass.contains("region-inputs") { return }
        #endif
        guard scale.isFinite, scale > 0 else { return }
        self.scale = scale; self.viewport = viewport
        // The header already supplies a prepared tile with scroll lookahead.
        // A second screen of hidden hit targets multiplies work at distant zoom.
        let first = max(0, viewport.minX - targetPadding) / scale
        let last = (viewport.maxX + targetPadding) / scale
        var visibleIndices = Set(targetIndex.indices(from: first, through: last))
        visibleIndices.formUnion(pinnedIndices)
        for id in activeDrags { if let index = targetIndicesByID[id] { visibleIndices.insert(index) } }
        for (id, entry) in mounted where entry.view.isReservedForProjectionReuse {
            if let index = targetIndicesByID[id] { visibleIndices.insert(index) }
        }
        // Preserve original paint/hit precedence for overlapping/imported regions.
        let visible = visibleIndices.sorted().map { targets[$0] }
        let ids = visible.map(\.id), keep = Set(ids)
        for id in Array(mounted.keys) where !keep.contains(id) {
            retire(id)
        }
        let oldActions = CATransaction.disableActions()
        CATransaction.setDisableActions(true)
        defer { CATransaction.setDisableActions(oldActions) }
        for target in visible {
            let entry: Mounted
            if let retained = mounted[target.id] { entry = retained }
            else {
                if let retained = inactive.popLast() { entry = retained }
                else {
                    let view = RegionRightClickView()
                    view.wantsLayer = true
                    view.layer?.masksToBounds = true
                    let selection = CAShapeLayer()
                    selection.fillColor = nil
                    selection.strokeColor = NSColor.white.cgColor
                    selection.lineWidth = 1.5
                    view.layer?.addSublayer(selection)
                    entry = Mounted(view: view, selection: selection)
                }
                mounted[target.id] = entry
                configure(entry.view, for: target)
                if entry.view.superview !== self { addSubview(entry.view) }
            }
            let frame = target.frame(scale: scale)
            entry.view.projectRegion(frame: frame, viewport: viewport, stableInputSize: bounds.size)
            entry.selection.isHidden = !target.selected
            if target.selected {
                // Retain the complete outline in local coordinates and clip it
                // at the bounded input layer. No border is invented where the
                // actual region continues beyond the prepared header tile.
                let input = entry.view.projectedInputBounds
                let rect = CGRect(x: frame.minX - input.minX + target.edgePadding,
                    y: target.edgePadding > 0 ? 4 : 0,
                    width: max(1, frame.width - target.edgePadding * 2), height: TimelineHeaderBands.regionRowHeight).insetBy(dx: 0.75, dy: 0.75)
                if entry.selection.frame != input { entry.selection.frame = input }
                entry.selection.masksToBounds = true
                entry.selection.path = CGPath(rect: rect, transform: nil)
            }
        }
        trimInactive()
        if mountedOrder != ids {
            // Preserve creation-order overlap precedence when panning reveals a
            // region before an already-mounted one, without remounting its view.
            var order = Dictionary(uniqueKeysWithValues: ids.enumerated().compactMap { index, id in
                mounted[id].map { (ObjectIdentifier($0.view), index) }
            })
            withUnsafeMutablePointer(to: &order) { pointer in
                sortSubviews({ left, right, context in
                    let order = context!.assumingMemoryBound(to: [ObjectIdentifier: Int].self).pointee
                    let a = order[ObjectIdentifier(left)] ?? 0, b = order[ObjectIdentifier(right)] ?? 0
                    return a < b ? .orderedAscending : (a > b ? .orderedDescending : .orderedSame)
                }, context: pointer)
            }
            mountedOrder = ids
        }
        refreshProjectedPointer()
    }
}

@MainActor private struct NativeTimelineBaseStyle: Equatable {
    let displayScale: CGFloat
    let gridlines: Bool
    let background: CGColor
    let selection: CGColor
    let primary: CGColor
    let row: CGColor
    let panel: CGColor
    let headerLine: CGColor
}

private struct TimelineGridSurfaceBackground: View {
    let rulerHeight: CGFloat
    @TimelineColor(.background) private var background
    var body: some View {
        VStack(spacing: 0) {
            JarasTheme.panel.frame(height: rulerHeight)
            Color(hex: UInt32(background))
        }.frame(width: TimelineAppearanceDefaults.leadingSpace).allowsHitTesting(false)
    }
}

private struct DesktopTempoEnvelope {
    let song: Song
    let sections: [TimelineTempoSection]
    let scale: Double
    let offset: CGFloat
    let extent: Double
    let movementLocked: Bool
    let inputBlocked: Bool
    let insert: (Double) -> Void
    let edit: (TimelineMarker) -> Void

    /// The envelope keeps its own size: changing the track height must not resize it.
    static let baseHeight = CGFloat(DAWRemoteItemLayout.defaultLaneHeight)
    static func height(_ height: CGFloat) -> CGFloat {
        min(CGFloat(TempoEnvelopeGeometry.maximumHeight), max(CGFloat(TrackHeightGeometry.desktopCompactMinimumLaneHeight), height))
    }
}

private final class TempoEnvelopeView: NSView {
    private var configuration: DesktopTempoEnvelope?
    private var points: [TimelineMarker] = []
    private var drag: (marker: TimelineMarker, origin: CGPoint)?
    private var preview: TimelineMarker?
    private var menuTime: Double = 0
    private var menuPoint: UUID?

    override var isFlipped: Bool { true }
    override var fittingSize: NSSize { .zero }

    func update(_ value: DesktopTempoEnvelope) {
        if configuration?.song.id != value.song.id || value.inputBlocked { drag = nil; preview = nil }
        if configuration?.song.markers != value.song.markers {
            points = (value.song.markers ?? []).filter(\.isTempo)
        }
        configuration = value
        needsDisplay = true
    }

    private func x(_ position: Double, _ value: DesktopTempoEnvelope) -> CGFloat {
        CGFloat(position * value.scale) - value.offset
    }
    private func y(_ bpm: Double) -> CGFloat {
        CGFloat(TempoEnvelopeGeometry.y(bpm: bpm, height: Double(bounds.height)))
    }
    private func position(_ x: CGFloat, _ value: DesktopTempoEnvelope) -> Double {
        min(value.extent, max(0, Double(x + value.offset) / value.scale))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let value = configuration, value.scale > 0 else { return }
        NSColor(JarasTheme.panel).setFill()
        NSBezierPath(rect: dirtyRect.intersection(bounds)).fill()
        let first = position(0, value), last = position(bounds.width, value)
        guard last > first else { return }
        let sections: [TimelineTempoSection]
        if let preview {
            var updated = value.song
            if let index = updated.markers?.firstIndex(where: { $0.id == preview.id }) { updated.markers?[index] = preview }
            sections = updated.tempoSections(until: min(value.extent, max(last, updated.duration)))
        } else { sections = value.sections }
        let grid = NSBezierPath()
        for tick in TimelineTimeRuler.ticks(in: sections, from: first, to: last,
            pixelsPerSecond: value.scale, divisions: value.song.projectTime.divisions, labels: false,
            musical: TimelineTimeRuler.MusicalLabels(sections: sections)) where tick.drawsInGrid {
            let column = x(tick.time, value)
            grid.move(to: CGPoint(x: column, y: 0))
            grid.line(to: CGPoint(x: column, y: bounds.height))
        }
        NSColor(JarasTheme.timelineHeaderLine).setStroke()
        grid.lineWidth = 0.5
        grid.stroke()

        let line = NSBezierPath()
        for section in sections where section.end > first && section.start < last {
            for time in TempoEnvelopeGeometry.times(for: section, from: first, to: last) {
                let point = CGPoint(x: x(time, value), y: y(section.bpm(at: time)))
                if line.isEmpty { line.move(to: point) } else { line.line(to: point) }
            }
        }
        NSColor.systemCyan.setStroke()
        line.lineWidth = 1.6
        line.stroke()
        NSColor.systemCyan.setFill()
        for original in points {
            let point = preview.flatMap { $0.id == original.id ? $0 : nil } ?? original
            guard let bpm = point.tempoBPM else { continue }
            let column = x(point.position, value)
            guard column >= -5, column <= bounds.width + 5 else { continue }
            NSBezierPath(ovalIn: CGRect(x: column - 3.5, y: y(bpm) - 3.5, width: 7, height: 7)).fill()
        }
        NSColor(JarasTheme.timelineHeaderLine).setFill()
        NSBezierPath(rect: CGRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1)).fill()
    }

    private func point(at location: CGPoint, value: DesktopTempoEnvelope) -> TimelineMarker? {
        points.last { marker in
            guard let bpm = marker.tempoBPM else { return false }
            return abs(location.x - x(marker.position, value)) <= 7 && abs(location.y - y(bpm)) <= 7
        }
    }
    private var canEdit: Bool {
        configuration?.inputBlocked == false && !NativeTimelineInputGate.shared.isBlocked(window)
    }
    override func mouseDown(with event: NSEvent) {
        guard canEdit, let configuration else { return }
        if event.modifierFlags.contains(.control) { rightMouseDown(with: event); return }
        let origin = convert(event.locationInWindow, from: nil)
        if let marker = point(at: origin, value: configuration) { drag = (marker, origin) }
    }
    override func mouseDragged(with event: NSEvent) {
        guard canEdit, let value = configuration, let drag, let bpm = drag.marker.tempoBPM else { return }
        let location = convert(event.locationInWindow, from: nil)
        let next = TempoEnvelopeGeometry.bpm(from: bpm, deltaY: Double(location.y - drag.origin.y),
                                             height: Double(bounds.height))
        let target = min(value.extent, max(0, drag.marker.position + Double(location.x - drag.origin.x) / value.scale))
        preview = value.song.tempoEnvelopeMarker(drag.marker, position: target, bpm: next,
            allowMovement: !value.movementLocked)
        needsDisplay = true
    }
    override func mouseUp(with event: NSEvent) {
        defer { drag = nil; preview = nil; needsDisplay = true }
        guard canEdit, let preview, preview != drag?.marker else { return }
        configuration?.edit(preview)
    }
    override func rightMouseDown(with event: NSEvent) {
        guard canEdit, let value = configuration else { return }
        let location = convert(event.locationInWindow, from: nil)
        menuTime = position(location.x, value)
        let marker = point(at: location, value: value)
        menuPoint = marker?.id
        let menu = NSMenu()
        menu.addItem(withTitle: "Insert Point", action: #selector(insertPoint), keyEquivalent: "").target = self
        if let marker {
            let curve = NSMenu()
            for option in TempoAutomationCurve.allCases {
                let item = curve.addItem(withTitle: option == .linear ? "Linear" : "Square",
                    action: #selector(setCurve(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = option.rawValue
                item.state = (marker.tempoCurve ?? .square) == option ? .on : .off
            }
            menu.addItem(withTitle: "Curve Automation", action: nil, keyEquivalent: "").submenu = curve
        }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }
    @objc private func insertPoint() { if canEdit { configuration?.insert(menuTime) } }
    @objc private func setCurve(_ item: NSMenuItem) {
        guard canEdit, let raw = item.representedObject as? String, let next = TempoAutomationCurve(rawValue: raw),
              var marker = points.first(where: { $0.id == menuPoint }), (marker.tempoCurve ?? .square) != next else { return }
        marker.tempoCurve = next
        configuration?.edit(marker)
    }
}

private struct NativeTimelineBaseBackground: View {
    let controller: NativeTimelineBaseController
    let state: TimelineZoomState
    let configuration: NativeTimelineBaseConfiguration
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorScheme) private var colorScheme
    @TimelineColor(.background) private var background
    @TimelineColor(.verticalGrid) private var primary
    @TimelineColor(.horizontalGrid) private var horizontal
    @AppStorage("jaras.timeline.gridlines") private var gridlines = GlobalProjectTiming.load()?.settings.divisions != 0
    var body: some View {
        NativeTimelineBaseBackgroundMount(controller: controller, state: state, configuration: configuration,
            style: NativeTimelineBaseStyle(displayScale: displayScale, gridlines: gridlines,
                background: NSColor(Color(hex: UInt32(background))).cgColor,
                selection: NSColor(TimelineTrackSelectionInk.color(on: UInt32(background))).cgColor,
                primary: NSColor(Color(hex: UInt32(primary))).cgColor,
                row: NSColor(Color(hex: UInt32(horizontal))).cgColor,
                panel: NSColor(JarasTheme.panel).cgColor,
                headerLine: NSColor(JarasTheme.timelineHeaderLine).cgColor))
    }
}

private struct NativeTimelineBaseBackgroundMount: NSViewRepresentable {
    let controller: NativeTimelineBaseController
    let state: TimelineZoomState
    let configuration: NativeTimelineBaseConfiguration
    let style: NativeTimelineBaseStyle
    func makeNSView(context: Context) -> NativeTimelineBaseMountView { controller.makeMount(.background) }
    func updateNSView(_ view: NativeTimelineBaseMountView, context: Context) {
        controller.configure(configuration, style: style, state: state)
        controller.observeScroll()
    }
}
private struct NativeTimelineBaseSlot: NSViewRepresentable {
    let controller: NativeTimelineBaseController
    let kind: NativeTimelineBaseMountView.Kind
    func makeNSView(context: Context) -> NativeTimelineBaseMountView { controller.makeMount(kind) }
    func updateNSView(_ view: NativeTimelineBaseMountView, context: Context) { controller.observeScroll() }
}
private final class NativeTimelineBaseMountView: NSView {
    enum Kind { case background, ruler, foreground }
    weak var controller: NativeTimelineBaseController?
    var headerInteractionHeight: CGFloat = 0
    var headerInteraction: (() -> Void)? { didSet { updateHeaderClickMonitor() } }
    var regionSelectionInteraction: ((NSPoint) -> Void)?
    private var headerClickMonitor: Any?
    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }
    // The controller positions its children in document coordinates. The last
    // assigned frame is not a minimum size: deleting regions can shrink the
    // document, and retaining that minimum centers/clips the old native plane.
    override var fittingSize: NSSize { .zero }
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateHeaderClickMonitor()
        controller?.observeScroll()
        if window == nil { controller?.detachIfUnused() }
    }
    override func viewDidMoveToSuperview() { super.viewDidMoveToSuperview(); controller?.observeScroll() }
    private func updateHeaderClickMonitor() {
        guard window != nil, headerInteraction != nil else {
            if let headerClickMonitor { NSEvent.removeMonitor(headerClickMonitor); self.headerClickMonitor = nil }
            return
        }
        guard headerClickMonitor == nil else { return }
        // Observe region-band clicks before the target handles them.
        // The event still reaches that target, preserving editing and dragging.
        headerClickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            self?.handleHeaderMouseDown(event)
            return event
        }
    }
    fileprivate func handleHeaderMouseDown(_ event: NSEvent) {
        guard event.type == .leftMouseDown, let window, event.window === window,
              window.attachedSheet == nil, !isHiddenOrHasHiddenAncestor,
              !NativeTimelineInputGate.shared.isBlocked(window) else { return }
        regionSelectionInteraction?(event.locationInWindow)
        let point = convert(event.locationInWindow, from: nil)
        guard point.y >= bounds.minY, point.y < bounds.minY + headerInteractionHeight,
              visibleRect.contains(point) else { return }
        headerInteraction?()
    }
    deinit { if let headerClickMonitor { NSEvent.removeMonitor(headerClickMonitor) } }
}

@MainActor private final class NativeTimelineBaseController: ObservableObject {
    private let backdrop = TimelineNativeGridView()
    private let audioBody = NativeTimelineAudioBodyView()
    private let ruler = TimelineNativeRulerView()
    private let rulerInput = TimelineRulerView()
    private let header = NativeTimelineHeaderView()
    private let tempoEnvelope = TempoEnvelopeView()
    private let needles = NativeTimelineNeedlesView()
    private let selection = GridSelectionView()
    private let automationLanes = AutomationLaneView()
    private let wheel = TimelineWheelView()
    private let documentSize = GridDocumentSizeView()
    private let selectionPin = NativeTimelinePinnedView()
    private let needlePin = NativeTimelinePinnedView()
    private weak var backgroundMount: NativeTimelineBaseMountView?
    private weak var rulerMount: NativeTimelineBaseMountView?
    private weak var foregroundMount: NativeTimelineBaseMountView?
    private weak var horizontal: NSClipView?
    private weak var vertical: NSClipView?
    private var scrollObservers: [NSObjectProtocol] = []
    private weak var zoomState: TimelineZoomState?
    private var zoomSubscription: AnyCancellable?
    private var recordingSubscription: AnyCancellable?
    private var trackSelectionSubscription: AnyCancellable?
    private var rowRevealSubscription: AnyCancellable?
    private var focusSubscription: AnyCancellable?
    private var highlightedTracks: Set<UUID> = []
    private var configuration: NativeTimelineBaseConfiguration?
    private var style: NativeTimelineBaseStyle?
    private var zoom = TimelineViewportPreferences.zoom
    private var updating = false
    private var configuring = false
    private var preparedHorizontalOffset: CGFloat?
    private var preparedVerticalOffset: CGFloat?
    private struct Projection: Equatable {
        let revision: UInt64
        let zoom: Double
        let viewport: CGRect
    }
    private var revision: UInt64 = 0
    private var lastProjection: Projection?
    private var lastBackdropProjection: Projection?
    private var lastRulerProjection: Projection?
    private var lastEnvelopeProjection: Projection?
    private(set) var pixelsPerSecond: CGFloat = 10 * TimelineViewportPreferences.zoom

    init() {
        backdrop.moveInkToForeground()
        tempoEnvelope.isHidden = true
        header.tempoHeadsChanged = { [weak self] heads in self?.ruler.setTempoHeads(heads) }
        selectionPin.pinHorizontally = true; selectionPin.hostHandlesInput = true
        // Between tile boundaries AppKit scrolls the retained titles with their clips.
        selectionPin.horizontalTileStep = 128
        selection.headerDocument = selectionPin
        selectionPin.hostOriginChanged = { [weak selection] in selection?.headerTileMoved() }
        selectionPin.host = selection; selectionPin.addSubview(selection)
        needlePin.hostHandlesInput = true
        needlePin.host = needles; needlePin.addSubview(needles)
        recordingSubscription = LiveRecordingPreview.shared.$takes.sink { [weak self] takes in
            self?.updateRecordingHeaders(takes)
        }
    }
    private func updateRecordingHeaders(_ takes: [UUID: RecordingPreviewTake]) {
        guard !takes.isEmpty else {
            if !selection.recordingHeaders.isEmpty { selection.recordingHeaders = [] }
            return
        }
        guard let value = configuration else { selection.recordingHeaders = []; return }
        let tracks = value.header.song.tracks
        let position = TrackRecording.shared.recordingDisplayPosition
        selection.recordingHeaders = takes.compactMap { id, take in
            guard let reservation = RecordingLaneLayout.shared.items[id],
                  let index = tracks.firstIndex(where: { $0.id == reservation.track }) else { return nil }
            let count = RecordingLaneLayout.shared.count(for: reservation.track, existing: value.rows.lanes[index].count)
            let laneHeight = value.rows.audioHeights[index] / CGFloat(count)
            let duration = take.displayDuration(at: position)
            guard duration > 0 else { return nil }
            let rect = CGRect(x: take.start * pixelsPerSecond,
                y: value.rulerHeight + value.rows.offsets[index] + CGFloat(reservation.clip.recordingLane ?? 0) * laneHeight + 3,
                width: duration * pixelsPerSecond, height: laneHeight - 6)
            return GridSelectionItem(id: id, rect: rect, editable: false, resizable: false,
                movable: false, contextActions: false, name: reservation.clip.name)
        }
    }
    func makeMount(_ kind: NativeTimelineBaseMountView.Kind) -> NativeTimelineBaseMountView {
        let mount = NativeTimelineBaseMountView()
        mount.controller = self
        switch kind {
        case .background:
            backgroundMount = mount
            mount.addSubview(backdrop); mount.addSubview(backdrop.foregroundInk); mount.addSubview(audioBody); mount.addSubview(wheel); mount.addSubview(documentSize)
        case .ruler:
            rulerMount = mount
            mount.addSubview(ruler); mount.addSubview(rulerInput); mount.addSubview(header); mount.addSubview(tempoEnvelope)
            updateHeaderInteraction()
        case .foreground:
            foregroundMount = mount
            mount.addSubview(selectionPin); mount.addSubview(automationLanes); mount.addSubview(needlePin)
        }
        return mount
    }
    func configure(_ value: NativeTimelineBaseConfiguration, style: NativeTimelineBaseStyle, state: TimelineZoomState) {
        configuring = true
        defer { configuring = false }
        let previous = configuration
        let bodyChanged = audioBody.configure(value.audioBody)
        let headerChanged = header.configure(value.header)
        let drawingChanged = previous.map {
            $0.extent != value.extent || $0.contentHeight != value.contentHeight || $0.layoutWidth != value.layoutWidth ||
            $0.rulerHeight != value.rulerHeight || $0.headerBands != value.headerBands || $0.rows != value.rows ||
            $0.sections != value.sections || $0.divisions != value.divisions
        } ?? true
        let envelopeChanged = value.tempoEnvelopeSong != nil &&
            (previous?.tempoEnvelopeSong?.markers != value.tempoEnvelopeSong?.markers ||
             previous?.interactionBlocked != value.interactionBlocked)
        if drawingChanged || bodyChanged || headerChanged || self.style != style || envelopeChanged { revision &+= 1 }
        configuration = value; self.style = style
        if previous?.show !== value.show || trackSelectionSubscription == nil {
            trackSelectionSubscription = value.show.mixerTrackSelectionChanges.removeDuplicates().sink { [weak self] ids in
                guard let self else { return }
                self.highlightedTracks = ids
                if let tile = self.lastBackdropProjection?.viewport {
                    self.backdrop.updateBands(self.selectionBands(in: tile), tile: tile)
                }
            }
            rowRevealSubscription = value.show.trackRevealChanges.dropFirst().sink { [weak self] request in
                self?.revealTrack(request)
            }
            focusSubscription = value.show.$regionFocusRequest.dropFirst().sink { [weak self] request in
                self?.revealTimelineFocus(request)
            }
        }
        updateHeaderInteraction()
        documentSize.hostedProjectionDidLayout = { [weak self] in self?.commitHostedProjection() ?? true }
        let automationChanged = previous.map {
            $0.show !== value.show || $0.rulerHeight != value.rulerHeight || $0.rows != value.rows ||
                $0.header.song.tracks != value.header.song.tracks
        } ?? true
        if automationChanged {
            let automationEntries = value.header.song.tracks.enumerated().flatMap { index, track -> [AutomationLaneView.Entry] in
                let top = value.rulerHeight + value.rows.offsets[index] + value.rows.audioHeights[index]
                let height = value.rows.envelopeHeights[index]
                return (track.automation?.visibleEnvelopes ?? []).enumerated().map { lane, envelope in
                    .init(track: track.id, envelope: envelope, y: top + CGFloat(lane) * height, height: height)
                }
            }
            automationLanes.configure(show: value.show, entries: automationEntries, minimumY: value.rulerHeight)
        }
        selection.extraBodyHit = { [weak self] point in self?.automationLanes.hit(atWindowPoint: point) }
        zoom = state.value; pixelsPerSecond = zoom * 10
        value.input.projected(pixelsPerSecond: pixelsPerSecond, itemGuide: value.itemGuide(pixelsPerSecond)).apply(to: selection)
        wheel.horizontalOffsetChanged = value.horizontalOffsetChanged
        wheel.verticalOffsetChanged = value.verticalOffsetChanged
        wheel.interactionBlocked = value.interactionBlocked
        // Cursor navigation updates input/needles without rebuilding static
        // grid tiles, ticks and item geometry while arming/cancelling a section.
        wheel.position = value.livePosition()
        wheel.livePosition = value.livePosition
        wheel.modelUnitWidth = value.extent * 10
        wheel.changeSelectedHeight = { [weak self] factor in self?.configuration?.changeSelectedHeight(factor) ?? false }
        wheel.changeTrackHeight = { [weak self] factor, smooth in
            var transaction = Transaction(animation: nil); transaction.disablesAnimations = true
            withTransaction(transaction) { self?.configuration?.changeTrackHeight(factor, smooth) }
        }
        wheel.changeZoom = { [weak self, weak state] next, offset in
            guard let self, let state else { return }
            // Keep the native scroll origin, retained layers and Metal
            // presentation inside one commit, including the coordinate plane
            // updated after the published scale's subscribers run.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            var transaction = Transaction(animation: nil); transaction.disablesAnimations = true
            withTransaction(transaction) {
                self.configuration?.horizontalOffsetChanged(floor(offset / 512) * 512)
                state.value = next
                // A hosted item or expanding plane can leave the native
                // anchor waiting. Finish that layout before exposing the
                // new Metal scale at the preceding scroll position.
                (self.horizontal?.superview as? GridNativeScrollView)?.finishZoomLayoutIfNeeded()
            }
        }
        rulerInput.markerCursor = { MarkerEditClickView.cursor(for: $0) }
        rulerInput.selectTime = value.selectTime
        rulerInput.selectedTime = value.selectedTime; rulerInput.resizeTime = value.resizeTime
        rulerInput.openSelectionMenu = { [detect = value.detectSelectionBPM] view, point in
            let action = TrackMenuAction(detect)
            let menu = NSMenu()
            menu.addItem(withTitle: JarasLocalization.string("Bpm detect"),
                         action: #selector(TrackMenuAction.invoke), keyEquivalent: "").target = action
            withExtendedLifetime(action) { _ = menu.popUp(positioning: nil, at: point, in: view) }
        }
        rulerInput.seek = value.rulerSeek
        rulerInput.seekOnPress = { [weak show = value.show] in show?.isPlaying == false }
        needles.configure(show: value.show, size: CGSize(width: value.extent * pixelsPerSecond, height: value.contentHeight),
            rulerHeight: value.headerBands.rulerBottom, verticalOffset: 0, extent: value.extent,
            seek: value.needleSeek, marker: value.marker)
        if zoomState !== state {
            zoomSubscription = nil; zoomState = state
            zoomSubscription = state.$value.removeDuplicates().sink { [weak self] next in
                // @Published emits before its stored property changes.
                self?.project(zoom: next)
            }
        } else { project(zoom: state.value) }
        observeScroll()
        revealTrack(value.show.trackSelectionRequest)
        revealTimelineFocus(value.show.regionFocusRequest)
    }
    private func revealTimelineFocus(_ request: UUID) {
        guard let value = configuration, let song = value.show.current, song.id == value.header.song.id else { return }
        let show = value.show
        let cursor = show.navigationFocusPosition ?? (show.snapshot.transport.subPlay.playing ? nil :
            (show.restoredCursorPosition ?? show.focusedRegion.flatMap { show.playlistRegion($0)?.startTime }))
        wheel.focus(request: request, x: cursor.map { $0 * pixelsPerSecond })
    }
    private func revealTrack(_ request: ShowController.TrackSelectionRequest?) {
        guard let scroll = vertical?.superview as? GridNativeScrollView else { return }
        guard let request else { scroll.revealRow(nil); return }
        guard let value = configuration,
              let index = value.header.song.tracks.firstIndex(where: { $0.id == request.track }) else { return }
        scroll.revealRow(GridRowReveal(id: request.id, offset: value.rows.offsets[index],
            height: value.rows.heights[index], headerHeight: value.rulerHeight))
    }
    private func selectionBands(in tile: CGRect) -> [TimelineNativeGridBand] {
        guard let value = configuration, let style, !highlightedTracks.isEmpty else { return [] }
        return value.header.song.tracks.enumerated().compactMap { index, track in
            guard highlightedTracks.contains(track.id) else { return nil }
            let rect = CGRect(x: tile.minX, y: value.rulerHeight + value.rows.offsets[index],
                width: tile.width, height: value.rows.heights[index])
            return rect.intersects(tile) ? TimelineNativeGridBand(rect: rect, color: style.selection) : nil
        }
    }
    private func updateHeaderInteraction() {
        guard let configuration, let rulerMount else { return }
        rulerMount.headerInteractionHeight = configuration.headerBands.regionLaneHeight
        rulerMount.headerInteraction = { [weak show = configuration.show] in show?.pauseTimelineFollow() }
        rulerMount.regionSelectionInteraction = { [weak self, weak show = configuration.show] point in
            guard let self, let show, !show.selectedTimelineRegions.isEmpty,
                  !self.header.regionTargetContains(windowPoint: point) else { return }
            show.clearTimelineRegionSelection()
        }
    }
    func setToolbarZoom(_ zoom: Double) {
        guard let configuration, let clip = horizontal, let grid = clip.superview as? GridNativeScrollView,
              let state = zoomState, zoom != state.value, zoom.isFinite else { return }
        let minimum = TimelineZoomLimits.minimumZoom(viewportWidth: clip.bounds.width)
        let next = min(TimelineZoomLimits.maximum, max(minimum, zoom))
        let width = configuration.extent * 10 * next
        let fraction = configuration.livePosition()
        let screenX = clip.bounds.width / 2
        let firstOffset = clip.documentRect.minX
        let offset = min(max(firstOffset, fraction * width - screenX), max(firstOffset, width - clip.bounds.width))
        grid.prioritizeZoom()
        grid.zoomAnchor = (fraction, screenX, CGFloat(width))
        wheel.changeZoom?(next, offset)
        TimelineViewportPreferences.saveZoom(next)
    }
    func observeScroll() {
        // Representable updates and native mount/layout callbacks arrive here.
        // Their graph is still being evaluated, so publish gate changes later.
        let wasConfiguring = configuring
        configuring = true
        defer { configuring = wasConfiguring }
        guard let mount = backgroundMount else { return }
        var scrolls: [NSScrollView] = [], ancestor = mount.superview
        while let view = ancestor {
            if let scroll = view as? NSScrollView { scrolls.append(scroll) }
            ancestor = view.superview
        }
        let nextHorizontal = scrolls.first?.contentView
        let nextVertical = scrolls.count > 1 ? scrolls.last?.contentView : nil
        if horizontal !== nextHorizontal || vertical !== nextVertical {
            for observer in scrollObservers { NotificationCenter.default.removeObserver(observer) }
            scrollObservers.removeAll()
            horizontal = nextHorizontal; vertical = nextVertical
            for clip in [nextHorizontal, nextVertical].compactMap({ $0 }) {
                clip.postsBoundsChangedNotifications = true
                scrollObservers.append(NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        // Bounds may be delivered from NSScrollView.tile while
                        // hosting lays out. User scrolls already prepare the gate.
                        let wasConfiguring = self.configuring
                        self.configuring = true
                        defer { self.configuring = wasConfiguring }
                        if let x = self.preparedHorizontalOffset, abs((self.horizontal?.bounds.minX ?? 0) - x) < 0.001 {
                            self.preparedHorizontalOffset = nil
                        }
                        if let y = self.preparedVerticalOffset, abs((self.vertical?.bounds.minY ?? 0) - y) < 0.001 {
                            self.preparedVerticalOffset = nil
                        }
                        self.project(zoom: self.zoom)
                    }
                })
            }
        }
        for scroll in scrolls.compactMap({ $0 as? GridNativeScrollView }) {
            scroll.manualNavigation = { [weak self] in self?.configuration?.show.pauseTimelineFollow(resumingAfter: 5) }
        }
        wheel.observeHorizontalScroll(); wheel.observeVerticalScroll()
        (horizontal?.superview as? GridNativeScrollView)?.prepareHostedHorizontalScroll = { [weak self] x in
            self?.prepareHostedViewport(x: x) ?? false
        }
        (horizontal?.superview as? GridNativeScrollView)?.requiresHostedHorizontalLayout = { [weak self] in
            guard let self, let value = self.configuration else { return true }
            return self.requiresHostedProjection(width: value.extent * self.pixelsPerSecond)
        }
        (vertical?.superview as? GridNativeScrollView)?.prepareHostedVerticalScroll = { [weak self] y in
            self?.prepareHostedViewport(y: y) ?? false
        }
        selectionPin.observeScroll(); needlePin.observeScroll(); selection.observeHeaderScroll()
        project(zoom: zoom)
    }
    func detachIfUnused() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.backgroundMount?.window == nil, self.rulerMount?.window == nil, self.foregroundMount?.window == nil else { return }
            self.zoomSubscription = nil; self.zoomState = nil
            self.trackSelectionSubscription = nil; self.rowRevealSubscription = nil; self.focusSubscription = nil
            self.highlightedTracks = []
            self.configuration = nil; self.style = nil
            self.selection.recordingHeaders = []
            self.rulerMount?.headerInteraction = nil
            self.rulerMount?.regionSelectionInteraction = nil
            self.documentSize.hostedProjectionDidLayout = nil
            (self.horizontal?.superview as? GridNativeScrollView)?.prepareHostedHorizontalScroll = nil
            (self.vertical?.superview as? GridNativeScrollView)?.prepareHostedVerticalScroll = nil
            self.preparedHorizontalOffset = nil; self.preparedVerticalOffset = nil
            self.audioBody.configure(nil)
            self.header.configure(nil)
            self.wheel.horizontalOffsetChanged = nil; self.wheel.verticalOffsetChanged = nil
            self.wheel.extend = nil; self.wheel.livePosition = nil; self.wheel.changeTrackHeight = nil; self.wheel.changeSelectedHeight = nil; self.wheel.changeZoom = nil
            self.rulerInput.extend = nil; self.rulerInput.seek = nil; self.rulerInput.selectTime = nil
            self.rulerInput.selectedTime = nil; self.rulerInput.resizeTime = nil
            self.rulerInput.openSelectionMenu = nil
            GridSelectionInput(origin: .zero, headerHeight: 0, items: [], selected: [],
                selectionChanged: { _ in }, mute: { _ in }, move: { _, _, _, _ in }, seek: { _, _ in }, createRegion: { _ in }).apply(to: self.selection)
            self.needles.stop()
            for observer in self.scrollObservers { NotificationCenter.default.removeObserver(observer) }
            self.scrollObservers.removeAll(); self.horizontal = nil; self.vertical = nil
        }
    }
    /// Runs before native scrolling exposes the destination. Keep these target
    /// origins through any hosting configure/layout that still sees old bounds.
    @discardableResult private func prepareHostedViewport(x: CGFloat? = nil, y: CGFloat? = nil) -> Bool {
        guard let value = configuration else { return false }
        let oldX = preparedHorizontalOffset ?? horizontal?.bounds.minX ?? 0
        let oldY = preparedVerticalOffset ?? vertical?.bounds.minY ?? 0
        if let x { preparedHorizontalOffset = x; value.horizontalOffsetChanged(floor(max(0, x) / 512) * 512) }
        if let y { preparedVerticalOffset = y; value.verticalOffsetChanged(y) }
        let viewport = CGRect(x: preparedHorizontalOffset ?? oldX, y: preparedVerticalOffset ?? oldY,
            width: horizontal?.bounds.width ?? value.viewportSize.width, height: vertical?.bounds.height ?? value.viewportSize.height)
        automationLanes.project(viewport: viewport, scale: pixelsPerSecond)
        let changed = updateHostedItems(viewport: viewport, width: value.extent * pixelsPerSecond)
        if y != nil {
            // A native band can expire inside a hosted 512-point bucket.
            // Prepare its destination synchronously without forcing host layout.
            audioBody.project(viewport: viewport,
                documentSize: CGSize(width: value.extent * pixelsPerSecond, height: value.contentHeight),
                scale: pixelsPerSecond)
        }
        let bucketChanged = x.map { floor(max(0, $0) / 512) != floor(max(0, oldX) / 512) } ?? false
        return changed || bucketChanged
    }
    @discardableResult private func updateHostedItems(viewport: CGRect, width: CGFloat) -> Bool {
        guard let value = configuration else { return false }
        let active = value.hasHostedItems && (value.hostedItemCoverage?.containsItems(viewport: viewport,
            documentSize: CGSize(width: width, height: value.contentHeight), scale: pixelsPerSecond) ?? true)
        return value.hostedItemsGate.update(coverage: value.hostedItemCoverage, active: active, deferred: configuring)
    }
    private func requiresHostedProjection(width: CGFloat) -> Bool {
        guard let value = configuration else { return false }
        return value.hostedItemsGate.requiresHosted(coverage: value.hostedItemCoverage) ||
            value.hasHostedProjection() || width > value.layoutWidth
    }
    /// GridHostingView invokes this only after its complete SwiftUI graph has
    /// laid out. A stale layout cannot retire pixels or accept a newer anchor.
    private func commitHostedProjection() -> Bool {
        guard let value = configuration else { return true }
        let committed = value.hostedItemsGate.commitHostedProjection()
        documentSize.waitsForHostedProjection = requiresHostedProjection(width: value.extent * pixelsPerSecond)
        return committed
    }
    private func project(zoom: Double) {
        guard !updating, zoom.isFinite, zoom > 0, let value = configuration, let style else { return }
        updating = true
        defer { updating = false }
        if self.zoom != zoom { preparedHorizontalOffset = nil }
        self.zoom = zoom; pixelsPerSecond = zoom * 10
        let width = value.extent * pixelsPerSecond
        let nativeBounds = horizontal?.bounds ?? CGRect(origin: .zero, size: value.viewportSize)
        let firstOffset = horizontal?.documentRect.minX ?? 0
        var left = max(firstOffset, preparedHorizontalOffset ?? nativeBounds.minX)
        let scroll = horizontal?.superview as? GridNativeScrollView
        if let anchor = scroll?.zoomAnchor {
            left = min(max(firstOffset, CGFloat(anchor.fraction) * width - anchor.screenX), max(firstOffset, width - nativeBounds.width))
        }
        let verticalScroll = vertical?.superview as? GridNativeScrollView
        let heightAnchor = verticalScroll?.trackHeightAnchor(for: value.rows.baseHeight, documentHeight: value.contentHeight)
        let viewport = CGRect(x: left, y: max(0, heightAnchor ?? preparedVerticalOffset ?? vertical?.bounds.minY ?? 0),
            width: max(0, nativeBounds.width), height: vertical?.bounds.height ?? value.viewportSize.height)
        updateHostedItems(viewport: viewport, width: width)
        let projection = Projection(revision: revision, zoom: zoom, viewport: viewport)
        let previous = lastProjection
        guard previous != projection else { return }
        let geometryChanged = previous?.revision != revision || previous?.zoom != zoom ||
            previous?.viewport.size != viewport.size
        lastProjection = projection
        let disabled = CATransaction.disableActions()
        CATransaction.setDisableActions(true)
        defer { CATransaction.setDisableActions(disabled) }
        if geometryChanged {
            updateRecordingHeaders(LiveRecordingPreview.shared.takes)
            let fullFrame = CGRect(x: 0, y: 0, width: value.layoutWidth, height: value.contentHeight)
            if wheel.frame != fullFrame { wheel.frame = fullFrame }
            if selectionPin.frame != fullFrame { selectionPin.frame = fullFrame }
            if needlePin.frame != fullFrame { needlePin.frame = fullFrame }
            // Native sidebar resizing changes the clip before SwiftUI publishes
            // its saved width. Keep the input surface aligned with those live pixels.
            let selectionSize = CGSize(width: nativeBounds.width + selectionPin.horizontalTileStep, height: vertical?.bounds.height ?? value.viewportSize.height)
            if selection.frame.size != selectionSize { selection.setFrameSize(selectionSize) }
            value.input.applyProjection(to: selection, pixelsPerSecond: pixelsPerSecond, itemGuide: value.itemGuide(pixelsPerSecond))
            let needleSize = CGSize(width: width, height: value.contentHeight)
            if needles.frame.size != fullFrame.size { needles.setFrameSize(fullFrame.size) }
            needles.updateProjection(size: needleSize, rulerHeight: value.headerBands.rulerBottom, extent: value.extent)
            rulerInput.documentWidth = width
            let rulerFrame = CGRect(x: 0, y: value.headerBands.numberTop, width: fullFrame.width, height: barLaneHeight)
            if rulerInput.frame != rulerFrame { rulerInput.frame = rulerFrame }
            documentSize.documentSize = CGSize(width: width, height: value.contentHeight)
            documentSize.hostingWidth = max(width, value.layoutWidth)
            wheel.acceptRenderedZoom(zoom)
        }
        let waitsForHostedProjection = requiresHostedProjection(width: width)
        if geometryChanged || documentSize.waitsForHostedProjection != waitsForHostedProjection || scroll?.zoomAnchor != nil {
            documentSize.waitsForHostedProjection = waitsForHostedProjection
            documentSize.applyDocumentSize()
        }
        let documentSize = CGSize(width: width, height: value.contentHeight)
        var tile = TimelineCanvasCoverage.preparedRect(visibleRect: viewport, documentSize: documentSize)
        if let prepared = lastBackdropProjection, prepared.revision == revision, prepared.zoom == zoom,
           !geometryChanged, prepared.viewport.minX == tile.minX, prepared.viewport.width == tile.width,
           TimelineCanvasCoverage.containsVerticalViewport(prepared.viewport, viewport: viewport, documentHeight: documentSize.height) {
            // AppKit translates the prepared layers during scroll. Keep their
            // vector paths and backing stores until the visible band needs them.
            tile = prepared.viewport
        }
        let backdropProjection = Projection(revision: revision, zoom: zoom, viewport: tile)
        // Native scrolling translates the prepared tile. Rebuild its grid only
        // when coverage, scale or structural/style content actually changes.
        #if CATLIVE_RENDER_DIAGNOSTICS
        let bypassBackdrop = TimelineRenderDiagnosticBypass.contains("backdrop")
        #else
        let bypassBackdrop = false
        #endif
        if !bypassBackdrop, lastBackdropProjection != backdropProjection {
            lastBackdropProjection = backdropProjection
            if backdrop.frame != tile { backdrop.frame = tile }
            if backdrop.foregroundInk.frame != tile { backdrop.foregroundInk.frame = tile }
            let musical = TimelineTimeRuler.MusicalLabels(sections: value.sections)
            let marks = style.gridlines ? TimelineTimeRuler.ticks(in: value.sections,
                from: max(0, Double(tile.minX / pixelsPerSecond)), to: Double(tile.maxX / pixelsPerSecond),
                pixelsPerSecond: pixelsPerSecond, divisions: value.divisions, labels: false, musical: musical) : []
            backdrop.update(TimelineNativeGridBackdrop(viewport: tile, rulerHeight: value.rulerHeight, displayScale: style.displayScale,
                primary: marks.filter(\.drawsInGrid).map { $0.time * pixelsPerSecond },
                bands: selectionBands(in: tile), background: style.background, primaryColor: style.primary,
                horizontal: timelineTrackSeparators(in: tile.minY...tile.maxY, offsets: value.rows.offsets,
                    heights: value.rows.heights, top: value.rulerHeight), rowColor: style.row))
        }
        // The ruler is pinned while the prepared grid tile scrolls. Keep the
        // foreground ink below its live screen position, even within one tile.
        backdrop.foregroundInk.clipBelowRuler(documentY: viewport.minY + value.rulerHeight)
        let headerViewport = TimelineHeaderViewport.covering(offset: left, width: nativeBounds.width, height: value.rulerHeight)
        header.project(scale: pixelsPerSecond,
            viewport: CGRect(x: left, y: 0, width: nativeBounds.width, height: vertical?.bounds.height ?? value.viewportSize.height),
            layoutWidth: value.layoutWidth, displayScale: style.displayScale)
        let headerTile = TimelineCanvasCoverage.preparedRect(visibleRect: headerViewport, documentSize: CGSize(width: width, height: value.rulerHeight))
        let rulerProjection = Projection(revision: revision, zoom: zoom, viewport: headerTile)
        #if CATLIVE_RENDER_DIAGNOSTICS
        let bypassRuler = TimelineRenderDiagnosticBypass.contains("ruler")
        #else
        let bypassRuler = false
        #endif
        if !bypassRuler, lastRulerProjection != rulerProjection {
            lastRulerProjection = rulerProjection
            if ruler.frame != headerTile { ruler.frame = headerTile }
            let musical = TimelineTimeRuler.MusicalLabels(sections: value.sections)
            let ticks = TimelineTimeRuler.ticks(in: value.sections,
                from: max(0, Double((headerTile.minX - musical.spacing) / pixelsPerSecond)), to: Double(headerTile.maxX / pixelsPerSecond),
                pixelsPerSecond: pixelsPerSecond, divisions: value.divisions, musical: musical)
            ruler.update(TimelineNativeRuler(viewport: headerTile, displayScale: style.displayScale,
                barTop: value.headerBands.numberTop, numberLaneHeight: rulerNumberLaneHeight,
                ticks: ticks.map { .init(x: $0.time * pixelsPerSecond, primary: $0.drawsInGrid, text: $0.label) },
                rows: value.headerBands.separators,
                background: style.panel, lineColor: style.headerLine,
                gridColor: style.primary, showsGrid: style.gridlines && value.divisions != 0))
        }
        if let song = value.tempoEnvelopeSong, value.headerBands.tempoEnvelopeHeight > 0 {
            let envelopeTile = CGRect(x: headerViewport.minX, y: value.headerBands.rulerBottom,
                width: min(headerViewport.width, max(0, width - headerViewport.minX)),
                height: value.headerBands.tempoEnvelopeHeight)
            let envelopeProjection = Projection(revision: revision, zoom: zoom, viewport: envelopeTile)
            if lastEnvelopeProjection != envelopeProjection {
                lastEnvelopeProjection = envelopeProjection
                tempoEnvelope.frame = envelopeTile
                let session = value.show.projectSessionID
                tempoEnvelope.update(DesktopTempoEnvelope(song: song, sections: value.sections,
                    scale: pixelsPerSecond, offset: envelopeTile.minX, extent: value.extent,
                    movementLocked: value.header.movementLocked, inputBlocked: value.interactionBlocked,
                    insert: { [weak show = value.show] position in
                        guard let show, show.projectSessionID == session, show.current?.id == song.id else { return }
                        show.insertTempoEnvelopePoint(at: position)
                    }, edit: { [weak show = value.show] marker in
                        guard let show, show.projectSessionID == session, show.current?.id == song.id else { return }
                        show.setMarker(marker)
                    }))
            }
            tempoEnvelope.isHidden = envelopeTile.isEmpty
        } else if lastEnvelopeProjection != nil {
            lastEnvelopeProjection = nil
            tempoEnvelope.isHidden = true
        }
        audioBody.project(viewport: viewport, documentSize: CGSize(width: width, height: value.contentHeight), scale: pixelsPerSecond)
        automationLanes.project(viewport: viewport, scale: pixelsPerSecond)
        // Expose the destination only after all native layers describe the new
        // track heights. Preflighting the old rows at that origin flashed
        // stale item bodies under the newly laid out headers.
        if heightAnchor != nil { verticalScroll?.commitTrackHeightAnchor() }
        selectionPin.observeScroll(); needlePin.observeScroll()
        // Fully native content has finished this scale in the same transaction.
        // Mixed Canvas bodies and hosted headers still wait for hosting layout.
        if !waitsForHostedProjection { scroll?.applyZoomAnchor() }
    }
    deinit { for observer in scrollObservers { NotificationCenter.default.removeObserver(observer) } }
}
#endif

#if os(macOS)
/// Moving needles update Core Animation layers without invalidating the hosted
/// track/item tree. Transport samples and their epochs stay paired between ticks.
private final class NativeTimelineNeedlesView: NSView {
    private final class Needle {
        struct Appearance: Equatable {
            let color: Int
            let top: CGFloat, tip: CGFloat, height: CGFloat, trailWidth: CGFloat
            let glowing: Bool, merged: Bool, playback: Bool
        }
        var appearance: Appearance?
        let root = CALayer(), line = CAShapeLayer(), head = CAShapeLayer(), trail = CAGradientLayer()
        init() {
            root.addSublayer(trail); root.addSublayer(line); root.addSublayer(head)
            // Disable implicit animations on these layers once. Opening and
            // committing a transaction for each needle frame flushes the window.
            let keys = ["position", "bounds", "hidden", "opacity", "path", "fillColor", "strokeColor", "lineDashPattern",
                        "lineCap", "lineWidth", "shadowColor", "shadowOpacity", "shadowRadius", "shadowOffset", "colors", "locations"]
            for layer in [root, line, head, trail] {
                layer.actions = Dictionary(uniqueKeysWithValues: keys.map { ($0, NSNull()) })
            }
            line.fillColor = nil; line.lineWidth = 1.5
            trail.startPoint = CGPoint(x: 0, y: 0.5); trail.endPoint = CGPoint(x: 1, y: 0.5)
        }
    }
    private let edit = Needle(), main = Needle(), sub = Needle()
    private let follow = TimelinePlaybackFollowView()
    private weak var show: ShowController?
    private var subscriptions: [AnyCancellable] = []
    private var timer: Timer?
    private var pendingSample = false
    private var pendingImmediatePaint = false
    private var transport: TransportState?
    private var sampledAt = 0.0, duration = 0.0, extent = 1.0
    private var boundary: Double?
    private var songID: UUID?
    private var subVisible = false
    private var queuedStart: Double?
    private var size = CGSize.zero
    private var rulerHeight: CGFloat = 0, verticalOffset: CGFloat = 0
    private var editX: CGFloat = 0, subX: CGFloat = 0
    private var dragging: Bool?
    private var seek: (Double, Bool) -> Void = { _, _ in }
    private var marker: (Bool) -> Void = { _ in }
    private var colors: [Int] = [TimelineAppearanceDefaults.playCursor, TimelineAppearanceDefaults.editCursor, TimelineAppearanceDefaults.subPlayCursor]
    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }
    override var fittingSize: NSSize { size }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        for needle in [edit, main, sub] { layer?.addSublayer(needle.root) }
        addSubview(follow)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func configure(show: ShowController, size: CGSize, rulerHeight: CGFloat, verticalOffset: CGFloat,
                   extent: Double,
                   seek: @escaping (Double, Bool) -> Void, marker: @escaping (Bool) -> Void) {
        let resized = self.size != size
        self.size = size; self.rulerHeight = rulerHeight; self.verticalOffset = verticalOffset; self.extent = extent
        if resized {
            // AppKitPlatformViewHost caches the representable's fitting size.
            // Without invalidation it keeps the old wide view centered inside
            // a zoomed-out document, moving every needle outside the viewport.
            invalidateIntrinsicContentSize()
        }
        self.seek = seek; self.marker = marker
        if self.show !== show {
            subscriptions.removeAll(); self.show = show
            subscriptions.append(show.$snapshot.sink { [weak self, weak show] snapshot in
                guard let self else { return }
                // An explicit edit move already has its final time. Position its
                // retained layer during the click, before the deferred UI and audio work.
                if let previous = self.transport, previous.songId == snapshot.transport.songId,
                   let position = snapshot.transport.editPosition, previous.editPosition != position, self.size.width > 0 {
                    self.editX = self.x(position)
                    self.edit.root.position.x = self.editX
                }
                // @Published calls this while the controller's tick flag is
                // still set. Commands and engine state transitions keep their
                // immediate presentation; routine samples join the 60 Hz clock.
                self.scheduleSample(immediate: show?.timelinePlaybackIsPublishingTick != true ||
                    self.requiresImmediateSample(snapshot.transport))
            })
            subscriptions.append(show.$timelineFollowPaused.removeDuplicates().sink { [weak self] paused in
                guard let self else { return }
                if paused {
                    // Cancel an already queued scroll before the next display
                    // frame, so a header click cannot leave one last advance.
                    self.follow.update(position: nil, pixelsPerSecond: self.size.width / max(1, self.extent),
                        contentWidth: self.size.width, source: "")
                } else { self.scheduleSample() }
            })
            for (index, pair) in [("jaras.timeline.playCursor", TimelineAppearanceDefaults.playCursor),
                                  ("jaras.timeline.editCursor", TimelineAppearanceDefaults.editCursor)].enumerated() {
                subscriptions.append(AppearanceColor.shared(pair.0, default: pair.1).$value.sink { [weak self] value in
                    self?.colors[index] = value
                    self?.paint()
                })
            }
        }
        sample(); paint()
    }
    func updateProjection(size: CGSize, rulerHeight: CGFloat, extent: Double) {
        // Scrolling keeps this geometry unchanged. Repainting here would feed
        // the follow scroll back into another paint between transport ticks.
        guard self.size != size || self.rulerHeight != rulerHeight || self.extent != extent else { return }
        self.size = size; self.rulerHeight = rulerHeight; self.extent = extent
        paint()
    }
    private func requiresImmediateSample(_ next: TransportState) -> Bool {
        guard let previous = transport else { return true }
        return previous.playing != next.playing || previous.paused != next.paused ||
            previous.songId != next.songId || previous.editPosition != next.editPosition ||
            previous.subPlay.playing != next.subPlay.playing || previous.subPlayPromotion != next.subPlayPromotion ||
            previous.sectionJumpSerial != next.sectionJumpSerial || previous.regionId != next.regionId ||
            previous.queuedRegionId != next.queuedRegionId ||
            previous.loop != next.loop || previous.ignoreNextEnd != next.ignoreNextEnd ||
            previous.multiLoop?.id != next.multiLoop?.id || previous.multiLoop?.start != next.multiLoop?.start ||
            previous.multiLoop?.end != next.multiLoop?.end || previous.multiLoop?.released != next.multiLoop?.released ||
            next.position < previous.position || next.subPlay.position < previous.subPlay.position
    }
    private func scheduleSample(immediate: Bool = true) {
        pendingImmediatePaint = pendingImmediatePaint || immediate || timer == nil
        guard !pendingSample else { return }
        pendingSample = true
        // @Published emits before its storage changes. Read the completed
        // snapshot after publication, and never reset an older sample's epoch.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.pendingSample else { return }
            let immediate = self.pendingImmediatePaint
            self.pendingSample = false; self.pendingImmediatePaint = false
            guard self.show != nil else { return }
            self.sample()
            // Sampling keeps the latest transport/epoch pair ready. Painting
            // ordinary 30 Hz samples here would add a second stream of frames
            // between the existing 60 Hz timer's interpolated presentations.
            if immediate || self.timer == nil { self.paint() }
        }
    }
    private func sample() {
        guard let show else { return }
        transport = show.timelinePlaybackTransport; sampledAt = show.timelinePlaybackSampleTime
        let song = show.current
        songID = song?.id; duration = song?.duration ?? 0; subVisible = show.subCursorVisible
        queuedStart = transport?.queuedRegionId.flatMap { id in song?.parts.first { $0.id == id }?.startTime }
        let region = song?.parts.first { $0.id == transport?.regionId }
        boundary = transport?.ignoreNextEnd ?? region?.parentRegionID.flatMap { id in song?.parts.first { $0.id == id }?.endTime } ?? region?.endTime
        manageTimer()
    }
    private func manageTimer() {
        let active = window != nil && (transport?.playing == true || transport?.subPlay.playing == true || subVisible)
        if !active { timer?.invalidate(); timer = nil; return }
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.paint(onDisplayTick: true) }
        }
        self.timer = timer; RunLoop.main.add(timer, forMode: .common)
    }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); sample(); manageTimer(); paint() }
    func stop() {
        timer?.invalidate(); timer = nil; subscriptions.removeAll(); show = nil
        follow.update(position: nil, pixelsPerSecond: 0, contentWidth: 0, source: "")
        pendingSample = false; pendingImmediatePaint = false
        seek = { _, _ in }; marker = { _ in }
    }
    deinit { timer?.invalidate() }
    private func ink(_ value: Int) -> CGColor {
        CGColor(srgbRed: CGFloat((value >> 16) & 255) / 255, green: CGFloat((value >> 8) & 255) / 255,
            blue: CGFloat(value & 255) / 255, alpha: 1)
    }
    private func x(_ position: Double) -> CGFloat { min(max(0, size.width - 1), max(0, size.width * position / max(1, extent))) }
    private func paint(onDisplayTick: Bool = false) {
        guard let transport, size.width > 0, size.height > 0 else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let playback = TimelinePlaybackPresentation(transport: transport, elapsed: max(0, now - sampledAt),
            songDuration: duration, mainBoundary: boundary,
            audibleMainPosition: transport.playing ? show?.audioPresentationPosition(0, now) : nil,
            audibleSubPosition: transport.subPlay.playing ? show?.audioPresentationPosition(1, now) : nil)
        follow.update(position: show?.timelineFollowPaused == true || !UserDefaults.standard.bool(forKey: "jaras.timeline.continuousScroll") ? nil : playback.followPosition,
            pixelsPerSecond: size.width / max(1, extent), contentWidth: size.width,
            source: "\(songID?.uuidString ?? "")-\(playback.followSource == .sub ? "sub" : "main")", onDisplayTick: onDisplayTick)
        editX = x(transport.editPosition ?? transport.position)
        subX = x(transport.subPlay.playing ? playback.subPosition : queuedStart ?? playback.subPosition)
        let merged = subVisible && abs(editX - subX) < 0.5
        let blended = [0, 8, 16].reduce(0) { $0 | (((((colors[1] >> $1) & 255) + ((colors[2] >> $1) & 255)) / 2) << $1) }
        draw(edit, x: editX, color: merged ? blended : colors[1], playback: false,
            glowing: dragging == false || (merged && dragging == true), merged: merged)
        main.root.isHidden = !transport.playing && transport.paused != true
        if !main.root.isHidden { draw(main, x: x(playback.mainPosition), color: colors[0], playback: true, glowing: transport.playing) }
        sub.root.isHidden = !subVisible || merged
        if !sub.root.isHidden {
            draw(sub, x: subX, color: colors[2], playback: false, glowing: transport.subPlay.playing || dragging == true)
            sub.root.opacity = now.truncatingRemainder(dividingBy: 0.9) < 0.45 ? 1 : 0.3
        }
    }
    private func draw(_ needle: Needle, x: CGFloat, color value: Int, playback: Bool, glowing: Bool, merged: Bool = false) {
        let tip = rulerHeight + verticalOffset
        let top = tip - rulerTickLaneHeight
        // Playback changes only position. Setting frame also asks Core Animation
        // to set unchanged bounds on every tick; resize the shape only as needed.
        let bounds = CGRect(x: 0, y: 0, width: 28, height: size.height)
        if needle.root.bounds != bounds { needle.root.bounds = bounds }
        let position = CGPoint(x: x, y: size.height / 2)
        if needle.root.position != position { needle.root.position = position }
        let appearance = Needle.Appearance(color: value, top: top, tip: tip, height: size.height,
            trailWidth: min(x, 38), glowing: glowing, merged: merged, playback: playback)
        guard needle.appearance != appearance else { return }
        needle.appearance = appearance
        // Shape paths alone do not establish layer bounds. Give both shapes
        // explicit geometry so the compositor cannot cull them at distant zoom.
        needle.line.frame = needle.root.bounds; needle.head.frame = needle.root.bounds
        let color = ink(value)
        let path = CGMutablePath(); path.move(to: CGPoint(x: 14, y: tip)); path.addLine(to: CGPoint(x: 14, y: max(tip, size.height)))
        needle.line.path = path; needle.line.strokeColor = color
        needle.line.shadowPath = path.copy(strokingWithWidth: 1.5, lineCap: .butt, lineJoin: .miter, miterLimit: 10)
        needle.line.lineDashPattern = merged ? [1, 3] : nil
        needle.line.lineCap = merged ? .round : .butt
        needle.line.shadowColor = color; needle.line.shadowOpacity = glowing ? 1 : 0.55
        needle.line.shadowRadius = glowing ? 8 : 3; needle.line.shadowOffset = .zero
        let head = TimelineNeedleHead.path(centerX: 14, top: top, tip: tip)
        needle.head.path = head; needle.head.shadowPath = head; needle.head.fillColor = merged ? color.copy(alpha: 0.18) : color
        needle.head.strokeColor = merged ? color : nil; needle.head.lineDashPattern = merged ? [1, 2] : nil; needle.head.lineWidth = 1.5
        needle.head.shadowColor = color; needle.head.shadowOpacity = playback && glowing ? 0.9 : 0
        needle.head.shadowRadius = 4; needle.head.shadowOffset = .zero
        needle.trail.isHidden = !glowing
        needle.trail.frame = CGRect(x: 14 - min(x, 38), y: tip, width: min(x, 38), height: max(0, size.height - tip))
        needle.trail.colors = [color.copy(alpha: 0)!, color.copy(alpha: 0.08)!, color.copy(alpha: 0.42)!]
        needle.trail.locations = [0, 0.5, 1]
    }
    private func target(at point: CGPoint) -> Bool? {
        let rulerBottom = rulerHeight + verticalOffset
        guard point.y >= rulerBottom - rulerTickLaneHeight && point.y < rulerBottom else { return nil }
        if subVisible && abs(point.x - subX) <= 14 { return true }
        return abs(point.x - editX) <= 14 && !TimelineEditPreferences.enabled(TimelineEditPreferences.desktop) ? false : nil
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        if let event = NSApp.currentEvent,
           event.type == .rightMouseDown || event.type == .rightMouseDragged || event.type == .rightMouseUp ||
           (event.type == .leftMouseDown && event.modifierFlags.contains(.control)) { return nil }
        guard let window, !NativeTimelineInputGate.shared.isBlocked(window), window.attachedSheet == nil,
              target(at: convert(point, from: superview)) != nil else { return nil }
        return self
    }
    override func mouseDown(with event: NSEvent) {
        dragging = target(at: convert(event.locationInWindow, from: nil))
        move(event)
    }
    override func mouseDragged(with event: NSEvent) { move(event) }
    override func mouseUp(with event: NSEvent) { dragging = nil; sample(); paint() }
    private func move(_ event: NSEvent) {
        guard let dragging else { return }
        if !dragging && TimelineEditPreferences.enabled(TimelineEditPreferences.desktop) {
            self.dragging = nil; return
        }
        let position = min(max(0, convert(event.locationInWindow, from: nil).x / max(1, size.width)), 1) * extent
        seek(position, dragging); sample(); paint()
    }

}
#endif

struct TimelineCursorAppearance<Content: View>: View {
    @ObservedObject private var play = AppearanceColor.shared("jaras.timeline.playCursor", default: TimelineAppearanceDefaults.playCursor)
    @ObservedObject private var edit = AppearanceColor.shared("jaras.timeline.editCursor", default: TimelineAppearanceDefaults.editCursor)
    let playback: Bool
    let secondary: Bool
    let merged: Bool
    @ViewBuilder let content: (Color) -> Content
    var body: some View {
        let blended = [0,8,16].reduce(0) { result, shift in
            result | (((((edit.value >> shift) & 255) + ((TimelineAppearanceDefaults.subPlayCursor >> shift) & 255)) / 2) << shift)
        }
        content(Color(hex: UInt32(merged ? blended : playback ? play.value : secondary ? TimelineAppearanceDefaults.subPlayCursor : edit.value)))
    }
}
/// Transport ticks repaint needles, not the imported project's track and item tree.
struct TimelinePlaybackLayer<Content: View>: View {
    @ObservedObject var show: ShowController
    var minimumInterval = 1.0 / 60.0
    @ViewBuilder let content: (TimelinePlaybackPresentation) -> Content
    var body: some View {
        let transport = show.timelinePlaybackTransport
        let song = show.current
        let region = song?.parts.first { $0.id == transport.regionId }
        let regionEnd = region?.parentRegionID.flatMap { id in song?.parts.first { $0.id == id }?.endTime } ?? region?.endTime
        let boundary = transport.ignoreNextEnd ?? regionEnd
        #if os(macOS)
        // Keep position and sampling time together. A later engine tick must
        // not reset elapsed time under this still-visible transport snapshot.
        let sampledAt = show.timelinePlaybackSampleTime
        // Only the small needle layer runs at display cadence. Track layout,
        // waveform data and the audio engine retain their existing update rates.
        TimelineView(.animation(minimumInterval: minimumInterval, paused: !show.isPlaying)) { _ in
            let now = ProcessInfo.processInfo.systemUptime
            content(TimelinePlaybackPresentation(transport: transport, elapsed: max(0, now - sampledAt),
                songDuration: song?.duration ?? 0, mainBoundary: boundary,
                audibleMainPosition: transport.playing ? show.audioPresentationPosition(0, now) : nil,
                audibleSubPosition: transport.subPlay.playing ? show.audioPresentationPosition(1, now) : nil))
        }
        .transaction { $0.animation = nil; $0.disablesAnimations = true }
        #else
        content(TimelinePlaybackPresentation(transport: transport, elapsed: 0,
            songDuration: song?.duration ?? 0, mainBoundary: boundary))
        #endif
    }
}
/// Scrolling updates the small pinned layer independently of track/item layout.
private struct TimelineAreaOverlay: View {
    @ObservedObject private var selection = TimelineAreaSelection.shared
    let song: UUID
    let scale: Double
    let height: CGFloat
    let rulerHeight: CGFloat
    var body: some View {
        if let range = selection.range, range.song == song {
            let width = (range.end - range.start) * scale
            let top = rulerHeight - rulerNumberLaneHeight
            let bandHeight = max(0, height - top)
            ZStack(alignment: .topLeading) {
                Rectangle().fill(Color.white.opacity(0.12))
                Path { path in
                    path.move(to: .zero); path.addLine(to: CGPoint(x: 0, y: bandHeight))
                    path.move(to: CGPoint(x: width, y: 0)); path.addLine(to: CGPoint(x: width, y: bandHeight))
                    path.move(to: CGPoint(x: 0, y: 10)); path.addLine(to: CGPoint(x: width, y: 10))
                    let head = min(12, width / 2)
                    path.move(to: .zero); path.addLine(to: CGPoint(x: head, y: 0)); path.addLine(to: CGPoint(x: 0, y: 12)); path.closeSubpath()
                    path.move(to: CGPoint(x: width, y: 0)); path.addLine(to: CGPoint(x: width - head, y: 0)); path.addLine(to: CGPoint(x: width, y: 12)); path.closeSubpath()
                }.stroke(JarasTheme.yellow, lineWidth: 1)
            }.frame(width: width, height: bandHeight)
                .offset(x: range.start * scale, y: top).allowsHitTesting(false)
        }
    }
}


private final class TimelineScrollPosition: ObservableObject {
    @Published var offset: CGFloat = 0
}
private final class TimelineVerticalScroll {
    let pinned = TimelineScrollPosition()
    let tiles = TimelineScrollPosition()
    #if os(macOS)
    // Switching the data source keeps the NSViewRepresentable at the same
    // position in the view tree when a height change starts recycling rows.
    let stationaryMixerTiles = TimelineScrollPosition()
    #endif
    private(set) var offset: CGFloat = 0
    func update(_ offset: CGFloat) {
        self.offset = max(0, offset)
        #if !os(macOS)
        if abs(pinned.offset - offset) > 0.1 { pinned.offset = offset }
        #endif
        // Canvas tiles already overscan by a full tile; don't repaint each pixel.
        let bucket = floor(max(0, offset) / 512) * 512
        if tiles.offset != bucket { tiles.offset = bucket }
    }
}
private struct TimelineScrollLayer<Content: View>: View {
    @ObservedObject var position: TimelineScrollPosition
    @ViewBuilder let content: (CGFloat) -> Content
    var body: some View { content(position.offset) }
}

/// Column dimensions are already known. Avoid asking every mixer descendant
/// for explicit alignment guides each time the timeline scale changes.
private struct TimelineColumnsContainer<Mixer: View, Separator: View, Timeline: View>: View {
    let mixerWidth: CGFloat
    let viewportWidth: CGFloat
    let height: CGFloat
    var dividerWidth: CGFloat = 4
    let project: UUID
    let mixerIdentity: TimelineMixerIdentity
    var resizeState: SidebarResizeState? = nil
    @ViewBuilder let mixer: () -> Mixer
    @ViewBuilder let divider: () -> Separator
    @ViewBuilder let timeline: () -> Timeline
    var body: some View {
        #if os(macOS)
        NativeTimelineColumns(mixerWidth: mixerWidth, viewportWidth: viewportWidth, height: height,
            dividerWidth: dividerWidth, project: project, mixerIdentity: mixerIdentity.nativeSizingIdentity,
            liveWidth: resizeState?.nativeWidth,
            mixer: mixer, divider: divider, timeline: timeline)
            .frame(maxWidth: .infinity).frame(height: height)
        #else
        TimelineColumnsLayout(mixerWidth: mixerWidth, viewportWidth: viewportWidth, height: height, dividerWidth: dividerWidth) {
            mixer()
            divider()
            timeline()
        }
        #endif
    }
}
@available(macOS 13, *)
private struct TimelineColumnsLayout: Layout {
    let mixerWidth: CGFloat
    let viewportWidth: CGFloat
    let height: CGFloat
    var dividerWidth: CGFloat = 4
    // These containers use explicit frames, not their children's alignment guides.
    // The default Layout implementation walks every control to merge guides.
    func explicitAlignment(of guide: HorizontalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGFloat? { nil }
    func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGFloat? { nil }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: viewportWidth, height: height)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var index = 0
        if subviews.count == 3 {
            subviews[index].place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(width: mixerWidth, height: height))
            index += 1
        }
        guard subviews.count == index + 2 else { return }
        subviews[index].place(at: CGPoint(x: bounds.minX + mixerWidth, y: bounds.minY), anchor: .topLeading,
                              proposal: ProposedViewSize(width: dividerWidth, height: height))
        subviews[index + 1].place(at: CGPoint(x: bounds.minX + mixerWidth + dividerWidth, y: bounds.minY), anchor: .topLeading,
                                  proposal: ProposedViewSize(width: max(0, viewportWidth - mixerWidth - dividerWidth), height: height))
    }
}


/// A fixed placement layout avoids remeasuring the entire mixer stack whenever
/// the horizontal document changes width during a zoom gesture. Rows near the
/// viewport stay mounted, preserving their live controls during scrolling.
private struct TimelineTrackRowsContainer<Content: View>: View {
    let width: CGFloat
    let height: CGFloat
    let top: CGFloat
    let offsets: [CGFloat]
    let rowHeights: [CGFloat]
    var rowWidths: [CGFloat]? = nil
    @ViewBuilder let content: () -> Content
    var body: some View {
        if #available(macOS 13, *), !JarasDrawingCompatibility.forceLegacy {
            TimelineTrackRowsLayout(width: width, height: height, top: top, offsets: offsets,
                                    rowHeights: rowHeights, rowWidths: rowWidths) { content() }
        } else {
            JarasFixedPlacement(size: CGSize(width: width, height: height), frames: offsets.indices.map { index in
                CGRect(x: 0, y: top + offsets[index], width: rowWidths.flatMap { index < $0.count ? $0[index] : nil } ?? width,
                       height: rowHeights[index])
            }, content: content)
        }
    }
}
@available(macOS 13, *)
private struct TimelineTrackRowsLayout: Layout {
    let width: CGFloat
    let height: CGFloat
    let top: CGFloat
    let offsets: [CGFloat]
    let rowHeights: [CGFloat]
    var rowWidths: [CGFloat]? = nil
    // These containers use explicit frames, not their children's alignment guides.
    // The default Layout implementation walks every control to merge guides.
    func explicitAlignment(of guide: HorizontalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGFloat? { nil }
    func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGFloat? { nil }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: width, height: height)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == offsets.count, offsets.count == rowHeights.count else { return }
        for index in subviews.indices {
            subviews[index].place(at: CGPoint(x: bounds.minX, y: bounds.minY + top + offsets[index]),
                                  anchor: .topLeading,
                                  proposal: ProposedViewSize(width: rowWidths.flatMap { index < $0.count ? $0[index] : nil } ?? width, height: rowHeights[index]))
        }
    }
}

private struct TimelineMixerIdentity: Equatable {
    let revision: UInt64
    let mixerRevision: UInt64
    let song: UUID?
    var width: CGFloat
    let viewportHeight: CGFloat
    let heights: [CGFloat]
    let selection: Set<UUID>
    var documentHeight: CGFloat = 0
    var rulerHeight: CGFloat = 0
    var widthViewport: CGRect? = nil
    var hiddenTracks: Set<UUID> = []
    var nativeSizingIdentity: Self {
        var value = self
        // Native sibling frames and row proposals own pixel widths. The
        // retained mixer root changes only at a control-visibility boundary.
        value.width = width >= 180 ? 180 : 0
        return value
    }
}

private struct TimelineMixerBackground: View {
    @AppStorage(JarasInterfaceTheme.preferenceKey) private var theme = JarasInterfaceTheme.defaultTheme
    var body: some View { theme.panel }
}

private struct TimelineMixerLayer<Content: View>: View, Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool {
        guard let identity = lhs.identity else { return false }
        return identity == rhs.identity && lhs.position === rhs.position
    }
    let position: TimelineScrollPosition
    var identity: TimelineMixerIdentity? = nil
    @ViewBuilder let content: (CGFloat) -> Content
    var body: some View {
        TimelineScrollLayer(position: position, content: content)
    }
}

/// Keep a bounded set of native row controls alive while their track bindings
/// move through the document. Stable slot IDs avoid rebuilding every slider,
/// button and meter when a scrollbar jump enters a distant group of tracks.
#if os(macOS)
private struct TimelineMixerRowVersion<Metadata: Equatable>: Equatable {
    let project: UUID
    let song: UUID
    let track: UUID
    // Editing one track must not replace every retained row root. This is a
    // presentation-only Track without clips/waveforms, including its envelope
    // settings. Geometry, selection and routing-derived audibility stay below.
    let metadata: Metadata
    let index: Int
    // The native host proposes the live width. Replacing a row's content for
    // every pixel also recreates all of its control snapshots on Ventura.
    // Only crossing a real control-visibility boundary changes the content.
    let showsFader: Bool
    let height: CGFloat
    let audioHeight: CGFloat
    let envelopeHeight: CGFloat
    let selection: Set<UUID>
    let silenced: Bool
    let showsIcons: Bool
    let nextTrack: UUID?
    let groupColumn: MixerGroupColumn
    let directory: URL?
    private func hasSameHeightLayout(as other: Self) -> Bool {
        // The native panel changes its own control arrangement from its
        // bounds. Only envelope rows require a new SwiftUI height proposal.
        if envelopeHeight == 0 && other.envelopeHeight == 0 { return true }
        return height == other.height && audioHeight == other.audioHeight && envelopeHeight == other.envelopeHeight
    }
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.project == rhs.project && lhs.song == rhs.song && lhs.track == rhs.track &&
        lhs.metadata == rhs.metadata && lhs.index == rhs.index && lhs.showsFader == rhs.showsFader &&
        lhs.hasSameHeightLayout(as: rhs) && lhs.selection == rhs.selection && lhs.silenced == rhs.silenced &&
        lhs.showsIcons == rhs.showsIcons && lhs.nextTrack == rhs.nextTrack && lhs.groupColumn == rhs.groupColumn && lhs.directory == rhs.directory
    }
}
#endif
private struct TimelineMixerSlot: Identifiable {
    let id: Int
    let index: Int
    var width: CGFloat? = nil
    var height: CGFloat
}
private final class TimelineMixerRowPool<Key: Hashable> {
    private var bindings: [Key] = []
    private var widths: [Key: CGFloat] = [:]
    private var renderedHeights: [Key: CGFloat] = [:]
    private var indexedIDs: [Key] = []
    private var indexByID: [Key: Int] = [:]
    private var indexedHeights: [CGFloat] = []
    private var minimumHeight: CGFloat = 1
    private var viewportReserve: CGFloat = 0

    func reserveViewport(_ visibleHeight: CGFloat) -> CGFloat {
        // A dock can shorten the clip without changing any track geometry.
        // Retain the warm row reserve so reopening the same dock only clips it.
        viewportReserve = max(viewportReserve, ceil(max(0, visibleHeight) / 512) * 512)
        return viewportReserve
    }

    private func reserveHeight(viewportHeight: CGFloat) -> CGFloat { max(0, viewportHeight) + 1536 }

    func retainsAllRows(contentHeight: CGFloat, viewportHeight: CGFloat) -> Bool {
        contentHeight <= reserveHeight(viewportHeight: viewportHeight)
    }

    func slots(ids: [Key], offsets: [CGFloat], heights: [CGFloat], top: CGFloat,
               visibleY: CGFloat, viewportHeight: CGFloat, width: CGFloat? = nil, widthViewport: CGRect? = nil,
               pinned: Set<Key> = [], keepsAllRows: Bool = false) -> [TimelineMixerSlot] {
        guard !ids.isEmpty, ids.count == offsets.count, ids.count == heights.count else {
            indexedIDs.removeAll()
            indexByID.removeAll()
            indexedHeights.removeAll()
            bindings.removeAll()
            widths.removeAll()
            renderedHeights.removeAll()
            return []
        }
        if indexedIDs != ids {
            indexedIDs = ids
            indexByID = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($0.element, $0.offset) })
        }
        if indexedHeights != heights {
            indexedHeights = heights
            minimumHeight = max(1, heights.min() ?? 1)
        }
        let required = timelineRowsIntersecting((visibleY - 512)...(visibleY + viewportHeight + 1024),
                                                offsets: offsets, heights: heights, top: top)
        let pinnedIndices = pinned.compactMap { indexByID[$0] }
        // Fully bind the reserve at the first viewport, including the rows below
        // it. A distant first drag can then reuse controls instead of creating
        // the lower overscan in the middle of that gesture.
        let reserve = keepsAllRows ? ids.count : min(ids.count, Int(ceil(reserveHeight(viewportHeight: viewportHeight) / minimumHeight)) + 2)
        let requiredSet = Set(required).union(pinnedIndices)
        let capacity = min(ids.count, max(bindings.count, reserve, requiredSet.count))
        let first = min(max(0, (required.first ?? 0) - 1), ids.count - capacity)
        var desired = requiredSet
        for index in first..<(first + capacity) where desired.count < capacity { desired.insert(index) }
        if desired.count < capacity {
            for index in ids.indices where desired.count < capacity { desired.insert(index) }
        }
        let wanted = Set(desired.map { ids[$0] })
        var retained = Set<Key>()
        var next = bindings.prefix(capacity).map { key -> Key? in
            guard wanted.contains(key), retained.insert(key).inserted else { return nil }
            return key
        }
        while next.count < capacity { next.append(nil) }
        var incoming = desired.sorted().map { ids[$0] }.filter { !retained.contains($0) }.makeIterator()
        for slot in next.indices where next[slot] == nil { next[slot] = incoming.next() }
        bindings = next.compactMap { $0 }
        var currentWidths: [Key: CGFloat] = [:]
        var currentHeights: [Key: CGFloat] = [:]
        let result = bindings.enumerated().compactMap { slot, key -> TimelineMixerSlot? in
            guard let index = indexByID[key] else { return nil }
            // Native controls in the warm reserve stay mounted at their last
            // width. While dragging, resize only the rows actually on screen.
            // Releasing (or starting a vertical gesture) restores the full warm
            // interval before another scroll can expose deferred widths.
            let widthTop = widthViewport?.minY ?? visibleY
            let widthBottom = widthViewport?.maxY ?? (visibleY + viewportHeight + 512)
            let nearViewport = top + offsets[index] + heights[index] >= widthTop &&
                top + offsets[index] <= widthBottom
            let rowWidth = nearViewport ? width : (widths[key] ?? width)
            if let rowWidth { currentWidths[key] = rowWidth }
            // Keep warm controls at their existing height until their row can
            // enter the next scroll bucket. Shrinking then expanding otherwise
            // resizes the entire retained pool (up to ~100 native control trees)
            // on every wheel event, although only a few tracks are visible.
            // Use the larger old/new extent so a tall overlapping row above the
            // viewport cannot leave stale controls protruding into the screen.
            let oldHeight = renderedHeights[key] ?? heights[index]
            let heightIsVisible = top + offsets[index] + max(oldHeight, heights[index]) >= visibleY &&
                top + offsets[index] <= visibleY + viewportHeight + 512
            let rowHeight = keepsAllRows || heightIsVisible || pinned.contains(key) ? heights[index] : oldHeight
            currentHeights[key] = rowHeight
            return TimelineMixerSlot(id: slot, index: index, width: rowWidth, height: rowHeight)
        }
        widths = currentWidths
        renderedHeights = currentHeights
        return result
    }
}

private func mixerRowIsMounted(start: CGFloat, height: CGFloat, visibleY: CGFloat, viewportHeight: CGFloat) -> Bool {
    // A full tile above and two below keep incoming controls ready before they
    // enter the viewport. Offscreen native faders/meters no longer participate
    // in every window resize or keep receiving display updates.
    return start + height >= visibleY - 512 && start <= visibleY + viewportHeight + 1024
}

/// Move the existing header surface with AppKit instead of rebuilding its views
/// for every pixel of vertical scrolling.
private struct TimelinePinnedLayer<Content: View>: View {
    let position: TimelineScrollPosition
    let width: CGFloat
    let height: CGFloat
    @ViewBuilder let content: (CGFloat) -> Content
    var body: some View {
        #if os(macOS)
        NativeTimelinePinnedLayer(width: width, height: height, content: content(0))
        #else
        TimelineScrollLayer(position: position, content: content)
        #endif
    }
}

/// Header pixels and hit targets use a covered viewport, so resizing a sidebar
/// inside one bucket does not rebuild every region/marker or its input callbacks.
/// AppKit clips this reserve to the exact visible bounds.
private enum TimelineHeaderViewport {
    static func covering(offset: CGFloat, width: CGFloat, height: CGFloat) -> CGRect {
        let start = max(0, floor(offset / 512) * 512 - 512)
        let end = max(start, ceil((max(0, offset) + max(0, width)) / 512) * 512 + 512)
        return CGRect(x: start, y: 0, width: end - start, height: height)
    }
}
private struct TimelineStaticHeaderIdentity: Equatable {
    let controller: ObjectIdentifier
    let project: UUID
    let renderKey: TimelineRenderKey
    let documentSize: CGSize
    let viewport: CGRect
    let rulerHeight: CGFloat
    let extent: Double
    let verticalOffset: CGFloat
    let editingRegion: UUID?
    let unifyingRegion: UUID?
    var selectedRegion: UUID? = nil
    var selectedRegions: Set<UUID> = []
    let locale: Locale
}
private struct TimelineStaticHeaderLayer<Content: View>: View, Equatable {
    let identity: TimelineStaticHeaderIdentity
    @ViewBuilder let content: () -> Content
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.identity == rhs.identity }
    var body: some View { content() }
}

/// Item time intervals retain exact row/lane geometry. Query the existing
/// preparation reserves before subscribing the fallback Canvas to live scale.
private struct TimelineHostedItemCoverage: Equatable {
    let items: [CGRect]
    var identity: Int = 0
    func containsItems(viewport: CGRect, documentSize: CGSize, scale: CGFloat) -> Bool {
        guard scale.isFinite, scale > 0 else { return true }
        let bucket = CGRect(x: floor(max(0, viewport.minX) / 512) * 512,
            y: floor(max(0, viewport.minY) / 512) * 512,
            width: viewport.width, height: viewport.height)
        let canvas = TimelineCanvasCoverage.preparedRect(visibleRect: bucket, documentSize: documentSize)
        let waveform = TimelineWaveformCoverage.preparedRect(visibleRect: bucket, documentSize: documentSize)
        let prepared = canvas.union(waveform).insetBy(dx: -6, dy: -6)
        return items.contains { item in
            CGRect(x: item.minX * scale + 1, y: item.minY,
                width: max(2, item.width * scale - 2), height: item.height).intersects(prepared)
        }
    }
}

/// Only visibility transitions invalidate SwiftUI. Retiring a hosted surface
/// remains a hosted projection until the matching graph has completed layout.
@MainActor private final class TimelineHostedItemsGate: ObservableObject {
    struct Snapshot: Equatable {
        let generation: UInt64
        let coverage: TimelineHostedItemCoverage?
        let active: Bool
    }
    @Published private(set) var published = Snapshot(generation: 0, coverage: nil, active: true)
    private(set) var requested = Snapshot(generation: 0, coverage: nil, active: true)
    private var staged: Snapshot?
    private var acknowledged: Snapshot?
    private var publicationQueued = false
    var needsCommit: Bool { acknowledged != requested }
    func requiresHosted(coverage: TimelineHostedItemCoverage?) -> Bool {
        requested.coverage != coverage || requested.active || needsCommit
    }
    @discardableResult func update(coverage: TimelineHostedItemCoverage?, active: Bool, deferred: Bool) -> Bool {
        let changed = requested.coverage != coverage || requested.active != active
        if changed {
            requested = Snapshot(generation: requested.generation &+ 1, coverage: coverage, active: active)
        }
        guard published != requested else { return changed }
        if deferred {
            if !publicationQueued {
                publicationQueued = true
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.publicationQueued = false
                    self.publishRequested()
                }
            }
        } else { publishRequested() }
        return changed
    }
    private func publishRequested() {
        guard published != requested else { return }
        published = requested
    }
    func stage(_ snapshot: Snapshot, coverage: TimelineHostedItemCoverage?) {
        // A render of the previous structural configuration cannot acknowledge
        // either a newly mounted fallback or the retirement of its old pixels.
        guard snapshot == requested, snapshot.coverage == coverage else { return }
        staged = snapshot
    }
    @discardableResult func commitHostedProjection() -> Bool {
        if staged == requested { acknowledged = requested }
        return !needsCommit
    }
}

#if os(macOS)
private struct TimelineHostedItemsCommit: NSViewRepresentable {
    let gate: TimelineHostedItemsGate
    let snapshot: TimelineHostedItemsGate.Snapshot
    let coverage: TimelineHostedItemCoverage?
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) { gate.stage(snapshot, coverage: coverage) }
}
#endif

/// Only the horizontal document observes zoom; the outer scroll and mixer keep
/// their existing content and layout during a horizontal scale gesture.
private final class TimelineCoordinatePlane: ObservableObject {
    private(set) var width: CGFloat = 1
    func prepare(_ proposed: CGFloat) {
        #if os(macOS)
        width = max(width, proposed)
        #else
        width = proposed
        #endif
    }
    func update(_ proposed: CGFloat) {
        guard proposed.isFinite, proposed > 0 else { return }
        #if os(macOS)
        guard proposed > width else { return }
        let next = max(proposed, width * 2)
        #else
        guard proposed != width else { return }
        let next = proposed
        #endif
        objectWillChange.send()
        width = next
    }
}
private final class TimelineZoomState: ObservableObject {
    @Published var value = TimelineViewportPreferences.zoom {
        didSet { coordinatePlane.update(extent * 10 * value) }
    }
    let coordinatePlane = TimelineCoordinatePlane()
    private var extent: Double = 1
    func preparePlane(extent: Double) {
        self.extent = extent
        coordinatePlane.prepare(extent * 10 * value)
    }
}
private struct TimelineCoordinatePlaneLayer<Content: View>: View {
    @ObservedObject private var plane: TimelineCoordinatePlane
    let content: (CGFloat) -> Content
    init(state: TimelineZoomState, extent: Double, @ViewBuilder content: @escaping (CGFloat) -> Content) {
        state.preparePlane(extent: extent)
        self.plane = state.coordinatePlane
        self.content = content
    }
    var body: some View { content(plane.width) }
}
private struct TimelineScaleLayer<Content: View>: View {
    @ObservedObject var state: TimelineZoomState
    let extent: Double
    @ViewBuilder let content: (Binding<Double>, CGFloat, Double) -> Content
    var body: some View { content($state.value, extent * 10 * state.value, 10 * state.value) }
}
/// Empty layers keep their content subscriptions without subscribing to scale.
/// An edit/recording/selection mounts its zoom scope only while it draws pixels.
private struct TimelineItemsScaleLayer<Content: View>: View {
    let state: TimelineZoomState
    let extent: Double
    let hasItems: Bool
    @ObservedObject var gate: TimelineHostedItemsGate
    let coverage: TimelineHostedItemCoverage?
    @ViewBuilder let content: (Binding<Double>, CGFloat, Double) -> Content
    var body: some View {
        #if os(macOS)
        let snapshot = gate.published
        ZStack(alignment: .topLeading) {
            // A structural edit can introduce visible fallback before its native
            // configuration is reconciled. Keep that new content conservative.
            if hasItems && (snapshot.coverage != coverage || snapshot.active) {
                TimelineScaleLayer(state: state, extent: extent, content: content)
            }
            TimelineHostedItemsCommit(gate: gate, snapshot: snapshot, coverage: coverage)
                .frame(width: 0, height: 0)
        }
        #else
        TimelineScaleLayer(state: state, extent: extent, content: content)
        #endif
    }
}
private struct TimelineWaveformPreviewScaleLayer<Content: View>: View {
    let state: TimelineZoomState
    let extent: Double
    @ObservedObject var preview: ItemWaveformPreview
    @ViewBuilder let content: (Binding<Double>, CGFloat, Double) -> Content
    var body: some View {
        if preview.state != nil { TimelineScaleLayer(state: state, extent: extent, content: content) }
    }
}
private struct TimelineRecordingScaleLayer<Content: View>: View {
    let state: TimelineZoomState
    let extent: Double
    @ObservedObject private var preview = LiveRecordingPreview.shared
    @ViewBuilder let content: (Binding<Double>, CGFloat, Double) -> Content
    var body: some View {
        if !preview.takes.isEmpty { TimelineScaleLayer(state: state, extent: extent, content: content) }
    }
}
private struct TimelineHeaderScaleLayer<Content: View>: View {
    let state: TimelineZoomState
    let extent: Double
    let song: UUID
    let hasContent: Bool
    @ObservedObject var preview: GridInsertionPreview
    @ObservedObject private var area = TimelineAreaSelection.shared
    @ViewBuilder let content: (Binding<Double>, CGFloat, Double) -> Content
    var body: some View {
        #if os(macOS)
        if hasContent || preview.time != nil || area.range?.song == song {
            TimelineScaleLayer(state: state, extent: extent, content: content)
        }
        #else
        TimelineScaleLayer(state: state, extent: extent, content: content)
        #endif
    }
}

private struct TimelineViewportLayer<Content: View>: View {
    @ObservedObject var horizontal: TimelineScrollPosition
    @ObservedObject var vertical: TimelineScrollPosition
    @ViewBuilder let content: (CGFloat, CGFloat) -> Content
    var body: some View { content(horizontal.offset, vertical.offset) }
}

struct TimelineDrawing: View, Equatable {
    @Environment(\.displayScale) private var displayScale
    @AppStorage(TimelineAppearanceDefaults.invertWaveformColorsKey) private var invertWaveformColors = TimelineAppearanceDefaults.invertWaveformColors
    static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.usesMetalWaveforms == rhs.usesMetalWaveforms, lhs.nativeAudioItems == rhs.nativeAudioItems, lhs.hostedMetalRequired == rhs.hostedMetalRequired, lhs.invertWaveformColors == rhs.invertWaveformColors else { return false }
        return lhs.trackHeightScales == rhs.trackHeightScales && lhs.selectedTracks == rhs.selectedTracks && lhs.documentWidth == rhs.documentWidth && lhs.visibleRect == rhs.visibleRect && lhs.renderKey == rhs.renderKey && lhs.rowHeight == rhs.rowHeight && lhs.rulerHeight == rhs.rulerHeight && lhs.extent == rhs.extent && lhs.selectedClips == rhs.selectedClips && lhs.movingClip == rhs.movingClip && lhs.movingStart == rhs.movingStart && lhs.colorScheme == rhs.colorScheme && lhs.mediaDirectory == rhs.mediaDirectory && lhs.missingAudioPaths == rhs.missingAudioPaths
    }
    @Environment(\.colorScheme) private var colorScheme
    let visibleRect: CGRect
    let song: Song
    let renderKey: TimelineRenderKey
    let rowHeight: CGFloat; let rulerHeight: CGFloat
    let extent: Double
    let selectedClips: Set<UUID>
    let movingClip: UUID?
    let movingStart: Double
    var mediaDirectory: URL? = nil
    var missingAudioPaths: Set<String> = []
    var nativeAudioItems: Set<UUID> = []
    var hostedMetalRequired = true
    var usesMetalWaveforms = MetalWaveformRenderer.isSupported
    var documentWidth: CGFloat? = nil
    var selectedTracks: Set<UUID> = []
    var trackHeightScales: [Double] = []
    fileprivate var cachedRows: TrackRowLayout? = nil
    var itemPreview: ItemWaveformPreview? = nil
    fileprivate var renderMetadata: TimelineRenderMetadata? = nil
    @State private var rowLayoutCache = TrackLayoutCache()
    @State private var metadataCache = TimelineRenderMetadataCache()
    var body: some View {
        let rows = cachedRows ?? rowLayoutCache.layout(song.tracks, height: rowHeight, key: renderKey)
        let metadata = renderMetadata ?? metadataCache.metadata(song: song, key: renderKey)
        let movingItems: Set<UUID> = renderKey.movingClip.map { selectedClips.contains($0) ? selectedClips : [$0] } ?? []
        let movementRows = metadata.movementRows(items: movingItems, destination: renderKey.movingTrack, tracks: song.tracks)
        #if os(macOS)
        let needsItems = metadata.hasItems
        #else
        let needsItems = true
        #endif
        ZStack(alignment: .topLeading) {
        if needsItems {
        TimelineWaveformReadinessLayer(observesWaveforms: !usesMetalWaveforms) { waveformRevision in
        // The retained Canvas sits above native item bodies. A change of owner
        // must retire its opaque fills even when viewport and zoom stay fixed.
        let itemIdentity = TimelineTileIdentity(renderKey: renderKey, extent: extent, light: colorScheme == .light,
            rowHeight: rowHeight, trackHeights: rows.heights, rulerHeight: rulerHeight, selectedClips: selectedClips,
            nativeAudioItems: nativeAudioItems, waveformRevision: waveformRevision, missingAudioPaths: missingAudioPaths,
            mediaDirectory: mediaDirectory, gridStyle: [invertWaveformColors ? 1 : 0])
        ViewportTimelineCanvas(visibleRect: visibleRect, synchronized: true, documentWidth: documentWidth,
            batchesViewport: usesMetalWaveforms, diagnosticName: "items", identity: itemIdentity, tileIdentity: { tile, size in
            var identity = itemIdentity
            if usesMetalWaveforms { return identity }
            let scale = size.width / extent
            var fingerprint = Hasher()
            if let mediaDirectory {
                var visitedFiles = Set<String>()
                for (index, track) in song.tracks.enumerated() where rulerHeight + rows.offsets[index] <= tile.maxY && rulerHeight + rows.offsets[index] + rows.heights[index] >= tile.minY {
                    for clip in track.clips where clip.startTime * scale <= tile.maxX && (clip.startTime + clip.duration) * scale >= tile.minX {
                        if let file = clip.audioFile ?? track.audioFile, visitedFiles.insert(file.path).inserted {
                            fingerprint.combine(file.path)
                            fingerprint.combine(TimelineAudioWaveform.shared.version(mediaDirectory.projectMedia(file.path)))
                        }
                    }
                }
            }
            identity.waveformRevision = UInt64(bitPattern: Int64(fingerprint.finalize()))
            return identity
        }) { context, size, tile, waveformOwner in
            let scale = size.width / extent
            var hostedAudioBodies = 0
            // Empty space keeps the same grid spacing without creating or stretching tracks.
            let clickTiming = metadata.hasClickTrack ? metadata.sections(until: song.duration) : []
            #if !os(macOS)
            let emptyStart = rulerHeight + rows.totalHeight
            let firstEmptyRow = max(0, Int(floor((tile.minY - emptyStart) / rowHeight)))
            let lastEmptyRow = max(firstEmptyRow, Int(ceil((min(size.height, tile.maxY) - emptyStart) / rowHeight)))
            if emptyStart <= min(size.height, tile.maxY) {
                var emptyLines = Path()
                for row in firstEmptyRow...lastEmptyRow {
                    let y = emptyStart + CGFloat(row) * rowHeight
                    guard y <= size.height else { break }
                    emptyLines.move(to: CGPoint(x: tile.minX, y: y))
                    emptyLines.addLine(to: CGPoint(x: tile.maxX, y: y))
                }
                context.stroke(emptyLines, with: .color(JarasTheme.line.opacity(0.8)), lineWidth: 1)
            }
            #endif
            for (index, track) in song.tracks.enumerated() {
                let trackSilenced = metadata.isSilenced(track)
                let y = rulerHeight + rows.offsets[index]
                if y > tile.maxY || y + rows.heights[index] < tile.minY { continue }
                #if !os(macOS)
                var rowLine = Path(); rowLine.move(to: CGPoint(x: 0, y: y)); rowLine.addLine(to: CGPoint(x: size.width, y: y)); context.stroke(rowLine, with: .color(JarasTheme.line.opacity(0.8)), lineWidth: 1)
                #endif
                // Include the pixel overscan and the minimum two-pixel body;
                // an extremely short item can extend past its time interval.
                let first = Double(tile.minX - 9) / scale, last = Double(tile.maxX + 9) / scale
                let clipIndices = movementRows.contains(index)
                    ? metadata.visibleClipIndices(in: track, from: first, through: last)
                    : metadata.clipIndices(inTrack: index, from: first, through: last)
                for clipIndex in clipIndices {
                    let clip = track.clips[clipIndex]
                    guard !nativeAudioItems.contains(clip.id) else { continue }
                    let silenced = trackSilenced || clip.muted == true
                    let selected = selectedClips.contains(clip.id)
                    let rect = CGRect(x: clip.startTime * scale + 1, y: y + rows.itemLaneOffset(clip.id, track: index) + GridSelectionItem.verticalInset, width: max(2, clip.duration * scale - 2), height: rows.itemLaneHeight(clip.id, track: index) - 2 * GridSelectionItem.verticalInset)
                    guard rect.intersects(tile.insetBy(dx: -6, dy: -6)) else { continue }
                    if TimelineRenderDiagnostics.enabled, track.kind == .standard, (clip.audioFile ?? track.audioFile) != nil {
                        hostedAudioBodies += 1
                    }
                    drawTimelineItem(clip, track: track, title: metadata.itemTitle(for: clip, track: track), rect: rect, selected: selected, silenced: silenced, scale: scale, tile: tile, context: &context, mediaDirectory: mediaDirectory, tempoSegments: (metadata.affectsAudio || clip.elasticPoints?.isEmpty == false) && (!usesMetalWaveforms || clip.loopLength != nil) ? metadata.fragments(for: clip) : nil, missingAudio: (clip.audioFile ?? track.audioFile).map { missingAudioPaths.contains($0.path) } ?? false, waveformOwner: waveformOwner, drawWaveform: !usesMetalWaveforms, clickTiming: track.kind == .click ? clickTiming : [], invertWaveformColors: invertWaveformColors, stackedOverlap: rows.lanes[index].hasStackedOverlap(clip.id), song: song)
                }
            }
            // On macOS, marker flags and lines use a separate drag layer.
            for marker in song.markers ?? [] {
                #if os(macOS)
                continue // Marker lines are drawn by TimelineDraggableMarkerLayer.
                #endif
                let x = TimelineVerticalInk.center(marker.position * scale, at: displayScale)
                guard x >= tile.minX - 3, x <= tile.maxX + 3 else { continue }
                let color = Color(hex: marker.color).opacity(marker.unifiedRegionID != nil || marker.sourceRegionID != nil ? 1 : 0.45)
                var line = Path()
                line.move(to: CGPoint(x: x, y: rulerHeight))
                line.addLine(to: CGPoint(x: x, y: size.height))
                context.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: TimelineVerticalInk.width(at: displayScale), dash: marker.isTempo ? [2, 3] : []))
            }
            if TimelineRenderDiagnostics.enabled {
                NSLog("CatLive items Canvas song=%@ scale=%.6f metal=%d nativeItems=%ld hostedAudioBodies=%ld",
                    song.id.uuidString, Double(scale), usesMetalWaveforms ? 1 : 0, nativeAudioItems.count, hostedAudioBodies)
            }
            if !usesMetalWaveforms { itemPreview?.didPresent(song) }
        }.overlay(alignment: .topLeading) {
            if usesMetalWaveforms, hostedMetalRequired, let mediaDirectory {
                TimelineMetalWaveformLayer(visibleRect: visibleRect, song: song, rows: rows, renderKey: renderKey,
                    rulerHeight: rulerHeight, extent: extent, selectedClips: selectedClips,
                    mediaDirectory: mediaDirectory, missingAudioPaths: missingAudioPaths, documentWidth: documentWidth,
                    excludedClips: nativeAudioItems, movementRows: movementRows, metadata: metadata,
                    didPresent: { itemPreview?.didPresent(song) })
            }
        }
        }
        }
        }.frame(maxWidth: .infinity, maxHeight: .infinity).background {
            #if !os(macOS)
            TimelineBackdrop(visibleRect: visibleRect, song: song, rows: rows, renderKey: renderKey,
                rowHeight: rowHeight, rulerHeight: rulerHeight, extent: extent,
                documentWidth: documentWidth, selectedTracks: selectedTracks, metadata: metadata)
            #endif
        }
    }
}

/// Metal owns its readiness observer. Only the Canvas fallback needs to rebuild
/// item drawing when asynchronously prepared waveform blocks become available.
private struct TimelineWaveformReadinessLayer<Content: View>: View {
    let observesWaveforms: Bool
    @ViewBuilder let content: (UInt64) -> Content
    var body: some View {
        if observesWaveforms {
            TimelineObservedWaveformReadinessLayer(content: content)
        } else {
            content(0)
        }
    }
}
private struct TimelineObservedWaveformReadinessLayer<Content: View>: View {
    @ObservedObject private var waveform = TimelineAudioWaveform.shared
    @ViewBuilder let content: (UInt64) -> Content
    var body: some View { content(waveform.revision) }
}

/// One GPU surface batches all visible audio, including a bounded overscan for
/// native scrolling. It never allocates a texture as large as the whole project.
private struct TimelineMetalWaveformLayer: View {
    @AppStorage(TimelineAppearanceDefaults.invertWaveformColorsKey) private var invertWaveformColors = TimelineAppearanceDefaults.invertWaveformColors
    @Environment(\.displayScale) private var waveformPixelDensity

    @State private var mediaURLs = TimelineMediaURLCache()
    @State private var sourceOwner = TimelineWaveformVertexOwner()
    @ObservedObject private var waveformCache = TimelineAudioWaveform.shared
    let visibleRect: CGRect
    let song: Song
    let rows: TrackRowLayout
    let renderKey: TimelineRenderKey
    let rulerHeight: CGFloat
    let extent: Double
    let selectedClips: Set<UUID>
    let mediaDirectory: URL
    var missingAudioPaths: Set<String> = []
    var documentWidth: CGFloat? = nil
    var preview: AudioClip? = nil
    var excludedClips: Set<UUID> = []
    var movementRows: Set<Int> = []
    let metadata: TimelineRenderMetadata
    var didPresent: (() -> Void)? = nil
    var body: some View {
        GeometryReader { geometry in
            let size = CGSize(width: documentWidth ?? geometry.size.width, height: geometry.size.height)
            #if os(macOS)
            let viewport = TimelineWaveformCoverage.preparedRect(visibleRect: visibleRect, documentSize: size)
            #else
            let viewport = TimelineCanvasCoverage.preparedRect(visibleRect: visibleRect, documentSize: size)
            #endif
            let scale = size.width / extent
            MetalWaveformView(frame: waveformFrame(viewport: viewport, scale: scale), didPresent: { frame in
                if frame.coordinateSpace?.contentRevision == contentRevision { didPresent?() }
            })
                .frame(width: viewport.width, height: viewport.height)
                .offset(x: viewport.minX, y: viewport.minY)
        }.allowsHitTesting(false)
    }
    private func waveformFrame(viewport: CGRect, scale: Double) -> MetalWaveformFrame {
        TimelineMetalWaveformFrameBuilder.make(items: visibleItems(viewport: viewport, scale: scale),
            viewport: viewport, scale: scale, cache: waveformCache, owner: sourceOwner, contentRevision: contentRevision,
            pixelDensity: Double(waveformPixelDensity))
    }
    private var contentRevision: Int {
        var key = Hasher(); key.combine(invertWaveformColors)
        key.combine(renderKey)
        key.combine(rows.heights)
        key.combine(rulerHeight)
        key.combine(selectedClips)
        key.combine(missingAudioPaths)
        key.combine(preview?.gain)
        return key.finalize()
    }
    private func visibleItems(viewport: CGRect, scale: Double) -> [TimelineWaveformItem] {
        var items: [TimelineWaveformItem] = []
        for (index, track) in song.tracks.enumerated() {
            let y = rulerHeight + rows.offsets[index]
            guard y <= viewport.maxY, y + rows.heights[index] >= viewport.minY else { continue }
            let visibleIndices: [Int]
            if let preview {
                // Preview may carry changed bounds. Find its source without
                // culling against the unchanged snapshot's interval.
                visibleIndices = track.clips.firstIndex(where: { $0.id == preview.id }).map { [$0] } ?? []
            } else {
                let first = Double(viewport.minX - 3) / scale, last = Double(viewport.maxX + 3) / scale
                visibleIndices = movementRows.contains(index)
                    ? metadata.visibleClipIndices(in: track, from: first, through: last)
                    : metadata.clipIndices(inTrack: index, from: first, through: last)
            }
            for clipIndex in visibleIndices {
                let source = track.clips[clipIndex]
                guard !excludedClips.contains(source.id) else { continue }
                let clip = preview ?? source
                let rect = CGRect(x: clip.startTime * scale + 1,
                    y: y + rows.itemLaneOffset(clip.id, track: index) + GridSelectionItem.verticalInset,
                    width: max(2, clip.duration * scale - 2), height: rows.itemLaneHeight(clip.id, track: index) - 2 * GridSelectionItem.verticalInset)
                guard rect.height > 26, rect.intersects(viewport), let file = clip.audioMedia(on: track),
                      !missingAudioPaths.contains(file.path) else { continue }
                let silenced = metadata.isSilenced(track) || clip.muted == true
                let rgb = TrackNameContrast.components(track.color ?? JarasTheme.roleHex(track.role), emphasized: selectedClips.contains(clip.id))
                let gray = TimelineItemWaveformColors.normalGray
                let mediaSource = mediaURLs.resolveSource(file.path, directory: mediaDirectory)
                let waveform = TimelineWaveformItem(clip: clip,
                    fragments: metadata.fragments(for: clip, preview: preview != nil),
                    url: mediaSource.url, rect: rect, gray: gray, sourcePath: mediaSource.path, mediaSource: mediaSource,
                    tint: TimelineItemWaveformColors.stackedInk(rgb: SIMD4(Float(rgb.red), Float(rgb.green), Float(rgb.blue), 1),
                        inverted: invertWaveformColors, silenced: silenced, depth: rows.lanes[index].stackDepth(for: clip.id)))
                items.append(waveform)
            }
        }
        return items
    }
}

private struct TimelineBackdrop: View {
    @Environment(\.displayScale) private var displayScale
    @TimelineColor(.background) private var backgroundColor
    @TimelineColor(.verticalGrid) private var primaryGridColor
    @TimelineColor(.horizontalGrid) private var horizontalGridColor
    @AppStorage("jaras.timeline.gridlines") private var gridlines = GlobalProjectTiming.load()?.settings.divisions != 0
    let visibleRect: CGRect
    let song: Song
    let rows: TrackRowLayout
    let renderKey: TimelineRenderKey
    let rowHeight: CGFloat
    let rulerHeight: CGFloat
    let extent: Double
    let documentWidth: CGFloat?
    let selectedTracks: Set<UUID>
    let metadata: TimelineRenderMetadata
    var body: some View {
        #if os(macOS)
        GeometryReader { geometry in
            let size = CGSize(width: documentWidth ?? geometry.size.width, height: geometry.size.height)
            let tile = TimelineCanvasCoverage.preparedRect(visibleRect: visibleRect, documentSize: size)
            let scale = size.width / extent
            let marks = gridlines ? TimelineTimeRuler.ticks(in: metadata.sections(until: extent),
                from: max(0, Double(tile.minX / scale)), to: Double(tile.maxX / scale),
                pixelsPerSecond: scale, divisions: song.projectTime.divisions, labels: false) : []
            let selection = NSColor(TimelineTrackSelectionInk.color(on: UInt32(backgroundColor))).cgColor
            let bands = song.tracks.enumerated().compactMap { index, track -> TimelineNativeGridBand? in
                guard selectedTracks.contains(track.id) else { return nil }
                let rect = CGRect(x: tile.minX, y: rulerHeight + rows.offsets[index], width: tile.width, height: rows.heights[index])
                guard rect.intersects(tile) else { return nil }
                return TimelineNativeGridBand(rect: rect, color: selection)
            }
            TimelineNativeGridBackdrop(viewport: tile, rulerHeight: rulerHeight, displayScale: displayScale,
                primary: marks.filter(\.drawsInGrid).map { $0.time * scale }, bands: bands,
                background: NSColor(Color(hex: UInt32(backgroundColor))).cgColor,
                primaryColor: NSColor(Color(hex: UInt32(primaryGridColor))).cgColor,
                horizontal: timelineTrackSeparators(in: tile.minY...tile.maxY, offsets: rows.offsets,
                    heights: rows.heights, top: rulerHeight), rowColor: NSColor(Color(hex: UInt32(horizontalGridColor))).cgColor)
                .frame(width: tile.width, height: tile.height).offset(x: tile.minX, y: tile.minY)
        }.allowsHitTesting(false)
        #else
        canvas
        #endif
    }
    private var canvas: some View {
        ViewportTimelineCanvas(visibleRect: visibleRect, synchronized: true, documentWidth: documentWidth,
            diagnosticName: "backdrop", identity: TimelineTileIdentity(renderKey: renderKey, extent: extent, light: false, rowHeight: rowHeight,
                trackHeights: rows.heights, rulerHeight: rulerHeight, selectedTracks: selectedTracks,
                gridStyle: [backgroundColor, primaryGridColor, horizontalGridColor, gridlines ? 1 : 0])) { context, size, tile, waveformOwner in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(hex: UInt32(backgroundColor))))
            for (index, track) in song.tracks.enumerated() where selectedTracks.contains(track.id) {
                let band = CGRect(x: tile.minX, y: rulerHeight + rows.offsets[index], width: tile.width, height: rows.heights[index])
                guard band.intersects(tile) else { continue }
                context.fill(Path(band), with: .color(TimelineTrackSelectionInk.color(on: UInt32(backgroundColor))))
            }
            let scale = size.width / extent
            let pixel = 1 / displayScale
            if gridlines {
                let marks = TimelineTimeRuler.ticks(in: metadata.sections(until: extent),
                    from: max(0, Double(tile.minX / scale)), to: Double(tile.maxX / scale),
                    pixelsPerSecond: scale, divisions: song.projectTime.divisions, labels: false)
                var primaryLines = Path()
                for mark in marks where mark.drawsInGrid {
                    let x = floor(mark.time * scale * displayScale) / displayScale + pixel / 2
                    var line = Path()
                    line.move(to: CGPoint(x: x, y: rulerHeight))
                    line.addLine(to: CGPoint(x: x, y: size.height))
                    primaryLines.addPath(line)
                }
                context.stroke(primaryLines, with: .color(Color(hex: UInt32(primaryGridColor))), style: StrokeStyle(lineWidth: TimelineVerticalInk.width(at: displayScale)))
            }
            var separators = Path()
            for y in timelineTrackSeparators(in: tile.minY...tile.maxY, offsets: rows.offsets, heights: rows.heights, top: rulerHeight) {
                let alignedY = floor(y * displayScale) / displayScale + pixel / 2
                separators.move(to: CGPoint(x: tile.minX, y: alignedY))
                separators.addLine(to: CGPoint(x: tile.maxX, y: alignedY))
            }
            context.stroke(separators, with: .color(Color(hex: UInt32(horizontalGridColor))), lineWidth: pixel)
        }
    }
}

#if os(macOS)
private struct TimelineNativeGridBand {
    let rect: CGRect
    let color: CGColor
}
extension TimelineNativeGridBand: Equatable {}
/// Grid lines have reusable native layers. Rescaling updates their small vector
/// paths instead of creating a new Canvas display list and GPU surface.
private struct TimelineNativeGridBackdrop: NSViewRepresentable {
    let viewport: CGRect
    let rulerHeight: CGFloat
    let displayScale: CGFloat
    let primary: [CGFloat]
    let bands: [TimelineNativeGridBand]
    let background: CGColor
    let primaryColor: CGColor
    var horizontal: [CGFloat] = []
    var rowColor = CGColor(gray: 0, alpha: 0)
    func makeNSView(context: Context) -> TimelineNativeGridView { TimelineNativeGridView() }
    func updateNSView(_ view: TimelineNativeGridView, context: Context) {
        view.update(self)
    }
}
private final class TimelineNativeGridForeground: NSView {
    private let bodyMask = CALayer()
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    func clipBelowRuler(documentY: CGFloat) {
        let disabled = CATransaction.disableActions()
        CATransaction.setDisableActions(true)
        defer { CATransaction.setDisableActions(disabled) }
        wantsLayer = true
        if layer?.mask !== bodyMask {
            bodyMask.backgroundColor = CGColor(gray: 1, alpha: 1)
            layer?.mask = bodyMask
        }
        let top = min(bounds.maxY, max(bounds.minY, documentY - frame.minY + bounds.minY))
        let visible = CGRect(x: bounds.minX, y: top, width: bounds.width, height: max(0, bounds.maxY - top))
        if bodyMask.frame != visible { bodyMask.frame = visible }
    }
}
private final class TimelineNativeGridView: NSView {
    let foregroundInk = TimelineNativeGridForeground()
    func moveInkToForeground() {
        foregroundInk.wantsLayer = true; foregroundInk.layer?.masksToBounds = true
        foregroundInk.layer?.addSublayer(primary)
    }
    private let primaryInk = TimelineGridPathCache()
    private let primary = CAShapeLayer()
    private let rows = CAShapeLayer()
    private let selections = CALayer()
    private var previousRows: [CGFloat] = []
    private var previousRowOrigin: CGFloat = .nan
    private var previousRowWidth: CGFloat = 0
    private var previousRowScale: CGFloat = 0
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {}
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.isOpaque = true
        layer?.masksToBounds = true
        layer?.addSublayer(selections)
        for line in [primary, rows] {
            line.fillColor = nil
            layer?.addSublayer(line)
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func updateBands(_ bands: [TimelineNativeGridBand], tile: CGRect) {
        let disabled = CATransaction.disableActions()
        CATransaction.setDisableActions(true)
        defer { CATransaction.setDisableActions(disabled) }
        selections.frame = CGRect(origin: .zero, size: tile.size)
        while (selections.sublayers?.count ?? 0) > bands.count {
            selections.sublayers?.last?.removeFromSuperlayer()
        }
        while (selections.sublayers?.count ?? 0) < bands.count {
            selections.addSublayer(CALayer())
        }
        for (layer, band) in zip(selections.sublayers ?? [], bands) {
            layer.frame = band.rect.offsetBy(dx: -tile.minX, dy: -tile.minY)
            layer.backgroundColor = band.color
        }
    }
    func update(_ content: TimelineNativeGridBackdrop) {
        // Join the frame's implicit transaction; a root commit here would
        // flush layout/cursor tracking before the other timeline layers update.
        let disabled = CATransaction.disableActions()
        CATransaction.setDisableActions(true)
        defer { CATransaction.setDisableActions(disabled) }
        let tile = content.viewport
        let scale = max(1, content.displayScale)
        let pixel = 1 / scale
        layer?.backgroundColor = content.background
        let local = CGRect(origin: .zero, size: tile.size)
        updateBands(content.bands, tile: tile)
        let path = primaryInk.path(positions: content.primary, origin: tile.minX,
            top: max(0, content.rulerHeight - tile.minY), bottom: tile.height, inset: pixel / 2)
        primary.frame = local
        primary.contentsScale = scale
        primary.lineWidth = TimelineVerticalInk.width(at: scale)
        primary.strokeColor = content.primaryColor
        if primary.path !== path { primary.path = path }

        rows.frame = local; rows.contentsScale = scale
        rows.strokeColor = content.rowColor; rows.lineWidth = pixel
        if previousRows != content.horizontal || previousRowOrigin != tile.minY ||
            previousRowWidth != tile.width || previousRowScale != scale {
            let lines = CGMutablePath()
            for position in content.horizontal {
                let y = floor((position - tile.minY) * scale) / scale + pixel / 2
                lines.move(to: CGPoint(x: 0, y: y))
                lines.addLine(to: CGPoint(x: tile.width, y: y))
            }
            rows.path = lines
            previousRows = content.horizontal; previousRowOrigin = tile.minY
            previousRowWidth = tile.width; previousRowScale = scale
        }
    }
}
#endif

/// Content snapshots outlive their Canvas callbacks. Zoom and scrolling share
/// their lazy timing work; edits install a new snapshot rather than clearing one
/// that an older draw may still be using. The lock also covers async Canvas use.
private final class TimelineRenderMetadata {
    let song: Song
    let affectsAudio: Bool
    let hasClickTrack: Bool
    let hasSolo: Bool
    let soloAudibleTracks: Set<UUID>?
    func isSilenced(_ track: Track) -> Bool {
        track.mute || (track.kind == .standard && !(soloAudibleTracks?.contains(track.id) ?? true))
    }
    let hasItems: Bool
    let regionParentIDs: Set<UUID>
    private let visibleClips: [TimelineVisibleClipIndex]
    private let clipIDsByTrack: [Set<UUID>]
    private let lock = NSLock()
    private var timing: [Double: [TimelineTempoSection]] = [:]
    private struct FragmentEntry {
        let source: AudioClip
        let fragments: [AudioClip]
    }
    private var audio: [UUID: FragmentEntry] = [:]
    private var waveformPreview: FragmentEntry?
    private struct TitleEntry {
        let source: AudioClip
        let name: String
        let title: String
    }
    private var itemTitles: [UUID: TitleEntry] = [:]
    private var tempoPrograms: AudioTempoPrograms
    init(song: Song, audibilityTracks: [Track]? = nil, previous: TimelineRenderMetadata? = nil) {
        self.song = song
        tempoPrograms = AudioTempoPrograms(song: song)
        affectsAudio = song.tempoMarkersAffectAudio
        hasClickTrack = song.tracks.contains { $0.kind == .click }
        soloAudibleTracks = TrackHierarchy.soloAudibleTracks(audibilityTracks ?? song.tracks)
        self.hasSolo = soloAudibleTracks != nil
        hasItems = song.tracks.contains { !$0.clips.isEmpty }
        regionParentIDs = Set(song.parts.compactMap(\.parentRegionID))
        var clipIDs: [Set<UUID>] = []
        var intervals: [TimelineVisibleClipIndex] = []
        for (index, track) in song.tracks.enumerated() {
            if let previous, previous.song.tracks.indices.contains(index),
               previous.song.tracks[index].id == track.id, previous.song.tracks[index].clips == track.clips {
                clipIDs.append(previous.clipIDsByTrack[index])
                intervals.append(previous.visibleClips[index])
            } else {
                clipIDs.append(Set(track.clips.map(\.id)))
                intervals.append(TimelineVisibleClipIndex(intervals: track.clips.map { ($0.startTime, $0.startTime + $0.duration) }))
            }
        }
        clipIDsByTrack = clipIDs
        visibleClips = intervals
    }
    /// A published song may arrive before its captured render revision. Positional
    /// indices can only be reused with the same ordered track/clip contents.
    /// Array equality has a shared-storage fast path; height/fader previews do
    /// not discard the index or tempo caches when their inputs are unchanged.
    func matches(_ source: Song) -> Bool {
        guard song.id == source.id, song.duration == source.duration, song.bpm == source.bpm,
              song.beatsPerBar == source.beatsPerBar, song.beatUnit == source.beatUnit,
              song.timeSettings == source.timeSettings,
              song.regionOwnershipInitialized == source.regionOwnershipInitialized,
              song.parts == source.parts, song.markers == source.markers else { return false }
        if song.tracks == source.tracks { return true }
        return song.tracks.count == source.tracks.count && zip(song.tracks, source.tracks).allSatisfy {
            $0.id == $1.id && $0.kind == $1.kind && $0.solo == $1.solo && $0.parentTrackID == $1.parentTrackID && $0.stackedStems == $1.stackedStems && $0.clips == $1.clips &&
            $0.audioFile == $1.audioFile && $0.timecode?.mode == $1.timecode?.mode
        }
    }
    func clipIndices(inTrack index: Int, from start: Double, through end: Double) -> [Int] {
        guard visibleClips.indices.contains(index) else { return [] }
        let hits = visibleClips[index].indices(from: start, through: end)
        return song.tracks[index].usesStackedStems ? hits.sorted() : hits
    }
    func movementRows(items: Set<UUID>, destination: UUID?, tracks: [Track]) -> Set<Int> {
        guard !items.isEmpty else { return [] }
        return Set(tracks.indices.filter { index in
            tracks[index].id == destination || (clipIDsByTrack.indices.contains(index) && !clipIDsByTrack[index].isDisjoint(with: items))
        })
    }
    func visibleClipIndices(in track: Track, from start: Double, through end: Double) -> [Int] {
        track.clips.indices.filter {
            let clip = track.clips[$0]
            return clip.startTime <= end && clip.startTime + clip.duration >= start
        }
    }
    func sections(until end: Double) -> [TimelineTempoSection] {
        lock.lock(); defer { lock.unlock() }
        return sectionsLocked(until: end)
    }
    private func sectionsLocked(until end: Double) -> [TimelineTempoSection] {
        if let value = timing[end] { return value }
        let value = song.tempoSections(until: end)
        // Normally duration and ruler extent are the only two entries. Bound
        // old extents if the user keeps extending the empty timeline.
        if timing.count >= 4 { timing.removeAll(keepingCapacity: true) }
        timing[end] = value
        return value
    }
    func fragments(for clip: AudioClip, preview: Bool = false) -> [AudioClip] {
        guard affectsAudio || clip.elasticPoints?.isEmpty == false else { return [clip] }
        lock.lock(); defer { lock.unlock() }
        let cached = preview ? waveformPreview : audio[clip.id]
        // Preview gain is deliberately outside the document render key. Check
        // the full clip so every preview field reaches the waveform fragments.
        if let cached, cached.source == clip { return cached.fragments }
        let fragments = tempoPrograms.fragments(for: clip)
        let entry = FragmentEntry(source: clip, fragments: fragments)
        if preview { waveformPreview = entry } else { audio[clip.id] = entry }
        return fragments
    }
    func itemTitle(for clip: AudioClip, track: Track) -> String {
        if clip.isTeleprompterLyric(on: track) { return "" }
        let baseName = track.kind == .timecode && !clip.isProjectionMedia
            ? (track.timecode?.mode ?? "mtc").uppercased() : clip.name
        let name = TimelineItemMediaTitle.title(baseName, path: clip.midi == nil ? (clip.audioFile ?? track.audioFile)?.path : nil)
        guard clip.supportsRate(on: track) else { return name }
        lock.lock()
        let cached = itemTitles[clip.id]
        lock.unlock()
        if let cached, cached.source == clip, cached.name == name { return cached.title }
        let title = TimelineItemPlaybackRate.title(name, rates: itemPlaybackRates(for: clip),
            pitchSemitones: clip.pitchSemitones)
        lock.lock()
        itemTitles[clip.id] = TitleEntry(source: clip, name: name, title: title)
        lock.unlock()
        return title
    }
    private func itemPlaybackRates(for clip: AudioClip) -> [Double] {
        if clip.elasticPoints?.isEmpty == false { return fragments(for: clip).map(\.audioRate) }
        guard affectsAudio, clip.frozenMIDI != true, clip.renderedTiming != true, clip.renderedTempo != true else { return [clip.audioRate] }
        lock.lock(); defer { lock.unlock() }
        let end = clip.startTime + clip.duration
        let program = tempoPrograms.program(for: clip)
        // Share the owned tempo program across stems. Labels need only rates,
        // not cloned playback fragments or source offsets for offscreen items.
        return program.compactMap { section in
            guard section.end > clip.startTime, section.start < end else { return nil }
            return clip.audioRate * section.audioRate(baseBPM: song.bpm) / song.itemTempoReference(clip, at: section.start, program: program)
        }
    }
}

private struct TimelineContentKey: Hashable {
    let revision: UInt64
    let songID: UUID?
    let projectID: UUID?
    let hiddenTracks: Set<UUID>
    init(revision: UInt64, songID: UUID?, projectID: UUID?, hiddenTracks: Set<UUID>) {
        self.revision = revision; self.songID = songID; self.projectID = projectID; self.hiddenTracks = hiddenTracks
    }
    init(_ key: TimelineRenderKey) {
        revision = key.revision; songID = key.songID
        projectID = key.projectID; hiddenTracks = key.hiddenTracks
    }
}

/// Use committed content, including hidden tracks, to keep edge scrolling
/// from increasing its own limit during a drag.
@MainActor final class TimelineScrollEndCache {
    private struct Key: Equatable {
        let project: UUID
        let song: UUID
        let revision: UInt64
    }
    private var key: Key?
    private var value = 0.0
    private var rulerSections: [TimelineTempoSection]?

    func end(for song: Song, project: UUID, revision: UInt64) -> Double {
        let next = Key(project: project, song: song.id, revision: revision)
        if key != next {
            value = song.timelineScrollEnd
            rulerSections = nil
            key = next
        }
        return value
    }

    func sections(for song: Song, project: UUID, revision: UInt64) -> [TimelineTempoSection] {
        let extent = end(for: song, project: project, revision: revision)
        if let rulerSections { return rulerSections }
        let sections = song.tempoSections(until: extent)
        rulerSections = sections
        return sections
    }
}

/// Drag previews reorder items and can move them between tracks. Editing
/// callbacks must resolve the original snapshot by ID, never by preview indices.
@MainActor private final class TimelineItemSourceCache {
    struct Location { let track: Int; let clip: Int }
    private var key: TimelineContentKey?
    private var tracks: [Track] = []
    private var value: [UUID: Location] = [:]
    private var itemEdges: [(time: Double, id: UUID)]?
    func locations(song: Song, key: TimelineRenderKey) -> [UUID: Location] {
        locations(song: song, key: TimelineContentKey(key))
    }
    func locations(song: Song, key next: TimelineContentKey) -> [UUID: Location] {
        if self.key == next, tracks.count == song.tracks.count,
           zip(tracks, song.tracks).allSatisfy({ $0.id == $1.id && $0.clips == $1.clips }) { return value }
        var locations: [UUID: Location] = [:]
        for (track, source) in song.tracks.enumerated() {
            for (clip, item) in source.clips.enumerated() {
                locations[item.id] = Location(track: track, clip: clip)
            }
        }
        self.key = next; tracks = song.tracks; value = locations; itemEdges = nil
        return locations
    }
    func nearestEdges(to time: Double, excluding: Set<UUID>, song: Song, key: TimelineContentKey) -> [Double] {
        _ = locations(song: song, key: key)
        if itemEdges == nil {
            itemEdges = song.tracks.flatMap { track in
                track.clips.flatMap { [($0.startTime, $0.id), ($0.startTime + $0.duration, $0.id)] }
            }.sorted { $0.0 < $1.0 }
        }
        guard let itemEdges else { return [] }
        var lower = 0, upper = itemEdges.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if itemEdges[middle].time < time { lower = middle + 1 } else { upper = middle }
        }
        var neighbors: [Double] = []
        if let before = itemEdges[..<lower].reversed().first(where: { !excluding.contains($0.id) }) {
            neighbors.append(before.time)
        }
        if let after = itemEdges[lower...].first(where: { !excluding.contains($0.id) }) {
            neighbors.append(after.time)
        }
        return neighbors
    }
}

@MainActor private final class TimelineRenderMetadataCache {
    private var key: TimelineContentKey?
    private var value: TimelineRenderMetadata?
    func metadata(song: Song, key: TimelineRenderKey, audibilityTracks: [Track]? = nil) -> TimelineRenderMetadata {
        let audible = TrackHierarchy.soloAudibleTracks(audibilityTracks ?? song.tracks)
        let contentKey = TimelineContentKey(key)
        if self.key == contentKey, let value, value.matches(song), value.soloAudibleTracks == audible { return value }
        let previous = self.key == contentKey ? self.value : nil
        let value = TimelineRenderMetadata(song: song, audibilityTracks: audibilityTracks, previous: previous)
        self.key = contentKey; self.value = value
        return value
    }
}

/// During a gain or fade gesture only this bounded surface is invalidated. The base grid,
/// headers, mixer and lane geometry keep their existing render and layout.
private struct ItemWaveformPreviewOverlay: View {
    @AppStorage(TimelineAppearanceDefaults.invertWaveformColorsKey) private var invertWaveformColors = TimelineAppearanceDefaults.invertWaveformColors
    @TimelineColor(.background) private var backgroundColor
    @ObservedObject var preview: ItemWaveformPreview
    @ObservedObject private var metalRenderer = MetalWaveformRenderer.shared
    let visibleRect: CGRect
    let song: Song
    let rows: TrackRowLayout
    let selectionLayout: GridSelectionLayout
    let renderKey: TimelineRenderKey
    let rulerHeight: CGFloat
    let extent: Double
    let selectedClips: Set<UUID>
    let mediaDirectory: URL?
    var documentWidth: CGFloat? = nil
    let renderMetadata: TimelineRenderMetadata
    var nativeGainItems: Set<UUID> = []
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        if let state = preview.state {
            let ids = state.gain == nil ? state.ids : state.ids.subtracting(nativeGainItems)
            ForEach(ids.sorted { $0.uuidString < $1.uuidString }, id: \.self) { previewID in
                previewItem(state, id: previewID)
            }
        }
    }
    @ViewBuilder private func previewItem(_ state: ItemWaveformPreview.State, id: UUID) -> some View {
        if let item = selectionLayout.item(id: id, pixelsPerSecond: 1),
           let index = item.trackIndex, let clipIndex = item.clipIndex,
           song.tracks.indices.contains(index), song.tracks[index].clips.indices.contains(clipIndex) {
            let source = song.tracks[index].clips[clipIndex]
            let track = song.tracks[index]
            let y = rulerHeight + rows.offsets[index] + rows.itemLaneOffset(source.id, track: index) + GridSelectionItem.verticalInset
            let height = rows.itemLaneHeight(source.id, track: index) - 2 * GridSelectionItem.verticalInset
            let clip = state.applying(to: source)
            let silenced = renderMetadata.isSilenced(track) || source.muted == true
            TimelineWaveformReadinessLayer(observesWaveforms: !MetalWaveformRenderer.isSupported) { waveformRevision in
            ViewportTimelineCanvas(visibleRect: visibleRect, synchronized: true, documentWidth: documentWidth, diagnosticName: "waveform-preview", identity: TimelineTileIdentity(renderKey: renderKey, extent: extent, light: colorScheme == .light, trackHeights: rows.heights, waveformPreview: state, waveformRevision: waveformRevision, mediaDirectory: mediaDirectory, gridStyle: [backgroundColor, invertWaveformColors ? 1 : 0])) { context, size, tile, waveformOwner in
                let scale = size.width / extent
                let rect = CGRect(x: clip.startTime * scale + 1, y: y, width: max(2, clip.duration * scale - 2), height: height)
                let originalRect = CGRect(x: source.startTime * scale + 1, y: y, width: max(2, source.duration * scale - 2), height: height)
                guard rect.union(originalRect).intersects(tile) else { return }
                // Restore the opaque backing under this one item before repainting
                // its translucent fill, so the original waveform never shows through.
                let path = Path(roundedRect: originalRect, cornerRadius: 3)
                context.fill(path, with: .color(Color(hex: UInt32(backgroundColor))))
                let clickTiming = track.kind == .click ? renderMetadata.sections(until: song.duration) : []
                drawTimelineItem(clip, track: track, title: renderMetadata.itemTitle(for: clip, track: track), rect: rect, selected: selectedClips.contains(source.id), silenced: silenced, scale: scale, tile: tile, context: &context, mediaDirectory: mediaDirectory, tempoSegments: (renderMetadata.affectsAudio || clip.elasticPoints?.isEmpty == false) && (!MetalWaveformRenderer.isSupported || clip.loopLength != nil) ? renderMetadata.fragments(for: clip, preview: true) : nil, waveformOwner: waveformOwner, drawWaveform: !MetalWaveformRenderer.isSupported, clickTiming: clickTiming, invertWaveformColors: invertWaveformColors, stackedOverlap: rows.lanes[index].hasStackedOverlap(source.id), song: song)
            }.overlay(alignment: .topLeading) {
                if MetalWaveformRenderer.isSupported, let mediaDirectory {
                    TimelineMetalWaveformLayer(visibleRect: visibleRect, song: song, rows: rows, renderKey: renderKey,
                        rulerHeight: rulerHeight, extent: extent, selectedClips: selectedClips,
                        mediaDirectory: mediaDirectory, documentWidth: documentWidth, preview: clip, metadata: renderMetadata)
                }
            }
            }
        }
    }
}

private func fadedTimelineWaveform(_ source: Path, clip: AudioClip, middle: CGFloat, scale: Double, origin: CGFloat = 0) -> Path {
    guard (clip.fadeIn ?? 0) > 0 || (clip.fadeOut ?? 0) > 0 else { return source }
    var result = Path(), previous: CGPoint?
    func faded(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x, y: middle + (point.y - middle) * clip.fadeGain(at: (point.x + origin) / scale))
    }
    source.forEach { element in
        switch element {
        case .move(to: let point): result.move(to: faded(point)); previous = point
        case .line(to: let point):
            if let start = previous {
                // Cached flat segments may span an entire item. Subdivide only
                // their visible drawing so nonlinear fades retain their shape.
                let steps = max(1, Int(ceil(abs(point.x - start.x) / 0.5)))
                for step in 1...steps {
                    let t = Double(step) / Double(steps)
                    result.addLine(to: faded(CGPoint(x: start.x + (point.x - start.x) * t, y: start.y + (point.y - start.y) * t)))
                }
            } else { result.move(to: faded(point)) }
            previous = point
        case .closeSubpath: result.closeSubpath(); previous = nil
        case .quadCurve(to: let p, control: let c): result.addQuadCurve(to: faded(p), control: faded(c)); previous = p
        case .curve(to: let p, control1: let a, control2: let b): result.addCurve(to: faded(p), control1: faded(a), control2: faded(b)); previous = p
        }
    }
    return result
}

private func drawTimelineAudioWaveform(_ clip: AudioClip, url: URL, rect: CGRect, waveTop: CGFloat, scale: Double, tile: CGRect, waveColor: Color, context: inout GraphicsContext, waveformOwner: TimelineAudioWaveform.PresentationStore? = nil) {
    // A fixed vertical tile may contain only this item's name strip, or only
    // one stereo channel. Avoid preparing/stroking geometry clipped away by
    // the tile; retain a pixel of margin for antialiasing at its boundary.
    let visibleTile = tile.insetBy(dx: 0, dy: -1)
    let waveRect = CGRect(x: rect.minX, y: waveTop, width: rect.width, height: max(0, rect.maxY - waveTop - 2))
    guard waveRect.intersects(visibleTile) else { return }
    let cache = TimelineAudioWaveform.shared
    guard let header = cache.header(url, refresh: clip.recordingLane != nil), header.channels > 0 else { return }
    // Keep vertices near the viewport origin even at sample-level zoom far into
    // a show. Large absolute coordinates lose precision in GPU tessellation.
    var drawingContext = context
    drawingContext.translateBy(x: tile.minX, y: 0)
    let localRect = rect.offsetBy(dx: -tile.minX, dy: 0)
    let mode = clip.channelMode ?? 0
    let displayChannels = (mode == 0 || mode == 4) ? header.channels : 1
    func sourceChannel(_ channel: Int) -> Int { mode == 1 ? 0 : mode == 2 ? min(1, header.channels - 1) : mode == 3 && header.channels > 1 ? header.channels : mode == 4 && header.channels > 1 && channel < 2 ? 1 - channel : channel }
    let height = max(0, rect.maxY - waveTop - 2) / CGFloat(displayChannels)
    let rate = clip.audioRate
    let sourceScale = scale / rate
    // A close view uses a fine sample curve; compressed views keep their wider
    // stroke. Source scale includes playback rate, matching the Metal renderer.
    let waveStroke = TimelineWaveformStrokeStyle.lineWidth(sampleRate: header.rate, pixelsPerSecond: sourceScale)
    let first = max(clip.startTime, Double(max(rect.minX, tile.minX) / scale))
    let last = min(clip.startTime + clip.duration, Double(min(rect.maxX, tile.maxX) / scale))
    guard last > first else { return }
    if let length = clip.loopLength, length > 0, length * sourceScale < 1 {
        // Repetitions smaller than a pixel form a continuous band. Inspect one
        // period's real audio once, rather than iterating every repetition.
        let loopStart = max(0, clip.loopStart ?? 0)
        let loopEnd = min(Double(header.frames) / header.rate, loopStart + length)
        let loopScale = 128 / length
        let loopStep = TimelineAudioWaveform.step(rate: header.rate, pixelsPerSecond: loopScale)
        let loopSpan = TimelineAudioWaveform.span(step: loopStep)
        let firstBlock = Int(loopStart * header.rate) / loopSpan
        let lastBlock = max(firstBlock, Int(max(loopStart, loopEnd - 1 / header.rate) * header.rate) / loopSpan)
        let geometries = (firstBlock...lastBlock).compactMap { cache.geometry(url, header: header, block: $0, pixelsPerSecond: loopScale) }
        for channel in 0..<displayChannels {
            let channelRect = CGRect(x: rect.minX, y: waveTop + height * CGFloat(channel) + 0.5, width: rect.width, height: max(0, height - 1))
            guard channelRect.intersects(visibleTile) else { continue }
            var minimum: CGFloat = 0, maximum: CGFloat = 0
            for geometry in geometries where sourceChannel(channel) < geometry.paths.count {
                geometry.paths[sourceChannel(channel)].forEach { element in
                    let point: CGPoint
                    switch element {
                    case .move(to: let p), .line(to: let p): point = p
                    default: return
                    }
                    let source = Double(geometry.start) / header.rate + point.x
                    guard source >= loopStart - Double(loopStep) / header.rate, source <= loopEnd else { return }
                    minimum = min(minimum, point.y); maximum = max(maximum, point.y)
                }
            }
            let middle = waveTop + height * (CGFloat(channel) + 0.5)
            let amplitude = WaveformAmplitude.fullScale(channelHeight: height) * WaveformAmplitude.gain(item: clip.gain, normalization: clip.normalizationGain, maximumItemGain: AudioClip.maximumGain, inverted: clip.phaseInverted == true) * WaveformAmplitude.panGain(clip.pan, channel: channel, channels: displayChannels)
            var waveContext = drawingContext
            waveContext.clip(to: Path(roundedRect: localRect, cornerRadius: 3))
            waveContext.clip(to: Path(channelRect.offsetBy(dx: -tile.minX, dy: 0)))
            let band = CGRect(x: first * scale - tile.minX, y: middle + min(minimum * amplitude, maximum * amplitude), width: (last - first) * scale, height: max(0.5, (maximum - minimum) * abs(amplitude)))
            waveContext.fill(fadedTimelineWaveform(Path(band), clip: clip, middle: middle, scale: scale, origin: tile.minX), with: .color(waveColor))
        }
        return
    }
    var position = first
    // One visible interval may cross a repeated source boundary.
    while position < last {
        let relativeSource = clip.sourceOffset + (position - clip.startTime) * rate
        let source: Double, end: Double
        if let length = clip.loopLength, length > 0 {
            let origin = clip.loopStart ?? 0
            let rawPhase = ((relativeSource - origin).truncatingRemainder(dividingBy: length) + length).truncatingRemainder(dividingBy: length)
            let tolerance = min(length * 1e-6, max(abs(position).ulp * rate * 8, abs(relativeSource).ulp * 8, length.ulp * 8))
            let phase = rawPhase <= tolerance || length - rawPhase <= tolerance ? 0 : rawPhase
            source = origin + phase
            end = min(last, position + (length - phase) / rate)
        } else { source = relativeSource; end = last }
        guard end > position else { break }
        let sourceEnd = min(Double(header.frames) / header.rate, source + (end - position) * rate)
        let segment = CGRect(x: position * scale, y: waveTop, width: (end - position) * scale, height: max(0, rect.maxY - waveTop - 2))
        if sourceEnd > source {
            let repetition = clip.loopLength.flatMap { $0 > 0 ? floor((relativeSource - (clip.loopStart ?? 0)) / $0) : nil } ?? 0
            let presentationID = "\(clip.startTime):\(clip.sourceOffset):\(rect.minY):\(tile.minX):\(tile.minY):\(repetition)"
            let sourcePadding = min(2, (sourceEnd - source) / 2)
            let loopStart = clip.loopStart ?? 0
            let requestStart = max(clip.loopLength == nil ? 0 : loopStart, source - sourcePadding)
            let requestEnd = min(Double(header.frames) / header.rate,
                                 clip.loopLength.map { loopStart + $0 } ?? .infinity,
                                 sourceEnd + sourcePadding)
            let familyID = "\(clip.id):\(clip.startTime):\(clip.sourceOffset):\(rect.minY):\(repetition)"
            let layers = cache.drawingLayers(url, header: header, start: requestStart, end: requestEnd,
                                             pixelsPerSecond: sourceScale, presentationID: presentationID, familyID: familyID, owner: waveformOwner)
            for channel in 0..<displayChannels {
                    let channelRect = CGRect(x: rect.minX, y: waveTop + height * CGFloat(channel) + 0.5, width: rect.width, height: max(0, height - 1))
                    guard channelRect.intersects(visibleTile) else { continue }
                    let middle = waveTop + height * (CGFloat(channel) + 0.5)
                    let amplitude = WaveformAmplitude.fullScale(channelHeight: height) * WaveformAmplitude.gain(item: clip.gain, normalization: clip.normalizationGain, maximumItemGain: AudioClip.maximumGain, inverted: clip.phaseInverted == true) * WaveformAmplitude.panGain(clip.pan, channel: channel, channels: displayChannels)
                    var waveContext = drawingContext
                    waveContext.clip(to: Path(roundedRect: localRect, cornerRadius: 3))
                    waveContext.clip(to: Path(segment.offsetBy(dx: -tile.minX, dy: 0)))
                    waveContext.clip(to: Path(channelRect.offsetBy(dx: -tile.minX, dy: 0)))
                    // Composite the cached resolutions inside one isolated layer.
                    // Additive premultiplied coverage keeps the ink unchanged where
                    // both curves overlap; normal alpha-over would darken it.
                    func strokeLayers(_ blended: inout GraphicsContext) {
                        for layer in layers {
                            let drawing = layer.drawing
                            guard sourceChannel(channel) < drawing.cgPaths.count else { continue }
                            let x = position * scale - tile.minX + (Double(drawing.origin) / header.rate - source) * sourceScale
                            var transform = CGAffineTransform(a: sourceScale, b: 0, c: 0, d: amplitude, tx: x, ty: middle)
                            let transformed = Path(drawing.cgPaths[sourceChannel(channel)].copy(using: &transform) ?? drawing.cgPaths[sourceChannel(channel)])
                            let wave = fadedTimelineWaveform(transformed, clip: clip, middle: middle, scale: scale, origin: tile.minX)
                            blended.opacity = layer.opacity
                            blended.stroke(wave, with: .color(waveColor), style: StrokeStyle(lineWidth: waveStroke, lineCap: .round, lineJoin: .round))
                        }
                    }
                    if layers.count == 1 { strokeLayers(&waveContext) }
                    else {
                        waveContext.drawLayer { blended in
                            blended.blendMode = .plusLighter
                            strokeLayers(&blended)
                        }
                    }
                    // Keep the straight channel centerline; it is not a
                    // simplified substitute for the source waveform.
                    var center = Path()
                    center.move(to: CGPoint(x: segment.minX - tile.minX, y: middle)); center.addLine(to: CGPoint(x: segment.maxX - tile.minX, y: middle))
                    waveContext.stroke(center, with: .color(waveColor.opacity(0.5)), lineWidth: 0.5)
            }
        }
        position = end
    }
}

private enum TimelineItemGlyphs {
    static let mute: Path = {
        var glyph = Path()
        glyph.move(to: CGPoint(x: 0, y: 7)); glyph.addLine(to: .zero)
        glyph.addLine(to: CGPoint(x: 3.5, y: 4)); glyph.addLine(to: CGPoint(x: 7, y: 0))
        glyph.addLine(to: CGPoint(x: 7, y: 7))
        return glyph
    }()
    static let fx: Path = {
        var glyph = Path()
        glyph.move(to: CGPoint(x: 0, y: 7)); glyph.addLine(to: .zero); glyph.addLine(to: CGPoint(x: 4, y: 0))
        glyph.move(to: CGPoint(x: 0, y: 3)); glyph.addLine(to: CGPoint(x: 3.5, y: 3))
        glyph.move(to: CGPoint(x: 6, y: 0)); glyph.addLine(to: CGPoint(x: 12, y: 7))
        glyph.move(to: CGPoint(x: 12, y: 0)); glyph.addLine(to: CGPoint(x: 6, y: 7))
        return glyph
    }()
}
private func drawTimelineItem(_ clip: AudioClip, track: Track, title: String, rect: CGRect, selected: Bool, silenced: Bool, scale: Double, tile: CGRect, context: inout GraphicsContext, mediaDirectory: URL? = nil, tempoSegments: [AudioClip]? = nil, missingAudio: Bool = false, waveformOwner: TimelineAudioWaveform.PresentationStore? = nil, drawWaveform: Bool = true, clickTiming: [TimelineTempoSection] = [], invertWaveformColors: Bool = false, stackedOverlap: Bool = false, song: Song? = nil) {
    let color = silenced ? Color(white: selected ? 0.7 : 0.55) : JarasTheme.track(track, emphasized: selected)
    let compact = rect.width < 20
    var path = compact ? Path(rect) : Path(roundedRect: rect, cornerRadius: 3)
    if clip.loopLength != nil {
        // Screen-point dimensions stay visible at every horizontal zoom level.
        let halfWidth: CGFloat = 4, depth: CGFloat = min(5, rect.height / 3)
        let radius: CGFloat = compact ? 0 : 3
        let visible = max(clip.startTime, Double((tile.minX - halfWidth) / scale))...max(clip.startTime, Double((tile.maxX + halfWidth) / scale))
        let seams = ClipRepetitionBoundaries.positions(clip: clip, fragments: tempoSegments ?? [clip], visible: visible, minimumSpacing: 10 / scale)
        path = Path()
        path.move(to: CGPoint(x: rect.minX + radius, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - radius, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + radius), control: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - radius))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - radius, y: rect.maxY), control: CGPoint(x: rect.maxX, y: rect.maxY))
        for boundary in Array(seams).reversed() {
            let x = CGFloat(boundary * scale)
            guard x > rect.minX + radius, x < rect.maxX - radius else { continue }
            path.addLine(to: CGPoint(x: min(rect.maxX - radius, x + halfWidth), y: rect.maxY))
            path.addLine(to: CGPoint(x: x, y: rect.maxY - depth))
            path.addLine(to: CGPoint(x: max(rect.minX + radius, x - halfWidth), y: rect.maxY))
        }
        path.addLine(to: CGPoint(x: rect.minX + radius, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.maxY - radius), control: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + radius))
        path.addQuadCurve(to: CGPoint(x: rect.minX + radius, y: rect.minY), control: rect.origin)
        path.closeSubpath()
    }
    defer {
        if selected {
            context.stroke(path, with: .color(.black), lineWidth: 0.8)
            context.stroke(path, with: .color(Color(hex: 0x80ff9c)), lineWidth: 0.7)
        }
    }
    let inverted = invertWaveformColors && !silenced && TimelineItemWaveformColors.hasWaveform(clip, track: track)
    context.fill(path, with: .color(inverted ? TimelineItemWaveformColors.invertedBackground : color))
    if !compact {
        if !selected { context.stroke(path, with: .color(color.opacity(0.75)), lineWidth: 0.6) }
    }
    var titleContext = context
    if !compact {
    titleContext.clip(to: path)
    #if !os(macOS)
    if stackedOverlap {
        let band = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: min(GridSelectionItem.headerHeight, rect.height))
        let headerColor = selected ? Color(white: GridSelectionItem.selectedHeaderWhite) : Color(hex: GridSelectionItem.stackedHeaderColor)
        titleContext.fill(Path(band), with: .color(headerColor))
    }
    let titleInk: Color = stackedOverlap || TimelineItemWaveformColors.usesBlackTitle(trackColor: track.color ?? JarasTheme.roleHex(track.role),
        selected: selected, silenced: silenced, inverted: inverted) ? .black : .white
    if !clip.isTeleprompterLyric(on: track), rect.height > GridSelectionItem.headerHeight {
        let divider = CGRect(x: rect.minX, y: rect.minY + GridSelectionItem.headerHeight - 1,
                             width: rect.width, height: 1)
        titleContext.fill(Path(divider), with: .color(titleInk.opacity(GridSelectionItem.headerDividerOpacity)))
    }
    let titleInset: CGFloat = 2
    drawTimelineName(title, in: CGRect(x: rect.minX + titleInset, y: rect.minY, width: max(0, rect.width - titleInset), height: min(GridSelectionItem.headerHeight, rect.height)), color: titleInk, visibleRect: tile, fontSize: GridSelectionItem.headerFontSize, context: &context)
    #endif
    }
    if rect.height <= 26 { return } // Collapsed tracks show only the item bar.
    if let midi = clip.midi {
        let body = CGRect(x: rect.minX, y: rect.minY + GridSelectionItem.bodyInset, width: rect.width, height: max(0, rect.height - GridSelectionItem.bodyInset - 2))
        var ink = context; ink.clip(to: Path(body.intersection(tile)))
        let low = max(0, (midi.notes.map(\.pitch).min() ?? 60) - 2), high = min(127, (midi.notes.map(\.pitch).max() ?? 72) + 2)
        let step = body.height / CGFloat(max(12, high - low + 1))
        for note in (tempoSegments ?? [clip]).flatMap({ $0.midiDisplayNotes() }) {
            let rectangle = CGRect(x: note.start * scale, y: body.maxY - CGFloat(note.pitch - low + 1) * step,
                                   width: max(1, (note.end - note.start) * scale), height: max(1, step * 0.75))
            if rectangle.intersects(tile) { ink.fill(Path(rectangle), with: .color(.white.opacity(silenced ? 0.45 : 0.85))) }
        }
        return
    }
    if missingAudio {
        let body = CGRect(x: rect.minX, y: rect.minY + GridSelectionItem.headerHeight, width: rect.width, height: max(0, rect.height - GridSelectionItem.headerHeight))
        if body.height >= 12 { drawTimelineName(JarasLocalization.string("Not found"), in: body, visibleRect: tile, centered: true, context: &context) }
        return
    }
    let rgb = TrackNameContrast.components(track.color ?? JarasTheme.roleHex(track.role), emphasized: selected)
    let luminance = 0.2126 * rgb.red + 0.7152 * rgb.green + 0.0722 * rgb.blue
    // Audio and generated Click items share the selected waveform appearance.
    let waveColor = inverted ? Color(red: rgb.red, green: rgb.green, blue: rgb.blue).opacity(silenced ? 0.55 : 1) : TimelineItemWaveformColors.normal
    if track.kind == .click && !clip.isProjectionMedia {
        let body = CGRect(x: rect.minX, y: rect.minY + GridSelectionItem.bodyInset, width: rect.width, height: max(0, rect.height - GridSelectionItem.bodyInset - 2))
        let visible = body.intersection(tile)
        guard !visible.isEmpty else { return }
        var wave = Path()
        let middle = body.midY, amplitude = body.height * 0.45
        let pulses = ClickTrackProgram.visibleBeats(sections: clickTiming, start: clip.startTime, end: clip.startTime + clip.duration,
            visibleStart: Double(visible.minX) / scale, visibleEnd: Double(visible.maxX) / scale, pixelsPerSecond: scale, doubled: clip.clickDouble == true, rate: clip.clickRate)
        for time in pulses {
            let x = CGFloat(time * scale)
            let tail = max(1, min(CGFloat(0.08 * scale), 16))
            wave.move(to: CGPoint(x: x, y: middle - amplitude))
            wave.addLine(to: CGPoint(x: x + tail, y: middle))
            wave.addLine(to: CGPoint(x: x, y: middle + amplitude))
            wave.closeSubpath()
        }
        var waveContext = context; waveContext.clip(to: Path(visible))
        waveContext.fill(wave, with: .color(waveColor))
        return
    }
    let fileWaveform = clip.audioMedia(on: track) != nil
    if (track.kind == .timecode && !clip.isProjectionMedia) || (track.kind == .video && !fileWaveform) {
        let body = CGRect(x: rect.minX, y: rect.minY + GridSelectionItem.headerHeight, width: rect.width, height: max(0, rect.height - GridSelectionItem.headerHeight))
        if body.height >= 12 {
            let fileExtension = URL(fileURLWithPath: clip.audioFile?.path ?? "").pathExtension
            let isImage = UTType(filenameExtension: fileExtension)?.conforms(to: .image) == true
            let label = track.kind == .timecode && !clip.isProjectionMedia ? "TIMECODE" : isImage ? JarasLocalization.string("Image") : "VIDEO"
            drawTimelineName(label, in: body, visibleRect: tile, centered: true, context: &context)
        }
        return
    }
    if track.kind.isText && !clip.isProjectionMedia {
        if let text = clip.text, !text.isEmpty, rect.width > 16, rect.height > 26 {
            let topInset: CGFloat = clip.isTeleprompterLyric(on: track) ? 2 : GridSelectionItem.headerHeight
            let textRect = CGRect(x: rect.minX + 5, y: rect.minY + topInset, width: rect.width - 10, height: rect.height - topInset - 3)
            if compact { titleContext.clip(to: path) }
            titleContext.clip(to: Path(textRect))
            let preview = TeleprompterChordNotation.gridPreview(text, at: clip.startTime, in: song)
            titleContext.draw(ItemTextColors.view(preview, fallback: .black).font(.jarasSystem(size: 12, weight: .semibold)), in: textRect)
        }
        return
    }
    guard drawWaveform || !fileWaveform || mediaDirectory == nil else { return }
    let waveTop = rect.minY + min(GridSelectionItem.bodyInset, rect.height)
    if fileWaveform, let mediaDirectory, let file = clip.audioFile ?? track.audioFile {
        for fragment in tempoSegments ?? [clip] {
            var waveformContext = context
            waveformContext.clip(to: path)
            drawTimelineAudioWaveform(fragment, url: mediaDirectory.projectMedia(file.path), rect: rect, waveTop: waveTop, scale: scale, tile: tile, waveColor: waveColor, context: &waveformContext, waveformOwner: waveformOwner)
        }
    } else {
    var channels = clip.waveformChannels.flatMap { $0.isEmpty ? nil : $0 } ?? [clip.waveform]
    if clip.channelMode == 4, channels.count > 1 { channels.swapAt(0, 1) }
    let channelHeight = max(1, rect.maxY - waveTop - 2) / CGFloat(channels.count)
    for (channel, peaks) in channels.enumerated() {
    var wave = Path()
    // Full-scale PCM reaches this channel’s boundary; gain is not normalized visually.
    let middle = waveTop + channelHeight * (CGFloat(channel) + 0.5), amplitude = WaveformAmplitude.fullScale(channelHeight: channelHeight) * WaveformAmplitude.gain(item: clip.gain, normalization: clip.normalizationGain, maximumItemGain: AudioClip.maximumGain, inverted: clip.phaseInverted == true) * WaveformAmplitude.panGain(clip.pan, channel: channel, channels: channels.count)
    wave.move(to: CGPoint(x: max(rect.minX, tile.minX), y: middle))
    wave.addLine(to: CGPoint(x: min(rect.maxX, tile.maxX), y: middle))
    if !peaks.isEmpty, let loopLength = clip.loopLength, loopLength > 0 {
        let firstX = max(rect.minX, tile.minX), lastX = min(rect.maxX, tile.maxX)
        for x in stride(from: firstX, through: lastX, by: 1.5) {
            let source = clip.sourceOffset - (clip.loopStart ?? 0) + (Double(x / scale) - clip.startTime) * clip.audioRate
            let phase = ((source.truncatingRemainder(dividingBy: loopLength) + loopLength).truncatingRemainder(dividingBy: loopLength)) / loopLength
            let peak = peaks[min(peaks.count - 1, Int(phase * Double(peaks.count)))]
            wave.move(to: CGPoint(x: x, y: middle - peak * amplitude)); wave.addLine(to: CGPoint(x: x, y: middle + peak * amplitude))
        }
    } else if !peaks.isEmpty {
        appendTimelineWaveform(peaks, rect: rect, middle: middle, amplitude: amplitude, tile: tile, path: &wave)
    }
    var waveContext = context
    waveContext.clip(to: path)
    waveContext.clip(to: Path(CGRect(x: rect.minX, y: waveTop + channelHeight * CGFloat(channel) + 0.5, width: rect.width, height: max(0, channelHeight - 1))))
    waveContext.stroke(fadedTimelineWaveform(wave, clip: clip, middle: middle, scale: scale), with: .color(waveColor), lineWidth: 1)
    }
    }

}

#if os(macOS)
import AppKit
struct MixerResizeHandle: NSViewRepresentable {
    let width: CGFloat
    let maximum: CGFloat
    var minimum: CGFloat = 0
    var direction: CGFloat = 1
    var scrollController: SidebarScrollController? = nil
    var showsScrollRail = true
    var showsRail = true
    var maximumResizeFrequency: Double = 0
    var retainsTimelineCoverage = false
    var onCancel: (() -> Void)? = nil
    var onStart: () -> Void = {}
    var onToggle: () -> Void = {}
    var onEnd: (CGFloat) -> Void = { _ in }
    let onResize: (CGFloat) -> Void
    func makeNSView(context: Context) -> MixerDividerView {
        let view = MixerDividerView()
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.splitter)
        view.setAccessibilityLabel("Resize mixer")
        return view
    }
    func updateNSView(_ view: MixerDividerView, context: Context) {
        view.columnWidth = width
        view.maximum = maximum
        view.minimum = minimum
        view.maximumResizeFrequency = maximumResizeFrequency
        view.onResize = onResize
        view.direction = direction
        view.scrollController = scrollController
        view.showsScrollRail = showsScrollRail
        view.showsRail = showsRail
        view.retainsTimelineCoverage = retainsTimelineCoverage
        view.onCancel = onCancel
        view.onStart = onStart
        view.onToggle = onToggle
        view.onEnd = onEnd
    }
}
final class MixerDividerView: NSView {
    private let layoutProfile = TimelineLayoutDiagnostics.make("divider-input")
    var maximumResizeFrequency: Double = 0
    private var resizeTimer: Timer?
    private var pendingResizeWidth: CGFloat?
    private var lastResizeTime: TimeInterval?
    private func cancelPendingResize() {
        resizeTimer?.invalidate(); resizeTimer = nil; pendingResizeWidth = nil
    }
    private func commitPendingResize() {
        resizeTimer?.invalidate(); resizeTimer = nil
        guard let width = pendingResizeWidth else { return }
        pendingResizeWidth = nil; lastResizeTime = ProcessInfo.processInfo.systemUptime
        layoutProfile?.event("resize-commit", view: self, value: Double(width))
        onResize?(width)
    }
    private func scheduleResize(_ width: CGFloat) {
        pendingResizeWidth = width
        let interval = maximumResizeFrequency > 0 ? 1 / maximumResizeFrequency : 0
        let elapsed = lastResizeTime.map { ProcessInfo.processInfo.systemUptime - $0 } ?? .infinity
        guard interval > 0, elapsed < interval else { commitPendingResize(); return }
        guard resizeTimer == nil else { return }
        let timer = Timer(timeInterval: interval - elapsed, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.commitPendingResize() }
        }
        resizeTimer = timer; RunLoop.main.add(timer, forMode: .common)
    }
    var columnWidth: CGFloat = 138
    var maximum: CGFloat = 486.5
    var minimum: CGFloat = 0
    var direction: CGFloat = 1
    var onStart: (() -> Void)?
    var onToggle: (() -> Void)?
    var onEnd: ((CGFloat) -> Void)?
    var onCancel: (() -> Void)?
    var retainsTimelineCoverage = false
    private var trackingCancellationObservers: [NSObjectProtocol] = []
    var scrollController: SidebarScrollController? {
        didSet {
            guard oldValue !== scrollController else { return }
            if let scrollObserver { oldValue?.removeObserver(scrollObserver) }
            scrollObserver = scrollController?.observe { [weak self] in self?.refreshIndicator() }
            refreshIndicator()
        }
    }
    private var scrollObserver: UUID?
    private var hoverArea: NSTrackingArea?
    private var pointerCursorMonitor: Any?
    private static weak var pointerCursorOwner: MixerDividerView?
    var showsRail = true { didSet { if oldValue != showsRail { needsDisplay = true } } }
    var showsScrollRail = true { didSet { if oldValue != showsScrollRail { needsDisplay = true } } }
    var scrollIndicatorVisible: Bool { showsScrollRail && scrollController?.metrics.canScroll == true }
    private var latestWidth: CGFloat = 0
    private var resizeLayoutInProgress = false
    var resizeLayout: (() -> Void)?
    var onResize: ((CGFloat) -> Void)?
    private var startingWidth: CGFloat = 0
    private var startingX: CGFloat = 0
    private var startingY: CGFloat = 0
    private var lastScrollDragY: CGFloat = 0
    private var scrollAnchorY: CGFloat = 0
    private var scrollAnchorOffset: CGFloat = 0
    private var scrollMaximum: CGFloat = 0
    private var scrollPerPoint: CGFloat = 0
    private var mouseIsDown = false
    private enum DragAxis { case pending, resize, scroll }
    private var dragAxis = DragAxis.pending
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    var scrollThumbRect: NSRect {
        let metrics = scrollController?.metrics ?? SidebarScrollMetrics()
        guard metrics.canScroll else { return .zero }
        let height = max(0, bounds.height - 4)
        let thumb = min(height, max(24, height * metrics.viewportHeight / max(1, metrics.documentHeight)))
        let travel = height - thumb
        let width = min(6, bounds.width)
        return NSRect(x: bounds.midX - width / 2, y: bounds.minY + 2 + travel * metrics.offset / metrics.maximumOffset, width: width, height: thumb)
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard hoverArea == nil else { return }
        let area = NSTrackingArea(rect: bounds, options: [.cursorUpdate, .mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area); hoverArea = area
    }
    private static let resizeCursor = NSCursor.resizeLeftRight
    override func resetCursorRects() { addCursorRect(visibleRect, cursor: Self.resizeCursor) }
    private func releasePointerCursor() {
        guard Self.pointerCursorOwner === self else { return }
        Self.pointerCursorOwner = nil
        if NSCursor.current == Self.resizeCursor { NSCursor.arrow.set() }
    }
    private func updatePointerCursor(event: NSEvent? = nil) {
        if let owner = Self.pointerCursorOwner, owner.mouseIsDown { return }
        guard let window else { releasePointerCursor(); return }
        let point = convert(event?.locationInWindow ?? window.mouseLocationOutsideOfEventStream, from: nil)
        if !isHiddenOrHasHiddenAncestor && bounds.intersection(visibleRect).contains(point) {
            Self.pointerCursorOwner = self
            Self.resizeCursor.set()
        } else { releasePointerCursor() }
    }
    override func cursorUpdate(with event: NSEvent) { updatePointerCursor(event: event) }
    override func mouseExited(with event: NSEvent) {
        if !mouseIsDown { releasePointerCursor() }
    }
    override func mouseEntered(with event: NSEvent) { updatePointerCursor(event: event) }
    override func mouseMoved(with event: NSEvent) { if !mouseIsDown { updatePointerCursor(event: event) } }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        trackingCancellationObservers.forEach(NotificationCenter.default.removeObserver)
        trackingCancellationObservers.removeAll()
        if window != nil { NativeTimelineOverlayInputRegistration.add(self) }
        if let pointerCursorMonitor { NSEvent.removeMonitor(pointerCursorMonitor); self.pointerCursorMonitor = nil }
        if window == nil {
            cancelTracking()
        } else {
            for name in [NSWindow.didResignKeyNotification, NSWindow.didMiniaturizeNotification] {
                trackingCancellationObservers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    self?.cancelTracking()
                })
            }
            // Tracking exits can be lost when a drag changes hosting/clip bounds.
            // Recheck the actual pointer instead of retaining the resize cursor.
            pointerCursorMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
                guard let self, !self.mouseIsDown, event.window === self.window else { return event }
                self.updatePointerCursor()
                return event
            }
        }
    }
    func cancelTracking() {
        let resizing = mouseIsDown && dragAxis == .resize
        mouseIsDown = false; dragAxis = .pending; cancelPendingResize()
        NativeSidebarResizeActivity.shared.end(owner: self)
        if resizing { onCancel?() }
        releasePointerCursor()
    }
    private func refreshIndicator() { needsDisplay = true }
    private func commitResizeLayout() {
        guard !resizeLayoutInProgress, let content = window?.contentView else { return }
        resizeLayoutInProgress = true
        // Keep immediate native geometry, but let AppKit present once per
        // display frame instead of flushing the whole window per drag event.
        let disabled = CATransaction.disableActions()
        CATransaction.setDisableActions(true)
        defer { CATransaction.setDisableActions(disabled); resizeLayoutInProgress = false }
        if let resizeLayout { resizeLayout(); return }
        // The mixer lives inside its own native workspace host. Commit that
        // boundary without visiting the transport or the sibling setlist host.
        var ancestor = superview
        while let view = ancestor {
            if let boundary = view as? SidebarResizeLayoutBoundary {
                boundary.commitSidebarResizeLayout(); return
            }
            ancestor = view.superview
        }
        content.layoutSubtreeIfNeeded()
    }
    override func draw(_ dirtyRect: NSRect) {
        guard showsRail else { return }
        NSColor(calibratedWhite: 0.18, alpha: 1).setFill()
        NSRect(x: bounds.midX - 2, y: bounds.minY, width: 4, height: bounds.height).fill()
        if scrollIndicatorVisible {
            NSColor(calibratedRed: 0.22, green: 1, blue: 0.55, alpha: 0.25).setFill()
            NSRect(x: bounds.midX - 1, y: bounds.minY, width: 2, height: bounds.height).fill()
            if !scrollThumbRect.isEmpty {
                NSColor(calibratedRed: 0.22, green: 1, blue: 0.55, alpha: 1).setFill()
                NSBezierPath(roundedRect: scrollThumbRect, xRadius: 3, yRadius: 3).fill()
            }
        } else {
            NSColor(calibratedWhite: 0.55, alpha: 1).setFill()
            NSBezierPath(roundedRect: NSRect(x: bounds.midX - 1, y: bounds.midY - 14, width: 2, height: 28), xRadius: 1, yRadius: 1).fill()
        }
    }
    override func mouseDown(with event: NSEvent) {
        cancelPendingResize(); lastResizeTime = nil
        Self.pointerCursorOwner = self
        Self.resizeCursor.set()
        if event.clickCount == 2 {
            mouseIsDown = false; dragAxis = .pending; onToggle?()
            releasePointerCursor(); window?.invalidateCursorRects(for: self); updatePointerCursor()
            return
        }
        mouseIsDown = true
        dragAxis = .pending
        startingWidth = columnWidth
        latestWidth = columnWidth
        startingX = event.locationInWindow.x
        startingY = event.locationInWindow.y
        scrollController?.refresh()
        let metrics = scrollController?.metrics ?? SidebarScrollMetrics()
        lastScrollDragY = 0; scrollAnchorY = 0
        scrollAnchorOffset = metrics.offset; scrollMaximum = metrics.maximumOffset
        let travel = max(0, bounds.height - 4 - scrollThumbRect.height)
        scrollPerPoint = metrics.canScroll && travel > 0 ? metrics.maximumOffset / travel : 0
    }
    override func mouseDragged(with event: NSEvent) {
        updateDrag(with: event)
    }
    private func updateDrag(with event: NSEvent) {
        guard mouseIsDown else { return }
        var location = event.locationInWindow
        if event.type == .leftMouseDragged, NSApp.currentEvent === event {
            // Follow the physical pointer while tracking, even if AppKit has
            // older drag samples queued. A queued release still commits its
            // own exact location; no event is fetched or removed here.
            guard NSEvent.pressedMouseButtons & 1 != 0 else { return }
            location = window?.mouseLocationOutsideOfEventStream ?? location
        }
        let dx = (location.x - startingX) / max(0.01, abs(convert(NSSize(width: 1, height: 1), to: nil).width))
        let dy = (startingY - location.y) / max(0.01, abs(convert(NSSize(width: 1, height: 1), to: nil).height))
        // Lazy Setlist rows can change the estimated document extent during
        // a drag. Recompute the mapping instead of retaining the range from
        // mouseDown, which could strand the thumb before the final songs.
        scrollController?.refresh()
        let metrics = scrollController?.metrics ?? SidebarScrollMetrics()
        let travel = max(0, bounds.height - 4 - scrollThumbRect.height)
        scrollPerPoint = metrics.canScroll && travel > 0 ? metrics.maximumOffset / travel : 0
        if dragAxis == .pending {
            guard max(abs(dx), abs(dy)) >= 3 else { return }
            if showsScrollRail, abs(dy) > abs(dx), scrollPerPoint > 0 { dragAxis = .scroll }
            else if abs(dx) >= abs(dy) {
                dragAxis = .resize
                NativeSidebarResizeActivity.shared.begin(owner: self, retainsTimelineCoverage: retainsTimelineCoverage)
                onStart?()
            }
            else { return }
        }
        if dragAxis == .scroll {
            Self.resizeCursor.set()
            // Apply the pointer destination in this event; AppKit already coalesces drag events.
            // Lazy row measurements may grow the document mid-drag (notably
            // on Monterey). Reusing the initial fraction then moves the list
            // downward even while the pointer moves up. Integrate only new motion.
            if metrics.maximumOffset != scrollMaximum {
                scrollAnchorOffset = metrics.offset; scrollAnchorY = lastScrollDragY
                scrollMaximum = metrics.maximumOffset
            }
            let delta = dy - lastScrollDragY
            lastScrollDragY = dy
            guard abs(delta) > 0.001 else { return }
            let pointerY = convert(location, from: nil).y
            let target = pointerY <= bounds.minY + 2 ? 0
                : pointerY >= bounds.maxY - 2 ? metrics.maximumOffset
                : scrollAnchorOffset + (dy - scrollAnchorY) * scrollPerPoint
            scrollController?.scroll(to: target)
            return
        }
        Self.resizeCursor.set()
        let width = min(maximum, max(minimum, startingWidth + direction * dx))
        latestWidth = width
        layoutProfile?.event("resize-input", view: self, input: event, value: Double(width))
        // Native split frames update immediately; SwiftUI consumes its latest
        // width in the normal display pass. Walking the hosted subtree here
        // repeats that expensive layout for every queued pointer event and
        // prevents the next movement from reaching the divider in time.
        // Publish only the newest width at display cadence. Actual view frames
        // reflow at that width; timeline pixels and divider coordinates never scale.
        scheduleResize(width)
    }
    override func mouseUp(with event: NSEvent) {
        guard mouseIsDown else { return }
        layoutProfile?.event("resize-release", view: self, input: event)
        updateDrag(with: event)
        let finishedAxis = dragAxis
        mouseIsDown = false
        dragAxis = .pending
        if finishedAxis == .resize {
            commitPendingResize()
            NativeSidebarResizeActivity.shared.end(owner: self)
            onEnd?(latestWidth)
            // Persist and clear transient state before the single final layout.
            commitResizeLayout()
        }
        if finishedAxis == .pending && startingWidth == 0 { onToggle?() }
        releasePointerCursor()
        window?.invalidateCursorRects(for: self)
        updatePointerCursor()
    }
    deinit {
        resizeTimer?.invalidate()
        trackingCancellationObservers.forEach(NotificationCenter.default.removeObserver)
        if let pointerCursorMonitor { NSEvent.removeMonitor(pointerCursorMonitor) }
        if let controller = scrollController, let id = scrollObserver {
            Task { @MainActor in controller.removeObserver(id) }
        }
    }
}

#endif

#if os(macOS)
private struct RegionShortcut: NSViewRepresentable {
    let show: ShowController
    let hasDeletionSelection: () -> Bool
    let scrollTimeline: (UInt16) -> Bool
    let moveTrack: (Int) -> Bool
    let delete: () -> Void
    let undo: () -> Void
    let redo: () -> Void
    let create: () -> Void
    let selectAll: () -> Bool
    let copy: () -> Bool
    let move: () -> Bool
    let duplicate: () -> Void
    let paste: () -> Void
    let createMarker: () -> Void
    let createSectionMarker: () -> Void
    let escape: () -> Void
    func makeNSView(context: Context) -> RegionShortcutView { RegionShortcutView() }
    func updateNSView(_ view: RegionShortcutView, context: Context) { view.isCurrentProject = { [weak show] in DesktopProjectTabs.shared.isForeground(show) }; view.hasDeletionSelection = hasDeletionSelection; view.scrollTimeline = scrollTimeline; view.moveTrack = moveTrack; view.escape = escape; view.create = create; view.createMarker = createMarker; view.createSectionMarker = createSectionMarker; view.delete = delete; view.undoEdit = undo; view.redoEdit = redo; view.selectAllItems = selectAll; view.copyItems = copy; view.moveItems = move; view.duplicateItems = duplicate; view.pasteItems = paste }
}
final class RegionShortcutView: NSView {
    private static let owners = NSHashTable<RegionShortcutView>.weakObjects()
    var isCurrentProject: () -> Bool = { true }
    /// Deliver local envelope edits before the shared timeline shortcuts.
    static func envelopeOwnsEditingKey(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, event.window?.firstResponder is AutomationLaneView else { return false }
        if AutomationLaneView.clipboardKey(event) != nil { return true }
        return [51, 117, 53].contains(event.keyCode) &&
            event.modifierFlags.intersection([.shift, .command, .control, .option]).isEmpty
    }
    /// Menu commands and keyboard events must reach the same window-scoped
    /// editor, including when AppKit dispatches a key equivalent before keyDown.
    static func performClipboard(_ key: String) {
        guard let window = NSApp.keyWindow else { return }
        if window.firstResponder is NSTextView || window.firstResponder is NSTextField {
            let selectors = ["c": "copy:", "x": "cut:", "v": "paste:", "a": "selectAll:"]
            if let action = selectors[key] { NSApp.sendAction(NSSelectorFromString(action), to: nil, from: nil) }
            return
        }
        guard window.attachedSheet == nil, window.sheetParent == nil, NSApp.modalWindow == nil,
              !NativeTimelineInputGate.shared.isBlocked(window), ControlMappings.shared.editing == nil else { return }
        if let lane = window.firstResponder as? AutomationLaneView, key == "c" || key == "v" {
            lane.performClipboard(key); return
        }
        guard let owner = owners.allObjects.first(where: { $0.window === window && !$0.isHiddenOrHasHiddenAncestor && $0.isCurrentProject() }) else { return }
        switch key {
        case "a": _ = EditorSelectionRouter.shared.selectAll(in: window)
        case "c": _ = owner.copyItems?()
        case "x": _ = owner.moveItems?()
        case "v": owner.pasteItems?()
        case "d": owner.duplicateItems?()
        default: break
        }
    }

    var hasDeletionSelection: (() -> Bool)?
    var scrollTimeline: ((UInt16) -> Bool)?
    var moveTrack: ((Int) -> Bool)?
    /// Both native event monitors consult the same priority before the setlist.
    /// Window-scoped owners avoid stale selections from another project window.
    static func handleSelectedObjectsDelete(_ event: NSEvent) -> Bool {
        if GridSelectionView.handleHeldElasticDelete(event) { return true }
        guard !envelopeOwnsEditingKey(event), !SetlistKeyView.ownsDelete(event), [51,117].contains(event.keyCode), event.modifierFlags.intersection([.shift,.command,.control,.option]).isEmpty,
              let owner = owners.allObjects.first(where: { $0.window != nil && $0.window === event.window && $0.acceptsDelete && !$0.isHiddenOrHasHiddenAncestor && $0.hasDeletionSelection?() == true }) else { return false }
        if !event.isARepeat { owner.delete?() }
        return true
    }
    // This is a passive keyboard probe; macOS 12/13 may lay it out at zero width.
    private var acceptsDelete: Bool {
        guard isCurrentProject(), let window, window.isKeyWindow, window.attachedSheet == nil,
              !NativeTimelineInputGate.shared.isBlocked(window), ControlMappings.shared.editing == nil else { return false }
        return !(window.firstResponder is NSTextView) && !(window.firstResponder is NSTextField)
    }
    var create: (() -> Void)?
    var createMarker: (() -> Void)?
    var createSectionMarker: (() -> Void)?
    var escape: (() -> Void)?
    var delete: (() -> Void)?
    var undoEdit: (() -> Void)?
    var redoEdit: (() -> Void)?
    var selectAllItems: (() -> Bool)?
    var copyItems: (() -> Bool)?
    var moveItems: (() -> Bool)?
    var pasteItems: (() -> Void)?
    var duplicateItems: (() -> Void)?
    private var monitor: Any?
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        Self.owners.remove(self)
        guard window != nil else { return }
        Self.owners.add(self)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if Self.envelopeOwnsEditingKey(event) { return event }
            if LibraryKeyboardArea.handle(event) { return nil }
            guard let self, event.window === self.window, self.window?.isKeyWindow == true,
                  !self.isHiddenOrHasHiddenAncestor, self.isCurrentProject(),
                  self.window?.attachedSheet == nil,
                  !NativeTimelineInputGate.shared.isBlocked(self.window),
                  !(self.window?.firstResponder is NSTextView), !(self.window?.firstResponder is NSTextField) else { return event }
            let flags = event.modifierFlags.intersection([.shift, .command, .control, .option])
            if event.keyCode == 53, flags.isEmpty, NativeTimelineInputGate.shared.cancelActiveResize(for: event.window) { return nil }
            if (flags == .command || flags == .control), event.charactersIgnoringModifiers?.lowercased() == "a" {
                return EditorSelectionRouter.shared.selectAll(event) ? nil : event
            }
            if Self.handleSelectedObjectsDelete(event) { return nil }
            if flags == .shift, [123, 124, 125, 126].contains(event.keyCode),
               ControlMappings.shared.editing == nil, self.scrollTimeline?(event.keyCode) == true { return nil }
            if ControlMappings.shared.handleKey(event) { return nil }
            if flags.isEmpty, event.keyCode == 125 || event.keyCode == 126,
               self.moveTrack?(event.keyCode == 125 ? 1 : -1) == true { return nil }
            if flags == .command || flags == .control {
                switch event.charactersIgnoringModifiers?.lowercased() {
                case "c": if event.isARepeat || self.copyItems?() == true { return nil }
                case "x": if event.isARepeat || self.moveItems?() == true { return nil }
                case "v": self.pasteItems?(); return nil
                case "d": if !event.isARepeat { self.duplicateItems?() }; return nil
                default: break
                }
            }
            if event.keyCode == 53, flags.isEmpty { if !event.isARepeat { self.escape?() }; return nil }
            if [51,117].contains(event.keyCode), flags.isEmpty {
                if Self.handleSelectedObjectsDelete(event) { return nil }
                if SetlistKeyView.handleDelete(event) { return nil }
                if !event.isARepeat { self.delete?() }; return nil
            }
            if event.charactersIgnoringModifiers?.lowercased() == "z",
               flags == .command || flags == .control || flags == [.command,.shift] || flags == [.control,.shift] {
                if !event.isARepeat { if flags.contains(.shift) { self.redoEdit?() } else { self.undoEdit?() } }; return nil
            }
            if event.keyCode == 46, flags == .option {
                if !event.isARepeat { self.createSectionMarker?() }; return nil
            }
            guard event.charactersIgnoringModifiers?.lowercased() == "m", flags == .shift else { return event }
            if !event.isARepeat { self.createMarker?() }
            return nil
        }
    }
    deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
}
#endif

private extension GridSelectionItem {
    mutating func useContrastingTitle(trackColor: UInt32, silenced: Bool, inverted: Bool) {
        blackTitle = TimelineItemWaveformColors.usesBlackTitle(trackColor: trackColor, silenced: silenced, inverted: inverted)
        selectedBlackTitle = TimelineItemWaveformColors.usesBlackTitle(trackColor: trackColor, selected: true,
            silenced: silenced, inverted: inverted)
    }
}

@MainActor private final class TimelineSelectionLayoutCache {
    private var key: TimelineContentKey?
    // Retain the exact snapshot, so a later allocation cannot impersonate an
    // obsolete content identity after its metadata has been released.
    private var content: AnyObject?
    private var rowHeight: CGFloat = 0
    private var rulerHeight: CGFloat = 0
    private var rowOffsets: [CGFloat] = []
    private var laneHeights: [CGFloat] = []
    private var itemsLocked = false
    private var inverted = false
    private var value: GridSelectionLayout?
    func layout(key: TimelineRenderKey, content: AnyObject, rowHeight: CGFloat, rulerHeight: CGFloat,
                rowOffsets: [CGFloat], laneHeights: [CGFloat], inverted: Bool = false, itemsLocked: Bool = false,
                makeItems: () -> [GridSelectionItem]) -> GridSelectionLayout {
        let contentKey = TimelineContentKey(key)
        if let value, self.key == contentKey, self.content === content, self.inverted == inverted && self.itemsLocked == itemsLocked, self.rowHeight == rowHeight, self.rulerHeight == rulerHeight,
           self.rowOffsets == rowOffsets, self.laneHeights == laneHeights { return value }
        let value: GridSelectionLayout
        if let previous = self.value, self.key == contentKey, self.content === content, self.inverted == inverted && self.itemsLocked == itemsLocked {
            value = previous.projectingRows(offsets: rowOffsets, laneHeights: laneHeights, top: rulerHeight)
        } else {
            value = GridSelectionLayout(items: makeItems(), timeCoordinates: true)
        }
        self.key = contentKey; self.content = content; self.rowHeight = rowHeight; self.rulerHeight = rulerHeight; self.value = value
        self.itemsLocked = itemsLocked
        self.inverted = inverted; self.rowOffsets = rowOffsets; self.laneHeights = laneHeights
        return value
    }
}

@MainActor private final class TrackLayoutCache {
    private var regionKey: TimelineRenderKey?
    private var regionParts: [Part] = []
    private var regions: RegionLanes?
    func regionLanes(_ parts: [Part], key: TimelineRenderKey) -> RegionLanes {
        if regionKey == key, regionParts == parts, let regions { return regions }
        let next = RegionLanes(parts: parts)
        regionKey = key; regionParts = parts; regions = next
        return next
    }
    private var key: TimelineRenderKey?
    private var height: CGFloat = 0
    private var scales: [Double] = []
    private var trackIDs: [UUID] = []
    private var trackClips: [[AudioClip]] = []
    private var stackedRows: [Bool] = []
    private var lyricRows: [Bool] = []
    private var reservedLanes: [UUID: Int] = [:]
    private var programMinimumHeights: [CGFloat] = []
    private var compactRows: [Bool] = []
    private var envelopeCounts: [Int] = []
    private var rows: TrackRowLayout?
    var trackContentHeight: CGFloat { rows?.totalHeight ?? 0 }
    private var leadingInset: CGFloat = 0
    private var sourceTracks: [Track] = []
    private var sourceScales: [Double] = []
    private var sourceDefaultStack: Bool?
    func layout(_ tracks: [Track], height: CGFloat, key: TimelineRenderKey, leadingInset: CGFloat = 0,
                preview: [UUID: Double] = [:]) -> TrackRowLayout {
        let defaultStack = StemLayoutPreferences.stacksByDefault
        // Retaining the source array keeps this identity valid until a model edit
        // changes its backing storage. A height gesture then only changes geometry.
        let sameSource = sourceDefaultStack == defaultStack && self.key?.recordingRevision == key.recordingRevision &&
            sourceTracks.withUnsafeBufferPointer { old in tracks.withUnsafeBufferPointer { new in
                old.count == new.count && old.baseAddress == new.baseAddress
            } }
        if sameSource, let previous = rows {
            var scales = sourceScales
            for (track, scale) in preview {
                if let row = trackIDs.firstIndex(of: track) { scales[row] = scale }
            }
            if self.height == height && self.leadingInset == leadingInset && self.scales == scales { return previous }
            let next = TrackRowLayout(lanes: previous.lanes, baseHeight: height, scales: scales,
                envelopeCounts: envelopeCounts, minimumHeights: programMinimumHeights, compact: compactRows, leadingInset: leadingInset)
            self.height = height; self.scales = scales; self.leadingInset = leadingInset; rows = next
            return next
        }
        sourceTracks = tracks; sourceDefaultStack = defaultStack
        sourceScales = tracks.map { TrackHeightGeometry.scale($0.heightScale) }
        let scales = preview.isEmpty ? sourceScales : tracks.map { TrackHeightGeometry.scale(preview[$0.id] ?? $0.heightScale) }
        let trackIDs = tracks.map(\.id)
        let trackClips = tracks.map(\.clips)
        let stackedRows = tracks.map(\.usesStackedStems)
        let lyricRows = tracks.map { $0.kind.isTeleprompter }
        let recording = RecordingLaneLayout.shared
        let newReservations = Dictionary(uniqueKeysWithValues: Set(recording.items.values.map(\.track)).map {
            ($0, recording.count(for: $0, existing: 0))
        })
        let minimumHeights = tracks.map { $0.kind == .programChange ? CGFloat($0.programChangeLaneCount * 24 + 8) : 0 }
        let envelopeCounts = tracks.map { $0.automation?.visibleEnvelopes.count ?? 0 }
        // The published song can change before its render revision reaches this view.
        // Row indices must always describe the exact track snapshot being rendered.
        // Live takes are outside the saved clip array. Their lane reservation
        // must invalidate rows immediately, before recording is committed.
        let sameTrackLayout = self.reservedLanes == newReservations && self.lyricRows == lyricRows &&
            self.stackedRows == stackedRows && self.trackIDs == trackIDs && self.trackClips == trackClips && self.programMinimumHeights == minimumHeights && self.compactRows == tracks.map(\.allowsCompactMixerHeight)
        if sameTrackLayout, self.height == height, self.scales == scales,
           self.envelopeCounts == envelopeCounts, self.leadingInset == leadingInset, let rows { return rows }
        let rows: TrackRowLayout
        if sameTrackLayout, let previous = self.rows {
            rows = TrackRowLayout(lanes: previous.lanes, baseHeight: height, scales: scales, envelopeCounts: envelopeCounts, minimumHeights: minimumHeights, compact: tracks.map(\.allowsCompactMixerHeight), leadingInset: leadingInset)
        } else {
            // Inserting a take changes the lane map on its destination track.
            // Retain the maps for the remaining tracks, including their overlap order.
            let previous = self.rows
            let lanes = tracks.indices.map { index -> TrackLanes in
                let id = trackIDs[index]
                if let previous, self.trackIDs.indices.contains(index), self.trackIDs[index] == id,
                   self.stackedRows[index] == stackedRows[index], self.lyricRows[index] == lyricRows[index],
                   self.reservedLanes[id] == newReservations[id], self.trackClips[index] == trackClips[index] {
                    return previous.lanes[index]
                }
                var layout = TrackLanes(track: tracks[index])
                if let reserved = newReservations[id] { layout.reserveRecordingLanes(count: reserved) }
                return layout
            }
            rows = TrackRowLayout(lanes: lanes, baseHeight: height, scales: scales, envelopeCounts: envelopeCounts,
                minimumHeights: minimumHeights, compact: tracks.map(\.allowsCompactMixerHeight), leadingInset: leadingInset)
        }
        self.key = key; self.height = height; self.rows = rows; self.leadingInset = leadingInset
        self.scales = scales; self.trackIDs = trackIDs; self.envelopeCounts = envelopeCounts
        self.reservedLanes = newReservations; self.lyricRows = lyricRows
        self.stackedRows = stackedRows; self.trackClips = trackClips; self.programMinimumHeights = minimumHeights; self.compactRows = tracks.map(\.allowsCompactMixerHeight)
        return rows
    }
}
@MainActor private final class RegionOverlapCache {
    private var song: UUID?
    private var revision: UInt64?
    private var parts: [Part] = []
    private var overlapping: Set<UUID> = []
    func regions(song: Song, revision: UInt64) -> Set<UUID> {
        if self.song == song.id && self.revision == revision && parts == song.parts { return overlapping }
        self.song = song.id; self.revision = revision; parts = song.parts
        overlapping = []
        var cluster: [UUID] = [], end = -Double.infinity
        for region in song.parts.filter({ $0.parentRegionID == nil }).sorted(by: { $0.startTime < $1.startTime }) {
            if region.startTime >= end {
                if cluster.count > 1 { overlapping.formUnion(cluster) }
                cluster = []; end = region.endTime
            }
            cluster.append(region.id); end = max(end, region.endTime)
        }
        if cluster.count > 1 { overlapping.formUnion(cluster) }
        return overlapping
    }
}

@MainActor private struct TrackRowLayout {
    let baseHeight: CGFloat
    let uniformLimits: ClosedRange<CGFloat>
    let globalLimits: ClosedRange<CGFloat>
    let scales: [Double]
    let lanes: [TrackLanes]
    let laneHeights: [CGFloat]
    let envelopeCounts: [Int]
    let audioHeights: [CGFloat]
    let envelopeHeights: [CGFloat]
    let heights: [CGFloat]
    let offsets: [CGFloat]
    let totalHeight: CGFloat
    init(tracks: [Track], baseHeight: CGFloat, leadingInset: CGFloat = 0, preview: [UUID: Double] = [:]) {
        let recordingTracks = Set(RecordingLaneLayout.shared.items.values.map(\.track))
        let lanes = tracks.map { track in
            var layout = TrackLanes(track: track)
            if recordingTracks.contains(track.id) {
                layout.reserveRecordingLanes(count: RecordingLaneLayout.shared.count(for: track.id, existing: layout.count))
            }
            return layout
        }
        self.init(lanes: lanes, baseHeight: baseHeight, scales: tracks.map { TrackHeightGeometry.scale(preview[$0.id] ?? $0.heightScale) }, envelopeCounts: tracks.map { $0.automation?.visibleEnvelopes.count ?? 0 }, minimumHeights: tracks.map { $0.kind == .programChange ? CGFloat($0.programChangeLaneCount * 24 + 8) : 0 }, compact: tracks.map(\.allowsCompactMixerHeight), leadingInset: leadingInset)
    }
    init(lanes: [TrackLanes], baseHeight: CGFloat, scales: [Double], envelopeCounts: [Int] = [], minimumHeights: [CGFloat] = [], compact: [Bool] = [], leadingInset: CGFloat = 0) {
        precondition(lanes.count == scales.count, "Track row lanes and scales must come from the same track snapshot")
        self.envelopeCounts = lanes.indices.map { envelopeCounts.indices.contains($0) ? envelopeCounts[$0] : 0 }
        self.lanes = lanes
        self.scales = scales
        let limits = TrackHeightGeometry.globalLimits(scales: scales, laneCounts: lanes.map(\.count), current: Double(baseHeight), compact: compact, desktop: TimelineTrackHeightLimits.desktop)
        globalLimits = CGFloat(limits.lowerBound)...CGFloat(limits.upperBound)
        if scales.contains(where: { $0 != 1 }) {
            let uniform = TrackHeightGeometry.globalLimits(scales: Array(repeating: 1, count: lanes.count),
                laneCounts: lanes.map(\.count), current: Double(baseHeight), compact: compact, desktop: TimelineTrackHeightLimits.desktop)
            uniformLimits = CGFloat(uniform.lowerBound)...CGFloat(uniform.upperBound)
        } else { uniformLimits = globalLimits }
        let displayedHeight = min(globalLimits.upperBound, max(globalLimits.lowerBound, baseHeight))
        self.baseHeight = displayedHeight
        laneHeights = lanes.enumerated().map { index, lane in
            CGFloat(TrackHeightGeometry.laneHeight(base: Double(displayedHeight), scale: scales[index], count: lane.count, allowsCompactHeight: compact.indices.contains(index) && compact[index], desktop: TimelineTrackHeightLimits.desktop))
        }
        let counts = self.envelopeCounts, laneHeights = self.laneHeights
        audioHeights = lanes.indices.map { max(CGFloat(lanes[$0].count) * laneHeights[$0], minimumHeights.indices.contains($0) ? minimumHeights[$0] : 0) }
        let audioHeights = self.audioHeights
        envelopeHeights = audioHeights.map { $0 / 3 }
        let envelopeHeights = self.envelopeHeights
        heights = lanes.indices.map { audioHeights[$0] + CGFloat(counts[$0]) * envelopeHeights[$0] }
        var running: CGFloat = leadingInset
        offsets = heights.map { value in defer { running += value }; return running }
        totalHeight = running
    }
    // The per-lane size is defined even when the track has no open envelopes.
    // Only visible lanes should change the identity of a retained mixer row.
    func visibleEnvelopeHeight(at index: Int) -> CGFloat {
        envelopeCounts[index] > 0 ? envelopeHeights[index] : 0
    }
    func itemLaneRatio(_ clipID: UUID, track index: Int) -> CGFloat {
        CGFloat(lanes[index].count) / CGFloat(max(1, lanes[index].localCount(for: clipID)))
    }
    func itemLaneHeight(_ clipID: UUID, track index: Int) -> CGFloat {
        laneHeights[index] * itemLaneRatio(clipID, track: index)
    }
    func itemLaneOffset(_ clipID: UUID, track index: Int) -> CGFloat {
        CGFloat(lanes[index].localLane(for: clipID)) * itemLaneHeight(clipID, track: index)
    }
}

extension TrackRowLayout: Equatable {}

private struct TimelineHeader: View, Equatable {
    #if !os(macOS)
    @TimelineColor(.verticalGrid) private var primaryGridColor
    #endif
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.documentWidth == rhs.documentWidth && lhs.visibleRect == rhs.visibleRect && lhs.renderKey == rhs.renderKey && lhs.extent == rhs.extent && lhs.colorScheme == rhs.colorScheme
    }
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    let visibleRect: CGRect
    let song: Song
    let renderKey: TimelineRenderKey
    let extent: Double
    var documentWidth: CGFloat? = nil
    var cachedLanes: RegionLanes? = nil
    var cachedParentIDs: Set<UUID>? = nil
    var cachedTempoSections: [TimelineTempoSection]? = nil
    var body: some View {
        #if os(macOS)
        if !song.parts.isEmpty { canvas }
        #else
        canvas
        #endif
    }
    private var canvas: some View {
        ViewportTimelineCanvas(visibleRect: visibleRect, synchronized: true, documentWidth: documentWidth, diagnosticName: "header", identity: TimelineTileIdentity(renderKey: renderKey, extent: extent, light: colorScheme == .light)) { context, size, tile, waveformOwner in
            #if !os(macOS)
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(JarasTheme.panel))
            #endif
            let scale = size.width / extent
            let lanes = cachedLanes ?? RegionLanes(parts: song.parts)
            let parentIDs = cachedParentIDs ?? Set(song.parts.compactMap(\.parentRegionID))
            let bands = TimelineHeaderBands(regionRows: lanes.count)
            let regionRowHeight = TimelineHeaderBands.regionRowHeight
            for (index, part) in song.parts.enumerated() {
                guard part.parentRegionID == nil else { continue }
                let rect = CGRect(x: part.startTime * scale, y: CGFloat(lanes.lanes[part.id] ?? 0) * regionRowHeight, width: max(1, (part.endTime - part.startTime) * scale), height: regionRowHeight)
                guard rect.intersects(tile) else { continue }
                let color = Color(hex: part.color ?? (index % 2 == 0 ? 0x705264 : 0x885965))
                context.fill(Path(roundedRect: rect, cornerRadius: rect.width >= 5 ? 2.5 : 0),
                             with: .color(color))
                var labelContext = context
                labelContext.clip(to: Path(rect))
                // Parts are stored in creation order; moving a region keeps its number.
                let identifierText = parentIDs.contains(part.id) ? JarasLocalization.string("Special") : String(format: "%dst  %02d", part.semitones, index + 1)
                let identifier = TimelineStaticText.label(identifierText, style: .regionIdentifier, displayScale: displayScale)
                let identifierWidth = identifier?.width ?? 1000
                if rect.width >= identifierWidth + 8 {
                    if let identifier {
                        identifier.draw(at: CGPoint(x: rect.maxX - 4, y: rect.midY - identifier.size.height / 2), trailing: true, context: &labelContext)
                    }
                    let nameRect = CGRect(x: rect.minX, y: rect.minY, width: max(0, rect.width - identifierWidth - 8), height: rect.height)
                    drawTimelineName(part.displayName, in: nameRect, color: .black, visibleRect: tile,
                        verticallyCentered: true, fontSize: TimelineHeaderBands.nameFontSize, context: &labelContext)
                }
            }
            let markers = song.markers ?? []
            for marker in markers {
                #if os(macOS)
                continue // Marker lines are drawn by TimelineDraggableMarkerLayer.
                #endif
                let x = TimelineVerticalInk.center(marker.position * scale, at: displayScale)
                guard x + 5 >= tile.minX, x - 5 <= tile.maxX else { continue }
                let color = Color(hex: marker.isTempo ? 0x999999 : marker.color).opacity(marker.unifiedRegionID != nil || marker.sourceRegionID != nil ? 1 : 0.45)
                let top = marker.isTempo ? bands.numberTop + bands.numberHeight : bands.regionLaneHeight + 1
                var stem = Path(); stem.move(to: CGPoint(x: x, y: top)); stem.addLine(to: CGPoint(x: x, y: size.height))
                context.stroke(stem, with: .color(color), style: StrokeStyle(lineWidth: TimelineVerticalInk.width(at: displayScale), dash: marker.isTempo ? [2, 3] : []))
            }
            #if !os(macOS)
            let barTop = bands.numberTop
            for y in bands.separators {
                var line = Path(); line.move(to: CGPoint(x: 0, y: y)); line.addLine(to: CGPoint(x: size.width, y: y))
                context.stroke(line, with: .color(JarasTheme.line), lineWidth: 1)
            }
            let tempoMarkers = markers.filter(\.isTempo)
            let widths = Dictionary(uniqueKeysWithValues: tempoMarkers.map { marker in
                (marker.id, Double(ceil(TimelineResolvedName.label(song.markerLabel(marker), context: context).width)))
            })
            let flags = TimelineMarker.flagWidths(tempoMarkers, scale: scale, widths: widths, regionEnds: [:])
            let tempoHeads = tempoMarkers.compactMap { marker -> (TimelineMarker, CGRect)? in
                guard let width = flags[marker.id], width >= 18 else { return nil }
                let rect = CGRect(x: marker.position * scale, y: barTop + 1, width: width, height: rulerNumberLaneHeight - 2)
                return rect.intersects(tile) ? (marker, rect) : nil
            }
            let sample = TimelineTimeRuler.labelSample(through: extent)
            let labelWidth = TimelineStaticText.label(sample, style: .timelineNumber, displayScale: displayScale).map { Double($0.size.width) }
            let labelSpacing = TimelineTimeRuler.labelSpacing(through: extent, measuredWidth: labelWidth, pixelsPerSecond: scale)
            let ticks = TimelineTimeRuler.ticks(in: cachedTempoSections ?? song.tempoSections(until: extent),
                from: max(0, Double((tile.minX - labelSpacing) / scale)), to: Double(tile.maxX / scale),
                pixelsPerSecond: scale, divisions: song.projectTime.divisions, minimumLabelSpacing: labelSpacing)
            let pixel = 1 / displayScale
            for mark in ticks {
                let x = floor(mark.time * scale * displayScale) / displayScale + pixel / 2
                var tick = Path()
                tick.move(to: CGPoint(x: x, y: barTop + rulerNumberLaneHeight))
                tick.addLine(to: CGPoint(x: x, y: barTop + barLaneHeight - pixel))
                context.stroke(tick, with: .color(Color(hex: UInt32(primaryGridColor))), lineWidth: TimelineVerticalInk.width(at: displayScale))
                if !mark.label.isEmpty, let label = TimelineStaticText.label(mark.label, style: .timelineNumber, displayScale: displayScale) {
                    let point = CGPoint(x: x + 3, y: barTop + (rulerNumberLaneHeight - label.size.height) / 2)
                    if !tempoHeads.contains(where: { $0.1.intersects(CGRect(origin: point, size: label.size)) }) {
                        label.draw(at: point, context: &context)
                    }
                }
            }
            for (marker, rect) in tempoHeads {
                let head = Path(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 4)
                context.fill(head, with: .color(JarasTheme.display))
                context.stroke(head, with: .color(JarasTheme.line), lineWidth: 1)
                drawTimelineName(song.markerLabel(marker), in: rect, color: .white, visibleRect: tile, centered: true, context: &context)
            }
            #endif
        }
    }
}

/// Flags and their input targets occupy the same dedicated, clipped lane.
/// Its origin follows the number of region rows, including overlapping regions.
#if os(macOS)
/// Persistent ruler primitives: zoom moves cached label images and paths instead
/// of rasterizing a new SwiftUI Canvas and issuing its drawing commands per frame.
private struct TimelineNativeRuler: NSViewRepresentable {
    struct Tick: Equatable { let x: CGFloat; let primary: Bool; let text: String }
    let viewport: CGRect
    let displayScale: CGFloat
    let barTop: CGFloat
    let numberLaneHeight: CGFloat
    let ticks: [Tick]
    let rows: [CGFloat]
    let background: CGColor
    let lineColor: CGColor
    let gridColor: CGColor
    let showsGrid: Bool
    func makeNSView(context: Context) -> TimelineNativeRulerView { TimelineNativeRulerView() }
    func updateNSView(_ view: TimelineNativeRulerView, context: Context) { view.update(self) }
}
private final class TimelineNativeRulerView: NSView {
    private let gridLayer = CAShapeLayer()
    private let ticksLayer = CAShapeLayer()
    private let rowsLayer = CAShapeLayer()
    private var labels: [CALayer] = []
    private var labelImages: [CGImage] = []
    private var previousTicks: [TimelineNativeRuler.Tick]?
    private var previousViewport = CGRect.null
    private var previousScale: CGFloat = 0
    private var previousBarTop: CGFloat = 0
    private var previousNumberLaneHeight: CGFloat = 0
    private var previousShowsGrid = false
    private var oldRows: [CGFloat] = []
    private var oldRowSize = CGSize.zero
    private var oldRowOriginY = CGFloat.nan
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {}
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true; layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.masksToBounds = true
        gridLayer.name = "timelinePrimaryLines"
        ticksLayer.name = "timelineTicks"
        for shape in [gridLayer, rowsLayer, ticksLayer] {
            shape.fillColor = nil; layer?.addSublayer(shape)
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    private var tempoHeads: [CGRect] = []

    func setTempoHeads(_ heads: [CGRect]) {
        guard heads != tempoHeads else { return }
        tempoHeads = heads
        updateNumberVisibility()
    }

    private func updateNumberVisibility() {
        guard !previousViewport.isNull else { return }
        let disabled = CATransaction.disableActions()
        CATransaction.setDisableActions(true)
        defer { CATransaction.setDisableActions(disabled) }
        for label in labels {
            let frame = label.frame.offsetBy(dx: previousViewport.minX, dy: previousViewport.minY)
            label.isHidden = tempoHeads.contains { $0.intersects(frame) }
        }
    }

    func update(_ value: TimelineNativeRuler) {
        guard let root = layer else { return }
        let scale = max(1, value.displayScale), pixel = 1 / scale
        let rect = CGRect(origin: .zero, size: value.viewport.size)
        let top = value.barTop - value.viewport.minY
        let tickBottom = top + 2 * value.numberLaneHeight
        // Join the frame's implicit transaction; a root commit here would
        // flush layout/cursor tracking before the other timeline layers update.
        let disabled = CATransaction.disableActions()
        CATransaction.setDisableActions(true)
        defer { CATransaction.setDisableActions(disabled) }
        root.backgroundColor = value.background
        gridLayer.strokeColor = value.gridColor
        ticksLayer.strokeColor = value.gridColor
        let showsGrid = value.showsGrid
        gridLayer.isHidden = !showsGrid
        rowsLayer.frame = rect; rowsLayer.strokeColor = value.lineColor; rowsLayer.lineWidth = 1
        if oldRows != value.rows || oldRowSize != rect.size || oldRowOriginY != value.viewport.minY {
            let path = CGMutablePath()
            for y in value.rows {
                path.move(to: CGPoint(x: 0, y: y - value.viewport.minY))
                path.addLine(to: CGPoint(x: rect.width, y: y - value.viewport.minY))
            }
            rowsLayer.path = path
            oldRows = value.rows; oldRowSize = rect.size; oldRowOriginY = value.viewport.minY
        }
        // Transport and selection updates can revisit the same ruler. Keep its
        // tick geometry and label layers until their actual projection changes.
        if previousTicks == value.ticks && previousViewport == value.viewport &&
            previousScale == scale && previousBarTop == value.barTop &&
            previousNumberLaneHeight == value.numberLaneHeight && previousShowsGrid == showsGrid { return }
        previousTicks = value.ticks; previousViewport = value.viewport
        previousScale = scale; previousBarTop = value.barTop
        previousNumberLaneHeight = value.numberLaneHeight; previousShowsGrid = showsGrid
        let path = CGMutablePath()
        let grid = CGMutablePath()
        var count = 0
        for tick in value.ticks {
            // Share the grid's continuous projection: rounding before the
            // fractional zoom scroll makes ticks and their labels oscillate.
            let x = tick.x - value.viewport.minX + pixel / 2
            if x >= -1 && x <= rect.width + 1 {
                if showsGrid && tick.primary {
                    let lineTop = tick.text.isEmpty ? top + value.numberLaneHeight : top
                    grid.move(to: CGPoint(x: x, y: lineTop))
                    grid.addLine(to: CGPoint(x: x, y: rect.height))
                } else {
                    path.move(to: CGPoint(x: x, y: top + value.numberLaneHeight))
                    path.addLine(to: CGPoint(x: x, y: tickBottom))
                }
            }
            guard !tick.text.isEmpty,
                  let text = TimelineStaticText.label(tick.text, style: .timelineNumber, displayScale: scale),
                  x + 2 + text.size.width >= 0, x + 2 < rect.width else { continue }
            let label: CALayer
            if count == labels.count {
                label = CALayer(); labels.append(label); labelImages.append(text.image)
                label.minificationFilter = .trilinear
                label.contents = text.image; root.addSublayer(label)
            } else {
                label = labels[count]
                if labelImages[count] !== text.image { label.contents = text.image; labelImages[count] = text.image }
            }
            label.contentsScale = text.rasterScale
            label.frame = CGRect(origin: CGPoint(x: x + 2, y: top + (value.numberLaneHeight - text.size.height) / 2), size: text.size)
            count += 1
        }
        while labels.count > count { labels.removeLast().removeFromSuperlayer(); labelImages.removeLast() }
        updateNumberVisibility()
        gridLayer.frame = rect; gridLayer.lineWidth = TimelineVerticalInk.width(at: scale); gridLayer.path = grid
        ticksLayer.frame = rect; ticksLayer.lineWidth = gridLayer.lineWidth; ticksLayer.path = path
    }
}
#endif

private struct TimelineMarkerLane: View {
    let visibleRect: CGRect
    let song: Song
    let renderKey: TimelineRenderKey
    let extent: Double
    var documentWidth: CGFloat? = nil
    var tempoOnly = false
    var body: some View {
        ViewportTimelineCanvas(visibleRect: visibleRect, synchronized: true, documentWidth: documentWidth, diagnosticName: "marker-lane", identity: TimelineTileIdentity(renderKey: renderKey, extent: extent, light: false)) { context, size, tile, waveformOwner in
            let scale = size.width / extent
            let markers = (song.markers ?? []).filter { $0.isTempo == tempoOnly }
            let fontSize = TimelineHeaderBands.markerFontSize(tempo: tempoOnly)
            let widths = Dictionary(uniqueKeysWithValues: markers.map { marker in
                let label = TimelineResolvedName.label(song.markerLabel(marker), context: context, fontSize: fontSize)
                return (marker.id, Double(ceil(label.width)))
            })
            let flags = TimelineMarker.flagWidths(markers, scale: scale, widths: widths, regionEnds: tempoOnly ? [:] : song.markerRegionEnds)
            // Keep drawing coordinates near the viewport even in long projects.
            context.translateBy(x: tile.minX, y: 0)
            let visible = tile.offsetBy(dx: -tile.minX, dy: 0)
            for marker in markers {
                guard let width = flags[marker.id] else { continue }
                let x = marker.position * scale
                let rect = CGRect(x: x - tile.minX,
                                  y: 1, width: width, height: TimelineHeaderBands.markerHeight(tempo: tempoOnly) - 2)
                guard rect.intersects(visible) else { continue }
                if tempoOnly {
                    let display = Path(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 4)
                    context.fill(display, with: .color(JarasTheme.display))
                    context.stroke(display, with: .color(JarasTheme.line), lineWidth: 1)
                    drawTimelineName(song.markerLabel(marker), in: rect, color: .white, visibleRect: visible, centered: true, context: &context)
                } else {
                    drawMarkerFlag(marker, rect: rect, context: &context)
                    drawTimelineName(song.markerLabel(marker), in: rect, color: .black, visibleRect: visible,
                        verticallyCentered: true, fontSize: fontSize, context: &context)
                }
            }
        }
    }
}

/// Keep every backing surface below GPU texture limits, even at maximum zoom
/// or after extending the timeline. Drawing coordinates stay in timeline space.
private final class TimelineResolvedName: NSObject {
    static let cache: NSCache<NSString, TimelineResolvedName> = {
        let cache = NSCache<NSString, TimelineResolvedName>()
        cache.countLimit = 4096; cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()
    let text: GraphicsContext.ResolvedText
    let width: CGFloat
    init(_ text: GraphicsContext.ResolvedText) {
        self.text = text
        width = text.measure(in: CGSize(width: 100_000, height: 20)).width
    }
    static func label(_ name: String, context: GraphicsContext, fontSize: CGFloat = 9) -> TimelineResolvedName {
        let key = "\(fontSize):\(name)" as NSString
        if let value = cache.object(forKey: key) { return value }
        let value = TimelineResolvedName(context.resolve(Text(verbatim: name).font(.jarasSystem(size: fontSize, weight: .medium))))
        cache.setObject(value, forKey: key, cost: name.utf8.count * 16 + 128)
        return value
    }
}
private final class TimelineNameMetrics: NSObject {
    static let cache: NSCache<NSString, TimelineNameMetrics> = {
        let cache = NSCache<NSString, TimelineNameMetrics>(); cache.countLimit = 2048; cache.totalCostLimit = 4 * 1024 * 1024; return cache
    }()
    let fullWidth: CGFloat
    private let characters: [Character]
    private var shortened: [Int: (String, CGFloat)] = [:]
    private let lock = NSLock()
    init(name: String, measure: (String) -> CGFloat) {
        fullWidth = measure(name)
        characters = Array(name)
    }
    static func metrics(_ name: String, fontSize: CGFloat = 9, measure: (String) -> CGFloat) -> TimelineNameMetrics {
        let key = "\(fontSize):\(name)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        let value = TimelineNameMetrics(name: name, measure: measure)
        cache.setObject(value, forKey: key, cost: name.utf8.count * 16 + 128)
        return value
    }
    private func prefix(_ length: Int, measure: (String) -> CGFloat) -> (String, CGFloat) {
        if let value = shortened[length] { return value }
        let text = String(characters.prefix(length)) + "…"
        let value = (text, measure(text))
        shortened[length] = value
        return value
    }
    func fitting(_ name: String, width: CGFloat, measure: (String) -> CGFloat) -> String? {
        lock.lock(); defer { lock.unlock() }
        if fullWidth <= width { return name }
        guard !characters.isEmpty, prefix(0, measure: measure).1 <= width else { return nil }
        // Measure only the prefixes visited by the search. Eagerly shaping every
        // prefix of every newly visible item stalls the first zoom frame.
        var low = 0, high = characters.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if prefix(middle, measure: measure).1 <= width { low = middle } else { high = middle - 1 }
        }
        return prefix(low, measure: measure).0
    }
}
private func drawTimelineItemReadout(_ value: String, in rect: CGRect, context: inout GraphicsContext) {
    var clipped = context
    clipped.clip(to: Path(rect))
    let label = Text(verbatim: value).font(.jarasSystem(size: GridSelectionItem.headerReadoutFontSize, weight: .semibold)).foregroundColor(.white)
    clipped.draw(label, at: CGPoint(x: rect.minX + 1, y: rect.midY), anchor: .leading)
}

private func drawTimelineName(_ name: String, in rect: CGRect, color: Color = JarasTheme.text, visibleRect: CGRect,
                              centered: Bool = false, verticallyCentered: Bool = false,
                              fontSize: CGFloat = 9, context: inout GraphicsContext) {
    let available = rect.width - 8
    guard available >= 10, rect.intersects(visibleRect) else { return }
    let drawingContext = context
    let measure: (String) -> CGFloat = { TimelineResolvedName.label($0, context: drawingContext, fontSize: fontSize).width }
    let metrics = TimelineNameMetrics.metrics(name, fontSize: fontSize, measure: measure)
    guard centered || rect.minX + 4 + min(available, metrics.fullWidth) >= visibleRect.minX,
          let displayed = metrics.fitting(name, width: available, measure: measure) else { return }
    var clipped = context
    clipped.clip(to: Path(roundedRect: rect, cornerRadius: 3))
    var label = TimelineResolvedName.label(displayed, context: context, fontSize: fontSize).text
    label.shading = .color(color)
    if centered {
        clipped.draw(label, at: CGPoint(x: rect.midX, y: rect.midY), anchor: .center)
    } else if verticallyCentered {
        clipped.draw(label, at: CGPoint(x: rect.minX + 4, y: rect.midY), anchor: .leading)
    } else {
        clipped.draw(label, at: CGPoint(x: rect.minX + 4, y: rect.minY + 2), anchor: .topLeading)
    }
}

private struct RegionBoundaryOverlay: View {
    @Environment(\.displayScale) private var displayScale
    let parts: [Part]
    let scale: Double
    let originX: CGFloat
    let lanes: RegionLanes
    var body: some View {
        if !parts.isEmpty {
        Canvas { context, size in
            for (index, part) in parts.enumerated() {
                guard part.parentRegionID == nil else { continue }
                let left = TimelineVerticalInk.center(part.startTime * scale, at: displayScale) - originX
                let right = TimelineVerticalInk.center(part.endTime * scale, at: displayScale) - originX
                guard right >= -6, left <= size.width + 6 else { continue }
                let top = CGFloat((lanes.lanes[part.id] ?? 0) + 1) * TimelineHeaderBands.regionRowHeight
                let color = Color(hex: part.color ?? (index % 2 == 0 ? 0x705264 : 0x885965))
                var path = Path()
                for x in [left, right] where x >= -6 && x <= size.width + 6 {
                    path.move(to: CGPoint(x: x, y: top)); path.addLine(to: CGPoint(x: x, y: size.height))
                }
                context.stroke(path, with: .color(color), lineWidth: TimelineVerticalInk.width(at: displayScale))
            }
        }
        }
    }
}

/// Cache normalized vector geometry, not a stretched bitmap. Names remain
/// separately measured/drawn and waveform gain/zoom only transform these paths.
private final class TimelineWaveformGeometry: NSObject {
    static let cache: NSCache<NSString, TimelineWaveformGeometry> = {
        let cache = NSCache<NSString, TimelineWaveformGeometry>()
        cache.totalCostLimit = 16 * 1024 * 1024; cache.countLimit = 2048
        return cache
    }()
    // Retaining the COW storage makes its address a stable identity. Replacing
    // or editing samples creates different storage, including recordings/undo.
    private let samples: [Double]
    let path: Path
    private init(samples: [Double], step: Int, chunk: Int) {
        self.samples = samples
        let first = chunk * 128 * step
        let last = min(samples.count, first + 128 * step)
        let intervals = CGFloat(max(1, samples.count - 1))
        var path = Path()
        for sample in stride(from: first, to: last, by: step) {
            let peak = samples[sample..<min(samples.count, sample + step)].max() ?? 0
            let x = CGFloat(sample) / intervals
            path.move(to: CGPoint(x: x, y: -peak)); path.addLine(to: CGPoint(x: x, y: peak))
        }
        self.path = path
    }
    static func geometry(_ samples: [Double], step: Int, chunk: Int) -> TimelineWaveformGeometry {
        let storage = samples.withUnsafeBufferPointer { UInt(bitPattern: $0.baseAddress!) }
        let key = "\(storage):\(samples.count):\(step):\(chunk)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        let value = TimelineWaveformGeometry(samples: samples, step: step, chunk: chunk)
        cache.setObject(value, forKey: key, cost: samples.count * 8 + 128 * 64)
        return value
    }
}
private func appendTimelineWaveform(_ samples: [Double], rect: CGRect, middle: CGFloat, amplitude: CGFloat, tile: CGRect, path: inout Path) {
    guard !samples.isEmpty, rect.width > 0 else { return }
    // Powers of two reuse the same peak-preserving detail level through many
    // small zoom changes. A block contains at most 128 vertical segments.
    let step = 1 << max(0, Int(floor(log2(max(1, CGFloat(samples.count) / max(1, rect.width))))))
    let intervals = CGFloat(max(1, samples.count - 1))
    let first = max(0, min(samples.count - 1, Int(floor((tile.minX - rect.minX) / rect.width * intervals))))
    let last = max(first, min(samples.count - 1, Int(ceil((tile.maxX - rect.minX) / rect.width * intervals))))
    let transform = CGAffineTransform(a: rect.width, b: 0, c: 0, d: amplitude, tx: rect.minX, ty: middle)
    for chunk in (first / (128 * step))...(last / (128 * step)) {
        path.addPath(TimelineWaveformGeometry.geometry(samples, step: step, chunk: chunk).path, transform: transform)
    }
}

private struct TimelineTileIdentity: Equatable {
    let renderKey: TimelineRenderKey
    let extent: Double
    let light: Bool
    var rowHeight: CGFloat = 0
    var trackHeights: [CGFloat] = []
    var rulerHeight: CGFloat = 0
    var selectedClips: Set<UUID> = []
    var nativeAudioItems: Set<UUID> = []
    var waveformPreview: ItemWaveformPreview.State? = nil
    var waveformRevision: UInt64 = 0
    var missingAudioPaths: Set<String> = []
    var mediaDirectory: URL? = nil
    var selectedTracks: Set<UUID> = []
    var gridStyle: [Int] = []
}
/// A bounded backing surface keeps its drawing while it remains in the viewport.
private struct TimelineCanvasSurface: View, Equatable {
    // Item pixels must commit with the new document scale and viewport origin;
    // independent asynchronous tiles can otherwise show different zoom frames.
    var synchronized = false
    var diagnosticName = "canvas"
    let identity: TimelineTileIdentity
    let size: CGSize
    let tile: CGRect
    let drawingRect: CGRect
    @State private var waveformOwner = TimelineAudioWaveform.PresentationStore()
    @Environment(\.displayScale) private var displayScale
    let draw: (inout GraphicsContext, CGSize, CGRect, TimelineAudioWaveform.PresentationStore) -> Void
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.synchronized == rhs.synchronized && lhs.diagnosticName == rhs.diagnosticName && lhs.tile == rhs.tile && lhs.drawingRect == rhs.drawingRect && lhs.size == rhs.size && lhs.identity == rhs.identity
    }
    var body: some View {
        Canvas(rendersAsynchronously: !synchronized) { context, canvasSize in
            guard !drawingRect.isNull, !drawingRect.isEmpty else { return }
            let began = TimelineRenderDiagnostics.enabled ? ProcessInfo.processInfo.systemUptime : 0
            defer {
                if TimelineRenderDiagnostics.enabled {
                    TimelineRenderDiagnostics.record("canvas." + diagnosticName,
                        width: canvasSize.width, height: canvasSize.height, scale: displayScale,
                        milliseconds: (ProcessInfo.processInfo.systemUptime - began) * 1000)
                }
            }
            var translated = context
            translated.translateBy(x: -tile.minX, y: -tile.minY)
            translated.clip(to: Path(drawingRect))
            waveformOwner.beginFrame()
            defer { waveformOwner.endFrame() }
            draw(&translated, size, drawingRect, waveformOwner)
        }
    }
}

/// The native scroll position moves continuously, while vertical tile updates
/// arrive in 512-point buckets. Cover the whole unpublished interval plus one
/// band of lookahead; a one-band overscan alone leaves up to 255 points blank.
private enum TimelineCanvasCoverage {
    static let horizontalBucket: CGFloat = 512
    static let verticalBand: CGFloat = 256
    static let verticalPublishStep: CGFloat = 512

    static func containsVerticalViewport(_ prepared: CGRect, viewport: CGRect, documentHeight: CGFloat) -> Bool {
        let margin = verticalBand / 4
        return prepared.minY <= max(0, viewport.minY - margin) &&
            prepared.maxY >= min(documentHeight, viewport.maxY + margin)
    }

    static func preparedRect(visibleRect: CGRect, documentSize: CGSize) -> CGRect {
        let left = min(documentSize.width, max(0, floor(visibleRect.minX / horizontalBucket) * horizontalBucket - horizontalBucket))
        let top = min(documentSize.height, max(0, floor(visibleRect.minY / verticalBand) * verticalBand - verticalBand))
        let right = min(documentSize.width, ceil(visibleRect.maxX / horizontalBucket) * horizontalBucket + horizontalBucket)
        let bottom = min(documentSize.height, ceil(visibleRect.maxY / verticalBand) * verticalBand + verticalPublishStep + verticalBand)
        return CGRect(x: left, y: top, width: max(0, right - left), height: max(0, bottom - top))
    }
}

private struct ViewportTimelineCanvas: View {
    let visibleRect: CGRect
    var synchronized = false
    var documentWidth: CGFloat? = nil
    var batchesViewport = false
    var diagnosticName = "canvas"
    let identity: TimelineTileIdentity
    var tileIdentity: ((CGRect, CGSize) -> TimelineTileIdentity)? = nil
    let draw: (inout GraphicsContext, CGSize, CGRect, TimelineAudioWaveform.PresentationStore) -> Void
    // Stable vertical strips reuse the existing drawing during scrolling.
    // Horizontal surfaces remain wide to limit view count during timeline zoom.
    private let maximumSurface: CGFloat = 1536
    private let verticalSurface = TimelineCanvasCoverage.verticalBand
    var body: some View {
        GeometryReader { geometry in
            // Do not derive zoom independently from each hosting view's rounded
            // or intermediate width. Header, items and hit targets share this
            // exact logical width from the same zoom state.
            let size = CGSize(width: documentWidth ?? geometry.size.width, height: geometry.size.height)
            let prepared = TimelineCanvasCoverage.preparedRect(visibleRect: visibleRect, documentSize: size)
            let left = prepared.minX, top = prepared.minY, right = prepared.maxX, bottom = prepared.maxY
            let firstColumn = Int(floor(left / maximumSurface))
            let lastColumn = max(firstColumn + 1, Int(ceil(right / maximumSurface)))
            let firstRow = Int(floor(top / verticalSurface))
            let lastRow = max(firstRow + 1, Int(ceil(bottom / verticalSurface)))
            ZStack(alignment: .topLeading) {
                if batchesViewport || tileIdentity == nil {
                    // Background, ruler and marker layers contain no per-tile
                    // waveform cache. Draw their bounded viewport once instead
                    // of maintaining and laying out many identical Canvas hosts.
                    TimelineCanvasSurface(synchronized: synchronized, diagnosticName: diagnosticName, identity: identity, size: size,
                        tile: prepared, drawingRect: prepared, draw: draw).equatable()
                        .frame(width: prepared.width, height: prepared.height)
                        .clipped().offset(x: prepared.minX, y: prepared.minY)
                } else {
                ForEach(firstRow..<lastRow, id: \.self) { row in
                    ForEach(firstColumn..<lastColumn, id: \.self) { column in
                        // A tile keeps its document origin when the viewport
                        // crosses a bucket; cached pixels never slide elsewhere.
                        let x = CGFloat(column) * maximumSurface
                        let y = CGFloat(row) * verticalSurface
                        let tile = CGRect(x: x, y: y,
                                          width: max(0, min(maximumSurface, size.width - x)),
                                          height: max(0, min(verticalSurface, size.height - y)))
                        // Prepare the whole mounted surface. Changing its clipped source
                        // interval at each 512-point scroll bucket invalidates an
                        // already visible waveform and starts another async request.
                        let drawingRect = tile
                        TimelineCanvasSurface(synchronized: synchronized, diagnosticName: diagnosticName, identity: tileIdentity?(drawingRect, size) ?? identity, size: size, tile: tile, drawingRect: drawingRect, draw: draw).equatable()
                            .frame(width: tile.width, height: tile.height)
                            .clipped().offset(x: tile.minX, y: tile.minY)
                    }
                }
                }
            }
        }.allowsHitTesting(false)
    }
}

/// Search sorted item boundaries without scanning every item on each pointer event.
private func nearestRegionItemEdge(_ time: Double, points: [Double], tolerance: Double) -> Double? {
    var low = 0
    var high = points.count
    while low < high {
        let middle = (low + high) / 2
        if points[middle] < time { low = middle + 1 } else { high = middle }
    }
    var nearest: Double?
    if low < points.count { nearest = points[low] }
    if low > 0, nearest == nil || abs(points[low - 1] - time) <= abs(nearest! - time) {
        nearest = points[low - 1]
    }
    guard let nearest, abs(nearest - time) <= tolerance else { return nil }
    return nearest
}

#if os(macOS)
private struct ClipDragInput: NSViewRepresentable {
    let originY: CGFloat
    let select: (Bool) -> Void
    let update: (CGSize, CGFloat, Bool) -> Void
    func makeNSView(context: Context) -> ClipDragView { ClipDragView() }
    func updateNSView(_ view: ClipDragView, context: Context) {
        view.originY = originY
        view.select = select
        view.updateDrag = update
    }
}
private final class ClipDragView: NSView {
    override var isFlipped: Bool { true }
    var originY: CGFloat = 0
    var select: ((Bool) -> Void)?
    var updateDrag: ((CGSize, CGFloat, Bool) -> Void)?
    private var startPoint: NSPoint?
    private var startTimelineY: CGFloat = 0
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        let additive = !event.modifierFlags.intersection([.command, .control]).isEmpty
        select?(additive)
        // Modified clicks toggle one item without starting a move gesture.
        if additive { startPoint = nil; return }
        startPoint = event.locationInWindow
        startTimelineY = originY + convert(event.locationInWindow, from: nil).y
        updateDrag?(.zero, startTimelineY, false)
    }
    override func mouseDragged(with event: NSEvent) { deliver(event, ended: false) }
    override func mouseUp(with event: NSEvent) { deliver(event, ended: true) }
    private func deliver(_ event: NSEvent, ended: Bool) {
        guard let startPoint else { return }
        let delta = CGSize(width: (event.locationInWindow.x - startPoint.x) / max(0.01, abs(convert(NSSize(width: 1, height: 1), to: nil).width)),
                           height: (startPoint.y - event.locationInWindow.y) / max(0.01, abs(convert(NSSize(width: 1, height: 1), to: nil).height)))
        // Window coordinates stay stable when preview lanes change size.
        // AppKit keeps sending this mouse sequence to the original view.
        if ended { self.startPoint = nil }
        updateDrag?(delta, startTimelineY + delta.height, ended)
    }
}
#else
struct TouchWaveLFOOverlay: View {
    let item: GridSelectionItem
    let changed: (WaveLFOEnvelope, Bool) -> Void
    @State private var wavePreview: WaveLFOEnvelope?
    var body: some View {
        ZStack(alignment: .topLeading) {
            if let envelope = item.waveLFO {
                let points = item.wavePoints(wavePreview ?? envelope)
                if !points.isEmpty {
                    Path { path in path.addLines(points) }.stroke(Color.cyan, lineWidth: 1.5).allowsHitTesting(false)
                    ForEach((1...4).filter { $0 != 2 || points[1] != points[2] }, id: \.self) { index in
                        Circle().fill(Color.cyan).frame(width: 7, height: 7).padding(6).contentShape(Rectangle())
                            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("WaveLFOItem"))
                                .onChanged { drag in
                                    let next = item.draggedWave(envelope, handle: index, point: drag.location)
                                    wavePreview = next; changed(next, false)
                                }
                                .onEnded { drag in
                                    let next = item.draggedWave(envelope, handle: index, point: drag.location)
                                    wavePreview = nil; changed(next, true)
                                })
                            .position(points[index])
                    }
                }
            }
        }.coordinateSpace(name: "WaveLFOItem")
    }
}
private struct ClipDragInput: View {
    @GestureState private var touching = false
    @State private var active: TimelineItemTouchGesture?
    @State private var liveFadeIn: Double?
    @State private var liveFadeOut: Double?
    let item: GridSelectionItem
    let originY: CGFloat
    var click: (CGPoint) -> Void = { _ in }
    let select: (Bool) -> Void
    let resize: (Bool, CGFloat, Bool) -> Void
    let fade: (Bool, Double, Bool) -> Void
    let fadeShape: (Bool, Bool, Double, Bool) -> Void
    var editWave: (WaveLFOEnvelope, Bool) -> Void = { _, _ in }
    var mute: (() -> Void)? = nil
    var cancel: () -> Void = {}
    let update: (CGSize, CGFloat, Bool) -> Void
    private var localItem: GridSelectionItem {
        var result = item
        result.rect.origin = CGPoint(x: 1, y: 0)
        result.fadeIn = liveFadeIn ?? item.fadeIn; result.fadeOut = liveFadeOut ?? item.fadeOut
        return result
    }
    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear.contentShape(Rectangle()).gesture(input())
            if let mute, let rect = localItem.muteRect {
                Button(action: mute) {
                    Text("M").font(.jarasSystem(size: 9 * GridSelectionItem.headerScale, weight: .bold)).foregroundStyle(.white)
                        .frame(width: rect.width, height: rect.height)
                        .background(item.muted ? Color.red : Color.white.opacity(0.10)).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel("Mute item")
                    .offset(x: rect.minX, y: rect.minY)
            }
            if item.waveLFO != nil { TouchWaveLFOOverlay(item: localItem, changed: editWave) }
            if item.editable, item.showsFadeHandles, item.duration > 0 {
                TimelineTouchFadeControls(item: localItem, interactionID: item.id) { left, parameter, value, ended in
                    if parameter == .duration { fade(left, value, ended) }
                    else { fadeShape(left, parameter == .sCurve, value, ended) }
                }
            }
        }.onChange(of: touching) { if !$0 { cancelActive() } }
            .onDisappear { cancelActive() }
    }
    private func input(fadeSide: Bool? = nil) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named("timeline"))
            .updating($touching) { _, state, _ in state = true }
            .onChanged { value in
                if active == nil {
                    active = TimelineItemTouchGesture(item: item, start: value.startLocation, fadeSide: fadeSide)
                    if case .fade = active!.action {} else { select(false) }
                }
                active?.advance(value.translation)
                if let active, active.hasDragged { deliver(active, translation: value.translation, pointerY: value.location.y, ended: false) }
            }
            .onEnded { value in
                guard var gesture = active else { return }
                gesture.advance(value.translation)
                active = nil
                if gesture.hasDragged { deliver(gesture, translation: value.translation, pointerY: value.location.y, ended: true) }
                else if gesture.shouldSeek { click(gesture.start) }
                liveFadeIn = nil; liveFadeOut = nil
            }
    }
    private func cancelActive() {
        guard let gesture = active else { return }
        active = nil; liveFadeIn = nil; liveFadeOut = nil
        if case let .fade(left) = gesture.action, gesture.hasDragged {
            fade(left, left ? gesture.item.fadeIn : gesture.item.fadeOut, false)
        }
        cancel()
    }
    private func deliver(_ gesture: TimelineItemTouchGesture, translation: CGSize, pointerY: CGFloat, ended: Bool) {
        switch gesture.action {
        case .move: if gesture.item.movable { update(translation, pointerY, ended) }
        case let .resize(left): resize(left, translation.width, ended)
        case let .fade(left):
            let value = gesture.fadeValue(translation: translation) ?? 0
            if left { liveFadeIn = value } else { liveFadeOut = value }
            fade(left, value, ended)
        }
    }
}
#endif

struct TimelineLockSelector: View {
    let show: ShowController
    let height: CGFloat
    @Environment(\.desktopEditingStripDensity) private var density
    private var showsTitle: Bool { density.showsLockTitle }
    @ObservedObject private var updates: ShowProjectPresentation
    @State private var showingOptions = false

    init(show: ShowController, height: CGFloat = TimelineEditingBarMetrics.controlHeight) {
        self.show = show
        self.height = height
        _updates = ObservedObject(wrappedValue: show.projectPresentation)
    }

    var body: some View {
        let locked = show.timelineMovementLocked
        HStack(spacing: 0) {
            Button { show.setTimelineMovementLocked(!locked) } label: {
                HStack(spacing: 5) {
                    ControlIcon(name: locked ? "lock" : "unlock", active: false, size: 16, tintable: true)
                    if showsTitle {
                        Text(verbatim: "Lock")
                            .font(.jarasSystem(size: TimelineEditingBarMetrics.labelSize, weight: .semibold))
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle())
            }.buttonStyle(.plain)
                .accessibilityLabel("Lock")
                .accessibilityIdentifier("timeline-movement-lock")
                .accessibilityValue(locked ? "Locked" : "Unlocked")
                .accessibilityAddTraits(locked ? .isSelected : [])
            Button { showingOptions.toggle() } label: {
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                    .frame(width: 18, height: height).contentShape(Rectangle())
            }.buttonStyle(.plain)
                .accessibilityLabel("Lock options")
                .popover(isPresented: $showingOptions) {
                    let options = TimelineLockOptionsView(show: show)
                    #if os(iOS)
                    if #available(iOS 16.4, *) { options.presentationCompactAdaptation(.popover) }
                    else { options }
                    #else
                    options
                    #endif
                }
        }
        .foregroundStyle(locked ? Color.black : JarasTheme.text)
        .frame(width: showsTitle ? 74 : 42, height: height)
        .background(locked ? JarasTheme.yellow : Color(hex: 0x454545), in: RoundedRectangle(cornerRadius: 6))
        .onChange(of: show.snapshot.project.id) { _ in showingOptions = false }
    }
}

private struct SubCursorBlink: ViewModifier {
    func body(content: Content) -> some View { content.modifier(JarasBlink(active: true, interval: 0.45, lowOpacity: 0.3)) }
}

struct TimelineRenderKey: Equatable, Hashable {
    let revision: UInt64
    let songID: UUID?
    let movingClip: UUID?
    let movingStart: Double
    let movingTrack: UUID?
    let movingRegion: UUID?
    let regionDelta: Double
    let resizingRegion: UUID?
    let resizedStart: Double
    let resizedEnd: Double
    var recordingRevision: UInt64 = 0
    var resizingItem: UUID? = nil
    var itemStart = 0.0, itemEnd = 0.0
    var projectID: UUID? = nil
    var hiddenTracks: Set<UUID> = []
    var sharedResizeRight: UUID? = nil
}
/// Controls do not need sample arrays, so SwiftUI never diffs them for each fader.
func mixerMetadata(_ source: Track) -> Track {
    var track = source
    track.clips = []
    track.heightScale = nil
    return track
}

/// Tempo and item edits change timeline geometry, not the mixer controls.
/// Retain their hosting root until an input used by those controls changes.
private final class TimelineMixerContentRevision {
    private var tracks: [Track] = []
    private var project: UUID?
    private var song: UUID?
    private var directory: URL?
    private var revision: UInt64 = 0
    private(set) var groupColumns: [UUID: MixerGroupColumn] = [:]
    func update(tracks: [Track], project: UUID, song: UUID, directory: URL?) -> UInt64 {
        let metadata = tracks.map(mixerMetadata)
        if self.project != project || self.song != song || self.directory != directory || self.tracks != metadata {
            self.project = project; self.song = song; self.directory = directory; self.tracks = metadata
            let hierarchy = TrackHierarchy(tracks)
            let ids = tracks.map(\.id)
            let ancestors = Dictionary(uniqueKeysWithValues: ids.map { ($0, Array(hierarchy.ancestors(of: $0).reversed())) })
            let colors = Dictionary(uniqueKeysWithValues: tracks.map { ($0.id, $0.color ?? JarasTheme.roleHex($0.role)) })
            groupColumns = MixerGroupColumn.rows(ids: ids, ancestors: ancestors, colors: colors)
            revision &+= 1
        }
        return revision
    }
}

#if os(macOS)
/// Local preview state invalidates only marker flags and their lines.
/// Grid, waveform tiles and audio are updated once, when the drag is released.
private struct TimelineDraggableMarkerLayer: View {
    @Environment(\.displayScale) private var displayScale
    let song: Song
    let scale: Double
    let renderKey: TimelineRenderKey
    let extent: Double
    let viewport: CGRect
    let edit: (TimelineMarker) -> Void
    let delete: (UUID) -> Void
    let seek: (TimelineMarker) -> Void
    let move: (TimelineMarker) -> Void
    var tempoOnly = true
    @State private var preview: TimelineMarker?
    var body: some View {
        let markers = (song.markers ?? []).filter { $0.isTempo == tempoOnly }.map { marker in
            preview?.id == marker.id ? preview! : marker
        }
        var displayedSong = song
        displayedSong.markers = markers
        let ends = tempoOnly ? [:] : displayedSong.markerRegionEnds
        var key = renderKey
        key.resizingItem = preview?.id
        key.itemStart = preview?.position ?? 0
        return ZStack(alignment: .topLeading) {
            // An empty marker lane has no pixels or hit targets. Keeping a
            // transparent Canvas here still creates a display list on every
            // zoom frame, including completely empty projects.
            if !markers.isEmpty {
            let laneHeight = TimelineHeaderBands.markerHeight(tempo: tempoOnly)
            let fontSize = TimelineHeaderBands.markerFontSize(tempo: tempoOnly)
            ViewportTimelineCanvas(visibleRect: viewport, synchronized: true, documentWidth: extent * scale, diagnosticName: "marker-lines", identity: TimelineTileIdentity(renderKey: key, extent: extent, light: false)) { context, size, tile, waveformOwner in
                let widths = Dictionary(uniqueKeysWithValues: markers.map { marker in
                    (marker.id, Double(ceil(TimelineResolvedName.label(song.markerLabel(marker), context: context, fontSize: fontSize).width)))
                })
                let displays = TimelineMarker.flagWidths(markers, scale: scale, widths: widths, regionEnds: ends)
                let visible = tile
                for marker in markers {
                    let x = TimelineVerticalInk.center(marker.position * scale, at: displayScale)
                    if x >= tile.minX - 1, x <= tile.maxX + 1 {
                        var line = Path(); line.move(to: CGPoint(x: x, y: laneHeight)); line.addLine(to: CGPoint(x: x, y: size.height))
                        context.stroke(line, with: .color(Color(hex: tempoOnly ? 0x999999 : marker.color).opacity(marker.unifiedRegionID != nil || marker.sourceRegionID != nil ? 1 : 0.45)), style: StrokeStyle(lineWidth: TimelineVerticalInk.width(at: displayScale), dash: tempoOnly ? [2, 3] : []))
                    }
                    let headWidth = displays[marker.id] ?? 0
                    let rect = CGRect(x: x,
                                      y: 1, width: headWidth, height: laneHeight - 2)
                    guard rect.intersects(visible) else { continue }
                    if tempoOnly {
                        let display = Path(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 4)
                        context.fill(display, with: .color(JarasTheme.display))
                        context.stroke(display, with: .color(JarasTheme.line), lineWidth: 1)
                    } else { drawMarkerFlag(marker, rect: rect, context: &context) }
                    drawTimelineName(song.markerLabel(marker), in: rect, color: tempoOnly ? .white : .black, visibleRect: visible,
                        centered: tempoOnly, verticallyCentered: true, fontSize: fontSize, context: &context)
                }
            }.allowsHitTesting(false)
            MarkerEditTargets(song: displayedSong, markers: markers, scale: scale, viewport: viewport, facesLeft: false,
                edit: edit, delete: delete, seek: seek, draggingID: preview?.id, drag: { marker, delta, ended in
                    guard song.canDragMarker(marker) else { return }
                    var moved = marker
                    let position = max(0, marker.position + Double(delta) / scale)
                    moved.position = song.markerDragPosition(marker, to: position, pixelsPerSecond: scale, free: !TimelineSnapPreference.enabled || NSEvent.modifierFlags.contains(.shift))
                    if ended { preview = moved; move(moved) }
                    else { preview = moved }
                })
                .frame(maxWidth: .infinity, alignment: .leading).frame(height: laneHeight)
            }
        }.onChange(of: song.id) { _ in preview = nil }
        .onChange(of: song.markers) { markers in
            if let preview, !(markers ?? []).contains(where: { $0.id == preview.id && abs($0.position - preview.position) >= 0.0000001 }) { self.preview = nil }
        }
    }
}

/// Hit targets use one fixed font, so zoom and scrolling do not change these
/// metrics. Bound the shared cache; edited labels naturally receive a new key.
private final class MarkerTargetLabelWidths {
    static let shared = MarkerTargetLabelWidths { label in
        Double((label as NSString).size(withAttributes: [
            .font: NSFont.jarasSystemFont(ofSize: TimelineHeaderBands.nameFontSize, weight: .medium)
        ]).width)
    }
    static let tempo = MarkerTargetLabelWidths()
    private let cache = NSCache<NSString, NSNumber>()
    private let measure: (String) -> Double
    init(measure: @escaping (String) -> Double = { label in
        Double((label as NSString).size(withAttributes: [.font: NSFont.jarasSystemFont(ofSize: 9, weight: .semibold)]).width)
    }) {
        self.measure = measure
        cache.countLimit = 4096
        cache.totalCostLimit = 1024 * 1024
    }
    func width(_ label: String) -> Double {
        let key = label as NSString
        if let value = cache.object(forKey: key) { return value.doubleValue }
        let value = measure(label)
        cache.setObject(NSNumber(value: value), forKey: key, cost: label.utf8.count * 2 + 64)
        return value
    }
}

private struct MarkerTargetGeometry: Identifiable {
    let marker: TimelineMarker
    let left: Double
    let width: Double
    var id: UUID { marker.id }

    static func visible(_ markers: [TimelineMarker], scale: Double, viewport: CGRect,
                        facesLeft: Bool, regionEnds: [UUID: Double], draggingID: UUID?,
                        labels: MarkerTargetLabelWidths = .shared,
                        label: (TimelineMarker) -> String) -> [Self] {
        let ordered = markers.enumerated().sorted {
            $0.element.position == $1.element.position ? $0.offset < $1.offset : $0.element.position < $1.element.position
        }
        var candidates = Set<UUID>()
        var needsMeasurement = Set<UUID>()
        for (index, entry) in ordered.enumerated() {
            let marker = entry.element, x = marker.position * scale
            let potentiallyVisible: Bool
            if !facesLeft || marker.position == 0 {
                let nextX = index + 1 < ordered.count ? ordered[index + 1].element.position * scale : .infinity
                let regionEnd = facesLeft ? Double.infinity : (regionEnds[marker.id] ?? .infinity) * scale
                // A right-facing flag cannot cross the next marker or region
                // end. Keep the eight-point minimum target even for short flags.
                let rightLimit = max(x + 8, min(nextX - 3, regionEnd))
                potentiallyVisible = x <= viewport.maxX && rightLimit >= viewport.minX
            } else {
                // Left-facing flags cannot cross the previous marker. At zero
                // its right-facing width contributes to the next marker's gap;
                // zero is a conservative lower bound until that label is read.
                let previousX = index > 0 ? ordered[index - 1].element.position * scale : 0
                let leftLimit = max(0, min(x - 8, previousX + 3))
                potentiallyVisible = max(8, x) >= viewport.minX && leftLimit <= viewport.maxX
            }
            guard potentiallyVisible || marker.id == draggingID else { continue }
            candidates.insert(marker.id)
            needsMeasurement.insert(marker.id)
            if facesLeft, index > 0, marker.position > 0, ordered[index - 1].element.position == 0 {
                needsMeasurement.insert(ordered[index - 1].element.id)
            }
        }
        let measured = Dictionary(uniqueKeysWithValues: markers.filter { needsMeasurement.contains($0.id) }.map {
            ($0.id, labels.width(label($0)))
        })
        // Retain all neighbours when constraining widths; culling them first
        // would grow flags near a viewport edge or change tied-marker ordering.
        let widths = TimelineMarker.flagWidths(markers, scale: scale, widths: measured,
            regionEnds: regionEnds, facesLeft: facesLeft)
        return markers.compactMap { marker in
            guard candidates.contains(marker.id) else { return nil }
            let x = marker.position * scale, width = max(8, widths[marker.id] ?? 0)
            let left = facesLeft && marker.position > 0 ? max(0, x - width) : x
            guard marker.id == draggingID || left + width >= viewport.minX && left <= viewport.maxX else { return nil }
            return Self(marker: marker, left: left, width: width)
        }
    }
}

/// Native header lanes retain their stable neighbours and both text metrics.
/// Drawing uses the raster label's medium font; input keeps the original
/// semibold measurement. Only positions and width constraints depend on zoom.
private struct NativeTimelineMarkerLayout {
    private struct Entry {
        let marker: TimelineMarker
        let drawingWidth: Double
        let inputWidth: Double
        let nextPosition: Double
        let regionEnd: Double
    }
    private let entries: [Entry]
    private let orderedEntries: [Entry]
    private let maximumWidth: Double
    private let positionIndex: TimelineVisibleClipIndex
    private let indicesByID: [UUID: Int]
    var count: Int { entries.count }

    init(_ markers: [TimelineMarker], drawingWidths: [UUID: Double],
         inputWidths: [UUID: Double], regionEnds: [UUID: Double]) {
        let ordered = markers.indices.sorted {
            markers[$0].position == markers[$1].position ? $0 < $1 : markers[$0].position < markers[$1].position
        }
        var nextPositions = Array(repeating: Double.infinity, count: markers.count)
        for index in ordered.indices.dropLast() {
            nextPositions[ordered[index]] = markers[ordered[index + 1]].position
        }
        let entries = markers.indices.map { index in
            let marker = markers[index]
            return Entry(marker: marker, drawingWidth: drawingWidths[marker.id] ?? 0,
                inputWidth: inputWidths[marker.id] ?? 0, nextPosition: nextPositions[index],
                regionEnd: regionEnds[marker.id] ?? .infinity)
        }
        self.entries = entries
        positionIndex = TimelineVisibleClipIndex(intervals: markers.map { ($0.position, $0.position) })
        indicesByID = Dictionary(uniqueKeysWithValues: markers.enumerated().map { ($0.element.id, $0.offset) })
        orderedEntries = ordered.map { entries[$0] }
        maximumWidth = max(8, entries.map { max($0.drawingWidth, $0.inputWidth) + 10 }.max() ?? 8)
    }

    /// One tempo target per visible eight-point column. At distant zoom many
    /// changes share the same pixel; they remain in the model and become
    /// individually editable as soon as zoom separates their positions.
    func forEachTempoProjection(scale: Double, viewport: CGRect, draggingID: UUID?,
                                _ visit: (TimelineMarker, Double, Double, MarkerTargetGeometry?) -> Void) {
        guard scale.isFinite, scale > 0, !orderedEntries.isEmpty else { return }
        func lowerBound(_ position: Double) -> Int {
            var low = 0, high = orderedEntries.count
            while low < high {
                let middle = (low + high) / 2
                if orderedEntries[middle].marker.position < position { low = middle + 1 } else { high = middle }
            }
            return low
        }
        func project(_ entry: Entry) {
            let marker = entry.marker, x = marker.position * scale
            let gap = entry.nextPosition * scale - x - 3, end = entry.regionEnd * scale - x
            let drawingWidth = min(entry.drawingWidth + 10, gap, end)
            let measured = min(entry.inputWidth + 10, gap, end)
            let width = max(8, measured >= 18 ? measured : 0)
            let target = marker.id == draggingID || x + width >= viewport.minX && x <= viewport.maxX
                ? MarkerTargetGeometry(marker: marker, left: x, width: width) : nil
            visit(marker, x, drawingWidth >= 18 ? drawingWidth : 0, target)
        }
        var index = lowerBound(max(0, (Double(viewport.minX) - maximumWidth) / scale))
        var includedDrag = false
        while index < orderedEntries.count {
            let x = orderedEntries[index].marker.position * scale
            if x > viewport.maxX + 1 { break }
            let next = (floor(x / 8) + 1) * 8 / scale
            let nextIndex = max(index + 1, lowerBound(next))
            // Earlier entries in this column cannot fit a head before their
            // neighbour. The last entry can, and must not be skipped at zooms
            // where it has ample room to the next tempo.
            let entry = orderedEntries[nextIndex - 1]
            project(entry)
            if entry.marker.id == draggingID { includedDrag = true }
            // Jump directly to the next screen column without visiting every
            // tempo in a dense ramp. Columns use world coordinates, so panning
            // does not continually choose different representatives.
            index = nextIndex
        }
        if !includedDrag, let draggingID, let index = indicesByID[draggingID] { project(entries[index]) }
    }

    func forEachProjection(scale: Double, viewport: CGRect, draggingID: UUID?,
                           _ visit: (TimelineMarker, Double, Double, MarkerTargetGeometry?) -> Void) {
        guard scale.isFinite, scale > 0 else { return }
        var indices = positionIndex.indices(from: (Double(viewport.minX) - maximumWidth - 1) / scale,
            through: (Double(viewport.maxX) + 1) / scale)
        if let draggingID, let index = indicesByID[draggingID], !indices.contains(index) {
            indices.append(index); indices.sort()
        }
        for index in indices {
            let entry = entries[index]
            let marker = entry.marker, x = marker.position * scale
            let nextX = entry.nextPosition * scale, endX = entry.regionEnd * scale
            // Keep the operation order and 18-point flag/8-point input gates
            // identical to TimelineMarker.flagWidths and MarkerTargetGeometry.
            let drawingWidth = min(entry.drawingWidth + 10, nextX - x - 3, endX - x)
            var target: MarkerTargetGeometry?
            let rightLimit = max(x + 8, min(nextX - 3, endX))
            if marker.id == draggingID || x <= viewport.maxX && rightLimit >= viewport.minX {
                let measuredWidth = min(entry.inputWidth + 10, nextX - x - 3, endX - x)
                let width = max(8, measuredWidth >= 18 ? measuredWidth : 0)
                if marker.id == draggingID || x + width >= viewport.minX && x <= viewport.maxX {
                    target = MarkerTargetGeometry(marker: marker, left: x, width: width)
                }
            }
            visit(marker, x, drawingWidth >= 18 ? drawingWidth : 0, target)
        }
    }
}

private struct MarkerEditTargets: View {
    let song: Song
    let markers: [TimelineMarker]
    let scale: Double
    let viewport: CGRect
    let facesLeft: Bool
    let edit: (TimelineMarker) -> Void
    let delete: (UUID) -> Void
    let seek: (TimelineMarker) -> Void
    var draggingID: UUID? = nil
    var drag: ((TimelineMarker, CGFloat, Bool) -> Void)? = nil
    var body: some View {
        let targets = MarkerTargetGeometry.visible(markers, scale: scale, viewport: viewport, facesLeft: facesLeft,
            regionEnds: markers.first?.isTempo == true ? [:] : song.markerRegionEnds,
            draggingID: draggingID, labels: markers.first?.isTempo == true ? .tempo : .shared, label: song.markerLabel)
        ZStack(alignment: .topLeading) {
            ForEach(targets) { target in
                let marker = target.marker
                MarkerEditAnchor(normalCursor: !marker.isTempo && marker.sourceRegionID == nil && marker.unifiedRegionID == nil, edit: { edit(marker) }, delete: {
                    if marker.unifiedRegionID == nil, marker.sourceRegionID == nil { delete(marker.id) }
                }, seek: { seek(marker) }, drag: song.canDragMarker(marker) ? drag.map { action in { delta, ended in action(marker, delta, ended) } } : nil)
                    .frame(width: target.width, height: TimelineHeaderBands.markerHeight(tempo: marker.isTempo))
                    .offset(x: target.left)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
#endif

func drawMarkerFlag(_ marker: TimelineMarker, rect: CGRect, context: inout GraphicsContext) {
    if marker.sourceRegionID != nil || marker.unifiedRegionID != nil {
        let shape = Path(roundedRect: rect.insetBy(dx: 0.6, dy: 0.6), cornerRadius: 3)
        context.fill(shape, with: .color(Color(hex: marker.color)))
        context.stroke(shape, with: .color(JarasTheme.yellow), lineWidth: 1.2)
    } else { context.fill(Path(rect), with: .color(Color(hex: marker.color))) }
}

private struct ItemTunerEditor: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var show: ShowController
    let items: Set<UUID>
    private var clips: [AudioClip] {
        (show.current?.tracks ?? []).filter { $0.kind == .standard }.flatMap(\.clips)
            .filter { items.contains($0.id) && $0.midi == nil }
    }
    private func change(_ id: UUID, by step: Double) {
        #if os(macOS)
        let together = NSEvent.modifierFlags.contains(.shift)
        #else
        let keyboard = GCKeyboard.coalesced?.keyboardInput
        let together = keyboard?.button(forKeyCode: .leftShift)?.isPressed == true || keyboard?.button(forKeyCode: .rightShift)?.isPressed == true
        #endif
        show.adjustItemPitch(together ? Set(clips.map(\.id)) : [id], by: step)
    }
    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Text(verbatim: "Tuner").font(.jarasTitle3.bold())
                Spacer()
                Text(verbatim: "±12 st").font(.jarasCaption).foregroundStyle(JarasTheme.secondary)
            }
            if clips.count > 1 {
                Text("Hold Shift and click − or + to adjust all listed items by the same amount.")
                    .font(.jarasCaption).foregroundStyle(JarasTheme.secondary)
                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            }
            ScrollView {
                VStack(spacing: 10) {
                    ForEach(clips) { clip in
                        let pitch = clip.pitchSemitones ?? 0
                        HStack(spacing: 8) {
                            Text(verbatim: clip.name).font(.jarasSystem(size: 13, weight: .semibold)).lineLimit(2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Button { change(clip.id, by: -1) } label: {
                                Image(systemName: "minus").frame(width: 28, height: 28)
                            }.disabled(pitch <= -12).accessibilityLabel("Lower pitch")
                            Text(verbatim: String(format: "%+.2g st", pitch)).monospacedDigit()
                                .foregroundStyle(JarasTheme.green).frame(width: 48)
                            Button { change(clip.id, by: 1) } label: {
                                Image(systemName: "plus").frame(width: 28, height: 28)
                            }.disabled(pitch >= 12).accessibilityLabel("Raise pitch")
                        }.padding(10).background(JarasTheme.display).cornerRadius(7)
                    }
                }
            }.frame(height: min(300, CGFloat(max(1, clips.count)) * 58))
                .disabled(!show.tunerInputAllowed).opacity(show.tunerInputAllowed ? 1 : 0.45)
            HStack { Spacer(); Button("Close") { dismiss() }.keyboardShortcut(.defaultAction) }
        }.padding(20).frame(width: 440).background(JarasTheme.panel).foregroundStyle(JarasTheme.text)
    }
}

/// Pending cuts are UI state only: audio and the arrangement stay intact until paste succeeds.
private struct GridCutItemsOverlay: View {
    let song: Song
    let rows: TrackRowLayout
    let items: Set<UUID>
    let rulerHeight: CGFloat
    let scale: Double
    let viewport: CGRect
    var body: some View {
        Canvas { context, _ in
            context.translateBy(x: -viewport.minX, y: -viewport.minY)
            // This overlay covers the pinned ruler and tempo envelope too. Items
            // scrolled beneath them are hidden there, so their dimming must be.
            context.clip(to: Path(CGRect(x: viewport.minX, y: viewport.minY + rulerHeight,
                width: viewport.width, height: max(0, viewport.height - rulerHeight))))
            for (index, track) in song.tracks.enumerated() {
                for clip in track.clips where items.contains(clip.id) {
                    let rect = CGRect(x: clip.startTime * scale + 1,
                        y: rulerHeight + rows.offsets[index] + rows.itemLaneOffset(clip.id, track: index) + GridSelectionItem.verticalInset,
                        width: max(2, clip.duration * scale - 2), height: max(0, rows.itemLaneHeight(clip.id, track: index) - 2 * GridSelectionItem.verticalInset))
                    guard rect.intersects(viewport) else { continue }
                    context.fill(Path(roundedRect: rect, cornerRadius: 3), with: .color(JarasTheme.background.opacity(0.55)))
                }
            }
        }.frame(width: viewport.width, height: viewport.height).clipped()
            .offset(x: viewport.minX, y: viewport.minY)
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}
