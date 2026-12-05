import AppKit

enum JarasLocalization {
    static func string(_ key: String) -> String { key }
}

// Exercise the real AppKit button routing. ProjectCloseTests separately checks
// which project operations each response performs.
@main @MainActor private final class ProjectSavePanelTests: NSObject, NSApplicationDelegate {
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400),
                                  styleMask: .titled, backing: .buffered, defer: false)
    private let choices = ["Save", "Close without saving", "Cancel"]
    private var index = 0

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let test = ProjectSavePanelTests()
        app.delegate = test
        withExtendedLifetime(test) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        DispatchQueue.main.async { self.checkNextButton() }
    }

    private func checkNextButton() {
        guard index < choices.count else {
            print("PROJECT_SAVE_PANEL_BUTTONS_OK")
            exit(0)
        }
        let expected = index
        let alert = ProjectSaveAlert()
        alert.messageText = "Test"
        let buttons = choices.map { alert.addButton(withTitle: $0) }
        alert.present(for: window) { response in
            precondition(self.index == expected)
            precondition(response.rawValue == NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + expected)
            self.index += 1
            DispatchQueue.main.async { self.checkNextButton() }
        }
        let button = buttons[expected]
        DispatchQueue.main.async {
            guard let sheet = self.window.attachedSheet, button.window === sheet, sheet.isVisible else {
                fatalError("The save buttons must belong to the active document sheet")
            }
            let center = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = NSEvent.mouseEvent(with: type, location: center, modifierFlags: [],
                                               timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: sheet.windowNumber, context: nil, eventNumber: 1,
                                               clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)!
                NSApp.postEvent(event, atStart: false)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            precondition(self.index > expected, "The sheet did not respond to a click")
        }
    }
}
