import SwiftUI
#if os(macOS)
import AppKit
import CoreAudio
#else
import UIKit
#endif

private struct MatrixPatchRow: Equatable {
    let id: UUID?
    let number: String
    let name: String
    let color: UInt32
    let sends: Bool
    let master: Bool
    let outputs: [OutputPatch]
    let destinations: Set<UUID>
}
private struct MatrixPatchColumn: Equatable {
    let destination: MatrixPatchDestination
    let name: String
    let badge: String
    let color: UInt32
    let available: Bool
}
private struct MatrixPatchPresentation: Equatable {
    var rows: [MatrixPatchRow] = []
    var columns: [MatrixPatchColumn] = []
    func enabled(_ row: Int, _ column: Int) -> Bool {
        let r = rows[row], c = columns[column]
        switch c.destination {
        case .output(let patch): return c.available && (patch.firstChannel > 0 || r.master)
        case .track(let id): return r.sends && r.id != id
        }
    }
    func active(_ row: Int, _ column: Int) -> Bool {
        switch columns[column].destination {
        case .output(let patch): return rows[row].outputs.containsDestination(patch)
        case .track(let id): return rows[row].destinations.contains(id)
        }
    }
}

private struct MatrixPatchStroke {
    let start: (row: Int, column: Int)
    let end: (row: Int, column: Int)
    var steps: Int { max(abs(end.row - start.row), abs(end.column - start.column)) }
    func cell(at step: Int) -> (row: Int, column: Int) {
        let length = max(1, steps)
        func coordinate(_ a: Int, _ b: Int) -> Int {
            (a * (length - step) + b * step + length / 2) / length
        }
        return (coordinate(start.row, end.row), coordinate(start.column, end.column))
    }
    func contains(row: Int, column: Int) -> Bool {
        let major = abs(end.column - start.column) >= abs(end.row - start.row)
        let step = major ? abs(column - start.column) : abs(row - start.row)
        guard step <= steps else { return false }
        let point = cell(at: step)
        return point.row == row && point.column == column
    }
}

struct MatrixPatchView: View {
    @ObservedObject var show: ShowController
    var close: (() -> Void)? = nil
    #if os(iOS)
    @State private var diagonal = false
    #endif
    @ObservedObject private var audio = AudioDeviceSettings.shared
    @AppStorage("jaras.language") private var language = "en"
    @State private var search = ""
    @State private var hint = ""
    @State private var failure = ""
    @State private var cached = MatrixPatchPresentation()
    private var presentation: MatrixPatchPresentation {
        var result = cached
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty { result.rows.removeAll { !$0.name.localizedCaseInsensitiveContains(query) && $0.number != query } }
        return result
    }
    private func refresh() {
        let tracks = show.current?.tracks ?? []
        var result = MatrixPatchPresentation()
        var destinations: [UUID: Set<UUID>] = [:]
        for track in tracks {
            for id in track.routing?.transmitters.compactMap({ $0 }) ?? [] { destinations[track.id, default: []].insert(id) }
            for id in track.routing?.receives.compactMap({ $0 }) ?? [] { destinations[id, default: []].insert(track.id) }
            if let parent = track.parentTrackID, track.outputPatches.containsDestination(.masterGroup) { destinations[track.id, default: []].insert(parent) }
        }
        result.rows.append(MatrixPatchRow(id: nil, number: "M", name: "Main", color: 0x68df97,
            sends: false, master: false, outputs: show.snapshot.project.masterOutputPatches, destinations: []))
        for (index, track) in tracks.enumerated() where track.kind == .standard || track.kind == .click {
            result.rows.append(MatrixPatchRow(id: track.id, number: String(index + 1), name: track.name,
                color: track.color ?? 0x888888, sends: track.kind == .standard && track.role.rawValue != "vinhetas",
                master: track.role.rawValue != "vinhetas", outputs: track.outputPatches, destinations: destinations[track.id] ?? []))
        }
        result.columns.append(MatrixPatchColumn(destination: .output(.master), name: "Main", badge: "M", color: 0x68df97, available: true))
        var patches = OutputPatch.choices(channels: audio.channels, includeMaster: false)
        // Keep offline routes visible and removable after an interface disconnect.
        for row in result.rows { for patch in row.outputs where patch.firstChannel > 0 && !patches.containsDestination(patch) { patches.append(patch.destination) } }
        for patch in patches {
            let available = patch.firstChannel + patch.channelCount - 1 <= audio.channels
            let title = patch.channelCount == 2 ? "\(channelName(patch.firstChannel)) / \(channelName(patch.firstChannel + 1))" : channelName(patch.firstChannel)
            result.columns.append(MatrixPatchColumn(destination: .output(patch), name: available ? title : title + " · " + JarasLocalization.string("Unavailable"), badge: patch.title, color: 0x67b9ee, available: available))
        }
        for (index, track) in tracks.enumerated() where track.kind == .standard && track.role.rawValue != "vinhetas" {
            result.columns.append(MatrixPatchColumn(destination: .track(track.id), name: track.name, badge: String(index + 1), color: track.color ?? 0x888888, available: true))
        }
        cached = result
    }
    private func channelName(_ channel: Int) -> String {
        #if os(macOS)
        if let device = audio.devices.first(where: { $0.id == audio.selectedUID }), device.hardwareID != 0 {
            var address = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyElementName, mScope: kAudioDevicePropertyScopeOutput, mElement: UInt32(channel))
            var name: CFString = "" as CFString
            var size = UInt32(MemoryLayout<CFString>.size)
            if AudioObjectGetPropertyData(device.hardwareID, &address, 0, nil, &size, &name) == noErr, !(name as String).isEmpty { return name as String }
        }
        #endif
        return "Out \(channel)"
    }
    var body: some View {
        let model = presentation
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Matrix Patch").font(.system(size: 15, weight: .semibold))
                    Text(audio.deviceName).font(.system(size: 11)).foregroundColor(.secondary).lineLimit(1)
                }
                Spacer()
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass").foregroundColor(.secondary)
                    TextField(JarasLocalization.string("Search tracks"), text: $search).textFieldStyle(.plain)
                    if !search.isEmpty { Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain) }
                }.font(.system(size: 11)).padding(6).frame(width: 158).background(Color.black.opacity(0.35)).cornerRadius(5)
                #if os(iOS)
                Button { diagonal.toggle() } label: {
                    Image(systemName: "arrow.down.right")
                        .frame(width: 40, height: 40)
                }.foregroundStyle(diagonal ? JarasTheme.green : Color.secondary)
                    .accessibilityLabel("Diagonal").accessibilityAddTraits(diagonal ? .isSelected : [])
                if let close {
                    Button(action: close) { Image(systemName: "xmark").frame(width: 40, height: 40) }
                        .accessibilityLabel("Close")
                }
                #endif
            }.padding(7)
            #if os(iOS)
            NativeMatrixPatchCanvas(model: model, diagonal: diagonal, hint: { hint = $0 }, apply: apply)
                .padding(.horizontal, 8)
            #else
            MatrixPatchCanvas(model: model, hover: { hint = $0 }, apply: apply).padding(.horizontal, 8)
            #endif
            HStack(spacing: 8) {
                gestureHelp
                    .font(.system(size: 11)).foregroundColor(.secondary).lineLimit(2)
                Spacer(minLength: 0)
                if !failure.isEmpty || !hint.isEmpty {
                    Text(verbatim: failure.isEmpty ? hint : failure).font(.system(size: 11))
                        .foregroundColor(failure.isEmpty ? .secondary : .red).lineLimit(2)
                }
            }.frame(height: 27).padding(.horizontal, 8)
        }.background(Color(hex: 0x1e1f21)).foregroundColor(.white).preferredColorScheme(.dark)
            .environment(\.locale, Locale(identifier: language))
            .onAppear { refresh() }
            .onChange(of: show.projectRevision) { _ in refresh() }
            .onChange(of: show.current?.id) { _ in refresh() }
            .onChange(of: audio.channels) { _ in refresh() }
            .onChange(of: audio.selectedUID) { _ in refresh() }
            .onChange(of: audio.deviceName) { _ in refresh() }
            .onChange(of: language) { _ in refresh() }
    }
    private var gestureHelp: Text {
        #if os(iOS)
        return Text("Tap or drag to route. Scroll with two fingers. Use the diagonal button or hold Shift.")
        #else
        return Text("Drag along a row or column. Hold Shift and drag right to connect diagonally or left to disconnect.")
        #endif
    }
    private func apply(_ cells: [(UUID?, MatrixPatchDestination)], _ enabled: Bool) {
        guard !cells.isEmpty else { return }
        failure = ""
        let previous = show.projectRevision
        show.applyMatrixPatch(cells, enabled: enabled)
        if show.projectRevision == previous && !show.message.isEmpty { failure = JarasLocalization.string(show.message) }
    }
}

#if os(macOS)
private struct MatrixPatchCanvas: NSViewRepresentable {
    let model: MatrixPatchPresentation
    let hover: (String) -> Void
    let apply: ([(UUID?, MatrixPatchDestination)], Bool) -> Void
    func makeNSView(context: Context) -> MatrixPatchSurface { MatrixPatchSurface() }
    func updateNSView(_ view: MatrixPatchSurface, context: Context) {
        view.hover = hover; view.apply = apply
        if view.model != model { view.model = model; view.updateContent() }
    }
}

/// Only visible cells are painted. Headers stay fixed while either axis scrolls;
/// there is no SwiftUI button/view allocation for every routing intersection.
private final class MatrixPatchSurface: NSView {
    static let rowHeight: CGFloat = 20, columnWidth: CGFloat = 22, labelWidth: CGFloat = 158, headerHeight: CGFloat = 102
    var model = MatrixPatchPresentation()
    var hover: (String) -> Void = { _ in }
    var apply: ([(UUID?, MatrixPatchDestination)], Bool) -> Void = { _, _ in }
    var hotRow = -1, hotColumn = -1
    let scroll = NSScrollView()
    private lazy var cells = MatrixPatchDrawing(owner: self, area: .cells)
    private lazy var rows = MatrixPatchDrawing(owner: self, area: .rows)
    private lazy var columns = MatrixPatchDrawing(owner: self, area: .columns)
    private var observation: NSObjectProtocol?
    override var isFlipped: Bool { true }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
        scroll.hasHorizontalScroller = true; scroll.hasVerticalScroller = true
        // Keep a draggable scrollbar visible whenever destinations overflow,
        // including with a mouse and macOS' default auto-hidden scrollbars.
        scroll.autohidesScrollers = true; scroll.scrollerStyle = .legacy
        scroll.scrollerKnobStyle = .light
        scroll.drawsBackground = true; scroll.backgroundColor = NSColor(calibratedWhite: 0.075, alpha: 1)
        scroll.documentView = cells
        addSubview(scroll); addSubview(rows); addSubview(columns)
        scroll.contentView.postsBoundsChangedNotifications = true
        observation = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: .main) { [weak self] _ in
            self?.rows.needsDisplay = true; self?.columns.needsDisplay = true
            self?.setHover(row: -1, column: -1)
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit { if let observation { NotificationCenter.default.removeObserver(observation) } }
    override func layout() {
        super.layout()
        let left = min(Self.labelWidth, max(120, bounds.width * 0.3)), top = Self.headerHeight
        rows.frame = NSRect(x: 0, y: top, width: left, height: max(0, bounds.height - top))
        columns.frame = NSRect(x: left, y: 0, width: max(0, bounds.width - left), height: top)
        scroll.frame = NSRect(x: left, y: top, width: max(0, bounds.width - left), height: max(0, bounds.height - top))
        updateContent()
    }
    func updateContent() {
        cells.setFrameSize(NSSize(width: max(scroll.contentSize.width, CGFloat(model.columns.count) * Self.columnWidth), height: max(scroll.contentSize.height, CGFloat(model.rows.count) * Self.rowHeight)))
        for view in [cells, rows, columns, self] { view.needsDisplay = true }
    }
    override func draw(_ dirtyRect: NSRect) {
        NSColor(calibratedWhite: 0.12, alpha: 1).setFill(); bounds.fill()
        MatrixPatchDrawing.text(JarasLocalization.string("Sources"), NSRect(x: 14, y: Self.headerHeight - 30, width: rows.frame.width - 28, height: 24), color: .secondaryLabelColor, bold: true)
        MatrixPatchDrawing.text(JarasLocalization.string("Destinations →"), NSRect(x: 14, y: 12, width: rows.frame.width - 28, height: 24), color: .secondaryLabelColor)
    }
    func setHover(row: Int, column: Int) {
        guard row != hotRow || column != hotColumn else { return }
        DesktopIconTooltipWindow.shared.hide(owner: cells)
        hotRow = row; hotColumn = column
        cells.needsDisplay = true; rows.needsDisplay = true; columns.needsDisplay = true
        if model.rows.indices.contains(row), model.columns.indices.contains(column) {
            hover(model.rows[row].name + " > " + model.columns[column].name)
        } else { hover("") }
    }
}
private final class MatrixPatchDrawing: NSView {
    enum Area { case cells, rows, columns }
    weak var owner: MatrixPatchSurface?
    let area: Area
    private var tracking: NSTrackingArea?
    private var anchor: (row: Int, column: Int)?
    private var selection: MatrixPatchStroke?
    private var connects = false
    override var isFlipped: Bool { true }
    init(owner: MatrixPatchSurface, area: Area) { self.owner = owner; self.area = area; super.init(frame: .zero); clipsToBounds = true }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let next = NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect], owner: self)
        addTrackingArea(next); tracking = next
    }
    override func mouseMoved(with event: NSEvent) {
        guard let owner else { return }
        let point = convert(event.locationInWindow, from: nil), offset = owner.scroll.contentView.bounds.origin
        let row = Int((point.y + (area == .rows ? offset.y : 0)) / MatrixPatchSurface.rowHeight)
        let col = Int((point.x + (area == .columns ? offset.x : 0)) / MatrixPatchSurface.columnWidth)
        owner.setHover(row: area == .columns ? -1 : row, column: area == .rows ? -1 : col)
        if area == .cells, owner.model.rows.indices.contains(row), owner.model.columns.indices.contains(col), let window {
            let label = owner.model.rows[row].name + " > " + owner.model.columns[col].name
            DesktopIconTooltipWindow.shared.present(label, owner: self, at: window.convertPoint(toScreen: event.locationInWindow))
        }
    }
    override func mouseExited(with event: NSEvent) { owner?.setHover(row: -1, column: -1); DesktopIconTooltipWindow.shared.hide(owner: self) }
    override func scrollWheel(with event: NSEvent) {
        // The frozen labels and the cells share the same scrolling surface.
        owner?.scroll.scrollWheel(with: event)
    }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); if window == nil { DesktopIconTooltipWindow.shared.hide(owner: self) } }
    override func mouseDown(with event: NSEvent) {
        guard area == .cells, let owner else { return }
        let (row, col) = cell(at: event)
        guard owner.model.rows.indices.contains(row), owner.model.columns.indices.contains(col),
              owner.model.enabled(row, col) || owner.model.active(row, col) else { return }
        anchor = (row, col)
        connects = !owner.model.active(row, col)
        mouseDragged(with: event)
    }
    override func mouseDragged(with event: NSEvent) {
        guard let anchor, let owner, owner.model.rows.indices.contains(anchor.row),
              owner.model.columns.indices.contains(anchor.column) else { selection = nil; return }
        let point = cell(at: event)
        var row = min(owner.model.rows.count - 1, max(0, point.0))
        var column = min(owner.model.columns.count - 1, max(0, point.1))
        connects = !owner.model.active(anchor.row, anchor.column)
        if event.modifierFlags.contains(.shift) {
            let horizontal = column - anchor.column
            let step = min(owner.model.rows.count - 1 - anchor.row, max(-anchor.row, horizontal))
            row = anchor.row + step
            column = anchor.column + step
            if horizontal != 0 { connects = horizontal > 0 }
        } else {
            if abs(column - anchor.column) >= abs(row - anchor.row) { row = anchor.row }
            else { column = anchor.column }
        }
        selection = MatrixPatchStroke(start: anchor, end: (row, column))
        needsDisplay = true
    }
    override func mouseUp(with event: NSEvent) {
        guard anchor != nil, let owner else { return }
        mouseDragged(with: event)
        defer { anchor = nil; selection = nil; needsDisplay = true }
        guard let selection else { return }
        var edits: [(UUID?, MatrixPatchDestination)] = []
        for step in 0...selection.steps {
            let (row, column) = selection.cell(at: step)
            let active = owner.model.active(row, column)
            if active != connects && (active || owner.model.enabled(row, column)) {
                edits.append((owner.model.rows[row].id, owner.model.columns[column].destination))
            }
        }
        owner.apply(edits, connects)
    }
    private func cell(at event: NSEvent) -> (Int, Int) {
        let point = convert(event.locationInWindow, from: nil)
        return (Int(floor(point.y / MatrixPatchSurface.rowHeight)), Int(floor(point.x / MatrixPatchSurface.columnWidth)))
    }
    static func text(_ value: String, _ rect: NSRect, color: NSColor = .white, bold: Bool = false) {
        let paragraph = NSMutableParagraphStyle(); paragraph.lineBreakMode = .byTruncatingTail
        (value as NSString).draw(in: rect, withAttributes: [.font: NSFont.systemFont(ofSize: 10, weight: bold ? .semibold : .regular), .foregroundColor: color, .paragraphStyle: paragraph])
    }
    private func color(_ hex: UInt32) -> NSColor { NSColor(calibratedRed: CGFloat((hex >> 16) & 255)/255, green: CGFloat((hex >> 8) & 255)/255, blue: CGFloat(hex & 255)/255, alpha: 1) }
    override func draw(_ dirtyRect: NSRect) {
        guard let owner else { return }
        let painting = dirtyRect.intersection(visibleRect).intersection(bounds)
        guard !painting.isEmpty else { return }
        let model = owner.model, offset = owner.scroll.contentView.bounds.origin
        let w = MatrixPatchSurface.columnWidth, h = MatrixPatchSurface.rowHeight
        NSColor(calibratedWhite: area == .cells ? 0.075 : 0.12, alpha: 1).setFill(); painting.fill()
        if area == .columns {
            for (col, value) in model.columns.enumerated() {
                let x = CGFloat(col) * w - offset.x
                guard x + w >= 0, x < bounds.width else { continue }
                if col == owner.hotColumn { NSColor.white.withAlphaComponent(0.07).setFill(); NSRect(x: x, y: 0, width: w, height: bounds.height).fill() }
                color(value.color).setFill(); NSRect(x: x + 4, y: bounds.height - 4, width: w - 8, height: 2).fill()
                Self.text(value.badge, NSRect(x: x + 2, y: bounds.height - 20, width: w - 2, height: 15), color: color(value.color), bold: true)
                NSGraphicsContext.saveGraphicsState()
                let transform = NSAffineTransform(); transform.translateX(by: x + 6, yBy: bounds.height - 25); transform.rotate(byDegrees: -90); transform.concat()
                Self.text(value.name, NSRect(x: 0, y: 0, width: bounds.height - 30, height: 16), color: value.available ? .white : .secondaryLabelColor)
                NSGraphicsContext.restoreGraphicsState()
            }
            return
        }
        let first = max(0, Int((area == .cells ? painting.minY : offset.y) / h))
        let last = min(model.rows.count, Int(((area == .cells ? painting.maxY : offset.y + bounds.height)) / h) + 1)
        guard first < last else { return }
        for row in first..<last {
            let y = CGFloat(row) * h - (area == .rows ? offset.y : 0), value = model.rows[row]
            NSColor.white.withAlphaComponent(row == owner.hotRow ? 0.07 : row % 2 == 0 ? 0.025 : 0).setFill()
            NSRect(x: 0, y: y, width: bounds.width, height: h).fill()
            if area == .rows {
                color(value.color).setFill(); NSRect(x: 0, y: y + 4, width: 3, height: h - 8).fill()
                Self.text(value.number, NSRect(x: 8, y: y + 2, width: 22, height: 13), color: .secondaryLabelColor)
                Self.text(value.name, NSRect(x: 31, y: y + 2, width: bounds.width - 36, height: 13), bold: value.id == nil)
                continue
            }
            let start = max(0, Int(painting.minX / w)), end = min(model.columns.count, Int(painting.maxX / w) + 1)
            guard start < end else { continue }
            for col in start..<end {
                let cell = NSRect(x: CGFloat(col) * w + 2, y: y + 2, width: w - 4, height: h - 4)
                if col == owner.hotColumn {
                    NSColor(calibratedRed: 0.35, green: 0.52, blue: 0.76, alpha: 0.12).setFill()
                    NSRect(x: CGFloat(col) * w, y: y, width: w, height: h).fill()
                }
                let selected = selection?.contains(row: row, column: col) == true
                let enabled = model.enabled(row, col)
                let active = selected && (enabled || model.active(row, col)) ? connects : model.active(row, col)
                let path = NSBezierPath(roundedRect: cell, xRadius: 3, yRadius: 3)
                if active {
                    color(0x68df97).setFill(); path.fill()
                    let tick = NSBezierPath(); tick.move(to: NSPoint(x: cell.midX - 4, y: cell.midY)); tick.line(to: NSPoint(x: cell.midX - 1, y: cell.midY + 3)); tick.line(to: NSPoint(x: cell.midX + 5, y: cell.midY - 3)); tick.lineWidth = 1.8
                    NSColor.black.setStroke(); tick.stroke()
                } else if enabled {
                    NSColor.white.withAlphaComponent(col == owner.hotColumn ? 0.11 : 0.035).setFill(); path.fill()
                    NSColor.white.withAlphaComponent(0.10).setStroke(); path.lineWidth = 0.5; path.stroke()
                } else {
                    NSColor.white.withAlphaComponent(0.12).setStroke()
                    let slash = NSBezierPath(); slash.move(to: NSPoint(x: cell.midX - 3, y: cell.midY + 3)); slash.line(to: NSPoint(x: cell.midX + 3, y: cell.midY - 3)); slash.stroke()
                }
                if row == owner.hotRow && col == owner.hotColumn {
                    color(0x68df97).setStroke(); path.lineWidth = 1.4; path.stroke()
                }
            }
        }
    }
}
#endif

#if os(iOS)
private struct NativeMatrixPatchCanvas: UIViewRepresentable {
    let model: MatrixPatchPresentation
    let diagonal: Bool
    let hint: (String) -> Void
    let apply: ([(UUID?, MatrixPatchDestination)], Bool) -> Void

    func makeUIView(context: Context) -> NativeMatrixPatchGrid { NativeMatrixPatchGrid() }
    func updateUIView(_ view: NativeMatrixPatchGrid, context: Context) {
        view.diagonal = diagonal
        view.hint = hint
        view.apply = apply
        if view.model != model { view.update(model) }
    }
}

private final class NativeMatrixPatchGrid: UIView, UIScrollViewDelegate {
    private let scroll = UIScrollView()
    private let ink = NativeMatrixPatchInk()
    private let labelWidth: CGFloat = 142, headerHeight: CGFloat = 90
    private let rowHeight: CGFloat = 31, columnWidth: CGFloat = 35
    private var stroke: MatrixPatchStroke?
    private var connecting = true
    fileprivate private(set) var model = MatrixPatchPresentation()
    var diagonal = false
    var hint: (String) -> Void = { _ in }
    var apply: ([(UUID?, MatrixPatchDestination)], Bool) -> Void = { _, _ in }

    override init(frame: CGRect) {
        super.init(frame: frame)
        scroll.delegate = self
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.panGestureRecognizer.minimumNumberOfTouches = 2
        let drag = UIPanGestureRecognizer(target: self, action: #selector(dragged(_:)))
        drag.maximumNumberOfTouches = 1
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.require(toFail: drag)
        scroll.addGestureRecognizer(drag)
        scroll.addGestureRecognizer(tap)
        addSubview(scroll)
        ink.owner = self
        ink.isUserInteractionEnabled = false
        addSubview(ink)
    }
    required init?(coder: NSCoder) { nil }

    func update(_ model: MatrixPatchPresentation) {
        self.model = model
        stroke = nil
        setNeedsLayout()
        ink.setNeedsDisplay()
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        scroll.frame = bounds
        ink.frame = bounds
        let size = CGSize(width: max(bounds.width, labelWidth + CGFloat(model.columns.count) * columnWidth),
                          height: max(bounds.height, headerHeight + CGFloat(model.rows.count) * rowHeight))
        if scroll.contentSize != size { scroll.contentSize = size }
    }
    func scrollViewDidScroll(_ scrollView: UIScrollView) { ink.setNeedsDisplay() }
    private func cell(_ point: CGPoint, clamp: Bool = false) -> (row: Int, column: Int)? {
        guard !model.rows.isEmpty, !model.columns.isEmpty else { return nil }
        let row = Int(floor((point.y - headerHeight + scroll.contentOffset.y) / rowHeight))
        let col = Int(floor((point.x - labelWidth + scroll.contentOffset.x) / columnWidth))
        if clamp { return (min(model.rows.count - 1, max(0, row)), min(model.columns.count - 1, max(0, col))) }
        guard point.x >= labelWidth, point.y >= headerHeight,
              model.rows.indices.contains(row), model.columns.indices.contains(col) else { return nil }
        return (row, col)
    }
    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        guard let cell = cell(gesture.location(in: self)) else { return }
        begin(cell)
        commit()
    }
    private func begin(_ cell: (row: Int, column: Int)) {
        connecting = !model.active(cell.row, cell.column)
        stroke = MatrixPatchStroke(start: cell, end: cell)
        hint(model.rows[cell.row].name + " → " + model.columns[cell.column].name)
    }
    @objc private func dragged(_ gesture: UIPanGestureRecognizer) {
        let point = gesture.location(in: self)
        if gesture.state == .began {
            let delta = gesture.translation(in: self)
            guard let start = cell(CGPoint(x: point.x - delta.x, y: point.y - delta.y)) else { return }
            begin(start)
        }
        guard let start = stroke?.start else { return }
        defer { ink.setNeedsDisplay() }
        guard gesture.state == .began || gesture.state == .changed || gesture.state == .ended,
              var end = cell(point, clamp: true) else { stroke = nil; return }
        let dx = end.column - start.column
        connecting = !model.active(start.row, start.column)
        if diagonal || gesture.modifierFlags.contains(.shift) {
            let step = min(model.rows.count - 1 - start.row, max(-start.row, dx))
            end = (start.row + step, start.column + step)
            if dx != 0 { connecting = dx > 0 }
        } else if abs(dx) >= abs(end.row - start.row) { end.row = start.row }
        else { end.column = start.column }
        stroke = MatrixPatchStroke(start: start, end: end)
        if gesture.state == .ended { commit() }
    }
    private func commit() {
        guard let stroke else { return }
        var edits: [(UUID?, MatrixPatchDestination)] = []
        for step in 0...stroke.steps {
            let (r, c) = stroke.cell(at: step)
            let active = model.active(r, c)
            if active != connecting && (active || model.enabled(r, c)) {
                edits.append((model.rows[r].id, model.columns[c].destination))
            }
        }
        self.stroke = nil
        ink.setNeedsDisplay()
        if !edits.isEmpty { apply(edits, connecting) }
    }

    fileprivate func drawGrid(_ context: CGContext) {
        let offset = scroll.contentOffset
        let firstRow = max(0, Int(floor(offset.y / rowHeight)))
        let firstCol = max(0, Int(floor(offset.x / columnWidth)))
        let endRow = min(model.rows.count, Int(ceil((bounds.height - headerHeight + offset.y) / rowHeight)))
        let endCol = min(model.columns.count, Int(ceil((bounds.width - labelWidth + offset.x) / columnWidth)))
        let rows = firstRow..<max(firstRow, endRow)
        let cols = firstCol..<max(firstCol, endCol)
        func color(_ rgb: UInt32) -> UIColor {
            UIColor(red: CGFloat(rgb >> 16 & 255)/255, green: CGFloat(rgb >> 8 & 255)/255, blue: CGFloat(rgb & 255)/255, alpha: 1)
        }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        func label(_ text: String, _ rect: CGRect, tint: UIColor = .white) {
            (text as NSString).draw(in: rect, withAttributes: [.font: UIFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: tint, .paragraphStyle: style])
        }
        UIColor(white: 0.085, alpha: 1).setFill()
        context.fill(bounds)
        context.saveGState()
        context.clip(to: CGRect(x: labelWidth, y: headerHeight, width: max(0,bounds.width-labelWidth), height: max(0,bounds.height-headerHeight)))
        for r in rows {
            let y = headerHeight + CGFloat(r) * rowHeight - offset.y
            for c in cols {
                let rect = CGRect(x: labelWidth + CGFloat(c)*columnWidth - offset.x + 2, y: y+2, width: columnWidth-4, height: rowHeight-4)
                let preview = stroke?.contains(row: r, column: c) == true
                let on = preview ? connecting : model.active(r, c)
                let enabled = model.enabled(r, c)
                let tint = on ? color(0x56da91) : UIColor(white: enabled ? 0.22 : 0.12, alpha: 1)
                tint.setFill()
                UIBezierPath(roundedRect: rect, cornerRadius: 4).fill()
                if on {
                    UIColor(white: 0.12, alpha: 1).setFill()
                    UIBezierPath(ovalIn: CGRect(x: rect.midX-3, y: rect.midY-3, width: 6, height: 6)).fill()
                }
            }
        }
        context.restoreGState()
        context.saveGState()
        context.clip(to: CGRect(x: 0, y: headerHeight, width: labelWidth, height: max(0,bounds.height-headerHeight)))
        for r in rows {
            let y = headerHeight + CGFloat(r)*rowHeight - offset.y
            let row = model.rows[r]
            color(row.color).setFill()
            context.fill(CGRect(x: 0, y: y + 3, width: 3, height: rowHeight-6))
            label(row.number, CGRect(x: 7, y: y+8, width: 24, height: 17), tint: .lightGray)
            label(row.name, CGRect(x: 32, y: y+8, width: labelWidth-36, height: 17))
        }
        context.restoreGState()
        context.saveGState()
        context.clip(to: CGRect(x: labelWidth, y: 0, width: max(0,bounds.width-labelWidth), height: headerHeight))
        for c in cols {
            let x = labelWidth + CGFloat(c)*columnWidth - offset.x
            let dest = model.columns[c]
            context.saveGState()
            context.translateBy(x: x+6, y: headerHeight-24)
            context.rotate(by: -.pi/2)
            label(dest.name, CGRect(x: 0, y: 0, width: headerHeight-25, height: 17), tint: dest.available ? .white : .lightGray)
            context.restoreGState()
            label(dest.badge, CGRect(x: x+3, y: headerHeight-20, width: columnWidth-3, height: 17), tint: color(dest.color))
        }
        context.restoreGState()
        label(JarasLocalization.string("Destinations →"), CGRect(x: 7, y: 12, width: labelWidth-9, height: 20), tint: .lightGray)
        label(JarasLocalization.string("Sources"), CGRect(x: 7, y: headerHeight-24, width: labelWidth-9, height: 20))
    }
}

private final class NativeMatrixPatchInk: UIView {
    weak var owner: NativeMatrixPatchGrid?
    override func draw(_ rect: CGRect) {
        if let context = UIGraphicsGetCurrentContext() { owner?.drawGrid(context) }
    }
}
#endif
