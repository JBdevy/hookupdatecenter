#if os(macOS)
import AppKit
#endif
import SwiftUI

/// SwiftUI must own the transform as well as the layout proposal. Scaling a
/// hosting view's AppKit bounds alone leaves SwiftUI's hit regions unscaled.
struct InterfaceScaleLayout<Content: View>: View {
    let factor: CGFloat
    let content: Content
    var body: some View {
        GeometryReader { viewport in
            let logicalSize = CGSize(width: viewport.size.width / factor, height: viewport.size.height / factor)
            content
                .frame(width: logicalSize.width, height: logicalSize.height, alignment: .topLeading)
                .scaleEffect(factor, anchor: .topLeading)
                // Position the logical frame explicitly. The transform changes drawing
                // and hit testing, while SwiftUI still lays out the unscaled frame.
                .position(x: logicalSize.width / 2, y: logicalSize.height / 2)
        }
    }
}

extension View {
    #if os(macOS)
    // Desktop layout uses the system scale. A geometry reader and an identity
    // transform here would re-propose the entire workspace on a panel resize.
    func interfaceScaled() -> some View { frame(maxWidth: .infinity, maxHeight: .infinity) }
    func interfaceScaledFrame(width: CGFloat, height: CGFloat) -> some View {
        frame(width: width, height: height)
    }
    #endif
}

#if os(macOS)
/// Only panel sizing belongs to AppKit. Keep content views, responder chains,
/// gesture coordinates and the window chrome in their normal coordinate space.
@MainActor final class InterfaceScaling {
    static let shared = InterfaceScaling()
    private let windows = NSMapTable<NSWindow, ScaledWindow>(keyOptions: .weakMemory, valueOptions: .strongMemory)
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    var factor: CGFloat { CGFloat(InterfaceScale.factor(defaults.object(forKey: InterfaceScale.key) as? Double ?? 1)) }
    func register(_ window: NSWindow, preserveFrame: Bool = false) {
        if let existing = windows.object(forKey: window) { existing.apply(factor); return }
        let value = ScaledWindow(window: window, preserveFrame: preserveFrame)
        windows.setObject(value, forKey: window)
        value.apply(factor)
    }
    func refresh() {
        for entry in windows.objectEnumerator()?.allObjects as? [ScaledWindow] ?? [] { entry.apply(factor) }
    }
    @MainActor private final class ScaledWindow {
        weak var window: NSWindow?
        let preserveFrame: Bool
        let originalMinimum: NSSize
        var factor: CGFloat = 1
        init(window: NSWindow, preserveFrame: Bool) {
            self.window = window; self.preserveFrame = preserveFrame; originalMinimum = window.minSize
        }
        func apply(_ next: CGFloat) {
            guard let window, let content = window.contentView else { return }
            let previous = factor; factor = next
            guard !preserveFrame, previous != next else { return }
            let screen = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? window.frame
            let decoration = window.frame.height - content.frame.height
            window.minSize = NSSize(width: min(screen.width, originalMinimum.width * next),
                                    height: min(screen.height, originalMinimum.height * next))
            window.setContentSize(NSSize(width: min(screen.width, content.frame.width * next / previous),
                                         height: min(screen.height - decoration, content.frame.height * next / previous)))
            var frame = window.frame
            frame.origin.x = min(max(frame.minX, screen.minX), screen.maxX - frame.width)
            frame.origin.y = min(max(frame.minY, screen.minY), screen.maxY - frame.height)
            window.setFrame(frame, display: true)
        }
    }
}

struct InterfaceScaleAnchor: NSViewRepresentable {
    var preserveFrame = false
    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) { view.preserveFrame = preserveFrame; view.attach() }
    final class Anchor: NSView {
        var preserveFrame = false
        private weak var registeredWindow: NSWindow?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); attach() }
        func attach() {
            guard let window, registeredWindow !== window else { return }
            registeredWindow = window
            DispatchQueue.main.async { [weak window, weak self] in
                guard let self, let window, self.window === window else { return }
                InterfaceScaling.shared.register(window, preserveFrame: self.preserveFrame)
            }
        }
    }
}
#elseif os(iOS)
enum IpadNativeInterfaceScale {
    static let key = "jaras.ipad.native.interfaceScalePercent"
    static let percentages = [100, 90]
    static let coordinateSpace = "catlive.ipad.nativeWorkspace"

    static func normalized(_ percent: Int) -> Int {
        percentages.contains(percent) ? percent : percentages[0]
    }
}

private struct IpadWorkspaceCoordinateSpaceKey: EnvironmentKey {
    static let defaultValue: CoordinateSpace = .global
}

extension EnvironmentValues {
    var ipadWorkspaceCoordinateSpace: CoordinateSpace {
        get { self[IpadWorkspaceCoordinateSpaceKey.self] }
        set { self[IpadWorkspaceCoordinateSpaceKey.self] = newValue }
    }
}

struct IpadNativeInterfaceScaling: ViewModifier {
    @AppStorage(IpadNativeInterfaceScale.key) private var percent = 100

    func body(content: Content) -> some View {
        InterfaceScaleLayout(factor: CGFloat(IpadNativeInterfaceScale.normalized(percent)) / 100,
            content: content
                .coordinateSpace(name: IpadNativeInterfaceScale.coordinateSpace)
                .environment(\.ipadWorkspaceCoordinateSpace, .named(IpadNativeInterfaceScale.coordinateSpace)))
    }
}
#endif
