import SwiftUI

/// Retains the original item geometry throughout a touch gesture. A drag that
/// comes back to its origin is still a drag and can never reposition the cursor.
struct TimelineItemTouchGesture {
    enum Action: Equatable { case move, resize(left: Bool), fade(left: Bool) }
    let item: GridSelectionItem
    let start: CGPoint
    let action: Action
    private(set) var hasDragged = false
    init(item: GridSelectionItem, start: CGPoint, fadeSide: Bool? = nil) {
        self.item = item; self.start = start
        if let side = fadeSide ?? item.fadeSide(at: start) { action = .fade(left: side) }
        else if let side = item.resizeSide(at: start) { action = .resize(left: side) }
        else { action = .move }
    }
    mutating func advance(_ translation: CGSize) {
        if hypot(translation.width, translation.height) >= 3 { hasDragged = true }
    }
    var shouldSeek: Bool {
        guard !hasDragged else { return false }
        if case .fade = action { return false }
        return true
    }
    func fadeValue(translation: CGSize) -> Double? {
        guard case let .fade(left) = action else { return nil }
        return item.draggingFade(left: left, delta: translation.width)
    }
}

/// Draw the same envelope as the Mac, including the shade, triangles and curve handles.
struct TimelineTouchFadeCurves: View {
    let item: GridSelectionItem
    var body: some View {
        Canvas { context, size in
            let visible = item.fadeDrawingRects(in: CGRect(origin: .zero, size: size))
            context.withCGContext { item.drawFadeControls(in: $0, visibleRects: visible) }
        }.allowsHitTesting(false)
    }
}

#if os(iOS)
enum TimelineFadeParameter: CaseIterable {
    case duration, curvature, sCurve

    func value(in item: GridSelectionItem, left: Bool) -> Double {
        switch self {
        case .duration: return left ? item.fadeIn : item.fadeOut
        case .curvature: return item.curve(left).curvature
        case .sCurve: return item.curve(left).sCurve
        }
    }

    func apply(_ value: Double, to item: inout GridSelectionItem, left: Bool) {
        switch self {
        case .duration: if left { item.fadeIn = value } else { item.fadeOut = value }
        case .curvature: if left { item.fadeInCurve = value } else { item.fadeOutCurve = value }
        case .sCurve: if left { item.fadeInSCurve = value } else { item.fadeOutSCurve = value }
        }
    }

    func name(left: Bool) -> String {
        switch self {
        case .duration: return left ? "Fade in" : "Fade out"
        case .curvature: return left ? "Fade in curvature" : "Fade out curvature"
        case .sCurve: return left ? "Fade in S-curve" : "Fade out S-curve"
        }
    }
}

struct TimelineTouchFadeControls: View {
    let item: GridSelectionItem
    let interactionID: UUID
    var editable = true
    let change: (Bool, TimelineFadeParameter, Double, Bool) -> Void
    private struct Edit {
        let original: GridSelectionItem
        let left: Bool
        let parameter: TimelineFadeParameter
        var value: Double
    }
    @State private var edit: Edit?

    private var displayed: GridSelectionItem {
        var result = item
        if let edit { edit.parameter.apply(edit.value, to: &result, left: edit.left) }
        return result
    }

    var body: some View {
        GeometryReader { frame in
            let current = displayed
            let viewport = CGRect(origin: .zero, size: frame.size)
            ZStack(alignment: .topLeading) {
                TimelineTouchFadeCurves(item: current)
                if editable {
                    ForEach([false, true], id: \.self) { left in
                        ForEach(TimelineFadeParameter.allCases, id: \.self) { parameter in
                            if let target = touchTarget(current, left: left, parameter: parameter, viewport: viewport) {
                                IpadItemResizeHandle(left: left, interactionID: interactionID, showsGrip: false,
                                    accessibilityName: parameter.name(left: left), doubleTap: {
                                        change(left, parameter, parameter == .sCurve ? 1 : 0, true)
                                    }, changed: { delta, finished, cancelled in
                                        drag(left: left, parameter: parameter, delta: delta, finished: finished, cancelled: cancelled)
                                    })
                                    .frame(width: target.width, height: target.height)
                                    .offset(x: target.minX, y: target.minY)
                            }
                        }
                    }
                }
            }
        }
    }

    private func touchTarget(_ current: GridSelectionItem, left: Bool, parameter: TimelineFadeParameter,
                             viewport: CGRect) -> CGRect? {
        let handle = parameter == .duration ? current.fadeHandleRect(left) : current.fadeShapeHandle(left, sCurve: parameter == .sCurve)
        guard let handle else { return nil }
        let body = CGRect(x: current.rect.minX, y: current.fadeTop, width: current.rect.width,
                          height: current.rect.maxY - current.fadeTop)
        // Larger touch targets stay inside the item and below its header.
        let hit = handle.insetBy(dx: -6, dy: -5).intersection(body).intersection(viewport)
        guard !hit.isNull, !hit.isEmpty else { return nil }
        return hit
    }

    private func drag(left: Bool, parameter: TimelineFadeParameter, delta: Double, finished: Bool, cancelled: Bool) {
        let original = edit?.original ?? item
        if cancelled {
            if edit != nil { change(left, parameter, parameter.value(in: original, left: left), false) }
            edit = nil
            return
        }
        let value = parameter == .duration
            ? original.draggingFade(left: left, delta: delta)
            : original.draggingFadeShape(left: left, sCurve: parameter == .sCurve, delta: delta)
        edit = finished ? nil : Edit(original: original, left: left, parameter: parameter, value: value)
        change(left, parameter, value, finished)
    }
}
#endif
