import SwiftUI
import Combine
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Loads the selected audio items of one track and keeps their transients.
@MainActor final class AudioQuantizeSession: ObservableObject {
    enum Status: Equatable { case idle, message(String), loading, ready }
    @Published private(set) var status = Status.idle
    @Published private(set) var sources: [AudioQuantizeSource] = []
    @Published private(set) var regions: [ClosedRange<Double>] = []
    @Published private(set) var markers: [Double] = []
    @Published private(set) var trackName = ""
    @Published private(set) var items: Set<UUID> = []
    private(set) var trackID: UUID?
    private(set) var selectionKey: [Key] = []
    private var task: Task<Void, Never>?
    /// Marker edits since the last project change, newest last.
    private var markerHistory: [(markers: [Double], revision: UInt64)] = []

    /// Changes the markers as one undoable step of the panel.
    func setMarkers(_ next: [Double], revision: UInt64) {
        guard next != markers else { return }
        markerHistory.append((markers, revision))
        if markerHistory.count > 100 { markerHistory.removeFirst() }
        markers = next
    }
    /// Undoes the last marker edit when the project has not changed since.
    func undoMarkers(revision: UInt64) -> Bool {
        guard let last = markerHistory.last, last.revision == revision else { markerHistory.removeAll(); return false }
        markerHistory.removeLast()
        markers = last.markers
        return true
    }

    struct Key: Equatable {
        let id: UUID, start: Double, duration: Double, offset: Double, rate: Double, path: String
    }

    func refresh(show: ShowController, directory: URL?, sensitivity: Double, gap: Double) {
        guard let song = show.current else { return reset(.idle) }
        switch AudioQuantizeSelection.items(show.gridItemSelection, in: song) {
        case .failure(let problem):
            switch problem {
            case .empty: reset(.message("Selecione 1 ou mais itens de áudio de uma mesma pista."))
            case .severalTracks: reset(.message("Os itens selecionados precisam estar na mesma pista."))
            case .notAudio: reset(.message("O Quantize funciona só com itens de áudio."))
            case .unsupported: reset(.message("Os itens selecionados são curtos demais para o Quantize."))
            }
        case .success(let selection):
            let keys = selection.items.map {
                Key(id: $0.id, start: $0.startTime, duration: $0.duration, offset: $0.sourceOffset, rate: $0.audioRate,
                    path: $0.audioMedia(on: selection.track)?.path ?? "")
            }
            guard keys != selectionKey || status == .idle else { return }
            let nextRegions = selection.items.map { $0.startTime...($0.startTime + $0.duration) }
            // A cut keeps the audio where it was: keep the markers, edited ones too.
            let keepMarkers = trackID == selection.track.id && !markers.isEmpty &&
                Self.covered(nextRegions).elementsEqual(Self.covered(regions)) {
                    abs($0.lowerBound - $1.lowerBound) < 0.0005 && abs($0.upperBound - $1.upperBound) < 0.0005
                }
            selectionKey = keys
            trackName = selection.track.name
            trackID = selection.track.id
            items = Set(selection.items.map(\.id))
            regions = nextRegions
            guard let directory else {
                sources = []; markers = []
                status = .message("Salve o projeto para analisar o áudio.")
                return
            }
            let inputs = selection.items.compactMap { clip -> (AudioClip, AudioFile, [AudioClip])? in
                clip.audioMedia(on: selection.track).map { (clip, $0, song.tempoAudioSegments(clip)) }
            }
            status = .loading
            task?.cancel()
            task = Task { [weak self] in
                let reading = Task.detached(priority: .userInitiated) {
                    try inputs.map { try AudioQuantizeSource.read($0.0, media: $0.1, segments: $0.2, directory: directory) }
                }
                let result = await withTaskCancellationHandler { await reading.result } onCancel: { reading.cancel() }
                guard let self, !Task.isCancelled, self.selectionKey == keys else { return }
                switch result {
                case .success(let sources):
                    self.sources = sources; self.status = .ready
                    if !keepMarkers { self.detect(sensitivity: sensitivity, gap: gap) }
                case .failure(let error):
                    self.sources = []; self.markers = []
                    self.status = .message(error.localizedDescription)
                }
            }
        }
    }

    func detect(sensitivity: Double, gap: Double) {
        guard status == .ready else { return }
        markerHistory.removeAll()
        markers = sources.flatMap { $0.transients(sensitivity: sensitivity, minimumGap: gap) }.sorted()
    }

    /// Publishes only what changes: the panel refreshes whenever the selection
    /// is replayed, and a publish that changes nothing would update the panel
    /// again and loop.
    private func reset(_ next: Status) {
        task?.cancel(); task = nil
        selectionKey = []; trackID = nil
        if !sources.isEmpty { sources = [] }
        if !regions.isEmpty { regions = [] }
        if !markers.isEmpty { markers = [] }
        if !items.isEmpty { items = [] }
        if !trackName.isEmpty { trackName = "" }
        markerHistory.removeAll()
        if status != next { status = next }
    }

    /// The timeline spans covered by the items, touching items merged.
    private static func covered(_ regions: [ClosedRange<Double>]) -> [ClosedRange<Double>] {
        var result: [ClosedRange<Double>] = []
        for region in regions.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = result.last, region.lowerBound <= last.upperBound + 0.0005 {
                result[result.count - 1] = last.lowerBound...max(last.upperBound, region.upperBound)
            } else { result.append(region) }
        }
        return result
    }
}

/// Quantize: place the hits of selected audio items on the grid, the way the
/// MIDI Preview quantizes notes. Items move by their first hit and stretch
/// with elastic points for the others; cutting at the hits is optional.
struct AudioQuantizePanel: View {
    let show: ShowController
    let documents: ProjectDocuments?
    @ObservedObject var visibility: MIDIPreviewVisibility
    var detached = false
    var toggleDock: (() -> Void)? = nil
    @ObservedObject private var presentation: ShowProjectPresentation
    @StateObject private var session = AudioQuantizeSession()
    @AppStorage("jaras.audioQuantize.division") private var division = 16
    @AppStorage("jaras.audioQuantize.mode") private var mode = MIDIGridMode.straight.rawValue
    @AppStorage("jaras.audioQuantize.swing") private var swing = 0.5
    @AppStorage("jaras.audioQuantize.strength") private var strength = 1.0
    @AppStorage("jaras.audioQuantize.sensitivity") private var sensitivity = 0.5
    @AppStorage("jaras.audioQuantize.gap") private var gapMilliseconds = 70.0
    @State private var viewport = AudioQuantizeViewport()

    init(show: ShowController, documents: ProjectDocuments?, visibility: MIDIPreviewVisibility,
         detached: Bool = false, toggleDock: (() -> Void)? = nil) {
        self.show = show; self.documents = documents; self.visibility = visibility
        self.detached = detached; self.toggleDock = toggleDock
        _presentation = ObservedObject(wrappedValue: show.projectPresentation)
    }

    private var grid: MIDIGrid {
        MIDIGrid(division: MIDIGrid.divisions.contains(division) ? division : 16,
                 mode: MIDIGridMode(rawValue: mode) ?? .straight, swing: min(0.95, max(0, swing)))
    }
    private var gap: Double { min(0.5, max(0.02, gapMilliseconds / 1000)) }
    private var canEdit: Bool {
        session.status == .ready && show.canControl() && !show.timelinePlaybackTransport.playing && !TrackRecording.shared.recording
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            footer
        }
        .background(JarasTheme.background).foregroundStyle(JarasTheme.text)
        .accessibilityElement(children: .contain).accessibilityLabel("Quantize")
        .onAppear(perform: refresh)
        .onChange(of: visibility.active) { if $0 { refresh() } }
        // The subject itself, never a new publisher per update: subscribing
        // again replays the selection on every update. It sends changes only.
        .onReceive(show.gridItemSelectionChanges) { _ in refresh() }
        .onReceive(presentation.objectWillChange) { _ in DispatchQueue.main.async(execute: refresh) }
        .onChange(of: sensitivity) { _ in session.detect(sensitivity: sensitivity, gap: gap) }
        .onChange(of: gapMilliseconds) { _ in session.detect(sensitivity: sensitivity, gap: gap) }
        .onChange(of: session.trackID) { _ in viewport.fitted = false }
        .onReceive(show.splitItemSelection) { extendSelection(afterSplit: $0) }
    }

    /// S cuts the selected items at the edit cursor and the grid then selects
    /// only the right halves; the Quantize keeps every piece selected.
    private func extendSelection(afterSplit ids: Set<UUID>) {
        guard visibility.active, !ids.isEmpty, !session.items.isEmpty, ids.isDisjoint(with: session.items),
              let track = session.trackID, let row = show.current?.tracks.first(where: { $0.id == track }),
              ids.allSatisfy({ id in row.clips.contains { $0.id == id } }) else { return }
        let all = session.items.union(ids)
        DispatchQueue.main.async { show.splitItemSelection.send(all) }
    }

    private func undo() {
        if session.undoMarkers(revision: show.projectRevision) { return }
        show.undo()
    }

    private func refresh() {
        guard visibility.active else { return }
        session.refresh(show: show, directory: projectDirectory, sensitivity: sensitivity, gap: gap)
    }

    /// Where the project's audio lives. The iPad keeps an unsaved project's
    /// media in its own folder, which the analysis can read too.
    private var projectDirectory: URL? {
        #if os(macOS)
        documents?.currentURL?.deletingLastPathComponent()
        #else
        documents?.currentURL?.deletingLastPathComponent() ?? documents?.projectAudio.mediaDirectory
        #endif
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    Text(verbatim: session.trackName.isEmpty ? "—" : "\(session.trackName) · \(session.items.count)")
                        .font(.jarasCaption.weight(.semibold)).lineLimit(1).frame(maxWidth: 170, alignment: .leading)
                        .accessibilityIdentifier("audio-quantize-track")
                    Picker("Grade", selection: $division) {
                        ForEach(MIDIGrid.divisions, id: \.self) { Text($0 == 1 ? "1" : "1/\($0)").tag($0) }
                    }.frame(width: 120)
                    Picker("", selection: $mode) {
                        ForEach(MIDIGridMode.allCases, id: \.self) { Text($0.title).tag($0.rawValue) }
                    }.labelsHidden().frame(width: 108)
                    if grid.mode == .swing {
                        Slider(value: $swing, in: 0...0.95).frame(width: 85)
                        Text("\(Int(swing * 100))%").monospacedDigit().frame(width: 36)
                    }
                    HStack(spacing: 6) {
                        Text("Força")
                        Slider(value: $strength, in: 0...1).frame(width: 85)
                        Text("\(Int(strength * 100))%").monospacedDigit().frame(width: 38)
                    }
                    HStack(spacing: 6) {
                        Text("Sensibilidade")
                        Slider(value: $sensitivity, in: 0...1).frame(width: 85)
                            .jarasHelp("Mais alta encontra batidas mais fracas")
                    }
                    HStack(spacing: 6) {
                        Text("Intervalo mín.")
                        Stepper(value: $gapMilliseconds, in: 20...500, step: 10) {
                            Text("\(Int(gapMilliseconds)) ms").monospacedDigit().frame(width: 52)
                        }.jarasHelp("Menor distância entre dois cortes, para não cortar curto demais")
                    }
                    Button("Detectar") { session.detect(sensitivity: sensitivity, gap: gap) }
                        .disabled(session.status != .ready)
                        .jarasHelp("Refazer os cortes automáticos nos transientes")
                    Button("Limpar") { session.setMarkers([], revision: show.projectRevision) }.disabled(session.markers.isEmpty)
                    Button("Cortar") { cut() }
                        .disabled(!canEdit || session.markers.isEmpty)
                        .jarasHelp("Cortar os itens antes de cada transiente")
                        .accessibilityIdentifier("audio-quantize-cut")
                    Button("Quantizar") { apply() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!canEdit || session.markers.isEmpty)
                        .accessibilityIdentifier("audio-quantize-apply")
                }.fixedSize(horizontal: true, vertical: false)
            }.fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 5) {
                #if os(iOS)
                Button(action: undo) {
                    Image(systemName: "arrow.uturn.backward").frame(width: 32, height: 24).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel("Desfazer")
                #endif
                if let toggleDock {
                    Button(action: toggleDock) {
                        Image(systemName: detached ? "arrow.down.to.line" : "arrow.up.right.square")
                            .font(.jarasSystem(size: 14, weight: .semibold)).foregroundStyle(.white)
                            .frame(width: 32, height: 24)
                            .background(Color(hex: 0x454545), in: RoundedRectangle(cornerRadius: 4))
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                        .accessibilityLabel(detached ? "Indexar Quantize" : "Desindexar Quantize")
                        .accessibilityIdentifier("audio-quantize-dock")
                }
                Button { viewport.fitted = false } label: {
                    Image(systemName: "arrow.left.and.right.square").frame(width: 24, height: 24)
                }.buttonStyle(.plain).jarasHelp("Mostrar todos os itens selecionados")
                Slider(value: Binding(get: { log(viewport.pixelsPerSecond) },
                                      set: { viewport.zoom(to: exp($0), anchor: nil, width: viewport.width) }),
                       in: log(AudioQuantizeViewport.zoomRange.lowerBound)...log(AudioQuantizeViewport.zoomRange.upperBound))
                    .frame(width: 90).accessibilityLabel("Quantize zoom")
            }.fixedSize(horizontal: true, vertical: false)
        }.padding(.horizontal, 10).padding(.vertical, 6)
    }

    @ViewBuilder private var content: some View {
        switch session.status {
        case .idle: Color.clear
        case .message(let text):
            Text(verbatim: text).font(.jarasCaption).foregroundStyle(JarasTheme.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .loading:
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        case .ready:
            let song = show.current
            let sections = song?.tempoSections(until: max(song?.duration ?? 0, (session.regions.last?.upperBound ?? 0) + 30)) ?? []
            GeometryReader { geometry in
                AudioQuantizeCanvasHost(sources: session.sources, regions: session.regions, markers: session.markers,
                    grid: grid, sections: sections, strength: strength,
                    editable: canEdit, viewport: $viewport,
                    editCursor: { [weak show] in
                        guard let transport = show?.snapshot.transport else { return 0 }
                        return transport.editPosition ?? transport.position
                    },
                    playhead: { [weak show] in
                        guard let show, show.snapshot.transport.playing else { return nil }
                        return show.audioPresentationPosition(0, ProcessInfo.processInfo.systemUptime) ?? show.snapshot.transport.position
                    },
                    changeMarkers: { session.setMarkers($0, revision: show.projectRevision) },
                    seek: { show.send(show.snapshot.transport.playing ? .seek : .editSeek, value: $0) },
                    undo: undo, redo: { show.redo() })
                    .onAppear { fit(width: geometry.size.width) }
                    .onChange(of: geometry.size.width) { fit(width: $0) }
                    .onChange(of: viewport.fitted) { if !$0 { fit(width: geometry.size.width) } }
            }
        }
    }

    private func fit(width: CGFloat) {
        viewport.width = width
        guard !viewport.fitted, let first = session.regions.first?.lowerBound,
              let last = session.regions.map(\.upperBound).max(), width > 40 else { return }
        let span = max(0.25, last - first)
        viewport.pixelsPerSecond = min(AudioQuantizeViewport.zoomRange.upperBound,
            max(AudioQuantizeViewport.zoomRange.lowerBound, Double(width - 40) / span))
        viewport.left = first - 20 / viewport.pixelsPerSecond
        viewport.fitted = true
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Text(Self.instructions)
                .foregroundStyle(JarasTheme.secondary).lineLimit(1).layoutPriority(-1)
            Spacer()
            if session.status == .ready {
                Text("\(session.markers.count) transientes").foregroundStyle(JarasTheme.secondary).monospacedDigit()
            }
        }.font(.jarasCaption).padding(.horizontal, 10).padding(.vertical, 3)
    }

    #if os(macOS)
    private static let instructions = "Clique posiciona o cursor · S corta no cursor · duplo clique cria ou remove marcador · arraste o marcador · roda dá zoom"
    #else
    private static let instructions = "Toque posiciona o cursor · toque duplo cria ou remove marcador · arraste o marcador · arraste o áudio rola · pinça dá zoom"
    #endif

    private func apply() {
        guard canEdit else { return }
        show.quantizeAudioItems(session.items, transients: session.markers, settings: AudioQuantizeSettings(grid: grid, strength: strength))
    }

    private func cut() {
        guard canEdit else { return }
        show.cutAudioItemsAtTransients(session.items, transients: session.markers, settings: AudioQuantizeSettings(grid: grid, strength: strength))
    }
}

struct AudioQuantizeViewport: Equatable {
    static let zoomRange = 8.0...4000.0
    var left = 0.0
    var pixelsPerSecond = 120.0
    var width: CGFloat = 0
    var fitted = false
    mutating func zoom(to value: Double, anchor: CGFloat?, width: CGFloat) {
        let next = min(Self.zoomRange.upperBound, max(Self.zoomRange.lowerBound, value))
        let x = Double(anchor ?? width / 2)
        let time = left + x / pixelsPerSecond
        pixelsPerSecond = next
        left = time - x / next
    }
}

#if os(macOS)
private struct AudioQuantizeCanvasHost: NSViewRepresentable {
    let sources: [AudioQuantizeSource]
    let regions: [ClosedRange<Double>]
    let markers: [Double]
    let grid: MIDIGrid
    let sections: [TimelineTempoSection]
    let strength: Double
    let editable: Bool
    @Binding var viewport: AudioQuantizeViewport
    let editCursor: () -> Double
    let playhead: () -> Double?
    let changeMarkers: ([Double]) -> Void
    let seek: (Double) -> Void
    let undo: () -> Void
    let redo: () -> Void

    func makeNSView(context: Context) -> AudioQuantizeCanvas { AudioQuantizeCanvas() }
    func updateNSView(_ view: AudioQuantizeCanvas, context: Context) {
        view.sources = sources; view.regions = regions
        if !view.isDragging { view.markers = markers }
        view.grid = grid; view.sections = sections; view.strength = strength
        view.editable = editable
        view.left = viewport.left; view.pixelsPerSecond = viewport.pixelsPerSecond
        view.editCursor = editCursor; view.playhead = playhead
        view.changeMarkers = changeMarkers; view.seek = seek; view.undo = undo; view.redo = redo
        view.changeViewport = { left, scale in
            var next = viewport; next.left = left; next.pixelsPerSecond = scale
            if next != viewport { viewport = next }
        }
        view.needsDisplay = true
    }
}

final class AudioQuantizeCanvas: NSView {
    var sources: [AudioQuantizeSource] = []
    var regions: [ClosedRange<Double>] = []
    var markers: [Double] = []
    var grid = MIDIGrid()
    var sections: [TimelineTempoSection] = []
    var strength = 1.0
    var editable = false
    var left = 0.0
    var pixelsPerSecond = 120.0
    var editCursor: (() -> Double)?
    var playhead: (() -> Double?)?
    var changeMarkers: (([Double]) -> Void)?
    var changeViewport: ((Double, Double) -> Void)?
    var seek: ((Double) -> Void)?
    var undo: (() -> Void)?
    var redo: (() -> Void)?
    private let ruler: CGFloat = 22
    private var dragging: Int?
    var isDragging: Bool { dragging != nil }
    // Both cursors follow the transport on their own, like the grid's.
    private var shownCursor = 0.0
    private var shownPlayhead: Double?
    private var clock: Timer?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        clock?.invalidate(); clock = nil
        guard window != nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.followTransport() }
        }
        RunLoop.main.add(timer, forMode: .common)
        clock = timer
        followTransport()
    }

    private func followTransport() {
        let cursor = editCursor?() ?? 0, head = playhead?() ?? nil
        guard cursor != shownCursor || head != shownPlayhead else { return }
        shownCursor = cursor; shownPlayhead = head
        needsDisplay = true
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    private func x(_ time: Double) -> CGFloat { CGFloat((time - left) * pixelsPerSecond) }
    private func time(_ x: CGFloat) -> Double { left + Double(x) / pixelsPerSecond }
    private var visibleEnd: Double { time(bounds.width) }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(white: 0.14, alpha: 1).setFill(); bounds.fill()
        NSColor(white: 0.105, alpha: 1).setFill(); CGRect(x: 0, y: 0, width: bounds.width, height: ruler).fill()
        let laneTop = ruler + 6, laneHeight = max(10, bounds.height - ruler - 12), middle = laneTop + laneHeight / 2
        // Selected items.
        for region in regions where region.upperBound > left && region.lowerBound < visibleEnd {
            NSColor(calibratedRed: 0.20, green: 0.27, blue: 0.36, alpha: 1).setFill()
            NSBezierPath(roundedRect: CGRect(x: x(region.lowerBound), y: laneTop, width: max(1, x(region.upperBound) - x(region.lowerBound)),
                                             height: laneHeight), xRadius: 3, yRadius: 3).fill()
        }
        drawGrid(laneTop: laneTop)
        drawWaveform(middle: middle, half: laneHeight / 2 - 2)
        drawMarkers(laneTop: laneTop, laneHeight: laneHeight)
        // Edit cursor, the same yellow head as the grid's.
        if shownCursor >= left - 1 && shownCursor <= visibleEnd + 1 {
            let position = x(shownCursor)
            NSColor.systemYellow.setFill()
            CGRect(x: position - 0.75, y: 0, width: 1.5, height: bounds.height).fill()
            let head = NSBezierPath()
            head.move(to: CGPoint(x: position - 6, y: ruler - 10)); head.line(to: CGPoint(x: position + 6, y: ruler - 10))
            head.line(to: CGPoint(x: position, y: ruler)); head.close(); head.fill()
        }
        // Playback cursor while the transport runs.
        if let playing = shownPlayhead, playing >= left - 1, playing <= visibleEnd + 1 {
            NSColor.white.setFill()
            CGRect(x: x(playing) - 0.75, y: 0, width: 1.5, height: bounds.height).fill()
        }
    }

    private func drawGrid(laneTop: CGFloat) {
        guard !sections.isEmpty else { return }
        let lines = AudioQuantizeGrid.lines(grid: grid, sections: sections, from: max(0, left), to: visibleEnd)
        let spacing = lines.count > 1 ? x(lines[1]) - x(lines[0]) : 100
        if spacing >= 3 {
            NSColor.white.withAlphaComponent(0.12).setFill()
            for line in lines { CGRect(x: x(line), y: ruler, width: 1, height: bounds.height - ruler).fill() }
        }
        // Bars and their numbers.
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10, weight: .semibold), .foregroundColor: NSColor.white]
        var number = 1
        for section in sections {
            let bars = max(1, Int(ceil(section.quarterNotes(to: section.end) / section.quartersPerBar - 0.000001)))
            for bar in 0..<bars {
                let time = section.time(atQuarterNotes: Double(bar) * section.quartersPerBar)
                defer { number += 1 }
                guard time >= left - 1, time <= visibleEnd else { continue }
                let barWidth = section.barSeconds * pixelsPerSecond
                let stride = barWidth >= 40 ? 1 : barWidth >= 10 ? 4 : 16
                guard (number - 1) % stride == 0 else { continue }
                NSColor.white.withAlphaComponent(0.31).setFill()
                CGRect(x: x(time), y: 0, width: 1, height: bounds.height).fill()
                NSString(string: "\(number)").draw(at: CGPoint(x: x(time) + 3, y: 4), withAttributes: attributes)
            }
            if section.start > visibleEnd { break }
        }
    }

    private func drawWaveform(middle: CGFloat, half: CGFloat) {
        NSColor(calibratedRed: 0.55, green: 0.78, blue: 0.95, alpha: 1).setFill()
        let width = Int(bounds.width)
        guard width > 0 else { return }
        let peak = max(0.0001, sources.compactMap { $0.envelope.max() }.max() ?? 1)
        for source in sources {
            var column = 0
            while column < width {
                let start = time(CGFloat(column)), end = time(CGFloat(column + 1))
                defer { column += 1 }
                guard let from = source.source(start), let to = source.source(end) else { continue }
                let first = Int((from - source.sourceStart) / source.envelopeStep)
                let last = Int((to - source.sourceStart) / source.envelopeStep)
                guard last >= 0, first < source.envelope.count else { continue }
                var value: Float = 0
                for bin in max(0, first)...min(source.envelope.count - 1, max(first, last)) { value = max(value, source.envelope[bin]) }
                let height = max(0.5, CGFloat(value / peak) * half)
                CGRect(x: CGFloat(column), y: middle - height, width: 1, height: height * 2).fill()
            }
        }
    }

    private func drawMarkers(laneTop: CGFloat, laneHeight: CGFloat) {
        for (index, marker) in markers.enumerated() where marker >= left - 1 && marker <= visibleEnd + 1 {
            let target = marker + (AudioQuantizeGrid.snap(marker, grid: grid, sections: sections) - marker) * strength
            let from = x(marker), to = x(target)
            if abs(to - from) >= 1 {
                // Where this hit lands after quantizing.
                NSColor.systemGreen.withAlphaComponent(0.9).setStroke()
                let arrow = NSBezierPath()
                arrow.move(to: CGPoint(x: from, y: laneTop + 10)); arrow.line(to: CGPoint(x: to, y: laneTop + 10))
                arrow.lineWidth = 1.5; arrow.stroke()
                let ghost = NSBezierPath()
                ghost.move(to: CGPoint(x: to, y: laneTop)); ghost.line(to: CGPoint(x: to, y: laneTop + laneHeight))
                ghost.setLineDash([3, 3], count: 2, phase: 0); ghost.lineWidth = 1; ghost.stroke()
            }
            let color = index == dragging ? NSColor.systemYellow : NSColor.systemOrange
            color.setFill()
            CGRect(x: from - 0.75, y: ruler, width: 1.5, height: bounds.height - ruler).fill()
            let handle = NSBezierPath()
            handle.move(to: CGPoint(x: from - 5, y: ruler)); handle.line(to: CGPoint(x: from + 5, y: ruler))
            handle.line(to: CGPoint(x: from, y: ruler + 8)); handle.close(); handle.fill()
        }
    }

    private func marker(near point: CGPoint) -> Int? {
        markers.indices.filter { abs(x(markers[$0]) - point.x) <= 5 }.min { abs(x(markers[$0]) - point.x) < abs(x(markers[$1]) - point.x) }
    }

    private func inRegion(_ time: Double) -> Bool { regions.contains { $0.contains(time) } }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        let value = max(0, time(point.x))
        if point.y >= ruler, editable, let index = marker(near: point) {
            if event.clickCount >= 2 || event.modifierFlags.contains(.option) {
                var next = markers; next.remove(at: index)
                markers = next; changeMarkers?(next); needsDisplay = true
                return
            }
            dragging = index
            needsDisplay = true
            return
        }
        // A double click on the audio adds a transient marker.
        if point.y >= ruler, editable, event.clickCount == 2, inRegion(value) {
            var next = markers; next.append(value); next.sort()
            markers = next; changeMarkers?(next); needsDisplay = true
            return
        }
        // A click places the edit cursor, shared with the grid; S cuts there.
        guard event.clickCount == 1 else { return }
        seek?(value)
        shownCursor = value; needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let index = dragging, markers.indices.contains(index) else { return }
        let point = convert(event.locationInWindow, from: nil)
        var value = time(point.x)
        if let region = regions.first(where: { $0.contains(markers[index]) }) {
            value = min(region.upperBound - 0.005, max(region.lowerBound, value))
        }
        markers[index] = value
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard dragging != nil else { return }
        dragging = nil
        markers.sort()
        // The session still holds the markers from before the drag, so the
        // whole drag is one undo step.
        changeMarkers?(markers)
        needsDisplay = true
    }

    override func rightMouseDown(with event: NSEvent) {
        guard editable, let index = marker(near: convert(event.locationInWindow, from: nil)) else { return }
        var next = markers; next.remove(at: index)
        markers = next; changeMarkers?(next); needsDisplay = true
    }

    /// The wheel zooms around the pointer; a sideways scroll, or Shift, pans.
    override func scrollWheel(with event: NSEvent) {
        let anchor = convert(event.locationInWindow, from: nil).x
        let sideways = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY)
        if sideways || event.modifierFlags.contains(.shift) {
            let delta = sideways ? event.scrollingDeltaX : event.scrollingDeltaY
            let points = event.hasPreciseScrollingDeltas ? delta : delta * 12
            left -= Double(points) / pixelsPerSecond
            changeViewport?(left, pixelsPerSecond); needsDisplay = true
            return
        }
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 8
        zoom(by: exp(Double(delta) * 0.01), anchor: anchor)
    }

    /// Cmd-Z and Ctrl-Z undo here as in the grid; with Shift they redo.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, handleUndo(event) else { return super.performKeyEquivalent(with: event) }
        return true
    }

    override func keyDown(with event: NSEvent) {
        if handleUndo(event) { return }
        super.keyDown(with: event)
    }

    private func handleUndo(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard event.charactersIgnoringModifiers?.lowercased() == "z",
              flags.subtracting(.shift) == .command || flags.subtracting(.shift) == .control else { return false }
        guard dragging == nil else { return true }
        if flags.contains(.shift) { redo?() } else { undo?() }
        return true
    }

    override func magnify(with event: NSEvent) {
        zoom(by: 1 + Double(event.magnification), anchor: convert(event.locationInWindow, from: nil).x)
    }

    private func zoom(by factor: Double, anchor: CGFloat) {
        let anchorTime = time(anchor)
        pixelsPerSecond = min(AudioQuantizeViewport.zoomRange.upperBound, max(AudioQuantizeViewport.zoomRange.lowerBound, pixelsPerSecond * factor))
        left = anchorTime - Double(anchor) / pixelsPerSecond
        changeViewport?(left, pixelsPerSecond); needsDisplay = true
    }
}

/// The Quantize panel in its own window, like the MIDI Preview's detached window.
@MainActor final class AudioQuantizeWindow: NSObject, ObservableObject, NSWindowDelegate {
    @Published private(set) var detached = false
    var visible: Bool { visibility.active }
    private var panel: NSWindow?
    let visibility = MIDIPreviewVisibility()
    func present(_ show: ShowController, documents: ProjectDocuments, dock: @escaping () -> Void) {
        if panel == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 340),
                styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            window.title = "Quantize"
            window.contentMinSize = NSSize(width: 520, height: 220)
            window.isReleasedWhenClosed = false; window.delegate = self
            window.contentView = NSHostingView(rootView: AudioQuantizePanel(show: show, documents: documents, visibility: visibility,
                                                                             detached: true, toggleDock: dock).interfaceScaled())
            InterfaceScaling.shared.register(window)
            if !window.setFrameUsingName("CatLiveAudioQuantize") { window.center() }
            window.setFrameAutosaveName("CatLiveAudioQuantize")
            ProjectionWindow.followWorkspaceWindow(window, independent: true)
            panel = window
        }
        if !detached { detached = true }
        visibility.setActive(true)
        if let panel { ProjectionWindow.presentWorkspaceWindow(panel, activates: false) }
    }
    func hide() {
        panel?.orderOut(nil)
        visibility.setActive(false)
    }
    func dock() {
        panel?.delegate = nil; panel?.close(); panel = nil
        visibility.setActive(false)
        if detached { detached = false }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool { hide(); return false }
}
#else
private struct AudioQuantizeCanvasHost: UIViewRepresentable {
    let sources: [AudioQuantizeSource]
    let regions: [ClosedRange<Double>]
    let markers: [Double]
    let grid: MIDIGrid
    let sections: [TimelineTempoSection]
    let strength: Double
    let editable: Bool
    @Binding var viewport: AudioQuantizeViewport
    let editCursor: () -> Double
    let playhead: () -> Double?
    let changeMarkers: ([Double]) -> Void
    let seek: (Double) -> Void
    let undo: () -> Void
    let redo: () -> Void

    func makeUIView(context: Context) -> AudioQuantizeCanvas { AudioQuantizeCanvas() }
    func updateUIView(_ view: AudioQuantizeCanvas, context: Context) {
        view.sources = sources; view.regions = regions
        if !view.isDragging { view.markers = markers }
        view.grid = grid; view.sections = sections; view.strength = strength
        view.editable = editable
        view.left = viewport.left; view.pixelsPerSecond = viewport.pixelsPerSecond
        view.editCursor = editCursor; view.playhead = playhead
        view.changeMarkers = changeMarkers; view.seek = seek
        view.changeViewport = { left, scale in
            var next = viewport; next.left = left; next.pixelsPerSecond = scale
            if next != viewport { viewport = next }
        }
        view.setNeedsDisplay()
    }
}

/// The desktop canvas for touch: a tap places the edit cursor, a double tap
/// adds a marker on the audio or removes the one under it, a drag moves a
/// marker or scrolls the audio, and a pinch zooms around the fingers.
final class AudioQuantizeCanvas: UIView, UIGestureRecognizerDelegate {
    var sources: [AudioQuantizeSource] = []
    var regions: [ClosedRange<Double>] = []
    var markers: [Double] = []
    var grid = MIDIGrid()
    var sections: [TimelineTempoSection] = []
    var strength = 1.0
    var editable = false
    var left = 0.0
    var pixelsPerSecond = 120.0
    var editCursor: (() -> Double)?
    var playhead: (() -> Double?)?
    var changeMarkers: (([Double]) -> Void)?
    var changeViewport: ((Double, Double) -> Void)?
    var seek: ((Double) -> Void)?
    private let ruler: CGFloat = 22
    /// A finger is wider than a pointer.
    private let reach: CGFloat = 14
    private var dragging: Int?
    var isDragging: Bool { dragging != nil }
    private var panStart = 0.0
    private var pinchStart: (scale: Double, time: Double)?
    // Both cursors follow the transport on their own, like the grid's.
    private var shownCursor = 0.0
    private var shownPlayhead: Double?
    private var clock: CADisplayLink?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = true
        contentMode = .redraw
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
        doubleTap.numberOfTapsRequired = 2
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        pan.maximumNumberOfTouches = 1
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
        for gesture in [tap, doubleTap, pan, pinch] as [UIGestureRecognizer] {
            gesture.delegate = self
            addGestureRecognizer(gesture)
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// The first tap of a double tap still places the cursor, as a click does.
    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        gesture is UITapGestureRecognizer && other is UITapGestureRecognizer
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        clock?.invalidate(); clock = nil
        guard window != nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(followTransport))
        link.preferredFramesPerSecond = 60
        link.add(to: .main, forMode: .common)
        clock = link
        followTransport()
    }

    @objc private func followTransport() {
        let cursor = editCursor?() ?? 0, head = playhead?() ?? nil
        guard cursor != shownCursor || head != shownPlayhead else { return }
        shownCursor = cursor; shownPlayhead = head
        setNeedsDisplay()
    }

    private func x(_ time: Double) -> CGFloat { CGFloat((time - left) * pixelsPerSecond) }
    private func time(_ x: CGFloat) -> Double { left + Double(x) / pixelsPerSecond }
    private var visibleEnd: Double { time(bounds.width) }
    /// Fills blending like the desktop's, where `UIRectFill` would copy.
    private func fill(_ rect: CGRect) { UIGraphicsGetCurrentContext()?.fill(rect) }

    override func draw(_ rect: CGRect) {
        UIColor(white: 0.14, alpha: 1).setFill(); fill(bounds)
        UIColor(white: 0.105, alpha: 1).setFill(); fill(CGRect(x: 0, y: 0, width: bounds.width, height: ruler))
        let laneTop = ruler + 6, laneHeight = max(10, bounds.height - ruler - 12), middle = laneTop + laneHeight / 2
        // Selected items.
        for region in regions where region.upperBound > left && region.lowerBound < visibleEnd {
            UIColor(red: 0.20, green: 0.27, blue: 0.36, alpha: 1).setFill()
            UIBezierPath(roundedRect: CGRect(x: x(region.lowerBound), y: laneTop, width: max(1, x(region.upperBound) - x(region.lowerBound)),
                                             height: laneHeight), cornerRadius: 3).fill()
        }
        drawGrid(laneTop: laneTop)
        drawWaveform(middle: middle, half: laneHeight / 2 - 2)
        drawMarkers(laneTop: laneTop, laneHeight: laneHeight)
        // Edit cursor, the same yellow head as the grid's.
        if shownCursor >= left - 1 && shownCursor <= visibleEnd + 1 {
            let position = x(shownCursor)
            UIColor.systemYellow.setFill()
            fill(CGRect(x: position - 0.75, y: 0, width: 1.5, height: bounds.height))
            let head = UIBezierPath()
            head.move(to: CGPoint(x: position - 6, y: ruler - 10)); head.addLine(to: CGPoint(x: position + 6, y: ruler - 10))
            head.addLine(to: CGPoint(x: position, y: ruler)); head.close(); head.fill()
        }
        // Playback cursor while the transport runs.
        if let playing = shownPlayhead, playing >= left - 1, playing <= visibleEnd + 1 {
            UIColor.white.setFill()
            fill(CGRect(x: x(playing) - 0.75, y: 0, width: 1.5, height: bounds.height))
        }
    }

    private func drawGrid(laneTop: CGFloat) {
        guard !sections.isEmpty else { return }
        let lines = AudioQuantizeGrid.lines(grid: grid, sections: sections, from: max(0, left), to: visibleEnd)
        let spacing = lines.count > 1 ? x(lines[1]) - x(lines[0]) : 100
        if spacing >= 3 {
            UIColor.white.withAlphaComponent(0.12).setFill()
            for line in lines { fill(CGRect(x: x(line), y: ruler, width: 1, height: bounds.height - ruler)) }
        }
        // Bars and their numbers.
        let attributes: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 10, weight: .semibold), .foregroundColor: UIColor.white]
        var number = 1
        for section in sections {
            let bars = max(1, Int(ceil(section.quarterNotes(to: section.end) / section.quartersPerBar - 0.000001)))
            for bar in 0..<bars {
                let time = section.time(atQuarterNotes: Double(bar) * section.quartersPerBar)
                defer { number += 1 }
                guard time >= left - 1, time <= visibleEnd else { continue }
                let barWidth = section.barSeconds * pixelsPerSecond
                let stride = barWidth >= 40 ? 1 : barWidth >= 10 ? 4 : 16
                guard (number - 1) % stride == 0 else { continue }
                UIColor.white.withAlphaComponent(0.31).setFill()
                fill(CGRect(x: x(time), y: 0, width: 1, height: bounds.height))
                NSString(string: "\(number)").draw(at: CGPoint(x: x(time) + 3, y: 4), withAttributes: attributes)
            }
            if section.start > visibleEnd { break }
        }
    }

    private func drawWaveform(middle: CGFloat, half: CGFloat) {
        UIColor(red: 0.55, green: 0.78, blue: 0.95, alpha: 1).setFill()
        let width = Int(bounds.width)
        guard width > 0 else { return }
        let peak = max(0.0001, sources.compactMap { $0.envelope.max() }.max() ?? 1)
        for source in sources {
            var column = 0
            while column < width {
                let start = time(CGFloat(column)), end = time(CGFloat(column + 1))
                defer { column += 1 }
                guard let from = source.source(start), let to = source.source(end) else { continue }
                let first = Int((from - source.sourceStart) / source.envelopeStep)
                let last = Int((to - source.sourceStart) / source.envelopeStep)
                guard last >= 0, first < source.envelope.count else { continue }
                var value: Float = 0
                for bin in max(0, first)...min(source.envelope.count - 1, max(first, last)) { value = max(value, source.envelope[bin]) }
                let height = max(0.5, CGFloat(value / peak) * half)
                fill(CGRect(x: CGFloat(column), y: middle - height, width: 1, height: height * 2))
            }
        }
    }

    private func drawMarkers(laneTop: CGFloat, laneHeight: CGFloat) {
        for (index, marker) in markers.enumerated() where marker >= left - 1 && marker <= visibleEnd + 1 {
            let target = marker + (AudioQuantizeGrid.snap(marker, grid: grid, sections: sections) - marker) * strength
            let from = x(marker), to = x(target)
            if abs(to - from) >= 1 {
                // Where this hit lands after quantizing.
                UIColor.systemGreen.withAlphaComponent(0.9).setStroke()
                let arrow = UIBezierPath()
                arrow.move(to: CGPoint(x: from, y: laneTop + 10)); arrow.addLine(to: CGPoint(x: to, y: laneTop + 10))
                arrow.lineWidth = 1.5; arrow.stroke()
                let ghost = UIBezierPath()
                ghost.move(to: CGPoint(x: to, y: laneTop)); ghost.addLine(to: CGPoint(x: to, y: laneTop + laneHeight))
                ghost.setLineDash([3, 3], count: 2, phase: 0); ghost.lineWidth = 1; ghost.stroke()
            }
            (index == dragging ? UIColor.systemYellow : UIColor.systemOrange).setFill()
            fill(CGRect(x: from - 0.75, y: ruler, width: 1.5, height: bounds.height - ruler))
            let handle = UIBezierPath()
            handle.move(to: CGPoint(x: from - 5, y: ruler)); handle.addLine(to: CGPoint(x: from + 5, y: ruler))
            handle.addLine(to: CGPoint(x: from, y: ruler + 8)); handle.close(); handle.fill()
        }
    }

    private func marker(near point: CGPoint) -> Int? {
        markers.indices.filter { abs(x(markers[$0]) - point.x) <= reach }
            .min { abs(x(markers[$0]) - point.x) < abs(x(markers[$1]) - point.x) }
    }

    private func inRegion(_ time: Double) -> Bool { regions.contains { $0.contains(time) } }

    /// A tap places the edit cursor, shared with the grid.
    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        let value = max(0, time(gesture.location(in: self).x))
        seek?(value)
        shownCursor = value; setNeedsDisplay()
    }

    @objc private func doubleTapped(_ gesture: UITapGestureRecognizer) {
        let point = gesture.location(in: self)
        guard editable, point.y >= ruler else { return }
        var next = markers
        if let index = marker(near: point) { next.remove(at: index) }
        else if inRegion(time(point.x)) { next.append(time(point.x)); next.sort() }
        else { return }
        markers = next; changeMarkers?(next); setNeedsDisplay()
    }

    @objc private func panned(_ gesture: UIPanGestureRecognizer) {
        let point = gesture.location(in: self), moved = gesture.translation(in: self)
        switch gesture.state {
        case .began:
            let start = CGPoint(x: point.x - moved.x, y: point.y - moved.y)
            if editable, start.y >= ruler, let index = marker(near: start) { dragging = index }
            else { panStart = left }
            setNeedsDisplay()
        case .changed:
            if let index = dragging, markers.indices.contains(index) {
                var value = time(point.x)
                if let region = regions.first(where: { $0.contains(markers[index]) }) {
                    value = min(region.upperBound - 0.005, max(region.lowerBound, value))
                }
                markers[index] = value
            } else if dragging == nil {
                left = panStart - Double(moved.x) / pixelsPerSecond
                changeViewport?(left, pixelsPerSecond)
            }
            setNeedsDisplay()
        default:
            guard dragging != nil else { return }
            dragging = nil
            markers.sort()
            // The session still holds the markers from before the drag, so the
            // whole drag is one undo step.
            changeMarkers?(markers)
            setNeedsDisplay()
        }
    }

    @objc private func pinched(_ gesture: UIPinchGestureRecognizer) {
        let anchor = gesture.location(in: self).x
        switch gesture.state {
        case .began:
            pinchStart = (pixelsPerSecond, time(anchor))
        case .changed:
            guard let start = pinchStart else { return }
            pixelsPerSecond = min(AudioQuantizeViewport.zoomRange.upperBound,
                                  max(AudioQuantizeViewport.zoomRange.lowerBound, start.scale * Double(gesture.scale)))
            left = start.time - Double(anchor) / pixelsPerSecond
            changeViewport?(left, pixelsPerSecond); setNeedsDisplay()
        default:
            pinchStart = nil
        }
    }
}
#endif
