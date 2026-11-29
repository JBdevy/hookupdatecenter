@MainActor final class EQInputTestPanel: NSPanel {
    override var isKeyWindow: Bool { true }
}

@MainActor func runEQInputTests() {
    let app = NSApplication.shared
    let window = EQInputTestPanel(contentRect: NSRect(x: 0, y: 0, width: 340, height: 240),
                                  styleMask: [.titled], backing: .buffered, defer: false)
    let other = NSPanel(contentRect: window.frame, styleMask: [.titled], backing: .buffered, defer: false)
    var bands = [EQBand(frequency: sqrt(20 * 20000))]
    var insertions: [(CGPoint, CGSize)] = []
    let hosted = NSHostingView(rootView: Color.clear
        .frame(width: 300, height: 200)
        .background(EQGraphInput(bands: bands, addBand: { insertions.append(($0, $1)) },
            removeSelectedBand: { bands.removeLast(); return true }, adjust: { _, _ in }))
        .padding(20))
    window.contentView = hosted
    hosted.layoutSubtreeIfNeeded()
    func findInput(in view: NSView) -> EQGraphInputView? {
        (view as? EQGraphInputView) ?? view.subviews.lazy.compactMap { findInput(in: $0) }.first
    }
    guard let input = findInput(in: hosted) else { fatalError("Missing AppKit input in the SwiftUI graph") }
    precondition(input.bounds.size == CGSize(width: 300, height: 200))
    var eventNumber = 0
    func send(_ type: NSEvent.EventType, _ point: CGPoint, _ clicks: Int, modifiers: NSEvent.ModifierFlags = [], target: NSWindow? = nil) {
        eventNumber += 1
        let event = NSEvent.mouseEvent(with: type, location: input.convert(point, to: nil), modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: (target ?? window).windowNumber,
            context: nil, eventNumber: eventNumber, clickCount: clicks, pressure: type == .leftMouseUp ? 0 : 1)!
        app.sendEvent(event)
    }
    func click(_ point: CGPoint, _ count: Int, modifiers: NSEvent.ModifierFlags = [], target: NSWindow? = nil) {
        send(.leftMouseDown, point, count, modifiers: modifiers, target: target)
        send(.leftMouseUp, point, count, modifiers: modifiers, target: target)
    }
    func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.03)) }
    let empty = CGPoint(x: 50, y: 40)
    click(empty, 1)
    click(empty, 2, modifiers: [.control])
    click(empty, 2, target: other)
    click(CGPoint(x: 5, y: -10), 2)
    click(CGPoint(x: 150, y: 100), 2)
    send(.rightMouseDown, empty, 2); send(.rightMouseUp, empty, 2)
    send(.leftMouseDown, empty, 2); send(.leftMouseDragged, CGPoint(x: 85, y: 34), 2); send(.leftMouseUp, empty, 2)
    settle()
    precondition(insertions.isEmpty, "Only a stationary double left click on the empty graph inserts")
    click(empty, 2)
    let below = CGPoint(x: 210, y: 150)
    click(below, 2)
    precondition(insertions.isEmpty, "Band changes are deferred until AppKit dispatch finishes")
    settle()
    precondition(insertions.map { $0.0 } == [empty, below] && insertions.allSatisfy { $0.1 == CGSize(width: 300, height: 200) })
    let delete = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
        windowNumber: window.windowNumber, context: nil, characters: "\u{7f}", charactersIgnoringModifiers: "\u{7f}",
        isARepeat: false, keyCode: 51)!
    app.sendEvent(delete)
    precondition(bands.isEmpty, "Delete still reaches the EQ in the same window")
    print("EQ_GRAPH_APPKIT_WINDOW_EVENTS_PASS")
}
MainActor.assumeIsolated { runEQInputTests() }
