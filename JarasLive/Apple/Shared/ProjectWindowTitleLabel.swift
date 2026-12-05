#if os(macOS)
import AppKit

/// Informational title. Hover belongs to the label, while a drag still moves the window.
final class ProjectWindowTitleLabel: NSTextField {
    override var mouseDownCanMoveWindow: Bool { true }
    func place(in window: NSWindow, versionWidth: CGFloat) {
        guard let close = window.standardWindowButton(.closeButton), let bar = close.superview else { return }
        if superview !== bar { removeFromSuperview(); bar.addSubview(self) }
        let centre = bar.convert(NSPoint(x: window.frame.width / 2, y: 0), from: nil).x
        let buttonsEnd = window.standardWindowButton(.zoomButton).map { bar.convert($0.bounds, from: $0).maxX } ?? 80
        let maxWidth = 2 * max(0, min(centre - buttonsEnd - 8, bar.bounds.maxX - versionWidth - centre - 8))
        let width = min(ceil(intrinsicContentSize.width) + 8, maxWidth)
        let rect = NSRect(x: floor(centre - width / 2), y: floor(close.frame.midY - 11), width: width, height: 22)
        if frame != rect { frame = rect }
    }
}
#endif
