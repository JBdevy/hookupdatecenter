// The production divider and width preferences run inside a real AppKit window.
// The two column contents stand in for the catalog and editor.
enum WorkspaceLayoutPreferences {
    static let storage = UserDefaults(suiteName: "CatLive.LibraryDividerTests." + UUID().uuidString)!
}
enum JarasInterfaceTheme: String {
    case dark
    static let preferenceKey = "CatLive.Tests.InterfaceTheme"
    static let defaultTheme = Self.dark
    var panelHex: UInt32 { 0x0f0f0f }
    var line: Color { .gray }
    var display: Color { .black }
    var libraryEntriesBackground: Color { display }
}
enum JarasTheme { static let setlistQueuedYellow: UInt32 = 0x807219 }
struct NativeLibraryTrackDrop {
    static let type = NSPasteboard.PasteboardType("catlive.test.librarydrop")
    static let types = [type]
    func operation(for sender: NSDraggingInfo, in view: NSView) -> NSDragOperation { [] }
    func perform(_ sender: NSDraggingInfo, in view: NSView) -> Bool { false }
}
final class ShowController {
    struct Snapshot {
        struct Project { let id = UUID() }
        let project = Project()
    }
    let snapshot = Snapshot()
    let projectSessionID = UUID()
    var catalogBuilds = 0
}
struct WorkspaceLibrary: View {
    // Library width limits
    let theme: JarasInterfaceTheme
    let show: ShowController
    var samplersOnly = false
    var visibilityChanges: PassthroughSubject<Bool, Never>? = nil
    var pluginsOnly = false
    var body: some View {
        let _ = { show.catalogBuilds += 1 }()
        LibraryColumns(theme: theme, folders: StatefulControl(role: "folders", revision: 0),
                       entries: StatefulControl(role: "entries", revision: 0))
    }
}

private struct LibraryPaneFixture: View {
    let show: ShowController
    let preparation: DesktopPanelPreparation
    private let scroll = SidebarScrollController()
    var body: some View {
        NativeWorkspaceSplit(width: 0, restoreWidth: 250, minimum: 220, scrollController: scroll,
                             contentIdentity: "project", onToggle: {}, onEnd: { _ in }) {
            HStack(spacing: 0) {
                DesktopLibraryDock(theme: .dark, show: show, available: 510, preparation: preparation)
                Color.clear
            }
        } trailing: {
            Color.clear
        }
    }
}

MainActor.assumeIsolated {
    let store = WorkspaceLayoutPreferences.storage
    let widthKey = "jaras.layout.library.width"
    store.set(344.0, forKey: widthKey)
    store.set(146.0, forKey: WorkspaceLibrary.folderWidthKey)
    let show = ShowController()
    let preparation = DesktopPanelPreparation()
    let visibility = WorkspacePreference(wrappedValue: false, "jaras.layout.library.open", store: store)
    let root = NSHostingView(rootView: LibraryPaneFixture(show: show, preparation: preparation))
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = root
    settle(root)
    precondition(show.catalogBuilds == 0)
    let splitUpdates = WorkspaceRootUpdateProbe.count
    preparation.session = show.projectSessionID
    settle(root)
    settle(root)
    precondition(WorkspaceRootUpdateProbe.count == splitUpdates, "Warming the dock must preserve the timeline hosting root")
    let warmed = descendants(WorkspaceControl.self, in: root).first { $0.role == "entries" }!
    let hidden = descendants(RetainedWorkspacePaneView.self, in: root).first!
    precondition(hidden.frame.width == 0 && warmed.isHiddenOrHasHiddenAncestor,
                 "The first Library mount must complete before it takes space or becomes visible (width: \(hidden.frame.width), hidden: \(warmed.isHiddenOrHasHiddenAncestor))")
    let warmBuilds = show.catalogBuilds
    visibility.wrappedValue = true
    precondition(!store.bool(forKey: "jaras.layout.library.open"), "The toggle must update the pane before persisting the preference")
    settle(root)
    precondition(descendants(WorkspaceControl.self, in: root).contains { $0 === warmed })
    precondition(show.catalogBuilds == warmBuilds, "The first Library click must reuse the warmed catalog")
    print("LIBRARY_FIRST_OPEN_REUSES_HIDDEN_MOUNT_OK")
    let handles = descendants(MixerDividerView.self, in: hidden).sorted { $0.convert(.zero as CGPoint, to: nil).x < $1.convert(.zero as CGPoint, to: nil).x }
    let entry = descendants(WorkspaceControl.self, in: root).first { $0.role == "entries" }!
    precondition(handles.count == 2 && window.makeFirstResponder(entry))
    for (handle, key, initial, delta) in [(handles[1], widthKey, 344.0, 100.0), (handles[0], WorkspaceLibrary.folderWidthKey, 146.0, 55.0)] {
        let initialPosition = handle.convert(CGPoint(x: 3, y: 30), to: nil)
        let builds = show.catalogBuilds
        func event(_ kind: NSEvent.EventType, _ dx: CGFloat) -> NSEvent {
            NSEvent.mouseEvent(with: kind, location: CGPoint(x: initialPosition.x + dx, y: initialPosition.y),
                               modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
        }
        handle.mouseDown(with: event(.leftMouseDown, 0))
        for point in 1...200 { handle.mouseDragged(with: event(.leftMouseDragged, delta * Double(point) / 200)) }
        settle(root)
        precondition(store.double(forKey: key) == initial, "mouse movement must not write width preferences")
        precondition(show.catalogBuilds == builds, "dragging a divider must not rebuild the catalog")
        handle.mouseUp(with: event(.leftMouseUp, delta))
        settle(root)
        precondition(abs(store.double(forKey: key) - initial - delta) < 0.1)
        precondition(abs(handle.convert(CGPoint(x: 3, y: 30), to: nil).x - initialPosition.x - delta) < 0.1)
        precondition(window.firstResponder === entry, "the details editor must retain keyboard focus")
    }
    print("LIBRARY_BOTH_DIVIDERS_APPLY_FINAL_WIDTH_ONLY_PRESERVE_EDITOR_AND_CATALOG_OK")
    let pane = descendants(RetainedWorkspacePaneView.self, in: root).first!
    let width = pane.frame.width
    let builds = show.catalogBuilds
    visibility.wrappedValue = false
    settle(root)
    precondition(entry.isHiddenOrHasHiddenAncestor && pane.frame.width == 0)
    precondition(window.firstResponder !== entry, "a closed library must release keyboard focus")
    visibility.wrappedValue = true
    settle(root)
    precondition(!entry.isHiddenOrHasHiddenAncestor && pane.frame.width == width)
    precondition(descendants(WorkspaceControl.self, in: root).contains { $0 === entry })
    precondition(show.catalogBuilds == builds, "reopening the library must reuse its catalog view")
    print("LIBRARY_REOPEN_RETAINS_CONTROLS_AND_RESTORES_WIDTH_OK")
    WorkspacePreferenceWrites.flushForTermination()
    precondition(store.bool(forKey: "jaras.layout.library.open"))
    window.close()
}
