#if os(macOS)
import SwiftUI
import AppKit
import AVFoundation
@MainActor enum ExternalPluginState {
    static func settings(show: ShowController, track: UUID?, clip: UUID? = nil) -> NativeFXSettings {
        clip.map { show.clipFXSettings($0) } ?? show.fxSettings(track)
    }
    static func editingChain(show: ShowController, target: UUID?) -> NativeEffectsChain? {
        let audio = DesktopProjectTabs.shared.audio(for: show)
        if let chain = audio.effects(for: target) { return chain }
        guard audio.mediaDirectory != nil, !show.isPlaying else { return nil }
        // A stopped project can receive an insert before its routing is built.
        // Prepare that project's normal playback graph so the editor and Play
        // use the same processor.
        show.preparePlayback()
        return audio.effects(for: target)
    }
    static func capture(show: ShowController, track: UUID?, clip: UUID? = nil, identifier: String,
                        node suppliedNode: AVAudioUnitEffect? = nil, project: UUID? = nil) {
        do { try captureState(show: show, track: track, clip: clip, identifier: identifier, node: suppliedNode, project: project, saving: false) }
        catch { show.message = error.localizedDescription }
    }
    static func captureForSaving(show: ShowController, track: UUID?, clip: UUID? = nil, identifier: String,
                                 node suppliedNode: AVAudioUnitEffect? = nil, project: UUID? = nil) throws {
        try captureState(show: show, track: track, clip: clip, identifier: identifier, node: suppliedNode, project: project, saving: true)
    }
    private static func captureState(show: ShowController, track: UUID?, clip: UUID?, identifier: String,
                                     node suppliedNode: AVAudioUnitEffect?, project: UUID?, saving: Bool) throws {
        guard project == nil || project == show.snapshot.project.id else { return }
        if let clip, FXModelLookup.clip(clip, in: show.snapshot.project) == nil { return }
        var settings = settings(show: show, track: track, clip: clip)
        guard let index = settings.externalPlugins?.firstIndex(where: { $0.id == identifier }) else { return }
        let node = suppliedNode ?? DesktopProjectTabs.shared.audio(for: show).effects(for: clip ?? track)?.externalNode(identifier)
        // A wrapper may exist even when its module failed to load. It has no
        // live edits to capture; keep the document's blobs for Save and Undo.
        guard let node, JarasVST3.isPluginLoaded(node, identifier: identifier) else { return }
        guard let state = JarasVST3.state(node, identifier: identifier) else {
            if saving {
                let name = settings.externalPlugins?[index].name ?? identifier
                throw ProjectError.invalid(String(format: JarasLocalization.string("Could not capture the current state of plugin %@. The operation was cancelled to preserve its settings."), name))
            }
            return
        }
        let before = settings
        settings.externalPlugins?[index].componentState = state["componentState"] as? String
        settings.externalPlugins?[index].controllerState = state["controllerState"] as? String
        if let araState = state["araState"] as? String { settings.externalPlugins?[index].araState = araState }
        guard settings != before else { return }
        // A capture acknowledges the live processor, including when its editor
        // closes. Reapplying this snapshot can recreate the instrument and send
        // controller defaults back into it; only a real preset edit needs that.
        guard try show.storeCapturedPluginState(track, clip: clip, identifier: identifier,
            componentState: settings.externalPlugins?[index].componentState,
            controllerState: settings.externalPlugins?[index].controllerState,
            araState: settings.externalPlugins?[index].araState),
            let plugin = settings.externalPlugins?[index] else { return }
        DesktopProjectTabs.shared.audio(for: show).rememberCapturedPluginState(track: track, clip: clip, plugin: plugin, source: node)
    }
    static func captureAll(show: ShowController) {
        do { try captureAllForSaving(show: show) }
        catch { show.message = error.localizedDescription }
    }
    static func captureAllForSaving(show: ShowController) throws {
        // The track already owns its FX metadata. Looking it up by UUID for
        // every row repeatedly flattened/searched the whole project, even
        // when none of those tracks had a plugin to capture.
        for plugin in show.snapshot.project.masterFX?.externalPlugins ?? [] {
            try captureForSaving(show: show, track: nil, identifier: plugin.id)
        }
        for track in show.current?.tracks ?? [] where track.kind == .standard {
            for plugin in track.fx?.externalPlugins ?? [] {
                try captureForSaving(show: show, track: track.id, identifier: plugin.id)
            }
        }
        // Only open take editors can have uncaptured UI edits. Do not instantiate
        // every project's item chain merely because the user saved the project.
        try ClipExternalPluginHostView.captureAllForSaving(show: show)
    }
    static func bindEdits(show: ShowController, track: UUID?, clip: UUID?, plugin: ExternalPlugin, node: AVAudioUnitEffect) {
        let project = show.snapshot.project.id
        JarasVST3.onParameterEdit(node, identifier: plugin.id) { [weak show] parameter, value, ended in
            guard let show, show.snapshot.project.id == project else { return }
            // A take editor must never write an envelope on Master or its track.
            if clip == nil {
                show.recordAutomationControl(track, target: AutomationTarget(.externalFX, plugin: plugin.id, parameter: parameter), value: value)
                if ended { show.endAutomationTouch(track) }
            }
        }
        JarasVST3.onEdit(node, identifier: plugin.id) { [weak show, weak node] in
            guard let show, let node else { return }
            capture(show: show, track: track, clip: clip, identifier: plugin.id, node: node, project: project)
        }
    }
    static func clearEdits(node: AVAudioUnitEffect, identifier: String) {
        JarasVST3.onEdit(node, identifier: identifier) {}
        JarasVST3.onParameterEdit(node, identifier: identifier) { _, _, _ in }
    }
}
struct ExternalPluginEditor: View {
    let show: ShowController
    let track: UUID?
    let clip: UUID?
    let effect: String
    private let project: UUID
    @State private var parameters: [[AnyHashable: Any]] = []
    @State private var values: [UInt32: Double] = [:]
    @State private var failure = ""
    @State private var editingNode: AVAudioUnitEffect?
    init(show: ShowController, track: UUID?, clip: UUID? = nil, effect: String) {
        self.show = show; self.track = track; self.clip = clip; self.effect = effect; project = show.snapshot.project.id
    }
    private var plugin: ExternalPlugin? {
        guard show.snapshot.project.id == project else { return nil }
        if let clip, FXModelLookup.clip(clip, in: show.snapshot.project) == nil { return nil }
        return ExternalPluginState.settings(show: show, track: track, clip: clip).externalPlugins?.first { $0.effectKey == effect }
    }
    static func nativeEditor(show: ShowController, track: UUID?, clip: UUID? = nil, effect: String) -> NSView? {
        guard let plugin = ExternalPluginState.settings(show: show, track: track, clip: clip).externalPlugins?.first(where: { $0.effectKey == effect }),
              let chain = ExternalPluginState.editingChain(show: show, target: clip ?? track), let node = chain.externalNode(plugin.id),
              let view = JarasVST3.editor(node, identifier: plugin.id) else { return nil }
        ExternalPluginState.bindEdits(show: show, track: track, clip: clip, plugin: plugin, node: node)
        return view
    }
    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 10) {
                if !failure.isEmpty { Text(LocalizedStringKey(failure)).foregroundStyle(.red) }
                ForEach(Array(parameters.enumerated()), id: \.offset) { _, parameter in
                    if let id = parameter["id"] as? UInt32, let name = parameter["name"] as? String {
                        HStack {
                            Text(verbatim: name).frame(width: 190, alignment: .leading).lineLimit(1)
                            Slider(value: Binding(get: { values[id] ?? 0 }, set: { value in
                                guard show.snapshot.project.id == project, let plugin, let node = editingNode else { return }
                                values[id] = value
                                JarasVST3.setParameter(node, identifier: plugin.id, parameter: id, value: value)
                                if clip == nil { show.recordAutomationControl(track, target: AutomationTarget(.externalFX, plugin: plugin.id, parameter: id), value: value) }
                            }), in: 0...1, onEditingChanged: { editing in
                                if !editing, let plugin {
                                    if clip == nil { show.endAutomationTouch(track) }
                                    ExternalPluginState.capture(show: show, track: track, clip: clip, identifier: plugin.id, node: editingNode, project: project)
                                }
                            }).disabled(parameter["readOnly"] as? Bool == true)
                        }
                    }
                }
            }.padding(18)
        }.background(JarasTheme.panel).foregroundStyle(JarasTheme.text)
            .onAppear {
                guard let plugin else { failure = "Plugin settings are unavailable"; return }
                guard let chain = ExternalPluginState.editingChain(show: show, target: clip ?? track) else {
                    failure = "Audio track is not prepared"; return
                }
                guard let node = chain.externalNode(plugin.id) else {
                    failure = chain.externalError?.localizedDescription ?? "Plugin is not loaded"; return
                }
                editingNode = node
                ExternalPluginState.bindEdits(show: show, track: track, clip: clip, plugin: plugin, node: node)
                parameters = JarasVST3.parameters(node, identifier: plugin.id)
                if parameters.isEmpty { failure = "This plugin does not expose controls" }
                for parameter in parameters { if let id = parameter["id"] as? UInt32 { values[id] = parameter["value"] as? Double ?? 0 } }
            }
            .onDisappear {
                if let plugin, let node = editingNode {
                    ExternalPluginState.capture(show: show, track: track, clip: clip, identifier: plugin.id, node: node, project: project)
                    ExternalPluginState.clearEdits(node: node, identifier: plugin.id)
                }
                editingNode = nil
            }
    }
}
/// Keeps a take's native editor attached to its own audio instance. Audio graph
/// rebuilds detach the view first; they must not leave a native editor on an old
/// voice, or edits would no longer reach the instance producing sound.
@MainActor final class ClipExternalPluginHostView: NSView {
    private static let hosts = NSHashTable<ClipExternalPluginHostView>.weakObjects()
    private weak var show: ShowController?
    private let audio: StemAudioPlayback
    private let clip: UUID, effect: String, project: UUID
    private let scroll = NSScrollView()
    private var node: AVAudioUnitEffect?
    private var pluginIdentifier: String?
    private var observing = false
    private var usesParameterEditor = false
    var nativeEditor: NSView? { usesParameterEditor ? nil : scroll.documentView }
    init(show: ShowController, clip: UUID, effect: String) {
        self.show = show; self.clip = clip; self.effect = effect; project = show.snapshot.project.id
        audio = DesktopProjectTabs.shared.audio(for: show)
        super.init(frame: NSRect(x: 0, y: 0, width: 700, height: 440))
        scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true; scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.drawsBackground = false; addSubview(scroll)
        Self.hosts.add(self); resume()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layout() {
        super.layout(); scroll.frame = bounds
        if usesParameterEditor { scroll.documentView?.frame = scroll.contentView.bounds }
    }
    private func capture() {
        if let show, let pluginIdentifier, let node {
            ExternalPluginState.capture(show: show, track: nil, clip: clip, identifier: pluginIdentifier, node: node, project: project)
        }
    }
    func suspend() {
        capture()
        if let pluginIdentifier, let node {
            ExternalPluginState.clearEdits(node: node, identifier: pluginIdentifier)
        }
        scroll.documentView = nil; node = nil; pluginIdentifier = nil; usesParameterEditor = false
        if observing { audio.observeEffect(clip, effect: effect, active: false); observing = false }
    }
    func resume() {
        guard !observing, let show, show.snapshot.project.id == project,
              FXModelLookup.clip(clip, in: show.snapshot.project) != nil,
              let plugin = show.clipFXSettings(clip).externalPlugins?.first(where: { $0.effectKey == effect }) else { return }
        audio.observeEffect(clip, effect: effect, active: true); observing = true
        node = ExternalPluginState.editingChain(show: show, target: clip)?.externalNode(plugin.id)
        pluginIdentifier = plugin.id
        if let native = ExternalPluginEditor.nativeEditor(show: show, track: nil, clip: clip, effect: effect) {
            native.identifier = NSUserInterfaceItemIdentifier("catlive.managedPluginEditor")
            scroll.documentView = native
        } else {
            usesParameterEditor = true
            let language = UserDefaults.standard.string(forKey: "jaras.language") ?? "en"
            let host = NSHostingView(rootView: ExternalPluginEditor(show: show, track: nil, clip: clip, effect: effect)
                .environment(\.locale, Locale(identifier: language)).preferredColorScheme(.dark).interfaceScaled())
            if #available(macOS 13, *) { host.sizingOptions = [] }
            host.frame = bounds; scroll.documentView = host
        }
        needsLayout = true
    }
    static func suspendAll() { for view in hosts.allObjects { view.suspend() } }
    static func restoreAll() { for view in hosts.allObjects where view.window != nil { view.resume() } }
    static func captureAllForSaving(show: ShowController) throws {
        for view in hosts.allObjects where view.show === show {
            if let identifier = view.pluginIdentifier, let node = view.node {
                try ExternalPluginState.captureForSaving(show: show, track: nil, clip: view.clip,
                    identifier: identifier, node: node, project: view.project)
            }
        }
    }
}

#endif

#if os(macOS)
import Combine
@MainActor enum FXHistoryShortcut {
    static func handle(_ event: NSEvent, in window: NSWindow, undo: () -> Void, redo: () -> Void) -> Bool {
        guard event.window === window, window.attachedSheet == nil,
              !(window.firstResponder is NSTextView), !(window.firstResponder is NSTextField),
              event.charactersIgnoringModifiers?.lowercased() == "z" else { return false }
        let flags = event.modifierFlags.intersection([.shift, .command, .control, .option])
        guard flags == .command || flags == .control || flags == [.command, .shift] || flags == [.control, .shift] else { return false }
        if !event.isARepeat { if flags.contains(.shift) { redo() } else { undo() } }
        return true
    }
}
/// Let the table handle selection and native row drag tracking.
private final class FXChainEffectNameView: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
@MainActor private final class FXChainTableView: NSTableView {
    var bypassRow: ((Int) -> Void)?
    var removeRow: ((Int) -> Void)?
    override func canDragRows(with rowIndexes: IndexSet, at mouseDownPoint: NSPoint) -> Bool {
        !rowIndexes.isEmpty && column(at: mouseDownPoint) > 0
    }
    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.option) {
            bypassRow?(row(at: convert(event.locationInWindow, from: nil)))
        } else { super.mouseDown(with: event) }
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        let index = row(at: convert(event.locationInWindow, from: nil))
        guard index >= 0 else { return nil }
        if event.modifierFlags.contains(.option) { removeRow?(index); return nil }
        let menu = NSMenu()
        let item = NSMenuItem(title: JarasLocalization.string("Remove"), action: #selector(removeEffect(_:)), keyEquivalent: "")
        item.target = self; item.tag = index; menu.addItem(item); return menu
    }
    @objc private func removeEffect(_ sender: NSMenuItem) { removeRow?(sender.tag) }
}
@MainActor private final class ItemFXLibraryDivider: NSView {
    var width: (() -> CGFloat)?
    var resize: ((CGFloat) -> Void)?
    private var startX: CGFloat = 0
    private var startWidth: CGFloat = 0
    override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.separatorColor.setFill()
        NSRect(x: bounds.midX, y: 0, width: 1, height: bounds.height).fill()
    }
    override func mouseDown(with event: NSEvent) {
        startX = event.locationInWindow.x + (window?.frame.minX ?? 0)
        startWidth = width?() ?? 300
    }
    override func mouseDragged(with event: NSEvent) {
        resize?(startWidth + event.locationInWindow.x + (window?.frame.minX ?? 0) - startX)
    }
}

@MainActor final class TrackFXChainView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private struct Row: Equatable { let effect: String, name: String, enabled: Bool }
    private let show: ShowController
    private let track: UUID?
    private let clip: UUID?
    private let project: UUID
    private var closed = false
    private weak var panel: NSPanel?
    private let list = FXChainTableView()
    private let scroll = NSScrollView()
    private let editorArea = NSView()
    private var presetBar: FXPresetBar!
    private let trackSelector = NSButton()
    private let selectPluginTrack: ((PluginTrackTarget) -> Void)?
    private var toolbarHeight: CGFloat { selectPluginTrack != nil || !presetBar.isHidden ? 36 : 0 }
    private var nativeEditor: NSView? {
        (editor as? NSScrollView)?.documentView ?? (editor as? ClipExternalPluginHostView)?.nativeEditor
    }
    private let footer = NSView()
    private let removeButton = NSButton()
    private let libraryButton = NSButton()
    private var library: NSView?
    private var libraryDivider: ItemFXLibraryDivider?
    private var preferredLibraryWidth: CGFloat = 300
    private var editor: NSView?
    var hasHostedExternalEditor: Bool {
        (editor as? NSScrollView)?.documentView?.identifier?.rawValue == "catlive.managedPluginEditor"
    }
    private var rows: [Row] = []
    private var selection: String?
    private var observation: AnyCancellable?
    private var historyMonitor: Any?
    private var refreshing = false
    private let singleEffect: String?
    private var chainWidth: CGFloat { singleEffect == nil ? 190 : 0 }
    private var libraryWidth: CGFloat { library?.isHidden == false ? preferredLibraryWidth : 0 }
    private var sidebarWidth: CGFloat { libraryWidth + chainWidth }
    private static let dragType = NSPasteboard.PasteboardType("com.jaras.fx-order")
    private static let libraryType = NSPasteboard.PasteboardType(FooterEffectTransfer.libraryType.identifier)
    private(set) var preferredContentSize = NSSize(width: 930, height: 560)
    override var isFlipped: Bool { true }
    private var settings: NativeFXSettings { clip.map(show.clipFXSettings) ?? show.fxSettings(track) }
    private var targetIsCurrent: Bool {
        guard !closed, show.snapshot.project.id == project else { return false }
        if let clip { return FXModelLookup.clip(clip, in: show.snapshot.project) != nil }
        return track == nil || track.flatMap { FXModelLookup.track($0, in: show.snapshot.project) } != nil
    }
    init(show: ShowController, track: UUID?, clip: UUID? = nil, effect: String, panel: NSPanel,
         singlePlugin: Bool = false,
         selectPluginTrack: ((PluginTrackTarget) -> Void)? = nil) {
        self.show = show; self.track = track; self.clip = clip; self.panel = panel; project = show.snapshot.project.id
        self.selectPluginTrack = selectPluginTrack
        singleEffect = singlePlugin ? effect : nil
        super.init(frame: NSRect(origin: .zero, size: preferredContentSize))
        NotificationCenter.default.addObserver(self, selector: #selector(pluginEditorSizeChanged(_:)),
            name: NSNotification.Name("CatLivePluginEditorSizeChanged"), object: nil)
        wantsLayer = true; layer?.backgroundColor = NSColor(calibratedWhite: 0.085, alpha: 1).cgColor
        let enabled = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("enabled")); enabled.width = 30; enabled.minWidth = 30; enabled.maxWidth = 30
        let name = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name")); name.width = 148
        list.addTableColumn(enabled); list.addTableColumn(name); list.headerView = nil
        list.rowHeight = 28; list.intercellSpacing = NSSize(width: 2, height: 2)
        list.backgroundColor = NSColor(calibratedWhite: 0.105, alpha: 1); list.style = .plain
        list.dataSource = self; list.delegate = self; list.allowsEmptySelection = false
        list.bypassRow = { [weak self] row in
            guard let self, self.rows.indices.contains(row) else { return }
            self.toggleBypass(self.rows[row].effect)
        }
        list.removeRow = { [weak self] row in
            guard let self, self.rows.indices.contains(row) else { return }
            self.removeEffect(self.rows[row].effect)
        }
        list.registerForDraggedTypes(clip == nil ? [Self.dragType] : [Self.dragType, Self.libraryType])
        list.setDraggingSourceOperationMask(.move, forLocal: true)
        if clip != nil { registerForDraggedTypes([Self.libraryType]) }
        scroll.documentView = list; scroll.hasVerticalScroller = false; scroll.hasHorizontalScroller = false
        scroll.drawsBackground = false; scroll.automaticallyAdjustsContentInsets = false
        removeButton.title = JarasLocalization.string("Remove"); removeButton.bezelStyle = .rounded; removeButton.target = self; removeButton.action = #selector(removeSelectedEffect)
        footer.addSubview(removeButton)
        addSubview(scroll); addSubview(editorArea); addSubview(footer)
        scroll.isHidden = singlePlugin; footer.isHidden = singlePlugin
        if clip != nil {
            libraryButton.title = JarasLocalization.string("Hide")
            libraryButton.toolTip = JarasLocalization.string("Library show/hide")
            libraryButton.setAccessibilityIdentifier("item-fx-library-toggle")
            libraryButton.bezelStyle = .rounded
            libraryButton.target = self
            libraryButton.action = #selector(toggleLibrary)
            footer.addSubview(libraryButton)
            let theme = JarasInterfaceTheme(rawValue: UserDefaults.standard.string(forKey: JarasInterfaceTheme.preferenceKey) ?? "")
                ?? JarasInterfaceTheme.defaultTheme
            let language = UserDefaults.standard.string(forKey: "jaras.language") ?? "en"
            let browser = NSHostingView(rootView: WorkspaceLibrary(theme: theme, show: show, pluginsOnly: true)
                .environment(\.locale, Locale(identifier: language)).preferredColorScheme(.dark))
            if #available(macOS 13, *) { browser.sizingOptions = [] }
            library = browser
            addSubview(browser)
            let divider = ItemFXLibraryDivider()
            divider.width = { [weak self] in self?.libraryWidth ?? 300 }
            divider.resize = { [weak self] width in self?.resizeLibrary(to: width) }
            libraryDivider = divider
            addSubview(divider)
            preferredContentSize.width += libraryWidth
        }
        presetBar = FXPresetBar(read: { [weak self] in self?.settings ?? NativeFXSettings() }, capture: { [weak self] effect in
            guard let self, self.targetIsCurrent else { throw ProjectError.invalid("Effect no longer exists") }
            var value = self.settings
            if let index = value.externalPlugins?.firstIndex(where: { $0.effectKey == effect }), let plugin = value.externalPlugins?[index] {
                guard let node = DesktopProjectTabs.shared.audio(for: self.show).effects(for: self.clip ?? self.track)?.externalNode(plugin.id),
                      let state = JarasVST3.state(node, identifier: plugin.id) else { throw ProjectError.invalid("Could not read the plugin state") }
                value.externalPlugins?[index].componentState = state["componentState"] as? String
                value.externalPlugins?[index].controllerState = state["controllerState"] as? String
            }
            return value
        }, apply: { [weak self] value in
            guard let self, self.targetIsCurrent else { return }
            if let clip = self.clip { self.show.previewClipFX(clip, settings: value) }
            else { self.show.previewFX(self.track, settings: value) }
            self.show.commitFX()
        }, report: { [weak self] message in
            guard let self else { return }
            self.show.message = message
            if let window = self.window { let alert = NSAlert(); alert.messageText = message; alert.beginSheetModal(for: window) }
        })
        addSubview(presetBar)
        if selectPluginTrack != nil {
            trackSelector.bezelStyle = .rounded
            trackSelector.controlSize = .small
            trackSelector.font = .jarasSystemFont(ofSize: 11)
            trackSelector.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)
            trackSelector.imagePosition = .imageTrailing
            (trackSelector.cell as? NSButtonCell)?.lineBreakMode = .byTruncatingTail
            trackSelector.target = self
            trackSelector.action = #selector(openTrackSelector)
            trackSelector.setAccessibilityLabel(JarasLocalization.string("Track"))
            trackSelector.setAccessibilityIdentifier("plugin-track-selector")
            addSubview(trackSelector)
        }
        let initial = settings
        refresh(initial, preferred: effect)
        let empty = NativeFXSettings()
        observation = show.$snapshot.map { snapshot in
            if let clip { return FXModelLookup.clip(clip, in: snapshot.project)?.fx ?? empty }
            return track.flatMap { id in snapshot.project.songs.lazy.flatMap(\.tracks).first(where: { $0.id == id })?.fx }
                ?? (track == nil ? snapshot.project.masterFX : nil) ?? empty
        }.removeDuplicates().receive(on: RunLoop.main).sink { [weak self] settings in self?.refresh(settings) }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let historyMonitor { NSEvent.removeMonitor(historyMonitor); self.historyMonitor = nil }
        guard window != nil, !closed else { return }
        historyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.targetIsCurrent, let window = self.window, window.isKeyWindow,
                  ControlMappings.shared.editing == nil, !NativeTimelineInputGate.shared.isBlocked(window) else { return event }
            return FXHistoryShortcut.handle(event, in: window, undo: self.show.undo, redo: self.show.redo) ? nil : event
        }
    }
    deinit { if let historyMonitor { NSEvent.removeMonitor(historyMonitor) } }
    override func layout() {
        super.layout()
        library?.frame = NSRect(x: 0, y: 0, width: libraryWidth, height: bounds.height)
        scroll.frame = NSRect(x: libraryWidth, y: 0, width: chainWidth, height: max(0, bounds.height - 40))
        footer.frame = NSRect(x: libraryWidth, y: max(0, bounds.height - 40), width: chainWidth, height: 40)
        let buttonWidth = max(0, library == nil ? chainWidth - 12 : (chainWidth - 18) / 2)
        libraryButton.frame = NSRect(x: 6, y: 6, width: buttonWidth, height: 28)
        removeButton.frame = NSRect(x: library == nil ? 6 : 12 + buttonWidth, y: 6, width: buttonWidth, height: 28)
        var presetX = sidebarWidth
        if selectPluginTrack != nil {
            let limit = max(72, min(200, (bounds.width - sidebarWidth) / 3))
            let width = min(limit, max(72, trackSelector.fittingSize.width))
            trackSelector.frame = NSRect(x: sidebarWidth + 8, y: 7, width: width, height: 22)
            presetX = trackSelector.frame.maxX + 2
        }
        presetBar.frame = NSRect(x: presetX, y: 0, width: max(1, bounds.width - presetX), height: 36)
        let top = toolbarHeight
        editorArea.frame = NSRect(x: sidebarWidth, y: top, width: max(1, bounds.width - sidebarWidth), height: max(0, bounds.height - top))
        editor?.frame = editorArea.bounds
        libraryDivider?.frame = NSRect(x: libraryWidth - 3, y: 0, width: 7, height: bounds.height)
    }

    @objc private func toggleLibrary() {
        guard let library, let panel else { return }
        let oldWidth = libraryWidth
        library.isHidden.toggle()
        libraryDivider?.isHidden = library.isHidden
        libraryButton.title = JarasLocalization.string(library.isHidden ? "Show" : "Hide")
        panel.contentMinSize.width += libraryWidth - oldWidth
        if bounds.width < panel.contentMinSize.width {
            panel.setContentSize(NSSize(width: panel.contentMinSize.width, height: bounds.height))
            panel.setFrame(panel.constrainFrameRect(panel.frame, to: panel.screen), display: true)
        }
        needsLayout = true
    }

    private func resizeLibrary(to proposed: CGFloat) {
        guard let panel else { return }
        let oldWidth = libraryWidth
        let visible = (panel.screen ?? NSScreen.main)?.visibleFrame
        let minimum = WorkspaceLibrary.minimumPanelWidth
        let editorMinimum = panel.contentMinSize.width - oldWidth
        let border = panel.frame.width - bounds.width
        let maximum = min(560, visible.map { $0.width - editorMinimum - border } ?? 560)
        let width = min(max(minimum, maximum), max(minimum, proposed.rounded()))
        let delta = width - oldWidth
        guard delta != 0 else { return }
        preferredLibraryWidth = width
        panel.contentMinSize.width += delta
        var frame = panel.frame
        frame.size.width = max(panel.contentMinSize.width + border, frame.width + delta)
        if let visible {
            frame.size.width = min(frame.width, max(panel.contentMinSize.width + border, visible.width))
            frame.origin.x = max(visible.minX, min(frame.minX, visible.maxX - frame.width))
        }
        panel.setFrame(frame, display: true)
        needsLayout = true
    }
    func updateTrackSelectorTitle() {
        guard selectPluginTrack != nil, targetIsCurrent else { return }
        updateTrackSelectorTitle(using: settings)
    }

    private func updateTrackSelectorTitle(using chain: NativeFXSettings) {
        guard selectPluginTrack != nil, let effect = singleEffect else { return }
        let name = track.flatMap { FXModelLookup.track($0, in: show.snapshot.project)?.name }
            ?? JarasLocalization.string("Main")
        let title = PluginTrackMenuEntries.entriesOnTrack(track, name: name, chain: chain,
            identity: FXPreset.identity(chain, effect: effect)).first { $0.id.effect == effect }?.title ?? name
        guard trackSelector.title != title else { return }
        trackSelector.title = title
        trackSelector.setAccessibilityValue(title)
        needsLayout = true
    }

    @objc private func openTrackSelector() {
        guard let effect = singleEffect, targetIsCurrent else { return }
        let current = PluginTrackTarget(track: track, effect: effect)
        let entries = PluginTrackMenuEntries.matching(current, in: show.snapshot.project, chain: settings)
        let menu = NSMenu()
        for entry in entries {
            let item = NSMenuItem(title: entry.title, action: #selector(pickPluginTrack(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = entry.id
            item.state = entry.id == current ? .on : .off
            menu.addItem(item)
        }
        guard !entries.isEmpty else { return }
        let edge = trackSelector.isFlipped ? trackSelector.bounds.maxY : trackSelector.bounds.minY
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: edge), in: trackSelector)
    }

    @objc private func pickPluginTrack(_ item: NSMenuItem) {
        guard let selection = item.representedObject as? PluginTrackTarget else { return }
        DispatchQueue.main.async { [weak self] in self?.selectPluginTrack?(selection) }
    }

    private func refresh(_ settings: NativeFXSettings, preferred: String? = nil) {
        guard targetIsCurrent else { return }
        updateTrackSelectorTitle(using: settings)
        let allEffects = clip == nil ? settings.effectKeys : settings.clipEffectKeys
        let effectKeys = singleEffect.map { allEffects.contains($0) ? [$0] : [] } ?? allEffects
        let next = effectKeys.map { effect in
            Row(effect: effect, name: settings.externalPlugins?.first(where: { $0.effectKey == effect })?.name
                ?? (settings.kind(of: effect) == "Instruments" ? InstrumentLibrary.displayName(settings.settings(for: effect).instrumentID) : JarasLocalization.string(settings.kind(of: effect))), enabled: settings.isEnabled(effect))
        }
        let removedEffect = rows.contains { old in !next.contains(where: { $0.effect == old.effect }) }
        if next != rows { rows = next; refreshing = true; list.reloadData(); refreshing = false }
        let selected = preferred.flatMap { value in rows.first(where: { $0.effect == value })?.effect } ?? (removedEffect ? rows.last?.effect : nil)
            ?? selection.flatMap { value in rows.first(where: { $0.effect == value })?.effect } ?? rows.first?.effect
        removeButton.isEnabled = selected != nil
        presetBar.refresh(effect: selected, settings: settings)
        guard let selected else {
            removeEditor(); selection = nil
            if singleEffect != nil { panel?.performClose(nil) }
            else { panel?.contentMinSize = NSSize(width: sidebarWidth + (clip == nil ? 1 : 220),
                                                 height: (clip == nil ? 64 : 290) + toolbarHeight) }
            return
        }
        select(selected)
        if let index = rows.firstIndex(where: { $0.effect == selected }) {
            refreshing = true; list.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false); refreshing = false
        }
    }
    func select(_ effect: String) {
        guard targetIsCurrent, rows.contains(where: { $0.effect == effect }), selection != effect else { return }
        if clip == nil, let previous = selection, let plugin = settings.externalPlugins?.first(where: { $0.effectKey == previous }) {
            ExternalPluginState.capture(show: show, track: track, identifier: plugin.id)
        }
        selection = effect; removeButton.isEnabled = true; removeEditor()
        presetBar.refresh(effect: effect, settings: settings)
        let content: NSView
        let size: NSSize
        if effect.hasPrefix("External:"), let clip {
            let host = ClipExternalPluginHostView(show: show, clip: clip, effect: effect)
            content = host
            size = host.nativeEditor?.frame.size ?? host.frame.size
            panel?.contentMinSize = NSSize(width: sidebarWidth + 1, height: 64)
        } else if effect.hasPrefix("External:"), let native = ExternalPluginEditor.nativeEditor(show: show, track: track, effect: effect) {
            let viewport = NSScrollView()
            viewport.scrollerStyle = .overlay
            viewport.hasVerticalScroller = true; viewport.hasHorizontalScroller = true
            viewport.autohidesScrollers = true; viewport.drawsBackground = false
            native.identifier = NSUserInterfaceItemIdentifier("catlive.managedPluginEditor")
            viewport.documentView = native
            content = viewport; size = native.frame.size
            let toolbarMinimum: CGFloat = selectPluginTrack == nil ? 1 : 180
            panel?.contentMinSize = NSSize(width: sidebarWidth + toolbarMinimum, height: 64)
        } else {
            let language = UserDefaults.standard.string(forKey: "jaras.language") ?? "en"
            // editorArea supplies the frame; the panel below supplies the
            // minimum size. Do not ask SwiftUI to remeasure window limits.
            if effect.hasPrefix("External:") {
                let host = NSHostingView(rootView: ExternalPluginEditor(show: show, track: track, effect: effect).environment(\.locale, Locale(identifier: language)).preferredColorScheme(.dark).interfaceScaled())
                if #available(macOS 13, *) { host.sizingOptions = [] }
                content = host
            } else {
                let host = NSHostingView(rootView: FXEditor(show: show, track: track, clip: clip, effect: effect, close: { [weak panel] in panel?.close() }).environment(\.locale, Locale(identifier: language)).preferredColorScheme(.dark).interfaceScaled())
                if #available(macOS 13, *) { host.sizingOptions = [] }
                content = host
            }
            let kind = settings.kind(of: effect)
            let compactControls = kind == "Delay" || kind == "Reverb" || kind == NativeFXSettings.reverbConvolution
            if kind == "CatSynth" {
                let frame = NSRect(x: 0, y: 0, width: 1047, height: 713)
                let minimum = panel?.contentRect(forFrameRect: frame).size ?? frame.size
                size = NSSize(width: minimum.width, height: minimum.height - toolbarHeight)
                panel?.contentMinSize = NSSize(width: sidebarWidth + size.width, height: size.height)
            } else if kind == NativeFXSettings.waveLFOName {
                size = NSSize(width: 520, height: 350)
                panel?.contentMinSize = NSSize(width: sidebarWidth + size.width, height: size.height)
            } else if kind == "EQ - 31 Band" {
                size = NSSize(width: 1000, height: 390)
                panel?.contentMinSize = NSSize(width: sidebarWidth + 740, height: 350)
            } else {
                size = NSSize(width: kind == DrummerPadKind.full.rawValue ? 1000 : 740,
                              height: compactControls ? 360 : 560)
                panel?.contentMinSize = NSSize(width: sidebarWidth + 640, height: compactControls ? 340 : 540)
            }
        }
        editor = content; editorArea.addSubview(content)
        if nativeEditor == nil, let panel { panel.contentMinSize.height += toolbarHeight }
        needsLayout = true
        fitEditor(nativeEditor?.frame.size ?? size, native: nativeEditor != nil)
        if let index = rows.firstIndex(where: { $0.effect == effect }) {
            refreshing = true; list.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false); refreshing = false
        }
    }
    @objc private func pluginEditorSizeChanged(_ notification: Notification) {
        guard let native = notification.object as? NSView, native === nativeEditor else { return }
        fitEditor(native.frame.size, native: true)
    }
    private func fitEditor(_ size: NSSize, native: Bool) {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0, let panel else { return }
        let previousFrame = panel.frame
        let content = NSSize(width: size.width + sidebarWidth, height: size.height + toolbarHeight)
        if native {
            let toolbarMinimum: CGFloat = selectPluginTrack == nil ? 1 : 180
            panel.contentMinSize = NSSize(width: max(content.width, sidebarWidth + toolbarMinimum),
                                          height: content.height)
        }
        let preferred = NSSize(width: max(panel.contentMinSize.width, content.width),
                               height: max(panel.contentMinSize.height, content.height))
        var frame = panel.frameRect(forContentRect: NSRect(origin: .zero, size: preferred))
        frame.origin = NSPoint(x: previousFrame.minX, y: previousFrame.maxY - frame.height)
        if let visible = (panel.screen ?? NSScreen.main)?.visibleFrame {
            if !native {
                frame.size.width = min(frame.width, visible.width)
                frame.size.height = min(frame.height, visible.height)
            }
            frame.origin.x = min(max(frame.minX, visible.minX), max(visible.minX, visible.maxX - frame.width))
            frame.origin.y = frame.height > visible.height ? visible.maxY - frame.height
                : min(max(frame.minY, visible.minY), visible.maxY - frame.height)
        }
        preferredContentSize = panel.contentRect(forFrameRect: frame).size
        if frame != panel.frame { panel.setFrame(frame, display: true) }
        needsLayout = true
    }
    private func removeEditor() {
        // Direct AppKit containment does not invoke NSViewRepresentable's
        // dismantle hook. Release the take editor before replacing its view.
        let previous = editor
        editor = nil
        (previous as? ClipExternalPluginHostView)?.suspend()
        previous?.removeFromSuperview()
    }
    func closeEditors() {
        closed = true
        if let historyMonitor { NSEvent.removeMonitor(historyMonitor); self.historyMonitor = nil }
        observation = nil
        removeEditor()
    }
    func suspendAudioEditor() {
        guard selection?.hasPrefix("External:") == true else { return }
        removeEditor()
    }
    func restoreAudioEditor() {
        guard targetIsCurrent, editor == nil, let selected = selection else { return }
        selection = nil; select(selected)
    }
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        let value = rows[row]
        if tableColumn?.identifier.rawValue == "enabled" {
            let button = NSButton(title: "By", target: self, action: #selector(toggle(_:)))
            button.isBordered = false; button.font = NSFont.jarasSystemFont(ofSize: 10, weight: .semibold)
            button.identifier = NSUserInterfaceItemIdentifier(value.effect)
            button.wantsLayer = true; button.layer?.cornerRadius = 3
            button.layer?.backgroundColor = (value.enabled ? NSColor.white.withAlphaComponent(0.12) : NSColor.systemRed.withAlphaComponent(0.75)).cgColor
            button.contentTintColor = value.enabled ? .secondaryLabelColor : .white
            button.setAccessibilityLabel(JarasLocalization.string("Bypass") + " · " + value.name)
            return button
        }
        let text = FXChainEffectNameView(labelWithString: value.name); text.lineBreakMode = .byTruncatingTail
        text.isSelectable = false; text.isEditable = false; text.refusesFirstResponder = true
        text.font = NSFont.jarasSystemFont(ofSize: 12); text.textColor = value.enabled ? .labelColor : .secondaryLabelColor
        return text
    }
    @objc private func toggle(_ sender: NSButton) {
        guard let effect = sender.identifier?.rawValue else { return }
        toggleBypass(effect)
    }
    private func toggleBypass(_ effect: String) {
        guard targetIsCurrent else { return }
        if let clip { show.toggleClipFXBypass(clip, effect: effect) }
        else { show.toggleFXBypass(track, effect: effect) }
    }
    private func removeEffect(_ effect: String) {
        guard targetIsCurrent else { return }
        if let clip { show.removeClipFX(clip, effect: effect) }
        else { show.removeFX(track, effect: effect) }
        refresh(settings)
    }
    private func libraryTransfer(_ sender: NSDraggingInfo) -> FooterEffectTransfer? {
        guard targetIsCurrent, clip != nil,
              let data = sender.draggingPasteboard.data(forType: Self.libraryType),
              let transfer = try? JSONDecoder().decode(FooterEffectTransfer.self, from: data),
              transfer.library, transfer.project == project else { return nil }
        return transfer
    }
    private func insertLibraryEffect(_ transfer: FooterEffectTransfer) -> Bool {
        guard let clip, let key = LibraryEffectInsertion.apply(identity: transfer.effect, presetID: transfer.presetID,
                                                                to: nil, clip: clip, show: show) else { return false }
        refresh(settings, preferred: key)
        return true
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        libraryTransfer(sender) == nil ? [] : .copy
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        libraryTransfer(sender).map(insertLibraryEffect) ?? false
    }
    @objc private func removeSelectedEffect() {
        guard let selection else { return }
        removeEffect(selection)
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !refreshing, rows.indices.contains(list.selectedRow) else { return }
        select(rows[list.selectedRow].effect)
    }
    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard targetIsCurrent, rows.indices.contains(row) else { return nil }
        let item = NSPasteboardItem(); item.setString(rows[row].effect, forType: Self.dragType); return item
    }
    func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int, proposedDropOperation operation: NSTableView.DropOperation) -> NSDragOperation {
        if libraryTransfer(info) != nil { tableView.setDropRow(rows.count, dropOperation: .above); return .copy }
        guard targetIsCurrent, info.draggingSource as? NSTableView === list, info.draggingPasteboard.string(forType: Self.dragType) != nil else { return [] }
        tableView.setDropRow(row, dropOperation: .above); return .move
    }
    func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
        if let transfer = libraryTransfer(info) { return insertLibraryEffect(transfer) }
        guard info.draggingSource as? NSTableView === list,
              let effect = info.draggingPasteboard.string(forType: Self.dragType) else { return false }
        return moveEffect(effect, to: row)
    }
    @discardableResult private func moveEffect(_ effect: String, to row: Int) -> Bool {
        guard targetIsCurrent, (0...rows.count).contains(row),
              rows.contains(where: { $0.effect == effect }) else { return false }
        let target = rows.indices.contains(row) ? rows[row].effect : nil
        if let clip {
            guard let moved = show.reorderClipFX(clip, effect: effect, before: target) else { return false }
            refresh(settings, preferred: selection == effect ? moved : selection)
        } else { show.reorderFX(track, effect: effect, before: target) }
        return true
    }
}
#endif
