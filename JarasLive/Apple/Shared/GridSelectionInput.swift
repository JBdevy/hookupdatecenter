import Combine
import SwiftUI
import CoreText

enum TrackMixerButtonAppearance {
    static let radius: CGFloat = 3
    static let normal = Color(red: 65.0 / 255, green: 65.0 / 255, blue: 65.0 / 255)
    static let trackControl = Color(hex: 0x141414)
    static func rowSurface(_ theme: JarasInterfaceTheme) -> Color { Color(hex: theme == .dark ? 0x202020 : 0x343434) }
    static let muted = Color.red
    static func fxText(hasEffects: Bool, bypassed: Bool) -> Color {
        if !hasEffects { return .white }
        return bypassed ? .red : Color(red: 105.0 / 255, green: 237.0 / 255, blue: 145.0 / 255)
    }
    static func path(in rect: CGRect) -> CGPath {
        CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }
}

#if CATLIVE_RENDER_DIAGNOSTICS
/// Compiled only for controlled component-cost experiments. Release builds
/// contain no command-line bypass and always render every component.
enum TimelineRenderDiagnosticBypass {
    private static let components: Set<String> = {
        let prefix = "--catlive-render-bypass="
        let value = ProcessInfo.processInfo.arguments.first { $0.hasPrefix(prefix) }
        return Set((value.map { String($0.dropFirst(prefix.count)) } ?? "").split(separator: ",").map(String.init))
    }()
    static func contains(_ component: String) -> Bool { components.contains("all") || components.contains(component) }
}
#endif

@MainActor final class TimelineAreaSelection: ObservableObject {
    struct Range: Equatable { let song: UUID; let start: Double; let end: Double }
    static let shared = TimelineAreaSelection()
    @Published private(set) var range: Range?
    func update(song: UUID, from: Double, to: Double) {
        guard from.isFinite, to.isFinite else { return }
        let start = max(0, min(from, to)), end = max(0, max(from, to))
        let next = end > start ? Range(song: song, start: start, end: end) : nil
        if range != next { range = next }
    }
    func clear() { if range != nil { range = nil } }
}

// Coordinates use the same top-down item body on the desktop and touch timeline.
struct ElasticOverlayGeometry {
    let rect: CGRect
    let points: [ElasticPoint]
    let referenceRate: Double
    var top: CGFloat { rect.minY + min(GridSelectionItem.headerHeight, rect.height * 0.52) }
    func x(_ index: Int) -> CGFloat { rect.minX + points[index].position * rect.width }
    func rate(_ index: Int, right: Bool) -> Double {
        let speed = points.speedForElasticSpan(right ? index + 1 : index, referenceRate: referenceRate)
        return right ? speed.start : speed.end
    }
    func y(_ value: Double) -> CGFloat {
        (top + rect.maxY) / 2 + ElasticSpeed.laneOffset(rate: value, height: rect.maxY - top)
    }
    func hit(_ p: CGPoint) -> (index: Int, right: Bool?)? {
        guard p.y >= top, p.y <= rect.maxY,
              let i = points.indices.min(by: { abs(x($0) - p.x) < abs(x($1) - p.x) }) else { return nil }
        let dx = p.x - x(i), right = dx >= 0
        if abs(dx) >= 2, abs(dx) <= 12, abs(p.y - y(rate(i, right: right))) <= 8 { return (i, right) }
        return abs(dx) <= 4 ? (i, nil) : nil
    }
    func draw(in ctx: CGContext, visible: CGRect, active: Int? = nil) {
        guard !points.isEmpty else { return }
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.clip(to: visible.intersection(CGRect(x: rect.minX, y: top, width: rect.width, height: rect.maxY - top)))
        ctx.setLineWidth(1)
        for span in 0...points.count {
            let left = span == 0 ? rect.minX : x(span - 1)
            let right = span == points.count ? rect.maxX : x(span)
            guard right >= visible.minX, left <= visible.maxX else { continue }
            let speed = points.speedForElasticSpan(span, referenceRate: referenceRate)
            ctx.setStrokeColor(gray: 1, alpha: 0.7)
            ctx.move(to: CGPoint(x: left, y: y(speed.start)))
            ctx.addLine(to: CGPoint(x: right, y: y(speed.end)))
            ctx.strokePath()
        }
        for i in points.indices {
            let center = x(i)
            guard center >= visible.minX - 48, center <= visible.maxX + 48 else { continue }
            ctx.setStrokeColor(gray: 0.95, alpha: 0.85)
            ctx.move(to: CGPoint(x: center, y: top)); ctx.addLine(to: CGPoint(x: center, y: rect.maxY)); ctx.strokePath()
            for right in [false, true] {
                let value = rate(i, right: right), level = y(value), sign: CGFloat = right ? 1 : -1
                let base = center + sign * 2
                ctx.move(to: CGPoint(x: base, y: level - 5)); ctx.addLine(to: CGPoint(x: center + sign * 9, y: level))
                ctx.addLine(to: CGPoint(x: base, y: level + 5)); ctx.closePath()
                ctx.setFillColor(gray: 1, alpha: 1); ctx.setStrokeColor(gray: 0.12, alpha: 1); ctx.drawPath(using: .fillStroke)
                let neighbour = right ? (i + 1 < points.count ? x(i + 1) : rect.maxX) : (i > 0 ? x(i - 1) : rect.minX)
                guard abs(center - neighbour) >= 88 || active == i else { continue }
                let label = ElasticSpeed.label(value)
                let font = CTFontCreateUIFontForLanguage(.smallSystem, 10, nil)!
                let attrs: [NSAttributedString.Key: Any] = [.init(kCTFontAttributeName as String): font,
                    .init(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1)]
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: label, attributes: attrs))
                let w = ceil(CTLineGetTypographicBounds(line, nil, nil, nil)) + 4
                let box = CGRect(x: right ? center + 10 : center - 10 - w,
                                 y: min(rect.maxY - 14, max(top, level - 7)), width: w, height: 14)
                ctx.setFillColor(gray: 0.1, alpha: 0.84); ctx.fill(box)
                ctx.saveGState(); ctx.translateBy(x: box.minX + 2, y: box.minY + 10.5)
                ctx.scaleBy(x: 1, y: -1); ctx.textMatrix = .identity; ctx.textPosition = .zero
                CTLineDraw(line, ctx); ctx.restoreGState()
            }
        }
    }
}

struct GridSelectionItem {
    static let verticalInset: CGFloat = 1
    // Mac reference zoom chosen in the timeline (10 * 2.347981560587109).
    // Use the same screen density on desktop and native touch timelines.
    static let followingHeaderMinimumScale: CGFloat = 23.47981560587109
    // Keep the desktop thresholds in sync with ItemHeader on Windows.
    static let volumeMinimumScale: CGFloat = 1.065964770560176
    static let fxAndPanMinimumScale: CGFloat = 2.035375406750012
    static func pinsHeader(pixelsPerSecond: CGFloat) -> Bool {
        pixelsPerSecond.isFinite && pixelsPerSecond >= followingHeaderMinimumScale
    }
    #if os(macOS)
    static let headerScale: CGFloat = 1.1
    #else
    static let headerScale: CGFloat = 1.3
    #endif
    static let headerHeight: CGFloat = 17
    static let headerDividerOpacity = 0.38
    static let stackedHeaderColor: UInt32 = 0xd8c58a
    static let headerReadoutFontSize: CGFloat = 9
    #if os(macOS)
    static let headerFontSize: CGFloat = 9
    #else
    static let headerFontSize: CGFloat = headerReadoutFontSize
    #endif
    private static let readoutGap: CGFloat = 0.5
    static let bodyInset: CGFloat = headerHeight + 1
    let id: UUID
    var rect: CGRect
    var gain: Double = 1
    var phaseInverted = false
    var pan: Double = 0
    var editable = true
    var resizable = true
    var movable = true
    var contextActions = true
    var audioExportable = true
    var rateEditable = false
    var midiEditable = false
    var textEditable = false
    var teleprompterText = false
    var clickDouble: Bool? = nil
    var name: String? = nil
    var muted = false
    var hasFX = false
    var fxBypassed = false
    var duration: Double = 0
    var fadeIn: Double = 0
    var fadeOut: Double = 0
    var waveLFO: WaveLFOEnvelope?
    var waveBody: CGRect {
        CGRect(x: rect.minX, y: rect.minY + Self.bodyInset + 3, width: rect.width,
               height: max(0, rect.height - Self.bodyInset - 6))
    }
    func wavePoints(_ envelope: WaveLFOEnvelope) -> [CGPoint] {
        let body = waveBody
        guard duration > 0, body.height > 4, body.width > 4 else { return [] }
        return envelope.vertices(duration: duration).map {
            CGPoint(x: body.minX + $0.time * body.width / duration, y: body.maxY - $0.gain * body.height)
        }
    }
    func draggedWave(_ envelope: WaveLFOEnvelope, handle: Int, point: CGPoint) -> WaveLFOEnvelope {
        let body = waveBody
        var e = envelope.fitted(to: duration)
        let t = min(duration, max(0, (point.x - body.minX) * duration / max(1, body.width)))
        switch handle {
        case 1: e.attack = min(60, max(0, min(t, duration - e.hold - e.decay - e.release)))
        case 2: e.hold = min(60, max(0, min(t - e.attack, duration - e.attack - e.decay - e.release)))
        case 3:
            e.decay = min(60, max(0, min(t - e.attack - e.hold, duration - e.attack - e.hold - e.release)))
            e.sustain = min(1, max(0, (body.maxY - point.y) / max(1, body.height)))
        case 4: e.release = min(60, max(0, min(duration - t, duration - e.attack - e.hold - e.decay)))
        default: break
        }
        return e
    }
    var fadeEligible = true
    var fadeControlsEnabled = false
    var showsFadeHandles: Bool { fadeEligible && fadeControlsEnabled }
    var fadeInCurve: Double = 0
    var fadeInSCurve: Double = 1
    var fadeOutCurve: Double = 0
    var fadeOutSCurve: Double = 1
    var visibleHeader: CGRect? = nil
    var previousTitleOrigin: CGFloat? = nil
    // Track/lane identity survives row-height changes. The immutable item and
    // horizontal index are reused; only the row projection changes.
    var trackIndex: Int? = nil
    var clipIndex: Int? = nil
    var laneIndex: Int = 0
    // Component-local lanes can occupy a multiple/fraction of the track's
    // conventional lane height. Keep this immutable alongside the item ID.
    var laneHeightRatio: CGFloat = 1
    var stacked = false
    var stackedOverlap = false
    var elasticPoints: [ElasticPoint] = []
    var elasticReferenceRate = 1.0
    var elasticGeometry: ElasticOverlayGeometry {
        ElasticOverlayGeometry(rect: rect, points: elasticPoints, referenceRate: elasticReferenceRate)
    }
    struct ViewOptions: OptionSet {
        let rawValue: Int
        static let key = "jaras.timeline.itemView"
        static let volumeLine = Self(rawValue: 1)
        static let volumeKnob = Self(rawValue: 2)
        static let panKnob = Self(rawValue: 4)
        static let mute = Self(rawValue: 8)
        static let fadeout = Self(rawValue: 16)
        // FX-Item shows the FX button on every item. Without it the button
        // still shows on items with an inserted effect, after Mute (or in its
        // place when Mute is hidden).
        static let fxButton = Self(rawValue: 32)
        #if os(iOS)
        static let defaults: Self = [.volumeLine, .mute]
        #else
        static let defaults: Self = []
        #endif
        static let entries: [(String, Self)] = [
            ("L-Volume Itens", .volumeLine), ("K-Volume Itens", .volumeKnob),
            ("K-Pan Volume Itens", .panKnob), ("B-Mute Itens", .mute), ("FX-Item", .fxButton), ("Fadeout", .fadeout)
        ]
        var showsHeaderControls: Bool { !intersection([.volumeKnob, .panKnob, .mute, .fxButton]).isEmpty }
    }
    var viewOptions: ViewOptions?
    enum HeaderMode { case full, volumeAndMute, titleOnly, titleAndMute }
    var headerMode = HeaderMode.full
    var headerHidden = false
    static let selectedHeaderWhite: CGFloat = 1
    var hasSelectableMediaHeader = false
    var blackTitle = false
    var selectedBlackTitle = false
    var headerRect: CGRect { visibleHeader ?? rect }
    private var controlStart: CGFloat { headerRect.minX + 2 * Self.headerScale }
    // Pack controls in display order, using the rendered readout widths.
    private static func readoutWidth(_ text: String) -> CGFloat {
        #if os(macOS)
        return ceil(GridSelectionHeaderText.gain(text).width) + 2
        #else
        return ceil((text as NSString).size(withAttributes: [.font: UIFont.systemFont(ofSize: headerReadoutFontSize, weight: .semibold)]).width) + 2
        #endif
    }
    private func controlRect(x: CGFloat, width: CGFloat) -> CGRect? {
        guard editable, !headerHidden, x + width + 2 <= headerRect.maxX else { return nil }
        return CGRect(x: x, y: rect.minY, width: width, height: min(Self.headerHeight, rect.height))
    }
    var headerNameWidth: CGFloat? = nil
    private var preferredNameWidth: CGFloat {
        if let headerNameWidth { return headerNameWidth }
        guard let name else { return 24 }
        #if os(macOS)
        return GridSelectionHeaderText.width(name)
        #else
        return (name as NSString).size(withAttributes: [.font: UIFont.systemFont(ofSize: Self.headerFontSize, weight: .semibold)]).width
        #endif
    }
    // Reserve the complete name before revealing additional controls.
    fileprivate var minimumWidthForVolume: CGFloat {
        34 * Self.headerScale + max(24, ceil(preferredNameWidth)) + 12
    }
    private var headerDetail: Int {
        var required = minimumWidthForVolume
        guard headerRect.width >= required else { return 0 }
        if !midiEditable || hasFX { required += 20 * Self.headerScale + 1 }
        guard headerRect.width >= required else { return 1 }
        if !midiEditable { required += 15 * Self.headerScale + 1 }
        return headerRect.width >= required ? 4 : 3
    }
    var showsHeaderControls: Bool { viewOptions?.showsHeaderControls == true || (viewOptions != nil && hasFX) }
    private func requestedControl(_ lookingFor: ViewOptions) -> CGRect? {
        guard var shown = viewOptions, editable, !headerHidden else { return nil }
        if hasFX { shown.insert(.fxButton) }
        var x = controlStart
        let controls: [(ViewOptions, CGFloat)] = [(.volumeKnob, 15), (.mute, 31), (.fxButton, 31), (.panKnob, 15)]
        for (option, width) in controls where shown.contains(option) {
            let controlWidth = width * Self.headerScale
            guard x + controlWidth + 24 <= headerRect.maxX,
                  let rect = controlRect(x: x, width: controlWidth) else { continue }
            if option == lookingFor { return rect }
            x = rect.maxX + 2
        }
        return nil
    }
    var gainKnobMinimumWidth: CGFloat { 21 * Self.headerScale }
    var gainKnobRect: CGRect? {
        if viewOptions != nil { return requestedControl(.volumeKnob) }
        guard headerMode == .full || headerMode == .volumeAndMute,
              headerRect.width >= minimumWidthForVolume else { return nil }
        return controlRect(x: controlStart, width: 15 * Self.headerScale)
    }
    var muteRect: CGRect? {
        if viewOptions != nil { return requestedControl(.mute) }
        guard headerMode != .titleOnly else { return nil }
        let width = headerMode == .full ? 17 * Self.headerScale : min(17 * Self.headerScale, headerRect.width - 2 * Self.headerScale - 2)
        guard width >= 12 else { return nil }
        return controlRect(x: gainKnobRect.map { $0.maxX + 1 } ?? controlStart, width: width)
    }
    var fxRect: CGRect? {
        if viewOptions != nil { return requestedControl(.fxButton) }
        guard headerMode == .full, headerDetail >= 2, !midiEditable || hasFX, let mute = muteRect else { return nil }
        return controlRect(x: mute.maxX + 1, width: 20 * Self.headerScale)
    }
    var phaseRect: CGRect? {
        return nil
    }
    var panKnobRect: CGRect? {
        if viewOptions != nil { return requestedControl(.panKnob) }
        guard headerMode == .full, headerDetail >= 4, !midiEditable, let fx = fxRect else { return nil }
        return controlRect(x: fx.maxX + 1, width: 15 * Self.headerScale)
    }
    var panLabel: String {
        let value = pan.isFinite ? min(1, max(-1, pan)) : 0
        let percent = Int((abs(value) * 100).rounded())
        return percent == 0 ? "Center" : "\(value < 0 ? "L" : "R")-\(percent)%"
    }
    var panLabelRect: CGRect? {
        return nil
    }
    var panPosition: Double { (min(1, max(-1, pan)) + 1) / 2 }
    func draggingPan(by delta: CGFloat) -> Double { min(1, max(-1, pan - Double(delta) / 60)) }
    var gainLabel: String { gain <= 0 ? "−∞ dB" : String(format: "%+.1f dB", 20 * log10(gain)) }
    var gainLabelRect: CGRect? { gainLabelRect(text: nil) }
    func gainLabelRect(text: String?) -> CGRect? {
        return nil
    }

    var editRect: CGRect? {
        #if os(macOS)
        return nil // Text items open with a double-click, as on Windows.
        #else
        return headerMode != .titleOnly && !headerHidden && textEditable && headerRect.width >= 33 * Self.headerScale ? CGRect(x: controlStart, y: rect.minY, width: 30 * Self.headerScale, height: min(Self.headerHeight, rect.height)) : nil
        #endif
    }
    var titleInset: CGFloat { headerTitleInset(gainLabel: nil) }
    func headerTitleInset(gainLabel: String?) -> CGFloat {
        if headerMode == .full && editable && muteRect == nil { return headerRect.width }
        let controls = [gainKnobRect, muteRect, fxRect, panKnobRect, editRect]
        guard let rightEdge = controls.compactMap({ $0?.maxX }).max() else { return 2 }
        return rightEdge - headerRect.minX + 1
    }

    func visibleLeftHeader(in viewport: CGRect, titleWidth: CGFloat, gainLabel: String? = nil, pinned: Bool = true) -> Self {
        var item = self
        item.headerNameWidth = titleWidth
        let titleSpan = max(24, ceil(titleWidth)) + 12 * Self.headerScale
        let clipped = viewport.minX - (rect.minX + 6)
        let rightEdge = min(rect.maxX, viewport.maxX)
        let travel = viewport.width
        let reveal = headerMode == .titleOnly && !showsHeaderControls && clipped > 0 && rightEdge - viewport.minX >= titleSpan && rect.width >= 2 * titleSpan
        // A label starts crossing the left edge at the same moment its
        // successor starts crossing the right edge.
        let phase = reveal ? clipped.truncatingRemainder(dividingBy: travel) : 0
        let left = reveal ? viewport.maxX - phase : pinned ? max(rect.minX, viewport.minX) : rect.minX
        item.previousTitleOrigin = reveal ? (clipped < travel ? rect.minX : left - travel) : nil
        let right = reveal ? rect.maxX : pinned ? rightEdge : rect.maxX
        let visibleWidth = max(0, right - left)
        // Measure the packed header at a local origin. Subtracting large,
        // scrolling document coordinates introduced fractional-width jitter.
        item.visibleHeader = CGRect(x: 0, y: rect.minY, width: visibleWidth, height: min(Self.headerHeight, rect.height))
        let packedWidth = item.headerTitleInset(gainLabel: gainLabel) + max(24, titleWidth) + 12 * Self.headerScale
        let width = reveal ? packedWidth : min(visibleWidth, packedWidth)
        item.visibleHeader = CGRect(x: left, y: rect.minY, width: width, height: min(Self.headerHeight, rect.height))
        return item
    }
    var fadeTop: CGFloat { min(rect.maxY, rect.minY + Self.bodyInset) }
    func fadeHandleRect(_ left: Bool) -> CGRect? {
        guard editable, showsFadeHandles, duration > 0, rect.width >= 20, rect.maxY - fadeTop >= 7 else { return nil }
        let amount = min(duration, max(0, left ? fadeIn : fadeOut)) / duration
        let x = left ? rect.minX + amount * rect.width : rect.maxX - amount * rect.width
        return CGRect(x: min(rect.maxX - 7, max(rect.minX, x - 3.5)), y: fadeTop, width: 7, height: 7)
    }
    /// Exact geometry for the two curves and grips, kept separately from
    /// header text/controls. A zero-length fade paints only its seven-point grip.
    func fadeDrawingRects(in viewport: CGRect) -> [CGRect?] {
        guard editable, showsFadeHandles, duration > 0 else { return [] }
        // A shape handle extends three points beyond its curve.
        let visible = viewport.insetBy(dx: -4, dy: -4)
        var result: [CGRect?] = []
        result.reserveCapacity(4)
        for left in [true, false] {
            let amount = min(duration, max(0, left ? fadeIn : fadeOut))
            var curve: CGRect?
            if amount > 0, rect.maxY - 2 > fadeTop {
                let width = rect.width * amount / duration
                let bounds = CGRect(x: left ? rect.minX : rect.maxX - width, y: fadeTop,
                    width: width, height: rect.maxY - 2 - fadeTop)
                if bounds.intersects(visible) { curve = bounds }
            }
            result.append(curve)
            let grip = fadeHandleRect(left)
            result.append(grip.flatMap { $0.intersects(visible) ? $0 : nil })
        }
        return result
    }

    func drawFadeControls(in context: CGContext, visibleRects: [CGRect?]) {
        guard visibleRects.count == 4, visibleRects.contains(where: { $0 != nil }) else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: rect)
        context.setLineWidth(1)
        for left in [true, false] {
            let index = left ? 0 : 2
            if let bounds = visibleRects[index] {
                let shape = curve(left)
                let path = CGMutablePath()
                let steps = min(128, max(16, Int(ceil(min(bounds.width, 128)))))
                for step in 0...steps {
                    let t = CGFloat(step) / CGFloat(steps)
                    let point = CGPoint(x: bounds.minX + t * bounds.width,
                        y: bounds.maxY - shape.value(at: left ? t : 1 - t) * bounds.height)
                    if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
                context.addPath(path)
                context.addLine(to: CGPoint(x: bounds.maxX, y: bounds.minY))
                context.addLine(to: CGPoint(x: bounds.minX, y: bounds.minY))
                context.closePath()
                context.setFillColor(gray: 0, alpha: 0.25)
                context.fillPath()
                context.addPath(path)
                context.setStrokeColor(gray: 1, alpha: 0.95)
                context.strokePath()
                for sCurve in [false, true] {
                    guard let handle = fadeShapeHandle(left, sCurve: sCurve) else { continue }
                    context.setFillColor(gray: 0, alpha: 0.8)
                    context.fillEllipse(in: handle)
                    context.strokeEllipse(in: handle)
                }
            }
            if let handle = visibleRects[index + 1] {
                let edge = left ? handle.minX : handle.maxX
                context.move(to: CGPoint(x: edge, y: handle.minY))
                context.addLine(to: CGPoint(x: left ? handle.maxX : handle.minX, y: handle.minY))
                context.addLine(to: CGPoint(x: edge, y: handle.maxY))
                context.closePath()
                context.setFillColor(gray: 1, alpha: 0.85)
                context.fillPath()
            }
        }
    }

    func fadeSide(at point: CGPoint) -> Bool? {
        let left = fadeHandleRect(true)?.insetBy(dx: -2, dy: -2).intersection(CGRect(x: rect.minX, y: fadeTop, width: rect.width, height: rect.maxY - fadeTop)).contains(point) == true
        let right = fadeHandleRect(false)?.insetBy(dx: -2, dy: -2).intersection(CGRect(x: rect.minX, y: fadeTop, width: rect.width, height: rect.maxY - fadeTop)).contains(point) == true
        if left && right { return abs(point.x - (fadeHandleRect(true)?.midX ?? rect.minX)) <= abs(point.x - (fadeHandleRect(false)?.midX ?? rect.maxX)) }
        return left ? true : right ? false : nil
    }
    func draggingFade(left: Bool, delta: CGFloat) -> Double {
        min(duration, max(0, (left ? fadeIn : fadeOut) + Double(delta) * (left ? 1 : -1) * duration / max(1, rect.width)))
    }
    func curve(_ left: Bool) -> ItemFadeCurve {
        ItemFadeCurve(curvature: left ? fadeInCurve : fadeOutCurve, sCurve: left ? fadeInSCurve : fadeOutSCurve)
    }
    func fadeShapeHandle(_ left: Bool, sCurve: Bool) -> CGRect? {
        let amount = min(duration, max(0, left ? fadeIn : fadeOut))
        let width = rect.width * amount / max(0.000001, duration)
        let height = rect.maxY - 2 - fadeTop
        guard editable, showsFadeHandles, width >= 26, height >= 24 else { return nil }
        let level = sCurve ? 0.25 : 0.75
        let x = curve(left).position(at: level) * width
        return CGRect(x: (left ? rect.minX + x : rect.maxX - x) - 3,
                      y: fadeTop + (1 - level) * height - 3, width: 6, height: 6)
    }
    func fadeShape(at point: CGPoint) -> (left: Bool, sCurve: Bool)? {
        for left in [true, false] { for sCurve in [false, true] {
            if fadeShapeHandle(left, sCurve: sCurve)?.insetBy(dx: -3, dy: -3).contains(point) == true { return (left, sCurve) }
        } }
        return nil
    }
    func draggingFadeShape(left: Bool, sCurve: Bool, delta: CGFloat) -> Double {
        let width = rect.width * min(duration, max(0, left ? fadeIn : fadeOut)) / max(0.000001, duration)
        let old = sCurve ? curve(left).sCurve : curve(left).curvature
        return min(1, max(-1, old + Double(delta) * (left ? 1 : -1) * 2 / max(26, width)))
    }
    func resizeSide(at point: CGPoint) -> Bool? {
        guard resizable, point.y >= rect.minY, point.y < rect.maxY else { return nil }
        let tolerance = min(10, max(2, rect.width / 2))
        let left = abs(point.x - rect.minX), right = abs(point.x - rect.maxX)
        guard min(left, right) <= tolerance else { return nil }
        return left <= right
    }
    var gainPosition: Double { max(0, min(1, (20 * log10(max(0.000001, gain)) + 60) / (AudioClip.maximumGainDecibels + 60))) }
    var gainLineBody: CGRect {
        let bottom = min(3, rect.height / 4)
        let top = min(Self.bodyInset + 3, max(0, rect.height - bottom - 8))
        return CGRect(x: rect.minX, y: rect.minY + top, width: rect.width, height: max(0, rect.height - top - bottom))
    }
    var gainLine: CGRect? {
        let body = gainLineBody
        guard editable, viewOptions?.contains(.volumeLine) == true, body.width > 0, body.height >= 1 else { return nil }
        let db = min(AudioClip.maximumGainDecibels, max(-60, 20 * log10(max(0.001, gain))))
        let fraction = 0.5 + db / (db >= 0 ? 2 * AudioClip.maximumGainDecibels : 120)
        let y = body.maxY - fraction * body.height
        return CGRect(x: body.minX, y: min(rect.maxY - 1, max(rect.minY, y - 0.5)), width: body.width, height: 1)
    }
    // Horizontal ranges relative to the item's start. Nil means fully exposed.
    var exposedGainRanges: [Range<CGFloat>]? = nil

    static func gainVisibility(_ items: [Self], selected: Set<UUID>) -> [UUID: [Range<CGFloat>]] {
        struct Edge { let x: CGFloat; let index: Int; let begins: Bool }
        var result: [UUID: [Range<CGFloat>]] = [:]
        // All clips in a stacked lane share its top. Independent lanes have distinct origins.
        for row in Dictionary(grouping: items.indices, by: { items[$0].rect.minY }).values where row.count > 1 {
            let edges = row.flatMap { index -> [Edge] in
                let r = items[index].rect
                guard r.width > 0 else { return [] }
                return [Edge(x: r.minX, index: index, begins: true), Edge(x: r.maxX, index: index, begins: false)]
            }.sorted { $0.x < $1.x }
            for index in row { result[items[index].id] = [] }
            var active = Set<Int>()
            var i = 0
            while i < edges.count {
                let x = edges[i].x
                while i < edges.count && edges[i].x == x {
                    let edge = edges[i]
                    if edge.begins { active.insert(edge.index) } else { active.remove(edge.index) }
                    i += 1
                }
                guard i < edges.count, !active.isEmpty else { continue }
                let winner = active.max { a, b in
                    let first = items[a], second = items[b]
                    if selected.contains(first.id) != selected.contains(second.id) { return selected.contains(second.id) }
                    return (first.clipIndex ?? a) < (second.clipIndex ?? b)
                }!
                let item = items[winner]
                let range = (x - item.rect.minX)..<(edges[i].x - item.rect.minX)
                if let last = result[item.id]?.last, last.upperBound == range.lowerBound {
                    let end = result[item.id]!.count - 1
                    result[item.id]![end] = last.lowerBound..<range.upperBound
                } else { result[item.id, default: []].append(range) }
            }
            for index in row {
                let item = items[index]
                if result[item.id] == [0..<item.rect.width] { result.removeValue(forKey: item.id) }
            }
        }
        return result
    }
    func drawGainLine(in context: CGContext, color: CGColor) {
        guard let line = gainLine, exposedGainRanges?.isEmpty != true else { return }
        context.saveGState()
        defer { context.restoreGState() }
        if let exposedGainRanges {
            context.clip(to: exposedGainRanges.map {
                CGRect(x: rect.minX + $0.lowerBound, y: rect.minY, width: $0.upperBound - $0.lowerBound, height: rect.height)
            })
        }
        let shade = CGRect(x: line.minX, y: line.maxY, width: line.width,
                           height: max(0, rect.maxY - line.maxY))
        context.setFillColor(color)
        if shade.height > 0 {
            context.saveGState()
            context.setAlpha(0.18)
            context.fill(shade)
            context.restoreGState()
        }
        context.fill(line)
    }
    func gainLineContains(_ point: CGPoint) -> Bool {
        guard let line = gainLine, resizeSide(at: point) == nil,
              exposedGainRanges?.contains(where: { $0.contains(point.x - rect.minX) }) != false else { return false }
        return line.insetBy(dx: 0, dy: -4).contains(point)
    }
    func draggingGain(by delta: CGFloat, line: Bool = false) -> Double {
        if line, let gainLine {
            let fraction = min(1, max(0, (gainLineBody.maxY - gainLine.midY - delta) / max(1, gainLineBody.height)))
            let db = (fraction - 0.5) * (fraction >= 0.5 ? 2 * AudioClip.maximumGainDecibels : 120)
            return fraction == 0 ? 0 : pow(10, db / 20)
        }
        let position = max(0, min(1, gainPosition - Double(delta) / 120))
        return position == 0 ? 0 : pow(10, (position * (AudioClip.maximumGainDecibels + 60) - 60) / 20)
    }
}

struct TimelineItemControlLocks: Equatable {
    var volume = false
    var pan = false
    var mute = false
}

/// Immutable item metadata and spatial index. Horizontal time coordinates are
/// projected only for viewport/hit-test candidates, so zoom never rebuilds the
/// index or allocates one new item record for every clip in the project.
final class GridSelectionLayout {
    let items: [GridSelectionItem]
    let hasElasticPoints: Bool
    let timeCoordinates: Bool
    private let ids: [UUID: Int]
    private struct RowIdentity: Hashable {
        let y: CGFloat
        let height: CGFloat
        let track: Int?
        let lane: Int
        let ratio: CGFloat
    }
    private struct Row {
        let minY: CGFloat
        let maxY: CGFloat
        let indices: [Int]
        let starts: [CGFloat]
        let maximumEnds: [CGFloat]
    }
    private let rows: [Row]
    private let rowMaximumEnds: [CGFloat]
    private struct RowProjection {
        let offsets: [CGFloat]
        let laneHeights: [CGFloat]
        let top: CGFloat
        func rectangle(_ item: GridSelectionItem) -> CGRect {
            guard let track = item.trackIndex, offsets.indices.contains(track), laneHeights.indices.contains(track) else { return item.rect }
            var rect = item.rect
            let height = laneHeights[track] * item.laneHeightRatio
            rect.origin.y = top + offsets[track] + CGFloat(item.laneIndex) * height + GridSelectionItem.verticalInset
            rect.size.height = max(0, height - 2 * GridSelectionItem.verticalInset)
            return rect
        }
    }
    private let rowProjection: RowProjection?

    init(items: [GridSelectionItem], timeCoordinates: Bool = false) {
        self.items = items; self.timeCoordinates = timeCoordinates
        self.hasElasticPoints = items.contains { !$0.elasticPoints.isEmpty }
        rowProjection = nil
        ids = Dictionary(items.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
        let groups = Dictionary(grouping: items.indices) { index in
            let item = items[index]
            return RowIdentity(y: item.rect.minY, height: item.rect.height,
                               track: item.trackIndex, lane: item.laneIndex, ratio: item.laneHeightRatio)
        }
        rows = groups.map { identity, indices in
            let ordered = indices.sorted {
                let left = items[$0].rect.minX, right = items[$1].rect.minX
                return left == right ? $0 < $1 : left < right
            }
            var maximum = -CGFloat.infinity
            let ends = ordered.map { index in
                maximum = max(maximum, items[index].rect.maxX)
                return maximum
            }
            return Row(minY: identity.y, maxY: identity.y + identity.height,
                       indices: ordered, starts: ordered.map { items[$0].rect.minX }, maximumEnds: ends)
        }.sorted { $0.minY == $1.minY ? ($0.indices.first ?? 0) < ($1.indices.first ?? 0) : $0.minY < $1.minY }
        var maximum = -CGFloat.infinity
        rowMaximumEnds = rows.map { row in
            maximum = max(maximum, row.maxY)
            return maximum
        }
    }
    /// Height changes update one small record per lane, never clone/sort every
    /// clip or rebuild the ID dictionary and horizontal interval index.
    func projectingRows(offsets: [CGFloat], laneHeights: [CGFloat], top: CGFloat) -> GridSelectionLayout {
        GridSelectionLayout(projecting: self, projection: RowProjection(offsets: offsets, laneHeights: laneHeights, top: top))
    }
    private init(projecting original: GridSelectionLayout, projection: RowProjection) {
        items = original.items; timeCoordinates = original.timeCoordinates; ids = original.ids
        hasElasticPoints = original.hasElasticPoints
        rowProjection = projection
        rows = original.rows.map { row in
            let rect = projection.rectangle(original.items[row.indices[0]])
            return Row(minY: rect.minY, maxY: rect.maxY, indices: row.indices,
                       starts: row.starts, maximumEnds: row.maximumEnds)
        }.sorted { $0.minY == $1.minY ? ($0.indices.first ?? 0) < ($1.indices.first ?? 0) : $0.minY < $1.minY }
        var maximum = -CGFloat.infinity
        rowMaximumEnds = rows.map { row in
            maximum = max(maximum, row.maxY)
            return maximum
        }
    }
    func item(id: UUID, pixelsPerSecond: CGFloat) -> GridSelectionItem? {
        ids[id].map { projectedItem(at: $0, pixelsPerSecond: pixelsPerSecond) }
    }
    func sharesBoundary(left: UUID, right: UUID) -> Bool {
        guard let a = ids[left], let b = ids[right] else { return false }
        return abs(items[a].rect.maxX - items[b].rect.minX) <= (timeCoordinates ? 1e-7 : 2.01)
    }
    func selectionRange(from anchor: UUID, to target: UUID, selected: Set<UUID>) -> Set<UUID> {
        TimelinePointerSelection.range(in: items.map { item in
            TimelinePointerSelection.ItemSpan(id: item.id, row: item.trackIndex.map { CGFloat($0) } ?? item.rect.minY,
                          start: item.rect.minX, end: item.rect.maxX)
        }, from: anchor, to: target, selected: selected)
    }
    func projectedItem(at index: Int, pixelsPerSecond: CGFloat) -> GridSelectionItem {
        var item = items[index]
        if let rowProjection { item.rect = rowProjection.rectangle(item) }
        if timeCoordinates {
            item.rect.origin.x = item.rect.minX * pixelsPerSecond + 1
            item.rect.size.width = max(2, item.rect.width * pixelsPerSecond - 2)
        }
        return item
    }
    /// Candidates retain the original paint/hit order even when clips occupy
    /// different local lane heights or storage differs from timeline order.
    func candidates(in rect: CGRect, pixelsPerSecond: CGFloat) -> [Int] {
        guard !rows.isEmpty, pixelsPerSecond > 0, pixelsPerSecond.isFinite else { return [] }
        // Include the fixed item inset and minimum two-point clip width.
        let left = timeCoordinates ? (rect.minX - 3) / pixelsPerSecond : rect.minX
        let right = timeCoordinates ? (rect.maxX + 3) / pixelsPerSecond : rect.maxX
        var result: [Int] = []
        var rowIndex = Self.lowerBound(rowMaximumEnds, rect.minY)
        while rowIndex < rows.count, rows[rowIndex].minY <= rect.maxY {
            let row = rows[rowIndex]
            if row.maxY >= rect.minY {
                var index = Self.lowerBound(row.maximumEnds, left)
                var matching: [Int] = []
                while index < row.indices.count, row.starts[index] <= right {
                    let itemIndex = row.indices[index]
                    if items[itemIndex].rect.maxX >= left { matching.append(itemIndex) }
                    index += 1
                }
                result.append(contentsOf: matching)
            }
            rowIndex += 1
        }
        return result.sorted()
    }
    private static func lowerBound(_ values: [CGFloat], _ value: CGFloat) -> Int {
        var low = 0, high = values.count
        while low < high {
            let middle = (low + high) / 2
            if values[middle] < value { low = middle + 1 } else { high = middle }
        }
        return low
    }
}
#if os(macOS)
import AppKit
import CoreText

/// Keep AppKit metrics and fallback layout, reusing the prepared Core Graphics layer
/// during continuous scroll and zoom. Complete left-aligned text keeps a fixed
/// width; shortened titles reuse their last identical glyph layout, independent
/// of fractional changes in available width. Aligned/fallback labels retain
/// their exact drawing size.
enum GridSelectionHeaderText {
    final class Title {
        let text: NSAttributedString
        let width: CGFloat
        var string: String { text.string }
        private struct Rendering {
            let layer: CGLayer
            let size: CGSize
            let scale: CGSize
            let flipped: Bool
            let shapedLine: CTLine?
        }
        private var rendered: Rendering?
        private var complete: Rendering?
        private var truncatedWidth: CGFloat?
        private var truncatedLine: CTLine?
        private let completeWidth: CGFloat?
        private struct ShapedTitle {
            let line: CTLine
            let ellipsis: CTLine
            let baseline: CGFloat
        }
        private let shapedTitle: ShapedTitle?
        init(_ text: NSAttributedString, prepareTitle: Bool = false) {
            self.text = text; width = text.size().width
            let paragraph = text.length > 0 ? text.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle : nil
            let alignment = paragraph?.alignment ?? .natural
            let singleLine = text.string.rangeOfCharacter(from: .newlines.union(CharacterSet(charactersIn: "\t"))) == nil
            if singleLine, alignment == .left || alignment == .natural, paragraph?.baseWritingDirection != .rightToLeft {
                let line = CTLineCreateWithAttributedString(text)
                let runs = CTLineGetGlyphRuns(line) as! [CTRun]
                // Natural alignment of bidirectional text can depend on the
                // destination width. Preserve AppKit's exact layout for it.
                let leftToRight = !runs.contains { CTRunGetStatus($0).contains(.rightToLeft) }
                completeWidth = leftToRight ? ceil(width) + 4 : nil
                if prepareTitle, leftToRight, text.length > 0 {
                    var ascent: CGFloat = 0
                    CTLineGetTypographicBounds(line, &ascent, nil, nil)
                    let token = NSAttributedString(string: "…", attributes: text.attributes(at: 0, effectiveRange: nil))
                    shapedTitle = ShapedTitle(line: line, ellipsis: CTLineCreateWithAttributedString(token), baseline: ceil(ascent))
                } else { shapedTitle = nil }
            } else { completeWidth = nil; shapedTitle = nil }
        }
        func drawCentered(in rect: CGRect) {
            let height = min(rect.height, ceil(text.size().height))
            draw(in: CGRect(x: rect.minX, y: rect.midY - height / 2, width: rect.width, height: height))
        }
        func draw(in rect: CGRect) {
            guard rect.width > 0, rect.height > 0, let graphics = NSGraphicsContext.current else { return }
            let context = graphics.cgContext, flipped = graphics.isFlipped
            let transform = context.ctm
            let scale = CGSize(width: max(2, hypot(transform.a, transform.b)), height: max(2, hypot(transform.c, transform.d)))
            let fits = completeWidth.map { rect.width >= $0 } ?? false
            let shapedLine: CTLine?
            if !fits, let shapedTitle {
                if truncatedWidth != rect.width {
                    truncatedLine = CTLineCreateTruncatedLine(shapedTitle.line, Double(rect.width), .end, shapedTitle.ellipsis)
                        ?? shapedTitle.ellipsis
                    truncatedWidth = rect.width
                }
                shapedLine = truncatedLine
            } else { shapedLine = nil }
            // Several successive zoom widths contain exactly the same glyphs.
            // Retain their raster at its ink width and clip at the live item
            // edge instead of creating a new CGLayer for each fractional width.
            var rendering = fits ? complete : rendered
            let sameShape: Bool
            if let shapedLine, let previous = rendering?.shapedLine { sameShape = CFEqual(shapedLine, previous) }
            else { sameShape = shapedLine == nil && rendering?.shapedLine == nil }
            let rasterWidth: CGFloat
            if shapedLine != nil, sameShape, let rendering {
                rasterWidth = rendering.size.width
            } else if let shapedLine {
                let ink = CTLineGetBoundsWithOptions(shapedLine, .useGlyphPathBounds)
                rasterWidth = max(1, ceil(max(ink.maxX, CGFloat(CTLineGetTypographicBounds(shapedLine, nil, nil, nil)))) + 2)
            } else { rasterWidth = fits ? completeWidth! : rect.width }
            let size = CGSize(width: rasterWidth, height: rect.height)
            if rendering == nil || !sameShape || rendering?.size != size || rendering?.scale != scale || rendering?.flipped != flipped {
                let pixels = CGSize(width: size.width * scale.width, height: size.height * scale.height)
                guard let layer = CGLayer(context, size: pixels, auxiliaryInfo: nil), let drawing = layer.context else {
                    text.draw(in: rect); return
                }
                drawing.scaleBy(x: scale.width, y: scale.height)
                drawing.setAllowsAntialiasing(true)
                drawing.setShouldAntialias(true)
                if flipped { drawing.translateBy(x: 0, y: rect.height); drawing.scaleBy(x: 1, y: -1) }
                if let line = shapedLine, let shapedTitle {
                    // Zoom changes the available width, not the shaped glyphs.
                    // Truncate the prepared line instead of invoking AppKit's
                    // full paragraph/typesetter path for each fractional width.
                    drawing.saveGState()
                    if flipped { drawing.translateBy(x: 0, y: size.height); drawing.scaleBy(x: 1, y: -1) }
                    drawing.clip(to: CGRect(origin: .zero, size: size))
                    drawing.textMatrix = .identity
                    drawing.textPosition = CGPoint(x: 0, y: size.height - shapedTitle.baseline)
                    CTLineDraw(line, drawing)
                    drawing.restoreGState()
                } else {
                    NSGraphicsContext.saveGraphicsState()
                    NSGraphicsContext.current = NSGraphicsContext(cgContext: drawing, flipped: flipped)
                    text.draw(in: CGRect(origin: .zero, size: size))
                    NSGraphicsContext.restoreGraphicsState()
                }
                rendering = Rendering(layer: layer, size: size, scale: scale, flipped: flipped, shapedLine: shapedLine)
                if fits { complete = rendering } else { rendered = rendering }
            }
            if let rendering {
                context.saveGState()
                context.interpolationQuality = .high
                if fits || shapedLine != nil { context.clip(to: rect) }
                if flipped {
                    context.translateBy(x: rect.minX, y: rect.maxY); context.scaleBy(x: 1, y: -1)
                    context.draw(rendering.layer, in: CGRect(origin: .zero, size: size))
                } else { context.draw(rendering.layer, in: CGRect(origin: rect.origin, size: size)) }
                context.restoreGState()
            }
        }
    }
    private static let font = NSFont.jarasSystemFont(ofSize: GridSelectionItem.headerFontSize, weight: .semibold)
    private static let readoutFont = NSFont.jarasSystemFont(ofSize: GridSelectionItem.headerReadoutFontSize, weight: .semibold)
    private static func attributes(centered: Bool? = nil, color: NSColor = .white, font: NSFont? = nil) -> [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        if let centered { paragraph.alignment = centered ? .center : .left }
        return [.font: font ?? Self.font, .foregroundColor: color, .paragraphStyle: paragraph.copy() as! NSParagraphStyle]
    }
    private static let titleAttributes = attributes()
    private static let blackTitleAttributes = attributes(color: .black)
    private static let gainAttributes = attributes(centered: false, font: readoutFont)
    private static let centeredAttributes = attributes(centered: true)
    // Measuring controls must not create a raster/shaped title. A project can
    // expose more names than the bitmap cache can hold, causing every zoom
    // frame to evict and shape the same names again.
    private static let widths: NSCache<NSString, NSNumber> = {
        let cache = NSCache<NSString, NSNumber>()
        cache.countLimit = 32_768; cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()
    static func width(_ name: String) -> CGFloat {
        if let cached = widths.object(forKey: name as NSString) { return CGFloat(cached.doubleValue) }
        let width = (name as NSString).size(withAttributes: titleAttributes).width
        widths.setObject(NSNumber(value: Double(width)), forKey: name as NSString, cost: name.utf8.count * 2 + 64)
        return width
    }
    private static let titles: NSCache<NSString, Title> = {
        let cache = NSCache<NSString, Title>()
        cache.countLimit = 256; cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()
    private static let gains: NSCache<NSString, Title> = {
        let cache = NSCache<NSString, Title>()
        cache.countLimit = 256; cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()
    static let mute = Title(NSAttributedString(string: "Mute", attributes: centeredAttributes))
    private static let fxNormal = Title(NSAttributedString(string: "FX", attributes: centeredAttributes))
    private static let fxActive = Title(NSAttributedString(string: "FX", attributes: attributes(centered: true,
        color: NSColor(TrackMixerButtonAppearance.fxText(hasEffects: true, bypassed: false)))))
    private static let fxBypassed = Title(NSAttributedString(string: "FX", attributes: attributes(centered: true,
        color: NSColor(TrackMixerButtonAppearance.fxText(hasEffects: true, bypassed: true)))))
    static func fx(hasEffects: Bool, bypassed: Bool) -> Title {
        !hasEffects ? fxNormal : bypassed ? fxBypassed : fxActive
    }
    static let edit = Title(NSAttributedString(string: "Edit", attributes: centeredAttributes))
    static func title(_ name: String, black: Bool = false) -> Title {
        let key = (black ? "black:" : "white:") + name
        if let cached = titles.object(forKey: key as NSString) { return cached }
        let value = Title(NSAttributedString(string: name, attributes: black ? blackTitleAttributes : titleAttributes), prepareTitle: true)
        titles.setObject(value, forKey: key as NSString, cost: Int((ceil(value.width) + 4) * GridSelectionItem.headerHeight * 32) + name.utf8.count * 8 + 128)
        return value
    }
    static func gain(_ text: String) -> Title {
        if let cached = gains.object(forKey: text as NSString) { return cached }
        let value = Title(NSAttributedString(string: text, attributes: gainAttributes))
        gains.setObject(value, forKey: text as NSString, cost: Int((ceil(value.width) + 4) * GridSelectionItem.headerHeight * 32) + 128)
        return value
    }
}

/// Two fixed vector paths shared by main-thread header painting. Only their
/// origins change; needles retain the exact continuous gain/pan values.
enum GridSelectionHeaderControls {
    static let backgroundColor = NSColor.black.withAlphaComponent(0.28)
    private static let buttonBackgroundColor = NSColor(TrackMixerButtonAppearance.normal).cgColor
    private static let mutedColor = NSColor(TrackMixerButtonAppearance.muted).cgColor
    private static let green = NSColor(calibratedRed: 0.2, green: 1, blue: 0.55, alpha: 1)
    private static let purple = NSColor(calibratedRed: 0.75, green: 0.50, blue: 1, alpha: 1)
    private static let ring: NSBezierPath = {
        let radius = 4.5 * GridSelectionItem.headerScale
        let p = NSBezierPath(ovalIn: CGRect(x: -radius, y: -radius, width: radius * 2, height: radius * 2))
        p.lineWidth = 1.5
        return p
    }()
    private static let phase: NSBezierPath = {
        let radius = 3.5 * GridSelectionItem.headerScale
        let p = NSBezierPath(ovalIn: CGRect(x: -radius, y: -radius, width: radius * 2, height: radius * 2))
        let diagonal = 4.5 * GridSelectionItem.headerScale
        p.move(to: CGPoint(x: -diagonal, y: diagonal))
        p.line(to: CGPoint(x: diagonal, y: -diagonal))
        p.lineWidth = 1.2
        return p
    }()
    static func button(in rect: CGRect, muted: Bool = false, context: CGContext) {
        context.setFillColor(muted ? mutedColor : buttonBackgroundColor)
        context.addPath(TrackMixerButtonAppearance.path(in: rect.insetBy(dx: 0, dy: 1.5)))
        context.fillPath()
    }
    static func knob(in rect: CGRect, position: Double, pan: Bool = false, context: CGContext) {
        context.saveGState()
        context.translateBy(x: rect.midX, y: rect.midY)
        NSColor.black.setFill(); ring.fill()
        let ink = pan ? purple : green
        ink.setStroke(); ring.stroke()
        let angle = (135 + position * 270) * .pi / 180
        let radius = 3.5 * GridSelectionItem.headerScale
        context.beginPath()
        context.move(to: .zero)
        context.addLine(to: CGPoint(x: cos(angle) * radius, y: sin(angle) * radius))
        ink.setStroke(); context.setLineWidth(2); context.setLineCap(.butt)
        context.setLineJoin(.miter); context.setMiterLimit(10); context.strokePath()
        context.restoreGState()
    }
    static func drawValueTooltip(_ label: String, in rect: CGRect) {
        let font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let bubble = NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5)
        NSColor(calibratedWhite: 0.13, alpha: 0.96).setFill(); bubble.fill()
        NSColor(calibratedWhite: 0.48, alpha: 1).setStroke(); bubble.lineWidth = 1; bubble.stroke()
        let paragraph = NSMutableParagraphStyle(); paragraph.alignment = .center
        (label as NSString).draw(in: rect.insetBy(dx: 4, dy: 2), withAttributes: [
            .font: font, .foregroundColor: NSColor.white, .paragraphStyle: paragraph
        ])
    }
    static func phase(in rect: CGRect, inverted: Bool, context: CGContext) {
        (inverted ? NSColor.systemYellow : backgroundColor).setFill(); rect.fill()
        context.saveGState()
        context.translateBy(x: rect.midX, y: rect.midY)
        (inverted ? NSColor.black : NSColor.white).setStroke(); phase.stroke()
        context.restoreGState()
    }
}

/// Editing callbacks read the scale committed to the native input view, which
/// can lag a freshly requested zoom until the next layout transaction.
final class GridSelectionProjection {
    fileprivate(set) var pixelsPerSecond: CGFloat = 1
}
struct GridSelectionInput: NSViewRepresentable {
    let origin: CGPoint
    let headerHeight: CGFloat
    let items: [GridSelectionItem]
    let selected: Set<UUID>
    let selectionChanged: (Set<UUID>) -> Void
    let mute: (UUID) -> Void
    let move: (UUID, CGSize, CGFloat, Bool) -> Void
    let seek: (CGFloat, Bool) -> Void
    let createRegion: (UUID) -> Void
    var indexedLayout: GridSelectionLayout? = nil
    var pixelsPerSecond: CGFloat = 1
    var projection: GridSelectionProjection? = nil
    var interactionBlocked = false
    var itemMixLocks = TimelineItemControlLocks()
    var itemViewOptions = GridSelectionItem.ViewOptions()
    var itemGainPreview: CurrentValueSubject<ItemGainPreview?, Never>?
    var resize: (UUID, Bool, CGFloat, Bool) -> Void = { _,_,_,_ in }
    var resizeShared: (UUID, UUID, CGFloat, Bool) -> Void = { _,_,_,_ in }
    var fadeShape: (UUID, Bool, Bool, Double, Bool) -> Void = { _, _, _, _, _ in }
    var fade: (UUID, Bool, Double, Bool) -> Void = { _, _, _, _ in }
    var addWave: (UUID) -> Void = { _ in }
    var araChoices: ((UUID) -> [(id: String, title: String)])?
    var insertARA: ((UUID, String) -> Void)?
    var editWave: (UUID, WaveLFOEnvelope, Bool) -> Void = { _, _, _ in }
    var gain: (UUID, Double, Bool) -> Void = { _,_,_ in }
    var phase: (UUID) -> Void = { _ in }
    var pan: (UUID, Double, Bool) -> Void = { _,_,_ in }
    var fx: (UUID, Bool) -> Void = { _, _ in }
    var editMIDI: (UUID) -> Void = { _ in }
    var createMIDI: ((CGPoint, CGFloat?) -> Void)? = nil
    var renameItem: (UUID) -> Void = { _ in }
    var exportMIDI: (UUID) -> Void = { _ in }
    var exportSheetMusic: (UUID) -> Void = { _ in }
    var editText: (UUID) -> Void = { _ in }
    var reRender: (Set<UUID>) -> Void = { _ in }
    var convert: (Set<UUID>, Int) -> Void = { _, _ in }
    var freezeMIDI: (Set<UUID>, Int) -> Void = { _, _ in }
    var freezeItemTitle: (UUID) -> String? = { _ in nil }
    var freezeItem: (UUID, Set<UUID>) -> Void = { _, _ in }
    var glue: (Set<UUID>) -> Void = { _ in }
    var tuner: (Set<UUID>) -> Void = { _ in }
    var canTune: () -> Bool = { true }
    var resetRate: (Set<UUID>) -> Void = { _ in }
    var resetDuration: (Set<UUID>) -> Void = { _ in }
    var configureRate: (Set<UUID>) -> Void = { _ in }
    var normalize: (Set<UUID>) -> Void = { _ in }
    var export: (Set<UUID>) -> Void = { _ in }
    var videoAction: (Set<UUID>) -> ItemVideoExport.Action? = { _ in nil }
    var exportVideo: (Set<UUID>) -> Void = { _ in }
    var selectRow: (CGFloat) -> Void = { _ in }
    var pointerDown: (NSEvent) -> Void = { _ in }
    var seekOnPress: () -> Bool = { false }
    var itemPressed: () -> Void = {}
    var proTools = false
    var applyProTool: (ProGridTool, UUID, CGFloat) -> Void = { _, _, _ in }
    var applyTrackTool: (ProGridTool, CGFloat) -> Void = { _, _ in }
    var setLoopArea: (CGFloat, CGFloat) -> Void = { _, _ in }
    var separateAudio: ((UUID) -> Void)? = nil
    var canSeparateAudio: ((UUID) -> Bool)? = nil
    var toggleClickDouble: ((UUID) -> Void)? = nil
    var fileLocation: ((UUID) -> URL?)? = nil
    var itemGuide: CGRect? = nil
    var cycleStack: ((Int, Double) -> UUID?)? = nil
    var removeElasticPoint: ((UUID, Int, [ElasticPoint]) -> Void)? = nil
    var moveElasticPoint: ((UUID, Int, Double, [ElasticPoint]) -> Void)? = nil
    var snapElastic: ((UUID, Double) -> Double)? = nil
    var adjustElasticRate: ((UUID, Int, Bool, Double, Bool, Bool, [ElasticPoint]) -> Void)? = nil
    var previewElastic: ((UUID, [ElasticPoint], Double, Double) -> Void)? = nil
    var clearElasticPreview: (() -> Void)? = nil
    func projected(pixelsPerSecond: CGFloat, itemGuide: CGRect?) -> Self {
        var input = self
        input.pixelsPerSecond = pixelsPerSecond
        input.itemGuide = itemGuide
        return input
    }
    func makeNSView(context: Context) -> GridSelectionView { GridSelectionView() }
    func updateNSView(_ view: GridSelectionView, context: Context) { apply(to: view) }
    /// Reproject cached native targets without rebuilding editing callbacks.
    func applyProjection(to view: GridSelectionView, pixelsPerSecond: CGFloat, itemGuide: CGRect?) {
        projection?.pixelsPerSecond = pixelsPerSecond
        if let indexedLayout { view.updateLayout(indexedLayout, pixelsPerSecond: pixelsPerSecond) }
        view.itemGuide = itemGuide
    }
    func apply(to view: GridSelectionView) {
        projection?.pixelsPerSecond = pixelsPerSecond
        view.timelineOrigin = origin; view.headerHeight = headerHeight
        view.itemGuide = itemGuide
        view.interactionBlocked = interactionBlocked
        view.itemMixLocks = itemMixLocks
        view.itemViewOptions = itemViewOptions
        view.observeItemGainPreview(itemGainPreview)
        view.pointerDown = pointerDown
        view.seekOnPress = seekOnPress
        view.cycleStack = cycleStack
        view.removeElasticPoint = removeElasticPoint
        view.moveElasticPoint = moveElasticPoint
        view.snapElastic = snapElastic
        view.adjustElasticRate = adjustElasticRate
        view.previewElastic = previewElastic
        view.clearElasticPreview = clearElasticPreview
        if let indexedLayout { view.updateLayout(indexedLayout, pixelsPerSecond: pixelsPerSecond) }
        else { view.items = items }
        view.updateSelection(selected)
        view.toggleClickDouble = toggleClickDouble
        view.fileLocation = fileLocation; view.separateAudio = separateAudio; view.canSeparateAudio = canSeparateAudio; view.configureRate = configureRate
        view.itemPressed = itemPressed
        view.supportsProTools = proTools; view.applyProTool = applyProTool; view.applyTrackTool = applyTrackTool; view.setLoopArea = setLoopArea
        view.videoAction = videoAction
        view.exportVideo = exportVideo
        view.renameItem = renameItem; view.exportMIDI = exportMIDI; view.exportSheetMusic = exportSheetMusic
        view.mute = mute; view.move = move; view.seek = seek; view.selectRow = selectRow; view.selectionChanged = selectionChanged; view.createRegion = createRegion; view.reRender = reRender; view.normalize = normalize; view.resetRate = resetRate; view.resetDuration = resetDuration; view.convert = convert; view.freezeMIDI = freezeMIDI; view.freezeItemTitle = freezeItemTitle; view.freezeItem = freezeItem; view.glue = glue; view.tuner = tuner; view.canTune = canTune; view.export = export; view.resize = resize; view.resizeShared = resizeShared; view.fade = fade; view.editWave = editWave; view.addWave = addWave; view.fadeShape = fadeShape; view.gain = gain; view.phase = phase; view.pan = pan; view.fx = fx; view.editText = editText; view.editMIDI = editMIDI; view.createMIDI = createMIDI
        view.araChoices = araChoices
        view.insertARA = insertARA
        view.observeHeaderScroll()
    }
}
final class GridSelectionView: NSView, NativeTimelineInputObserver, NativeTimelineBodyInput {
    var supportsProTools = false
    private var proTools: Bool { supportsProTools }
    var applyProTool: ((ProGridTool, UUID, CGFloat) -> Void)?
    var setLoopArea: ((CGFloat, CGFloat) -> Void)?
    private var proMarquee = false
    private var proLoop = false
    var applyTrackTool: ((ProGridTool, CGFloat) -> Void)?
    private var pendingProTool: (tool: ProGridTool, item: UUID?, point: CGPoint)?
    var editMIDI: ((UUID) -> Void)?
    var createMIDI: ((CGPoint, CGFloat?) -> Void)?
    private var midiStart: CGPoint?
    private struct ElasticDrag {
        var item: GridSelectionItem
        var index: Int
        var position: Double
        let rateRight: Bool?
        var down: Double = 0
        var preservePositions = false
        var reset = false

        func preview() -> (points: [ElasticPoint], ratio: Double) {
            var points = item.elasticPoints
            if let rateRight {
                let ratio = points.adjustElasticRate(index: index, right: rateRight, down: down,
                    preservePositions: preservePositions, reset: reset, referenceRate: item.elasticReferenceRate)
                return (points, ratio)
            }
            points[index].position = position
            return (points, 1)
        }
    }
    private var deletedHeldElastic = false
    private static weak var heldElasticView: GridSelectionView?
    private var elasticDrag: ElasticDrag? {
        didSet {
            preparedHeaderProjection = nil
            if let drag = elasticDrag {
                let preview = drag.preview()
                if preview.points != drag.item.elasticPoints || preview.ratio != 1 {
                    previewElastic?(drag.item.id, preview.points, preview.ratio, drag.item.elasticReferenceRate)
                } else { clearElasticPreview?() }
            } else { clearElasticPreview?() }
        }
    }
    static func handleHeldElasticDelete(_ event: NSEvent) -> Bool {
        guard [51, 117].contains(event.keyCode), let view = heldElasticView,
              let window = event.window, view.window === window else { return false }
        if event.type == .keyUp {
            view.deletedHeldElastic = false
            return false
        }
        if event.isARepeat && view.deletedHeldElastic { return true }
        guard event.type == .keyDown, !view.interactionBlocked, window.attachedSheet == nil,
              let drag = view.elasticDrag else { return false }
        view.elasticDrag = nil
        view.deletedHeldElastic = true
        view.removeElasticPoint?(drag.item.id, drag.index, drag.item.elasticPoints)
        view.needsDisplay = true
        return true
    }
    var cycleStack: ((Int, Double) -> UUID?)?
    var removeElasticPoint: ((UUID, Int, [ElasticPoint]) -> Void)?
    var moveElasticPoint: ((UUID, Int, Double, [ElasticPoint]) -> Void)?
    var snapElastic: ((UUID, Double) -> Double)?
    var adjustElasticRate: ((UUID, Int, Bool, Double, Bool, Bool, [ElasticPoint]) -> Void)?
    var previewElastic: ((UUID, [ElasticPoint], Double, Double) -> Void)?
    var clearElasticPreview: (() -> Void)?
    var timelineOrigin = CGPoint.zero
    var headerHeight: CGFloat = 0 { didSet {
        if headerHeight != oldValue { updateCursorCoverage() }
    } }
    var interactionBlocked = false { didSet { if interactionBlocked && !oldValue { timelineInputGateChanged(blocked: true) } } }
    var itemViewOptions = GridSelectionItem.ViewOptions() {
        didSet {
            guard oldValue != itemViewOptions else { return }
            preparedHeaderProjection = nil
            drawnHeaderProjection = nil
            needsDisplay = true
            refreshPointerCursor()
        }
    }
    private weak var itemGainSource: CurrentValueSubject<ItemGainPreview?, Never>?
    private var itemGainSubscription: AnyCancellable?
    private var inspectorGain: ItemGainPreview?
    func observeItemGainPreview(_ source: CurrentValueSubject<ItemGainPreview?, Never>?) {
        guard source !== itemGainSource else { return }
        itemGainSource = source
        itemGainSubscription = source?.sink { [weak self] value in
            guard let self else { return }
            let next = value?.fromInspector == true || value?.committedRevision != nil ? value : nil
            guard self.inspectorGain != next else { return }
            self.inspectorGain = next
            self.preparedHeaderProjection = nil
            self.invalidateHeaderProjectionIfNeeded()
        }
    }
    private var itemVolumeLocked: Bool { itemMixLocks.volume }
    private var itemPanLocked: Bool { itemMixLocks.pan }
    private var itemMuteLocked: Bool { itemMixLocks.mute }
    var itemMixLocks = TimelineItemControlLocks() { didSet {
        guard itemMixLocks != oldValue else { return }
        if (itemVolumeLocked && gainItem != nil) || (itemPanLocked && panItem != nil) {
            draggedItem = nil; hasDragged = false
            gainItem = nil; panItem = nil; liveHeaderGain = nil; liveHeaderPan = nil
            preparedHeaderProjection = nil; needsDisplay = true
        }
        if itemMuteLocked && pressedHeader?.control == .mute { headerPressCancelled = true }
        window?.invalidateCursorRects(for: self)
        refreshPointerCursor()
    } }
    var items: [GridSelectionItem] = [] { didSet {
        updateLayout(GridSelectionLayout(items: items), pixelsPerSecond: 1)
    } }
    // Live takes use the same native viewport projection as finished headers.
    // They are presentation-only until the recorder commits the audio items.
    var recordingHeaders: [GridSelectionItem] = [] { didSet {
        guard !recordingHeaders.isEmpty || !oldValue.isEmpty else { return }
        preparedHeaderProjection = nil
        invalidateHeaderProjectionIfNeeded()
    } }
    private var itemLayout = GridSelectionLayout(items: [])
    private var selectionAnchor: UUID?
    private var pendingShiftSelection: (item: UUID, additive: Bool)?
    private var pixelsPerSecond: CGFloat = 1
    func updateLayout(_ layout: GridSelectionLayout, pixelsPerSecond: CGFloat) {
        guard itemLayout !== layout || self.pixelsPerSecond != pixelsPerSecond else { return }
        let changedLayout = itemLayout !== layout
        let changedScale = self.pixelsPerSecond != pixelsPerSecond
        let elasticChanged = changedLayout && (layout.hasElasticPoints || itemLayout.hasElasticPoints)
        itemLayout = layout; self.pixelsPerSecond = pixelsPerSecond
        if let gain = inspectorGain, gain.committedRevision != nil,
           gain.items.allSatisfy({ layout.item(id: $0, pixelsPerSecond: pixelsPerSecond)?.gain == gain.gain }) {
            inspectorGain = nil
        }
        if let selectionAnchor, layout.item(id: selectionAnchor, pixelsPerSecond: pixelsPerSecond) == nil { self.selectionAnchor = nil }
        preparedHeaderProjection = nil
        if changedScale || elasticChanged {
            // Several native projections can arrive in one display transaction.
            // Hit targets use the current scale immediately; prepare pixels only
            // once at draw time, after the final scroll anchor has been applied.
            needsDisplay = true
        } else { invalidateHeaderProjectionIfNeeded() }
        // Zoom moves item targets, but the registered body cursor rectangle
        // keeps the same viewport coverage. Refresh the item under the pointer
        // without making AppKit rebuild cursor rectangles every display frame.
        if changedLayout { window?.invalidateCursorRects(for: self) }
        refreshPointerCursor()
    }
    private func candidates(in rect: CGRect) -> [GridSelectionItem] {
        itemLayout.candidates(in: rect, pixelsPerSecond: pixelsPerSecond).map {
            itemLayout.projectedItem(at: $0, pixelsPerSecond: pixelsPerSecond)
        }
    }
    private func item(id: UUID) -> GridSelectionItem? {
        itemLayout.item(id: id, pixelsPerSecond: pixelsPerSecond)
    }
    private var detailedHeaders: Bool { GridSelectionItem.pinsHeader(pixelsPerSecond: pixelsPerSecond) }
    private var headerScrolls: [NSClipView] = []
    private var headerScrollObservers: [NSObjectProtocol] = []
    /// Avoid repainting the backing when scroll leaves the same visible item
    /// headers, fades and edges in place.
    private struct HeaderProjection: Equatable {
        let viewport: CGRect
        let headers: [HeaderPixels]
    }
    private struct HeaderPixels: Equatable {
        let id: UUID
        let hidden: Bool
        let mode: GridSelectionItem.HeaderMode
        let rect: CGRect
        let previousTitle: CGRect?
        let name: String
        let blackTitle: Bool
        let selectionBand: CGRect?
        let stackedOverlap: Bool
        let gainMask: [Range<CGFloat>]?
        let divider: CGRect?
        let gain: Double
        let pan: Double
        let phase: Bool
        let muted: Bool
        let hasFX: Bool
        let bypass: Bool
        let editable: Bool
        let midi: Bool
        let text: Bool
        let fadeRects: [CGRect?]
        let fadeCurves: [Double]
        let wave: WaveLFOEnvelope?
    }
    private var drawnHeaderProjection: HeaderProjection?
    weak var headerDocument: NSView?
    private var fullHeaderDisplayPending = false
    private var headerRepairScheduled = false

    func headerTileMoved() {
        // AppKit may already have invalidated just the newly exposed strip.
        // A different document origin invalidates the whole retained title surface.
        fullHeaderDisplayPending = true
        needsDisplay = true
    }
    private struct HeaderProjectionKey: Equatable {
        let viewport: CGRect
        let origin: CGPoint
        let height: CGFloat
        let detailed: Bool
        let gainID: UUID?
        let gain: Double?
        let panID: UUID?
        let pan: Double?
        let fadeID: UUID?
        let fadeLeft: Bool?
        let fadeSeconds: Double?
        let fadeSCurve: Bool?
    }
    private struct PreparedHeaderProjection {
        let key: HeaderProjectionKey
        let pixels: HeaderProjection
        let drawings: [HeaderDrawing]
    }
    private struct HeaderDrawing {
        let item: GridSelectionItem
        let gainLabel: String?
        let band: CGRect?
        let divider: CGRect?
        let fadeRects: [CGRect?]
    }
    private var preparedHeaderProjection: PreparedHeaderProjection?
    private struct VisibleTitleKey: Hashable { let name: String; let black: Bool }
    // Strong ownership is limited to labels actually drawn in the viewport.
    // The global bounded cache can evict other projects without thrashing the
    // live visible set while zoom changes their widths.
    private var visibleTitles: [VisibleTitleKey: GridSelectionHeaderText.Title] = [:]
    private var liveHeaderGain: (id: UUID, value: Double)?
    var itemGuide: CGRect? { didSet { if itemGuide != oldValue && heldItemGuide != nil { needsDisplay = true } } }
    private(set) var heldItemGuide: CGRect? { didSet { if heldItemGuide != oldValue { needsDisplay = true } } }
    var selected = Set<UUID>() {
        didSet {
            if selected.isEmpty { selectionAnchor = nil }
            if selected != oldValue { preparedHeaderProjection = nil; invalidateHeaderProjectionIfNeeded() }
        }
    }
    var selectionChanged: ((Set<UUID>) -> Void)?
    var itemPressed: (() -> Void)?
    var createRegion: ((UUID) -> Void)?
    var resize: ((UUID, Bool, CGFloat, Bool) -> Void)?
    var resizeShared: ((UUID, UUID, CGFloat, Bool) -> Void)?
    private var sharedResize: (left: UUID, right: UUID)?
    var fadeShape: ((UUID, Bool, Bool, Double, Bool) -> Void)?
    var fade: ((UUID, Bool, Double, Bool) -> Void)?
    var addWave: ((UUID) -> Void)?
    var araChoices: ((UUID) -> [(id: String, title: String)])?
    var insertARA: ((UUID, String) -> Void)?
    var editWave: ((UUID, WaveLFOEnvelope, Bool) -> Void)?
    private var waveDrag: (item: GridSelectionItem, handle: Int, start: WaveLFOEnvelope, live: WaveLFOEnvelope)?
    private var fadeItem: (item: GridSelectionItem, left: Bool, sCurve: Bool?)?
    private var liveFade: (id: UUID, left: Bool, seconds: Double, sCurve: Bool?)?
    var gain: ((UUID, Double, Bool) -> Void)?
    var phase: ((UUID) -> Void)?
    var pan: ((UUID, Double, Bool) -> Void)?
    var fx: ((UUID, Bool) -> Void)?
    var renameItem: ((UUID) -> Void)?
    var exportMIDI: ((UUID) -> Void)?
    var exportSheetMusic: ((UUID) -> Void)?
    var editText: ((UUID) -> Void)?
    private enum HeaderControl { case mute, fx, editText, phase }
    private var pressedHeader: (id: UUID, rect: CGRect, control: HeaderControl)?
    private var headerPressCancelled = false
    private var resizingLeft: Bool?
    private var gainItem: GridSelectionItem?
    private var draggingGainLine = false
    private var panItem: GridSelectionItem?
    private var liveHeaderPan: (id: UUID, value: Double)?
    private var valueTooltipPoint: CGPoint?
    private var hoverValueTooltip: String?
    var reRender: ((Set<UUID>) -> Void)?
    var convert: ((Set<UUID>, Int) -> Void)?
    var freezeMIDI: ((Set<UUID>, Int) -> Void)?
    var freezeItemTitle: ((UUID) -> String?)?
    var freezeItem: ((UUID, Set<UUID>) -> Void)?
    var glue: ((Set<UUID>) -> Void)?
    var tuner: ((Set<UUID>) -> Void)?
    var canTune: () -> Bool = { true }
    var resetRate: ((Set<UUID>) -> Void)?
    var resetDuration: ((Set<UUID>) -> Void)?
    var configureRate: ((Set<UUID>) -> Void)?
    var normalize: ((Set<UUID>) -> Void)?
    var export: ((Set<UUID>) -> Void)?
    var videoAction: ((Set<UUID>) -> ItemVideoExport.Action?)?
    var exportVideo: ((Set<UUID>) -> Void)?
    var mute: ((UUID) -> Void)?
    var move: ((UUID, CGSize, CGFloat, Bool) -> Void)?
    private var draggedItem: UUID?
    private var dragStart = CGPoint.zero
    private var dragOrigin = CGPoint.zero
    private var pendingSeek: CGPoint?
    private var soughtOnPress = false
    private var hasDragged = false
    private var movingAllowed = false
    var extraBodyHit: ((NSPoint) -> NSView?)?
    var selectRow: ((CGFloat) -> Void)?
    var pointerDown: ((NSEvent) -> Void)?
    var seek: ((CGFloat, Bool) -> Void)?
    var seekOnPress: (() -> Bool)?
    private var anchor: CGPoint?
    private var selectionRect: CGRect?
    private var baseSelection = Set<UUID>()
    private var additive = false
    private var contextItem: UUID?
    private var pointerMonitor: Any?
    private var activeButton: Int?
    private var anchorInWindow = CGPoint.zero
    private var edgePointerInWindow = CGPoint.zero
    private var selectionScrollTimer: Timer?
    private var lastSelectionScrollTime = 0.0
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        bodyHit(convert(point, from: superview), belowHeader: 0)
    }
    private func bodyHit(_ local: NSPoint, belowHeader: CGFloat) -> NSView? {
        guard !interactionBlocked, !NativeTimelineInputGate.shared.isBlocked(window), window?.attachedSheet == nil,
              !isHiddenOrHasHiddenAncestor else { return nil }
        let viewport = coordinates.viewport
        guard bounds.contains(local), visibleRect.contains(local), viewport.contains(local),
              local.y >= viewport.minY + headerHeight + belowHeader else { return nil }
        let location = convert(local, to: nil)
        if let host = window?.contentView,
           let head = NativeTimelineOverlayInputRegistration.hit(in: host, point: location) { return head }
        if let extra = extraBodyHit?(location) { return extra }
        // Returning nil allowed the hosting view underneath to reset edge/fade
        // cursors after our handler. Ruler and floating editors stay separate.
        return self
    }
    func hitTestTimelineBody(atWindowPoint point: NSPoint) -> NSView? {
        // Needle heads extend six points below the ruler and take precedence.
        bodyHit(convert(point, from: nil), belowHeader: 6)
    }
    func updateSelection(_ next: Set<UUID>) {
        if anchor == nil { selected = next }
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        cursorCoverage = nil
        stopSelectionScroll()
        if let pointerMonitor { NSEvent.removeMonitor(pointerMonitor); self.pointerMonitor = nil }
        heldItemGuide = nil
        pendingSeek = nil
        soughtOnPress = false
        midiStart = nil; activeButton = nil; anchor = nil; selectionRect = nil; draggedItem = nil; hasDragged = false
        pressedHeader = nil; headerPressCancelled = false
        guard let window else { return }
        window.acceptsMouseMovedEvents = true
        observeHeaderScroll()
        NativeTimelineInputGate.shared.add(self)
        pointerMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseDown, .rightMouseDragged, .rightMouseUp, .keyDown, .keyUp]) { [weak self] event in
            if event.type == .keyDown || event.type == .keyUp {
                return Self.handleHeldElasticDelete(event) ? nil : event
            }
            return self?.handlePointerEvent(event) == true ? nil : event
        }
    }
    deinit {
        selectionScrollTimer?.invalidate()
        if let pointerMonitor { NSEvent.removeMonitor(pointerMonitor) }
        for observer in headerScrollObservers { NotificationCenter.default.removeObserver(observer) }
    }
    func observeHeaderScroll() {
        var clips: [NSClipView] = [], parent = superview
        while let view = parent {
            if let timeline = view as? NativeTimelineBodyInputHost { timeline.timelineBodyInput = self }
            if let scroll = view as? NSScrollView { clips.append(scroll.contentView) }
            parent = view.superview
        }
        guard clips.map(ObjectIdentifier.init) != headerScrolls.map(ObjectIdentifier.init) else { return }
        for observer in headerScrollObservers { NotificationCenter.default.removeObserver(observer) }
        headerScrolls = clips
        headerScrollObservers = clips.map { clip in
            clip.postsBoundsChangedNotifications = true
            return NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
                self?.invalidateHeaderProjectionIfNeeded()
                // The input host stays pinned in the viewport. Its one body
                // cursor rectangle does not move when timeline content moves;
                // refreshPointerCursor resolves the new item under the mouse.
                self?.refreshPointerCursor()
            }
        }
    }
    private func positionedHeader(_ source: GridSelectionItem) -> GridSelectionItem {
        let space = coordinates
        return positionedHeader(source, viewport: space.viewport, origin: space.origin)
    }
    private func positionedHeader(_ source: GridSelectionItem, viewport: CGRect, origin: CGPoint, gainLabel: String? = nil) -> GridSelectionItem {
        var item = source
        item.fadeControlsEnabled = itemViewOptions.contains(.fadeout)
        guard let name = item.name else { return item }
        if item.headerMode == .titleOnly, item.editable { item.viewOptions = itemViewOptions }
        let headerViewport = CGRect(origin: origin, size: viewport.size)
        let nameWidth = GridSelectionHeaderText.width(name)
        item.headerNameWidth = nameWidth
        if item.headerMode == .full {
            if detailedHeaders {
                item.headerMode = .full
            } else if pixelsPerSecond >= GridSelectionItem.volumeMinimumScale, item.rect.width >= item.minimumWidthForVolume {
                item.headerMode = pixelsPerSecond >= GridSelectionItem.fxAndPanMinimumScale ? .full : .volumeAndMute
            } else {
                item.headerMode = selected.contains(item.id) ? .titleAndMute : .titleOnly
            }
        }
        if let inspectorGain, inspectorGain.items.contains(item.id) { item.gain = inspectorGain.gain }
        if let liveHeaderGain, liveHeaderGain.id == item.id || (selected.contains(liveHeaderGain.id) && selected.contains(item.id)) { item.gain = liveHeaderGain.value }
        if let liveFade, liveFade.id == item.id {
            if let sCurve = liveFade.sCurve {
                if liveFade.left { if sCurve { item.fadeInSCurve = liveFade.seconds } else { item.fadeInCurve = liveFade.seconds } }
                else { if sCurve { item.fadeOutSCurve = liveFade.seconds } else { item.fadeOutCurve = liveFade.seconds } }
            } else if liveFade.left { item.fadeIn = liveFade.seconds } else { item.fadeOut = liveFade.seconds }
        }
        return item.visibleLeftHeader(in: headerViewport, titleWidth: nameWidth, gainLabel: gainLabel, pinned: false)
    }
    // Use native scroll bounds, not the delayed SwiftUI offset from its last render.
    private var coordinates: (viewport: CGRect, origin: CGPoint) {
        var scrolls: [NSScrollView] = []
        var ancestor = superview
        while let view = ancestor {
            if let scroll = view as? NSScrollView { scrolls.append(scroll) }
            ancestor = view.superview
        }
        guard let horizontal = scrolls.first, let vertical = scrolls.last, horizontal !== vertical else { return (bounds, timelineOrigin) }
        let viewport = convert(horizontal.contentView.bounds, from: horizontal.contentView)
            .intersection(convert(vertical.contentView.bounds, from: vertical.contentView))
        if let headerDocument, !viewport.isNull {
            return (viewport, convert(viewport.origin, to: headerDocument))
        }
        return (viewport, CGPoint(x: horizontal.contentView.bounds.minX, y: vertical.contentView.bounds.minY))
    }
    private func headerCoordinates(for space: (viewport: CGRect, origin: CGPoint)) -> (viewport: CGRect, origin: CGPoint) {
        guard let headerDocument, !space.viewport.isNull else { return space }
        var viewport = space.viewport
        viewport.origin.x = bounds.minX
        viewport.size.width = bounds.width
        return (viewport, convert(viewport.origin, to: headerDocument))
    }
    private func headerProjection(viewport: CGRect, origin: CGPoint) -> HeaderProjection {
        prepareHeaderProjection(viewport: viewport, origin: origin).pixels
    }
    /// The invalidation comparison and drawing consume the same projection.
    /// Cache only one exact coordinate/state snapshot; never reuse it across a
    /// changed layout, scale, viewport, or an in-progress control edit.
    private func prepareHeaderProjection(viewport: CGRect, origin: CGPoint) -> PreparedHeaderProjection {
        let key = HeaderProjectionKey(viewport: viewport, origin: origin, height: headerHeight,
            detailed: detailedHeaders,
            gainID: liveHeaderGain?.id, gain: liveHeaderGain?.value,
            panID: liveHeaderPan?.id, pan: liveHeaderPan?.value,
            fadeID: liveFade?.id, fadeLeft: liveFade?.left, fadeSeconds: liveFade?.seconds, fadeSCurve: liveFade?.sCurve)
        if let preparedHeaderProjection, preparedHeaderProjection.key == key { return preparedHeaderProjection }
        let body = CGRect(x: viewport.minX, y: viewport.minY + headerHeight,
                          width: viewport.width, height: max(0, viewport.height - headerHeight))
        #if CATLIVE_RENDER_DIAGNOSTICS
        if TimelineRenderDiagnosticBypass.contains("item-headers") {
            let prepared = PreparedHeaderProjection(key: key,
                pixels: HeaderProjection(viewport: body, headers: []), drawings: [])
            preparedHeaderProjection = prepared
            return prepared
        }
        #endif
        let visible = body.offsetBy(dx: origin.x - viewport.minX, dy: origin.y - viewport.minY)
        var drawings: [HeaderDrawing] = []
        var visibleItems = candidates(in: visible)
        if let drag = elasticDrag, var projected = item(id: drag.item.id) {
            let ratio = drag.preview().ratio
            if ratio != 1 {
                projected.rect.size.width = max(2, (projected.rect.width + 2) * ratio - 2)
                projected.duration *= ratio
                if let index = visibleItems.firstIndex(where: { $0.id == projected.id }) { visibleItems[index] = projected }
                else if projected.rect.intersects(visible) { visibleItems.append(projected) }
            }
        }
        let headerItems = visibleItems + recordingHeaders.filter { $0.rect.intersects(visible) }
        let masks = itemViewOptions.contains(.volumeLine) ? GridSelectionItem.gainVisibility(headerItems, selected: selected) : [:]
        let headers = headerItems.compactMap { source -> HeaderPixels? in
            let highlight = source.hasSelectableMediaHeader && selected.contains(source.id)
            guard source.name != nil, highlight || source.stackedOverlap || (source.editable && itemViewOptions.contains(.volumeLine)) || source.rect.width >= (detailedHeaders ? 20 : 14),
                  source.rect.maxX >= visible.minX, source.rect.minX <= visible.maxX else { return nil }
            var source = source
            source.exposedGainRanges = masks[source.id]
            if let inspectorGain, inspectorGain.items.contains(source.id) { source.gain = inspectorGain.gain }
            if let liveHeaderGain, liveHeaderGain.id == source.id || (selected.contains(liveHeaderGain.id) && selected.contains(source.id)) { source.gain = liveHeaderGain.value }
            let gainLabel = detailedHeaders && source.editable && source.rect.width >= source.gainKnobMinimumWidth ? source.gainLabel : nil
            var item = positionedHeader(source, viewport: viewport, origin: origin, gainLabel: gainLabel)
            let dx = viewport.minX - origin.x, dy = viewport.minY - origin.y
            item.rect = item.rect.offsetBy(dx: dx, dy: dy)
            item.visibleHeader = item.visibleHeader?.offsetBy(dx: dx, dy: dy)
            item.previousTitleOrigin = item.previousTitleOrigin.map { $0 + dx }
            if let liveHeaderPan, liveHeaderPan.id == item.id || (selected.contains(liveHeaderPan.id) && selected.contains(item.id)) { item.pan = liveHeaderPan.value }
            if let drag = waveDrag, drag.item.id == item.id { item.waveLFO = drag.live }
            let fadeRects = item.fadeDrawingRects(in: body)
            let band = (highlight || item.stackedOverlap && !item.headerHidden) ? CGRect(x: item.rect.minX, y: item.rect.minY, width: item.rect.width,
                height: min(GridSelectionItem.headerHeight, item.rect.height)).intersection(body) : nil
            let divider: CGRect?
            if !item.headerHidden, !item.teleprompterText, item.rect.height > GridSelectionItem.headerHeight {
                let rect = CGRect(x: item.rect.minX, y: item.rect.minY + GridSelectionItem.headerHeight - 1,
                    width: item.rect.width, height: 1).intersection(body)
                divider = rect.isEmpty ? nil : rect
            } else { divider = nil }
            drawings.append(HeaderDrawing(item: item, gainLabel: gainLabel, band: band, divider: divider, fadeRects: fadeRects))
            let previousTitle: CGRect? = item.previousTitleOrigin.map {
                item.headerRect.offsetBy(dx: $0 - item.headerRect.minX, dy: 0).intersection(body)
            }.flatMap { $0.isEmpty ? nil : $0 }
            return HeaderPixels(id: item.id, hidden: item.headerHidden, mode: item.headerMode,
                rect: item.headerRect.intersection(body), previousTitle: previousTitle, name: item.name!,
                blackTitle: band != nil || (selected.contains(item.id) ? item.selectedBlackTitle : item.blackTitle), selectionBand: band, stackedOverlap: item.stackedOverlap, gainMask: item.exposedGainRanges, divider: divider, gain: item.gain, pan: item.pan,
                phase: item.phaseInverted, muted: item.muted, hasFX: item.hasFX, bypass: item.fxBypassed,
                editable: item.editable, midi: item.midiEditable, text: item.textEditable, fadeRects: fadeRects, fadeCurves: [item.fadeInCurve, item.fadeInSCurve, item.fadeOutCurve, item.fadeOutSCurve], wave: item.waveLFO)
        }
        let prepared = PreparedHeaderProjection(key: key,
            pixels: HeaderProjection(viewport: body, headers: headers), drawings: drawings)
        preparedHeaderProjection = prepared
        return prepared
    }
    @discardableResult private func invalidateHeaderProjectionIfNeeded() -> Bool {
        guard !(fullHeaderDisplayPending && needsDisplay) else { return false }
        let space = headerCoordinates(for: coordinates)
        if selectionRect != nil || heldItemGuide != nil || itemLayout.hasElasticPoints ||
            drawnHeaderProjection != headerProjection(viewport: space.viewport, origin: space.origin) {
            fullHeaderDisplayPending = true
            needsDisplay = true
            return true
        }
        return false
    }
    private func timelinePoint(_ event: NSEvent) -> CGPoint {
        timelinePoint(atWindowPoint: event.locationInWindow)
    }
    private func timelinePoint(atWindowPoint location: CGPoint) -> CGPoint {
        let point = convert(location, from: nil)
        let space = coordinates
        return CGPoint(x: point.x - space.viewport.minX + space.origin.x, y: point.y - space.viewport.minY + space.origin.y)
    }
    private func hitItem(at point: CGPoint) -> GridSelectionItem? {
        let rowItems = candidates(in: CGRect(x: point.x - 10, y: point.y, width: 20, height: 0))
        if itemViewOptions.contains(.volumeLine) {
            let inside = rowItems.filter { $0.rect.contains(point) }
            if inside.count > 1, let owner = inside.enumerated().max(by: { lhs, rhs in
                if selected.contains(lhs.element.id) != selected.contains(rhs.element.id) { return selected.contains(rhs.element.id) }
                return (lhs.element.clipIndex ?? lhs.offset) < (rhs.element.clipIndex ?? rhs.offset)
            })?.element {
                let candidate = positionedHeader(owner)
                if candidate.gainLineContains(point) { return candidate }
                let masks = GridSelectionItem.gainVisibility(inside, selected: selected)
                if var front = inside.max(by: { ($0.clipIndex ?? 0) < ($1.clipIndex ?? 0) }) {
                    front.exposedGainRanges = masks[front.id]
                    return positionedHeader(front)
                }
            }
        }
        if let front = rowItems.filter({ $0.stacked && $0.rect.contains(point) }).max(by: { ($0.clipIndex ?? -1) < ($1.clipIndex ?? -1) }) { return positionedHeader(front) }
        if let inside = rowItems.first(where: { $0.rect.contains(point) }) { return positionedHeader(inside) }
        return rowItems.filter { $0.resizeSide(at: point) != nil }.min {
            min(abs(point.x - $0.rect.minX), abs(point.x - $0.rect.maxX)) <
            min(abs(point.x - $1.rect.minX), abs(point.x - $1.rect.maxX))
        }.map(positionedHeader)
    }
    func sharedBoundary(at point: CGPoint) -> (left: UUID, right: UUID)? {
        let nearby = candidates(in: CGRect(x: point.x - 7, y: point.y, width: 14, height: 0))
        for left in nearby where left.resizable && selected.contains(left.id) && abs(left.rect.maxX - point.x) <= 6 {
            for right in nearby where right.id != left.id && right.resizable && selected.contains(right.id) && right.trackIndex == left.trackIndex && right.laneIndex == left.laneIndex {
                guard selected.count == 2 || (left.teleprompterText && right.teleprompterText),
                      itemLayout.sharesBoundary(left: left.id, right: right.id),
                      abs(left.rect.minY - right.rect.minY) < 0.01,
                      point.y > max(left.rect.minY, right.rect.minY) + min(Self.sharedBoundaryHeaderInset, min(left.rect.height, right.rect.height) / 2),
                      point.y < min(left.rect.maxY, right.rect.maxY) else { continue }
                return (left.id, right.id)
            }
        }
        return nil
    }
    private static let sharedBoundaryHeaderInset: CGFloat = GridSelectionItem.bodyInset + 2
    @discardableResult func handlePointerEvent(_ event: NSEvent) -> Bool {
        guard !interactionBlocked, !NativeTimelineInputGate.shared.isBlocked(window), event.window === window, window != nil, window?.attachedSheet == nil,
              !isHiddenOrHasHiddenAncestor else { return false }
        let down = event.type == .leftMouseDown || event.type == .rightMouseDown
        if down {
            let point = convert(event.locationInWindow, from: nil)
            // Hosting can keep an obsolete input view attached during layout.
            // Its monitor must never intercept a click outside its visible area.
            guard bounds.contains(point), visibleRect.contains(point) else { return false }
            let viewport = coordinates.viewport
            guard viewport.contains(point), point.y >= viewport.minY + headerHeight else { return false }
            if let host = window?.contentView,
               NativeTimelineOverlayInputRegistration.hit(in: host, point: event.locationInWindow) != nil { return false }
            if activeButton == nil, extraBodyHit?(event.locationInWindow) != nil { return false }
            // The local monitor consumes this click before NSWindow can make
            // itself key. Selecting an item in a background document must also
            // bring its keyboard shortcuts back from the previous tool window.
            NativeTimelineKeyboardFocus.activate(window: window, responder: self)
            activeButton = event.buttonNumber
        } else if activeButton != event.buttonNumber { return false }
        switch event.type {
        case .leftMouseDown: mouseDown(with: event)
        case .leftMouseDragged: mouseDragged(with: event)
        case .leftMouseUp: activeButton = nil; mouseUp(with: event)
        case .rightMouseDown: rightMouseDown(with: event)
        case .rightMouseDragged: rightMouseDragged(with: event)
        case .rightMouseUp: activeButton = nil; rightMouseUp(with: event)
        default: return false
        }
        return true
    }
    func timelineInputGateChanged(blocked: Bool) {
        guard blocked else { return }
        elasticDrag = nil
        proMarquee = false; proLoop = false; pendingProTool = nil
        stopSelectionScroll()
        if let id = draggedItem, isItemMove { move?(id, .zero, .nan, true) }
        if let drag = waveDrag { editWave?(drag.item.id, drag.start, false); waveDrag = nil; preparedHeaderProjection = nil }
        if let fadeItem {
            if let sCurve = fadeItem.sCurve { fadeShape?(fadeItem.item.id, fadeItem.left, sCurve, sCurve ? fadeItem.item.curve(fadeItem.left).sCurve : fadeItem.item.curve(fadeItem.left).curvature, false) }
            else { fade?(fadeItem.item.id, fadeItem.left, fadeItem.left ? fadeItem.item.fadeIn : fadeItem.item.fadeOut, false) }
        }
        fadeItem = nil; liveFade = nil
        heldItemGuide = nil
        pendingSeek = nil
        // A modal opened during a press must not leave a latent mouse-up action.
        activeButton = nil; anchor = nil; selectionRect = nil; contextItem = nil
        draggedItem = nil; hasDragged = false; movingAllowed = false
        pendingShiftSelection = nil
        pressedHeader = nil; headerPressCancelled = false; gainItem = nil; panItem = nil; liveHeaderPan = nil; resizingLeft = nil
        needsDisplay = true
    }
    func timelinePendingClickCancelled() {
        guard activeButton == 0, !hasDragged else { return }
        heldItemGuide = nil
        pendingSeek = nil
        pendingShiftSelection = nil
        pendingProTool = nil
        // Keep ownership of mouse-up so it cannot activate another view after
        // the viewport has moved. Existing item/gain/edge drags still commit.
        draggedItem = nil; movingAllowed = false; resizingLeft = nil; gainItem = nil; panItem = nil; liveHeaderPan = nil; fadeItem = nil; liveFade = nil
        pressedHeader = nil; headerPressCancelled = false
    }
    override var acceptsFirstResponder: Bool { true }
    private var collapseSelectionOnRelease: UUID?
    override func mouseDown(with event: NSEvent) {
        // This view consumes native clicks before later event monitors run.
        // Report the editing area before selecting the item's owning track.
        deletedHeldElastic = false
        stopSelectionScroll()
        proMarquee = false; proLoop = false; pendingProTool = nil
        collapseSelectionOnRelease = nil
        pendingShiftSelection = nil
        pointerDown?(event)
        if window?.firstResponder !== self { window?.makeFirstResponder(self) }
        heldItemGuide = nil
        pendingSeek = nil
        elasticDrag = nil
        dragStart = event.locationInWindow
        let timeline = timelinePoint(event)
        sharedResize = nil
        draggedItem = nil; hasDragged = false; movingAllowed = false; resizingLeft = nil; gainItem = nil; panItem = nil; liveHeaderPan = nil; fadeItem = nil; liveFade = nil
        pressedHeader = nil; headerPressCancelled = false
        let tool = proTools ? ProGridTool.current : .select
        guard let item = hitItem(at: timeline) else {
            if tool.appliesToTrack {
                pendingProTool = (tool, nil, timeline)
                return
            }
            if createMIDI != nil && !event.modifierFlags.intersection([.command,.control]).isEmpty { midiStart = timeline; return }
            if proTools && tool == .select {
                beginAreaGesture(timeline, event: event)
                proMarquee = true
            }
            if !proTools, seekOnPress?() == true {
                soughtOnPress = true
                seek?(timeline.x, event.modifierFlags.contains(.shift))
            }
            pendingSeek = timeline; return
        }
        itemPressed?()
        if item.stacked, let row = item.trackIndex, event.modifierFlags.contains(.option), let front = cycleStack?(row, timeline.x / pixelsPerSecond) {
            selected = [front]; selectionChanged?(selected)
            needsDisplay = true
            return
        }
        if tool != .select {
            pendingProTool = (tool, item.id, timeline)
            return
        }
        if item.resizable, let hit = item.elasticGeometry.hit(timeline) {
            Self.heldElasticView = self
            deletedHeldElastic = false
            elasticDrag = ElasticDrag(item: item, index: hit.index, position: item.elasticPoints[hit.index].position,
                rateRight: hit.right, preservePositions: event.modifierFlags.contains(.shift), reset: event.clickCount == 2)
            (hit.right == nil ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).set()
            needsDisplay = true
            return
        }
        if event.modifierFlags.contains(.shift), let rect = item.fxRect, rect.contains(timeline) {
            pressedHeader = (item.id, rect, .fx); return
        }
        if event.modifierFlags.contains(.shift) {
            // Defer range selection until mouse-up. Movement turns this same
            // press into a free item move or edge resize.
            pendingShiftSelection = (item.id, event.modifierFlags.contains(.command))
            resizingLeft = item.resizeSide(at: timeline)
            heldItemGuide = item.rect
            movingAllowed = item.movable
            draggedItem = item.id; dragStart = event.locationInWindow; dragOrigin = timeline
            return
        }
        if let pair = sharedBoundary(at: timeline) {
            sharedResize = pair; draggedItem = pair.left; dragOrigin = timeline
            resizingLeft = false; heldItemGuide = item.rect
            return
        }
        if let wave = item.waveLFO, tool == .select {
            let points = item.wavePoints(wave)
            if let hit = points.indices.dropFirst().dropLast().min(by: {
                hypot(points[$0].x - timeline.x, points[$0].y - timeline.y) < hypot(points[$1].x - timeline.x, points[$1].y - timeline.y)
            }), hypot(points[hit].x - timeline.x, points[hit].y - timeline.y) <= 6 {
                waveDrag = (item, hit, wave, wave)
                return
            }
        }
        if let shape = item.fadeShape(at: timeline) {
            if event.clickCount == 2 { fadeShape?(item.id, shape.left, shape.sCurve, shape.sCurve ? 1 : 0, true); return }
            fadeItem = (item, shape.left, shape.sCurve); draggedItem = item.id; return
        }
        if let left = item.fadeSide(at: timeline) {
            if event.clickCount == 2 { fade?(item.id, left, 0, true); return }
            fadeItem = (item, left, nil); draggedItem = item.id; dragStart = event.locationInWindow
            return
        }
        if item.textEditable && event.clickCount == 2 { editText?(item.id); return }
        if item.midiEditable && event.clickCount == 2 { editMIDI?(item.id); return }
        if let rect = item.editRect, rect.contains(timeline) {
            pressedHeader = (item.id, rect, .editText); dragStart = event.locationInWindow; return
        } else if let rect = item.phaseRect, rect.contains(timeline) {
            pressedHeader = (item.id, rect, .phase); dragStart = event.locationInWindow; return
        } else if item.panKnobRect?.contains(timeline) == true {
            guard !itemPanLocked else { return }
            if event.clickCount == 2 { pan?(item.id, 0, true); return }
            panItem = item; draggedItem = item.id; dragStart = event.locationInWindow
            valueTooltipPoint = convert(event.locationInWindow, from: nil); return
        } else if item.gainKnobRect?.contains(timeline) == true || item.gainLineContains(timeline) {
            guard !itemVolumeLocked else { return }
            draggingGainLine = item.gainLineContains(timeline)
            if event.clickCount == 2 { gain?(item.id, 1, true); return }
            gainItem = item; draggedItem = item.id; dragStart = event.locationInWindow
            valueTooltipPoint = convert(event.locationInWindow, from: nil); return
        } else if let rect = item.fxRect, rect.contains(timeline) {
            pressedHeader = (item.id, rect, .fx); dragStart = event.locationInWindow; return
        } else if let rect = item.muteRect, rect.contains(timeline) {
            guard !itemMuteLocked else { return }
            pressedHeader = (item.id, rect, .mute); dragStart = event.locationInWindow; return
        } else { resizingLeft = item.resizeSide(at: timeline) }
        heldItemGuide = item.rect
        pendingSeek = timeline
        let additive = !event.modifierFlags.intersection([.command, .control]).isEmpty
        if additive {
            if selected.contains(item.id) { selected.remove(item.id) } else { selected.insert(item.id) }
        } else { collapseSelectionOnRelease = item.id }
        selectionAnchor = additive && !selected.contains(item.id) ? selected.first : item.id
        if additive { selectionChanged?(selected) }
        movingAllowed = item.movable
        draggedItem = item.id; dragStart = event.locationInWindow; dragOrigin = timeline
    }
    override func mouseDragged(with event: NSEvent) {
        if var drag = waveDrag {
            drag.live = drag.item.draggedWave(drag.start, handle: drag.handle, point: timelinePoint(event))
            waveDrag = drag
            preparedHeaderProjection = nil
            needsDisplay = true
            editWave?(drag.item.id, drag.live, false)
            return
        }
        if var drag = elasticDrag {
            let point = timelinePoint(event)
            if drag.rateRight != nil {
                drag.down = dragStart.y - event.locationInWindow.y
                drag.preservePositions = event.modifierFlags.contains(.shift)
                elasticDrag = drag
                needsDisplay = true
            } else if abs(event.locationInWindow.x - dragStart.x) >= 2, drag.item.rect.width > 0 {
                let raw = (point.x - drag.item.rect.minX) / drag.item.rect.width
                let snapped = event.modifierFlags.contains(.shift) ? raw : snapElastic?(drag.item.id, raw) ?? raw
                drag.position = drag.item.elasticPoints.constrainedElasticPosition(index: drag.index, proposed: snapped)
                elasticDrag = drag
                needsDisplay = true
            }
            return
        }
        if proMarquee { rightMouseDragged(with: event); return }
        if pendingProTool != nil { return }
        if let draggedItem, !selected.contains(draggedItem), hypot(event.locationInWindow.x - dragStart.x, event.locationInWindow.y - dragStart.y) >= 3 {
            selected = [draggedItem]; selectionChanged?(selected)
        }
        if let start = midiStart {
            let point = timelinePoint(event)
            selectionRect = CGRect(x: min(start.x, point.x), y: start.y - 10, width: max(1, abs(point.x - start.x)), height: 20)
            needsDisplay = true; return
        }
        if hypot(event.locationInWindow.x - dragStart.x, event.locationInWindow.y - dragStart.y) >= 3 { pendingSeek = nil }
        if pressedHeader != nil {
            if hypot(event.locationInWindow.x - dragStart.x, event.locationInWindow.y - dragStart.y) >= 3 {
                headerPressCancelled = true
            }
            return
        }
        guard let id = draggedItem else { return }
        let start = convert(dragStart, from: nil), current = convert(event.locationInWindow, from: nil)
        let translation = CGSize(width: current.x - start.x, height: current.y - start.y)
        guard hasDragged || hypot(translation.width, translation.height) >= 3 else { return }
        hasDragged = true
        if gainItem != nil || panItem != nil { valueTooltipPoint = current }
        if let fadeItem {
            if let sCurve = fadeItem.sCurve {
                let value = fadeItem.item.draggingFadeShape(left: fadeItem.left, sCurve: sCurve, delta: translation.width)
                liveFade = (id, fadeItem.left, value, sCurve); fadeShape?(id, fadeItem.left, sCurve, value, false)
            } else {
                let seconds = fadeItem.item.draggingFade(left: fadeItem.left, delta: translation.width)
                liveFade = (id, fadeItem.left, seconds, nil); fade?(id, fadeItem.left, seconds, false)
            }
            needsDisplay = true
        }
        else if let pair = sharedResize { resizeShared?(pair.left, pair.right, translation.width, false) }
        else if let resizingLeft { resize?(id, resizingLeft, translation.width, false) }
        else if let panItem {
            let value = panItem.draggingPan(by: translation.height)
            liveHeaderPan = (id, value); needsDisplay = true
            pan?(id, value, false)
        }
        else if let gainItem {
            let value = gainItem.draggingGain(by: translation.height, line: draggingGainLine)
            liveHeaderGain = (id, value); needsDisplay = true
            gain?(id, value, false)
        }
        else if movingAllowed {
            edgePointerInWindow = event.locationInWindow
            updateItemMove(ended: false)
            startEdgeScroll()
        }
    }
    private var isItemMove: Bool {
        draggedItem != nil && hasDragged && movingAllowed && resizingLeft == nil &&
            gainItem == nil && panItem == nil && fadeItem == nil && pressedHeader == nil
    }
    private func updateItemMove(ended: Bool) {
        guard let id = draggedItem, isItemMove else { return }
        let point = timelinePoint(atWindowPoint: edgePointerInWindow)
        let translation = CGSize(width: point.x - dragOrigin.x, height: point.y - dragOrigin.y)
        let inside = coordinates.viewport.contains(convert(edgePointerInWindow, from: nil))
        move?(id, translation, ended && !inside ? .nan : point.y, ended)
    }
    override func mouseUp(with event: NSEvent) {
        if let drag = waveDrag {
            waveDrag = nil
            preparedHeaderProjection = nil
            needsDisplay = true
            editWave?(drag.item.id, drag.live, true)
            return
        }
        if let drag = elasticDrag {
            elasticDrag = nil
            needsDisplay = true
            refreshPointerCursor()
            if let right = drag.rateRight {
                let down = dragStart.y - event.locationInWindow.y
                if abs(down) >= 2 || drag.reset {
                    adjustElasticRate?(drag.item.id, drag.index, right, down, event.modifierFlags.contains(.shift), drag.reset, drag.item.elasticPoints)
                }
            } else if drag.position != drag.item.elasticPoints[drag.index].position {
                moveElasticPoint?(drag.item.id, drag.index, drag.position, drag.item.elasticPoints)
            }
            return
        }
        if let pendingProTool {
            self.pendingProTool = nil
            if hypot(event.locationInWindow.x-dragStart.x,event.locationInWindow.y-dragStart.y) < 3 {
                if let item = pendingProTool.item {
                    selected = [item]; selectionChanged?(selected)
                    applyProTool?(pendingProTool.tool, item, pendingProTool.point.x)
                } else {
                    applyTrackTool?(pendingProTool.tool, pendingProTool.point.y)
                }
            }
            return
        }
        if proMarquee {
            rightMouseDragged(with: event)
            let dragged = selectionRect != nil
            proMarquee = false; anchor = nil; selectionRect = nil
            if dragged { needsDisplay = true; pendingSeek = nil; stopSelectionScroll(); return }
        }
        stopSelectionScroll()
        if let pending = pendingShiftSelection, !hasDragged {
            let released = convert(event.locationInWindow, from: nil)
            if bounds.contains(released), visibleRect.contains(released), coordinates.viewport.contains(released),
               !interactionBlocked, !NativeTimelineInputGate.shared.isBlocked(window), window?.attachedSheet == nil,
               hypot(event.locationInWindow.x - dragStart.x, event.locationInWindow.y - dragStart.y) < 3 {
                let anchor = selectionAnchor.flatMap { selected.contains($0) ? $0 : nil }
                    ?? itemLayout.items.first(where: { selected.contains($0.id) })?.id ?? pending.item
                let range = itemLayout.selectionRange(from: anchor, to: pending.item, selected: selected)
                selected = pending.additive ? selected.union(range) : range
                selectionAnchor = range.contains(anchor) ? anchor : pending.item
                selectionChanged?(selected)
                if !pending.additive { seek?(dragOrigin.x, true) }
            }
            pendingShiftSelection = nil
            draggedItem = nil; movingAllowed = false; resizingLeft = nil; heldItemGuide = nil
            collapseSelectionOnRelease = nil; pendingSeek = nil; needsDisplay = true
            return
        }
        pendingShiftSelection = nil
        if !hasDragged {
            if let id = collapseSelectionOnRelease { selected = [id]; selectionChanged?(selected) }
            else if draggedItem == nil, pendingSeek != nil, pressedHeader == nil {
                if !selected.isEmpty { selected.removeAll(); needsDisplay = true }
                selectionChanged?([])
            }
        }
        collapseSelectionOnRelease = nil
        if let start = midiStart {
            let end = timelinePoint(event).x
            midiStart = nil; selectionRect = nil; needsDisplay = true
            if abs(end - start.x) >= 3 { createMIDI?(CGPoint(x:min(start.x,end),y:start.y),abs(end-start.x)) }
            return
        }
        heldItemGuide = nil
        let click = pendingSeek
        pendingSeek = nil
        if let header = pressedHeader {
            pressedHeader = nil
            let stillAvailable = item(id: header.id).map { header.control == .editText ? $0.textEditable : $0.editable } ?? false
            let activate = !headerPressCancelled && header.rect.contains(timelinePoint(event)) && stillAvailable
            headerPressCancelled = false
            // The native monitor consumes this mouse-up. A sheet opened here
            // cannot receive the release that activated its originating FX button.
            if activate {
                switch header.control {
                case .phase: phase?(header.id)
                case .mute: if !itemMuteLocked { mute?(header.id) }
                case .fx: fx?(header.id, event.modifierFlags.contains(.option))
                case .editText: editText?(header.id)
                }
            }
            return
        }
        if let click, !hasDragged,
           hypot(event.locationInWindow.x - dragStart.x, event.locationInWindow.y - dragStart.y) < 3,
           !interactionBlocked, !NativeTimelineInputGate.shared.isBlocked(window), window?.attachedSheet == nil {
            let released = convert(event.locationInWindow, from: nil), viewport = coordinates.viewport
            if bounds.contains(released), visibleRect.contains(released), viewport.contains(released), released.y >= viewport.minY + headerHeight {
                selectRow?(click.y)
                if !soughtOnPress { seek?(click.x, event.modifierFlags.contains(.shift)) }
            }
        }
        if let id = draggedItem, hasDragged {
            let start = convert(dragStart, from: nil), current = convert(event.locationInWindow, from: nil)
        let translation = CGSize(width: current.x - start.x, height: current.y - start.y)
            if let fadeItem {
                if let sCurve = fadeItem.sCurve { fadeShape?(id, fadeItem.left, sCurve, fadeItem.item.draggingFadeShape(left: fadeItem.left, sCurve: sCurve, delta: translation.width), true) }
                else { fade?(id, fadeItem.left, fadeItem.item.draggingFade(left: fadeItem.left, delta: translation.width), true) }
            }
            else if let pair = sharedResize { resizeShared?(pair.left, pair.right, translation.width, true) }
            else if let resizingLeft { resize?(id, resizingLeft, translation.width, true) }
            else if let panItem { pan?(id, panItem.draggingPan(by: translation.height), true) }
            else if let gainItem { gain?(id, gainItem.draggingGain(by: translation.height, line: draggingGainLine), true) }
            else if movingAllowed {
                edgePointerInWindow = event.locationInWindow
                updateItemMove(ended: true)
            }
        }
        if draggedItem != nil || liveHeaderPan != nil || liveHeaderGain != nil || valueTooltipPoint != nil || liveFade != nil {
            needsDisplay = true
        }
        draggedItem = nil; hasDragged = false; movingAllowed = false; gainItem = nil; panItem = nil; liveHeaderPan = nil; liveHeaderGain = nil; valueTooltipPoint = nil; fadeItem = nil; liveFade = nil
        sharedResize = nil
        refreshValueTooltip(event)
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        updateCursorCoverage()
        // inVisibleRect follows clipping and geometry changes in AppKit.
        // Replacing it on every follow-scroll invalidates cursor tracking
        // throughout the window without changing this area's coverage.
        if trackingAreas.isEmpty {
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeAlways, .inVisibleRect], owner: self))
        }
    }
    private var cursorCoverage: CGRect?
    private var bodyCursorRect: CGRect {
        let space = coordinates
        let body = space.viewport.intersection(bounds).intersection(visibleRect)
        let top = max(body.minY, space.viewport.minY + headerHeight)
        return CGRect(x: body.minX, y: top, width: body.width, height: max(0, body.maxY - top))
    }
    private func updateCursorCoverage() {
        let content = bodyCursorRect
        guard cursorCoverage != content else { return }
        cursorCoverage = content
        window?.invalidateCursorRects(for: self)
    }
    override func resetCursorRects() {
        guard !interactionBlocked, !NativeTimelineInputGate.shared.isBlocked(window), window?.attachedSheet == nil else { return }
        let content = bodyCursorRect
        cursorCoverage = content
        guard content.width > 0, content.height > 0 else { return }
        addCursorRect(content, cursor: .arrow)
        // The automatic tracking area owns item-specific cursors through
        // cursorUpdate/mouseMoved. Registering every item edge, knob and button
        // again on each playback scroll duplicated that hit-testing work.
    }
    private static let fadeInCursor = fadeCursor(left: true)
    private static let fadeOutCursor = fadeCursor(left: false)
    private static func fadeCursor(left: Bool) -> NSCursor {
        let image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { _ in
            let path = NSBezierPath()
            path.move(to: NSPoint(x: 3, y: left ? 3 : 13))
            path.curve(to: NSPoint(x: 13, y: left ? 13 : 3),
                       controlPoint1: NSPoint(x: 7, y: left ? 3 : 13),
                       controlPoint2: NSPoint(x: 8, y: left ? 13 : 3))
            path.lineCapStyle = .round
            NSColor(srgbRed: 84/255, green: 1, blue: 147/255, alpha: 1).setStroke(); path.lineWidth = 3; path.stroke()
            NSColor.white.setStroke(); path.lineWidth = 1.5; path.stroke()
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: 8, y: 8))
    }
    func pointerCursor(at point: CGPoint) -> NSCursor {
        if sharedBoundary(at: point) != nil { return Self.sharedBoundaryCursor }
        guard let item = hitItem(at: point) else { return .arrow }
        if item.resizable, let hit = item.elasticGeometry.hit(point) { return hit.right == nil ? .resizeLeftRight : .resizeUpDown }
        if let left = item.fadeSide(at: point) { return left ? Self.fadeInCursor : Self.fadeOutCursor }
        if item.fadeShape(at: point) != nil { return .crosshair }
        if item.panKnobRect?.contains(point) == true { return itemPanLocked ? .arrow : .resizeUpDown }
        if item.gainKnobRect?.contains(point) == true || item.gainLineContains(point) { return itemVolumeLocked ? .arrow : .resizeUpDown }
        if item.muteRect?.contains(point) == true { return itemMuteLocked ? .arrow : .pointingHand }
        if item.fxRect?.contains(point) == true || item.editRect?.contains(point) == true { return .pointingHand }
        return item.resizeSide(at: point) != nil ? .resizeLeftRight : .arrow
    }
    private static let sharedBoundaryCursor: NSCursor = {
        let image = NSImage(size: NSSize(width: 24, height: 24), flipped: false) { _ in
            let path = NSBezierPath()
            path.move(to: NSPoint(x: 12, y: 3)); path.line(to: NSPoint(x: 12, y: 21))
            path.move(to: NSPoint(x: 2, y: 12)); path.line(to: NSPoint(x: 22, y: 12))
            for (tip, base) in [(2.0, 6.0), (22.0, 18.0)] {
                path.move(to: NSPoint(x: base, y: 8)); path.line(to: NSPoint(x: tip, y: 12)); path.line(to: NSPoint(x: base, y: 16))
            }
            NSColor.black.setStroke(); path.lineWidth = 4; path.stroke()
            NSColor.white.setStroke(); path.lineWidth = 2; path.stroke()
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: 12, y: 12))
    }()
    private func refreshPointerCursor(_ event: NSEvent? = nil) {
        guard let window, window.attachedSheet == nil,
              !interactionBlocked, !NativeTimelineInputGate.shared.isBlocked(window),
              !isHiddenOrHasHiddenAncestor, activeButton == nil else { return }
        let windowPoint = event?.locationInWindow ?? window.mouseLocationOutsideOfEventStream
        if extraBodyHit?(windowPoint) is AutomationLaneView {
            if NSCursor.current !== NSCursor.crosshair { NSCursor.crosshair.set() }
            return
        }
        let point = convert(windowPoint, from: nil)
        let space = coordinates
        guard bounds.contains(point), visibleRect.contains(point), space.viewport.contains(point),
              point.y >= space.viewport.minY + headerHeight else { return }
        let desired = pointerCursor(at: CGPoint(x: point.x - space.viewport.minX + space.origin.x,
                                               y: point.y - space.viewport.minY + space.origin.y))
        // Consult AppKit's actual cursor: another control or app activation can
        // replace it while the pointer stays over the same timeline target.
        if NSCursor.current !== desired { desired.set() }
    }
    private func refreshValueTooltip(_ event: NSEvent) {
        guard gainItem == nil, panItem == nil else { return }
        let point = convert(event.locationInWindow, from: nil)
        let space = coordinates
        let timeline = CGPoint(x: point.x - space.viewport.minX + space.origin.x,
                               y: point.y - space.viewport.minY + space.origin.y)
        var label: String?
        if !interactionBlocked, space.viewport.contains(point), let item = hitItem(at: timeline) {
            if item.gainKnobRect?.contains(timeline) == true || item.gainLineContains(timeline) {
                label = "Volume: \(item.gainLabel)"
            } else if item.panKnobRect?.contains(timeline) == true {
                label = "Pan: \(item.panLabel)"
            }
        }
        if hoverValueTooltip != label || (label != nil && valueTooltipPoint != point) {
            hoverValueTooltip = label
            valueTooltipPoint = label == nil ? nil : point
            needsDisplay = true
        }
    }
    override func mouseMoved(with event: NSEvent) { refreshPointerCursor(event); refreshValueTooltip(event) }
    override func mouseEntered(with event: NSEvent) { refreshPointerCursor(event); refreshValueTooltip(event) }
    override func cursorUpdate(with event: NSEvent) { refreshPointerCursor(event) }
    override func mouseExited(with event: NSEvent) {
        if gainItem == nil, panItem == nil, hoverValueTooltip != nil || valueTooltipPoint != nil {
            hoverValueTooltip = nil; valueTooltipPoint = nil; needsDisplay = true
        }
        if NSCursor.current !== NSCursor.arrow { NSCursor.arrow.set() }
    }
    override func rightMouseDown(with event: NSEvent) {
        stopSelectionScroll()
        pointerDown?(event)
        window?.makeFirstResponder(self)
        proLoop = proTools
        let point = timelinePoint(event)
        if hitItem(at: point) != nil { itemPressed?() }
        beginAreaGesture(point, event: event)
    }
    private func beginAreaGesture(_ point: CGPoint, event: NSEvent) {
        anchor = point
        anchorInWindow = event.locationInWindow
        edgePointerInWindow = event.locationInWindow
        additive = !event.modifierFlags.intersection([.shift, .command, .control]).isEmpty
        baseSelection = additive ? selected : []
        selectionRect = nil
    }
    override func rightMouseDragged(with event: NSEvent) {
        guard let anchor else { return }
        edgePointerInWindow = event.locationInWindow
        if proLoop {
            if abs(event.locationInWindow.x-anchorInWindow.x) >= 3 {
                setLoopArea?(anchor.x,timelinePoint(event).x)
            }
            return
        }
        guard selectionRect != nil || hypot(event.locationInWindow.x-anchorInWindow.x, event.locationInWindow.y-anchorInWindow.y) >= 3 else { return }
        updateMarqueeSelection()
        startEdgeScroll()
    }
    private func startEdgeScroll() {
        if selectionScrollTimer == nil {
            lastSelectionScrollTime = ProcessInfo.processInfo.systemUptime
            let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let now = ProcessInfo.processInfo.systemUptime
                    self.advanceSelectionScroll(elapsed: now - self.lastSelectionScrollTime)
                    self.lastSelectionScrollTime = now
                }
            }
            selectionScrollTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
    }
    private func stopSelectionScroll() {
        selectionScrollTimer?.invalidate(); selectionScrollTimer = nil
    }
    private func updateMarqueeSelection() {
        guard let anchor else { return }
        let space = coordinates, pointer = convert(edgePointerInWindow, from: nil)
        let point = CGPoint(
            x: min(space.viewport.maxX, max(space.viewport.minX, pointer.x)) - space.viewport.minX + space.origin.x,
            y: min(space.viewport.maxY, max(space.viewport.minY + headerHeight, pointer.y)) - space.viewport.minY + space.origin.y)
        // Keep the initial document anchor when scrolling reveals more rows.
        // Only drawing is clipped to the viewport, never the selection itself.
        let top = min(anchor.y, point.y)
        let rect = CGRect(x: min(anchor.x, point.x), y: top,
            width: max(1, abs(point.x - anchor.x)), height: max(1, abs(point.y - anchor.y)))
        selectionRect = rect
        let next = baseSelection.union(candidates(in: rect).lazy.filter { $0.rect.intersects(rect) }.map(\.id))
        if selected != next { selected = next; selectionChanged?(next) }
        needsDisplay = true
    }
    func advanceSelectionScroll(elapsed: TimeInterval) {
        let marquee = activeButton != nil && anchor != nil && selectionRect != nil
        let itemMove = activeButton == 0 && isItemMove
        guard marquee || itemMove,
              window != nil, window?.attachedSheet == nil, !interactionBlocked,
              !NativeTimelineInputGate.shared.isBlocked(window), !isHiddenOrHasHiddenAncestor else {
            stopSelectionScroll(); return
        }
        // A lock/deletion delivered during the gesture must stop both the
        // preview and scrolling, even if the pointer is held motionless.
        if itemMove, let id = draggedItem, item(id: id)?.movable != true {
            move?(id, .zero, .nan, true)
            draggedItem = nil; movingAllowed = false; hasDragged = false
            heldItemGuide = nil; stopSelectionScroll(); needsDisplay = true
            return
        }
        var scrolls: [NSScrollView] = [], parent = superview
        while let view = parent {
            if let scroll = view as? NSScrollView { scrolls.append(scroll) }
            parent = view.superview
        }
        guard let horizontal = scrolls.first, let vertical = scrolls.last, horizontal !== vertical else { return }
        let viewport = coordinates.viewport, pointer = convert(edgePointerInWindow, from: nil)
        func velocity(_ value: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat {
            let band = min(28, max(1, (high - low) / 3))
            if value < low + band { return -600 * min(1, max(0, (low + band - value) / band)) }
            if value > high - band { return 600 * min(1, max(0, (value - high + band) / band)) }
            return 0
        }
        let dt = CGFloat(min(0.05, max(0, elapsed)))
        func scroll(_ view: NSScrollView, horizontal axis: Bool, delta: CGFloat) -> Bool {
            guard delta != 0 else { return false }
            let clip = view.contentView
            var origin = clip.bounds.origin
            if axis {
                let rect = clip.documentRect
                origin.x = min(max(rect.minX, origin.x + delta), max(rect.minX, rect.maxX - clip.bounds.width))
            }
            else { origin.y = min(max(0, origin.y + delta), max(0, clip.documentRect.height - clip.bounds.height)) }
            guard origin != clip.bounds.origin else { return false }
            (view as? NativeTimelineSelectionScrollHost)?.prepareSelectionScroll(to: origin, horizontal: axis)
            clip.scroll(to: origin); view.reflectScrolledClipView(clip)
            return true
        }
        let movedX = scroll(horizontal, horizontal: true, delta: velocity(pointer.x, viewport.minX, viewport.maxX) * dt)
        let movedY = scroll(vertical, horizontal: false, delta: velocity(pointer.y, viewport.minY + headerHeight, viewport.maxY) * dt)
        if movedX || movedY {
            if marquee { updateMarqueeSelection() }
            else { updateItemMove(ended: false) }
        }
    }
    override func rightMouseUp(with event: NSEvent) {
        guard let anchor else { return }
        rightMouseDragged(with: event)
        let loopDragged = proLoop && abs(event.locationInWindow.x-anchorInWindow.x) >= 3
        proLoop = false
        stopSelectionScroll()
        if selectionRect == nil && !loopDragged {
            contextItem = candidates(in: CGRect(origin: anchor, size: .zero)).first { $0.rect.contains(anchor) }?.id
            if let contextItem {
                if !selected.contains(contextItem) { selected = [contextItem]; selectionChanged?(selected) }
                guard item(id: contextItem)?.contextActions == true || selected.contains(where: { id in
                    guard let item = item(id: id) else { return false }
                    return item.editable && item.audioExportable
                }) else {
                    self.anchor = nil; selectionRect = nil; needsDisplay = true
                    return
                }
                let menu = itemContextMenu(for: contextItem)
                NSMenu.popUpContextMenu(menu, with: event, for: self)
            } else {
                if !additive { selected.removeAll(); selectionChanged?([]) }
            }
        }
        self.anchor = nil; selectionRect = nil; needsDisplay = true
    }
    var separateAudio: ((UUID) -> Void)?
    var canSeparateAudio: ((UUID) -> Bool)?
    var toggleClickDouble: ((UUID) -> Void)?
    var fileLocation: ((UUID) -> URL?)?
    @objc private func revealContextFile() {
        guard selected.count == 1, let contextItem, let url = fileLocation?(contextItem) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
    @objc private func toggleContextClickDouble() {
        if let contextItem { toggleClickDouble?(contextItem) }
    }
    @objc private func openWaveLFO() {
        if let contextItem { addWave?(contextItem) }
    }
    @objc private func insertContextARA(_ sender: NSMenuItem) {
        guard let contextItem, let plugin = sender.representedObject as? String else { return }
        insertARA?(contextItem, plugin)
    }
    func itemContextMenu(for contextItem: UUID) -> NSMenu {
        self.contextItem = contextItem
        let menu = NSMenu()
        if let title = freezeItemTitle?(contextItem) {
            let entry = NSMenuItem(title: title, action: #selector(freezeContextItems), keyEquivalent: "")
            entry.target = self; menu.addItem(entry)
        }
        if let doubled = item(id: contextItem)?.clickDouble {
            let rate = NSMenuItem(title: doubled ? "1x" : "2x", action: #selector(toggleContextClickDouble), keyEquivalent: "")
            rate.target = self; menu.addItem(rate)
        }
        if selected.count == 1, item(id: contextItem)?.midiEditable == true || fileLocation?(contextItem) != nil {
            let rename = NSMenuItem(title: "Editar nome", action: #selector(renameContextItem), keyEquivalent: "")
            rename.target = self; menu.addItem(rename); menu.addItem(.separator())
        }
        if selected.count == 1, fileLocation?(contextItem) != nil {
            let reveal = NSMenuItem(title: JarasLocalization.string("Open file location"), action: #selector(revealContextFile), keyEquivalent: "")
            reveal.target = self; menu.addItem(reveal); menu.addItem(.separator())
        }
        let source = fileLocation?(contextItem)
        let fileRate = source.map { !["png", "jpg", "jpeg", "gif", "heic", "heif", "tif", "tiff", "bmp", "webp", "avif"].contains($0.pathExtension.lowercased()) } ?? false
        if item(id: contextItem)?.rateEditable == true || item(id: contextItem)?.midiEditable == true || fileRate {
            let rate = NSMenuItem(title: JarasLocalization.string("Config rate"), action: #selector(configureRateSelection), keyEquivalent: "")
            rate.target = self; menu.addItem(rate)
        }
        if item(id: contextItem)?.audioExportable == true {
            let entry = NSMenuItem(title: WaveLFOEnvelope.name, action: #selector(openWaveLFO), keyEquivalent: "")
            entry.target = self
            menu.addItem(entry)
            if selected == [contextItem], let choices = araChoices?(contextItem), !choices.isEmpty {
                let submenu = NSMenu(title: "Insert ARA2")
                for choice in choices {
                    let option = NSMenuItem(title: choice.title, action: #selector(insertContextARA(_:)), keyEquivalent: "")
                    option.target = self
                    option.representedObject = choice.id
                    submenu.addItem(option)
                }
                let option = NSMenuItem(title: "Insert ARA2", action: nil, keyEquivalent: "")
                option.submenu = submenu
                menu.addItem(option)
            }
        }
        if item(id: contextItem)?.midiEditable == true {
            let muted = selectedMIDIItems.allSatisfy(\.muted)
            let toggle = NSMenuItem(title: JarasLocalization.string(muted ? "Unmute items" : "Mute items"), action: #selector(muteMIDISelection), keyEquivalent: "")
            toggle.target = self; menu.addItem(toggle)
            for (channels, title) in [(1, "Convert To Audio Mono"), (2, "Convert To Audio Stereo")] {
                let option = NSMenuItem(title: JarasLocalization.string(title), action: #selector(freezeMIDISelection(_:)), keyEquivalent: "")
                option.tag = channels; option.target = self; menu.addItem(option)
            }
            let glue = NSMenuItem(title: JarasLocalization.string("Unify items"), action: #selector(glueSelection), keyEquivalent: "")
            glue.target = self; menu.addItem(glue)
            if item(id: contextItem)?.hasFX == true {
                let effect = NSMenuItem(title: "FX", action: #selector(openContextFX), keyEquivalent: "")
                effect.target = self; menu.addItem(effect)
            }
            if selected.count == 1 {
                let export = NSMenuItem(title: "Exportar MIDI", action: #selector(exportContextMIDI), keyEquivalent: "")
                export.target = self; menu.addItem(.separator()); menu.addItem(export)
                let sheet = NSMenuItem(title: JarasLocalization.string("Export Sheet Music"), action: #selector(exportContextSheetMusic), keyEquivalent: "")
                sheet.target = self; menu.addItem(sheet)
            }
            return menu
        } else if item(id: contextItem)?.contextActions == true {
                let item = NSMenuItem(title: JarasLocalization.string("Criar região do item"), action: #selector(createContextRegion), keyEquivalent: "")
                item.target = self; menu.addItem(item)
                let freeze = NSMenuItem(title: JarasLocalization.string("Re-render"), action: #selector(reRenderSelection), keyEquivalent: "")
                freeze.target = self; menu.addItem(freeze)
                let glue = NSMenuItem(title: JarasLocalization.string("Unify items"), action: #selector(glueSelection), keyEquivalent: "")
                glue.target = self; menu.addItem(glue)
                let tuner = NSMenuItem(title: "Tuner", action: #selector(tuneSelection), keyEquivalent: "")
                tuner.target = self; tuner.isEnabled = canTune(); menu.addItem(tuner)
                if selected.count == 1, canSeparateAudio?(contextItem) == true {
                    let separation = NSMenuItem(title: "Separation audio", action: #selector(separateContextAudio), keyEquivalent: "")
                    separation.target = self; menu.addItem(separation)
                }
                let normalize = NSMenuItem(title: JarasLocalization.string("Normalize…"), action: #selector(normalizeSelection), keyEquivalent: "")
                normalize.target = self; menu.addItem(normalize)
                let reset = NSMenuItem(title: JarasLocalization.string("Reset rate"), action: #selector(resetRateSelection), keyEquivalent: "")
                reset.target = self; menu.addItem(reset)
                if let source = fileLocation?(contextItem),
                   !["png", "jpg", "jpeg", "gif", "heic", "heif", "tif", "tiff", "bmp", "webp", "avif"].contains(source.pathExtension.lowercased()) {
                    let duration = NSMenuItem(title: JarasLocalization.string("Reset duration"), action: #selector(resetDurationSelection), keyEquivalent: "")
                    duration.target = self; menu.addItem(duration)
                }
                if self.item(id: contextItem)?.editable == true {
                    menu.addItem(.separator())
                    for (mode, title) in [(4,"Swap - LR"), (1,"Convert Mono - L"), (2,"Convert Mono - R"), (3,"Convert Mono L-R"), (0,"Stereo")] {
                        let option = NSMenuItem(title: JarasLocalization.string(title), action: #selector(convertSelection(_:)), keyEquivalent: "")
                        option.tag = mode; option.target = self; menu.addItem(option)
                    }
                }
        }
        let audioItems = selected.compactMap { item(id: $0) }.filter(\.editable)
        if !audioItems.isEmpty {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            let muted = audioItems.allSatisfy(\.muted)
            let toggle = NSMenuItem(title: JarasLocalization.string(muted ? "Unmute items" : "Mute items"), action: #selector(muteSelection), keyEquivalent: "")
            toggle.target = self; menu.addItem(toggle)
        }
        menu.addItem(.separator())
        let export = NSMenuItem(title: JarasLocalization.string("Export Audio"), action: #selector(exportSelection), keyEquivalent: "")
        export.target = self
        export.isEnabled = selected.contains { item(id: $0)?.audioExportable == true }
        menu.addItem(export)
        if let action = videoAction?(selected) {
            let video = NSMenuItem(title: JarasLocalization.string(action.title), action: #selector(exportVideoSelection), keyEquivalent: "")
            video.target = self
            menu.addItem(video)
        }
        menu.autoenablesItems = false
        return menu
    }
    @objc private func renameContextItem() { if selected.count == 1, let contextItem { renameItem?(contextItem) } }
    @objc private func exportContextMIDI() { if selected.count == 1, let contextItem { exportMIDI?(contextItem) } }
    @objc private func exportContextSheetMusic() { if selected.count == 1, let contextItem { exportSheetMusic?(contextItem) } }
    @objc private func separateContextAudio() {
        guard selected.count == 1, let contextItem, canSeparateAudio?(contextItem) == true else { return }
        separateAudio?(contextItem)
    }
    @objc private func editContextMIDI() { if let contextItem { editMIDI?(contextItem) } }
    @objc private func openContextFX() { if let contextItem { fx?(contextItem, false) } }
    private var selectedMIDIItems: [GridSelectionItem] {
        selected.compactMap { item(id: $0) }.filter { $0.editable && $0.midiEditable }
    }
    @objc private func muteMIDISelection() {
        let items = selectedMIDIItems, muted = !selectedMIDIItems.allSatisfy(\.muted)
        for item in items where item.muted != muted { mute?(item.id) }
    }
    @objc private func freezeContextItems() {
        if let contextItem { freezeItem?(contextItem, selected) }
    }
    @objc private func freezeMIDISelection(_ sender: NSMenuItem) {
        let ids = Set(selectedMIDIItems.map(\.id))
        if !ids.isEmpty { freezeMIDI?(ids, sender.tag) }
    }
    @objc private func muteSelection() {
        let audioItems = selected.compactMap { item(id: $0) }.filter(\.editable)
        let muted = !audioItems.allSatisfy(\.muted)
        for item in audioItems where item.muted != muted { mute?(item.id) }
    }
    @objc private func exportVideoSelection() { exportVideo?(selected) }
    @objc private func exportSelection() {
        let audio = Set(selected.filter { item(id: $0)?.audioExportable == true })
        if !audio.isEmpty { export?(audio) }
    }
    @objc private func tuneSelection() {
        guard canTune() else { return }
        let ids = Set(selected.filter { item(id: $0).map { $0.audioExportable && !$0.midiEditable } == true })
        if !ids.isEmpty { tuner?(ids) }
    }
    @objc private func reRenderSelection() { reRender?(selected) }
    @objc private func glueSelection() {
        let ids = Set(selected.filter { item(id: $0).map { $0.editable && ($0.audioExportable || $0.midiEditable) } == true })
        if !ids.isEmpty { glue?(ids) }
    }
    @objc private func convertSelection(_ sender: NSMenuItem) { convert?(selected, sender.tag) }
    @objc private func resetRateSelection() { resetRate?(selected) }
    @objc private func resetDurationSelection() { resetDuration?(selected) }
    @objc private func configureRateSelection() { configureRate?(selected) }
    @objc private func normalizeSelection() {
        let ids = selected.isEmpty ? contextItem.map { Set([$0]) } ?? [] : selected
        normalize?(ids)
    }
    @objc private func createContextRegion() { if let contextItem { createRegion?(contextItem) } }
    override func draw(_ dirtyRect: NSRect) {
        let space = coordinates
        let headerSpace = headerCoordinates(for: space)
        let headers = prepareHeaderProjection(viewport: headerSpace.viewport, origin: headerSpace.origin)
        drawHeaders(headers)
        fullHeaderDisplayPending = false
        let visibleHeaders = headers.pixels.viewport.intersection(visibleRect)
        if !visibleHeaders.isEmpty && dirtyRect.contains(visibleHeaders) {
            drawnHeaderProjection = headers.pixels
        } else if !visibleHeaders.isEmpty, drawnHeaderProjection != headers.pixels, !headerRepairScheduled {
            // A partial repaint can contain the new projection while the rest of the
            // backing still contains the previous scroll position. Repair after this draw.
            headerRepairScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.headerRepairScheduled = false
                self.invalidateHeaderProjectionIfNeeded()
            }
        }
        let dx = space.viewport.minX - space.origin.x, dy = space.viewport.minY - space.origin.y
        // This input surface sits above the pinned ruler and tempo envelope.
        // Items scrolled beneath them stay hidden there with their waveforms
        // and titles, so their overlays may only paint the body below.
        let body = CGRect(x: space.viewport.minX, y: space.viewport.minY + headerHeight,
                          width: space.viewport.width, height: max(0, space.viewport.height - headerHeight))
        if itemLayout.hasElasticPoints {
            for item in candidates(in: body.offsetBy(dx: -dx, dy: -dy)) where !item.elasticPoints.isEmpty {
                var rect = item.rect.offsetBy(dx: dx, dy: dy)
                var points = item.elasticPoints
                var reference = item.elasticReferenceRate
                let drag = elasticDrag.flatMap { $0.item.id == item.id ? $0 : nil }
                if let drag {
                    let preview = drag.preview()
                    points = preview.points
                    reference /= preview.ratio
                    rect.size.width = max(2, (rect.width + 2) * preview.ratio - 2)
                }
                if let ctx = NSGraphicsContext.current?.cgContext {
                    ElasticOverlayGeometry(rect: rect, points: points, referenceRate: reference)
                        .draw(in: ctx, visible: dirtyRect.intersection(body), active: drag?.index)
                }
            }
        }
        if let point = valueTooltipPoint {
            let label: String?
            if let item = gainItem {
                let value = liveHeaderGain?.value ?? item.gain
                label = "Volume: \(value <= 0 ? "−∞ dB" : String(format: "%+.1f dB", 20 * log10(value)))"
            } else if let item = panItem {
                let value = liveHeaderPan?.value ?? item.pan
                let percent = Int((abs(value) * 100).rounded())
                label = "Pan: \(percent == 0 ? "Center" : "\(value < 0 ? "L" : "R")-\(percent)%")"
            } else { label = hoverValueTooltip }
            if let label {
                let font = NSFont.systemFont(ofSize: 12, weight: .semibold)
                let width = max(96, ceil((label as NSString).size(withAttributes: [.font: font]).width) + 18)
                let rect = CGRect(x: min(max(4, point.x + 12), max(4, bounds.maxX - width - 4)),
                                  y: min(max(4, point.y - 30), max(4, bounds.maxY - 26)), width: width, height: 22)
                GridSelectionHeaderControls.drawValueTooltip(label, in: rect)
            }
        }
        if let heldItemGuide {
            let guide = itemGuide ?? heldItemGuide
            let lines = NSBezierPath()
            for boundary in [guide.minX - 1, guide.maxX + 1] {
                let x = boundary + space.viewport.minX - space.origin.x
                lines.move(to: CGPoint(x: x, y: space.viewport.minY + headerHeight))
                lines.line(to: CGPoint(x: x, y: space.viewport.maxY))
            }
            NSColor.yellow.setStroke()
            lines.lineWidth = 1
            lines.stroke()
        }
        guard let timelineRect = selectionRect else { return }
        let rect = timelineRect.offsetBy(dx: dx, dy: dy)
        // Auto-scroll can carry the anchor beneath the header; keep the band below it.
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSBezierPath(rect: body).addClip()
        NSColor.systemGreen.withAlphaComponent(0.12).setFill()
        NSBezierPath(rect: rect).fill()
        NSColor.systemGreen.withAlphaComponent(0.9).setStroke()
        let border = NSBezierPath(rect: rect.insetBy(dx: 0.5, dy: 0.5)); border.lineWidth = 1; border.stroke()
    }
    private func drawItemFades(_ item: GridSelectionItem, visibleRects: [CGRect?]) {
        if let wave = item.waveLFO, let context = NSGraphicsContext.current?.cgContext {
            let points = item.wavePoints(wave)
            if !points.isEmpty {
                context.saveGState()
                context.clip(to: item.rect)
                context.setStrokeColor(NSColor.systemTeal.cgColor)
                context.setFillColor(NSColor.systemTeal.cgColor)
                context.setLineWidth(1.5)
                context.addLines(between: points)
                context.strokePath()
                for point in points.dropFirst().dropLast() {
                    context.fillEllipse(in: CGRect(x: point.x - 3, y: point.y - 3, width: 6, height: 6))
                }
                context.restoreGState()
            }
        }
        if let context = NSGraphicsContext.current?.cgContext {
            item.drawFadeControls(in: context, visibleRects: visibleRects)
        }
    }
    private func drawHeaders(_ projection: PreparedHeaderProjection) {
        NSGraphicsContext.saveGraphicsState()
        let context = NSGraphicsContext.current!.cgContext
        context.clip(to: projection.pixels.viewport)
        defer { NSGraphicsContext.restoreGraphicsState() }
        var nextTitles: [VisibleTitleKey: GridSelectionHeaderText.Title] = [:]
        nextTitles.reserveCapacity(visibleTitles.count)
        defer { visibleTitles = nextTitles }
        for drawing in projection.drawings {
                let item = drawing.item
                if let band = drawing.band, !band.isEmpty {
                    context.saveGState()
                    context.clip(to: band)
                    let radius: CGFloat = item.rect.width < 20 ? 0 : 3
                    context.addPath(CGPath(roundedRect: item.rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
                    let color = GridSelectionItem.stackedHeaderColor
                    if item.stackedOverlap && !selected.contains(item.id) {
                        // Opaque ink from the front header covers prior titles
                        // only inside the band. The waveform surface stays shared.
                        context.setFillColor(red: CGFloat((color >> 16) & 255) / 255, green: CGFloat((color >> 8) & 255) / 255,
                                             blue: CGFloat(color & 255) / 255, alpha: 1)
                    } else {
                        context.setFillColor(gray: GridSelectionItem.selectedHeaderWhite, alpha: 1)
                    }
                    context.fillPath()
                    context.restoreGState()
                }
                let black = drawing.band != nil || (selected.contains(item.id) ? item.selectedBlackTitle : item.blackTitle)
                if let divider = drawing.divider {
                    let pixel = 1 / max(1, window?.backingScaleFactor ?? 1)
                    let y = (divider.maxY / pixel).rounded() * pixel - pixel
                    context.setFillColor(CGColor(gray: black ? 0 : 1, alpha: GridSelectionItem.headerDividerOpacity))
                    context.fill(CGRect(x: divider.minX, y: y, width: divider.width, height: pixel))
                }
                if item.viewOptions?.contains(.volumeLine) == true {
                    item.drawGainLine(in: context, color: NSColor(JarasTheme.green).cgColor)
                }
                let headerCoverage = item.headerMode == .titleOnly ? item.rect : item.headerRect
                if !headerCoverage.intersects(context.boundingBoxOfClipPath) {
                    drawItemFades(item, visibleRects: drawing.fadeRects)
                    continue
                }
                if let rect = item.muteRect {
                    GridSelectionHeaderControls.button(in: rect, muted: item.muted, context: context)
                    GridSelectionHeaderText.mute.drawCentered(in: rect.insetBy(dx: 1, dy: 0))
                }
                if let rect = item.fxRect {
                    GridSelectionHeaderControls.button(in: rect, context: context)
                    GridSelectionHeaderText.fx(hasEffects: item.hasFX, bypassed: item.fxBypassed)
                        .drawCentered(in: rect.insetBy(dx: 1, dy: 0))
                }
                if let rect = item.editRect {
                    GridSelectionHeaderControls.backgroundColor.setFill(); rect.fill()
                    GridSelectionHeaderText.edit.draw(in: rect.insetBy(dx: 1, dy: 0))
                }
                if let rect = item.gainKnobRect {
                    GridSelectionHeaderControls.knob(in: rect, position: item.gainPosition, context: context)
                }
                if let rect = item.phaseRect {
                    GridSelectionHeaderControls.phase(in: rect, inverted: item.phaseInverted, context: context)
                }
                if let rect = item.panKnobRect {
                    GridSelectionHeaderControls.knob(in: rect, position: (item.pan + 1) / 2, pan: true, context: context)
                }
                if let rect = item.panLabelRect {
                    GridSelectionHeaderText.gain(item.panLabel).draw(in: rect.insetBy(dx: 1, dy: 0))
                }
                if let rect = item.gainLabelRect(text: drawing.gainLabel) { GridSelectionHeaderText.gain(drawing.gainLabel ?? item.gainLabel).draw(in: rect.insetBy(dx: 1, dy: 0)) }
                let titleInset = item.headerTitleInset(gainLabel: drawing.gainLabel)
                let nameRect = CGRect(x: item.headerRect.minX + titleInset + 4, y: item.rect.minY + 1,
                                      width: max(0, item.headerRect.width - titleInset - 8), height: min(GridSelectionItem.headerHeight - 1, item.rect.height - 1))
                if nameRect.width >= 10, item.name?.isEmpty == false {
                    let key = VisibleTitleKey(name: item.name ?? "", black: black)
                    let title = nextTitles[key] ?? visibleTitles[key] ?? GridSelectionHeaderText.title(key.name, black: key.black)
                    nextTitles[key] = title
                    context.saveGState()
                    context.clip(to: item.rect)
                    if let previous = item.previousTitleOrigin {
                        var leading = nameRect
                        leading.origin.x = previous + titleInset + 4
                        if leading.maxX <= nameRect.minX { title.draw(in: leading) }
                    }
                    title.draw(in: nameRect)
                    context.restoreGState()
                }
                drawItemFades(item, visibleRects: drawing.fadeRects)
        }
    }
}
#endif

#if os(macOS)
extension GridSelectionView: TimelineGridKeyboardTarget {}
#endif
