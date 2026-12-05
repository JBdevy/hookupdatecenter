#if os(iOS)
import SwiftUI
import UIKit

enum IpadItemHeaderKnob {
    static func draw(in rect: CGRect, position: Double, pan: Bool = false, context: CGContext) {
        let center = CGPoint(x: rect.midX, y: rect.midY), radius: CGFloat = min(5, rect.height/2-1)
        context.setFillColor(UIColor.black.cgColor)
        context.fillEllipse(in: CGRect(x: center.x-radius,y: center.y-radius,width: radius*2,height: radius*2))
        let ink = pan ? UIColor(red: 0.75, green: 0.50, blue: 1, alpha: 1) : UIColor(red: 0.2, green: 1, blue: 0.55, alpha: 1)
        context.setLineWidth(1.3); context.setLineCap(.round); context.setStrokeColor(ink.cgColor)
        context.addArc(center: center,radius: radius,startAngle: .pi*0.75,endAngle: .pi*2.25,clockwise: false); context.strokePath()
        let angle = CGFloat.pi*0.75 + CGFloat(min(1,max(0,position)))*CGFloat.pi*1.5
        context.move(to: center); context.addLine(to: CGPoint(x: center.x+cos(angle)*radius,y: center.y+sin(angle)*radius)); context.strokePath()
    }
}
struct IpadItemMixTooltipAnchor: UIViewRepresentable {
    let text: String?
    func makeUIView(context: Context) -> Anchor { Anchor() }
    func updateUIView(_ view: Anchor, context: Context) { view.text = text; view.refresh() }
    static func dismantleUIView(_ view: Anchor, coordinator: ()) { view.label.removeFromSuperview() }
    final class Anchor: UIView {
        var text: String?
        let label = UILabel()
        override init(frame: CGRect) {
            super.init(frame: frame); isUserInteractionEnabled = false
            label.isUserInteractionEnabled = false; label.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
            label.textColor = .white; label.backgroundColor = UIColor(white: 0.06,alpha: 0.96)
            label.textAlignment = .center; label.layer.cornerRadius = 4; label.clipsToBounds = true
        }
        required init?(coder: NSCoder) { fatalError() }
        override func didMoveToWindow() { super.didMoveToWindow(); refresh() }
        override func layoutSubviews() { super.layoutSubviews(); refresh() }
        func refresh() {
            guard let text, let window else { label.removeFromSuperview(); return }
            label.text = text
            if label.superview !== window { window.addSubview(label) }
            let size = label.sizeThatFits(CGSize(width: 180,height: 28)), width = size.width+14, height: CGFloat = 26
            let anchor = convert(bounds,to: window)
            let y = anchor.minY >= height+window.safeAreaInsets.top+6 ? anchor.minY-height-5 : anchor.maxY+5
            label.frame = CGRect(x: min(max(window.safeAreaInsets.left+4,anchor.midX-width/2),window.bounds.maxX-width-window.safeAreaInsets.right-4),
                y: min(y,window.bounds.maxY-height-window.safeAreaInsets.bottom-4),width: width,height: height)
            window.bringSubviewToFront(label)
        }
    }
}

/// Weakly registered headers follow the exact native viewport without
/// rebuilding the waveform or publishing scroll positions through SwiftUI.
final class IpadItemHeaderViewport: UIScrollView {
    private let headers = NSHashTable<IpadItemHeaderControl>.weakObjects()
    func registerHeader(_ header: IpadItemHeaderControl) { headers.add(header) }
    func unregisterHeader(_ header: IpadItemHeaderControl) { headers.remove(header) }
    func refreshHeaders() {
        for header in headers.allObjects { header.viewportDidScroll() }
    }
}

enum IpadItemMixParameter { case gain, pan }

/// Uses the desktop header geometry, including name priority when zooming out.
struct IpadItemHeader: UIViewRepresentable {
    let clip: AudioClip
    let editable: Bool
    let textEditable: Bool
    let interactionID: UUID
    var itemTitle: String? = nil
    var gainMask: [Range<CGFloat>]? = nil
    var pinsToViewport = true
    var sourceStartOffset: CGFloat = 0
    var sourceEndOffset: CGFloat = 0
    var titleOnly = false
    var headersHidden = false
    @AppStorage(GridSelectionItem.ViewOptions.key) private var options = GridSelectionItem.ViewOptions.defaults.rawValue
    var mixLocks = TimelineItemControlLocks()
    var blackTitle = false
    let mix: (IpadItemMixParameter, Double, Bool, Bool) -> Void
    let mute: () -> Void
    let phase: () -> Void
    let fx: () -> Void
    let menu: () -> Void
    @Environment(\.isEnabled) private var enabled
    func makeUIView(context: Context) -> IpadItemHeaderControl { IpadItemHeaderControl() }
    func updateUIView(_ view: IpadItemHeaderControl, context: Context) {
        view.interactionID = interactionID
        view.clip = clip; view.itemTitle = itemTitle; view.editable = editable; view.textEditable = textEditable
        view.gainMask = gainMask
        view.pinsToViewport = pinsToViewport; view.sourceStartOffset = sourceStartOffset
        view.sourceEndOffset = sourceEndOffset; view.titleOnly = titleOnly
        view.headersHidden = headersHidden
        view.options = .init(rawValue: options)
        view.mixLocks = mixLocks; view.blackTitle = blackTitle
        view.mix = mix; view.mute = mute; view.phase = phase; view.fx = fx; view.menu = menu
        view.isEnabled = enabled; view.setNeedsDisplay()
    }
    static func dismantleUIView(_ view: IpadItemHeaderControl, coordinator: ()) { view.cancelTracking(with: nil) }
}

final class IpadItemHeaderControl: UIControl {
    var clip = AudioClip(id: UUID(), name: "", startTime: 0, duration: 0) {
        didSet { if oldValue.id != clip.id { cancelTracking(with: nil) }; refreshTooltip() }
    }
    var interactionID: UUID? {
        didSet { if oldValue != interactionID { cancelTracking(with: nil) } }
    }
    override var isEnabled: Bool {
        didSet { if !isEnabled && oldValue { cancelTracking(with: nil) } }
    }
    var editable = true {
        didSet { if !editable && oldValue { cancelTracking(with: nil) } }
    }
    var textEditable = false
    var blackTitle = false
    var mixLocks = TimelineItemControlLocks() {
        didSet {
            if mixLocks != oldValue, let hit = activeGesture?.hit, isLocked(hit) {
                cancelTracking(with: nil); setNeedsDisplay()
            }
        }
    }
    private func isLocked(_ hit: Hit) -> Bool {
        switch hit {
        case .gain, .gainLine: return mixLocks.volume
        case .pan: return mixLocks.pan
        case .mute: return mixLocks.mute
        default: return false
        }
    }
    var gainMask: [Range<CGFloat>]? = nil
    var pinsToViewport = true
    var itemTitle: String?
    private var displayTitle: String { itemTitle ?? clip.name }
    var sourceStartOffset: CGFloat = 0
    var sourceEndOffset: CGFloat = 0
    var titleOnly = false
    var headersHidden = false
    var options = GridSelectionItem.ViewOptions()
    var mix: (IpadItemMixParameter, Double, Bool, Bool) -> Void = { _, _, _, _ in }
    var mute: () -> Void = {}
    var phase: () -> Void = {}
    var fx: () -> Void = {}
    var menu: () -> Void = {}
    private enum Hit { case gain, gainLine, pan, mute, phase, fx, edit }
    private var hovered: Hit?
    private var tooltip: UILabel?
    private var activeGesture: (hit: Hit, point: CGPoint, geometry: GridSelectionItem)?
    private weak var viewport: IpadItemHeaderViewport?
    private var measuredTitle: (text: String, width: CGFloat)?
    private var lastHeader: (rect: CGRect, previous: CGFloat?)?
    private var measuredTitleWidth: CGFloat {
        let text = displayTitle
        if let measuredTitle, measuredTitle.text == text { return measuredTitle.width }
        let width = (text as NSString).size(withAttributes: [
            .font: UIFont.systemFont(ofSize: GridSelectionItem.headerFontSize, weight: .semibold)
        ]).width
        measuredTitle = (text, width)
        return width
    }
    func viewportDidScroll() {
        guard !headersHidden, let viewport, viewport.bounds.intersects(convert(bounds, to: viewport)) else { return }
        let next = geometry
        if lastHeader?.rect != next.headerRect || lastHeader?.previous != next.previousTitleOrigin { setNeedsDisplay() }
    }
    private var geometry: GridSelectionItem {
        let sourceRect = pinsToViewport ? bounds : CGRect(x: -sourceStartOffset, y: bounds.minY,
            width: bounds.width + sourceStartOffset + sourceEndOffset, height: bounds.height)
        var item = GridSelectionItem(id: clip.id, rect: sourceRect, gain: clip.gain ?? 1,
            phaseInverted: clip.phaseInverted == true, pan: clip.pan ?? 0,
            editable: editable, midiEditable: clip.midi != nil, textEditable: textEditable,
            name: displayTitle, muted: clip.muted == true, hasFX: !(clip.fx?.inserted.isEmpty ?? true),
            fxBypassed: clip.fxBypassed == true)
        let titleWidth = measuredTitleWidth
        item.exposedGainRanges = gainMask
        if titleOnly {
            item.headerMode = .titleOnly
            item.viewOptions = options
            item.headerHidden = headersHidden
        }
        guard let viewport else {
            return titleOnly ? item.visibleLeftHeader(in: bounds, titleWidth: titleWidth, pinned: false) : item
        }
        let visible = convert(viewport.bounds, from: viewport)
        return item.visibleLeftHeader(in: visible, titleWidth: titleWidth, pinned: pinsToViewport)
    }
    private func bindViewport() {
        var ancestor = superview
        while let view = ancestor, !(view is IpadItemHeaderViewport) { ancestor = view.superview }
        let next = ancestor as? IpadItemHeaderViewport
        guard viewport !== next else { return }
        viewport?.unregisterHeader(self)
        viewport = next; next?.registerHeader(self)
        setNeedsDisplay()
    }
    override init(frame: CGRect) {
        super.init(frame: frame); isOpaque = false; backgroundColor = .clear
        isMultipleTouchEnabled = false
        addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hovered(_:))))
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layoutSubviews() { super.layoutSubviews(); bindViewport(); setNeedsDisplay() }
    override func didMoveToWindow() {
        super.didMoveToWindow(); bindViewport()
        if window == nil { hovered = nil; hideTooltip() }
    }
    @objc private func hovered(_ recognizer: UIHoverGestureRecognizer) {
        hovered = recognizer.state == .ended || recognizer.state == .cancelled ? nil : hit(recognizer.location(in: self))
        if activeGesture == nil { refreshTooltip() }
    }
    private func hideTooltip() { tooltip?.removeFromSuperview(); tooltip = nil }
    private func refreshTooltip() {
        guard isEnabled, editable, let target = activeGesture?.hit ?? hovered else { hideTooltip(); return }
        showTooltip(target, geometry: geometry)
    }
    private func showTooltip(_ target: Hit, geometry g: GridSelectionItem) {
        guard target == .gain || target == .gainLine || target == .pan, let window else { hideTooltip(); return }
        let rect = target == .gainLine ? g.gainLine : target == .gain ? g.gainKnobRect : g.panKnobRect
        guard let rect else { hideTooltip(); return }
        let label = tooltip ?? UILabel()
        if tooltip == nil {
            label.accessibilityIdentifier = "itemMixTooltip"
            label.isUserInteractionEnabled = false
            label.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
            label.textColor = .white; label.backgroundColor = UIColor(white: 0.06, alpha: 0.96)
            label.textAlignment = .center; label.layer.cornerRadius = 4; label.clipsToBounds = true
            tooltip = label; window.addSubview(label)
        }
        label.text = target == .pan ? g.panLabel : g.gainLabel
        let size = label.sizeThatFits(CGSize(width: 180, height: 28))
        let width = size.width + 14, height: CGFloat = 26
        let anchor = convert(rect, to: window)
        let y = anchor.minY >= height + window.safeAreaInsets.top + 6 ? anchor.minY - height - 5 : anchor.maxY + 5
        label.frame = CGRect(x: min(max(window.safeAreaInsets.left + 4, anchor.midX - width / 2), window.bounds.maxX - width - window.safeAreaInsets.right - 4),
                             y: min(y, window.bounds.maxY - height - window.safeAreaInsets.bottom - 4), width: width, height: height)
        window.bringSubviewToFront(label)
    }
    private func hit(_ point: CGPoint) -> Hit? {
        let g = geometry
        if g.gainKnobRect?.contains(point) == true || g.gainLabelRect?.contains(point) == true { return .gain }
        if g.gainLineContains(point) { return .gainLine }
        if g.panKnobRect?.contains(point) == true || g.panLabelRect?.contains(point) == true { return .pan }
        if g.muteRect?.contains(point) == true { return .mute }
        if g.phaseRect?.contains(point) == true { return .phase }
        if g.fxRect?.contains(point) == true { return .fx }
        if g.editRect?.contains(point) == true { return .edit }
        return nil
    }
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        isEnabled && bounds.contains(point) && hit(point) != nil
    }
    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        guard isEnabled, let hit = hit(touch.location(in: self)) else { return false }
        if event?.buttonMask.contains(.secondary) == true { menu(); return false }
        guard !isLocked(hit) else { return false }
        if touch.tapCount == 2, hit == .gain || hit == .gainLine || hit == .pan {
            mix(hit == .pan ? .pan : .gain, hit == .pan ? 0 : 1, true, false)
            return false
        }
        activeGesture = (hit, touch.location(in: self), geometry)
        refreshTooltip()
        return true
    }
    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        guard isEnabled, activeGesture != nil else { return false }
        updateMix(at: touch.location(in: self), finished: false)
        return true
    }
    private func updateMix(at point: CGPoint, finished: Bool) {
        guard let activeGesture else { return }
        let delta = point.y - activeGesture.point.y
        switch activeGesture.hit {
        case .gain, .gainLine:
            var preview = activeGesture.geometry
            preview.gain = preview.draggingGain(by: delta, line: activeGesture.hit == .gainLine)
            mix(.gain, preview.gain, finished, false); showTooltip(activeGesture.hit, geometry: preview)
        case .pan:
            var preview = activeGesture.geometry; preview.pan = preview.draggingPan(by: delta)
            mix(.pan, preview.pan, finished, false); showTooltip(.pan, geometry: preview)
        default: break
        }
    }
    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        guard let activeGesture else { return }
        let point = touch?.location(in: self) ?? activeGesture.point
        updateMix(at: point, finished: true)
        self.activeGesture = nil
        refreshTooltip()
        guard hit(point) == activeGesture.hit else { return }
        switch activeGesture.hit {
        case .mute: mute()
        case .phase: phase()
        case .fx: fx()
        case .edit: menu()
        default: break
        }
    }
    override func cancelTracking(with event: UIEvent?) {
        let previous = activeGesture; activeGesture = nil
        hovered = nil; hideTooltip()
        if let activeGesture = previous {
            if activeGesture.hit == .gain || activeGesture.hit == .gainLine { mix(.gain, activeGesture.geometry.gain, true, true) }
            if activeGesture.hit == .pan { mix(.pan, activeGesture.geometry.pan, true, true) }
        }
        super.cancelTracking(with: event)
    }
    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        guard !headersHidden else { lastHeader = nil; return }
        let g = geometry
        lastHeader = (g.headerRect, g.previousTitleOrigin)
        guard !g.headerHidden else { return }
        let titleInk: UIColor = blackTitle ? .black : .white
        let buttonFill = UIColor(TrackMixerButtonAppearance.normal)
        let mutedFill = UIColor(TrackMixerButtonAppearance.muted)
        func label(_ text: String, _ rect: CGRect?, color: UIColor = .white, centered: Bool = true) {
            guard let rect, rect.width > 0 else { return }
            let style = NSMutableParagraphStyle(); style.alignment = centered ? .center : .left
            style.lineBreakMode = .byTruncatingTail
            let font = UIFont.systemFont(ofSize: GridSelectionItem.headerFontSize, weight: .semibold)
            let line = CGRect(x: rect.minX, y: rect.midY - font.lineHeight / 2, width: rect.width, height: font.lineHeight)
            (text as NSString).draw(in: line, withAttributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
        }
        func button(_ rect: CGRect?, text: String, fill: UIColor? = nil, ink: UIColor = .white) {
            guard let rect else { return }
            (fill ?? buttonFill).setFill()
            context.addPath(TrackMixerButtonAppearance.path(in: rect))
            context.fillPath()
            label(text, rect, color: ink)
        }
        func knob(_ rect: CGRect?, position: Double, pan: Bool = false) {
            guard let rect else { return }
            IpadItemHeaderKnob.draw(in: rect,position: position, pan: pan, context: context)
        }
        knob(g.gainKnobRect, position: g.gainPosition); label(g.gainLabel, g.gainLabelRect)
        button(g.muteRect, text: g.viewOptions == nil ? "M" : "Mute", fill: g.muted ? mutedFill : nil)
        button(g.fxRect, text: "FX", ink: UIColor(TrackMixerButtonAppearance.fxText(hasEffects: g.hasFX, bypassed: g.fxBypassed)))
        if let phase = g.phaseRect {
            if g.phaseInverted { UIColor.systemYellow.setFill(); context.fill(phase) }
            context.setStrokeColor((g.phaseInverted ? UIColor.black : .white).cgColor); context.setLineWidth(1.1)
            let center = CGPoint(x: phase.midX, y: phase.midY)
            context.strokeEllipse(in: CGRect(x: center.x - 4.5, y: center.y - 4.5, width: 9, height: 9))
            context.move(to: CGPoint(x: center.x - 5.5, y: center.y + 5.5)); context.addLine(to: CGPoint(x: center.x + 5.5, y: center.y - 5.5)); context.strokePath()
        }
        knob(g.panKnobRect, position: g.panPosition, pan: true); label(g.panLabel, g.panLabelRect)
        button(g.editRect, text: JarasLocalization.string("Edit"))
        let titleRect = CGRect(x: g.headerRect.minX + g.titleInset, y: 0,
            width: max(0, g.headerRect.width - g.titleInset - 2), height: g.headerRect.height)
        if let previous = g.previousTitleOrigin {
            let leading = titleRect.offsetBy(dx: previous - g.headerRect.minX, dy: 0)
            if leading.maxX <= titleRect.minX { label(displayTitle, leading, color: titleInk, centered: false) }
        }
        label(displayTitle, titleRect, color: titleInk, centered: false)
    }
}
#endif
