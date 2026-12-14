import SwiftUI
import UniformTypeIdentifiers
import Combine
#if os(macOS)
/// A single detached host owns the Setlist and its optional Parts sidebar.
/// Dock placement remains in MainView so closing this window restores that side.
@MainActor final class DetachedSetlistWindow: NSObject, ObservableObject, NSWindowDelegate {
    @Published private(set) var isDetached = false
    @Published private(set) var isVisible = false
    private func remember(detached: Bool, visible: Bool) {
        WorkspaceLayoutPreferences.storage.set(detached, forKey: "jaras.layout.setlist.detached")
        WorkspaceLayoutPreferences.storage.set(visible, forKey: "jaras.layout.setlist.visible")
    }
    private(set) var window: NSWindow?
    private var host: NSHostingView<AnyView>?
    private var onDock: () -> Void = {}
    private var partsVisible = false

    func open<Content: View>(onDock: @escaping () -> Void = {}, @ViewBuilder content: () -> Content) {
        self.onDock = onDock
        remember(detached: true, visible: true)
        if let window {
            update(content: content)
            if window.isMiniaturized { window.deminiaturize(nil) }
            ProjectionWindow.presentWorkspaceWindow(window); isVisible = true
            return
        }
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        ProjectionWindow.followWorkspaceWindow(panel, independent: true)
        panel.title = "CatLive · Setlist"
        panel.minSize = NSSize(width: 224, height: 300)
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        let view = NSHostingView(rootView: AnyView(content().interfaceScaled()))
        if #available(macOS 13, *) { view.sizingOptions = [] }
        if #available(macOS 13.3, *) { view.safeAreaRegions = [] }
        panel.contentView = view
        InterfaceScaling.shared.register(panel)
        panel.setFrameAutosaveName("CatLiveDetachedSetlist")
        if !panel.setFrameUsingName("CatLiveDetachedSetlist") { panel.center() }
        host = view; window = panel
        setPartsVisible(partsVisible)
        isDetached = true; isVisible = true
        ProjectionWindow.presentWorkspaceWindow(panel)
    }

    func update<Content: View>(@ViewBuilder content: () -> Content) {
        host?.rootView = AnyView(content().interfaceScaled())
    }
    func setPartsVisible(_ visible: Bool) {
        partsVisible = visible
        guard let window else { return }
        let factor = InterfaceScaling.shared.factor
        window.minSize.width = (visible ? 560 : 224) * factor
        guard visible, let content = window.contentView, content.frame.width < 600 * factor else { return }
        window.setContentSize(NSSize(width: 600 * factor, height: content.frame.height))
    }
    func hide() { remember(detached: true, visible: false); window?.orderOut(nil); isVisible = false }
    /// Programmatic teardown must not re-dock an outgoing project's Setlist.
    func close(preserveState: Bool = false) {
        if !preserveState { remember(detached: false, visible: false) }
        window?.delegate = nil
        window?.close(); window?.contentView = nil
        window = nil; host = nil; onDock = {}
        isVisible = false; isDetached = false
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        let restoreDock = onDock
        close()
        restoreDock()
        return false
    }
    func windowDidMiniaturize(_ notification: Notification) { isVisible = false }
    func windowDidDeminiaturize(_ notification: Notification) { isVisible = true }
    func windowDidResize(_ notification: Notification) {
        // InterfaceScaling resizes registered windows when the scale changes.
        // Reapply the active panel's minimum after that resize as well.
        window?.minSize.width = (partsVisible ? 560 : 224) * InterfaceScaling.shared.factor
    }
}
#endif
/// Focus follows the visible parent without changing a drawer's manual state.
private func setlistVisibleRegionID(_ id: UUID, parent: UUID?, expanded: Set<UUID>) -> UUID {
    if let parent, !expanded.contains(parent) { return parent }
    return id
}
/// A queued drawer song owns its highlight while visible; the occurrence still
/// controls playlist progression and is retained when the drawer is closed.
private func setlistQueuedRegionID(_ region: UUID?, occurrence: UUID?, parent: UUID?, expanded: Set<UUID>) -> UUID? {
    guard let region else { return occurrence }
    if let parent {
        if expanded.contains(parent), occurrence == nil || occurrence == parent || occurrence == region { return region }
        return occurrence ?? parent
    }
    return occurrence ?? region
}
@MainActor private final class SetlistEntryCache {
    struct Key: Equatable {
        let controller: ObjectIdentifier
        let project: UUID
        let projectRevision: UInt64
        let setlistRevision: UInt64
        let song: UUID?
        let playlist: UUID?
        let expanded: Set<UUID>
        var order: Int = 0
    }
    struct Content {
        let entries: [SetlistEntry]
        let unifiedRegionIDs: Set<UUID>
        var regionIDs: [UUID: Int] = [:]
        var regionParents: [UUID: UUID] = [:]
    }
    private var key: Key?
    private var cached = Content(entries: [], unifiedRegionIDs: [])
    func content(for key: Key, build: () -> Content) -> Content {
        if self.key == key { return cached }
        cached = build(); self.key = key
        return cached
    }
}
enum SetlistDisplayMode: String {
    case normal, compact
    static let key = "jaras.setlist.mode"
    func regionHeight(_ normal: CGFloat) -> CGFloat { self == .compact ? normal * 0.7 : normal }
}

struct SongListView: View {
    @AppStorage(JarasInterfaceTheme.preferenceKey) private var interfaceTheme = JarasInterfaceTheme.defaultTheme
    @AppStorage("jaras.language") private var language = "en"
    @Environment(\.multitrackAction) private var multitrackAction
    @Environment(\.convertRegionImages) private var convertRegionImages
    @Environment(\.exportRegionVideos) private var exportRegionVideos
    var mediaDirectory: URL?
    var partsOpen: Bool = false
    var toggleParts: () -> Void = {}
    #if os(macOS)
    let show: ShowController
    @StateObject private var updates: ShowPresentationObserver
    var sidebarScrollController: SidebarScrollController? = nil
    init(show: ShowController, mediaDirectory: URL? = nil, sidebarScrollController: SidebarScrollController? = nil, partsOpen: Bool = false, toggleParts: @escaping () -> Void = {}) {
        self.show = show; self.mediaDirectory = mediaDirectory; self.sidebarScrollController = sidebarScrollController
        self.partsOpen = partsOpen; self.toggleParts = toggleParts
        _updates = StateObject(wrappedValue: show.presentationObserver)
    }
    #else
    @ObservedObject var show: ShowController
    init(show: ShowController, mediaDirectory: URL? = nil, partsOpen: Bool = false, toggleParts: @escaping () -> Void = {}) {
        self.show = show; self.mediaDirectory = mediaDirectory; self.partsOpen = partsOpen; self.toggleParts = toggleParts
    }
    #endif
    private struct EntryEdit: Identifiable { let id: UUID; let name: String; let color: UInt32; let block: Bool; var regionTargets: Set<UUID> = [] }
    // Only the presentation host observes editor changes; opening a dialog must
    // not rebuild every row in a large playlist.
    private final class EntryEditorState: ObservableObject {
        @Published var entry: EntryEdit?
        @Published var uppercaseName = true
    }
    @State private var entryEditor = EntryEditorState()
    private var editingEntry: EntryEdit? {
        get { entryEditor.entry }
        nonmutating set { entryEditor.entry = newValue }
    }
    private var editingUppercaseName: Bool {
        get { entryEditor.uppercaseName }
        nonmutating set { entryEditor.uppercaseName = newValue }
    }
    @State private var entryCache = SetlistEntryCache()
    @State private var expandedRegions: Set<UUID> = []
    private struct EntryRemoval {
        let ids: Set<UUID>
        let project: UUID
        let song: UUID
        let playlist: UUID?
        let blocksOnly: Bool
    }
    @State private var removal: EntryRemoval?
    @State private var confirmingRemoval = false
    @State private var multiLoopRegion: Part?
    @State private var regionExport: RegionAudioExportRequest?
    @AppStorage("jaras.setlist.idMode") private var idMode = "playlist"
    @AppStorage(SetlistDisplayMode.key) private var setlistMode = SetlistDisplayMode.normal
    private var regionRowHeight: CGFloat { setlistMode.regionHeight(34) }
    @AppStorage("jaras.setlist.fontStyle") private var fontStyle = 0
    @ObservedObject private var allRegionsTextColor = AppearanceColor.shared("jaras.setlist.allRegionsTextColor", default: 0xffffff)
    @ObservedObject private var playlistTextColor = AppearanceColor.shared("jaras.setlist.playlistTextColor", default: 0x00ff9a)
    @AppStorage(SetlistEntry.followBlockColorKey) private var followBlockColor = false
    @ObservedObject private var unifiedTextColor = AppearanceColor.shared("jaras.setlist.unifiedTextColor", default: 0xffeb3b)
    @ObservedObject private var blockTextColor = AppearanceColor.shared("jaras.setlist.blockTextColor", default: 0x69ed91)
    @AppStorage("jaras.blocks.symbol") private var defaultBlockSymbol = true
    @State private var showingBlockDefaults = false
    @State private var blockSymbolDraft = true
    @State private var createdBlock: UUID?
    @State private var selectedEntries: Set<UUID> = []
    @State private var entrySelectionAnchor: UUID?
    @State private var rowFocus: (id: UUID, regionRequest: UUID, setlistRequest: UUID)?
    @State private var playlistMaximumListHeight: CGFloat = 500
    @State private var choosingPlaylist = false
    @State private var showingPlaylistCopyResult = false
    @State private var playlistCopySucceeded = false
    @AppStorage("jaras.setlist.allRegionsOrder") private var allRegionsOrder = 0
    @State private var creatingPlaylist = false
    @State private var addingToPlaylist: UUID?
    @State private var showingAutoOptions = false
    @State private var subplayTrackSelection: SubplayTrackSelectionRequest?
    @State private var configInitRegion: Part?
    @State private var configInitSelection = 1
    @State private var searching = false
    @State private var highlightedSearchID: UUID?
    @State private var query = ""
    @FocusState private var searchFocused: Bool
    private func visibleFocusID(_ id: UUID) -> UUID {
        setlistVisibleRegionID(id, parent: show.playlistRegion(id)?.parentRegionID,
                               expanded: expandedRegions)
    }
    private func requestRemoval(_ ids: Set<UUID>, keyboard: Bool) {
        guard !creatingPlaylist, !choosingPlaylist, !searching, editingEntry == nil,
              let song = show.current else { return }
        let blocks = Set(show.listedBlocks.map(\.id))
        let allowed = show.deletableSetlistEntries(keyboard ? ids.intersection(blocks) : ids)
        guard !allowed.isEmpty else { return }
        removal = EntryRemoval(ids: allowed, project: show.snapshot.project.id, song: song.id,
                               playlist: show.selectedRegionPlaylist?.id,
                               blocksOnly: allowed.isSubset(of: blocks))
        confirmingRemoval = true
    }
    private func selectEntry(_ id: UUID, visible: [SetlistEntry], phase: SetlistSelectionPhase = .release) {
        #if os(macOS)
        let flags = NSApp.currentEvent?.modifierFlags ?? []
        let extending = flags.contains(.shift)
        let toggling = flags.contains(.command) || flags.contains(.control)
        #else
        let extending = false, toggling = false
        #endif
        #if os(macOS)
        // Keep the complete drag payload until a plain click is released.
        if phase.preservesSelection(selected: selectedEntries.contains(id), count: selectedEntries.count, modifying: extending || toggling),
           show.selectedRegionPlaylist != nil,
           let part = show.playlistRegion(id), part.parentRegionID == nil { return }
        #endif
        if extending, let anchor = entrySelectionAnchor.map(visibleFocusID),
           let first = visible.firstIndex(where: { $0.id == anchor }), let last = visible.firstIndex(where: { $0.id == id }) {
            let range = Set(visible[min(first,last)...max(first,last)].map(\.id))
            selectedEntries = toggling ? selectedEntries.union(range) : range
        } else if toggling {
            if !selectedEntries.insert(id).inserted { selectedEntries.remove(id) }
            entrySelectionAnchor = id
        } else {
            selectedEntries = [id]; entrySelectionAnchor = id
            if let entry = visible.first(where: { $0.id == id }), case .region = entry {
                show.focusRegion(id)
                rowFocus = show.focusedRegion == id ? (id, show.regionFocusRequest, show.setlistFocusRequest) : nil
                if show.focusedRegion == nil { selectedEntries = []; entrySelectionAnchor = nil }
            }
        }
        show.smkNavigation.selectSongs()
        show.selectSetlistBlock(selectedEntries.count == 1 ? selectedEntries.first : nil)
    }
    private func shouldRevealSetlistFocus(_ id: UUID) -> Bool {
        guard let rowFocus else { return true }
        return rowFocus.id != id || rowFocus.regionRequest != show.regionFocusRequest || rowFocus.setlistRequest != show.setlistFocusRequest
    }
    var body: some View {
        let song = show.current
        let playlist = show.selectedRegionPlaylist
        let setlist = show.regionSetlist
        let content = entryCache.content(for: SetlistEntryCache.Key(controller: ObjectIdentifier(show), project: show.snapshot.project.id, projectRevision: show.projectRevision, setlistRevision: show.setlistRevision, song: song?.id, playlist: setlist.selectedId, expanded: expandedRegions, order: playlist == nil ? allRegionsOrder : 0)) {
            let children = Dictionary(grouping: (song?.parts ?? []).filter { $0.parentRegionID != nil }, by: { $0.parentRegionID! })
            let roots = playlist == nil ? SetlistDisplayOrder.entries(show.setlistEntries, mode: allRegionsOrder) : show.setlistEntries
            let entries = roots.flatMap { entry -> [SetlistEntry] in
                guard expandedRegions.contains(entry.id) else { return [entry] }
                let nested = (children[entry.id] ?? []).sorted { $0.startTime == $1.startTime ? $0.endTime < $1.endTime : $0.startTime < $1.startTime }
                return [entry] + nested.enumerated().map { .region($0.element, number: $0.offset + 1) }
            }
            return SetlistEntryCache.Content(entries: entries, unifiedRegionIDs: Set(children.keys),
                regionIDs: Dictionary(uniqueKeysWithValues: (song?.parts ?? []).enumerated().map { ($0.element.id, $0.offset + 1) }),
                regionParents: Dictionary(uniqueKeysWithValues: children.flatMap { parent, parts in parts.map { ($0.id, parent) } }))
        }
        let regionIDs = content.regionIDs
        let visible = content.entries
        let inheritedColors = playlist != nil && followBlockColor ? SetlistEntry.blockTextColors(in: visible) : [:]
        let continuingDrawerRows = Set(zip(visible, visible.dropFirst()).compactMap { current, next -> UUID? in
            guard case .region(let child, _) = current,
                  let parent = child.parentRegionID, expandedRegions.contains(parent),
                  case .region(let following, _) = next, following.parentRegionID == parent else { return nil }
            return child.id
        })
        let visibleSelection = Set(selectedEntries.map {
            setlistVisibleRegionID($0, parent: content.regionParents[$0], expanded: expandedRegions)
        })
        let transport = show.snapshot.transport
        let playing = transport.playing ? song?.parts.first(where: { $0.id == transport.regionId }) : nil
        let playingBounds = playing?.parentRegionID.flatMap { parent in song?.parts.first(where: { $0.id == parent }) } ?? playing
        let ignoredRegion = transport.ignoreNextRegionId.flatMap { id in song?.parts.first { $0.id == id } }
        let displayedPlaying = transport.playing ? song?.playingSetlistRegion(ignoredRegion?.id ?? transport.regionId, position: ignoredRegion?.startTime ?? transport.position, expanded: expandedRegions) : nil
        let displayedPlayingID = transport.playing ? (transport.playlistEntryId.flatMap { show.isPlaylistDuplicate($0) ? $0 : nil } ?? displayedPlaying?.id) : nil
        let displayedQueuedID = setlistQueuedRegionID(transport.queuedRegionId, occurrence: transport.queuedPlaylistEntryId,
            parent: transport.queuedRegionId.flatMap { content.regionParents[$0] }, expanded: expandedRegions)
        let playbackEnd = transport.ignoreNextEnd ?? playingBounds?.endTime ?? transport.position
        VStack(spacing: 0) {
            GeometryReader { geometry in
                HStack(spacing: 3) {
                    Button { show.toggleRegionAuto() } label: {
                        Text("AUTO").font(.jarasSystem(size: 9, weight: .bold))
                            .foregroundStyle(setlist.autoAdvance ? .black : JarasTheme.secondary)
                            .frame(width: max(0, (geometry.size.width - 6) / 3), height: 26)
                            .background(setlist.autoAdvance ? JarasTheme.yellow : JarasTheme.panel)
                            .clipShape(RoundedRectangle(cornerRadius: 4)).contentShape(Rectangle())
                            .modifier(JarasBlink(active: setlist.autoAdvance))
                    }.buttonStyle(.plain).jarasHelp("Queue the next song automatically")
                        .immediateRightClick { showingAutoOptions = true }
                        .popover(isPresented: $showingAutoOptions) {
                            VStack(alignment: .leading, spacing: 14) {
                                Toggle("Run queue until the end of the block", isOn: Binding(get: { show.regionSetlist.autoUntilBlockEnd == true }, set: { show.setAutoUntilBlockEnd($0) }))
                                Toggle("Without playback", isOn: Binding(get: { show.regionSetlist.preparesWithoutPlayback }, set: { show.setPrepareWithoutPlayback($0) }))
                                if !show.regionSetlist.preparesWithoutPlayback {
                                    Toggle("Automatic Subplay", isOn: Binding(get: { show.regionSetlist.automaticSubplay == true }, set: { show.setAutomaticSubplay($0) }))
                                    Picker("Start before the end", selection: Binding(get: { show.regionSetlist.subplayLeadSelection }, set: { selection in
                                        if selection == 11 {
                                            show.setAutomaticSubplay(show.regionSetlist.automaticSubplay == true, next: true)
                                            return
                                        }
                                        let count = (selection + 1) / 2
                                        show.setAutomaticSubplay(show.regionSetlist.automaticSubplay == true,
                                            seconds: selection % 2 == 1 ? Double(count) : nil,
                                            bars: selection % 2 == 0 ? count : nil)
                                    })) {
                                        ForEach(1...5, id: \.self) { count in
                                            Text("\(count)s").tag(count * 2 - 1)
                                            Text(verbatim: "\(count) " + JarasLocalization.string(count == 1 ? "bar" : "bars")).tag(count * 2)
                                        }
                                        Text(verbatim: "Next").tag(11)
                                    }.disabled(show.regionSetlist.automaticSubplay != true)
                                    Button(JarasLocalization.string("Choose tracks")) {
                                        let request = SubplayTrackSelectionRequest(
                                            tracks: show.current?.tracks ?? [],
                                            selected: Set(show.regionSetlist.subplayExclusiveTrackIDs ?? []))
                                        showingAutoOptions = false
                                        DispatchQueue.main.async { subplayTrackSelection = request }
                                    }

                                }
                            }.toggleStyle(.automatic).padding(18).frame(width: 320)
                        }
                    Button {
                        if playlist == nil { allRegionsOrder = (allRegionsOrder + 1) % 3 }
                        else { createdBlock = show.addSetlistBlock(namePrefix: JarasLocalization.string("Bloco")) }
                    } label: {
                        Text(verbatim: playlist == nil ? ["Timeline", "A-Z", "Z-A"][min(2,max(0,allRegionsOrder))] : JarasLocalization.string("Blocks").uppercased()).font(.jarasSystem(size: 9, weight: .bold)).frame(width: max(0, (geometry.size.width - 6) / 3), height: 26)
                            .background(JarasTheme.panel).clipShape(RoundedRectangle(cornerRadius: 4)).contentShape(Rectangle())
                    }.buttonStyle(.plain).jarasHelp("Add a setlist block").accessibilityLabel("Blocks")
                        .immediateRightClick {
                            guard show.selectedRegionPlaylist != nil else { return }
                            blockSymbolDraft = defaultBlockSymbol; showingBlockDefaults = true
                        }

                    RegionStopButton(active: setlist.stopsAtRegionEnd, width: max(0, (geometry.size.width - 6) / 3)) { show.toggleRegionStop() }
                }
            }.frame(height: 26).padding(.horizontal, 8).padding(.top, 6).padding(.bottom, 6)
            HStack(spacing: 3) {
                Button { choosingPlaylist.toggle() } label: {
                    HStack(spacing: 3) {
                        Group { if let playlist { Text(playlist.name) } else { Text("All regions") } }.lineLimit(1)
                        Spacer(minLength: 3)
                        Image(systemName: "chevron.down").font(.jarasSystem(size: 8))
                    }.font(.jarasSystem(size: 12, weight: .semibold))
                        .padding(.horizontal, 7).frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
                        .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.white.opacity(0.45)))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).jarasHelp("Choose playlist")
                    .contextMenu {
                        Button(JarasLocalization.string("Copy to share")) { copyPlaylist(playlist?.id) }
                            .disabled(song == nil)
                        if let playlist {
                            Button(JarasLocalization.string("Add regions")) { beginAddingToPlaylist(playlist.id) }
                        }
                    }
                    #if os(macOS)
                    .background(PlaylistPopoverSpaceReader { height in
                        if abs(playlistMaximumListHeight - height) > 0.5 { playlistMaximumListHeight = height }
                    })
                    #endif
                    .popover(isPresented: $choosingPlaylist, arrowEdge: .bottom) {
                        PlaylistSelectionPanel(show: show, isPresented: $choosingPlaylist, maximumListHeight: $playlistMaximumListHeight,
                                               addRegions: beginAddingToPlaylist, copyPlaylist: copyPlaylist) { query = "" }
                    }
                Button {
                    addingToPlaylist = nil; choosingPlaylist = false; creatingPlaylist = true
                } label: { Image(systemName: "plus").frame(width: 27, height: 30).contentShape(Rectangle()) }
                    .buttonStyle(.plain).jarasHelp("Create playlist").accessibilityLabel("Create playlist")
                Button { searching.toggle() } label: {
                    Image(systemName: "magnifyingglass").foregroundStyle(query.isEmpty ? .white : JarasTheme.green)
                        .frame(width: 27, height: 30).contentShape(Rectangle())
                }.buttonStyle(.plain).jarasHelp("Search songs (Tab)").accessibilityLabel("Search songs")
                    .popover(isPresented: $searching, attachmentAnchor: .rect(.bounds), arrowEdge: .top) { searchPanel }
            }.padding(.horizontal, 8).padding(.bottom, 6)
            ScrollViewReader { scroll in
                ScrollView(showsIndicators: false) {
                    LazyVStack(spacing: 4) {
                        ForEach(visible) { entry in
                            switch entry {
                            case .block(let block):
                                SetlistBlockRow(block: block, nameColor: UInt32(blockTextColor.value), showSymbols: showingBlockDefaults ? blockSymbolDraft : defaultBlockSymbol, fontStyle: fontStyle, selected: selectedEntries.contains(block.id))
                                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(selectedEntries.contains(block.id) ? JarasTheme.green : .clear, lineWidth: 1))
                                    .onTapGesture { selectEntry(block.id, visible: visible) }
                                    .contextMenu {
                                        Button(JarasLocalization.string("Edit block")) {
                                            editingEntry = EntryEdit(id: block.id, name: block.name, color: block.color, block: true)
                                        }
                                        Button(JarasLocalization.string("Learn MIDI")) {
                                            if let number = show.setlistBlockNumber(block.id) {
                                                ControlMappings.shared.beginSetlistBlock(number)
                                            }
                                        }
                                        Divider()
                                        Button(JarasLocalization.string("Delete block"), role: .destructive) {
                                            let blocks = Set(show.listedBlocks.map(\.id))
                                            let targets: Set<UUID> = selectedEntries.contains(block.id)
                                                ? selectedEntries.intersection(blocks) : [block.id]
                                            requestRemoval(targets, keyboard: false)
                                        }
                                    }
                                    .modifier(PlaylistRegionDrag(show: show, playlist: playlist?.id, entry: block.id, block: true, selection: $selectedEntries, name: block.name, released: { selectEntry(block.id, visible: visible) }))
                                    .id(block.id)
                            case .region(let region, let number):
                            let active = displayedPlayingID == region.id
                            let inQueue = displayedQueuedID == region.id
                            let queued = transport.playing && inQueue
                            let regionEnd = active && ignoredRegion != nil ? playbackEnd : region.endTime
                            let duration = max(0.001, regionEnd - region.startTime)
                            let remaining = active ? max(0, regionEnd - transport.position) : duration
                            let progress = active ? min(1, max(0, (transport.position - region.startTime) / duration)) : 0
                            let queueRemaining = queued ? max(0, playbackEnd - transport.position) : 0
                            let queueLength = max(0.001, playbackEnd - (transport.queueStartedAt ?? transport.position))
                            RegionSetlistRow(region: region, rowHeight: regionRowHeight, fontStyle: fontStyle, nameColor: inQueue ? 0 : inheritedColors[region.id] ?? UInt32(region.parentRegionID != nil ? unifiedTextColor.value : playlist == nil ? allRegionsTextColor.value : playlistTextColor.value), number: idMode == "region" ? (regionIDs[show.playlistRegionSourceID(region.id)] ?? number) : number, selected: show.smkNavigation.focus == .songs && visibleSelection.contains(region.id),
                                             active: active, queued: queued, prepareOnly: setlist.preparesWithoutPlayback, remaining: Int(ceil(remaining)),
                                             progress: progress, queueProgress: queued ? min(1, queueRemaining / queueLength) : 0,
                                             playedLive: show.playedLiveRegionIDs.contains(show.playlistRegionSourceID(region.id)),
                                             playback: SetlistPlaybackBinding(show: show, region: region, end: regionEnd, playbackEnd: playbackEnd),
                                             expanded: content.unifiedRegionIDs.contains(region.id) ? expandedRegions.contains(region.id) : nil,
                                             toggleDrawer: {
                                                 if !expandedRegions.insert(region.id).inserted { expandedRegions.remove(region.id) }
                                             }) { phase in
                                selectEntry(region.id, visible: visible, phase: phase)
                            }.equatable().padding(.leading, region.parentRegionID == nil ? 0 : 18)
                                .overlay(alignment: .leading) {
                                    if let parent = region.parentRegionID, expandedRegions.contains(parent) {
                                        GeometryReader { geometry in
                                            Path { path in
                                                let middle = geometry.size.height / 2
                                                path.move(to: CGPoint(x: 5, y: 0))
                                                path.addLine(to: CGPoint(x: 5, y: continuingDrawerRows.contains(region.id) ? geometry.size.height + 4 : middle))
                                                path.move(to: CGPoint(x: 5, y: middle))
                                                path.addLine(to: CGPoint(x: 14, y: middle))
                                            }.stroke(JarasTheme.green.opacity(0.7), lineWidth: 1)
                                        }.frame(width: 18).allowsHitTesting(false).accessibilityHidden(true)
                                    }
                                }
                                .contextMenu {
                                    let targets = selectedEntries.contains(region.id) ? selectedEntries : [region.id]
                                    let sourceID = show.playlistRegionSourceID(region.id)
                                    let source = song?.parts.first { $0.id == sourceID } ?? region
                                    Button(JarasLocalization.string("Editar região")) { editingUppercaseName = region.usesUppercase; editingEntry = EntryEdit(id: sourceID, name: region.name, color: region.color ?? 0x705264, block: false, regionTargets: Set(targets.map(show.playlistRegionSourceID))) }
                                    Button(JarasLocalization.string("Detect BPM…")) { show.detectBPMRegions = visible.compactMap { entry in
                                        if case .region(let part, _) = entry, targets.contains(part.id) { return show.playlistRegionSourceID(part.id) }; return nil
                                    } }
                                    if targets.count == 1 && !content.unifiedRegionIDs.contains(sourceID) { Button(JarasLocalization.string("Multiloops")) { multiLoopRegion = source } }
                                    if playlist != nil && targets.count == 1 && region.parentRegionID == nil {
                                        Button(JarasLocalization.string("Duplicate region")) {
                                            if let duplicate = show.duplicatePlaylistRegion(region.id) {
                                                selectedEntries = [duplicate]; entrySelectionAnchor = duplicate
                                            }
                                        }
                                    }
                                    Button(JarasLocalization.string("Config Init")) { configInitSelection = region.subplayInitSelection; configInitRegion = source }
                                    if playlist == nil, song?.isOrdinaryRegion(source) == true {
                                        Button(JarasLocalization.string("Set region end to longest item")) { show.fitRegionEndsToItems(targets) }
                                            .disabled(show.timelineRegionsLocked)
                                        Button(JarasLocalization.string("Space regions by 30 s")) { show.spaceRegionsAfter(targets) }
                                            .disabled(show.timelineRegionsLocked)
                                    }
                                    if let convertRegionImages {
                                        Button(JarasLocalization.string("Convert Images to Video")) { convertRegionImages(sourceID) }
                                    }
                                    if let exportRegionVideos {
                                        Button(JarasLocalization.string("Export Videos")) { exportRegionVideos(sourceID) }
                                    }
                                    if let multitrackAction, source.parentRegionID == nil {
                                        Button(JarasLocalization.string("Export Multitrack")) {
                                            multitrackAction(sourceID, Set(selectedEntries.map(show.playlistRegionSourceID)))
                                        }
                                    }
                                    Button(JarasLocalization.string("Export Audio")) {
                                        guard let current = show.current else { return }
                                        let selection = AudioExportPlan.contextRegions(clicked: sourceID, selected: Set(selectedEntries.map(show.playlistRegionSourceID)), in: current)
                                        guard !selection.isEmpty else { return }
                                        regionExport = RegionAudioExportRequest(project: show.snapshot.project, song: current,
                                            regions: selection, mediaDirectory: mediaDirectory)
                                    }
                                    if region.parentRegionID == nil {
                                    Button(JarasLocalization.string(playlist == nil ? "Delete region" : "Remove from playlist"), role: .destructive) {
                                        let blocks = Set(show.listedBlocks.map(\.id))
                                        requestRemoval(targets.subtracting(blocks), keyboard: false)
                                    }
                                    }
                                }
                                .modifier(PlaylistRegionDrag(show: show, playlist: playlist?.id, entry: region.id, block: false, rowHeight: regionRowHeight, selection: $selectedEntries, locked: region.parentRegionID != nil, name: region.name, released: { selectEntry(region.id, visible: visible) }))
                                .previewSetlistRow(region.id, tracking: playlist == nil)
                                .id(region.id)
                            }
                        }
                        if visible.isEmpty {
                            Text("Select an item and press Shift + R to create a region.")
                                .font(.jarasCaption).foregroundStyle(JarasTheme.secondary).padding(12)
                        }
                    }.padding(.leading, 8)
                    // Keep the drawer button inside the scroll viewport.
                    .padding(.trailing, 2)
                    #if os(macOS)
                    .background(SetlistScrollbarsHidden())
                    .background {
                        if let sidebarScrollController { SidebarScrollProbe(controller: sidebarScrollController) }
                    }
                    #endif
                }.previewSetlistViewport(project: show.snapshot.project.id, song: song?.id)
                .onChange(of: show.focusedRegion) { id in
                    if let id {
                        selectedEntries = [id]; entrySelectionAnchor = id
                        if shouldRevealSetlistFocus(id) { scroll.scrollTo(visibleFocusID(id)) }
                    } else { selectedEntries = []; entrySelectionAnchor = nil; rowFocus = nil }
                }
                    .onChange(of: selectedEntries) { ids in
                        AudioExportSelection.shared.setRegions(Set(ids.map(show.playlistRegionSourceID)), song: show.current?.id)
                    }
                    .onChange(of: show.selectedRegionPlaylist?.id) { _ in selectedEntries = []; entrySelectionAnchor = nil; rowFocus = nil }
                    .onChange(of: show.snapshot.project.id) { _ in selectedEntries = []; entrySelectionAnchor = nil; rowFocus = nil; creatingPlaylist = false; addingToPlaylist = nil }
                    .onChange(of: show.regionFocusRequest) { request in
                        // Apply after the destination playlist has laid out, including repeated results.
                        DispatchQueue.main.async {
                            guard show.regionFocusRequest == request, let id = show.focusedRegion else { return }
                            selectedEntries = [id]; entrySelectionAnchor = id
                            if shouldRevealSetlistFocus(id) { scroll.scrollTo(visibleFocusID(id)) }
                        }
                    }
                    .onChange(of: show.setlistFocusRequest) { request in
                        DispatchQueue.main.async {
                            guard show.setlistFocusRequest == request, let id = show.focusedRegion else { return }
                            selectedEntries = [id]; entrySelectionAnchor = id
                            if shouldRevealSetlistFocus(id) { scroll.scrollTo(visibleFocusID(id)) }
                        }
                    }
                    .onChange(of: createdBlock) { id in if let id { scroll.scrollTo(id, anchor: .top) } }
            }
            SetlistFooterControls(projectID: show.snapshot.project.id, bypassed: transport.multiLoopsBypassed == true,
                liveEnabled: show.setlistLiveEnabled, partsOpen: partsOpen,
                toggleBypass: { show.send(.toggleMultiLoopBypass) },
                toggleLive: { show.toggleSetlistLive() }, toggleParts: toggleParts)
        }
        .overlay(alignment: .top) {
            if creatingPlaylist {
                SetlistPlaylistCreationPanel(show: show, addingToPlaylist: addingToPlaylist) { applied in
                    creatingPlaylist = false; addingToPlaylist = nil
                    if applied { query = "" }
                }
            }
        }
        #if os(macOS)
        .background(EditorSelectionArea(scope: .setlist) {
            guard !creatingPlaylist, !visible.isEmpty else { return false }
            selectedEntries = Set(visible.map(\.id)); entrySelectionAnchor = visible.first?.id
            show.selectSetlistBlock(nil)
            return true
        })
         .background(SetlistArrowKeys(searching: searching, search: {
            guard !creatingPlaylist else { return false }
            choosingPlaylist = false
            searching.toggle()
            searchFocused = searching
            return true
        }, searchMove: { moveSearchHighlight($0) }, searchChoose: { chooseHighlightedSearchResult() }, move: {
            guard !creatingPlaylist && !choosingPlaylist else { return false }
            show.stepRegion($0, entries: visible, commitAfterDelay: false)
            return true
        }, playlist: { direction in
            guard !creatingPlaylist && !choosingPlaylist else { return nil }
            let lists = show.regionSetlist.playlists.filter { $0.songId == show.current?.id }
            guard !lists.isEmpty else { return nil }
            let current = lists.firstIndex { $0.id == show.regionSetlist.selectedId }
            let next = current.map { ($0 + direction + lists.count) % lists.count } ?? (direction > 0 ? 0 : lists.count - 1)
            show.selectRegionPlaylist(lists[next].id); query = ""
            return lists[next].name
        }, released: { show.finishRegionNavigation() }, activate: { show.activateSetlistSelection() }, delete: { requestRemoval(selectedEntries, keyboard: true) }))
        #endif
        .onReceive(show.setlistNavigationEvents) { request in
            guard !creatingPlaylist && !choosingPlaylist else { return }
            show.stepRegion(request.direction, entries: visible)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top).background(interfaceTheme.background)
        .alert(Text(verbatim: JarasLocalization.string(playlistCopySucceeded ? "Playlist copied successfully" : "Could not copy playlist")), isPresented: $showingPlaylistCopyResult) {
            Button(JarasLocalization.string("OK"), role: .cancel) { }
        } message: {
            if playlistCopySucceeded {
                Text("Paste the list wherever you want to share it.")
            } else {
                Text("Please try copying the playlist again.")
            }
        }
        .alert(Text(verbatim: confirmingRemoval ? JarasLocalization.string(removal?.blocksOnly == true ? "Delete selected blocks?" : removal?.playlist == nil ? "Delete selected regions from the project?" : "Remove selected items from this playlist?") : ""), isPresented: $confirmingRemoval) {
            Button(JarasLocalization.string("Cancel"), role: .cancel) { removal = nil }
            Button(JarasLocalization.string(removal?.blocksOnly == true || removal?.playlist == nil ? "Delete" : "Remove from playlist"), role: .destructive) {
                if let removal, removal.project == show.snapshot.project.id, removal.song == show.current?.id,
                   removal.playlist == show.selectedRegionPlaylist?.id, show.deleteSetlistEntries(removal.ids) {
                    selectedEntries.subtract(removal.ids)
                    expandedRegions.subtract(removal.ids)
                    if let entrySelectionAnchor, removal.ids.contains(entrySelectionAnchor) { self.entrySelectionAnchor = nil }
                }
                removal = nil
            }
        } message: {
            if removal?.blocksOnly == true {
                Text("Only the selected block headers will be removed. Songs and timeline items will be kept.")
            } else if removal?.playlist == nil {
                Text("Only the selected regions will be removed. Timeline items and their audio will be kept.")
            }
        }
        .sheet(item: $subplayTrackSelection) { request in
            SubplayTrackSelectionEditor(request: request, cancel: { subplayTrackSelection = nil }) { selected in
                show.setSubplayExclusiveTracks(selected)
                subplayTrackSelection = nil
            }.id(request.id)
        }
        .sheet(item: $regionExport) { request in
            AudioExportView(project: request.project, song: request.song, mediaDirectory: request.mediaDirectory,
                            regionSelection: request.regions)
        }
        .sheet(item: $configInitRegion) { region in
            VStack(alignment: .leading, spacing: 16) {
                Text(verbatim: "Config Init").font(.jarasHeadline)
                Text(verbatim: region.name).lineLimit(2)
                Picker("Initial playback", selection: $configInitSelection) {
                    Text(verbatim: "0s").tag(0)
                    ForEach(1...Part.maxSubplayInitSeconds, id: \.self) { count in
                        Text("\(count)s").tag(count * 2 - 1)
                        if count <= Part.maxSubplayInitBars {
                            Text(verbatim: "\(count) " + JarasLocalization.string(count == 1 ? "bar" : "bars")).tag(count * 2)
                        }
                    }
                }
                HStack {
                    Button(JarasLocalization.string("Cancelar")) { configInitRegion = nil }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button(JarasLocalization.string("Salvar")) { show.setRegionInit(region.id, selection: configInitSelection); configInitRegion = nil }.keyboardShortcut(.defaultAction)
                }
            }.padding(20).frame(width: 320).background(JarasTheme.panel)
        }
        .sheet(item: $multiLoopRegion) { region in MultiLoopsEditor(show: show, regionID: region.id) }
        .background(EntryEditorHost(show: show, state: entryEditor))
        .sheet(isPresented: $showingBlockDefaults) {
            VStack(alignment: .leading, spacing: 18) {
                Text("Blocks").font(.jarasHeadline)
                Toggle("SIMBOL", isOn: $blockSymbolDraft)
                HStack {
                    Button(JarasLocalization.string("Cancelar")) { showingBlockDefaults = false }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button(JarasLocalization.string("Salvar")) { defaultBlockSymbol = blockSymbolDraft; showingBlockDefaults = false }.keyboardShortcut(.defaultAction)
                }
            }.padding(18).frame(width: 280).background(JarasTheme.panel)
        }
        .environment(\.locale, Locale(identifier: language))
    }
    private struct EntryEditorHost: View {
        @ObservedObject var show: ShowController
        @ObservedObject var state: EntryEditorState
        var body: some View {
            Color.clear.frame(width: 0, height: 0)
        .sheet(item: $state.entry) { edit in
            if !edit.block, edit.regionTargets.count <= 1, let part = show.current?.parts.first(where: { $0.id == edit.id }) {
                RegionEditor(region: part, initialColor: part.color ?? 0x705264) { name, color, uppercase in
                    show.editRegion(part.id, name: name, color: color, uppercaseName: uppercase)
                }.background(JarasTheme.panel)
            } else {
            NameColorEditor(title: edit.block ? "Edit block" : "Editar região", initialName: edit.name, initialColor: edit.color, save: { name, color in
                if edit.block { show.editSetlistBlock(edit.id, name: name, color: color) }
                else if edit.regionTargets.count > 1 { show.editRegionColors(edit.regionTargets, color: color) }
                else { show.editRegion(edit.id, name: name, color: color, uppercaseName: state.uppercaseName) }
            }, uppercaseName: edit.block || edit.regionTargets.count > 1 ? nil : $state.uppercaseName, nameEditable: edit.regionTargets.count <= 1, showsName: edit.regionTargets.count <= 1).background(JarasTheme.panel)
            }
        }
        }
    }
    private func beginAddingToPlaylist(_ id: UUID) {
        addingToPlaylist = id
        choosingPlaylist = false
        creatingPlaylist = true
    }
    private func copyPlaylist(_ id: UUID?) {
        guard let song = show.current else { return }
        let text = SetlistShareText.make(song: song, setlist: show.regionSetlist, playlistID: id,
                                        allRegionsTitle: JarasLocalization.string("All regions"),
                                        totalDurationTitle: JarasLocalization.string("Total duration"))
        guard !text.isEmpty else {
            playlistCopySucceeded = false
            choosingPlaylist = false
            DispatchQueue.main.async { showingPlaylistCopyResult = true }
            return
        }
        #if os(macOS)
        NSPasteboard.general.clearContents()
        playlistCopySucceeded = NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        playlistCopySucceeded = true
        #endif
        choosingPlaylist = false
        // Let the playlist popover close before presenting the confirmation.
        DispatchQueue.main.async { showingPlaylistCopyResult = true }
    }
    private func chooseSearchResult(_ id: UUID) {
        guard show.selectRegionSearchResult(id) else { return }
        // Search is an explicit request to reveal this child, unlike playback focus.
        if let parent = show.current?.parts.first(where: { $0.id == id })?.parentRegionID { expandedRegions.insert(parent) }
        searchFocused = false; searching = false; query = ""; choosingPlaylist = false
    }
    private func moveSearchHighlight(_ delta: Int) {
        let results = show.searchRegions(query, byRegionID: idMode == "region")
        guard !results.isEmpty else { highlightedSearchID = nil; return }
        let current = results.firstIndex { $0.id == highlightedSearchID } ?? 0
        highlightedSearchID = results[min(results.count - 1, max(0, current + delta))].id
    }
    private func chooseHighlightedSearchResult() {
        let results = show.searchRegions(query, byRegionID: idMode == "region")
        if let result = results.first(where: { $0.id == highlightedSearchID }) ?? results.first {
            chooseSearchResult(result.id)
        }
    }
    private var searchPanel: some View {
        let results = show.searchRegions(query, byRegionID: idMode == "region")
        let ids = Dictionary(uniqueKeysWithValues: (show.current?.parts ?? []).enumerated().map { ($0.element.id, $0.offset + 1) })
        return VStack(spacing: 8) {
            HStack {
                Image(systemName: "magnifyingglass")
                TextField("Search songs", text: $query).textFieldStyle(.roundedBorder).focused($searchFocused)
                    .onSubmit { chooseHighlightedSearchResult() }
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain)
            }
            ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                LazyVStack(spacing: 3) {
                    ForEach(results) { region in
                        Button { chooseSearchResult(region.id) } label: {
                            HStack(spacing: 8) {
                                if idMode == "region", let number = ids[region.id] { Text(String(format: "%02d", number)).monospacedDigit().foregroundStyle(JarasTheme.secondary) }
                                Text(region.displayName).lineLimit(1)
                                Spacer(minLength: 0)
                                Text(regionDurationText(region.endTime - region.startTime))
                                    .font(.jarasSystem(size: 10, design: .monospaced)).foregroundStyle(JarasTheme.secondary)
                            }.font(.jarasSystem(size: 12)).padding(8).frame(maxWidth: .infinity, alignment: .leading)
                                .background(highlightedSearchID == region.id ? Color(red: 36/255, green: 111/255, blue: 199/255) : JarasTheme.background).contentShape(Rectangle())
                        }.buttonStyle(.plain).id(region.id)
                    }
                    if results.isEmpty { Text("No results").font(.jarasCaption).foregroundStyle(JarasTheme.secondary).padding(12) }
                }
            }.frame(height: 300) // Keep the popover anchored while filtering results.
            .onChange(of: highlightedSearchID) { id in
                if let id { proxy.scrollTo(id) }
            }
            }
        }.padding(12).frame(width: 300).onAppear { highlightedSearchID = results.first?.id; searchFocused = true }
        .onChange(of: query) { _ in highlightedSearchID = results.first?.id }
        .onChange(of: results.map(\.id)) { ids in
            if !ids.contains(where: { $0 == highlightedSearchID }) { highlightedSearchID = ids.first }
        }
        #if os(iOS)
        .background(RemoteKeyboardDismissal(active: searchFocused) { searchFocused = false })
        #endif
    }

}

@MainActor struct SetlistPlaylistCreationPanel: View {
    let show: ShowController
    let addingToPlaylist: UUID?
    let dismiss: (Bool) -> Void

    init(show: ShowController, addingToPlaylist: UUID?, dismiss: @escaping (Bool) -> Void) {
        self.show = show
        self.addingToPlaylist = addingToPlaylist
        self.dismiss = dismiss
        _playlistName = State(initialValue: show.regionSetlist.playlists.first { $0.id == addingToPlaylist }?.name ?? "")
    }

    private var playlistCandidates: [Part] {
        guard let id = addingToPlaylist, let playlist = show.regionSetlist.playlists.first(where: { $0.id == id }) else { return show.allRegions }
        let existing = Set(playlist.regionIds.map { playlist.regionSourceID(forEntry: $0) })
        return show.allRegions.filter { !existing.contains($0.id) }
    }
    @State private var playlistName = ""
    @State private var playlistQuery = ""
    private var filteredPlaylistCandidates: [Part] {
        let term = playlistQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return playlistCandidates.filter { term.isEmpty || $0.displayName.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }
    @State private var missingPlaylistName = false
    @State private var nameShake = 0.0
    @FocusState private var playlistNameFocused: Bool
    @State private var selection: [UUID] = []
    @State private var selectionAnchor: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(addingToPlaylist == nil ? "New playlist" : "Add regions").font(.jarasSystem(size: 13, weight: .semibold)); Spacer()
                Button { dismiss(false) } label: { Image(systemName: "xmark").frame(width: 30, height: 30).contentShape(Rectangle()) }.buttonStyle(.plain).accessibilityLabel("Cancel playlist creation")
            }
            TextField("Playlist name", text: $playlistName).textFieldStyle(.roundedBorder).disabled(addingToPlaylist != nil)
                .focused($playlistNameFocused)
                .onSubmit(createPlaylist)
                .overlay {
                    RoundedRectangle(cornerRadius: 5).stroke(missingPlaylistName ? Color.red : .clear, lineWidth: 1.5)
                }
                .overlay(alignment: .topLeading) {
                    if missingPlaylistName {
                        Text("Escolha um nome")
                            .font(.jarasSystem(size: 10, weight: .semibold)).foregroundStyle(JarasTheme.text)
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(Color(red: 0.7, green: 0.12, blue: 0.16))
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                            .fixedSize().offset(x: 5, y: -21)
                            .allowsHitTesting(false)
                    }
                }
                .modifier(PlaylistNameShake(animatableData: nameShake))
                .onChange(of: playlistName) { value in
                    if !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { missingPlaylistName = false }
                }
            HStack(spacing: 6) {
                Button(JarasLocalization.string("All")) {
                    let visible = filteredPlaylistCandidates.map(\.id)
                    selection += visible.filter { !selection.contains($0) }
                    selectionAnchor = visible.first
                }
                Button(JarasLocalization.string("Clear")) { selection.removeAll(); selectionAnchor = nil }
                Spacer(minLength: 0)
            }.buttonStyle(StageButtonStyle()).controlSize(.small)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(JarasTheme.secondary)
                TextField("Search songs", text: $playlistQuery).textFieldStyle(.roundedBorder)
                if !playlistQuery.isEmpty {
                    Button { playlistQuery = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel("Clear")
                }
            }
            ScrollView(showsIndicators: false) {
                LazyVStack(spacing: 3) {
                    ForEach(filteredPlaylistCandidates) { region in
                        Button { selectForPlaylist(region.id) } label: {
                            HStack(spacing: 5) {
                                if let order = selection.firstIndex(of: region.id) {
                                    Text("\(order + 1)").monospacedDigit().foregroundStyle(JarasTheme.green)
                                        .frame(minWidth: 18)
                                }
                                Text(region.displayName).lineLimit(1)
                                Spacer(minLength: 0)
                                Text(regionDurationText(region.endTime - region.startTime)).font(.jarasSystem(size: 9, design: .monospaced))
                            }.font(.jarasSystem(size: 12)).padding(8).frame(maxWidth: .infinity, alignment: .leading)
                                .background(selection.contains(region.id) ? JarasTheme.green.opacity(0.25) : JarasTheme.background)
                                .overlay(Rectangle().stroke(selection.contains(region.id) ? JarasTheme.green.opacity(0.7) : .clear))
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        #if os(macOS)
                        .overlay(PlaylistSelectionClick { selectForPlaylist(region.id) })
                        #endif
                    }
                }
            }
            HStack {
                Text("\(selection.count)").font(.jarasCaption).foregroundStyle(JarasTheme.secondary)
                Spacer()
                Button(JarasLocalization.string(addingToPlaylist == nil ? "Create" : "Add regions"), action: createPlaylist)
                    .buttonStyle(StageButtonStyle(color: JarasTheme.green))
                    .keyboardShortcut(.defaultAction)
                    .disabled(selection.isEmpty && !playlistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .opacity(selection.isEmpty && !playlistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.4 : 1)
            }
        }.padding(10).frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(JarasTheme.panel).overlay(Rectangle().stroke(JarasTheme.line))
            .contentShape(Rectangle())
    }
    private func createPlaylist() {
        guard addingToPlaylist != nil || !playlistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            missingPlaylistName = true
            playlistNameFocused = true
            withAnimation(.linear(duration: 0.32)) { nameShake += 1 }
            return
        }
        guard !selection.isEmpty else { return }
        let applied = addingToPlaylist.map { show.addRegionsToPlaylist($0, selected: selection) }
            ?? show.createRegionPlaylist(name: playlistName, selected: selection)
        if applied { dismiss(true) }
    }
    private func selectForPlaylist(_ id: UUID) {
        let ids = filteredPlaylistCandidates.map(\.id)
        #if os(macOS)
        let flags = NSEvent.modifierFlags
        if flags.contains(.shift), let anchor = selectionAnchor,
           let a = ids.firstIndex(of: anchor), let b = ids.firstIndex(of: id) {
            let range = a <= b ? Array(ids[a...b]) : Array(ids[b...a].reversed())
            selection += range.filter { !selection.contains($0) }
            return
        }
        #endif
        if selection.contains(id) { selection.removeAll { $0 == id } } else { selection.append(id) }
        selectionAnchor = id
    }
}
/// A separate footer keeps transport controls fixed while songs scroll. The
/// chevron stays inside the existing narrow drawer gutter, even when collapsed.
struct SetlistFooterControls: View {
    var projectID: UUID? = nil
    let bypassed: Bool
    let liveEnabled: Bool
    let partsOpen: Bool
    let toggleBypass: () -> Void
    let toggleLive: () -> Void
    let toggleParts: () -> Void
    @AppStorage("catlive.setlist.footerVisible") private var visible = true
    @State private var confirmingLiveOff = false
    @State private var liveOffProject: UUID?
    var body: some View {
        HStack(spacing: 0) {
            if visible {
                GeometryReader { geometry in
                    let width = max(0, (geometry.size.width - 8) / 3)
                    HStack(spacing: 4) {
                        control("ByPass", width: width, color: Color(hex: bypassed ? 0xffd600 : 0xff3030),
                                highlighted: bypassed, blinking: bypassed, action: toggleBypass)
                        control("Live", width: width, color: liveEnabled ? JarasTheme.green : JarasTheme.liveOffRed,
                                highlighted: liveEnabled, action: requestLiveToggle)
                        control("Parts", width: width, color: partsOpen ? JarasTheme.green : JarasTheme.panel,
                                highlighted: partsOpen, darkText: partsOpen, action: toggleParts)
                    }
                }.frame(height: 22)
            } else { Spacer(minLength: 0) }
            #if os(iOS)
            if visible { Spacer().frame(width: 10) }
            #endif
            Button { visible.toggle() } label: {
                Image(systemName: visible ? "chevron.down" : "chevron.up")
                    .font(.jarasSystem(size: 10, weight: .bold)).foregroundStyle(JarasTheme.green)
                    #if os(iOS)
                    .frame(width: 24, height: visible ? 28 : 16)
                    #else
                    .frame(width: 14, height: visible ? 28 : 16)
                    #endif
                    .contentShape(Rectangle())
            }.buttonStyle(.plain)
                .accessibilityLabel(visible ? "Hide setlist controls" : "Show setlist controls")
                .accessibilityIdentifier("setlist-footer-visibility")
                .jarasHelp(visible ? "Hide setlist controls" : "Show setlist controls")
        }.padding(.leading, 8).padding(.trailing, 2)
            .frame(height: visible ? 28 : 16)
            .overlay(alignment: .top) { Rectangle().fill(Color.white.opacity(0.12)).frame(height: 1).allowsHitTesting(false) }
            .alert("Turn off Live?", isPresented: $confirmingLiveOff) {
                Button(JarasLocalization.string("Cancel"), role: .cancel) { liveOffProject = nil }
                Button(JarasLocalization.string("Turn off Live"), role: .destructive) {
                    guard liveEnabled, liveOffProject == projectID else { return }
                    liveOffProject = nil
                    toggleLive()
                }
            } message: {
                Text("Turning off Live clears all played-song marks, including songs inside unified regions. Turning it on again starts the playback count from zero.")
            }
            .onChange(of: projectID) { _ in confirmingLiveOff = false; liveOffProject = nil }
            .onChange(of: liveEnabled) { enabled in
                if !enabled { confirmingLiveOff = false; liveOffProject = nil }
            }
    }
    private func requestLiveToggle() {
        if liveEnabled {
            liveOffProject = projectID
            confirmingLiveOff = true
        } else {
            toggleLive()
        }
    }
    private func control(_ title: String, width: CGFloat, color: Color, highlighted: Bool,
                         darkText: Bool = true, blinking: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(verbatim: title).font(.jarasSystem(size: 11, weight: .bold)).lineLimit(1).minimumScaleFactor(0.7)
                .foregroundStyle(darkText ? Color.black : Color.white)
                .frame(width: width, height: 22)
                .background {
                    #if os(iOS)
                    RemoteSurface.fill(color).frame(width: width, height: 22)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(RemoteSurface.edge, lineWidth: 0.5).allowsHitTesting(false))
                        .modifier(JarasBlink(active: blinking, interval: 0.15, lowOpacity: 0.2))
                    #else
                    RoundedRectangle(cornerRadius: 4).fill(color).frame(width: width, height: 22)
                        .modifier(JarasBlink(active: blinking, interval: 0.15, lowOpacity: 0.2))
                    #endif
                }.contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(Text(verbatim: title))
            .accessibilityValue(highlighted ? "On" : "Off")
            .accessibilityIdentifier("setlist-footer-" + title.lowercased())
    }
}
private struct PlaylistNameEditor: View {
    let save: (String) -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var invalid = false
    @State private var shake = 0.0
    @FocusState private var focused: Bool
    init(initialName: String, save: @escaping (String) -> Bool) {
        self.save = save; _name = State(initialValue: initialName)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Edit playlist").font(.jarasHeadline)
            TextField("Playlist name", text: $name).focused($focused)
                .onSubmit(confirm)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(invalid ? Color.red : Color.clear))
                .modifier(InputValidationShake(animatableData: shake))
                .onChange(of: name) { _ in invalid = false }
            if invalid { Text("Choose a name").font(.jarasCaption).foregroundStyle(.red) }
            HStack {
                Button(JarasLocalization.string("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(JarasLocalization.string("Save"), action: confirm).keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 320).onAppear { focused = true }
    }
    private func confirm() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            invalid = true; focused = true
            withAnimation(.linear(duration: 0.3)) { shake += 1 }
            return
        }
        if save(trimmed) { dismiss() }
    }
}
// The popover is a separate presentation root: observe the controller here so
// cloning/deleting updates its rows without dismissing and reopening it.
private struct PlaylistSelectionPanel: View {
    @ObservedObject var show: ShowController
    @Binding var isPresented: Bool
    @Binding var maximumListHeight: CGFloat
    var addRegions: (UUID) -> Void
    var copyPlaylist: (UUID?) -> Void
    var didSelect: () -> Void
    @State private var editingPlaylist: RegionPlaylist?
    @State private var deletingPlaylist: UUID?
    @State private var confirmingPlaylistDelete = false
    private let rowHeight: CGFloat = 32
    private let rowSpacing: CGFloat = 3
    var body: some View {
        let playlists = show.regionSetlist.playlists.filter { $0.songId == show.current?.id }
        let contentHeight = CGFloat(playlists.count + 1) * rowHeight + CGFloat(playlists.count) * rowSpacing
        let needsScroll = contentHeight > maximumListHeight
        VStack(spacing: 2) {
            HStack {
                Text("Playlists").font(.jarasHeadline); Spacer()
                Button { isPresented = false } label: {
                    Image(systemName: "xmark").frame(width: 30, height: 30).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel("Close playlists")
            }
            ScrollView(showsIndicators: needsScroll) {
                VStack(spacing: rowSpacing) {
                    playlistChoice("All regions", id: nil)
                    ForEach(playlists) { list in playlistChoice(list.name, id: list.id) }
                }
                #if os(macOS)
                .background(PlaylistPersistentScrollbar(visible: needsScroll))
                #endif
            }
            .jarasScrollDisabled(!needsScroll)
            .frame(height: min(contentHeight, maximumListHeight))
        }.padding(10).background(JarasTheme.panel)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(JarasTheme.line))
            .frame(width: 240)
            .sheet(item: $editingPlaylist) { playlist in
                PlaylistNameEditor(initialName: playlist.name) { name in
                    show.renameRegionPlaylist(playlist.id, name: name)
                }
            }
            .alert("Delete playlist?", isPresented: $confirmingPlaylistDelete) {
                Button(JarasLocalization.string("Delete playlist"), role: .destructive) {
                    if let id = deletingPlaylist { show.deleteRegionPlaylist(id) }
                    deletingPlaylist = nil
                }
                Button(JarasLocalization.string("Cancel"), role: .cancel) { deletingPlaylist = nil }
            }
    }
    private func playlistChoice(_ name: String, id: UUID?) -> some View {
        Button {
            show.selectRegionPlaylist(id); isPresented = false; didSelect()
        } label: {
            HStack {
                Group { if id == nil { Text(LocalizedStringKey(name)) } else { Text(name) } }.lineLimit(1); Spacer()
                if show.regionSetlist.selectedId == id { Image(systemName: "checkmark").foregroundStyle(JarasTheme.green) }
            }.font(.jarasSystem(size: 12)).padding(.horizontal, 8)
                .frame(maxWidth: .infinity).frame(height: rowHeight)
                .background(JarasTheme.background).contentShape(Rectangle())
        }.buttonStyle(.plain)
            .contextMenu {
                Button(JarasLocalization.string("Copy to share")) { copyPlaylist(id) }
                    .disabled(show.current == nil)
                if let id {
                    Divider()
                    Button(JarasLocalization.string("Add regions")) { addRegions(id) }
                    Button(JarasLocalization.string("Edit")) { editingPlaylist = show.regionSetlist.playlists.first { $0.id == id } }
                    Button(JarasLocalization.string("Clone playlist")) { show.cloneRegionPlaylist(id) }
                    Button(JarasLocalization.string("Delete playlist"), role: .destructive) { deletingPlaylist = id; confirmingPlaylistDelete = true }
                }
            }
    }
}
#if os(macOS)
// A legacy scroller remains visible while idle, including when the system
// preference normally hides scrollbars. Its full native hit area stays usable.
private struct PlaylistPersistentScrollbar: NSViewRepresentable {
    @AppStorage(JarasInterfaceTheme.preferenceKey) private var interfaceTheme = JarasInterfaceTheme.defaultTheme
    var visible: Bool
    func makeNSView(context: Context) -> PlaylistScrollbarView {
        let view = PlaylistScrollbarView(); view.visible = visible; return view
    }
    func updateNSView(_ view: PlaylistScrollbarView, context: Context) {
        view.visible = visible
        view.slotColor = NSColor(Color(hex: interfaceTheme.scrollRailHex))
        view.configure()
        DispatchQueue.main.async { [weak view] in view?.configure() }
    }
}
private final class PlaylistGreenScroller: NSScroller {
    var slotColor = NSColor(white: 0.12, alpha: 1) {
        didSet { if oldValue != slotColor { needsDisplay = true } }
    }
    override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {
        slotColor.setFill()
        NSBezierPath(roundedRect: NSRect(x: bounds.midX - 3, y: slotRect.minY, width: 6, height: slotRect.height), xRadius: 3, yRadius: 3).fill()
    }
    override func drawKnob() {
        NSColor(calibratedRed: 84.0 / 255, green: 1, blue: 147.0 / 255, alpha: 1).setFill()
        let knob = rect(for: .knob)
        NSBezierPath(roundedRect: NSRect(x: bounds.midX - 3, y: knob.minY, width: 6, height: knob.height), xRadius: 3, yRadius: 3).fill()
    }
}
private final class PlaylistScrollbarView: NSView {
    var visible = false
    var slotColor = NSColor(white: 0.12, alpha: 1)
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow(); configure()
        DispatchQueue.main.async { [weak self] in self?.configure() }
    }
    override func layout() { super.layout(); configure() }
    func configure() {
        guard let scroll = enclosingScrollView else { return }
        if scroll.scrollerStyle != .legacy { scroll.scrollerStyle = .legacy }
        if scroll.autohidesScrollers { scroll.autohidesScrollers = false }
        if scroll.hasHorizontalScroller { scroll.hasHorizontalScroller = false }
        if visible && !(scroll.verticalScroller is PlaylistGreenScroller) {
            scroll.verticalScroller = PlaylistGreenScroller(frame: NSRect(x: 0, y: 0, width: 14, height: 100))
        }
        if let bar = scroll.verticalScroller as? PlaylistGreenScroller, bar.slotColor != slotColor {
            bar.slotColor = slotColor
        }
        if scroll.hasVerticalScroller != visible { scroll.hasVerticalScroller = visible }
    }
}
// Measure from the actual chooser button on its own monitor, reserving space
// for the popover arrow, title and padding. No fixed seven-row scroll limit.
private struct PlaylistPopoverSpaceReader: NSViewRepresentable {
    var changed: (CGFloat) -> Void
    func makeNSView(context: Context) -> PlaylistPopoverAnchorView {
        let view = PlaylistPopoverAnchorView(); view.changed = changed; return view
    }
    func updateNSView(_ view: PlaylistPopoverAnchorView, context: Context) {
        view.changed = changed; view.measure()
    }
}
private final class PlaylistPopoverAnchorView: NSView {
    var changed: ((CGFloat) -> Void)?
    private var observers: [NSObjectProtocol] = []
    private var lastHeight: CGFloat = 0
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        if let window {
            for name in [NSWindow.didResizeNotification, NSWindow.didMoveNotification, NSWindow.didChangeScreenNotification] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in self?.measure() })
            }
        }
        measure()
    }
    override func layout() { super.layout(); measure() }
    override func setFrameSize(_ size: NSSize) { super.setFrameSize(size); measure() }
    override func setFrameOrigin(_ point: NSPoint) { super.setFrameOrigin(point); measure() }
    func measure() {
        guard let window, let screen = window.screen, bounds.height > 0 else { return }
        let anchor = window.convertToScreen(convert(bounds, to: nil))
        let visible = screen.visibleFrame
        let space = max(anchor.minY - visible.minY, visible.maxY - anchor.maxY)
        let height = max(96, min(space, visible.height) - 68)
        guard abs(lastHeight - height) > 0.5 else { return }
        lastHeight = height
        DispatchQueue.main.async { [weak self] in self?.changed?(height) }
    }
    deinit { for observer in observers { NotificationCenter.default.removeObserver(observer) } }
}
#endif
private struct SetlistPlaybackBinding: Equatable {
    let show: ShowController
    let region: Part
    let end: Double
    let playbackEnd: Double
    static func == (a: Self, b: Self) -> Bool {
        a.show === b.show && a.region == b.region && a.end == b.end && a.playbackEnd == b.playbackEnd
    }
}
private enum SetlistSelectionPhase {
    case press, release
    func preservesSelection(selected: Bool, count: Int, modifying: Bool) -> Bool {
        // SwiftUI can deliver isPressed after NSApp.currentEvent has changed.
        // The caller's gesture phase, not that global event, owns selection.
        self == .press && selected && count > 1 && !modifying
    }
}
private struct SetlistPressStyle: ButtonStyle {
    let select: () -> Void
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.onChange(of: configuration.isPressed) { pressed in
            if pressed { select() }
        }
    }
}

private struct RegionSetlistRow: View, Equatable {
    let region: Part
    var rowHeight: CGFloat = 34
    var fontStyle: Int = 0
    var nameColor: UInt32 = 0xffffff
    let number: Int
    let selected: Bool
    let active: Bool
    let queued: Bool
    let prepareOnly: Bool
    let remaining: Int
    let progress: Double
    let queueProgress: Double
    var playedLive: Bool = false
    var playback: SetlistPlaybackBinding? = nil
    var expanded: Bool? = nil
    var toggleDrawer: (() -> Void)? = nil
    let select: (SetlistSelectionPhase) -> Void
    static func == (a: Self, b: Self) -> Bool {
        a.region == b.region && a.rowHeight == b.rowHeight && a.fontStyle == b.fontStyle && a.nameColor == b.nameColor && a.number == b.number && a.selected == b.selected &&
        a.active == b.active && a.queued == b.queued && a.prepareOnly == b.prepareOnly && a.remaining == b.remaining &&
        a.progress == b.progress && a.queueProgress == b.queueProgress && a.playedLive == b.playedLive && a.playback == b.playback && a.expanded == b.expanded
    }
    private var displayedNameColor: UInt32 { selected || active || queued ? 0x000000 : nameColor }
    var body: some View {
        let color = Color(hex: region.color ?? 0x705264)
        let numberWidth = CGFloat(max(2, String(number).count)) * 6
        Button(action: {
            #if !os(macOS)
            select(.release)
            #endif
        }) {
            #if os(macOS)
            NativeRegionSetlistLabel(number: number, name: region.displayName, duration: regionDurationText(Double(remaining)),
                color: region.color ?? 0x705264, selected: selected, active: active, queued: queued, prepareOnly: prepareOnly,
                progress: progress, queueProgress: queueProgress, fontStyle: fontStyle, nameColor: displayedNameColor, playedLive: playedLive, playback: active || queued ? playback : nil, rowHeight: rowHeight)
                .frame(height: rowHeight).frame(maxWidth: .infinity).contentShape(Rectangle())
            #else
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 2).fill(active ? Color.red : queued ? (prepareOnly ? JarasTheme.green : JarasTheme.yellow) : color).frame(width: 3)
                Text(String(format: "%02d", number)).font(.jarasSystem(size: 9, design: .monospaced)).foregroundStyle(JarasTheme.secondary)
                    .frame(width: numberWidth, alignment: .leading)
                Text(region.displayName).font(SetlistTypeface.font(fontStyle)).foregroundStyle(Color(hex: displayedNameColor)).strikethrough(playedLive).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                Text(regionDurationText(Double(remaining))).font(.jarasSystem(size: 9, weight: .medium, design: .monospaced)).monospacedDigit().fixedSize()
            }.padding(.horizontal, 8).padding(.vertical, 7).frame(height: rowHeight).frame(maxWidth: .infinity)
                .background {
                    if active {
                        JarasTheme.liveOffRed
                    } else if queued {
                        LinearGradient(colors: prepareOnly ? [Color(hex: 0x19633a), Color(hex: 0x123b27)] : JarasTheme.setlistQueuedGradient,
                                       startPoint: .leading, endPoint: .trailing)
                    } else if selected {
                        LinearGradient(colors: [Color(hex: 0x2457a9), Color(hex: 0x152b58)], startPoint: .leading, endPoint: .trailing)
                    } else { playedLive ? Color(hex: 0x451010) : JarasTheme.display }
                }
                .overlay(alignment: .bottomLeading) {
                    if active || queued {
                        GeometryReader { geometry in
                            Rectangle().fill(active ? JarasTheme.green : JarasTheme.yellow)
                                .frame(width: geometry.size.width * (active ? progress : queueProgress), height: 2)
                                .frame(maxHeight: .infinity, alignment: .bottom)
                        }.allowsHitTesting(false)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 5))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(selected && !active && !queued ? JarasTheme.green : .clear, lineWidth: 1.5))
                .contentShape(Rectangle())
            #endif
        }
        #if os(macOS)
        .buttonStyle(SetlistPressStyle(select: { select(.press) })).accessibilityAction { select(.release) }
        #else
        .buttonStyle(.plain)
        #endif
        .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityLabel(Text(verbatim: String(format: "%02d", number) + ", " + region.displayName + ", " + regionDurationText(Double(remaining))))
            .frame(maxWidth: .infinity)
            .padding(.trailing, 14)
            .overlay(alignment: .trailing) {
            Group {
                if let expanded, let toggleDrawer {
                    Button(action: toggleDrawer) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.jarasSystem(size: 11, weight: .bold)).foregroundStyle(JarasTheme.green)
                            .frame(width: 14, height: rowHeight).contentShape(Rectangle())
                    }.buttonStyle(.plain).jarasHelp("Show unified songs").accessibilityLabel("Show unified songs")
                } else {
                    Color.clear.frame(width: 14, height: rowHeight).allowsHitTesting(false)
                }
            }.frame(width: 14, height: rowHeight).fixedSize()
        }
    }
}
#if os(macOS)
import AppKit
import CoreText

/// The native label keeps text shaping and drawing local while the surrounding
/// SwiftUI Button continues to own selection, menus and drag interactions.
private struct NativeRegionSetlistLabel: NSViewRepresentable {
    @AppStorage(JarasInterfaceTheme.preferenceKey) private var interfaceTheme = JarasInterfaceTheme.defaultTheme
    let number: Int
    let name: String
    let duration: String
    let color: UInt32
    let selected: Bool
    let active: Bool
    let queued: Bool
    let prepareOnly: Bool
    let progress: Double
    let queueProgress: Double
    var fontStyle: Int = 0
    var nameColor: UInt32 = 0xffffff
    var playedLive: Bool = false
    var playback: SetlistPlaybackBinding? = nil
    var rowHeight: CGFloat = 34
    func makeNSView(context: Context) -> NativeRegionSetlistLabelView { NativeRegionSetlistLabelView() }
    func updateNSView(_ view: NativeRegionSetlistLabelView, context: Context) {
        view.cardHeight = rowHeight
        view.applyPalette(interfaceTheme)
        view.configure(number: number, name: name, duration: duration, color: color, selected: selected,
                       active: active, queued: queued, prepareOnly: prepareOnly, progress: progress, queueProgress: queueProgress, fontStyle: fontStyle, nameColor: nameColor, playedLive: playedLive)
        view.bindPlayback(playback)
    }
    @available(macOS 13, *)
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NativeRegionSetlistLabelView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 0, height: rowHeight)
    }
}
private final class NativeRegionSetlistLabelView: NSView {
    private let screenDrawing = NativeScreenDrawing()
    private static let nameFont = NSFont.jarasSystemFont(ofSize: 13, weight: .semibold)
    private static let numberFont = NSFont.jarasMonospacedSystemFont(ofSize: 9, weight: .regular)
    private static let durationFont: NSFont = {
        let font = NSFont.jarasMonospacedSystemFont(ofSize: 9, weight: .medium)
        let descriptor = font.fontDescriptor.addingAttributes([.featureSettings: [[NSFontDescriptor.FeatureKey.typeIdentifier: kNumberSpacingType, .selectorIdentifier: kMonospacedNumbersSelector]]])
        return NSFont(descriptor: descriptor, size: 9) ?? font
    }()
    private static let green = NSColor(JarasTheme.green).cgColor
    private static let yellow = NSColor(JarasTheme.yellow).cgColor
    private var cardBackground = NSColor(JarasTheme.display).cgColor
    private static let playingBackground = NSColor(JarasTheme.liveOffRed).cgColor
    private static let playedBackground = NSColor(Color(hex: 0x451010)).cgColor
    private static let red = NSColor(Color.red).cgColor
    private var numberColor = NSColor(JarasTheme.secondary)
    private static let gradients: [CGGradient] = [
        [Color(hex: 0x19633a), Color(hex: 0x123b27)],
        JarasTheme.setlistQueuedGradient,
        [Color(hex: 0x2457a9), Color(hex: 0x152b58)]
    ].map { colors in
        CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                   colors: colors.map { NSColor($0).cgColor } as CFArray,
                   locations: [0,1])!
    }
    private var ellipsis = NativeRegionSetlistLabelView.line("…", font: NativeRegionSetlistLabelView.nameFont)
    private var nameColorValue: UInt32 = 0xffffff
    private var fontStyleValue = -1
    private var numberText = "", nameText = "", durationText = ""
    private var numberLine: CTLine?, nameLine: CTLine?, durationLine: CTLine?
    private var nameWidth: CGFloat = 0, durationWidth: CGFloat = 0, numberWidth: CGFloat = 12
    private var truncatedName: CTLine?
    private var truncationWidth: CGFloat = -1
    private var colorValue: UInt32?
    private var stripe = NSColor.clear.cgColor
    private var selected = false, active = false, queued = false, prepareOnly = false
    private var playedLive = false
    private var progress = 0.0, queueProgress = 0.0
    private let progressClip = CALayer(), progressBar = CALayer(), progressMask = CAShapeLayer()
    private var playbackDurationSeconds: Int?
    private var playback: SetlistPlaybackBinding?
    private var playbackSubscription: AnyCancellable?
    func bindPlayback(_ binding: SetlistPlaybackBinding?) {
        guard playback != binding else { return }
        playbackSubscription = nil; playback = binding
        playbackDurationSeconds = nil
        guard let binding else { return }
        playbackSubscription = binding.show.$snapshot.sink { [weak self] snapshot in
            self?.updatePlayback(snapshot.transport)
        }
    }
    private func updatePlayback(_ transport: TransportState) {
        guard let playback else { return }
        let start = playback.region.startTime
        let duration = max(0.001, playback.end - start)
        progress = active ? min(1, max(0, (transport.position - start) / duration)) : 0
        let queueLength = max(0.001, playback.playbackEnd - (transport.queueStartedAt ?? transport.position))
        queueProgress = queued ? min(1, max(0, playback.playbackEnd - transport.position) / queueLength) : 0
        let seconds = max(0, Int((active ? ceil(max(0, playback.end - transport.position)) : duration).rounded()))
        if seconds != playbackDurationSeconds {
            playbackDurationSeconds = seconds
            let text = regionDurationText(Double(seconds))
            if text != durationText {
                durationText = text; durationLine = Self.line(text, font: Self.durationFont)
                durationWidth = durationLine.map { CGFloat(CTLineGetTypographicBounds($0, nil, nil, nil)) } ?? 0
                truncationWidth = -1
                needsDisplay = true
            }
        }
        updateProgressLayer()
    }
    private var roundedBounds: CGRect = .null
    private var roundedPath: CGPath?
    override var isFlipped: Bool { true }
    var cardHeight: CGFloat = 34 { didSet { if cardHeight != oldValue { invalidateIntrinsicContentSize() } } }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: cardHeight) }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        let actions = Dictionary(uniqueKeysWithValues: ["position", "bounds", "hidden", "backgroundColor", "path"].map { ($0, NSNull()) })
        for content in [progressClip, progressBar, progressMask] { content.actions = actions }
        progressClip.name = "setlist-progress-clip"
        progressBar.name = "setlist-progress-bar"
        progressClip.mask = progressMask
        progressMask.fillColor = NSColor.white.cgColor
        progressClip.addSublayer(progressBar)
        updateProgressLayer()
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func setFrameSize(_ size: NSSize) {
        let changed = frame.size != size
        super.setFrameSize(size)
        if changed { needsDisplay = true; updateProgressLayer() }
    }
    override func viewWillDraw() {
        super.viewWillDraw()
        updateProgressLayer()
    }
    private func updateProgressLayer() {
        // Only the moving strip changes at playback cadence. Keep the card's
        // cached text and gradient bitmap until its displayed content changes.
        if progressClip.superlayer !== layer { layer?.addSublayer(progressClip) }
        if progressClip.frame != bounds {
            progressClip.frame = bounds
            progressMask.frame = progressClip.bounds
            progressMask.path = RoundedRectangle(cornerRadius: 5).path(in: progressClip.bounds).cgPath
        }
        let hidden = !active && !queued
        if progressClip.isHidden != hidden { progressClip.isHidden = hidden }
        guard !hidden else { return }
        let color = active ? Self.green : Self.yellow
        if progressBar.backgroundColor != color { progressBar.backgroundColor = color }
        let frame = CGRect(x: 0, y: bounds.height - 2,
            width: bounds.width * min(1, max(0, active ? progress : queueProgress)), height: 2)
        if progressBar.frame != frame { progressBar.frame = frame }
    }
    func applyPalette(_ theme: JarasInterfaceTheme) {
        let background = NSColor(theme.display).cgColor
        let secondary = NSColor(theme.secondary)
        guard cardBackground != background || numberColor != secondary else { return }
        cardBackground = background
        numberColor = secondary
        numberLine = Self.line(numberText, font: Self.numberFont, color: numberColor)
        needsDisplay = true
    }
    func configure(number: Int, name: String, duration: String, color: UInt32, selected: Bool, active: Bool,
                   queued: Bool, prepareOnly: Bool, progress: Double, queueProgress: Double, fontStyle: Int = 0, nameColor: UInt32 = 0xffffff, playedLive: Bool = false) {
        let numberString = String(format: "%02d", number)
        let textChanged = numberString != numberText || name != nameText || duration != durationText || nameColor != nameColorValue || fontStyle != fontStyleValue
        let styleChanged = color != colorValue || selected != self.selected || active != self.active || queued != self.queued || prepareOnly != self.prepareOnly || playedLive != self.playedLive
        guard textChanged || styleChanged || progress != self.progress || queueProgress != self.queueProgress else { return }
        if numberString != numberText {
            numberText = numberString; numberWidth = CGFloat(max(2,String(number).count)) * 6
            numberLine = Self.line(numberString, font: Self.numberFont, color: numberColor)
        }
        if name != nameText || nameColor != nameColorValue || fontStyle != fontStyleValue {
            fontStyleValue = fontStyle
            _ = CatLiveTypeface.register
            let face = (SetlistTypeface(rawValue: fontStyle) ?? .regular).face
            let font = NSFont(name: face, size: 13) ?? Self.nameFont
            nameColorValue = nameColor
            let ink = NSColor(Color(hex: nameColor))
            ellipsis = Self.line("…", font: font, color: ink)
            nameText = name; nameLine = Self.line(name, font: font, color: ink)
            nameWidth = nameLine.map { CGFloat(CTLineGetTypographicBounds($0,nil,nil,nil)) } ?? 0
            truncationWidth = -1
        }
        if duration != durationText {
            durationText = duration; durationLine = Self.line(duration, font: Self.durationFont)
            durationWidth = durationLine.map { CGFloat(CTLineGetTypographicBounds($0,nil,nil,nil)) } ?? 0
            truncationWidth = -1
            playbackDurationSeconds = nil
        }
        colorValue = color; self.selected = selected; self.active = active; self.queued = queued; self.prepareOnly = prepareOnly
        self.playedLive = playedLive
        self.progress = progress; self.queueProgress = queueProgress
        if styleChanged { stripe = active ? Self.red : queued ? (prepareOnly ? Self.green : Self.yellow) : NSColor(Color(hex: color)).cgColor }
        if textChanged { setAccessibilityLabel(numberString + ", " + name + ", " + duration) }
        updateProgressLayer()
        if textChanged || styleChanged { needsDisplay = true }
    }
    private static func line(_ text: String, font: NSFont, color: NSColor = .white) -> CTLine {
        CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color]))
    }
    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext, bounds.width > 0 else { return }
        if roundedBounds != bounds {
            roundedBounds = bounds
            roundedPath = RoundedRectangle(cornerRadius: 5).path(in: bounds).cgPath
        }
        guard let rounded = roundedPath else { return }
        context.saveGState(); context.addPath(rounded); context.clip()
        if active {
            context.setFillColor(Self.playingBackground)
            context.fill(bounds)
        } else if queued || selected {
            let index = queued ? (prepareOnly ? 0 : 1) : 2
            context.drawLinearGradient(Self.gradients[index], start: CGPoint(x: bounds.minX,y:0), end: CGPoint(x:bounds.maxX,y:0), options: [])
        } else { context.setFillColor(playedLive ? Self.playedBackground : cardBackground); context.fill(bounds) }
        context.setFillColor(stripe)
        context.addPath(CGPath(roundedRect: CGRect(x: 8, y: bounds.height * 7 / 34, width: 3, height: bounds.height * 20 / 34), cornerWidth:2,cornerHeight:2,transform:nil));context.fillPath()
        let nameX: CGFloat = 8 + 3 + 6 + numberWidth + 6
        let durationX = bounds.width - 8 - durationWidth
        let available = max(0, durationX - 6 - nameX)
        // Reuse the shaped title; resizing only updates its final ellipsis.
        if available != truncationWidth {
            truncationWidth = available
            truncatedName = nameWidth <= available ? nameLine : nameLine.flatMap { CTLineCreateTruncatedLine($0,Double(available),.end,ellipsis) }
        }
        screenDrawing.draw(in: self) {
            guard let textContext = NSGraphicsContext.current?.cgContext else { return }
            draw(numberLine,x:17,in:textContext)
            if available > 0 { draw(truncatedName,x:nameX,in:textContext) }
            draw(durationLine,x:durationX,in:textContext)
        }
        if playedLive, let truncatedName, available > 0 {
            let width = min(available, CGFloat(CTLineGetTypographicBounds(truncatedName, nil, nil, nil)))
            context.setStrokeColor(NSColor(Color(hex: nameColorValue)).cgColor)
            context.setLineWidth(1)
            context.move(to: CGPoint(x: nameX, y: bounds.midY))
            context.addLine(to: CGPoint(x: nameX + width, y: bounds.midY))
            context.strokePath()
        }
        context.restoreGState()
        if selected && !active && !queued { context.setStrokeColor(Self.green);context.setLineWidth(1.5);context.addPath(rounded);context.strokePath() }
    }
    private func draw(_ line: CTLine?, x: CGFloat, in context: CGContext) {
        guard let line else { return }
        var ascent: CGFloat=0, descent: CGFloat=0
        CTLineGetTypographicBounds(line,&ascent,&descent,nil)
        let baseline = (bounds.height - ascent - descent) / 2 + ascent
        context.saveGState();context.textMatrix = .identity;context.translateBy(x:x,y:baseline);context.scaleBy(x:1,y:-1)
        CTLineDraw(line,context);context.restoreGState()
    }
}
#endif

private func regionDurationText(_ value: Double) -> String {
    let total = max(0, Int(value.rounded()))
    if total >= 3600 {
        return String(format: "%dh %02dm %02ds", total / 3600, (total % 3600) / 60, total % 60)
    }
    if total >= 60 {
        return String(format: "%dm %02ds", total / 60, total % 60)
    }
    return "\(total)s"
}
struct SongListPreview: PreviewProvider { static var previews: some View { SongListView(show: try! AppContainer(preview: true).show).frame(height: 560) } }

#if os(macOS)
import AppKit
private struct SetlistArrowKeys: NSViewRepresentable {
    let searching: Bool
    let search: () -> Bool
    let searchMove: (Int) -> Void
    let searchChoose: () -> Void
    let move: (Int) -> Bool
    let playlist: (Int) -> String?
    let released: () -> Void
    let activate: () -> Bool
    let delete: () -> Void
    func makeNSView(context: Context) -> SetlistKeyView { SetlistKeyView() }
    func updateNSView(_ view: SetlistKeyView, context: Context) { view.searching = searching; view.searchMove = searchMove; view.searchChoose = searchChoose; view.move = move; view.playlist = playlist; view.search = search; view.released = released; view.activate = activate; view.delete = delete }
}
final class SetlistKeyView: NSView {
    var searching = false {
        didSet {
            guard oldValue && !searching else { return }
            restoreSearchFocus = true
            DispatchQueue.main.async { [weak self] in self?.restoreFocusAfterSearch() }
        }
    }
    override var acceptsFirstResponder: Bool { true }
    private var restoreSearchFocus = false
    private var searchFocusObserver: NSObjectProtocol?
    private func restoreFocusAfterSearch() {
        guard restoreSearchFocus, !searching, let window, window.isKeyWindow,
              window.attachedSheet == nil, !isHiddenOrHasHiddenAncestor else { return }
        // Dismissing an NSPopover can select the first TextField in the document
        // (the toolbar timer). Keep keyboard navigation in the Setlist instead.
        restoreSearchFocus = false
        window.makeFirstResponder(self)
        Self.deleteOwner = self
        EditorSelectionRouter.shared.activate(.setlist, in: window)
    }
    var search: (() -> Bool)?
    var searchMove: ((Int) -> Void)?
    var searchChoose: (() -> Void)?
    var move: ((Int) -> Bool)?
    var playlist: ((Int) -> String?)?
    var released: (() -> Void)?
    var activate: (() -> Bool)?
    var delete: (() -> Void)?
    private static weak var deleteOwner: SetlistKeyView?
    static func ownsDelete(_ event: NSEvent) -> Bool {
        guard let owner = deleteOwner else { return false }
        return event.window === owner.window && EditorSelectionRouter.shared.activeScope(in: event.window) == .setlist && owner.acceptsNavigation &&
            !(owner.window?.firstResponder is any TimelineGridKeyboardTarget) &&
            !owner.isHiddenOrHasHiddenAncestor && owner.visibleRect.width > 0
    }
    static func handleDelete(_ event: NSEvent) -> Bool {
        guard !RegionShortcutView.envelopeOwnsEditingKey(event) else { return false }
        if RegionShortcutView.handleSelectedObjectsDelete(event) { return true }
        guard [51,117].contains(event.keyCode), event.modifierFlags.intersection([.command,.control,.option,.shift]).isEmpty,
              let owner = deleteOwner, event.window === owner.window, EditorSelectionRouter.shared.activeScope(in: event.window) == .setlist, owner.acceptsNavigation,
              !(owner.window?.firstResponder is any TimelineGridKeyboardTarget),
              !owner.isHiddenOrHasHiddenAncestor, owner.visibleRect.width > 0 else { return false }
        owner.stopRepeating(commit: false)
        if !event.isARepeat { owner.delete?() }
        // Consume even a protected drawer selection, so Delete cannot fall
        // through to stale selections in the grid or Track-Mixer.
        return true
    }
    func notePointerEvent(_ event: NSEvent) {
        guard event.window === window else { return }
        restoreSearchFocus = false
        let point = convert(event.locationInWindow, from: nil)
        if bounds.contains(point) && visibleRect.contains(point) {
            if window?.firstResponder is any TimelineGridKeyboardTarget { window?.makeFirstResponder(nil) }
            if let window { EditorSelectionRouter.shared.activate(.setlist, in: window) }
            Self.deleteOwner = self
        }
        else if Self.deleteOwner === self { Self.deleteOwner = nil }
    }
    private var monitor: Any?
    private var focusObserver: NSObjectProtocol?
    private var repeatTimer: Timer?
    private var heldKey: UInt16?
    private var acceptsNavigation: Bool {
        guard NSApp.isActive, let window, window.isKeyWindow, window.attachedSheet == nil,
              ControlMappings.shared.editing == nil else { return false }
        return !(window.firstResponder is NSTextView) && !(window.firstResponder is NSTextField) && !(window.firstResponder is NSSlider)
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    private func stopRepeating(commit: Bool) {
        let wasHeld = heldKey != nil
        repeatTimer?.invalidate(); repeatTimer = nil; heldKey = nil
        if commit && wasHeld { released?() }
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stopRepeating(commit: false)
        if Self.deleteOwner === self { Self.deleteOwner = nil }
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        if let focusObserver { NotificationCenter.default.removeObserver(focusObserver); self.focusObserver = nil }
        if let searchFocusObserver { NotificationCenter.default.removeObserver(searchFocusObserver); self.searchFocusObserver = nil }
        guard let window else { return }
        focusObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification,object: window,queue: .main) { [weak self] _ in self?.stopRepeating(commit: false) }
        searchFocusObserver = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification,object: window,queue: .main) { [weak self] _ in
            DispatchQueue.main.async { [weak self] in self?.restoreFocusAfterSearch() }
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown,.keyUp,.flagsChanged,.leftMouseDown,.rightMouseDown]) { [weak self] event in
            guard let self else { return event }
            if RegionShortcutView.envelopeOwnsEditingKey(event) {
                self.stopRepeating(commit: false); return event
            }
            if event.type == .leftMouseDown || event.type == .rightMouseDown {
                self.notePointerEvent(event)
                self.stopRepeating(commit: false); return event
            }
            if event.type == .keyUp {
                guard event.keyCode == self.heldKey else { return event }
                self.stopRepeating(commit: self.acceptsNavigation)
                return nil
            }
            if event.type == .flagsChanged {
                if !event.modifierFlags.intersection([.command,.control,.option,.shift]).isEmpty { self.stopRepeating(commit: false) }
                return event
            }
            if LibraryKeyboardArea.handle(event) { self.stopRepeating(commit: false); return nil }
            let playlistModifiers = event.modifierFlags.intersection([.command,.control,.option,.shift])
            // Register on the document before opening the popover: AppKit's
            // popover editor can consume Tab before monitors installed inside it.
            if self.searching, [48,125,126,36,76].contains(event.keyCode), playlistModifiers.isEmpty,
               let window = self.window,
               event.window === window || event.window?.parent === window,
               window.isKeyWindow || NSApp.keyWindow?.parent === window {
                self.stopRepeating(commit: false)
                if event.keyCode == 125 || event.keyCode == 126 {
                    self.searchMove?(event.keyCode == 125 ? 1 : -1)
                } else if !event.isARepeat {
                    if event.keyCode == 48 { _ = self.search?() } else { self.searchChoose?() }
                }
                return nil
            }
            if event.window === self.window, self.acceptsNavigation, [125,126].contains(event.keyCode),
               playlistModifiers == .command || playlistModifiers == .control || playlistModifiers == [.command, .control] {
                self.stopRepeating(commit: false)
                if let name = self.playlist?(event.keyCode == 125 ? 1 : -1), let window = self.window {
                    PlaylistSelectionNotice.shared.present(name, in: window)
                }
                return nil
            }
            if event.window === self.window, self.acceptsNavigation, [36,76].contains(event.keyCode),
               playlistModifiers.isEmpty, Self.deleteOwner === self {
                self.stopRepeating(commit: false)
                if event.isARepeat { return nil }
                return self.activate?() == true ? nil : event
            }
            if RegionShortcutView.handleSelectedObjectsDelete(event) { self.stopRepeating(commit: false); return nil }
            if ControlMappings.shared.handleKey(event) { self.stopRepeating(commit: false); return nil }
            if Self.handleDelete(event) { return nil }
            guard event.window === self.window, self.acceptsNavigation, [48,125,126].contains(event.keyCode),
                  event.modifierFlags.intersection([.command,.control,.option,.shift]).isEmpty else { return event }
            if event.keyCode == 48 {
                self.stopRepeating(commit: false)
                if event.isARepeat { return nil }
                return self.search?() == true ? nil : event
            }
            // The app repeats only setlist arrows; macOS repeats are consumed so
            // each interval advances exactly one row, independent of OS settings.
            if event.isARepeat || self.heldKey == event.keyCode { return nil }
            self.stopRepeating(commit: false)
            let direction = event.keyCode == 125 ? 1 : -1
            guard self.move?(direction) == true else { return event }
            if self.window?.firstResponder is any TimelineGridKeyboardTarget { self.window?.makeFirstResponder(nil) }
            Self.deleteOwner = self
            self.heldKey = event.keyCode
            let timer = Timer(fire: Date(timeIntervalSinceNow: 0.20), interval: 0.055, repeats: true) { [weak self] _ in
                guard let self else { return }
                guard self.heldKey != nil, self.acceptsNavigation, self.move?(direction) == true else {
                    self.stopRepeating(commit: false); return
                }
            }
            timer.tolerance = 0.004
            self.repeatTimer = timer
            RunLoop.main.add(timer, forMode: .common)
            return nil
        }
    }
    deinit {
        repeatTimer?.invalidate()
        if let monitor { NSEvent.removeMonitor(monitor) }
        if let focusObserver { NotificationCenter.default.removeObserver(focusObserver) }
        if let searchFocusObserver { NotificationCenter.default.removeObserver(searchFocusObserver) }
    }
}
#endif

#if os(macOS)
private struct PlaylistSelectionClick: NSViewRepresentable {
    let action: () -> Void
    func makeNSView(context: Context) -> PlaylistSelectionClickView { PlaylistSelectionClickView() }
    func updateNSView(_ view: PlaylistSelectionClickView, context: Context) { view.action = action }
}
private final class PlaylistSelectionClickView: NSView {
    var action: (() -> Void)?
    override func scrollWheel(with event: NSEvent) {
        // This native overlay handles selection modifiers. SwiftUI's hosting
        // responder can swallow wheel events, so deliver them to the list.
        if let scroll = enclosingScrollView { scroll.scrollWheel(with: event) }
        else { super.scrollWheel(with: event) }
    }
    override func mouseDown(with event: NSEvent) { action?() }
    override func rightMouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { action?() }
    }
}
#endif

private struct PlaylistNameShake: GeometryEffect {
    var animatableData: Double
    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(translationX: 5 * sin(animatableData * .pi * 6), y: 0))
    }
}

private struct SetlistBlockRow: View {
    let block: SetlistBlock
    let nameColor: UInt32
    let showSymbols: Bool
    var fontStyle: Int = 0
    var selected = false
    var body: some View {
        HStack(spacing: 8) {
            // Visibility is global, including blocks saved with the former per-block flag.
            if showSymbols {
                Path { path in
                    path.move(to: CGPoint(x: 0, y: 6)); path.addLine(to: CGPoint(x: 62, y: 6))
                    path.move(to: CGPoint(x: 56, y: 0)); path.addLine(to: CGPoint(x: 62, y: 6)); path.addLine(to: CGPoint(x: 56, y: 12))
                }.stroke(Color.yellow, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                    .frame(width: 62, height: 12).accessibilityHidden(true)
            }
            Text(block.name).font(SetlistTypeface.font(fontStyle)).lineLimit(1)
                .foregroundStyle(Color(hex: nameColor))
        }.padding(.horizontal, 10)
            .frame(maxWidth: .infinity, alignment: .leading).frame(height: 24)
            .background {
                if selected {
                    LinearGradient(colors: [Color(hex: 0x2457a9), Color(hex: 0x152b58)], startPoint: .leading, endPoint: .trailing)
                } else { Color(hex: block.color).opacity(0.15) }
            }.clipShape(RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color(hex: block.color).opacity(0.5)))
            .contentShape(Rectangle()).accessibilityLabel(block.name)
    }
}
/// Project copies preserve model UUIDs, but must not inherit an in-flight drag
/// or a queued provider callback from the document that was previously open.
@MainActor enum SetlistSessionState {
    static func reset() {
        SetlistReorderState.shared.finish()
        #if os(macOS)
        SetlistNativeDragRouter.shared.reset()
        PlaylistSelectionNotice.shared.dismiss()
        #endif
    }
}

/// One indicator per drag; cancellation outside the list must also clear it.
private final class SetlistReorderState: ObservableObject {
    static let shared = SetlistReorderState()
    @Published var target: UUID?
    @Published private(set) var after = false
    private(set) var scope: String?
    #if os(macOS)
    var source: SetlistNativeDragSource?
    private var entryPositions: [UUID: Int] = [:]
    private var lastInsertion: Int?
    #endif
    func begin(scope: String, order: [UUID], moving: [UUID]) {
        finish()
        self.scope = scope
        #if os(macOS)
        let selected = Set(moving)
        entryPositions = Dictionary(uniqueKeysWithValues: order.filter { !selected.contains($0) }
            .enumerated().map { ($0.element, $0.offset) })
        #endif
    }
    func indicate(_ entry: UUID, after: Bool) {
        guard scope != nil else { return }
        #if os(macOS)
        if let index = entryPositions[entry] {
            let insertion = index + (after ? 1 : 0)
            if insertion != lastInsertion {
                lastInsertion = insertion
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            }
        }
        #endif
        if self.after != after { self.after = after }
        if target != entry { target = entry }
    }
    func finish() {
        scope = nil
        if target != nil { target = nil }
        #if os(macOS)
        source = nil
        entryPositions.removeAll(keepingCapacity: true)
        lastInsertion = nil
        #endif
    }
}
private struct PlaylistRegionDrag: ViewModifier {
    let show: ShowController
    let playlist: UUID?
    let entry: UUID
    let block: Bool
    var rowHeight: CGFloat = 34
    @Binding var selection: Set<UUID>
    var locked = false
    var name = ""
    var released: () -> Void = {}
    @ObservedObject private var drag = SetlistReorderState.shared
    private var insertionAfter: Bool? { drag.target == entry && drag.scope == scope ? drag.after : nil }
    private var scope: String { (show.current?.id.uuidString ?? "") + ":" + (playlist?.uuidString ?? "all") }
    @ViewBuilder func body(content: Content) -> some View {
        if locked { content.modifier(LockedRegionDrag()) }
        else {
            draggable(content)
                .onDrop(of: [SetlistInsertionDrop.type], delegate: SetlistInsertionDrop(
                    show: show, scope: scope, entry: entry, height: block ? 24 : rowHeight, state: drag))
                .overlay(alignment: insertionAfter == true ? .bottom : .top) {
                    if insertionAfter != nil {
                        Rectangle().fill(JarasTheme.green).frame(height: 3)
                            .shadow(color: JarasTheme.green, radius: 4).allowsHitTesting(false)
                    }
                }
        }
    }
    private func dragPayload() -> String {
        if !selection.contains(entry) { selection = [entry] }
        let entries = show.setlistEntries
        let ids = entries.filter {
            guard selection.contains($0.id) else { return false }
            if playlist == nil, case .region = $0 { return false }
            return true
        }.map(\.id)
        drag.begin(scope: scope, order: entries.map(\.id), moving: ids)
        return "jaras-setlist:" + scope + ":" + ids.map(\.uuidString).joined(separator: ",")
    }
    @ViewBuilder private func draggable(_ content: Content) -> some View {
        if block || playlist != nil {
            #if os(macOS)
            // A native source follows the row after LazyVStack reorders it and
            // reports cancellation, without replacing row identities or data.
            content.background(SetlistNativeDrag(identity: scope + ":" + entry.uuidString,
                                                 name: name, state: drag, payload: dragPayload, released: {
                let flags = NSApp.currentEvent?.modifierFlags ?? []
                if flags.intersection([.command, .control, .shift]).isEmpty, selection.count > 1, selection.contains(entry) { released() }
            }))
            #else
            content.onDrag { NSItemProvider(object: dragPayload() as NSString) }
            #endif
        } else { content }
    }
}
#if os(macOS)
private struct SetlistNativeDrag: NSViewRepresentable {
    let identity: String
    let name: String
    let state: SetlistReorderState
    let payload: () -> String
    let released: () -> Void
    func makeNSView(context: Context) -> SetlistNativeDragView { SetlistNativeDragView() }
    func updateNSView(_ view: SetlistNativeDragView, context: Context) {
        view.identity = identity; view.name = name; view.state = state; view.payload = payload; view.released = released
    }
}
private final class SetlistNativeDragView: NSView {
    var identity = ""
    var name = ""
    weak var state: SetlistReorderState?
    var payload: (() -> String)?
    var released: (() -> Void)?
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { SetlistNativeDragRouter.shared.add(self) }
    }
}
@MainActor private final class SetlistNativeDragSource: NSObject, NSDraggingSource {
    let edgeScroll = NativeDragEdgeScroll()
    weak var state: SetlistReorderState?
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .move }
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) { edgeScroll.stop(); state?.finish() }
}
@MainActor private final class SetlistNativeDragRouter {
    static let shared = SetlistNativeDragRouter()
    private let rows = NSHashTable<SetlistNativeDragView>.weakObjects()
    private var monitor: Any?
    private weak var pressedRow: SetlistNativeDragView?
    private var pressedIdentity = ""
    private var start: NSPoint?
    func reset() { pressedRow = nil; pressedIdentity = ""; start = nil }
    func add(_ row: SetlistNativeDragView) {
        rows.add(row)
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
            self?.handle(event) == true ? nil : event
        }
    }
    private func handle(_ event: NSEvent) -> Bool {
        if event.type == .leftMouseUp {
            let row = pressedRow, origin = start, identity = pressedIdentity
            reset()
            if let row, let origin, row.window === event.window, row.identity == identity,
               hypot(event.locationInWindow.x - origin.x, event.locationInWindow.y - origin.y) < 4 {
                row.released?()
            }
            return false
        }
        if event.type == .leftMouseDown {
            pressedRow = nil; start = nil
            guard let window = event.window, window.attachedSheet == nil,
                  !event.modifierFlags.contains(.control) else { return false }
            pressedRow = rows.allObjects.first { row in
                let point = row.convert(event.locationInWindow, from: nil)
                return row.window === window && !row.isHiddenOrHasHiddenAncestor &&
                    row.bounds.contains(point) && row.visibleRect.contains(point)
            }
            pressedIdentity = pressedRow?.identity ?? ""; start = event.locationInWindow
            return false
        }
        guard let row = pressedRow, let start, row.window === event.window,
              row.identity == pressedIdentity, let state = row.state, let payload = row.payload,
              hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) >= 4 else { return false }
        pressedRow = nil; self.start = nil
        let text = payload()
        let source = SetlistNativeDragSource(); source.state = state; state.source = source
        source.edgeScroll.begin(from: row)
        let item = NSDraggingItem(pasteboardWriter: text as NSString)
        let size = NSSize(width: max(80, min(300, row.bounds.width)), height: row.bounds.height)
        let title = NSAttributedString(string: row.name, attributes: [.font: NSFont.jarasSystemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.labelColor])
        let preview = NSImage(size: size, flipped: true) { rect in
            NSColor.controlBackgroundColor.withAlphaComponent(0.9).setFill()
            NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).fill()
            title.draw(in: rect.insetBy(dx: 8, dy: max(0, (rect.height - title.size().height) / 2))); return true
        }
        let point = row.convert(event.locationInWindow, from: nil)
        item.setDraggingFrame(NSRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height), contents: preview)
        let session = row.beginDraggingSession(with: [item], event: event, source: source)
        session.animatesToStartingPositionsOnCancelOrFail = false
        return true
    }
}
#endif

private struct SetlistInsertionDrop: DropDelegate {
    static let type = UTType.text
    let show: ShowController
    let scope: String
    let entry: UUID
    let height: CGFloat
    let state: SetlistReorderState
    func validateDrop(info: DropInfo) -> Bool { state.scope == scope && info.hasItemsConforming(to: [Self.type]) }
    func dropEntered(info: DropInfo) { state.indicate(entry, after: info.location.y >= height / 2) }
    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard state.scope == scope else { return DropProposal(operation: .forbidden) }
        state.indicate(entry, after: info.location.y >= height / 2)
        return DropProposal(operation: .move)
    }
    func dropExited(info: DropInfo) { if state.target == entry { state.target = nil } }
    func performDrop(info: DropInfo) -> Bool {
        let insertAfter = info.location.y >= height / 2
        guard state.scope == scope else { return false }
        state.finish()
        guard let provider = info.itemProviders(for: [Self.type]).first else { return false }
        let session = show.projectSessionID
        _ = provider.loadObject(ofClass: String.self) { value, _ in
            guard let value else { return }
            let parts = value.split(separator: ":")
            guard parts.count == 4, parts[0] == "jaras-setlist",
                  String(parts[1]) + ":" + String(parts[2]) == scope else { return }
            let ids = Set(parts[3].split(separator: ",").compactMap { UUID(uuidString: String($0)) })
            Task { @MainActor in
                guard show.projectSessionID == session else { return }
                let currentScope = (show.current?.id.uuidString ?? "") + ":" + (show.selectedRegionPlaylist?.id.uuidString ?? "all")
                guard currentScope == scope else { return }
                show.moveSetlistEntries(ids, relativeTo: entry, after: insertAfter)
            }
        }
        return true
    }
}
private struct LockedRegionDrag: ViewModifier {
    @State private var shake = 0.0
    @State private var dragging = false
    @State private var warning = false
    @State private var dismissal: Task<Void, Never>?
    func body(content: Content) -> some View {
        content.modifier(InputValidationShake(animatableData: shake))
            .simultaneousGesture(DragGesture(minimumDistance: 4).onChanged { _ in
                guard !dragging else { return }
                dragging = true; warning = true
                withAnimation(.linear(duration: 0.3)) { shake += 1 }
                dismissal?.cancel()
                dismissal = Task { @MainActor in
                    do { try await Task.sleep(nanoseconds: 1_500_000_000) } catch { return }
                    warning = false
                }
            }.onEnded { _ in dragging = false })
            .overlay(alignment: .top) {
                if warning {
                    Text("Not possible").font(.jarasCaption).foregroundStyle(.white)
                        .padding(6).background(Color.red.opacity(0.9)).clipShape(RoundedRectangle(cornerRadius: 4))
                        .allowsHitTesting(false)
                }
            }
            .onDisappear { dismissal?.cancel() }
    }
}

private struct RegionStopButton: View {
    let active: Bool
    var width: CGFloat? = nil
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text("STOP").font(.jarasSystem(size: 9, weight: .bold))
                .foregroundStyle(active ? JarasTheme.green : Color.red)
                .padding(.horizontal, width == nil ? 6 : 0).frame(width: width, height: 26)
                .background(JarasTheme.panel).clipShape(RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(active ? JarasTheme.green : .red, lineWidth: 1))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).modifier(JarasBlink(active: active, interval: 0.55))
            .jarasHelp("Stop automatically at the end of each region").accessibilityLabel("Region stop")
    }
}

#if os(macOS)
/// AppKit may restore the scroller while SwiftUI updates a ScrollView. Suppress
/// it during layout, without polling or leaving a reserved strip beside songs.
struct SetlistScrollbarsHidden: NSViewRepresentable {
    func makeNSView(context: Context) -> SetlistScrollbarSuppressionView { SetlistScrollbarSuppressionView() }
    func updateNSView(_ view: SetlistScrollbarSuppressionView, context: Context) { view.suppressScrollbars() }
}
final class SetlistScrollbarSuppressionView: NSView {
    private weak var observedScroll: NSScrollView?
    private var observations: [NSKeyValueObservation] = []
    private var suppressing = false
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        suppressScrollbars()
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        suppressScrollbars()
        DispatchQueue.main.async { [weak self] in self?.suppressScrollbars() }
    }
    override func layout() { super.layout(); suppressScrollbars() }
    func suppressScrollbars() {
        let enclosing = enclosingScrollView
        if observedScroll !== enclosing {
            observations.removeAll()
            observedScroll = enclosing
            if let scroll = enclosing {
                // SwiftUI/AppKit can recreate indicators after the background
                // has laid out. Observe this scroll view instead of waiting for
                // another layout or polling the entire workspace.
                observations = [
                    scroll.observe(\.hasVerticalScroller) { [weak self] _, _ in self?.suppressScrollbars() },
                    scroll.observe(\.hasHorizontalScroller) { [weak self] _, _ in self?.suppressScrollbars() },
                    scroll.observe(\.verticalScroller) { [weak self] _, _ in self?.suppressScrollbars() },
                    scroll.observe(\.horizontalScroller) { [weak self] _, _ in self?.suppressScrollbars() }
                ]
            }
        }
        guard let scroll = enclosing, !suppressing else { return }
        suppressing = true
        defer { suppressing = false }
        if scroll.hasVerticalScroller { scroll.hasVerticalScroller = false }
        if scroll.hasHorizontalScroller { scroll.hasHorizontalScroller = false }
        if scroll.verticalScroller != nil { scroll.verticalScroller = nil }
        if scroll.horizontalScroller != nil { scroll.horizontalScroller = nil }
    }
}
#endif

#if os(macOS)
private final class PlaylistSelectionNotice {
    static let shared = PlaylistSelectionNotice()
    private var panel: NSPanel?
    private var dismissal: DispatchWorkItem?
    func dismiss() {
        dismissal?.cancel(); dismissal = nil
        if let panel { panel.parent?.removeChildWindow(panel); panel.orderOut(nil) }
        panel = nil
    }
    func present(_ name: String, in owner: NSWindow) {
        dismiss()
        let notice = NSPanel(contentRect: NSRect(x: 0,y: 0,width: 380,height: 90),styleMask: [.borderless,.nonactivatingPanel],backing: .buffered,defer: false)
        notice.isReleasedWhenClosed = false; notice.isOpaque = false; notice.backgroundColor = .clear
        notice.ignoresMouseEvents = true; notice.hasShadow = true
        notice.contentView = NSHostingView(rootView: Text(name).font(.jarasSystem(size: 22,weight: .semibold)).lineLimit(2).multilineTextAlignment(.center)
            .foregroundStyle(JarasTheme.text).padding(18).frame(width: 380,height: 90)
            .background(RoundedRectangle(cornerRadius: 10).fill(JarasTheme.panel))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(JarasTheme.green,lineWidth: 1)))
        notice.setFrameOrigin(NSPoint(x: owner.frame.midX - 190,y: owner.frame.midY - 45))
        owner.addChildWindow(notice, ordered: .above); notice.orderFront(nil); panel = notice
        let work = DispatchWorkItem { [weak self, weak notice] in
            guard let notice else { return }
            notice.parent?.removeChildWindow(notice); notice.orderOut(nil)
            if self?.panel === notice { self?.panel = nil }
        }
        dismissal = work; DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }
}
#endif

/// Carry the saved selection with the presentation. A Boolean sheet plus a
/// separate parent draft can capture the previous draft on its first opening.
private struct SubplayTrackSelectionRequest: Identifiable {
    let id = UUID()
    let tracks: [Track]
    let selected: Set<UUID>
    init(tracks: [Track], selected: Set<UUID>) {
        self.tracks = tracks.filter { $0.kind == .standard || $0.kind == .click }
        self.selected = selected
    }
}
private struct SubplayTrackSelectionEditor: View {
    let request: SubplayTrackSelectionRequest
    let cancel: () -> Void
    let apply: (Set<UUID>) -> Void
    @State private var selected: Set<UUID>
    init(request: SubplayTrackSelectionRequest, cancel: @escaping () -> Void, apply: @escaping (Set<UUID>) -> Void) {
        self.request = request; self.cancel = cancel; self.apply = apply
        _selected = State(initialValue: request.selected)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Choose tracks").font(.jarasHeadline)
            Text("On these tracks, Subplay stops items from the previous song and keeps only the incoming song's items.")
                .font(.jarasCaption).foregroundStyle(JarasTheme.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(request.tracks) { track in
                        Toggle(isOn: Binding(get: { selected.contains(track.id) }, set: { enabled in
                            if enabled { selected.insert(track.id) } else { selected.remove(track.id) }
                        })) { Text(verbatim: track.name) }
                    }
                }.padding(8)
            }
            HStack {
                Button(JarasLocalization.string("Cancel"), action: cancel)
                Spacer()
                Button(JarasLocalization.string("Apply")) { apply(selected) }
                    .keyboardShortcut(.defaultAction)
            }
        }.padding(22).frame(width: 460, height: 440).background(JarasTheme.background)
    }
}

private struct MultitrackActionKey: EnvironmentKey {
    static let defaultValue: ((UUID, Set<UUID>) -> Void)? = nil
}
extension EnvironmentValues {
    var multitrackAction: ((UUID, Set<UUID>) -> Void)? {
        get { self[MultitrackActionKey.self] }
        set { self[MultitrackActionKey.self] = newValue }
    }
}
